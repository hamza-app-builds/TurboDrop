import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/hardware_vault.dart';

/// Test double for the native keystore boundary. It authenticates sealed
/// payloads but is NOT hardware and must never ship as an implementation.
class FakeHardwareVaultKeyPort implements HardwareVaultKeyPort {
  FakeHardwareVaultKeyPort({this.hardwareBacked = true});

  final bool hardwareBacked;
  static final List<int> _key = List<int>.generate(32, (i) => 0xa5 ^ i);
  static final Hmac _hmac = Hmac.sha256();

  @override
  Future<HardwareVaultCapabilities> capabilities() async =>
      HardwareVaultCapabilities(
        hardwareBacked: hardwareBacked,
        biometricBoundKey: true,
        invalidatesOnBiometricEnrollmentChange: true,
        attestationLevel: hardwareBacked ? 'tee' : 'software',
      );

  Future<Uint8List> _seal(
    int version,
    List<int> plaintext,
    List<int> aad, {
    int epoch = 0,
  }) async {
    final header = Uint8List(5)
      ..[0] = version
      ..setRange(1, 5, _u32(epoch));
    final cipher = _xor(plaintext);
    final mac = await _hmac.calculateMac(
      [...header, ...aad, ...cipher],
      secretKey: SecretKey(_key),
    );
    return Uint8List.fromList([...header, ...mac.bytes, ...cipher]);
  }

  Future<Uint8List> _open(
    int version,
    List<int> sealed,
    List<int> aad, {
    int? expectedEpoch,
  }) async {
    if (sealed.length < 37 || sealed[0] != version) {
      throw const FormatException('Bad fake hardware seal.');
    }
    final epoch = ByteData.sublistView(
      Uint8List.fromList(sealed.sublist(1, 5)),
    ).getUint32(0, Endian.big);
    if (expectedEpoch != null && epoch != expectedEpoch) {
      throw const FormatException('Biometric enrollment changed.');
    }
    final header = sealed.sublist(0, 5);
    final mac = sealed.sublist(5, 37);
    final cipher = sealed.sublist(37);
    final expected = await _hmac.calculateMac(
      [...header, ...aad, ...cipher],
      secretKey: SecretKey(_key),
    );
    if (!_equals(mac, expected.bytes)) {
      throw const FormatException('Fake hardware seal authentication failed.');
    }
    return _xor(cipher);
  }

  Uint8List _xor(List<int> bytes) => Uint8List.fromList([
    for (var i = 0; i < bytes.length; i++) bytes[i] ^ _key[i % _key.length],
  ]);

  static Uint8List _u32(int value) {
    final bytes = Uint8List(4);
    ByteData.sublistView(bytes).setUint32(0, value, Endian.big);
    return bytes;
  }

  static bool _equals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }

  @override
  Future<Uint8List> sealForDevice({
    required String slotId,
    required List<int> plaintext,
    required List<int> aad,
  }) => _seal(1, plaintext, [...aad, ...utf8.encode(slotId)]);

  @override
  Future<Uint8List> openForDevice({
    required String slotId,
    required List<int> sealed,
    required List<int> aad,
  }) => _open(1, sealed, [...aad, ...utf8.encode(slotId)]);

  @override
  Future<Uint8List> sealForBiometric({
    required String slotId,
    required List<int> plaintext,
    required List<int> aad,
    required int enrollmentEpoch,
  }) => _seal(
    2,
    plaintext,
    [...aad, ...utf8.encode(slotId)],
    epoch: enrollmentEpoch,
  );

  @override
  Future<Uint8List> openForBiometric({
    required String slotId,
    required List<int> sealed,
    required List<int> aad,
    required BiometricProof proof,
  }) {
    if (!proof.authenticated) {
      throw const FormatException('Biometric proof not authenticated.');
    }
    return _open(
      2,
      sealed,
      [...aad, ...utf8.encode(slotId)],
      expectedEpoch: proof.enrollmentEpoch,
    );
  }
}

