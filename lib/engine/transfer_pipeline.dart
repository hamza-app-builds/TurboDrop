import 'dart:convert';
import 'dart:io';

import '../core/models.dart';
import 'adaptive_channel_brain.dart';
import 'archive_integrity.dart';
import 'delta_blocks.dart';
import 'identity_trust.dart';
import 'session_journal.dart';
import 'turbo_engine.dart';
import 'zero_data_guard.dart';

/// Integration 1 — the transfer coordination layer.
///
/// This is the first place the protocol units actually meet the engine:
/// identity_trust (mutual-auth session + AEAD sealing + saved trust),
/// zero_data_guard (bound local path or no start, latched stop on path
/// loss), delta_blocks (only the blocks the receiver lacks cross the
/// wire), adaptive_channel_brain (missing blocks are scheduled over its
/// channels, measured samples fed back), session_journal (a block is
/// journaled only after the receiver verified it), and turbo_engine
/// (the current engine interface carries each sealed block, see
/// [TurboEngineChunkSender]).
///
/// Enforced order in [TransferPipeline.sendFile] and [sendBytes]:
///   1. The session object can only exist after both pairing signatures
///      verified (MutualPairingSession has no public constructor), the
///      journal must be bound to this peer's identity fingerprint, and
///      a supplied trust store must hold this exact identity key.
///   2. The zero-data guard must accept a bound local path to a local
///      peer address. Nothing is announced or sent before that.
///   3. Only delta-missing blocks are enqueued to the brain; every one
///      is AEAD-sealed before it reaches the sender.
///   4. The path probe is re-checked before every block send and the
///      guard latches a stop on loss/reroute/staleness/cellular bytes;
///      no new block starts after a stop.
///   5. The journal records a block only on a receiver-verified ack
///      (or, for reused blocks, on the receiver's content-hash
///      inventory claim received over the authenticated session; the
///      receiver side independently hash-verifies its reused bytes in
///      [PipelineReceiver.prepare] before journaling them).
///
/// Honest integration limits:
/// * The current engine interface sends whole files by path, so
///   [TurboEngineChunkSender] stages each sealed block envelope as a
///   temp file and sends it with maxParallelStreams: 1 — parallelism
///   comes from brain channels running concurrently. Engine success
///   proves the envelope file arrived intact (receiver CRC in the
///   existing protocol), NOT that the receiver opened the AEAD chunk
///   or verified the block hash, so that adapter honestly reports
///   blockVerified: false and the sender journal does not advance on
///   it. A receiver endpoint that answers with [PipelineReceiver]
///   verification is the next integration step; until then a run over
///   the real engine ends as deliveredUnverified, never "completed".
/// * An in-flight engine send cannot be cancelled through the current
///   interface; a path stop prevents new blocks, in-flight ones finish
///   and their verified acks are still journaled truthfully.
/// * DeltaBlocks works on in-memory bytes, so the source file is read
///   whole; very large files need a streaming manifest builder first.
/// * This file imports dart:io (temp staging + file read), like
///   zero_data_guard already does through local_network_policy; it is
///   not web-safe until the platform layer supplies those pieces.
/// * The brain may split a straggler unit; a split block would break
///   the one-sealed-chunk-per-block mapping, so block sizes that could
///   be split (>= 2 * minStealBytes) are refused up front instead of
///   being handled incorrectly.

/// Refusal before anything was sent: no authenticated/trusted peer, no
/// bound local path, or a journal that does not match this transfer.
class PipelineRefused implements Exception {
  const PipelineRefused(this.code, this.reasonAr);
  final String code;
  final String reasonAr;
  @override
  String toString() => 'PipelineRefused($code): $reasonAr';
}

enum PipelineStatus { completed, deliveredUnverified, stopped, failed }

/// One sealed missing block handed to the transport.
class PipelineChunk {
  const PipelineChunk({
    required this.fileId,
    required this.blockIndex,
    required this.channelId,
    required this.sealed,
    required this.envelopeBytes,
  });

  final String fileId;
  final int blockIndex;

  /// Brain channel this block was scheduled on.
  final int channelId;
  final SealedChunk sealed;

