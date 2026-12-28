import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

/// Points 1-5: device identity, QR bootstrap, mutual authentication,
/// directional AEAD session keys and saved trust with instant revocation.
///
/// This is a protocol unit. The permanent Ed25519 private key must be
/// generated/stored by the platform Keystore/Keychain layer and injected
/// as a [KeyPair]; this file never serializes private keys. The one-use
/// ticket itself stays owned by PairingTicketAuthority (not duplicated):
/// the QR only carries the ticket string issued by that authority, and
/// the caller consumes it after [MutualPairingSession] verifies.
class DeviceIdentity {
  DeviceIdentity._(this.keyPair, this.publicKeyBytes, this.fingerprint);

  final KeyPair keyPair;
  final List<int> publicKeyBytes;

  /// Short human-comparable fingerprint, e.g. AB12-CD34-... (SHA-256).
  final String fingerprint;

  static final Ed25519 _ed = Ed25519();

  static Future<DeviceIdentity> fromKeyPair(KeyPair pair) async {
    final extracted = await pair.extractPublicKey();
    if (extracted is! SimplePublicKey) {
      throw StateError('Ed25519 provider returned an unsupported public key.');
    }
    final publicBytes = extracted.bytes;
    if (publicBytes.length != 32) {
      throw ArgumentError('Identity public key must be 32 bytes.');
    }
    return DeviceIdentity._(
      pair,
      List<int>.unmodifiable(publicBytes),
      await fingerprintOf(publicBytes),
    );
  }

  /// For tests / first-run before platform key storage is wired.
  static Future<DeviceIdentity> generateEphemeralForTest() async =>
      fromKeyPair(await _ed.newKeyPair());

  static Future<String> fingerprintOf(List<int> publicKeyBytes) async {
    if (publicKeyBytes.length != 32) {
      throw ArgumentError('Identity public key must be 32 bytes.');
    }
    final digest = await Sha256().hash(
      utf8.encode('TurboDrop/v1/identity/') + publicKeyBytes,
    );
    final hex = digest.bytes
        .take(10)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
    return [
      for (var i = 0; i < hex.length; i += 4) hex.substring(i, i + 4),
    ].join('-');
  }

  Future<List<int>> sign(List<int> message) async {
    final sig = await _ed.sign(message, keyPair: keyPair);
    return sig.bytes;
  }

  static Future<bool> verify({
    required List<int> publicKeyBytes,
    required List<int> message,
    required List<int> signatureBytes,
  }) async {
    if (publicKeyBytes.length != 32 || signatureBytes.length != 64) {
      return false;
    }
    try {
      return await _ed.verify(
        message,
        signature: Signature(
          signatureBytes,
          publicKey: SimplePublicKey(
            publicKeyBytes,
            type: KeyPairType.ed25519,
          ),
        ),
      );
    } catch (_) {
      return false;
    }
  }
}

/// QR bootstrap: ephemeral X25519 public key + identity public key +
/// one-use ticket (issued elsewhere) + local address + capabilities.
/// No permanent secret ever enters the QR.
class PairingBootstrap {
  const PairingBootstrap({
    required this.identityPublicKey,
    required this.ephemeralPublicKey,
    required this.ticket,
    required this.host,
    required this.port,
    required this.capabilities,
    required this.expiresAt,
  });

  final List<int> identityPublicKey;
  final List<int> ephemeralPublicKey;
  final String ticket;
  final String host;
  final int port;
  final List<String> capabilities;
  final DateTime expiresAt;

