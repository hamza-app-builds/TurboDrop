import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;

/// Durable, reversible file operations scoped to one managed root
/// (TD-037): rename, copy and delete-to-trash, all journaled with undo,
/// plus content-hash duplicate detection and a storage map over the same
/// root. This is the engine foundation, not the file-manager UI: scoped
/// platform permissions and device acceptance remain separate work.
///
/// Safety rules: only regular files inside the root; symlink escapes and
/// path traversal are rejected; nothing ever overwrites an existing
/// file; the journal file and the trash directory are reserved and
/// cannot be operation targets; undo of a copy refuses when the copy was
/// modified after creation (hash mismatch), so undo never destroys data
/// the user changed. Scans are bounded and report truncation and
/// inaccessible entries instead of silently pretending completeness.
class FileOperationJournal {
  FileOperationJournal._(this.rootDirectory);

  final String rootDirectory;
  late final File _journalFile =
      File(p.join(rootDirectory, '.turbodrop-operations.json'));
  String get _trashDirectory => p.join(rootDirectory, '.turbodrop-trash');
  final List<_OperationRecord> _records = [];

  static Future<FileOperationJournal> open(String rootDirectory) async {
    final directory = Directory(rootDirectory);
    await directory.create(recursive: true);
    final canonicalRoot = await directory.resolveSymbolicLinks();
    final journal = FileOperationJournal._(canonicalRoot);
    await journal._load();
    return journal;
  }

  int get undoCount => _records.length;

  Future<String> renameFile({
    required String sourcePath,
    required String destinationPath,
  }) async {
    final source = await _validatedExistingFile(sourcePath);
    final destination = _validatedDestination(destinationPath);
    if (source == destination) {
      throw ArgumentError('Source and destination are identical.');
    }
    await _requireFree(destination);
    await Directory(p.dirname(destination)).create(recursive: true);
    final record = _OperationRecord(
      operation: 'rename',
      sourcePath: source,
      destinationPath: destination,
      sha256Hex: '',
      timestampUtc: DateTime.now().toUtc().toIso8601String(),
    );
    await File(source).rename(destination);
    await _appendOrRollback(record, () async {
      await File(destination).rename(source);
    });
    return destination;
  }

  /// Copies [sourcePath] to [destinationPath] (which must not exist),
  /// verifying the copy's SHA-256 against the source before journaling.
  /// Undo deletes the copy only while its hash still matches.
  Future<String> copyFile({
    required String sourcePath,
    required String destinationPath,
  }) async {
    final source = await _validatedExistingFile(sourcePath);
    final destination = _validatedDestination(destinationPath);
    if (source == destination) {
      throw ArgumentError('Source and destination are identical.');
    }
    await _requireFree(destination);
    await Directory(p.dirname(destination)).create(recursive: true);
    final sourceHash = await _sha256OfFile(File(source));
    final temp = File('$destination.tdcopy-${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      final sink = temp.openWrite();
      await sink.addStream(File(source).openRead());
      await sink.flush();
      await sink.close();
      final copyHash = await _sha256OfFile(temp);
      if (copyHash != sourceHash) {
        throw FileSystemException('Copy verification failed (hash mismatch).', destination);
      }
      await temp.rename(destination);
    } catch (_) {
      if (await temp.exists()) await temp.delete();
      rethrow;
    }
    final record = _OperationRecord(
      operation: 'copy',
      sourcePath: source,
      destinationPath: destination,
      sha256Hex: sourceHash,
      timestampUtc: DateTime.now().toUtc().toIso8601String(),
    );
    await _appendOrRollback(record, () async {
      await File(destination).delete();
    });
    return destination;
  }

  /// Moves [sourcePath] into the root's trash directory and journals it.
  /// Nothing is permanently deleted; undo moves it back. Returns the
  /// trash path.
  Future<String> deleteToTrash({required String sourcePath}) async {
    final source = await _validatedExistingFile(sourcePath);
    await Directory(_trashDirectory).create(recursive: true);
    final stamp = DateTime.now().toUtc().microsecondsSinceEpoch;
    var destination = p.join(_trashDirectory, '$stamp-${p.basename(source)}');
    var counter = 1;
    while (await File(destination).exists() ||
        await Directory(destination).exists()) {
      destination =
          p.join(_trashDirectory, '$stamp-${counter++}-${p.basename(source)}');
    }
    final hash = await _sha256OfFile(File(source));
    final record = _OperationRecord(
      operation: 'trash',
      sourcePath: source,
      destinationPath: destination,
      sha256Hex: hash,
      timestampUtc: DateTime.now().toUtc().toIso8601String(),
    );
    await File(source).rename(destination);
    await _appendOrRollback(record, () async {
      await File(destination).rename(source);
    });
    return destination;
  }