  /// Wire form of [sealed] (see [encodeSealedBlockEnvelope]).
  final List<int> envelopeBytes;
}

/// Transport acknowledgement. [delivered] means the envelope arrived;
/// [blockVerified] means the receiver opened the AEAD chunk and the
/// block hash matched the manifest. Only the latter advances the
/// journal — delivery alone is never recorded as verified progress.
class PipelineAck {
  const PipelineAck({
    required this.delivered,
    required this.blockVerified,
    this.errorMessage,
  });

  const PipelineAck.verified()
    : delivered = true,
      blockVerified = true,
      errorMessage = null;

  const PipelineAck.deliveredUnverified()
    : delivered = true,
      blockVerified = false,
      errorMessage = null;

  const PipelineAck.failed(String message)
    : delivered = false,
      blockVerified = false,
      errorMessage = message;

  final bool delivered;
  final bool blockVerified;
  final String? errorMessage;
}

/// The sending engine port. Production uses [TurboEngineChunkSender];
/// tests inject a sender wired to a real [PipelineReceiver].
abstract class PipelineChunkSender {
  /// Announce the session before blocks flow. Returning false refuses
  /// the transfer before any block is sent.
  Future<bool> announceSession({
    required String sessionId,
    required String fileName,
    required int totalBytes,
  }) async => true;

  Future<PipelineAck> sendChunk(PipelineChunk chunk);
}

/// Adapter onto the current engine interface (turbo_engine.dart).
///
/// Each sealed envelope is staged to a temp file in [stagingDirectory]
/// and sent through TurboEngine.sendRealFileToPeer with a single
/// stream, so the brain — not the engine's internal fan-out — decides
/// how many blocks are in flight. The temp file is always removed.
class TurboEngineChunkSender extends PipelineChunkSender {
  TurboEngineChunkSender({
    required this.engine,
    required this.peer,
    required this.senderName,
    required this.stagingDirectory,
    this.speedProfile = SpeedProfile.hyperTurbo,
  });

  final TurboEngine engine;
  final PeerDevice peer;
  final String senderName;
  final String stagingDirectory;
  final SpeedProfile speedProfile;

  @override
  Future<bool> announceSession({
    required String sessionId,
    required String fileName,
    required int totalBytes,
  }) {
    return engine.notifySessionStart(
      peer: peer,
      sessionId: sessionId,
      senderName: senderName,
      files: [SessionManifestFile(fileName: fileName, sizeBytes: totalBytes)],
    );
  }

  @override
  Future<PipelineAck> sendChunk(PipelineChunk chunk) async {
    final dir = Directory(stagingDirectory);
    await dir.create(recursive: true);
    // fileId is restricted to [a-zA-Z0-9_-] by the sealing layer, so
    // this staged name cannot escape the staging directory.
    final staged = File(
      '$stagingDirectory/td_${chunk.fileId}_${chunk.blockIndex}'
      '_${chunk.sealed.counter}.sealed',
    );
    try {
      await staged.writeAsBytes(chunk.envelopeBytes, flush: true);
      final result = await engine.sendRealFileToPeer(
        peer: peer,
        filePath: staged.path,
        fileName: '${chunk.fileId}.block${chunk.blockIndex}.sealed',
        senderName: senderName,
        speedProfile: speedProfile,
        maxParallelStreams: 1,
      );
      if (!result.success) {
        return PipelineAck.failed(
          result.errorMessage ?? 'engine send failed',
        );
      }
      // Engine success = envelope file stored + CRC-checked by the
      // existing protocol. It is not receiver block verification.
      return const PipelineAck.deliveredUnverified();
    } finally {
      if (await staged.exists()) await staged.delete();
    }
  }
}

class PipelineProgress {
  const PipelineProgress({
    required this.fileId,
    required this.deliveredBlocks,
    required this.missingBlocks,
    required this.journaledBlocks,
  });
  final String fileId;
  final int deliveredBlocks;
  final int missingBlocks;
  final int journaledBlocks;
}

class PipelineResult {
  const PipelineResult({
    required this.status,
    required this.plan,
    required this.sentBlocks,
    required this.journaledBlocks,
    required this.envelopeBytesSent,
    required this.plaintextBytesSent,
    required this.proof,
    this.stopCode,
    this.errorMessage,
  });

