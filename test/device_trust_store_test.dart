import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/device_identity.dart';
import 'package:turbodrop/engine/device_trust_store.dart';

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

void main() {
  test('trust records persist and verify signatures from the approved key', () async {
    final storage = _MemoryIdentityStorage();
    final identity = await DeviceIdentityStore(storage: storage).loadOrCreate();
    final trust = DeviceTrustStore(storage: storage);
    final peer = await trust.trustPeer(
      publicKey: identity.publicKey,
      deviceName: 'Approved peer',
    );
    final transcript = utf8.encode('TurboDrop/v1/test-handshake');
    final signature = await identity.sign(transcript);

    expect(peer.deviceId, identity.deviceId);
    expect(await trust.isTrusted(identity.deviceId), isTrue);
    expect(
      await trust.verifyPeerSignature(
        deviceId: identity.deviceId,
        transcript: transcript,
        signature: signature,
      ),
      isTrue,
    );

    final reloaded = DeviceTrustStore(storage: storage);
    expect(await reloaded.isTrusted(identity.deviceId), isTrue);
    expect(
      await reloaded.verifyPeerSignature(
        deviceId: identity.deviceId,
        transcript: utf8.encode('different transcript'),
        signature: signature,
      ),
      isFalse,
    );
  });

  test('revocation persists and makes signature verification fail closed', () async {
    final storage = _MemoryIdentityStorage();
    final identity = await DeviceIdentityStore(storage: storage).loadOrCreate();
    final trust = DeviceTrustStore(storage: storage);
    await trust.trustPeer(publicKey: identity.publicKey, deviceName: 'Peer');
    final transcript = utf8.encode('session transcript');
    final signature = await identity.sign(transcript);

    expect(await trust.revokePeer(identity.deviceId), isTrue);
    expect(await trust.isTrusted(identity.deviceId), isFalse);
    expect(
      await DeviceTrustStore(storage: storage).verifyPeerSignature(
        deviceId: identity.deviceId,
        transcript: transcript,
        signature: signature,
      ),
      isFalse,
    );
    expect(
      (await trust.listPeers(includeRevoked: true)).single.isRevoked,
      isTrue,
    );
  });

  test('corrupt persisted trust data is rejected instead of trusted', () async {
    final storage = _MemoryIdentityStorage()
      ..values[DeviceTrustStore.storageKey] = '{"trusted":true}';
    final trust = DeviceTrustStore(storage: storage);

    await expectLater(trust.listPeers(), throwsFormatException);
    await expectLater(trust.isTrusted('td1:unknown'), throwsFormatException);
  });

  test('malformed public keys and empty names cannot be trusted', () async {
    final trust = DeviceTrustStore(storage: _MemoryIdentityStorage());
    await expectLater(
      trust.trustPeer(publicKey: <int>[1, 2], deviceName: 'Peer'),
      throwsArgumentError,
    );
    final identity = await DeviceIdentityStore(
      storage: _MemoryIdentityStorage(),
    ).loadOrCreate();
    await expectLater(
      trust.trustPeer(publicKey: identity.publicKey, deviceName: '  '),
      throwsArgumentError,
    );
  });
}
