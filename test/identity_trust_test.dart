import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/identity_trust.dart';

void main() {
  group('points 1-5 identity pairing trust', () {
    test('fingerprint is stable, grouped and key-specific', () async {
      final a = await DeviceIdentity.generateEphemeralForTest();
      final b = await DeviceIdentity.generateEphemeralForTest();
      expect(
        a.fingerprint,
        await DeviceIdentity.fingerprintOf(a.publicKeyBytes),
      );
      expect(a.fingerprint.split('-'), hasLength(5));
      expect(a.fingerprint, isNot(b.fingerprint));
    });

    test('QR bootstrap round-trips, expires and holds no secret', () async {
      final id = await DeviceIdentity.generateEphemeralForTest();
      final boot = PairingBootstrap(
        identityPublicKey: id.publicKeyBytes,
        ephemeralPublicKey: List<int>.filled(32, 7),
        ticket: 'ticket-abc',
        host: '192.168.1.5',
        port: 53318,
        capabilities: const ['wifi-direct', '20ch'],
        expiresAt: DateTime.now().add(const Duration(seconds: 60)),
      );
      final decoded = PairingBootstrap.decode(boot.encode());
      expect(decoded.ticket, 'ticket-abc');
      expect(decoded.capabilities, contains('20ch'));
      expect(
        () => PairingBootstrap.decode(
          boot.encode(),
          now: DateTime.now().add(const Duration(minutes: 2)),
        ),
        throwsFormatException,
      );
      expect(() => PairingBootstrap.decode('garbage'), throwsFormatException);
    });

    Future<(MutualPairingSession, MutualPairingSession)> pair() async {
      final alice = await DeviceIdentity.generateEphemeralForTest();
      final bob = await DeviceIdentity.generateEphemeralForTest();
      final x = X25519();
      final aEph = await x.newKeyPair();
      final bEph = await x.newKeyPair();
      final aPub = (await aEph.extractPublicKey()).bytes;
      final bPub = (await bEph.extractPublicKey()).bytes;
      final transcript = MutualPairingSession.transcript(
        initiatorIdentity: alice.publicKeyBytes,
        responderIdentity: bob.publicKeyBytes,
        initiatorEphemeral: aPub,
        responderEphemeral: bPub,
        ticket: 'ticket-abc',
        initiatorNonce: MutualPairingSession.freshNonce(),
        responderNonce: MutualPairingSession.freshNonce(),
      );
      final aSig = await alice.sign(transcript);
      final bSig = await bob.sign(transcript);
      final aSession = await MutualPairingSession.establish(
        localIdentity: alice,
        localEphemeral: aEph,
        localEphemeralPublic: aPub,
        remoteIdentityPublic: bob.publicKeyBytes,
        remoteEphemeralPublic: bPub,
        transcriptBytes: transcript,
        localSignature: aSig,
        remoteSignature: bSig,
        isInitiator: true,
      );
      final bSession = await MutualPairingSession.establish(
        localIdentity: bob,
        localEphemeral: bEph,
        localEphemeralPublic: bPub,
        remoteIdentityPublic: alice.publicKeyBytes,
        remoteEphemeralPublic: aPub,
        transcriptBytes: transcript,
        localSignature: bSig,
        remoteSignature: aSig,
        isInitiator: false,
      );
      return (aSession, bSession);
    }

    test('mutual auth derives mirror directional keys; chunks flow both ways',
        () async {
      final (a, b) = await pair();
      expect(a.sessionId, b.sessionId);
      final sealed = await a.sealChunk(
        fileId: 'file1',
        chunkIndex: 0,
        plaintext: [1, 2, 3],
      );
      expect(
        await b.openChunk(fileId: 'file1', chunkIndex: 0, sealed: sealed),
        [1, 2, 3],
      );
      final back = await b.sealChunk(
        fileId: 'file1',
        chunkIndex: 1,
        plaintext: [9],
      );
      expect(
        await a.openChunk(fileId: 'file1', chunkIndex: 1, sealed: back),
        [9],
      );
    });

    test('tampered byte, wrong chunk binding and replay are rejected',
        () async {
      final (a, b) = await pair();
      final sealed = await a.sealChunk(
        fileId: 'file1',
        chunkIndex: 0,
        plaintext: [1, 2, 3],
      );
      final tampered = SealedChunk(
        counter: sealed.counter,
        cipherText: [sealed.cipherText.first ^ 1, ...sealed.cipherText.skip(1)],
        mac: sealed.mac,
      );
      await expectLater(
        b.openChunk(fileId: 'file1', chunkIndex: 0, sealed: tampered),
        throwsA(anything),
      );
      await expectLater(
        b.openChunk(fileId: 'file1', chunkIndex: 5, sealed: sealed),
        throwsA(anything),
      );
      await b.openChunk(fileId: 'file1', chunkIndex: 0, sealed: sealed);
      await expectLater(
        b.openChunk(fileId: 'file1', chunkIndex: 0, sealed: sealed),
        throwsStateError,
      );
    });

    test('MITM signature over swapped transcript fails', () async {
      final alice = await DeviceIdentity.generateEphemeralForTest();
      final mallory = await DeviceIdentity.generateEphemeralForTest();
      final x = X25519();
      final aEph = await x.newKeyPair();
      final mEph = await x.newKeyPair();
      final aPub = (await aEph.extractPublicKey()).bytes;
      final mPub = (await mEph.extractPublicKey()).bytes;
      final transcript = MutualPairingSession.transcript(
        initiatorIdentity: alice.publicKeyBytes,
        responderIdentity: mallory.publicKeyBytes,
        initiatorEphemeral: aPub,
        responderEphemeral: mPub,
        ticket: 't',
        initiatorNonce: MutualPairingSession.freshNonce(),
        responderNonce: MutualPairingSession.freshNonce(),
      );
      // Mallory signs a different transcript (swapped ephemeral).
      final forged = MutualPairingSession.transcript(
        initiatorIdentity: alice.publicKeyBytes,
        responderIdentity: mallory.publicKeyBytes,
        initiatorEphemeral: mPub,
        responderEphemeral: aPub,
        ticket: 't',
        initiatorNonce: MutualPairingSession.freshNonce(),
        responderNonce: MutualPairingSession.freshNonce(),
      );
      await expectLater(
        MutualPairingSession.establish(
          localIdentity: alice,
          localEphemeral: aEph,
          localEphemeralPublic: aPub,
          remoteIdentityPublic: mallory.publicKeyBytes,
          remoteEphemeralPublic: mPub,
          transcriptBytes: transcript,
          localSignature: await alice.sign(transcript),
          remoteSignature: await mallory.sign(forged),
          isInitiator: true,
        ),
        throwsStateError,
      );
    });

    test('trust needs confirmation, revokes instantly, blocks key change',
        () async {
      final id = await DeviceIdentity.generateEphemeralForTest();
      final other = await DeviceIdentity.generateEphemeralForTest();
      final store = TrustedDeviceStore();
      await expectLater(
        store.trust(
          deviceId: 'phone1',
          name: 'Phone',
          identityPublicKey: id.publicKeyBytes,
          userConfirmedFingerprint: false,
          mutualAuthVerified: true,
        ),
        throwsStateError,
      );
      await store.trust(
        deviceId: 'phone1',
        name: 'Phone',
        identityPublicKey: id.publicKeyBytes,
        userConfirmedFingerprint: true,
        mutualAuthVerified: true,
      );
      expect(store.isTrusted('phone1', id.publicKeyBytes), isTrue);
      await expectLater(
        store.trust(
          deviceId: 'phone1',
          name: 'Phone',
          identityPublicKey: other.publicKeyBytes,
          userConfirmedFingerprint: true,
          mutualAuthVerified: true,
        ),
        throwsStateError,
      );
      final restored = TrustedDeviceStore.decode(store.encode());
      expect(restored.isTrusted('phone1', id.publicKeyBytes), isTrue);
      expect(store.revoke('phone1'), isTrue);
      expect(store.isTrusted('phone1', id.publicKeyBytes), isFalse);
    });
  });
}