  final PipelineStatus status;
  final DeltaPlan plan;

  /// Missing blocks the transport accepted (delivered).
  final int sentBlocks;

  /// Missing blocks journaled after a receiver-verified ack.
  final int journaledBlocks;
  final int envelopeBytesSent;
  final int plaintextBytesSent;

  /// Zero-data proof captured before the guard session was ended.
  final ZeroDataProof proof;
  final String? stopCode;
  final String? errorMessage;

  bool get completed => status == PipelineStatus.completed;
}

/// Sender-side coordinator. One instance per peer/session; [sendBytes]
/// runs one file at a time.
class TransferPipeline {
  TransferPipeline({
    required this.session,
    required this.guard,
    required this.brain,
    required this.journal,
    required this.sender,
    required this.peer,
    required this.remoteDeviceId,
    required this.remoteIdentityPublicKey,
    required this.currentPath,
    this.trustStore,
    this.cellularBytesDelta,
    this.maxAttemptsPerBlock = 3,
    DateTime Function()? clock,
    this.onProgress,
  }) : _clock = clock ?? DateTime.now {
    if (maxAttemptsPerBlock < 1) {
      throw ArgumentError.value(
        maxAttemptsPerBlock,
        'maxAttemptsPerBlock',
        'must be >= 1',
      );
    }
  }

  /// Authenticated session; existence implies mutual authentication.
  final MutualPairingSession session;
  final ZeroDataGuard guard;
  final AdaptiveChannelBrain brain;
  final TransferSessionJournal journal;
  final PipelineChunkSender sender;
  final PeerDevice peer;
  final String remoteDeviceId;
  final List<int> remoteIdentityPublicKey;

  /// Platform path probe, consulted before start and before every
  /// block send. Null means the local path is gone.
  final NetworkPathSnapshot? Function() currentPath;

  /// When supplied, the peer identity must be saved-trusted.
  final TrustedDeviceStore? trustStore;

  /// Measured cellular byte delta since the last block, when the
  /// platform can measure it. Null = unmeasured (never claimed zero).
  final int? Function()? cellularBytesDelta;

  final int maxAttemptsPerBlock;
  final void Function(PipelineProgress progress)? onProgress;
  final DateTime Function() _clock;

  bool _running = false;
  int _runSequence = 0;

  /// OS network-change callback entry point. A lost/rerouted path
  /// latches the guard stop; the send loop then starts no new block.
  void notifyPathChange(NetworkPathSnapshot? path) {
    if (!_running) return;
    guard.onPathChange(path);
  }

  Future<PipelineResult> sendFile({
    required String fileId,
    required String filePath,
    required ReceiverInventory receiverInventory,
    int blockSize = ArchiveIntegrity.defaultBlockSize,
  }) async {
    final file = File(filePath);
    final fileName = filePath.split(RegExp(r'[/\\\\]')).last;
    const delta = DeltaBlocks();
    final manifest = await delta.buildManifestFromFile(
      file: file,
      fileName: fileName,
      blockSize: blockSize,
    );
    return _sendManifest(
      fileId: fileId,
      fileName: fileName,
      manifest: manifest,
      receiverInventory: receiverInventory,
      blockSize: blockSize,
      readBlock: (index) async {
        if (await file.length() != manifest.totalBytes) {
          throw StateError('source file size changed after manifest creation');
        }
        final handle = await file.open(mode: FileMode.read);
        try {
          await handle.setPosition(index * blockSize);
          return await handle.read(manifest.blockLength(index));
        } finally {
          await handle.close();
        }
      },
    );
  }

  Future<PipelineResult> sendBytes({
    required String fileId,
    required String fileName,
    required List<int> bytes,
    required ReceiverInventory receiverInventory,
    int blockSize = ArchiveIntegrity.defaultBlockSize,
  }) async {
    const delta = DeltaBlocks();
    final manifest = await delta.buildManifest(
      fileName: fileName,
      bytes: bytes,
      blockSize: blockSize,
    );
    return _sendManifest(
      fileId: fileId,
      fileName: fileName,
      manifest: manifest,
      receiverInventory: receiverInventory,
      blockSize: blockSize,
      readBlock: (index) async {
        final start = index * blockSize;
        return bytes.sublist(start, start + manifest.blockLength(index));
      },
    );
  }

