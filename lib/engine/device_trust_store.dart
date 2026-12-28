import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'device_identity.dart';

/// A durable trust-on-first-use record. A record is useful only after the
/// application has shown its fingerprint to the user and obtained explicit
/// approval; storing a key is not itself proof that the first connection was
/// authentic.
class TrustedPeer {
  const TrustedPeer({
    required this.deviceId,
    required this.deviceName,
    required this.publicKey,
    required this.trustedAt,
    this.revokedAt,
  });

  final String deviceId;
  final String deviceName;
  final List<int> publicKey;
  final DateTime trustedAt;
  final DateTime? revokedAt;

  bool get isRevoked => revokedAt != null;

  Map<String, Object?> toJson() => {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'publicKey': base64Encode(publicKey),
        'trustedAt': trustedAt.toUtc().toIso8601String(),
        'revokedAt': revokedAt?.toUtc().toIso8601String(),
      };

  factory TrustedPeer.fromJson(Map<String, dynamic> json) {
    final publicKey = base64Decode((json['publicKey'] ?? '').toString());
    final trustedAt = DateTime.tryParse((json['trustedAt'] ?? '').toString());
    final revokedText = json['revokedAt']?.toString();
    final revokedAt = revokedText == null || revokedText.isEmpty
        ? null
        : DateTime.tryParse(revokedText);
    final deviceId = (json['deviceId'] ?? '').toString();
    if (publicKey.length != 32 ||
        trustedAt == null ||
        (revokedText != null && revokedText.isNotEmpty && revokedAt == null) ||
        deviceId != DeviceTrustStore.deviceIdFor(publicKey)) {
      throw const FormatException('Invalid trusted-peer record.');
    }
    return TrustedPeer(
      deviceId: deviceId,
      deviceName: (json['deviceName'] ?? '').toString(),
      publicKey: List<int>.unmodifiable(publicKey),
      trustedAt: trustedAt,
      revokedAt: revokedAt,
    );
  }
}

/// Encrypted-at-rest peer allow-list stored through the same Keystore/Keychain
/// adapter as the local device identity. Revocation is persistent and
/// signature checks fail closed for missing, malformed, or revoked records.
///
/// This class deliberately does not claim to complete the network handshake:
/// callers must verify the signed handshake transcript with
/// [verifyPeerSignature] before accepting a peer or deriving transfer keys.
class DeviceTrustStore {
  DeviceTrustStore({required SecureIdentityStorage storage})
      : _storage = storage;

  static const String storageKey = 'turbodrop.peer-trust.v1';

  final SecureIdentityStorage _storage;
  Future<List<TrustedPeer>>? _loaded;
  Future<void> _writeQueue = Future<void>.value();

  static String deviceIdFor(List<int> publicKey) {
    if (publicKey.length != 32) {
      throw ArgumentError.value(publicKey.length, 'publicKey.length');
    }
    return Sha256().hash(publicKey).then((digest) {
      final fingerprint = digest.bytes
          .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
          .join();
      return 'td1:$fingerprint';
    }) as String;
  }

  Future<List<TrustedPeer>> listPeers({bool includeRevoked = false}) async {
    final peers = await (_loaded ??= _readRecords());
    return List<TrustedPeer>.unmodifiable(
      peers.where((peer) => includeRevoked || !peer.isRevoked),
    );
  }

  Future<TrustedPeer> trustPeer({
    required List<int> publicKey,
    required String deviceName,
    DateTime? trustedAt,
  }) {
    return _serialize(() async {
      final peers = await (_loaded ??= _readRecords());
      final id = await _deviceIdFor(publicKey);
      final name = deviceName.trim();
      if (name.isEmpty || name.length > 128) {
        throw ArgumentError.value(deviceName, 'deviceName');
      }
      final peer = TrustedPeer(
        deviceId: id,
        deviceName: name,
        publicKey: List<int>.unmodifiable(publicKey),
        trustedAt: (trustedAt ?? DateTime.now()).toUtc(),
      );
      final index = peers.indexWhere((item) => item.deviceId == id);
      if (index < 0) {
        peers.add(peer);
      } else {
        // Calling trustPeer again is an explicit user re-approval and clears
        // an earlier revocation; silently replacing a different key is never
        // allowed because the ID is derived from the full public key.
        peers[index] = peer;
      }
      await _persist(peers);
      return peer;
    });
  }

  Future<bool> revokePeer(String deviceId, {DateTime? revokedAt}) {
    return _serialize(() async {
      final peers = await (_loaded ??= _readRecords());
      final index = peers.indexWhere((peer) => peer.deviceId == deviceId);
      if (index < 0) return false;
      final old = peers[index];
      if (old.isRevoked) return true;
      peers[index] = TrustedPeer(
        deviceId: old.deviceId,
        deviceName: old.deviceName,
        publicKey: old.publicKey,
        trustedAt: old.trustedAt,
        revokedAt: (revokedAt ?? DateTime.now()).toUtc(),
      );
      await _persist(peers);
      return true;
    });
  }

  Future<bool> isTrusted(String deviceId) async {
    final peers = await (_loaded ??= _readRecords());
    return peers.any((peer) => peer.deviceId == deviceId && !peer.isRevoked);
  }

  Future<bool> verifyPeerSignature({
    required String deviceId,
    required List<int> transcript,
    required List<int> signature,
  }) async {
    final peers = await (_loaded ??= _readRecords());
    TrustedPeer? peer;
    for (final candidate in peers) {
      if (candidate.deviceId == deviceId) {
        peer = candidate;
        break;
      }
    }
    if (peer == null || peer.isRevoked) return false;
    return DeviceIdentityStore.verifySignature(
      publicKey: peer.publicKey,
      message: transcript,
      signature: signature,
    );
  }

  Future<List<TrustedPeer>> _readRecords() async {
    final encoded = await _storage.read(storageKey);
    if (encoded == null || encoded.isEmpty) return <TrustedPeer>[];
    final decoded = jsonDecode(encoded);
    if (decoded is! List) {
      throw const FormatException('Peer trust store is not a list.');
    }
    return decoded
        .map((item) {
          if (item is! Map<String, dynamic>) {
            throw const FormatException('Invalid peer trust entry.');
          }
          return TrustedPeer.fromJson(item);
        })
        .toList(growable: true);
  }

  Future<void> _persist(List<TrustedPeer> peers) =>
      _storage.write(storageKey, jsonEncode(peers.map((p) => p.toJson()).toList()));

  Future<T> _serialize<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _writeQueue = _writeQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (error, stackTrace) {
        completer.completeError(error, stackTrace);
      }
    });
    return completer.future;
  }

  Future<String> _deviceIdFor(List<int> publicKey) async {
    if (publicKey.length != 32) {
      throw ArgumentError.value(publicKey.length, 'publicKey.length');
    }
    final digest = await Sha256().hash(publicKey);
    final fingerprint = digest.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return 'td1:$fingerprint';
  }
}