  String encode() {
    _validate();
    return 'turbodrop-pair-v1.${base64Url.encode(utf8.encode(jsonEncode({
          'id': base64Url.encode(identityPublicKey),
          'eph': base64Url.encode(ephemeralPublicKey),
          'ticket': ticket,
          'host': host,
          'port': port,
          'caps': capabilities,
          'exp': expiresAt.toUtc().millisecondsSinceEpoch,
        })))}';
  }

  static PairingBootstrap decode(String raw, {DateTime? now}) {
    const prefix = 'turbodrop-pair-v1.';
    if (!raw.startsWith(prefix) || raw.length > 4096) {
      throw const FormatException('Not a TurboDrop pairing QR.');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(
        utf8.decode(base64Url.decode(raw.substring(prefix.length))),
      );
    } catch (_) {
      throw const FormatException('Corrupt pairing QR.');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Corrupt pairing QR.');
    }
    final decodedMap = decoded as Map<String, dynamic>;
    List<int> bytes(String key) {
      final v = decodedMap[key];
      if (v is! String) throw const FormatException('Corrupt pairing QR.');
      return base64Url.decode(v);
    }

    final capsRaw = decodedMap['caps'];
    if (capsRaw is! List || capsRaw.any((c) => c is! String)) {
      throw const FormatException('Corrupt pairing QR.');
    }
    final boot = PairingBootstrap(
      identityPublicKey: bytes('id'),
      ephemeralPublicKey: bytes('eph'),
      ticket: decodedMap['ticket'] is String ? decodedMap['ticket'] as String : '',
      host: decodedMap['host'] is String ? decodedMap['host'] as String : '',
      port: decodedMap['port'] is int ? decodedMap['port'] as int : 0,
      capabilities: List<String>.from(capsRaw),
      expiresAt: DateTime.fromMillisecondsSinceEpoch(
        decodedMap['exp'] is int ? decodedMap['exp'] as int : 0,
        isUtc: true,
      ),
    );
    boot._validate();
    if (!(now ?? DateTime.now()).toUtc().isBefore(boot.expiresAt)) {
      throw const FormatException('Pairing QR expired.');
    }
    return boot;
  }

  void _validate() {
    if (identityPublicKey.length != 32 ||
        ephemeralPublicKey.length != 32 ||
        ticket.isEmpty ||
        ticket.length > 128 ||
        host.isEmpty ||
        host.length > 255 ||
        port < 1 ||
        port > 65535 ||
        capabilities.length > 32 ||
        capabilities.any((c) => c.isEmpty || c.length > 64)) {
      throw const FormatException('Invalid pairing bootstrap.');
    }
  }
}

/// Mutual authentication over a transcript binding both identities, both
/// ephemerals, the ticket hash and fresh nonces. A MITM swapping any key
/// breaks both signatures; replaying an old proof breaks on the nonce.
class MutualPairingSession {
  MutualPairingSession._(this.sessionId, this._sendKey, this._receiveKey);

  final String sessionId;
  final SecretKey _sendKey;
  final SecretKey _receiveKey;
  final Set<String> _seenChunks = {};
  int _sendCounter = 0;

  static final X25519 _x = X25519();
  static final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final AesGcm _aead = AesGcm.with256bits();

  static List<int> transcript({
    required List<int> initiatorIdentity,
    required List<int> responderIdentity,
    required List<int> initiatorEphemeral,
    required List<int> responderEphemeral,
    required String ticket,
    required List<int> initiatorNonce,
    required List<int> responderNonce,
  }) =>
      utf8.encode(
        'TurboDrop/v1/pair/'
        '${base64Url.encode(initiatorIdentity)}/'
        '${base64Url.encode(responderIdentity)}/'
        '${base64Url.encode(initiatorEphemeral)}/'
        '${base64Url.encode(responderEphemeral)}/'
        '${base64Url.encode(utf8.encode(ticket))}/'
        '${base64Url.encode(initiatorNonce)}/'
        '${base64Url.encode(responderNonce)}',
      );

  static List<int> freshNonce([Random? random]) =>
      List<int>.generate(16, (_) => (random ?? Random.secure()).nextInt(256));

