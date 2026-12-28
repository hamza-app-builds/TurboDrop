import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Durable, reversible file-rename journal scoped to one managed root.
///
/// This is a safe foundation for the file manager, not a full file manager:
/// copy, delete-to-trash, storage visualization and duplicate scanning remain
/// separate work. Only regular files inside [rootDirectory] are accepted.
class FileOperationJournal {
  FileOperationJournal._(this.rootDirectory);

  final String rootDirectory;
  late final File _journalFile = File(p.join(rootDirectory, '.turbodrop-operations.json'));
  final List<_RenameRecord> _records = [];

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
    if (source == destination) throw ArgumentError('Source and destination are identical.');
    if (await File(destination).exists() || await Directory(destination).exists()) {
      throw FileSystemException('Destination already exists', destination);
    }

    await Directory(p.dirname(destination)).create(recursive: true);
    final record = _RenameRecord(
      sourcePath: source,
      destinationPath: destination,
      timestampUtc: DateTime.now().toUtc().toIso8601String(),
    );
    await File(source).rename(destination);
    _records.add(record);
    try {
      await _persist();
    } catch (_) {
      _records.removeLast();
      await File(destination).rename(source);
      rethrow;
    }
    return destination;
  }

  Future<bool> undoLast() async {
    if (_records.isEmpty) return false;
    final record = _records.last;
    final destination = await _validatedExistingFile(record.destinationPath);
    final source = _validatedDestination(record.sourcePath);
    if (await File(source).exists() || await Directory(source).exists()) {
      throw FileSystemException('Cannot undo because the original path is occupied.', source);
    }
    await Directory(p.dirname(source)).create(recursive: true);
    await File(destination).rename(source);
    _records.removeLast();
    try {
      await _persist();
    } catch (_) {
      _records.add(record);
      await File(source).rename(destination);
      rethrow;
    }
    return true;
  }

  Future<List<Map<String, String>>> history() async =>
      List.unmodifiable(_records.map((r) => r.toJson()));

  Future<void> _load() async {
    if (!await _journalFile.exists()) return;
    final decoded = jsonDecode(await _journalFile.readAsString());
    if (decoded is! List) throw const FormatException('Invalid file operation journal.');
    for (final value in decoded) {
      if (value is! Map<String, dynamic>) {
        throw const FormatException('Invalid file operation entry.');
      }
      final record = _RenameRecord.fromJson(value);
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
    final absolute = p.normalize(p.absolute(value));
    _ensureWithinRoot(absolute);
    final file = File(absolute);
    if (!await file.exists()) throw FileSystemException('File does not exist', absolute);
    final canonical = await file.resolveSymbolicLinks();
    _ensureWithinRoot(canonical);
    if (await FileSystemEntity.type(canonical, followLinks: false) != FileSystemEntityType.file) {
      throw FileSystemException('Only regular files can be changed', canonical);
    }
    return canonical;
  }

  String _validatedDestination(String value) {
    final absolute = p.normalize(p.absolute(value));
    _ensureWithinRoot(absolute);
    return absolute;
  }

  void _ensureWithinRoot(String value) {
    final absolute = p.normalize(p.absolute(value));
    if (absolute != rootDirectory && !p.isWithin(rootDirectory, absolute)) {
      throw ArgumentError.value(value, 'path', 'Path escapes the managed root.');
    }
  }
}

class _RenameRecord {
  const _RenameRecord({
    required this.sourcePath,
    required this.destinationPath,
    required this.timestampUtc,
  });

  final String sourcePath;
  final String destinationPath;
  final String timestampUtc;

  Map<String, String> toJson() => {
    'sourcePath': sourcePath,
    'destinationPath': destinationPath,
    'timestampUtc': timestampUtc,
  };

  factory _RenameRecord.fromJson(Map<String, dynamic> json) {
    final source = json['sourcePath'];
    final destination = json['destinationPath'];
    final timestamp = json['timestampUtc'];
    if (source is! String || destination is! String || timestamp is! String) {
      throw const FormatException('Invalid file operation journal fields.');
    }
    return _RenameRecord(
      sourcePath: source,
      destinationPath: destination,
      timestampUtc: timestamp,
    );
  }
}
