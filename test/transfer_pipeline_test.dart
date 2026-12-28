import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/engine/adaptive_channel_brain.dart';
import 'package:turbodrop/engine/delta_blocks.dart';
import 'package:turbodrop/engine/identity_trust.dart';
import 'package:turbodrop/engine/session_journal.dart';
import 'package:turbodrop/engine/transfer_pipeline.dart';
import 'package:turbodrop/engine/turbo_engine.dart';
import 'package:turbodrop/engine/zero_data_guard.dart';

const _blockSize = 128;
const _fileId = 'file1';

List<int> _fileBytes() => [
  for (var i = 0; i < 1000; i++) (i * 31 + (i ~/ _blockSize) * 17) % 256,
];

List<int> _heldBytes(List<int> bytes, List<int> changedBlocks) {
  final held = List<int>.of(bytes);
  for (final block in changedBlocks) {
    for (var i = block * _blockSize; i < (block + 1) * _blockSize; i++) {
      held[i] = (held[i] + 99) % 256;
    }
  }
  return held;
}

class _PathBox {
  TransportInterfaceKind? kind = TransportInterfaceKind.wifi;

  NetworkPathSnapshot? probe() {
    final current = kind;
    if (current == null) return null;
    return NetworkPathSnapshot(
      kind: current,
      interfaceName: current == TransportInterfaceKind.cellular
          ? 'rmnet0'
          : 'wlan0',
      localAddress: '192.168.1.10',
      boundToInterface: true,
      isMetered: false,
      at: DateTime.now(),
    );
  }
}

/// Injected sending engine: forwards each envelope to a real
/// PipelineReceiver (mirror session) and acks its verification result.
class _InjectedSender extends PipelineChunkSender {
  _InjectedSender(this.receiver);

  final PipelineReceiver receiver;
  final List<PipelineChunk> chunks = [];
  final Map<int, int> failTimes = {};
  int announceCalls = 0;
  bool announceResult = true;
  bool unverifiedAcks = false;
  void Function(PipelineChunk chunk)? afterDeliver;

  @override
  Future<bool> announceSession({
    required String sessionId,
    required String fileName,
    required int totalBytes,
  }) async {
    announceCalls++;
    return announceResult;
  }

  @override
  Future<PipelineAck> sendChunk(PipelineChunk chunk) async {
    chunks.add(chunk);
    final remaining = failTimes[chunk.blockIndex] ?? 0;
    if (remaining > 0) {
      failTimes[chunk.blockIndex] = remaining - 1;
      return const PipelineAck.failed('injected failure');
    }
    final verified = await receiver.acceptEnvelope(chunk.envelopeBytes);
    afterDeliver?.call(chunk);
    if (unverifiedAcks) return const PipelineAck.deliveredUnverified();
    return verified
        ? const PipelineAck.verified()
        : const PipelineAck.failed('receiver rejected block');
  }
}

class _World {
  _World({
    required this.bytes,
    required this.manifest,
    required this.plan,
    required this.inventory,
    required this.alice,
    required this.bob,
    required this.aliceSession,
    required this.brain,
    required this.guard,
    required this.senderJournal,
    required this.receiverJournal,
    required this.receiver,
    required this.sender,
    required this.pathBox,
    required this.pipeline,
  });

  final List<int> bytes;
  final DeltaManifest manifest;
  final DeltaPlan plan;
  final ReceiverInventory inventory;
  final DeviceIdentity alice;
  final DeviceIdentity bob;
  final MutualPairingSession aliceSession;
  final AdaptiveChannelBrain brain;
  final ZeroDataGuard guard;
  final TransferSessionJournal senderJournal;
  final TransferSessionJournal receiverJournal;
  final PipelineReceiver receiver;
  final _InjectedSender sender;
  final _PathBox pathBox;
  final TransferPipeline pipeline;

  Future<PipelineResult> send() => pipeline.sendBytes(
    fileId: _fileId,
    fileName: 'real.bin',
    bytes: bytes,
    receiverInventory: inventory,
    blockSize: _blockSize,
  );

