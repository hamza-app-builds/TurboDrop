import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'device_identity.dart';
import 'device_trust_store.dart';

/// Canonical, signed description of both parties and both ephemeral X25519
/// keys. The signature binds the key exchange to the durable device identity,
/// preventing an unauthenticated network peer from substituting its key.
class AuthenticatedPairingTranscript {
  AuthenticatedPairingTranscript({
    required this.sessionId,
    required this.initiatorDeviceId,
    required this.responderDeviceId,
    required List<int> initiatorEphemeralPublicKey,
    required List<int> responderEphemeralPublicKey,
    required List<int> challenge,
  })  : initiatorEphemeralPublicKey =
            List<int>.unmodifiable(initiatorEphemeralPublicKey),
        responderEphemeralPublicKey =
            List<int>.unmodifiable(responderEphemeralPublicKey),
        challenge = List<int>.unmodifiable(challenge) {
    if (sessionId.isEmpty ||
        sessionId.length > 128 ||
        initiatorDeviceId.isEmpty ||
        responderDeviceId.isEmpty ||
        initiatorDeviceId == responderDeviceId ||
        this.initiatorEphemeralPublicKey.length != 32 ||
        this.responderEphemeralPublicKey.length != 32 ||
        this.challenge.length < 16 ||
        this.challenge.length > 64) {
      throw ArgumentError('Invalid authenticated pairing transcript.');
    }
  }

  final String sessionId;
  final String initiatorDeviceId;
  final String responderDeviceId;
  final List<int> initiatorEphemeralPublicKey;
  final List<int> responderEphemeralPublicKey;
  final List<int> challenge;

  List<int> get canonicalBytes => utf8.encode(jsonEncode([
        'TurboDrop/v1/authenticated-pairing',
        sessionId,
        initiatorDeviceId,
        responderDeviceId,
        base64Encode(initiatorEphemeralPublicKey),
        base64Encode(responderEphemeralPublicKey),
        base64Encode(challenge),
      ]));
}

class SignedPairingTranscript {
  const SignedPairingTranscript({
    required this.transcript,
    required this.signerDeviceId,
    required this.signature,
  });

  final AuthenticatedPairingTranscript transcript;
  final String signerDeviceId;
  final List<int> signature;
}

/// Signs and verifies the complete ephemeral-key exchange using persistent
/// Ed25519 identities and the explicit, revocable peer trust store.
class PairingHandshakeAuthenticator {
  PairingHandshakeAuthenticator._();

  static Future<SignedPairingTranscript> sign({
    required AuthenticatedPairingTranscript transcript,
    required TurboDropDeviceIdentity identity,
  }) async {
    if (identity.deviceId != transcript.initiatorDeviceId &&
        identity.deviceId != transcript.responderDeviceId) {
      throw StateError('Signer is not a participant in this pairing.');
    }
    final signature = await identity.sign(transcript.canonicalBytes);
    return SignedPairingTranscript(
      transcript: transcript,
      signerDeviceId: identity.deviceId,
      signature: signature,
    );
  }

  static Future<bool> verify({
    required SignedPairingTranscript signed,
    required String expectedSignerDeviceId,
    required DeviceTrustStore trustStore,
  }) async {
    if (signed.signerDeviceId != expectedSignerDeviceId ||
        (expectedSignerDeviceId != signed.transcript.initiatorDeviceId &&
            expectedSignerDeviceId != signed.transcript.responderDeviceId)) {
      return false;
    }
    return trustStore.verifyPeerSignature(
      deviceId: expectedSignerDeviceId,
      transcript: signed.transcript.canonicalBytes,
      signature: signed.signature,
    );
  }

  /// Derives identical session keys on both peers only after both signatures
  /// have been verified by the caller. The transcript hash is the HKDF salt
  /// and context, binding the AEAD key to this exact peer pair and exchange.
  static Future<SecretKey> deriveSessionKey({
    required KeyPair localEphemeralKeyPair,
    required List<int> remoteEphemeralPublicKey,
    required AuthenticatedPairingTranscript transcript,
  }) async {
    if (remoteEphemeralPublicKey.length != 32) {
      throw ArgumentError('Invalid remote ephemeral public key.');
    }
    final remote = SimplePublicKey(
      remoteEphemeralPublicKey,
      type: KeyPairType.x25519,
    );
    final shared = await X25519().sharedSecretKey(
      keyPair: localEphemeralKeyPair,
      remotePublicKey: remote,
    );
    final contextHash = await Sha256().hash(transcript.canonicalBytes);
    return Hkdf(
      hmac: Hmac.sha256(),
      outputLength: 32,
    ).deriveKey(
      secretKey: shared,
      nonce: contextHash.bytes,
      info: utf8.encode('TurboDrop/v1/AEAD/session/${transcript.sessionId}'),
    );
  }
}
