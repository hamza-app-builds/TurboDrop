import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/apk_package_verifier.dart';
import 'package:turbodrop/engine/archive_extraction_guard.dart';
import 'package:turbodrop/engine/archive_integrity.dart';
import 'package:turbodrop/engine/emergency_pack.dart';
import 'package:turbodrop/engine/hardware_vault.dart';
import 'package:turbodrop/engine/receive_open_coordinator.dart';
import 'package:turbodrop/engine/vault_transfer_mode.dart';

class FakeStorage implements ReceiveStoragePort {
  final normal = <String, List<int>>{};
  final vaultBlobs = <String, Uint8List>{};
  var nomediaEnsured = false;

  @override
  Future<void> storeNormal(String fileName, List<int> bytes) async {
    normal[fileName] = List<int>.from(bytes);
  }

  @override
  Future<void> storeVaultBlob(String blobId, Uint8List encrypted) async {
    vaultBlobs[blobId] = encrypted;
  }

  @override
  Future<void> ensureVaultNomedia() async {
    nomediaEnsured = true;
  }
}

class FakeSink implements ArchiveTempSink {
  final events = <String>[];
  List<int>? written;

  @override
  Future<void> writeTemp(List<int> bytes) async {
    events.add('write');
    written = List<int>.from(bytes);
  }

  @override
  Future<void> syncTemp() async => events.add('sync');

  @override
  Future<void> renameTempOverDestination() async => events.add('rename');

  @override
  Future<void> discardTemp() async => events.add('discard');
}

/// Authenticating test double for the native keystore boundary; not
/// hardware and never shipped.
class FakeHardwareVaultKeyPort implements HardwareVaultKeyPort {
  static final List<int> _key = List<int>.generate(32, (i) => 0xa5 ^ i);
  static final Hmac _hmac = Hmac.sha256();

  @override
  Future<HardwareVaultCapabilities> capabilities() async =>
      const HardwareVaultCapabilities(
        hardwareBacked: true,
        biometricBoundKey: true,
        invalidatesOnBiometricEnrollmentChange: true,
        attestationLevel: 'tee',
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
    final mac = sealed.sublist(5, 37);
    final cipher = sealed.sublist(37);
    final expected = await _hmac.calculateMac(
      [...sealed.sublist(0, 5), ...aad, ...cipher],
      secretKey: SecretKey(_key),
    );
    var diff = 0;
    for (var i = 0; i < mac.length; i++) {
      diff |= mac[i] ^ expected.bytes[i];
    }
    if (diff != 0) {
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
  }) => _open(
    2,
    sealed,
    [...aad, ...utf8.encode(slotId)],
    expectedEpoch: proof.enrollmentEpoch,
  );
}