  Future<bool> undoLast() async {
    if (_records.isEmpty) return false;
    final record = _records.last;
    switch (record.operation) {
      case 'rename':
        final destination = await _validatedExistingFile(record.destinationPath);
        final source = _validatedDestination(record.sourcePath);
        await _requireFreeForUndo(source);
        await Directory(p.dirname(source)).create(recursive: true);
        await File(destination).rename(source);
        await _popOrRollback(record, () async {
          await File(source).rename(destination);
        });
        return true;
      case 'copy':
        final destination = await _validatedExistingFile(record.destinationPath);
        if (record.sha256Hex.isNotEmpty &&
            await _sha256OfFile(File(destination)) != record.sha256Hex) {
          throw FileSystemException(
            'Cannot undo copy: the copy was modified after creation.',
            destination,
          );
        }
        // Move aside first so a journal-persist failure can restore it.
        final aside = '$destination.tdundo-${DateTime.now().microsecondsSinceEpoch}.tmp';
        await File(destination).rename(aside);
        await _popOrRollback(record, () async {
          await File(aside).rename(destination);
        });
        await File(aside).delete();
        return true;
      case 'trash':
        // Trash path is reserved for direct operations, so validate it
        // as an existing file inside the root without the reserved check.
        final trashed = await _existingFileInRoot(record.destinationPath);
        final source = _validatedDestination(record.sourcePath);
        await _requireFreeForUndo(source);
        if (record.sha256Hex.isNotEmpty &&
            await _sha256OfFile(File(trashed)) != record.sha256Hex) {
          throw FileSystemException(
            'Cannot undo trash: the trashed file was modified.',
            trashed,
          );
        }
        await Directory(p.dirname(source)).create(recursive: true);
        await File(trashed).rename(source);
        await _popOrRollback(record, () async {
          await File(source).rename(trashed);
        });
        return true;
      default:
        throw FormatException('Unknown journaled operation: ${record.operation}');
    }
  }

  Future<List<Map<String, String>>> history() async =>
      List.unmodifiable(_records.map((r) => r.toJson()));

  /// Groups files with identical content (same size, then same SHA-256).
  /// Only same-size candidates are hashed. Bounded by [maxFiles];
  /// [DuplicateScanResult.truncated] says when the bound was hit.
  Future<DuplicateScanResult> duplicateGroups({
    int maxFiles = 20000,
    int minSizeBytes = 1,
  }) async {
    if (maxFiles < 1) throw ArgumentError.value(maxFiles, 'maxFiles');
    if (minSizeBytes < 0) {
      throw ArgumentError.value(minSizeBytes, 'minSizeBytes');
    }
    final scan = await _scan(maxFiles: maxFiles);
    final bySize = <int, List<_ScannedFile>>{};
    for (final file in scan.files) {
      if (file.sizeBytes < minSizeBytes) continue;
      bySize.putIfAbsent(file.sizeBytes, () => []).add(file);
    }
    final groups = <DuplicateFileGroup>[];
    var hashed = 0;
    for (final entry in bySize.entries) {
      if (entry.value.length < 2) continue;
      final byHash = <String, List<String>>{};
      for (final file in entry.value) {
        final hash = await _sha256OfFile(File(file.path));
        hashed++;
        byHash.putIfAbsent(hash, () => []).add(file.path);
      }
      for (final hashEntry in byHash.entries) {
        if (hashEntry.value.length < 2) continue;
        final paths = hashEntry.value..sort();
        groups.add(DuplicateFileGroup(
          sha256Hex: hashEntry.key,
          sizeBytes: entry.key,
          paths: List.unmodifiable(paths),
        ));
      }
    }
    groups.sort((a, b) => b.wastedBytes.compareTo(a.wastedBytes));
    return DuplicateScanResult(
      groups: List.unmodifiable(groups),
      scannedFiles: scan.files.length,
      hashedFiles: hashed,
      inaccessibleCount: scan.inaccessibleCount,
      truncated: scan.truncated,
    );
  }