  Future<PipelineResult> _sendManifest({
    required String fileId,
    required String fileName,
    required DeltaManifest manifest,
    required ReceiverInventory receiverInventory,
    required int blockSize,
    required Future<List<int>> Function(int index) readBlock,
  }) async {
    if (_running) throw StateError('a pipeline transfer is already running');
    if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(fileId) ||
        fileId.length > 96) {
      throw ArgumentError.value(fileId, 'fileId', 'invalid file id');
    }
    if (blockSize <= 0 ||
        blockSize != manifest.blockSize ||
        blockSize >= 2 * brain.config.minStealBytes) {
      throw ArgumentError.value(
        blockSize,
        'blockSize',
        'must be positive and below the brain straggler-split threshold',
      );
    }
    final fingerprint = await DeviceIdentity.fingerprintOf(
      remoteIdentityPublicKey,
    );
    if (journal.peerFingerprint != fingerprint) {
      throw const PipelineRefused(
        'peer_fingerprint_mismatch',
        'بصمة الجهاز لا تطابق الجلسة المسجلة، فتوقف النقل.',
      );
    }
    final store = trustStore;
    if (store != null &&
        !store.isTrusted(remoteDeviceId, remoteIdentityPublicKey)) {
      throw const PipelineRefused(
        'untrusted_device',
        'الجهاز غير موثوق محفوظًا، فتوقف النقل.',
      );
    }
    final delta = const DeltaBlocks();
    JournalFile? journalFile;
    for (final f in journal.files) {
      if (f.fileId == fileId) journalFile = f;
    }
    if (journalFile == null) {
      throw const PipelineRefused(
        'journal_file_missing',
        'الملف غير مسجل في جورنال الجلسة، فتوقف النقل.',
      );
    }
    if (journalFile.merkleRootHex.toLowerCase() !=
            manifest.archive.merkleRootHex.toLowerCase() ||
        journalFile.blockSize != manifest.blockSize ||
        journalFile.totalBytes != manifest.totalBytes) {
      throw const PipelineRefused(
        'journal_manifest_mismatch',
        'بيانات الملف لا تطابق الجورنال، فتوقف النقل.',
      );
    }
    final plan = delta.plan(manifest, receiverInventory);
    if (journal.state == SessionState.completed ||
        journal.state == SessionState.cancelled) {
      throw const PipelineRefused(
        'journal_closed',
        'جلسة الجورنال منتهية، فتوقف النقل.',
      );
    }

    // 2. Zero-data guard: no bound local path, no start, nothing sent.
    final initialPath = currentPath();
    if (initialPath == null) {
      throw const PipelineRefused(
        'local_path_lost',
        'لا يوجد مسار محلي مؤكد، فتوقف النقل لحماية الباقة.',
      );
    }
    final beginDecision = guard.begin(
      sessionId: journal.sessionId,
      peerAddress: peer.ip,
      path: initialPath,
    );
    if (!beginDecision.allowed) {
      throw PipelineRefused(beginDecision.code, beginDecision.reasonAr);
    }

