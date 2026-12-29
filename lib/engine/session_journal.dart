import 'dart:convert';

import 'package:cryptography/cryptography.dart';

/// Point 11 — resume after interruption, with a durable session journal.
///
/// Pure protocol unit. The journal is the receiver's memory of a transfer
/// session: which files, bound to which verified peer and which Merkle
/// roots, and exactly which blocks were received *and hash-verified*
/// before the cut. On reconnect the [ResumePlan] asks only for the
/// missing blocks — a cut at 37% or 73% resumes, it never restarts —
/// and a single damaged block is invalidated and re-requested alone.
///
/// Safety rules:
/// * A block is recorded only through [markBlockVerified]; the caller
///   must have verified its hash (points 9/31) first. Unverified bytes
///   are never journaled, so resume can never trust them.
/// * Resume refuses a different peer fingerprint or a changed Merkle
///   root: a swapped file or stranger cannot inherit progress.
/// * Every checkpoint carries a generation counter and a SHA-256
///   checksum over the payload; a torn or tampered journal is rejected
///   whole (fail-closed) instead of resuming from a lie.
/// * Journals expire (default 7 days); stale progress is forgotten.
///
/// Honesty limits: this is the journal and resume-planning layer. The
/// platform must persist each checkpoint atomically (write-temp-rename)
/// after every verified block batch, fsync before acknowledging, and
/// re-verify the assembled file's Merkle root before commit. Real
/// kill-the-app / cut-the-Wi-Fi device tests remain the acceptance gate.
enum SessionState { active, interrupted, completed, cancelled }

class JournalFile {
  JournalFile({
    required this.fileId,
    required this.name,
    required this.totalBytes,
    required this.blockSize,
    required this.merkleRootHex,
  }) {
    if (fileId.isEmpty || name.isEmpty) {
      throw ArgumentError('fileId and name are required');
    }
    if (totalBytes < 0 || blockSize <= 0) {
      throw ArgumentError('invalid size or blockSize');
    }
    if (!_isHex64(merkleRootHex)) {
      throw ArgumentError('merkleRootHex must be 64 hex chars');
    }
  }

  final String fileId;
  final String name;
  final int totalBytes;
  final int blockSize;
  final String merkleRootHex;

  int get blockCount =>
      totalBytes == 0 ? 0 : (totalBytes + blockSize - 1) ~/ blockSize;

  int blockLength(int index) {
    if (index < 0 || index >= blockCount) {
      throw RangeError.range(index, 0, blockCount - 1, 'index');
    }
    final start = index * blockSize;
    final remaining = totalBytes - start;
    return remaining < blockSize ? remaining : blockSize;
  }

  Map<String, Object?> toJson() => {
    'fileId': fileId,
    'name': name,
    'totalBytes': totalBytes,
    'blockSize': blockSize,
    'merkleRootHex': merkleRootHex.toLowerCase(),
  };

  factory JournalFile.fromJson(Map<String, Object?> json) {
    final fileId = json['fileId'];
    final name = json['name'];
    final totalBytes = json['totalBytes'];
    final blockSize = json['blockSize'];
    final root = json['merkleRootHex'];
    if (fileId is! String ||
        name is! String ||
        totalBytes is! int ||
        blockSize is! int ||
        root is! String) {
      throw const FormatException('malformed journal file');
    }
    return JournalFile(
      fileId: fileId,
      name: name,
      totalBytes: totalBytes,
      blockSize: blockSize,
      merkleRootHex: root,
    );
  }

  static bool _isHex64(String s) =>
      s.length == 64 && RegExp(r'^[0-9a-fA-F]+$').hasMatch(s);
}

/// What to ask the peer for on reconnect: missing blocks only.
class ResumePlan {
  const ResumePlan({
    required this.missingByFile,
    required this.bytesRemaining,
    required this.bytesVerified,
    required this.totalBytes,
  });

  /// fileId -> sorted missing block indexes (complete files omitted).
  final Map<String, List<int>> missingByFile;
  final int bytesRemaining;
  final int bytesVerified;
  final int totalBytes;

  bool get isComplete => missingByFile.isEmpty;
  double get verifiedFraction =>
      totalBytes == 0 ? 1 : bytesVerified / totalBytes;
}