  /// Storage map over the managed root: totals, bytes by extension and
  /// by top-level folder, largest files, and explicit counts for
  /// inaccessible entries and scan truncation. The journal and trash
  /// are excluded from user totals; trash bytes are reported separately.
  Future<JournalStorageMap> storageMap({int maxFiles = 20000}) async {
    if (maxFiles < 1) throw ArgumentError.value(maxFiles, 'maxFiles');
    final scan = await _scan(maxFiles: maxFiles);
    var total = 0;
    final byExtension = <String, int>{};
    final byTopFolder = <String, int>{};
    for (final file in scan.files) {
      total += file.sizeBytes;
      final ext = p.extension(file.path).toLowerCase();
      byExtension[ext.isEmpty ? '(none)' : ext] =
          (byExtension[ext.isEmpty ? '(none)' : ext] ?? 0) + file.sizeBytes;
      final relative = p.relative(file.path, from: rootDirectory);
      final parts = p.split(relative);
      final top = parts.length > 1 ? parts.first : '(root)';
      byTopFolder[top] = (byTopFolder[top] ?? 0) + file.sizeBytes;
    }
    final largest = [...scan.files]
      ..sort((a, b) => b.sizeBytes.compareTo(a.sizeBytes));
    return JournalStorageMap(
      totalBytes: total,
      fileCount: scan.files.length,
      trashBytes: scan.trashBytes,
      byExtension: _sortedDescending(byExtension),
      byTopFolder: _sortedDescending(byTopFolder),
      largestFiles: List.unmodifiable(
        largest.take(10).map((f) => (path: f.path, sizeBytes: f.sizeBytes)),
      ),
      inaccessibleCount: scan.inaccessibleCount,
      truncated: scan.truncated,
    );
  }

  static Map<String, int> _sortedDescending(Map<String, int> input) {
    final entries = input.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return Map.unmodifiable({for (final e in entries) e.key: e.value});
  }

  Future<_ScanResult> _scan({required int maxFiles}) async {
    final files = <_ScannedFile>[];
    var inaccessible = 0;
    var trashBytes = 0;
    var truncated = false;
    final pending = <Directory>[Directory(rootDirectory)];
    while (pending.isNotEmpty && !truncated) {
      final dir = pending.removeLast();
      List<FileSystemEntity> entities;
      try {
        entities = await dir.list(followLinks: false).toList();
      } on FileSystemException {
        inaccessible++;
        continue;
      }
      for (final entity in entities) {
        final path = p.normalize(entity.path);
        if (path == _journalFile.path || path == '${_journalFile.path}.tmp') {
          continue;
        }
        if (entity is Directory) {
          if (path == _trashDirectory) {
            trashBytes += await _directoryBytes(entity);
            continue;
          }
          pending.add(entity);
        } else if (entity is File) {
          if (files.length >= maxFiles) {
            truncated = true;
            break;
          }
          try {
            files.add(_ScannedFile(path, await entity.length()));
          } on FileSystemException {
            inaccessible++;
          }
        } else {
          // Symlinks and other non-regular entries are never followed;
          // they are reported as inaccessible rather than hidden.
          inaccessible++;
        }
      }
    }
    return _ScanResult(files, inaccessible, trashBytes, truncated);
  }

