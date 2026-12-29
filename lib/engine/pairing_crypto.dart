import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

/// Ephemeral X25519 key agreement and authenticated chunk encryption.
///
/// This module is the cryptographic foundation for the native TurboDrop
/// pairing protocol. Callers must authenticate the QR/bootstrap transcript
/// before trusting a remote public key.
/// Authenticated chunk cipher negotiated during the native handshake.
///
/// ChaCha20-Poly1305 is the fast native default: on phones without AES
/// acceleration exposed to Dart it measured several times faster than the
/// pure-Dart AES-GCM path, while keeping the same AEAD security properties
/// (256-bit key, 96-bit random nonce, 128-bit tag, AAD binding). AES-256-GCM
/// remains for the browser portal (WebCrypto) and older native peers.
enum TurboChunkCipher {
  chacha20Poly1305('chacha20-poly1305'),
  aes256Gcm('aes-256-gcm');

  const TurboChunkCipher(this.wireName);
  final String wireName;

  static TurboChunkCipher? fromWireName(String value) {
    for (final cipher in values) {
      if (cipher.wireName == value) return cipher;
    }
    return null;
  }
}

class TurboDropPairingCrypto {
  TurboDropPairingCrypto._();

  static final X25519 _x25519 = X25519();
  static final Hkdf _hkdf = Hkdf(hmac: Hmac.sha256(), outputLength: 32);
  static final AesGcm _aesGcm = AesGcm.with256bits();
  static final Chacha20 _chacha = Chacha20.poly1305Aead();

  static Cipher _cipherFor(TurboChunkCipher cipher) => switch (cipher) {
    TurboChunkCipher.chacha20Poly1305 => _chacha,
    TurboChunkCipher.aes256Gcm => _aesGcm,
  };
  static final Random _secureRandom = Random.secure();

  /// HMAC-SHA256 proof for a pairing or key-exchange transcript.
  /// The shared secret is never sent over the transport.
  static Future<String> createTranscriptProof({
    required SecretKey secretKey,
    required String transcript,
  }) async {
    if (transcript.isEmpty || transcript.length > 4096) {
      throw ArgumentError('Invalid authenticated transcript.');
    }
    final mac = await Hmac.sha256().calculateMac(
      utf8.encode(transcript),
      secretKey: secretKey,
    );
    return base64Url.encode(mac.bytes);
  }

  static Future<TurboDropEphemeralKey> createEphemeralKey() async {
    final pair = await _x25519.newKeyPair();
    final publicKey = await pair.extractPublicKey();
    return TurboDropEphemeralKey._(pair, publicKey.bytes);
  }

  static Future<SecretKey> deriveSessionKey({
    required KeyPair localKeyPair,
    required List<int> remotePublicKey,
    required List<int> salt,
    required String sessionContext,
  }) async {
    if (remotePublicKey.length != 32 ||
        salt.length < 16 ||
        sessionContext.isEmpty ||
        sessionContext.length > 256) {
      throw ArgumentError('Invalid X25519 session parameters.');
    }
    final remote = SimplePublicKey(remotePublicKey, type: KeyPairType.x25519);
    final shared = await _x25519.sharedSecretKey(
      keyPair: localKeyPair,
      remotePublicKey: remote,
    );
    // RFC 7748 small-order check: an all-zero shared secret means the
    // peer public key was a low-order point; fail closed instead of
    // deriving a predictable session key.
    final sharedBytes = await shared.extractBytes();
    if (sharedBytes.every((byte) => byte == 0)) {
      throw const FormatException('X25519 small-order public key rejected.');
    }
    return _hkdf.deriveKey(
      secretKey: shared,
      nonce: salt,
      info: utf8.encode('TurboDrop/v1/session/$sessionContext'),
    );
  }

  static Future<EncryptedTransferChunk> encryptChunk({
    required SecretKey sessionKey,
    required List<int> plaintext,
    required String transferId,
    required int chunkIndex,
    TurboChunkCipher cipher = TurboChunkCipher.aes256Gcm,
  }) async {
    _validateChunkContext(transferId, chunkIndex);
    final nonce = List<int>.generate(
      12,
      (_) => _secureRandom.nextInt(256),
      growable: false,
    );
    final box = await _cipherFor(cipher).encrypt(
      plaintext,
      secretKey: sessionKey,
      nonce: nonce,
      aad: _chunkAad(transferId, chunkIndex, cipher),
    );
    return EncryptedTransferChunk(
      nonce: List<int>.unmodifiable(box.nonce),
      cipherText: List<int>.unmodifiable(box.cipherText),
      mac: List<int>.unmodifiable(box.mac.bytes),
    );
  }

  static Future<List<int>> decryptChunk({
    required SecretKey sessionKey,
    required EncryptedTransferChunk encrypted,
    required String transferId,
    required int chunkIndex,
    TurboChunkCipher cipher = TurboChunkCipher.aes256Gcm,
  }) async {
    _validateChunkContext(transferId, chunkIndex);
    if (encrypted.nonce.length != 12 || encrypted.mac.length != 16) {
      throw const FormatException('Invalid AEAD nonce or tag length.');
    }
    return _cipherFor(cipher).decrypt(
      SecretBox(
        encrypted.cipherText,
        nonce: encrypted.nonce,
        mac: Mac(encrypted.mac),
      ),
      secretKey: sessionKey,
      aad: _chunkAad(transferId, chunkIndex, cipher),
    );
  }

  static List<int> _chunkAad(
    String transferId,
    int chunkIndex, [
    TurboChunkCipher cipher = TurboChunkCipher.aes256Gcm,
  ]) => utf8.encode(
    cipher == TurboChunkCipher.aes256Gcm
        ? 'TurboDrop/v1/chunk/$transferId/$chunkIndex'
        : 'TurboDrop/v3/chunk/${cipher.wireName}/$transferId/$chunkIndex',
  );

  static void _validateChunkContext(String transferId, int chunkIndex) {
    if (transferId.isEmpty ||
        transferId.length > 96 ||
        !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(transferId) ||
        chunkIndex < 0 ||
        chunkIndex > 20479) {
      throw ArgumentError('Invalid transfer chunk context.');
    }
  }
}

class TurboDropEphemeralKey {
  const TurboDropEphemeralKey._(this.keyPair, this.publicKey);

  final KeyPair keyPair;
  final List<int> publicKey;

  Future<SecretKey> derivePeerSessionKey({
    required List<int> remotePublicKey,
    required List<int> salt,
    required String sessionContext,
  }) {
    return TurboDropPairingCrypto.deriveSessionKey(
      localKeyPair: keyPair,
      remotePublicKey: remotePublicKey,
      salt: salt,
      sessionContext: sessionContext,
    );
  }
}

class EncryptedTransferChunk {
  const EncryptedTransferChunk({
    required this.nonce,
    required this.cipherText,
    required this.mac,
  });

  final List<int> nonce;
  final List<int> cipherText;
  final List<int> mac;
}
