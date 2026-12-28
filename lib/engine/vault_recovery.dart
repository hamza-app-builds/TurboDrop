import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'vault_engine.dart';

/// User-held recovery export for the TDV3 vault master key (TD-006).
///
/// The 32-byte master key is wrapped with AES-256-GCM under a key derived
/// from a user-chosen recovery passphrase via PBKDF2-HMAC-SHA256
/// (210,000 iterations, random 16-byte salt, random 12-byte nonce).
/// The export is a single base64 string the user stores offline; without
/// the passphrase it reveals nothing, and a wrong passphrase or any
/// tampering fails AEAD authentication instead of importing a bad key.
///
/// This does not weaken the vault: anyone holding both the export and
/// the passphrase can restore the key, so the UI must warn the user to
/// store them separately. Short passphrases are rejected.
class VaultRecovery {

  /// Prevents recovery import from changing an active main or decoy session.
  /// Import is only permitted while the vault is locked on a new installation.
  static void requireImportAllowed({
    required bool vaultUnlocked,
    required bool decoyActive,
  }) {
    if (vaultUnlocked || decoyActive) {
      throw StateError(
        'Lock the vault before importing a recovery key.',
      );
    }
  }

  static const int pbkdf2Iterations = 210000;
  static const int minPassphraseLength = 12;
  static const String _aad = 'TurboDropVault/recovery/v1';

  static final AesGcm _aesGcm = AesGcm.with256bits();

  // Serialize recovery installs so concurrent imports cannot race the
  // read-before-write guard and replace the first successfully installed key.
  static Future<void> _importTail = Future<void>.value();

  static Future<T> _withImportLock<T>(Future<T> Function() action) async {
    final previous = _importTail;
    final release = Completer<void>();
    _importTail = release.future;
    await previous;
    try {
      return await action();
    } finally {
      release.complete();
    }
  }