class TransferSessionJournal {
  TransferSessionJournal({
    required this.sessionId,
    required this.peerFingerprint,
    required List<JournalFile> files,
    required DateTime createdAt,
    this.ttl = const Duration(days: 7),
  }) : files = List<JournalFile>.unmodifiable(files),
       _createdAt = createdAt,
       _updatedAt = createdAt {
    if (sessionId.isEmpty || peerFingerprint.isEmpty) {
      throw ArgumentError('sessionId and peerFingerprint are required');
    }
    if (files.isEmpty) throw ArgumentError('a session needs files');
    final ids = <String>{};
    for (final f in files) {
      if (!ids.add(f.fileId)) {
        throw ArgumentError('duplicate fileId ${f.fileId}');
      }
      _verified[f.fileId] = <int>{};
    }
  }

  final String sessionId;

  /// Verified identity of the peer (point 1); resume is bound to it.
  final String peerFingerprint;
  final List<JournalFile> files;
  final Duration ttl;

  final DateTime _createdAt;
  DateTime _updatedAt;
  SessionState _state = SessionState.active;
  String? _interruptReason;
  int _generation = 0;
  final Map<String, Set<int>> _verified = {};

  SessionState get state => _state;
  String? get interruptReason => _interruptReason;
  int get generation => _generation;
  DateTime get updatedAt => _updatedAt;

  JournalFile _file(String fileId) {
    for (final f in files) {
      if (f.fileId == fileId) return f;
    }
    throw ArgumentError('unknown fileId $fileId');
  }

  /// Record one hash-verified block. Idempotent: duplicates never
  /// double-count. Returns true when this call added new progress.
  bool markBlockVerified(String fileId, int index, {DateTime? now}) {
    if (_state == SessionState.completed ||
        _state == SessionState.cancelled) {
      throw StateError('session is $_state');
    }
    final file = _file(fileId);
    if (index < 0 || index >= file.blockCount) {
      throw RangeError.range(index, 0, file.blockCount - 1, 'index');
    }
    final added = _verified.putIfAbsent(fileId, () => <int>{}).add(index);
    if (added) {
      _generation++;
      _updatedAt = now ?? DateTime.now();
      _state = SessionState.active;
      _interruptReason = null;
    }
    return added;
  }

  /// A block later found damaged is dropped alone and re-requested;
  /// the rest of the verified progress stands.
  bool invalidateBlock(String fileId, int index, {DateTime? now}) {
    final removed = _verified[fileId]?.remove(index) ?? false;
    if (removed) {
      _generation++;
      _updatedAt = now ?? DateTime.now();
      if (_state == SessionState.completed) {
        _state = SessionState.interrupted;
      }
    }
    return removed;
  }

  bool isFileComplete(String fileId) {
    final file = _file(fileId);
    return _verified[fileId]!.length == file.blockCount;
  }

  void interrupt(String reason, {DateTime? now}) {
    if (_state == SessionState.completed ||
        _state == SessionState.cancelled) {
      return;
    }
    _state = SessionState.interrupted;
    _interruptReason = reason;
    _generation++;
    _updatedAt = now ?? DateTime.now();
  }

  void cancel({DateTime? now}) {
    _state = SessionState.cancelled;
    _generation++;
    _updatedAt = now ?? DateTime.now();
  }

  /// Complete only when every block of every file is verified; the
  /// caller still checks each Merkle root before committing files.
  bool tryComplete({DateTime? now}) {
    for (final f in files) {
      if (!isFileComplete(f.fileId)) return false;
    }
    _state = SessionState.completed;
    _generation++;
    _updatedAt = now ?? DateTime.now();
    return true;
  }

  bool isExpired(DateTime now) => now.difference(_updatedAt) > ttl;

  /// Plan a resume against the reconnected peer. Refuses (throws) a
  /// different peer, a changed file root, or an expired/cancelled
  /// journal — progress is never inherited by a stranger or a swap.
  ResumePlan resumePlan({
    required String peerFingerprint,
    required Map<String, String> merkleRootsHex,
    required DateTime now,
  }) {
    if (_state == SessionState.cancelled) {
      throw StateError('session cancelled');
    }
    if (isExpired(now)) throw StateError('journal expired');
    if (peerFingerprint != this.peerFingerprint) {
      throw StateError('peer fingerprint mismatch');
    }
    final missing = <String, List<int>>{};
    var remaining = 0;
    var verified = 0;
    var total = 0;
    for (final f in files) {
      final root = merkleRootsHex[f.fileId];
      if (root == null || root.toLowerCase() != f.merkleRootHex) {
        throw StateError('merkle root changed for ${f.fileId}');
      }
      total += f.totalBytes;
      final have = _verified[f.fileId]!;
      final lack = <int>[];
      for (var i = 0; i < f.blockCount; i++) {
        if (have.contains(i)) {
          verified += f.blockLength(i);
        } else {
          lack.add(i);
          remaining += f.blockLength(i);
        }
      }
      if (lack.isNotEmpty) missing[f.fileId] = lack;
    }
    return ResumePlan(
      missingByFile: Map<String, List<int>>.unmodifiable(missing),
      bytesRemaining: remaining,
      bytesVerified: verified,
      totalBytes: total,
    );
  }