  /// Builds a session after BOTH signatures verify. [isInitiator] picks
  /// which directional key is send vs receive; peers derive mirror keys.
  static Future<MutualPairingSession> establish({
    required DeviceIdentity localIdentity,
    required KeyPair localEphemeral,
    required List<int> localEphemeralPublic,
    required List<int> remoteIdentityPublic,
    required List<int> remoteEphemeralPublic,
    required List<int> transcriptBytes,
    required List<int> localSignature,
    required List<int> remoteSignature,
    required bool isInitiator,
  }) async {
    final localOk = await DeviceIdentity.verify(
      publicKeyBytes: localIdentity.publicKeyBytes,
      message: transcriptBytes,
      signatureBytes: localSignature,
    );
    final remoteOk = await DeviceIdentity.verify(
      publicKeyBytes: remoteIdentityPublic,
      message: transcriptBytes,
      signatureBytes: remoteSignature,
    );
    if (!localOk || !remoteOk) {
      throw StateError('Mutual authentication failed.');
    }
    final shared = await _x.sharedSecretKey(
      keyPair: localEphemeral,
      remotePublicKey: SimplePublicKey(
        remoteEphemeralPublic,
        type: KeyPairType.x25519,
      ),
    );
    final transcriptHash = await Sha256().hash(transcriptBytes);
    Future<SecretKey> dirKey(String label) => _hkdf.deriveKey(
          secretKey: shared,
          nonce: transcriptHash.bytes,
          info: utf8.encode('TurboDrop/v1/$label'),
        );
    final initiatorKey = await dirKey('initiator-to-responder');
    final responderKey = await dirKey('responder-to-initiator');
    final sessionId = base64Url
        .encode(transcriptHash.bytes.take(12).toList())
        .replaceAll('=', '');
    return MutualPairingSession._(
      sessionId,
      isInitiator ? initiatorKey : responderKey,
      isInitiator ? responderKey : initiatorKey,
    );
  }

  /// AEAD chunk: nonce = direction counter (never repeats per key),
  /// AAD binds session + file + chunk index.
  Future<SealedChunk> sealChunk({
    required String fileId,
    required int chunkIndex,
    required List<int> plaintext,
  }) async {
    _validateChunk(fileId, chunkIndex);
    final counter = _sendCounter++;
    final nonce = List<int>.filled(12, 0);
    for (var i = 0; i < 8; i++) {
      nonce[11 - i] = (counter >> (8 * i)) & 0xff;
    }
    final box = await _aead.encrypt(
      plaintext,
      secretKey: _sendKey,
      nonce: nonce,
      aad: _aad(fileId, chunkIndex),
    );
    return SealedChunk(
      counter: counter,
      cipherText: box.cipherText,
      mac: box.mac.bytes,
    );
  }

  Future<List<int>> openChunk({
    required String fileId,
    required int chunkIndex,
    required SealedChunk sealed,
  }) async {
    _validateChunk(fileId, chunkIndex);
    final replayKey = '$fileId/$chunkIndex/${sealed.counter}';
    if (_seenChunks.contains(replayKey)) {
      throw StateError('Replayed chunk rejected.');
    }
    final nonce = List<int>.filled(12, 0);
    for (var i = 0; i < 8; i++) {
      nonce[11 - i] = (sealed.counter >> (8 * i)) & 0xff;
    }
    final plain = await _aead.decrypt(
      SecretBox(sealed.cipherText, nonce: nonce, mac: Mac(sealed.mac)),
      secretKey: _receiveKey,
      aad: _aad(fileId, chunkIndex),
    );
    _seenChunks.add(replayKey);
    return plain;
  }

  List<int> _aad(String fileId, int chunkIndex) =>
      utf8.encode('TurboDrop/v1/chunk/$sessionId/$fileId/$chunkIndex');

  static void _validateChunk(String fileId, int chunkIndex) {
    if (fileId.isEmpty ||
        fileId.length > 96 ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(fileId) ||
        chunkIndex < 0) {
      throw ArgumentError('Invalid chunk context.');
    }
  }
}