  ResumePlan senderResume() => senderJournal.resumePlan(
    peerFingerprint: bob.fingerprint,
    merkleRootsHex: {_fileId: manifest.archive.merkleRootHex},
    now: DateTime.now(),
  );
}

Future<_World> _buildWorld({
  List<int> changedBlocks = const [2, 5],
  int initialChannels = 2,
  bool trusted = true,
  String? journalFingerprint,
  int maxAttemptsPerBlock = 3,
}) async {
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
  final aliceSession = await MutualPairingSession.establish(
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
  final bobSession = await MutualPairingSession.establish(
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

  final bytes = _fileBytes();
  final held = _heldBytes(bytes, changedBlocks);
  const delta = DeltaBlocks();
  final manifest = await delta.buildManifest(
    fileName: 'real.bin',
    bytes: bytes,
    blockSize: _blockSize,
  );
  final inventory = await delta.inventoryOf([held], blockSize: _blockSize);
  final plan = delta.plan(manifest, inventory);

  JournalFile journalFile() => JournalFile(
    fileId: _fileId,
    name: 'real.bin',
    totalBytes: bytes.length,
    blockSize: _blockSize,
    merkleRootHex: manifest.archive.merkleRootHex,
  );
  final senderJournal = TransferSessionJournal(
    sessionId: 'session-1',
    peerFingerprint: journalFingerprint ?? bob.fingerprint,
    files: [journalFile()],
    createdAt: DateTime.now(),
  );
  final receiverJournal = TransferSessionJournal(
    sessionId: 'session-1',
    peerFingerprint: alice.fingerprint,
    files: [journalFile()],
    createdAt: DateTime.now(),
  );
  final receiver = await PipelineReceiver.prepare(
    session: bobSession,
    journal: receiverJournal,
    fileId: _fileId,
    manifest: manifest,
    plan: plan,
    reusedBlockBytes: {
      for (final i in plan.reusedBlocks)
        i: held.sublist(i * _blockSize, i * _blockSize + manifest.blockLength(i)),
    },
  );

  final trustStore = TrustedDeviceStore();
  if (trusted) {
    await trustStore.trust(
      deviceId: 'bob-device',
      name: 'Bob phone',
      identityPublicKey: bob.publicKeyBytes,
      userConfirmedFingerprint: true,
      mutualAuthVerified: true,
    );
  }
  final brain = AdaptiveChannelBrain(
    local: DeviceTransferCapability(cpuCores: 4, maxChannels: 4),
    peer: DeviceTransferCapability(cpuCores: 4, maxChannels: 4),
    config: ChannelBrainConfig(
      initialChannels: initialChannels,
      minChannels: 1,
      maxChannels: 4,
      minChunkBytes: 16 * 1024,
      maxChunkBytes: 64 * 1024,
    ),
  );
  final guard = ZeroDataGuard();
  final sender = _InjectedSender(receiver);
  final pathBox = _PathBox();
  final pipeline = TransferPipeline(
    session: aliceSession,
    guard: guard,
    brain: brain,
    journal: senderJournal,
    sender: sender,
    peer: const PeerDevice(
      id: 'bob-device',
      name: 'Bob phone',
      platform: DevicePlatformKind.android,
      ip: '192.168.1.20',
      port: 53318,
      protocolLabel: 'TurboDrop',
      linkBand: '5GHz',
      estimatedMbps: 866,
      sessionToken: 'paired-token',
    ),
    remoteDeviceId: 'bob-device',
    remoteIdentityPublicKey: bob.publicKeyBytes,
    currentPath: pathBox.probe,
    trustStore: trustStore,
    cellularBytesDelta: () => 0,
    maxAttemptsPerBlock: maxAttemptsPerBlock,
  );
  return _World(
    bytes: bytes,
    manifest: manifest,
    plan: plan,
    inventory: inventory,
    alice: alice,
    bob: bob,
    aliceSession: aliceSession,
    brain: brain,
    guard: guard,
    senderJournal: senderJournal,
    receiverJournal: receiverJournal,
    receiver: receiver,
    sender: sender,
    pathBox: pathBox,
    pipeline: pipeline,
  );
}

void main() {
  test('pipeline receiver streams verified AEAD blocks to a file', () async {
    final world = await _buildWorld();
    final dir = await Directory.systemTemp.createTemp('td-pipeline-file-receiver-');
    final output = File('${dir.path}/received.bin');
    addTearDown(() => dir.delete(recursive: true));
    final held = _heldBytes(world.bytes, const [2, 5]);
    final journal = TransferSessionJournal(
      sessionId: 'file-session',
      peerFingerprint: world.alice.fingerprint,
      files: [
        JournalFile(
          fileId: _fileId,
          name: 'real.bin',
          totalBytes: world.bytes.length,
          blockSize: _blockSize,
          merkleRootHex: world.manifest.archive.merkleRootHex,
        ),
      ],
      createdAt: DateTime.now(),
    );
    final receiver = await PipelineReceiver.prepareToFile(
      session: world.receiver.session,
      journal: journal,
      fileId: _fileId,
      manifest: world.manifest,
      plan: world.plan,
      outputFile: output,
      readReusedBlock: (index) async {
        final start = index * _blockSize;
        return held.sublist(start, start + world.manifest.blockLength(index));
      },
    );

    for (final index in world.plan.missingBlocks) {
      final start = index * _blockSize;
      final plaintext = world.bytes.sublist(
        start,
        start + world.manifest.blockLength(index),
      );
      final sealed = await world.aliceSession.sealChunk(
        fileId: _fileId,
        chunkIndex: index,
        plaintext: plaintext,
      );
      expect(
        await receiver.acceptEnvelope(
          encodeSealedBlockEnvelope(_fileId, index, sealed),
        ),
        isTrue,
      );
    }
    final verifiedFile = await receiver.assembleVerifiedFile();
    expect(verifiedFile, output);
    expect(await output.readAsBytes(), world.bytes);
    expect(journal.state, SessionState.completed);
  });

  test('sendFile streams authenticated blocks from a file-backed source', () async {
    final world = await _buildWorld();
    final directory = await Directory.systemTemp.createTemp('td-pipeline-file-');
    final source = File('${directory.path}/real.bin');
    await source.writeAsBytes(world.bytes, flush: true);
    addTearDown(() => directory.delete(recursive: true));

    final result = await world.pipeline.sendFile(
      fileId: _fileId,
      filePath: source.path,
      receiverInventory: world.inventory,
      blockSize: _blockSize,
    );

    expect(result.status, PipelineStatus.completed);
    expect(result.journaledBlocks, world.plan.missingBlocks.length);
    expect(await world.receiver.assembleVerified(), world.bytes);
  });

  group('integration 1 transfer pipeline', () {
    test(
      'real file: only missing blocks, sealed, over brain channels, '
      'journaled on receiver verification',
      () async {
        final world = await _buildWorld();
        expect(world.plan.missingBlocks, [2, 5]);
        expect(world.plan.reusedBlocks, [0, 1, 3, 4, 6, 7]);

        final dir = await Directory.systemTemp.createTemp('td-pipeline-');
        addTearDown(() => dir.delete(recursive: true));
        final file = File('${dir.path}/real.bin');
        await file.writeAsBytes(world.bytes, flush: true);

        final result = await world.pipeline.sendFile(
          fileId: _fileId,
          filePath: file.path,
          receiverInventory: world.inventory,
          blockSize: _blockSize,
        );

        expect(result.status, PipelineStatus.completed);
        expect(result.sentBlocks, 2);
        expect(result.journaledBlocks, 2);
        expect(result.plaintextBytesSent, world.plan.bytesToSend);
        expect(world.sender.announceCalls, 1);
        expect(
          world.sender.chunks.map((c) => c.blockIndex).toSet(),
          {2, 5},
          reason: 'reused blocks must never cross the wire',
        );
        final counters = <int>{};
        for (final chunk in world.sender.chunks) {
          expect(chunk.channelId, inInclusiveRange(0, 3));
          final envelope = decodeSealedBlockEnvelope(chunk.envelopeBytes);
          expect(envelope.blockIndex, chunk.blockIndex);
          expect(counters.add(envelope.sealed.counter), isTrue);
          final plaintext = world.bytes.sublist(
            chunk.blockIndex * _blockSize,
            (chunk.blockIndex + 1) * _blockSize,
          );
          expect(envelope.sealed.cipherText, isNot(plaintext));
        }
        expect(world.brain.completedUnits, 2);
        expect(world.brain.hasMeasurements, isTrue);
        expect(result.proof.localBytes, result.envelopeBytesSent);
        expect(result.proof.zeroDataProven, isTrue);
        expect(world.senderJournal.state, SessionState.completed);
        expect(await world.receiver.assembleVerified(), world.bytes);
        expect(world.receiverJournal.state, SessionState.completed);
      },
    );

    test('identical file at receiver sends zero blocks and completes',
        () async {
      final world = await _buildWorld(changedBlocks: const []);
      final result = await world.send();
      expect(result.status, PipelineStatus.completed);
      expect(result.sentBlocks, 0);
      expect(world.sender.chunks, isEmpty);
      expect(await world.receiver.assembleVerified(), world.bytes);
    });

    test('refuses to start on a cellular path; nothing is sent', () async {
      final world = await _buildWorld();
      world.pathBox.kind = TransportInterfaceKind.cellular;
      await expectLater(
        world.send(),
        throwsA(
          isA<PipelineRefused>().having((e) => e.code, 'code', 'cellular_path'),
        ),
      );
      expect(world.sender.chunks, isEmpty);
      expect(world.sender.announceCalls, 0);
      expect(world.senderJournal.generation, 0);
    });

    test('refuses an untrusted device before any send', () async {
      final world = await _buildWorld(trusted: false);
      await expectLater(
        world.send(),
        throwsA(
          isA<PipelineRefused>()
              .having((e) => e.code, 'code', 'untrusted_device'),
        ),
      );
      expect(world.sender.chunks, isEmpty);
      expect(world.sender.announceCalls, 0);
    });

    test('refuses a journal bound to a different peer fingerprint',
        () async {
      final probe = await _buildWorld();
      final world = await _buildWorld(
        journalFingerprint: probe.alice.fingerprint,
      );
      await expectLater(
        world.send(),
        throwsA(
          isA<PipelineRefused>().having(
            (e) => e.code,
            'code',
            'peer_fingerprint_mismatch',
          ),
        ),
      );
      expect(world.sender.chunks, isEmpty);
    });

    test('announce refusal sends nothing and journals nothing', () async {
      final world = await _buildWorld();
      world.sender.announceResult = false;
      await expectLater(
        world.send(),
        throwsA(
          isA<PipelineRefused>()
              .having((e) => e.code, 'code', 'announce_refused'),
        ),
      );
      expect(world.sender.chunks, isEmpty);
      expect(world.senderJournal.generation, 0);
      expect(world.guard.running, isFalse);
    });

    test('path loss mid-transfer stops new blocks; journal resumes rest',
        () async {
      final world = await _buildWorld(initialChannels: 1);
      world.sender.afterDeliver = (_) => world.pathBox.kind = null;
      final result = await world.send();
      expect(result.status, PipelineStatus.stopped);
      expect(result.stopCode, 'local_path_lost');
      expect(result.sentBlocks, 1);
      expect(result.journaledBlocks, 1);
      expect(world.sender.chunks, hasLength(1));
      expect(world.senderJournal.state, SessionState.interrupted);
      final resume = world.senderResume();
      expect(resume.missingByFile[_fileId], hasLength(1));
      expect(
        resume.missingByFile[_fileId],
        isNot(contains(world.sender.chunks.single.blockIndex)),
      );
    });

    test('delivered but unverified acks never advance the journal',
        () async {
      final world = await _buildWorld();
      world.sender.unverifiedAcks = true;
      final result = await world.send();
      expect(result.status, PipelineStatus.deliveredUnverified);
      expect(result.sentBlocks, 2);
      expect(result.journaledBlocks, 0);
      expect(world.senderJournal.state, isNot(SessionState.completed));
      expect(world.senderResume().missingByFile[_fileId], [2, 5]);
    });

    test('a failed block is retried through the brain and completes',
        () async {
      final world = await _buildWorld();
      world.sender.failTimes[2] = 1;
      final result = await world.send();
      expect(result.status, PipelineStatus.completed);
      expect(
        world.sender.chunks.where((c) => c.blockIndex == 2),
        hasLength(2),
      );
      expect(await world.receiver.assembleVerified(), world.bytes);
    });

    test('permanent block failure fails the run and interrupts journal',
        () async {
      final world = await _buildWorld(
        initialChannels: 1,
        maxAttemptsPerBlock: 2,
      );
      world.sender.failTimes[5] = 99;
      final result = await world.send();
      expect(result.status, PipelineStatus.failed);
      expect(
        world.sender.chunks.where((c) => c.blockIndex == 5),
        hasLength(2),
      );
      expect(world.senderJournal.state, SessionState.interrupted);
      expect(world.senderResume().missingByFile[_fileId], contains(5));
    });

    test('receiver journals only opened, hash-verified blocks', () async {
      final world = await _buildWorld();
      final generationAfterReused = world.receiverJournal.generation;
      expect(generationAfterReused, world.plan.reusedBlocks.length);

      final blockIndex = world.plan.missingBlocks.first;
      final plaintext = world.bytes.sublist(
        blockIndex * _blockSize,
        (blockIndex + 1) * _blockSize,
      );
      final sealed = await world.aliceSession.sealChunk(
        fileId: _fileId,
        chunkIndex: blockIndex,
        plaintext: plaintext,
      );
      final envelope = encodeSealedBlockEnvelope(_fileId, blockIndex, sealed);
      final tampered = encodeSealedBlockEnvelope(
        _fileId,
        blockIndex,
        SealedChunk(
          counter: sealed.counter,
          cipherText: [sealed.cipherText.first ^ 1, ...sealed.cipherText.skip(1)],
          mac: sealed.mac,
        ),
      );
      expect(await world.receiver.acceptEnvelope(tampered), isFalse);
      expect(world.receiverJournal.generation, generationAfterReused);

      expect(await world.receiver.acceptEnvelope(envelope), isTrue);
      expect(world.receiverJournal.generation, generationAfterReused + 1);
      // Replay of the same sealed chunk is rejected, not re-journaled.
      expect(await world.receiver.acceptEnvelope(envelope), isFalse);
      expect(world.receiverJournal.generation, generationAfterReused + 1);
    });

    test(
      'TurboEngine adapter uses the real engine interface and cleans '
      'its staged envelope (non-local peer refused by the engine)',
      () async {
        final engine = TurboEngine();
        addTearDown(engine.dispose);
        final dir = await Directory.systemTemp.createTemp('td-stage-');
        addTearDown(() => dir.delete(recursive: true));
        final adapter = TurboEngineChunkSender(
          engine: engine,
          peer: const PeerDevice(
            id: 'far-device',
            name: 'Far device',
            platform: DevicePlatformKind.android,
            ip: '8.8.8.8',
            port: 53318,
            protocolLabel: 'TurboDrop',
            linkBand: '5GHz',
            estimatedMbps: 866,
            sessionToken: 'paired-token',
          ),
          senderName: 'Alice phone',
          stagingDirectory: dir.path,
        );
        expect(
          await adapter.announceSession(
            sessionId: 'session-1',
            fileName: 'real.bin',
            totalBytes: 1000,
          ),
          isFalse,
        );
        final sealed = SealedChunk(
          counter: 0,
          cipherText: const [1, 2, 3],
          mac: List<int>.filled(16, 0),
        );
        final ack = await adapter.sendChunk(
          PipelineChunk(
            fileId: _fileId,
            blockIndex: 0,
            channelId: 0,
            sealed: sealed,
            envelopeBytes: encodeSealedBlockEnvelope(_fileId, 0, sealed),
          ),
        );
        expect(ack.delivered, isFalse);
        expect(ack.blockVerified, isFalse);
        expect(await dir.list().toList(), isEmpty);
      },
    );
  });
}