    _running = true;
    _runSequence++;
    var sentBlocks = 0;
    var journaledBlocks = 0;
    var envelopeBytesSent = 0;
    var plaintextBytesSent = 0;
    String? stopCode;
    String? failure;
    try {
      final announced = await sender.announceSession(
        sessionId: journal.sessionId,
        fileName: fileName,
        totalBytes: manifest.totalBytes,
      );
      if (!announced) {
        throw const PipelineRefused(
          'announce_refused',
          'رفض الطرف الآخر بدء الجلسة، فتوقف النقل.',
        );
      }

      // Reused blocks: receiver's inventory claim over the
      // authenticated session. Missing blocks journal only on ack.
      for (final index in plan.reusedBlocks) {
        journal.markBlockVerified(fileId, index, now: _clock());
      }

      final unitBlock = <String, int>{};
      brain.enqueue([
        for (final index in plan.missingBlocks)
          ChannelWorkUnit(
            id: '$fileId/block/$index/run$_runSequence',
            bytes: manifest.blockLength(index),
            fileId: fileId,
            offset: index * blockSize,
          ),
      ]);
      for (final index in plan.missingBlocks) {
        unitBlock['$fileId/block/$index/run$_runSequence'] = index;
      }
      final attempts = <int, int>{};

      Future<void> runAssignment(ChannelAssignment assignment) async {
        final blockIndex = unitBlock[assignment.unit.id]!;
        // 4. Path re-check before every block; a latched stop starts
        // no new block and returns the unit to the brain queue.
        var decision = guard.onPathChange(currentPath());
        if (decision.allowed) decision = guard.checkFresh(_clock());
        if (!decision.allowed) {
          stopCode ??= decision.code;
          brain.fail(assignment.channelId, assignment.unit.id);
          return;
        }
        attempts[blockIndex] = (attempts[blockIndex] ?? 0) + 1;
        final plaintext = await readBlock(blockIndex);
        if (plaintext.length != manifest.blockLength(blockIndex) ||
            await const ArchiveIntegrity().leafHashHex(blockIndex, plaintext) !=
                manifest.archive.blockHashesHex[blockIndex]) {
          throw StateError('source file changed after manifest creation');
        }
        // 3. Every missing block is sealed before it reaches the wire.
        final sealed = await session.sealChunk(
          fileId: fileId,
          chunkIndex: blockIndex,
          plaintext: plaintext,
        );
        final envelope = encodeSealedBlockEnvelope(fileId, blockIndex, sealed);
        final stopwatch = Stopwatch()..start();
        PipelineAck ack;
        try {
          ack = await sender.sendChunk(
            PipelineChunk(
              fileId: fileId,
              blockIndex: blockIndex,
              channelId: assignment.channelId,
              sealed: sealed,
              envelopeBytes: envelope,
            ),
          );
        } catch (e) {
          ack = PipelineAck.failed('$e');
        }
        stopwatch.stop();

        if (!ack.delivered) {
          brain.fail(assignment.channelId, assignment.unit.id);
          if ((attempts[blockIndex] ?? 0) >= maxAttemptsPerBlock) {
            failure ??=
                'block_send_failed:$blockIndex:${ack.errorMessage ?? ''}';
          }
          return;
        }

        sentBlocks++;
        envelopeBytesSent += envelope.length;
        plaintextBytesSent += plaintext.length;
        brain.complete(
          assignment.channelId,
          assignment.unit.id,
          elapsed: stopwatch.elapsed,
        );
        final byteDecision = guard.recordBytes(
          localBytesDelta: envelope.length,
          cellularBytesDelta: cellularBytesDelta?.call(),
        );
        if (!byteDecision.allowed) stopCode ??= byteDecision.code;
        // 5. Journal only what the receiver verified.
        if (ack.blockVerified &&
            journal.markBlockVerified(fileId, blockIndex, now: _clock())) {
          journaledBlocks++;
        }
        onProgress?.call(
          PipelineProgress(
            fileId: fileId,
            deliveredBlocks: sentBlocks,
            missingBlocks: plan.missingBlocks.length,
            journaledBlocks: journaledBlocks,
          ),
        );
      }

      while (!brain.isDrained && stopCode == null && failure == null) {
        final assignments = brain.pump(now: _clock());
        if (assignments.isEmpty) {
          failure = 'no_channel_available';
          break;
        }
        await Future.wait([
          for (final assignment in assignments) runAssignment(assignment),
        ]);
        if (guard.stopped) stopCode ??= guard.proof().stopCode;
      }
    } catch (_) {
      guard.end();
      rethrow;
    } finally {
      _running = false;
    }