class SealedChunk {
  const SealedChunk({
    required this.counter,
    required this.cipherText,
    required this.mac,
  });
  final int counter;
  final List<int> cipherText;
  final List<int> mac;
}

class TrustedDevice {
  const TrustedDevice({
    required this.deviceId,
    required this.name,
    required this.identityPublicKey,
    required this.fingerprint,
    required this.trustedAt,
    required this.lastSeenAt,
  });
  final String deviceId;
  final String name;
  final List<int> identityPublicKey;
  final String fingerprint;
  final DateTime trustedAt;
  final DateTime lastSeenAt;

  Map<String, Object?> toJson() => {
        'deviceId': deviceId,
        'name': name,
        'id': base64Url.encode(identityPublicKey),
        'fingerprint': fingerprint,
        'trustedAt': trustedAt.toUtc().toIso8601String(),
        'lastSeenAt': lastSeenAt.toUtc().toIso8601String(),
      };

  static TrustedDevice fromJson(Map<String, dynamic> j) => TrustedDevice(
        deviceId: j['deviceId'] as String,
        name: j['name'] as String,
        identityPublicKey: base64Url.decode(j['id'] as String),
        fingerprint: j['fingerprint'] as String,
        trustedAt: DateTime.parse(j['trustedAt'] as String),
        lastSeenAt: DateTime.parse(j['lastSeenAt'] as String),
      );
}

/// Saved trust: only after mutual auth AND explicit user confirmation of
/// the fingerprint. Revocation is instant; a changed identity key for a
/// known deviceId is blocked, never silently re-trusted.
class TrustedDeviceStore {
  TrustedDeviceStore({DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;
  final DateTime Function() _clock;
  final Map<String, TrustedDevice> _byId = {};

  List<TrustedDevice> get devices =>
      List<TrustedDevice>.unmodifiable(_byId.values);

  Future<TrustedDevice> trust({
    required String deviceId,
    required String name,
    required List<int> identityPublicKey,
    required bool userConfirmedFingerprint,
    required bool mutualAuthVerified,
  }) async {
    if (!userConfirmedFingerprint || !mutualAuthVerified) {
      throw StateError('Trust requires mutual auth + user confirmation.');
    }
    if (deviceId.isEmpty || deviceId.length > 128 || name.trim().isEmpty) {
      throw ArgumentError('Invalid trusted device.');
    }
    final existing = _byId[deviceId];
    if (existing != null &&
        !_bytesEqual(existing.identityPublicKey, identityPublicKey)) {
      throw StateError(
        'Identity key changed for known device; blocked pending review.',
      );
    }
    final now = _clock();
    final device = TrustedDevice(
      deviceId: deviceId,
      name: name.trim(),
      identityPublicKey: List<int>.unmodifiable(identityPublicKey),
      fingerprint: await DeviceIdentity.fingerprintOf(identityPublicKey),
      trustedAt: existing?.trustedAt ?? now,
      lastSeenAt: now,
    );
    _byId[deviceId] = device;
    return device;
  }

  bool isTrusted(String deviceId, List<int> identityPublicKey) {
    final d = _byId[deviceId];
    return d != null && _bytesEqual(d.identityPublicKey, identityPublicKey);
  }

  bool revoke(String deviceId) => _byId.remove(deviceId) != null;

  String encode() => jsonEncode({
        'v': 1,
        'devices': [for (final d in _byId.values) d.toJson()],
      });

  static TrustedDeviceStore decode(String raw, {DateTime Function()? clock}) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic> || decoded['v'] != 1) {
      throw const FormatException('Corrupt trust store.');
    }
    final store = TrustedDeviceStore(clock: clock);
    for (final item in decoded['devices'] as List) {
      final d = TrustedDevice.fromJson(item as Map<String, dynamic>);
      if (d.identityPublicKey.length != 32) {
        throw const FormatException('Corrupt trust store.');
      }
      store._byId[d.deviceId] = d;
    }
    return store;
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}