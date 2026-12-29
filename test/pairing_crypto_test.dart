import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/pairing_crypto.dart';

void main() {
  test('PSK transcript proofs bind both peers to the same handshake', () async {
    final secret = SecretKey(List<int>.generate(32, (i) => i + 11));
    final transcript = 'TurboDrop/v1/handshake/client/upload_1/pub/nonce';
    final proof = await TurboDropPairingCrypto.createTranscriptProof(
      secretKey: secret,
      transcript: transcript,
    );
    final repeated = await TurboDropPairingCrypto.createTranscriptProof(
      secretKey: secret,
      transcript: transcript,
    );
    final altered = await TurboDropPairingCrypto.createTranscriptProof(
      secretKey: secret,
      transcript: '$transcript/altered',
    );
    expect(proof, repeated);
    expect(proof, isNot(altered));
    expect(base64Url.decode(proof), hasLength(32));
  });

  test('X25519 peers derive the same 256-bit session key', () async {
    final alice = await TurboDropPairingCrypto.createEphemeralKey();
    final bob = await TurboDropPairingCrypto.createEphemeralKey();
    final salt = List<int>.generate(32, (i) => i + 1);

    final aliceKey = await alice.derivePeerSessionKey(
      remotePublicKey: bob.publicKey,
      salt: salt,
      sessionContext: 'test-session-01',
    );
    final bobKey = await bob.derivePeerSessionKey(
      remotePublicKey: alice.publicKey,
      salt: salt,
      sessionContext: 'test-session-01',
    );

    expect(await aliceKey.extractBytes(), await bobKey.extractBytes());
    expect((await aliceKey.extractBytes()).length, 32);
  });

  test('AEAD chunk round-trip authenticates transfer and chunk context', () async {
    final sender = await TurboDropPairingCrypto.createEphemeralKey();
    final receiver = await TurboDropCryptoTestPeer.create();
    final sessionKey = await receiver.deriveFor(sender);
    final payload = List<int>.generate(64 * 1024, (i) => (i * 37) & 0xff);

    final encrypted = await TurboDropPairingCrypto.encryptChunk(
      sessionKey: sessionKey,
      plaintext: payload,
      transferId: 'transfer_123',
      chunkIndex: 7,
    );
    final clear = await TurboDropPairingCrypto.decryptChunk(
      sessionKey: sessionKey,
      encrypted: encrypted,
      transferId: 'transfer_123',
      chunkIndex: 7,
    );

    expect(clear, payload);
    expect(encrypted.cipherText, isNot(payload));
  });

  test('AEAD rejects ciphertext, chunk index, and transfer identity tampering', () async {
    final a = await TurboDropPairingCrypto.createEphemeralKey();
    final b = await TurboDropPairingCrypto.createEphemeralKey();
    final salt = List<int>.generate(32, (i) => 255 - i);
    final keyA = await a.derivePeerSessionKey(
      remotePublicKey: b.publicKey,
      salt: salt,
      sessionContext: 'integrity-test',
    );
    final keyB = await b.derivePeerSessionKey(
      remotePublicKey: a.publicKey,
      salt: salt,
      sessionContext: 'integrity-test',
    );
    final encrypted = await TurboDropPairingCrypto.encryptChunk(
      sessionKey: keyA,
      plaintext: [1, 2, 3, 4, 5],
      transferId: 'upload_a',
      chunkIndex: 0,
    );

    await expectLater(
      TurboDropPairingCrypto.decryptChunk(
        sessionKey: keyB,
        encrypted: EncryptedTransferChunk(
          nonce: encrypted.nonce,
          cipherText: [...encrypted.cipherText]..[0] ^= 1,
          mac: encrypted.mac,
        ),
        transferId: 'upload_a',
        chunkIndex: 0,
      ),
      throwsA(anything),
    );
    await expectLater(
      TurboDropPairingCrypto.decryptChunk(
        sessionKey: keyB,
        encrypted: encrypted,
        transferId: 'upload_a',
        chunkIndex: 1,
      ),
      throwsA(anything),
    );
    await expectLater(
      TurboDropPairingCrypto.decryptChunk(
        sessionKey: keyB,
        encrypted: encrypted,
        transferId: 'upload_b',
        chunkIndex: 0,
      ),
      throwsA(anything),
    );
  });

  test('ChaCha20-Poly1305 fast cipher round-trips and binds cipher in AAD', () async {
    final key = SecretKey(List<int>.generate(32, (i) => i + 5));
    final payload = List<int>.generate(128 * 1024, (i) => (i * 13) & 0xff);
    final encrypted = await TurboDropPairingCrypto.encryptChunk(
      sessionKey: key,
      plaintext: payload,
      transferId: 'fast_cipher',
      chunkIndex: 3,
      cipher: TurboChunkCipher.chacha20Poly1305,
    );
    final clear = await TurboDropPairingCrypto.decryptChunk(
      sessionKey: key,
      encrypted: encrypted,
      transferId: 'fast_cipher',
      chunkIndex: 3,
      cipher: TurboChunkCipher.chacha20Poly1305,
    );
    expect(clear, payload);
    expect(encrypted.nonce, hasLength(12));
    expect(encrypted.mac, hasLength(16));
    // Reinterpreting the chunk under AES-GCM must fail authentication.
    await expectLater(
      TurboDropPairingCrypto.decryptChunk(
        sessionKey: key,
        encrypted: encrypted,
        transferId: 'fast_cipher',
        chunkIndex: 3,
        cipher: TurboChunkCipher.aes256Gcm,
      ),
      throwsA(anything),
    );
    expect(
      TurboChunkCipher.fromWireName('chacha20-poly1305'),
      TurboChunkCipher.chacha20Poly1305,
    );
    expect(TurboChunkCipher.fromWireName('rot13'), isNull);
  });

  test('each encrypted chunk receives a fresh 96-bit nonce', () async {
    final a = await TurboDropPairingCrypto.createEphemeralKey();
    final b = await TurboDropCryptoTestPeer.create();
    final key = await b.deriveFor(a);
    final first = await TurboDropPairingCrypto.encryptChunk(
      sessionKey: key,
      plaintext: [1],
      transferId: 'nonce_test',
      chunkIndex: 0,
    );
    final second = await TurboDropPairingCrypto.encryptChunk(
      sessionKey: key,
      plaintext: [2],
      transferId: 'nonce_test',
      chunkIndex: 1,
    );

    expect(first.nonce, hasLength(12));
    expect(second.nonce, hasLength(12));
    expect(first.nonce, isNot(second.nonce));
  });

  test('rejects malformed key and chunk context before crypto operations', () async {
    final a = await TurboDropPairingCrypto.createEphemeralKey();
    await expectLater(
      a.derivePeerSessionKey(
        remotePublicKey: [1, 2, 3],
        salt: List<int>.filled(32, 0),
        sessionContext: 'bad',
      ),
      throwsArgumentError,
    );
    await expectLater(
      TurboDropPairingCrypto.encryptChunk(
        sessionKey: SecretKey(List<int>.filled(32, 7)),
        plaintext: [1],
        transferId: '../bad',
        chunkIndex: 0,
      ),
      throwsArgumentError,
    );
  });
}

/// Small helper to keep the test setup symmetric without exporting raw keys.
class TurboDropCryptoTestPeer {
  TurboDropCryptoTestPeer._(this.key);

  final TurboDropEphemeralKey key;

  static Future<TurboDropCryptoTestPeer> newPeer() async =>
      TurboDropCryptoTestPeer._(
        await TurboDropPairingCrypto.createEphemeralKey(),
      );

  static Future<TurboDropCryptoTestPeer> create() async =>
      newPeer();

  Future<SecretKey> deriveFor(TurboDropEphemeralKey peer) async =>
      key.derivePeerSessionKey(
        remotePublicKey: peer.publicKey,
        salt: List<int>.generate(32, (i) => i + 3),
        sessionContext: 'unit-test',
      );
}
