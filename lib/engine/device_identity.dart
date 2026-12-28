import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Narrow storage contract keeps identity logic testable without mocking
/// platform channels.
abstract interface class SecureIdentityStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Production adapter: Android uses flutter_secure_storage's Keystore-backed
/// encryption and iOS uses Keychain. The Ed25519 seed is encrypted at rest,
/// then loaded into app memory when signing; it is not a non-exportable
/// hardware signing key and must not be described as such.
class FlutterSecureIdentityStorage implements SecureIdentityStorage {
  FlutterSecureIdentityStorage({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              iOptions: IOSOptions(
                accessibility: KeychainAccessibility.first_unlock_this_device,
              ),
            );

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) =>
      _storage.write(key: key, value: value);

  @override
  Future<void> delete(String key) => _storage.delete(key: key);
}

/// Stable per-install Ed25519 identity backed by secure platform storage.
///
/// This supplies persistent key material and transcript signatures. It does
/// not by itself establish peer trust, authenticate a network handshake, or
/// implement revocation; callers must verify the peer key against an explicit
/// trust record before accepting signatures.
class DeviceIdentityStore {
  DeviceIdentityStore({
    required SecureIdentityStorage storage,
    Random? random,
  })  : _storage = storage,
        _random = random ?? Random.secure();

  static const String storageKey = 'turbodrop.identity.ed25519.seed.v1';

  final SecureIdentityStorage _storage;
  final Random _random;
  final Ed25519 _algorithm = Ed25519();
  Future<TurboDropDeviceIdentity>? _cachedIdentity;

  Future<TurboDropDeviceIdentity> loadOrCreate() =>
      _cachedIdentity ??= _loadOrCreate();

  Future<TurboDropDeviceIdentity> _loadOrCreate() async {
    final encodedSeed = await _storage.read(storageKey);
    late final List<int> seed;
    if (encodedSeed == null) {
      seed = List<int>.generate(32, (_) => _random.nextInt(256),
          growable: false);
      await _storage.write(storageKey, base64Encode(seed));
    } else {
      try {
        seed = base64Decode(encodedSeed);
      } on FormatException {
        throw const FormatException(
          'Stored device identity is corrupt; refusing silent identity rotation.',
        );
      }
      if (seed.length != 32) {
        throw const FormatException(
          'Stored device identity has an invalid seed length.',
        );
      }
    }

    final keyPair = await _algorithm.newKeyPairFromSeed(seed);
    final publicKey = await keyPair.extractPublicKey();
    final digest = await Sha256().hash(publicKey.bytes);
    final fingerprint = digest.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return TurboDropDeviceIdentity._(
      keyPair: keyPair,
      publicKey: List<int>.unmodifiable(publicKey.bytes),
      fingerprint: fingerprint,
    );
  }

  /// Explicitly destroys this installation's identity. Existing trust
  /// records must also be revoked by the caller before invoking this method.
  Future<void> forgetIdentity() async {
    await _storage.delete(storageKey);
    _cachedIdentity = null;
  }

  static Future<bool> verifySignature({
    required List<int> publicKey,
    required List<int> message,
    required List<int> signature,
  }) async {
    if (publicKey.length != 32 || signature.length != 64) return false;
    return Ed25519().verify(
      message,
      signature: Signature(
        signature,
        publicKey: SimplePublicKey(publicKey, type: KeyPairType.ed25519),
      ),
    );
  }
}

class TurboDropDeviceIdentity {
  const TurboDropDeviceIdentity._({
    required KeyPair keyPair,
    required this.publicKey,
    required this.fingerprint,
  }) : _keyPair = keyPair;

  final KeyPair _keyPair;
  final List<int> publicKey;
  final String fingerprint;

  String get deviceId => 'td1:$fingerprint';

  Future<List<int>> sign(List<int> transcript) async {
    if (transcript.isEmpty || transcript.length > 8192) {
      throw ArgumentError.value(transcript.length, 'transcript.length');
    }
    final signature = await Ed25519().sign(transcript, keyPair: _keyPair);
    return List<int>.unmodifiable(signature.bytes);
  }
}
