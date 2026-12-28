import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/device_identity.dart';

void main() {
  group('DeviceIdentityStore', () {
    test('persists one stable Ed25519 identity across store instances', () async {
      final storage = _MemoryIdentityStorage();
      final first = await DeviceIdentityStore(
        storage: storage,
        random: Random(11),
      ).loadOrCreate();
      final second = await DeviceIdentityStore(
        storage: storage,
        random: Random(99),
      ).loadOrCreate();

      expect(second.deviceId, first.deviceId);
      expect(second.fingerprint, first.fingerprint);
      expect(second.publicKey, first.publicKey);
      expect(storage.values.containsKey(DeviceIdentityStore.storageKey), isTrue);
    });

    test('signatures verify and reject transcript substitution', () async {
      final identity = await DeviceIdentityStore(
        storage: _MemoryIdentityStorage(),
        random: Random(5),
      ).loadOrCreate();
      final transcript = utf8.encode('TurboDrop/v1/peer/handshake/nonce-a');
      final signature = await identity.sign(transcript);

      expect(
        await DeviceIdentityStore.verifySignature(
          publicKey: identity.publicKey,
          message: transcript,
          signature: signature,
        ),
        isTrue,
      );
      expect(
        await DeviceIdentityStore.verifySignature(
          publicKey: identity.publicKey,
          message: utf8.encode('TurboDrop/v1/peer/handshake/nonce-b'),
          signature: signature,
        ),
        isFalse,
      );
    });

    test('corrupt stored identity fails closed instead of rotating silently',
        () async {
      final storage = _MemoryIdentityStorage()
        ..values[DeviceIdentityStore.storageKey] = 'not-base64';
      final store = DeviceIdentityStore(storage: storage);

      await expectLater(store.loadOrCreate(), throwsFormatException);
      expect(storage.values[DeviceIdentityStore.storageKey], 'not-base64');
    });

    test('forget removes the persistent seed and allows explicit recreation',
        () async {
      final storage = _MemoryIdentityStorage();
      final store = DeviceIdentityStore(storage: storage, random: Random(7));
      final first = await store.loadOrCreate();
      await store.forgetIdentity();
      expect(storage.values.containsKey(DeviceIdentityStore.storageKey), isFalse);

      final replacement = await DeviceIdentityStore(
        storage: storage,
        random: Random(8),
      ).loadOrCreate();
      expect(replacement.fingerprint, isNot(first.fingerprint));
    });
  });
}

class _MemoryIdentityStorage implements SecureIdentityStorage {
  final Map<String, String> values = {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}
