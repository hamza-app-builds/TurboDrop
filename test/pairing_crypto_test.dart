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

  test('concurrent X25519/HKDF sessions derive matching keys per peer', () async {
    final pairs = await Future.wait(List.generate(12, (_) async {
      final left = await TurboDropPairingCrypto.createEphemeralKey();
      final right = await TurboDropPairingCrypto.createEphemeralKey();
      final salt = List<int>.generate(32, (i) => i + 1);
      final leftKey = left.derivePeerSessionKey(
        remotePublicKey: right.publicKey,
        salt: salt,
        sessionContext: 'concurrent-session',
      );
      final rightKey = right.derivePeerSessionKey(
        remotePublicKey: left.publicKey,
        salt: salt,
        sessionContext: 'concurrent-session',
      );
      final keys = await Future.wait([leftKey, rightKey]);
      return [await keys[0].extractBytes(), await keys[1].extractBytes()];
    }));
    for (final pair in pairs) {
      expect(pair[0], pair[1]);
      expect(pair[0], hasLength(32));
    }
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