  static Future<String> exportMasterKey({
    required VaultMasterKeyStore keyStore,
    required String passphrase,
  }) async {
    _requireStrongPassphrase(passphrase);
    final masterKey = await keyStore.readKey();
    if (masterKey == null || masterKey.length != 32) {
      throw StateError('No TDV3 master key exists to export.');
    }
    try {
      final salt = TurboVaultCipher.randomBytes(16);
      final nonce = TurboVaultCipher.randomBytes(12);
      final wrappingKey = await TurboVaultCipher.deriveKey(
        secret: passphrase,
        salt: salt,
        iterations: pbkdf2Iterations,
      );
      final box = await _aesGcm.encrypt(
        masterKey,
        secretKey: wrappingKey,
        nonce: nonce,
        aad: utf8.encode(_aad),
      );
      return base64Encode(utf8.encode(jsonEncode({
        'v': 1,
        'kdf': 'pbkdf2-sha256',
        'iterations': pbkdf2Iterations,
        'salt': base64Encode(salt),
        'nonce': base64Encode(nonce),
        'cipherText': base64Encode(box.cipherText),
        'mac': base64Encode(box.mac.bytes),
      })));
    }
  
  
    } finally {
      masterKey.fillRange(0, masterKey.length, 0);
    }
  }

  static Future<void> importMasterKey({
    required VaultMasterKeyStore keyStore,
    required String exported,
    required String passphrase,
  }) async {
    _requireStrongPassphrase(passphrase);
    final encoded = exported.trim();
    // Bound parsing work before base64/JSON decoding. A valid v1 export is
    // well below this limit; oversized input is malformed, not a recovery file.
    if (encoded.isEmpty || encoded.length > 8192) {
      throw const FormatException('Recovery export size is invalid.');
    }
    final Map<String, dynamic> json;
    try {
      final decoded = jsonDecode(utf8.decode(base64Decode(encoded)));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Recovery export must be a JSON object.');
      }
      json = decoded;
    } on FormatException {
      throw const FormatException('Recovery export is not valid.');
    } on TypeError {
      throw const FormatException('Recovery export is not valid.');
    }
    const expectedFields = <String>{
      'v', 'kdf', 'iterations', 'salt', 'nonce', 'cipherText', 'mac',
    };
    if (json.keys.toSet().difference(expectedFields).isNotEmpty ||
        expectedFields.difference(json.keys.toSet()).isNotEmpty) {
      throw const FormatException('Recovery export fields are invalid.');
    }
    if (json['v'] != 1 || json['kdf'] != 'pbkdf2-sha256') {
      throw const FormatException('Unsupported recovery export version.');
    }
    final rawIterations = json['iterations'];
    if (rawIterations is! int ||
        rawIterations < 100000 ||
        rawIterations > 2000000) {
      throw const FormatException('Recovery export KDF cost is invalid.');
    }
    final iterations = rawIterations;
    final salt = base64Decode((json['salt'] ?? '').toString());
    final nonce = base64Decode((json['nonce'] ?? '').toString());
    final cipherText = base64Decode((json['cipherText'] ?? '').toString());
    final mac = base64Decode((json['mac'] ?? '').toString());
    if (salt.length != 16 || nonce.length != 12 || mac.length != 16 ||
        cipherText.length != 32) {
      throw const FormatException('Recovery export fields are invalid.');
    }
    final wrappingKey = await TurboVaultCipher.deriveKey(
      secret: passphrase,
      salt: salt,
      iterations: iterations,
    );
    final List<int> masterKey;
    try {
      masterKey = await _aesGcm.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(mac)),
        secretKey: wrappingKey,
        aad: utf8.encode(_aad),
      );
    } on SecretBoxAuthenticationError {
      throw const FormatException(
        'Recovery passphrase is wrong or the export was tampered with.',
      );
    }
    try {
      if (masterKey.length != 32) {
        throw const FormatException('Recovered key has an invalid length.');
      }

      // Recovery is for an empty/new installation. Never replace a key that
      // already protects live TDV3 data: doing so would make that data
      // permanently unreadable. Re-importing the same export is idempotent.
      await _withImportLock(() async {
        final existingKey = await keyStore.readKey();
        if (existingKey != null) {
          try {
          if (existingKey.length != 32) {
            throw const FormatException('Installed vault master key is invalid.');
          }
          var difference = 0;
          for (var i = 0; i < 32; i++) {
            difference |= existingKey[i] ^ masterKey[i];
          }
          if (difference != 0) {
            throw StateError(
              'A different vault master key is already installed; refusing to overwrite it.',
            );
          }
          return;
          } finally {
            existingKey.fillRange(0, existingKey.length, 0);
          }
        }
        await keyStore.writeKey(Uint8List.fromList(masterKey));
      });
    }
  
  
    } finally {
      masterKey.fillRange(0, masterKey.length, 0);
    }
  }

  static void _requireStrongPassphrase(String passphrase) {
    if (passphrase.length < minPassphraseLength) {
      throw ArgumentError.value(
        passphrase.length,
        'passphrase',
        'Recovery passphrase must be at least $minPassphraseLength characters.',
      );
    }
  }
}

/// Production master-key store handle using the same secure-storage key
/// as the IO vault engine, so recovery export/import act on the live key.
class PlatformVaultMasterKeyStore implements VaultMasterKeyStore {
  static const String _storageKey = 'turbodrop.vault.master-key.v1';
  static const FlutterSecureStorage _storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  @override
  Future<Uint8List?> readKey() async {
    final encoded = await _storage.read(key: _storageKey);
    if (encoded == null) return null;
    final key = base64Decode(encoded);
    if (key.length != 32) {
      throw const FormatException('Stored vault master key has invalid length.');
    }
    return Uint8List.fromList(key);
  }

  @override
  Future<void> writeKey(Uint8List key) async {
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key.length', 'Expected 32 bytes');
    }
    await _storage.write(key: _storageKey, value: base64Encode(key));
  }

  @override
  Future<void> deleteKey() => _storage.delete(key: _storageKey);
}