  Future<int> _directoryBytes(Directory dir) async {
    var total = 0;
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } on FileSystemException {
            // Counted as inaccessible by the caller-visible totals only
            // approximately; trash bytes are informational.
          }
        }
      }
    } on FileSystemException {
      return total;
    }
    return total;
  }

  static Future<String> _sha256OfFile(File file) async {
    final sink = Sha256().newHashSink();
    await for (final chunk in file.openRead()) {
      sink.add(chunk);
    }
    sink.close();
    final hash = await sink.hash();
    return hash.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  Future<void> _appendOrRollback(
    _OperationRecord record,
    Future<void> Function() rollback,
  ) async {
    _records.add(record);
    try {
      await _persist();
    } catch (_) {
      _records.removeLast();
      await rollback();
      rethrow;
    }
  }

  Future<void> _popOrRollback(
    _OperationRecord record,
    Future<void> Function() rollback,
  ) async {
    _records.removeLast();
    try {
      await _persist();
    } catch (_) {
      _records.add(record);
      await rollback();
      rethrow;
    }
  }

  Future<void> _requireFree(String destination) async {
    if (await File(destination).exists() ||
        await Directory(destination).exists() ||
        await Link(destination).exists()) {
      throw FileSystemException('Destination already exists', destination);
    }
  }

  Future<void> _requireFreeForUndo(String source) async {
    if (await File(source).exists() || await Directory(source).exists()) {
      throw FileSystemException(
        'Cannot undo because the original path is occupied.',
        source,
      );
    }
  }

  Future<void> _load() async {
    if (!await _journalFile.exists()) return;
    final decoded = jsonDecode(await _journalFile.readAsString());
    if (decoded is! List) {
      throw const FormatException('Invalid file operation journal.');
    }
    for (final value in decoded) {
      if (value is! Map<String, dynamic>) {
        throw const FormatException('Invalid file operation entry.');
      }
      final record = _OperationRecord.fromJson(value);
      _ensureWithinRoot(record.sourcePath);
      _ensureWithinRoot(record.destinationPath);
      _records.add(record);
    }
  }

  Future<void> _persist() async {
    final temp = File('${_journalFile.path}.tmp');
    await temp.writeAsString(
      jsonEncode(_records.map((r) => r.toJson()).toList()),
      flush: true,
    );
    if (await _journalFile.exists()) await _journalFile.delete();
    await temp.rename(_journalFile.path);
  }

  Future<String> _validatedExistingFile(String value) async {
    final canonical = await _existingFileInRoot(value);
    _ensureNotReserved(canonical);
    return canonical;
  }

  Future<String> _existingFileInRoot(String value) async {
    final absolute = p.normalize(p.absolute(value));
    _ensureWithinRoot(absolute);
    final file = File(absolute);
    if (!await file.exists()) {
      throw FileSystemException('File does not exist', absolute);
    }
    final canonical = await file.resolveSymbolicLinks();
    _ensureWithinRoot(canonical);
    if (await FileSystemEntity.type(canonical, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('Only regular files can be changed', canonical);
    }
    return canonical;
  }

  String _validatedDestination(String value) {
    final absolute = p.normalize(p.absolute(value));
    _ensureWithinRoot(absolute);
    _ensureNotReserved(absolute);
    return absolute;
  }

  void _ensureNotReserved(String absolute) {
    if (absolute == _journalFile.path ||
        absolute == _trashDirectory ||
        p.isWithin(_trashDirectory, absolute)) {
      throw ArgumentError.value(
        absolute,
        'path',
        'Path is reserved for the operation journal/trash.',
      );
    }
  }

  void _ensureWithinRoot(String value) {
    final absolute = p.normalize(p.absolute(value));
    if (absolute != rootDirectory && !p.isWithin(rootDirectory, absolute)) {
      throw ArgumentError.value(value, 'path', 'Path escapes the managed root.');
    }
  }
}

class DuplicateFileGroup {
  const DuplicateFileGroup({
    required this.sha256Hex,
    required this.sizeBytes,
    required this.paths,
  });
  final String sha256Hex;
  final int sizeBytes;
  final List<String> paths;
  int get wastedBytes => sizeBytes * (paths.length - 1);
}

class DuplicateScanResult {
  const DuplicateScanResult({
    required this.groups,
    required this.scannedFiles,
    required this.hashedFiles,
    required this.inaccessibleCount,
    required this.truncated,
  });
  final List<DuplicateFileGroup> groups;
  final int scannedFiles;
  final int hashedFiles;
  final int inaccessibleCount;
  final bool truncated;
}

class JournalStorageMap {
  const JournalStorageMap({
    required this.totalBytes,
    required this.fileCount,
    required this.trashBytes,
    required this.byExtension,
    required this.byTopFolder,
    required this.largestFiles,
    required this.inaccessibleCount,
    required this.truncated,
  });
  final int totalBytes;
  final int fileCount;
  final int trashBytes;
  final Map<String, int> byExtension;
  final Map<String, int> byTopFolder;
  final List<({String path, int sizeBytes})> largestFiles;
  final int inaccessibleCount;
  final bool truncated;
}

class _ScannedFile {
  const _ScannedFile(this.path, this.sizeBytes);
  final String path;
  final int sizeBytes;
}

class _ScanResult {
  const _ScanResult(
    this.files,
    this.inaccessibleCount,
    this.trashBytes,
    this.truncated,
  );
  final List<_ScannedFile> files;
  final int inaccessibleCount;
  final int trashBytes;
  final bool truncated;
}

class _OperationRecord {
  const _OperationRecord({
    required this.operation,
    required this.sourcePath,
    required this.destinationPath,
    required this.sha256Hex,
    required this.timestampUtc,
  });

  final String operation;
  final String sourcePath;
  final String destinationPath;
  final String sha256Hex;
  final String timestampUtc;

  Map<String, String> toJson() => {
        'operation': operation,
        'sourcePath': sourcePath,
        'destinationPath': destinationPath,
        'sha256Hex': sha256Hex,
        'timestampUtc': timestampUtc,
      };

  factory _OperationRecord.fromJson(Map<String, dynamic> json) {
    final source = json['sourcePath'];
    final destination = json['destinationPath'];
    final timestamp = json['timestampUtc'];
    // Journals written before copy/trash existed have no operation field;
    // they are renames by construction.
    final operation = json['operation'] ?? 'rename';
    final sha = json['sha256Hex'] ?? '';
    if (source is! String ||
        destination is! String ||
        timestamp is! String ||
        operation is! String ||
        sha is! String ||
        !const {'rename', 'copy', 'trash'}.contains(operation)) {
      throw const FormatException('Invalid file operation journal fields.');
    }
    return _OperationRecord(
      operation: operation,
      sourcePath: source,
      destinationPath: destination,
      sha256Hex: sha,
      timestampUtc: timestamp,
    );
  }
}
