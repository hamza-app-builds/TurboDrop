import 'dart:typed_data';

/// Platform-backed storage for a random vault master key.
///
/// Production IO builds use Android Keystore-backed flutter_secure_storage or
/// the iOS Keychain. Tests inject [InMemoryVaultMasterKeyStore].
abstract interface class VaultMasterKeyStore {
  Future<Uint8List?> readKey();
  Future<void> writeKey(Uint8List key);
  Future<void> deleteKey();
}

/// Deterministic test adapter; never use this as a production key store.
class InMemoryVaultMasterKeyStore implements VaultMasterKeyStore {
  Uint8List? _key;

  @override
  Future<Uint8List?> readKey() async =>
      _key == null ? null : Uint8List.fromList(_key!);

  @override
  Future<void> writeKey(Uint8List key) async {
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key.length', 'Expected 32 bytes');
    }
    _key = Uint8List.fromList(key);
  }

  @override
  Future<void> deleteKey() async {
    _key?.fillRange(0, _key!.length, 0);
    _key = null;
  }
}