    final PipelineStatus status;
    if (stopCode != null) {
      journal.interrupt(stopCode!, now: _clock());
      status = PipelineStatus.stopped;
    } else if (failure != null) {
      journal.interrupt(failure!, now: _clock());
      status = PipelineStatus.failed;
    } else if (journal.tryComplete(now: _clock())) {
      status = PipelineStatus.completed;
    } else {
      status = PipelineStatus.deliveredUnverified;
    }
    final proof = guard.proof();
    // The guard session ends with the run; resuming needs a fresh
    // begin() on a re-confirmed local path, never a silent continue.
    guard.end();
    return PipelineResult(
      status: status,
      plan: plan,
      sentBlocks: sentBlocks,
      journaledBlocks: journaledBlocks,
      envelopeBytesSent: envelopeBytesSent,
      plaintextBytesSent: plaintextBytesSent,
      proof: proof,
      stopCode: stopCode,
      errorMessage: failure,
    );
  }
}

/// Receiver side of the same pipeline: opens sealed blocks, verifies
/// each against the delta manifest, and journals only verified ones.
class PipelineReceiver {
  PipelineReceiver._({
    required this.session,
    required this.journal,
    required this.fileId,
    this.assembly,
    this.fileAssembly,
    required this._clock,
  });

  final MutualPairingSession session;
  final TransferSessionJournal journal;
  final String fileId;
  final DeltaAssembly? assembly;
  final FileDeltaAssembly? fileAssembly;
  final DateTime Function() _clock;

  static void _validateJournal({
    required TransferSessionJournal journal,
    required String fileId,
    required DeltaManifest manifest,
  }) {
    JournalFile? journalFile;
    for (final f in journal.files) {
      if (f.fileId == fileId) journalFile = f;
    }
    if (journalFile == null ||
        journalFile.merkleRootHex.toLowerCase() !=
            manifest.archive.merkleRootHex.toLowerCase() ||
        journalFile.blockSize != manifest.blockSize ||
        journalFile.totalBytes != manifest.totalBytes) {
      throw const PipelineRefused(
        'journal_manifest_mismatch',
        'بيانات الملف لا تطابق الجورنال، فتوقف الاستقبال.',
      );
    }
  }

  /// In-memory receiver retained for small files and deterministic tests.
  static Future<PipelineReceiver> prepare({
    required MutualPairingSession session,
    required TransferSessionJournal journal,
    required String fileId,
    required DeltaManifest manifest,
    required DeltaPlan plan,
    required Map<int, List<int>> reusedBlockBytes,
    DateTime Function()? clock,
  }) async {
    _validateJournal(journal: journal, fileId: fileId, manifest: manifest);
    const delta = DeltaBlocks();
    for (final index in plan.reusedBlocks) {
      final block = reusedBlockBytes[index];
      if (block == null ||
          block.length != manifest.blockLength(index) ||
          await delta.contentHashHex(block) !=
              manifest.contentHashesHex[index] ||
          await const ArchiveIntegrity().leafHashHex(index, block) !=
              manifest.archive.blockHashesHex[index]) {
        throw StateError('reused block $index failed hash verification');
      }
    }
    final receiver = PipelineReceiver._(
      session: session,
      journal: journal,
      fileId: fileId,
      assembly: DeltaAssembly(
        manifest: manifest,
        plan: plan,
        reusedBlockBytes: reusedBlockBytes,
      ),
      clock: clock ?? DateTime.now,
    );
    for (final index in plan.reusedBlocks) {
      journal.markBlockVerified(fileId, index, now: receiver._clock());
    }
    return receiver;
  }

  /// File-backed receiver for large transfers. Reused blocks are fetched
  /// individually and verified before any progress is journaled.
  static Future<PipelineReceiver> prepareToFile({
    required MutualPairingSession session,
    required TransferSessionJournal journal,
    required String fileId,
    required DeltaManifest manifest,
    required DeltaPlan plan,
    required File outputFile,
    required Future<List<int>?> Function(int blockIndex) readReusedBlock,
    DateTime Function()? clock,
  }) async {
    _validateJournal(journal: journal, fileId: fileId, manifest: manifest);
    final fileAssembly = await FileDeltaAssembly.create(
      manifest: manifest,
      plan: plan,
      outputFile: outputFile,
      readReusedBlock: readReusedBlock,
    );
    final receiver = PipelineReceiver._(
      session: session,
      journal: journal,
      fileId: fileId,
      fileAssembly: fileAssembly,
      clock: clock ?? DateTime.now,
    );
    for (final index in plan.reusedBlocks) {
      journal.markBlockVerified(fileId, index, now: receiver._clock());
    }
    return receiver;
  }

