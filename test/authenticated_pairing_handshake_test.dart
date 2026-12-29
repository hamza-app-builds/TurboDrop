import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/authenticated_pairing_handshake.dart';
import 'package:turbodrop/engine/device_identity.dart';
import 'package:turbodrop/engine/device_trust_store.dart';

class _MemoryStorage implements SecureIdentityStorage {
  final Map<String, String> values = {};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  test('trusted Ed25519 signatures bind both ephemeral keys and session context', () async {
    final storageA = _MemoryStorage();
    final storageB = _MemoryStorage();
    final identityA = await DeviceIdentityStore(storage: storageA).loadOrCreate();
    final identityB = await DeviceIdentityStore(storage: storageB).loadOrCreate();
    final trustA = DeviceTrustStore(storage: storageA);
    final trustB = DeviceTrustStore(storage: storageB);
    await trustA.trustPeer(publicKey: identityB.publicKey, deviceName: 'B');
    await trustB.trustPeer(publicKey: identityA.publicKey, deviceName: 'A');

    final x25519 = X25519();
    final ephemeralA = await x25519.newKeyPair();
    final ephemeralB = await x25519.newKeyPair();
    final pubA = (await ephemeralA.extractPublicKey()).bytes;
    final pubB = (await ephemeralB.extractPublicKey()).bytes;
    final transcript = AuthenticatedPairingTranscript(
      sessionId: 'session-123',
      initiatorDeviceId: identityA.deviceId,
      responderDeviceId: identityB.deviceId,
      initiatorEphemeralPublicKey: pubA,
      responderEphemeralPublicKey: pubB,
      challenge: List<int>.generate(32, (i) => i),
    );

    final signedA = await PairingHandshakeAuthenticator.sign(
      transcript: transcript,
      identity: identityA,
    );
    final signedB = await PairingHandshakeAuthenticator.sign(
      transcript: transcript,
      identity: identityB,
    );
    expect(
      await PairingHandshakeAuthenticator.verify(
        signed: signedA,
        expectedSignerDeviceId: identityA.deviceId,
        trustStore: trustB,
      ),
      isTrue,
    );
    expect(
      await PairingHandshakeAuthenticator.verify(
        signed: signedB,
        expectedSignerDeviceId: identityB.deviceId,
        trustStore: trustA,
      ),
      isTrue,
    );

    final keyA = await PairingHandshakeAuthenticator.deriveSessionKey(
      localEphemeralKeyPair: ephemeralA,
      remoteEphemeralPublicKey: pubB,
      transcript: transcript,
    );
    final keyB = await PairingHandshakeAuthenticator.deriveSessionKey(
      localEphemeralKeyPair: ephemeralB,
      remoteEphemeralPublicKey: pubA,
      transcript: transcript,
    );
    expect(
      base64Encode(await keyA.extractBytes()),
      base64Encode(await keyB.extractBytes()),
    );

    final substituted = AuthenticatedPairingTranscript(
      sessionId: 'attacker-session',
      initiatorDeviceId: identityA.deviceId,
      responderDeviceId: identityB.deviceId,
      initiatorEphemeralPublicKey: pubA,
      responderEphemeralPublicKey: pubB,
      challenge: List<int>.generate(32, (i) => i),
    );
    final tampered = SignedPairingTranscript(
      transcript: substituted,
      signerDeviceId: signedB.signerDeviceId,
      signature: signedB.signature,
    );
    expect(
      await PairingHandshakeAuthenticator.verify(
        signed: tampered,
        expectedSignerDeviceId: identityB.deviceId,
        trustStore: trustA,
      ),
      isFalse,
    );
    expect(
      await PairingHandshakeAuthenticator.verify(
        signed: signedB,
        expectedSignerDeviceId: identityA.deviceId,
        trustStore: trustA,
      ),
      isFalse,
    );
  });

  test('revoked identity cannot authenticate a handshake', () async {
    final storage = _MemoryStorage();
    final identity = await DeviceIdentityStore(storage: storage).loadOrCreate();
    final trust = DeviceTrustStore(storage: storage);
    await trust.trustPeer(publicKey: identity.publicKey, deviceName: 'peer');
    final transcript = AuthenticatedPairingTranscript(
      sessionId: 'session',
      initiatorDeviceId: identity.deviceId,
      responderDeviceId: 'td1:other',
      initiatorEphemeralPublicKey: List<int>.filled(32, 1),
      responderEphemeralPublicKey: List<int>.filled(32, 2),
      challenge: List<int>.filled(16, 3),
    );
    final signed = await PairingHandshakeAuthenticator.sign(
      transcript: transcript,
      identity: identity,
    );
    await trust.revokePeer(identity.deviceId);
    expect(
      await PairingHandshakeAuthenticator.verify(
        signed: signed,
        expectedSignerDeviceId: identity.deviceId,
        trustStore: trust,
      ),
      isFalse,
    );
  });
}