  // --- Durable checkpoint encoding -------------------------------------

  Map<String, Object?> _payload() => {
    'version': 1,
    'sessionId': sessionId,
    'peerFingerprint': peerFingerprint,
    'createdAt': _createdAt.toUtc().toIso8601String(),
    'updatedAt': _updatedAt.toUtc().toIso8601String(),
    'ttlSeconds': ttl.inSeconds,
    'state': _state.name,
    'interruptReason': _interruptReason,
    'generation': _generation,
    'files': [for (final f in files) f.toJson()],
    'verified': {
      for (final f in files)
        f.fileId: base64Encode(_bitmap(f, _verified[f.fileId]!)),
    },
  };

  static List<int> _bitmap(JournalFile file, Set<int> have) {
    final bytes = List<int>.filled((file.blockCount + 7) ~/ 8, 0);
    for (final i in have) {
      bytes[i ~/ 8] |= 1 << (i % 8);
    }
    return bytes;
  }

  /// Encode a checkpoint the platform persists atomically. The
  /// checksum covers the whole payload; any torn write is detected.
  Future<String> encodeCheckpoint() async {
    final payload = jsonEncode(_payload());
    final digest = await Sha256().hash(utf8.encode(payload));
    return jsonEncode({
      'payload': payload,
      'checksumHex': _hex(digest.bytes),
    });
  }

  /// Decode a checkpoint. Throws [FormatException] on any tampering,
  /// truncation, or structural defect — never a partial resume.
  static Future<TransferSessionJournal> decodeCheckpoint(
    String encoded,
  ) async {
    final outer = jsonDecode(encoded);
    if (outer is! Map) throw const FormatException('malformed checkpoint');
    final payload = outer['payload'];
    final checksum = outer['checksumHex'];
    if (payload is! String || checksum is! String) {
      throw const FormatException('malformed checkpoint');
    }
    final digest = await Sha256().hash(utf8.encode(payload));
    if (!_constantTimeEquals(_hex(digest.bytes), checksum.toLowerCase())) {
      throw const FormatException('checkpoint checksum mismatch');
    }
    final json = jsonDecode(payload);
    if (json is! Map || json['version'] != 1) {
      throw const FormatException('unsupported journal version');
    }
    Map<String, Object?> asMap(Object? v) {
      if (v is! Map) throw const FormatException('malformed journal');
      return v.map((k, val) => MapEntry(k.toString(), val));
    }

    final filesJson = json['files'];
    final verifiedJson = json['verified'];
    if (filesJson is! List || verifiedJson is! Map) {
      throw const FormatException('malformed journal');
    }
    final files = [for (final f in filesJson) JournalFile.fromJson(asMap(f))];
    final createdAt = DateTime.parse(json['createdAt'] as String);
    final journal = TransferSessionJournal(
      sessionId: json['sessionId'] as String,
      peerFingerprint: json['peerFingerprint'] as String,
      files: files,
      createdAt: createdAt,
      ttl: Duration(seconds: json['ttlSeconds'] as int),
    );
    journal._updatedAt = DateTime.parse(json['updatedAt'] as String);
    journal._generation = json['generation'] as int;
    journal._interruptReason = json['interruptReason'] as String?;
    journal._state = SessionState.values.byName(json['state'] as String);
    for (final f in files) {
      final encodedBitmap = verifiedJson[f.fileId];
      if (encodedBitmap is! String) {
        throw const FormatException('missing verified bitmap');
      }
      final bytes = base64Decode(encodedBitmap);
      if (bytes.length != (f.blockCount + 7) ~/ 8) {
        throw const FormatException('bitmap length mismatch');
      }
      for (var i = 0; i < f.blockCount; i++) {
        if (bytes[i ~/ 8] & (1 << (i % 8)) != 0) {
          journal._verified[f.fileId]!.add(i);
        }
      }
    }
    return journal;
  }

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}