  /// Opens one authenticated envelope and journals only a block that passed
  /// AEAD, position-bound hash, and manifest content-hash verification.
  Future<bool> acceptEnvelope(List<int> envelopeBytes) async {
    final SealedBlockEnvelope envelope;
    try {
      envelope = decodeSealedBlockEnvelope(envelopeBytes);
    } on FormatException {
      return false;
    }
    if (envelope.fileId != fileId) return false;
    final List<int> plaintext;
    try {
      plaintext = await session.openChunk(
        fileId: fileId,
        chunkIndex: envelope.blockIndex,
        sealed: envelope.sealed,
      );
    } catch (_) {
      return false;
    }
    final accepted = fileAssembly != null
        ? await fileAssembly!.acceptBlock(envelope.blockIndex, plaintext)
        : await assembly!.acceptBlock(envelope.blockIndex, plaintext);
    if (accepted) {
      journal.markBlockVerified(fileId, envelope.blockIndex, now: _clock());
    }
    return accepted;
  }

  /// Small-file in-memory assembly. Use [assembleVerifiedFile] for large files.
  Future<List<int>?> assembleVerified() async {
    final memoryAssembly = assembly;
    if (memoryAssembly == null) {
      throw StateError('This receiver is file-backed; use assembleVerifiedFile.');
    }
    final bytes = await memoryAssembly.assembleVerified();
    if (bytes != null) journal.tryComplete(now: _clock());
    return bytes;
  }

  /// Commits journal completion only after the streamed file manifest matches.
  Future<File?> assembleVerifiedFile() async {
    final fileAssembly = this.fileAssembly;
    if (fileAssembly == null) {
      throw StateError('This receiver is memory-backed; use assembleVerified.');
    }
    final file = await fileAssembly.finalizeVerified();
    if (file != null) journal.tryComplete(now: _clock());
    return file;
  }

  Future<void> close() async {
    await fileAssembly?.close();
  }
}

class SealedBlockEnvelope {
  const SealedBlockEnvelope({
    required this.fileId,
    required this.blockIndex,
    required this.sealed,
  });
  final String fileId;
  final int blockIndex;
  final SealedChunk sealed;
}

/// Wire encoding of one sealed block: JSON header + base64 ciphertext.
/// No plaintext, file name or content hash leaves in the envelope.
List<int> encodeSealedBlockEnvelope(
  String fileId,
  int blockIndex,
  SealedChunk sealed,
) {
  return utf8.encode(
    jsonEncode({
      'v': 1,
      'fileId': fileId,
      'blockIndex': blockIndex,
      'counter': sealed.counter,
      'cipherText': base64.encode(sealed.cipherText),
      'mac': base64.encode(sealed.mac),
    }),
  );
}

SealedBlockEnvelope decodeSealedBlockEnvelope(List<int> wire) {
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(wire));
  } catch (_) {
    throw const FormatException('malformed sealed block envelope');
  }
  if (decoded is! Map<String, dynamic> || decoded['v'] != 1) {
    throw const FormatException('unsupported sealed block envelope');
  }
  final fileId = decoded['fileId'];
  final blockIndex = decoded['blockIndex'];
  final counter = decoded['counter'];
  final cipherText = decoded['cipherText'];
  final mac = decoded['mac'];
  if (fileId is! String ||
      !RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(fileId) ||
      blockIndex is! int ||
      blockIndex < 0 ||
      counter is! int ||
      counter < 0 ||
      cipherText is! String ||
      mac is! String) {
    throw const FormatException('malformed sealed block envelope');
  }
  final List<int> cipherBytes;
  final List<int> macBytes;
  try {
    cipherBytes = base64.decode(cipherText);
    macBytes = base64.decode(mac);
  } catch (_) {
    throw const FormatException('malformed sealed block envelope');
  }
  if (macBytes.length != 16) {
    throw const FormatException('malformed sealed block envelope');
  }
  return SealedBlockEnvelope(
    fileId: fileId,
    blockIndex: blockIndex,
    sealed: SealedChunk(
      counter: counter,
      cipherText: cipherBytes,
      mac: macBytes,
    ),
  );
}