void main() {
  const mainPin = '739284';
  const duressPin = '481516';
  const newMainPin = '902731';
  const newDuressPin = '618402';
  var now = DateTime.utc(2026, 12, 28, 10);
  final hardware = FakeHardwareVaultKeyPort();

  HardwareVaultProtocol protocol() =>
      HardwareVaultProtocol.forTest(clock: () => now);

  Future<VaultKeyEnvelope> create({
    VaultProfileKind? biometricTarget,
  }) => protocol().create(
    mainPin: mainPin,
    duressPin: duressPin,
    hardware: hardware,
    biometricTarget: biometricTarget,
    biometricEnrollmentEpoch: biometricTarget == null ? null : 7,
  );

  Future<VaultUnlockOutcome> unlock(
    VaultKeyEnvelope envelope,
    String pin, [
    VaultAttemptState state = const VaultAttemptState(),
  ]) => protocol().unlockWithPin(
    envelope: envelope,
    pin: pin,
    attemptState: state,
    hardware: hardware,
  );

  test('creation refuses software keys and weak or equal PINs', () async {
    await expectLater(
      protocol().create(
        mainPin: mainPin,
        duressPin: duressPin,
        hardware: FakeHardwareVaultKeyPort(hardwareBacked: false),
      ),
      throwsStateError,
    );
    await expectLater(
      protocol().create(
        mainPin: '123456',
        duressPin: duressPin,
        hardware: hardware,
      ),
      throwsArgumentError,
    );
    await expectLater(
      protocol().create(
        mainPin: mainPin,
        duressPin: mainPin,
        hardware: hardware,
      ),
      throwsArgumentError,
    );
  });

  test('main and duress PINs open isolated profiles', () async {
    final envelope = await create();
    final stored = jsonEncode(envelope.toJson());
    expect(stored, isNot(contains('"mainPin"')));
    expect(stored, isNot(contains('duress')));
    expect(stored, isNot(contains('"main"')));

    final main = (await unlock(envelope, mainPin)).session!;
    final duress = (await unlock(envelope, duressPin)).session!;
    addTearDown(main.close);
    addTearDown(duress.close);
    expect(main.kind, VaultProfileKind.main);
    expect(main.canManageSecurity, isTrue);
    expect(duress.kind, VaultProfileKind.duress);
    expect(duress.canManageSecurity, isFalse);

    final mainBlob = await protocol().encryptBlob(
      session: main,
      blobId: 'index',
      plaintext: utf8.encode('main-index'),
    );
    expect(
      utf8.decode(
        await protocol().decryptBlob(
          session: main,
          blobId: 'index',
          container: mainBlob,
        ),
      ),
      'main-index',
    );
    await expectLater(
      protocol().decryptBlob(
        session: duress,
        blobId: 'index',
        container: mainBlob,
      ),
      throwsA(anything),
    );
  });

  test('failed attempts lock persistently across state restore', () async {
    final envelope = await create();
    var state = const VaultAttemptState();
    for (var i = 0; i < 5; i++) {
      final outcome = await unlock(envelope, '102938', state);
      state = outcome.attemptState;
      expect(outcome.unlocked, isFalse);
    }
    expect(state.isLockedAt(now), isTrue);

    final restored = VaultAttemptState.fromJson(
      (jsonDecode(jsonEncode(state.toJson())) as Map)
          .cast<String, Object?>(),
    );
    final duringLockout = await unlock(envelope, mainPin, restored);
    expect(duringLockout.failure, VaultUnlockFailure.lockedOut);
    expect(duringLockout.retryAfter, greaterThan(Duration.zero));

    now = now.add(const Duration(minutes: 2));
    addTearDown(() => now = DateTime.utc(2026, 12, 28, 10));
    final after = await unlock(envelope, mainPin, restored);
    expect(after.unlocked, isTrue);
    expect(after.attemptState.consecutiveFailures, 0);
    expect(after.attemptState.totalFailures, 5);
    after.session!.close();
  });

  test('fingerprint can open only the enrolled duress profile', () async {
    final envelope = await create(
      biometricTarget: VaultProfileKind.duress,
    );
    BiometricProof proof({
      String challenge = 'challenge-1',
      int epoch = 7,
      DateTime? at,
    }) => BiometricProof(
      challengeId: challenge,
      authenticatedAt: at ?? now,
      enrollmentEpoch: epoch,
      authenticated: true,
    );

    Future<VaultUnlockOutcome> biometric(BiometricProof value) =>
        protocol().unlockWithBiometric(
          envelope: envelope,
          expectedChallengeId: 'challenge-1',
          proof: value,
          attemptState: const VaultAttemptState(),
          hardware: hardware,
        );

    final opened = await biometric(proof());
    expect(opened.session!.kind, VaultProfileKind.duress);
    expect(opened.session!.method, VaultUnlockMethod.biometric);
    final duressSession = opened.session!;
    addTearDown(duressSession.close);

    expect((await biometric(proof(challenge: 'other'))).unlocked, isFalse);
    expect((await biometric(proof(epoch: 8))).unlocked, isFalse);
    expect(
      (await biometric(
        proof(at: now.subtract(const Duration(minutes: 2))),
      )).unlocked,
      isFalse,
    );

    expect(
      () => protocol().disableBiometric(
        envelope: envelope,
        session: duressSession,
      ),
      throwsStateError,
    );
    final main = (await unlock(envelope, mainPin)).session!;
    addTearDown(main.close);
    final disabled = protocol().disableBiometric(
      envelope: envelope,
      session: main,
    );
    expect(disabled.slots.every((slot) => !slot.hasBiometric), isTrue);
  });

  test('main PIN change re-encrypts all blobs and preserves duress', () async {
    final envelope = await create(
      biometricTarget: VaultProfileKind.main,
    );
    final main = (await unlock(envelope, mainPin)).session!;
    final duress = (await unlock(envelope, duressPin)).session!;
    addTearDown(main.close);
    addTearDown(duress.close);
    final blobs = <String, Uint8List>{
      'index': await protocol().encryptBlob(
        session: main,
        blobId: 'index',
        plaintext: utf8.encode('{"entries":[1,2]}'),
      ),
      'file-1': await protocol().encryptBlob(
        session: main,
        blobId: 'file-1',
        plaintext: List<int>.generate(300000, (i) => i & 0xff),
      ),
    };
    final duressBlob = await protocol().encryptBlob(
      session: duress,
      blobId: 'index',
      plaintext: utf8.encode('duress-index'),
    );

    final bundle = await protocol().changeMainPinAndReencrypt(
      envelope: envelope,
      session: main,
      currentPin: mainPin,
      newPin: newMainPin,
      blobs: blobs,
      hardware: hardware,
    );
    expect(bundle.verifiedBlobCount, 2);
    expect(bundle.envelope.generation, envelope.generation + 1);
    expect(bundle.blobs['index'], isNot(equals(blobs['index'])));

    expect((await unlock(bundle.envelope, mainPin)).unlocked, isFalse);
    final reopened = (await unlock(bundle.envelope, newMainPin)).session!;
    addTearDown(reopened.close);
    expect(
      utf8.decode(
        await protocol().decryptBlob(
          session: reopened,
          blobId: 'index',
          container: bundle.blobs['index']!,
        ),
      ),
      '{"entries":[1,2]}',
    );
    final file = await protocol().decryptBlob(
      session: reopened,
      blobId: 'file-1',
      container: bundle.blobs['file-1']!,
    );
    expect(file.length, 300000);
    expect(file.last, 299999 & 0xff);

    final duressAfter = (await unlock(bundle.envelope, duressPin)).session!;
    addTearDown(duressAfter.close);
    expect(
      utf8.decode(
        await protocol().decryptBlob(
          session: duressAfter,
          blobId: 'index',
          container: duressBlob,
        ),
      ),
      'duress-index',
    );

    final biometric = await protocol().unlockWithBiometric(
      envelope: bundle.envelope,
      expectedChallengeId: 'challenge-2',
      proof: BiometricProof(
        challengeId: 'challenge-2',
        authenticatedAt: now,
        enrollmentEpoch: 7,
        authenticated: true,
      ),
      attemptState: const VaultAttemptState(),
      hardware: hardware,
    );
    expect(biometric.session!.kind, VaultProfileKind.main);
    biometric.session!.close();
  });

  test('tampered blob aborts rotation without mutating originals', () async {
    final envelope = await create();
    final main = (await unlock(envelope, mainPin)).session!;
    addTearDown(main.close);
    final good = await protocol().encryptBlob(
      session: main,
      blobId: 'index',
      plaintext: utf8.encode('index'),
    );
    final tampered = Uint8List.fromList(good);
    tampered[tampered.length - 1] ^= 1;
    final blobs = {'index': tampered};

    await expectLater(
      protocol().changeMainPinAndReencrypt(
        envelope: envelope,
        session: main,
        currentPin: mainPin,
        newPin: newMainPin,
        blobs: blobs,
        hardware: hardware,
      ),
      throwsA(anything),
    );
    expect(blobs['index'], equals(tampered));
    expect((await unlock(envelope, mainPin)).unlocked, isTrue);
  });

  test('duress PIN rotates only under main authority', () async {
    final envelope = await create();
    final main = (await unlock(envelope, mainPin)).session!;
    final duress = (await unlock(envelope, duressPin)).session!;
    addTearDown(main.close);
    addTearDown(duress.close);
    final duressBlob = await protocol().encryptBlob(
      session: duress,
      blobId: 'index',
      plaintext: utf8.encode('decoy'),
    );

    await expectLater(
      protocol().changeDuressPinAndReencrypt(
        envelope: envelope,
        session: duress,
        currentDuressPin: duressPin,
        newDuressPin: newDuressPin,
        blobs: {'index': duressBlob},
        hardware: hardware,
      ),
      throwsStateError,
    );
    await expectLater(
      protocol().changeDuressPinAndReencrypt(
        envelope: envelope,
        session: main,
        currentDuressPin: duressPin,
        newDuressPin: mainPin,
        blobs: {'index': duressBlob},
        hardware: hardware,
      ),
      throwsArgumentError,
    );

    final bundle = await protocol().changeDuressPinAndReencrypt(
      envelope: envelope,
      session: main,
      currentDuressPin: duressPin,
      newDuressPin: newDuressPin,
      blobs: {'index': duressBlob},
      hardware: hardware,
    );
    expect((await unlock(bundle.envelope, duressPin)).unlocked, isFalse);
    final reopened = (await unlock(bundle.envelope, newDuressPin)).session!;
    addTearDown(reopened.close);
    expect(reopened.kind, VaultProfileKind.duress);
    expect(
      utf8.decode(
        await protocol().decryptBlob(
          session: reopened,
          blobId: 'index',
          container: bundle.blobs['index']!,
        ),
      ),
      'decoy',
    );
    expect((await unlock(bundle.envelope, mainPin)).unlocked, isTrue);
  });

  test('envelope JSON round-trips and rejects malformed forms', () async {
    final envelope = await create();
    final restored = VaultKeyEnvelope.fromJson(
      (jsonDecode(jsonEncode(envelope.toJson())) as Map)
          .cast<String, Object?>(),
    );
    expect(restored.vaultId, envelope.vaultId);
    expect(restored.slots, hasLength(2));
    expect((await unlock(restored, mainPin)).unlocked, isTrue);

    final malformed = envelope.toJson()..['version'] = 99;
    expect(() => VaultKeyEnvelope.fromJson(malformed), throwsFormatException);
    final oneSlot = envelope.toJson()
      ..['slots'] = [envelope.slots.first.toJson()];
    expect(() => VaultKeyEnvelope.fromJson(oneSlot), throwsFormatException);
  });

  test('closed session cannot encrypt or decrypt', () async {
    final envelope = await create();
    final main = (await unlock(envelope, mainPin)).session!;
    final blob = await protocol().encryptBlob(
      session: main,
      blobId: 'index',
      plaintext: [1, 2, 3],
    );
    main.close();
    expect(main.canManageSecurity, isFalse);
    await expectLater(
      protocol().encryptBlob(
        session: main,
        blobId: 'index',
        plaintext: [1],
      ),
      throwsStateError,
    );
    await expectLater(
      protocol().decryptBlob(
        session: main,
        blobId: 'index',
        container: blob,
      ),
      throwsStateError,
    );
  });
}