void main() {
  final pdfBytes = utf8.encode('%PDF-1.7 hello turbodrop');
  final zipBytes = <int>[0x50, 0x4B, 0x03, 0x04, ...List.filled(120, 7)];

  ReceiveOpenCoordinator coordinator(
    FakeStorage storage, {
    VaultTransferModeController? vaultMode,
    HardwareVaultProtocol? hardwareVault,
    ReceiveExtractAction? onExtract,
    ReceiveInstallAction? onInstall,
  }) => ReceiveOpenCoordinator(
    storage: storage,
    vaultMode: vaultMode ?? VaultTransferModeController(),
    hardwareVault: hardwareVault,
    onExtract: onExtract,
    onInstall: onInstall,
  );

  ArchiveEntryPlan goodEntry({
    bool? checksumOk = true,
    bool isEncrypted = false,
  }) => ArchiveEntryPlan(
    path: 'docs/readme.txt',
    declaredBytes: 10,
    compressedBytes: 10,
    checksumOk: checksumOk,
    isEncrypted: isEncrypted,
  );

  group('normal receive path', () {
    test('clean file is stored through the storage port', () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receive(
        ReceiveOpenRequest(fileName: 'note.pdf', bytes: pdfBytes),
      );
      expect(outcome.status, ReceiveOpenStatus.storedNormal);
      expect(outcome.route.route, VaultRoute.normalStorage);
      expect(storage.normal['note.pdf'], pdfBytes);
      expect(storage.vaultBlobs, isEmpty);
    });

    test('disguised executable is blocked and nothing is stored', () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receive(
        ReceiveOpenRequest(
          fileName: 'photo.pdf',
          bytes: const [0x4D, 0x5A, 0x90, 0x00, 1, 2, 3],
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.blockedByScan);
      expect(storage.normal, isEmpty);
      expect(storage.vaultBlobs, isEmpty);
    });

    test('warning needs confirmation before anything is stored', () async {
      final storage = FakeStorage();
      final request = ReceiveOpenRequest(
        fileName: 'mystery.txt',
        bytes: const [9, 8, 7, 6, 5],
      );
      final held = await coordinator(storage).receive(request);
      expect(held.status, ReceiveOpenStatus.needsConfirmation);
      expect(storage.normal, isEmpty);

      final confirmed = await coordinator(storage).receive(
        ReceiveOpenRequest(
          fileName: 'mystery.txt',
          bytes: const [9, 8, 7, 6, 5],
          userConfirmedWarnings: true,
        ),
      );
      expect(confirmed.status, ReceiveOpenStatus.storedNormal);
      expect(storage.normal.keys, ['mystery.txt']);
    });
  });

  group('archive guard wiring', () {
    test('corrupt entry checksum blocks extraction and storage', () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receive(
        ReceiveOpenRequest(
          fileName: 'a.zip',
          bytes: zipBytes,
          extractionEntries: [goodEntry(checksumOk: false)],
          freeSpaceBytes: 1 << 30,
          wantExtract: true,
          userConfirmedWarnings: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.extractionBlocked);
      expect(outcome.extractionPlan?.decision, ExtractionDecision.block);
      expect(storage.normal, isEmpty);
    });

    test('unlisted archive cannot be extracted', () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receive(
        ReceiveOpenRequest(
          fileName: 'a.zip',
          bytes: zipBytes,
          wantExtract: true,
          userConfirmedWarnings: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.extractionBlocked);
      expect(storage.normal, isEmpty);
    });

    test('encrypted archive asks for password before storing', () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receive(
        ReceiveOpenRequest(
          fileName: 'a.zip',
          bytes: zipBytes,
          extractionEntries: [goodEntry(isEncrypted: true)],
          freeSpaceBytes: 1 << 30,
          userConfirmedWarnings: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.needsPassword);
      expect(storage.normal, isEmpty);
    });

    test('confirmed archive extracts only after storing', () async {
      final storage = FakeStorage();
      var extractedAfterStore = false;
      final outcome = await coordinator(
        storage,
        onExtract: (plan, bytes) async {
          extractedAfterStore = storage.normal.containsKey('a.zip');
        },
      ).receive(
        ReceiveOpenRequest(
          fileName: 'a.zip',
          bytes: zipBytes,
          extractionEntries: [goodEntry(checksumOk: null)],
          freeSpaceBytes: 1 << 30,
          wantExtract: true,
          userConfirmedWarnings: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.extracted);
      expect(extractedAfterStore, isTrue);
    });

    test('extract callback failure keeps the stored file, opens nothing',
        () async {
      final storage = FakeStorage();
      final outcome = await coordinator(
        storage,
        onExtract: (plan, bytes) async => throw StateError('boom'),
      ).receive(
        ReceiveOpenRequest(
          fileName: 'a.zip',
          bytes: zipBytes,
          extractionEntries: [goodEntry()],
          freeSpaceBytes: 1 << 30,
          wantExtract: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.actionFailed);
      expect(outcome.stored, isTrue);
      expect(storage.normal.keys, ['a.zip']);
    });
  });

  group('archive integrity wiring', () {
    Future<ArchiveManifest> manifest() => const ArchiveIntegrity()
        .buildManifest(fileName: 'a.zip', bytes: zipBytes, blockSize: 16);

    Map<int, List<int>> blocks() {
      final split = const ArchiveIntegrity().splitBlocks(zipBytes, 16);
      return {for (var i = 0; i < split.length; i++) i: split[i]};
    }

    ReceiveOpenRequest request({
      Map<int, List<int>>? receivedBlocks,
      ArchiveTempSink? sink,
      required ArchiveManifest manifest,
    }) => ReceiveOpenRequest(
      fileName: 'a.zip',
      bytes: zipBytes,
      extractionEntries: [goodEntry()],
      freeSpaceBytes: 1 << 30,
      manifest: manifest,
      receivedBlocks: receivedBlocks,
      archiveSink: sink,
    );

    test('missing block stops receive with exact repair request', () async {
      final storage = FakeStorage();
      final received = blocks()..remove(1);
      final outcome = await coordinator(storage).receive(
        request(receivedBlocks: received, manifest: await manifest()),
      );
      expect(outcome.status, ReceiveOpenStatus.repairNeeded);
      expect(outcome.repairRequest, [1]);
      expect(storage.normal, isEmpty);
    });

    test('damaged block is named for repair, original untouched', () async {
      final storage = FakeStorage();
      final received = blocks();
      received[2] = List<int>.filled(received[2]!.length, 0);
      final outcome = await coordinator(storage).receive(
        request(receivedBlocks: received, manifest: await manifest()),
      );
      expect(outcome.status, ReceiveOpenStatus.repairNeeded);
      expect(outcome.repairRequest, [2]);
      expect(storage.normal, isEmpty);
    });

    test('complete manifest commits atomically through the sink', () async {
      final storage = FakeStorage();
      final sink = FakeSink();
      final outcome = await coordinator(storage).receive(
        request(
          receivedBlocks: blocks(),
          sink: sink,
          manifest: await manifest(),
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.storedNormal);
      expect(sink.events, ['write', 'sync', 'rename']);
      expect(sink.written, zipBytes);
      expect(storage.normal, isEmpty); // sink owns the destination write
    });
  });

  group('package wiring', () {
    PackagePart part(
      String name,
      PartRole role, {
      String? splitName,
      String signer = 'aa11',
    }) => PackagePart(
      fileName: name,
      role: role,
      sizeBytes: 1000,
      packageName: 'com.example.app',
      versionCode: 7,
      signerSha256: signer,
      splitName: splitName,
    );

    test('coherent bundle installs in verifier order after storing',
        () async {
      final storage = FakeStorage();
      List<String>? installedOrder;
      final outcome = await coordinator(
        storage,
        onInstall: (order, bytes) async => installedOrder = order,
      ).receive(
        ReceiveOpenRequest(
          fileName: 'app.apks',
          bytes: zipBytes,
          packageParts: [
            part('base.apk', PartRole.base),
            part('split_ar.apk', PartRole.split, splitName: 'ar'),
          ],
          declaredSplits: const {'ar'},
          wantInstall: true,
          userConfirmedWarnings: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.installReady);
      expect(installedOrder, ['base.apk', 'split_ar.apk']);
      expect(storage.normal.keys, ['app.apks']);
    });

    test('missing declared split blocks the whole bundle', () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receive(
        ReceiveOpenRequest(
          fileName: 'app.apks',
          bytes: zipBytes,
          packageParts: [part('base.apk', PartRole.base)],
          declaredSplits: const {'ar'},
          wantInstall: true,
          userConfirmedWarnings: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.packageBlocked);
      expect(outcome.packageReport?.installOrder, isEmpty);
      expect(storage.normal, isEmpty);
    });

    test('APK without extracted parts fails closed', () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receive(
        ReceiveOpenRequest(
          fileName: 'app.apk',
          bytes: zipBytes,
          wantInstall: true,
          userConfirmedWarnings: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.packageBlocked);
      expect(storage.normal, isEmpty);
    });
  });

  group('vault wiring', () {
    late FakeStorage storage;
    late VaultTransferModeController mode;
    late HardwareVaultProtocol protocol;
    late FakeHardwareVaultKeyPort hardware;
    late VaultKeyEnvelope envelope;

    setUp(() async {
      storage = FakeStorage();
      mode = VaultTransferModeController();
      protocol = HardwareVaultProtocol.forTest();
      hardware = FakeHardwareVaultKeyPort();
      envelope = await protocol.create(
        mainPin: '739184',
        duressPin: '205867',
        hardware: hardware,
      );
      expect(mode.enable(vaultInitialized: true, pinSet: true), isTrue);
    });

    Future<VaultSession> unlock() async {
      expect(
        mode.unlock(method: VaultAuthMethod.pin, verified: true),
        isTrue,
      );
      final outcome = await protocol.unlockWithPin(
        envelope: envelope,
        pin: '739184',
        attemptState: const VaultAttemptState(),
        hardware: hardware,
      );
      expect(outcome.unlocked, isTrue);
      return outcome.session!;
    }

    ReceiveOpenCoordinator vaultCoordinator() =>
        coordinator(storage, vaultMode: mode, hardwareVault: protocol);

    test('locked vault holds the receive and writes nothing', () async {
      final outcome = await vaultCoordinator().receive(
        ReceiveOpenRequest(fileName: 'secret.pdf', bytes: pdfBytes),
      );
      expect(outcome.status, ReceiveOpenStatus.heldForVaultUnlock);
      expect(outcome.route.route, VaultRoute.encryptedVault);
      expect(outcome.route.fullyHidden, isTrue);
      expect(outcome.notificationTextAr, isNot(contains('secret.pdf')));
      expect(storage.normal, isEmpty);
      expect(storage.vaultBlobs, isEmpty);
    });

    test('unlocked vault stores ciphertext only, defers extraction',
        () async {
      final session = await unlock();
      final outcome = await vaultCoordinator().receive(
        ReceiveOpenRequest(
          fileName: 'secret.pdf',
          bytes: pdfBytes,
          vaultSession: session,
          wantExtract: true,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.storedVault);
      expect(storage.normal, isEmpty);
      expect(storage.nomediaEnsured, isTrue);
      final blob = storage.vaultBlobs[outcome.storedNames.single]!;
      expect(blob, isNot(equals(pdfBytes)));
      expect(utf8.decode(blob, allowMalformed: true),
          isNot(contains('hello turbodrop')));
      session.close();
    });

    test('scan block reaches the vault gate too', () async {
      final session = await unlock();
      final outcome = await vaultCoordinator().receive(
        ReceiveOpenRequest(
          fileName: 'photo.pdf',
          bytes: const [0x4D, 0x5A, 0x90, 0x00, 1, 2, 3],
          vaultSession: session,
        ),
      );
      expect(outcome.status, ReceiveOpenStatus.blockedByScan);
      expect(storage.vaultBlobs, isEmpty);
      session.close();
    });

    test('openVaultBlob returns bytes only while unlocked, then locks',
        () async {
      final session = await unlock();
      final stored = await vaultCoordinator().receive(
        ReceiveOpenRequest(
          fileName: 'secret.pdf',
          bytes: pdfBytes,
          vaultSession: session,
        ),
      );
      final blobId = stored.storedNames.single;
      final opened = await vaultCoordinator().openVaultBlob(
        blobId: blobId,
        fileName: 'secret.pdf',
        encrypted: storage.vaultBlobs[blobId]!,
        session: session,
      );
      expect(opened.status, ReceiveOpenStatus.openedFromVault);
      expect(opened.openedBytes, pdfBytes);

      vaultCoordinator().onAppBackgrounded(session: session);
      final afterLock = await vaultCoordinator().openVaultBlob(
        blobId: blobId,
        fileName: 'secret.pdf',
        encrypted: storage.vaultBlobs[blobId]!,
        session: session,
      );
      expect(afterLock.status, ReceiveOpenStatus.heldForVaultUnlock);
      expect(afterLock.openedBytes, isNull);
    });
  });

  group('emergency pack wiring', () {
    final sessionKey = SecretKey(List<int>.generate(32, (i) => i + 1));

    Future<SealedEmergencyPack> seal(List<EmergencyDocument> docs) =>
        EmergencyPackProtocol().seal(
          documents: docs,
          senderIdentity: 'ahmed-phone',
          recipientIdentity: 'family-phone',
          sessionKey: sessionKey,
        );

    List<EmergencyDocument> goodDocs() => [
      EmergencyDocument(name: 'passport.pdf', bytes: pdfBytes),
      EmergencyDocument(name: 'id.jpg', bytes: const [0xFF, 0xD8, 0xFF, 1]),
    ];

    test('pack stores every document and releases a valid receipt',
        () async {
      final storage = FakeStorage();
      final pack = await seal(goodDocs());
      final outcome = await coordinator(storage).receiveEmergencyPack(
        pack: pack,
        ownIdentity: 'family-phone',
        sessionKey: sessionKey,
      );
      expect(outcome.status, ReceiveOpenStatus.emergencyStored);
      expect(storage.normal.keys, containsAll(['passport.pdf', 'id.jpg']));
      expect(outcome.receipt, isNotNull);
      final valid = await EmergencyPackProtocol().verifyReceipt(
        receipt: outcome.receipt!,
        expectedPackId: pack.packId,
        expectedRecipientIdentity: 'family-phone',
        sessionKey: sessionKey,
      );
      expect(valid, isTrue);
    });

    test('pack for another device stores nothing and releases no receipt',
        () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receiveEmergencyPack(
        pack: await seal(goodDocs()),
        ownIdentity: 'stranger-phone',
        sessionKey: sessionKey,
      );
      expect(outcome.status, ReceiveOpenStatus.emergencyRejected);
      expect(outcome.receipt, isNull);
      expect(storage.normal, isEmpty);
    });

    test('one disguised document rejects the whole pack', () async {
      final storage = FakeStorage();
      final outcome = await coordinator(storage).receiveEmergencyPack(
        pack: await seal([
          EmergencyDocument(name: 'passport.pdf', bytes: pdfBytes),
          EmergencyDocument(
            name: 'scan.pdf',
            bytes: const [0x4D, 0x5A, 0x90, 0x00, 1, 2, 3],
          ),
        ]),
        ownIdentity: 'family-phone',
        sessionKey: sessionKey,
      );
      expect(outcome.status, ReceiveOpenStatus.blockedByScan);
      expect(outcome.receipt, isNull);
      expect(storage.normal, isEmpty);
    });

    test('vault mode holds the pack unopened while locked', () async {
      final storage = FakeStorage();
      final mode = VaultTransferModeController()
        ..enable(vaultInitialized: true, pinSet: true);
      final outcome = await coordinator(storage, vaultMode: mode)
          .receiveEmergencyPack(
            pack: await seal(goodDocs()),
            ownIdentity: 'family-phone',
            sessionKey: sessionKey,
          );
      expect(outcome.status, ReceiveOpenStatus.heldForVaultUnlock);
      expect(outcome.receipt, isNull);
      expect(storage.normal, isEmpty);
      expect(storage.vaultBlobs, isEmpty);
    });
  });
}