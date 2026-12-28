import 'dart:io';
import 'dart:typed_data';

import 'package:koni_archive/io.dart';
import 'package:path/path.dart' as p;

/// Shared, testable bounds for bytes emitted by archive decompression.
class ArchiveExtractionBounds {
  ArchiveExtractionBounds._();

  static const int maxEntryBytes = 512 * 1024 * 1024;

  static void validateActualEntryBytes(int bytes, {String? path}) {
    if (bytes < 0 || bytes > maxEntryBytes) {
      final suffix = path == null || path.isEmpty ? '' : ': $path';
      throw FormatException(
        'تم إيقاف استخراج الملف لتجاوز حد 512 MB$suffix',
      );
    }
  }
}

/// A safe, streaming archive manager for native Flutter platforms.
///
/// RAR is read/extract-only. The RAR format is not written by this manager.
class ArchiveManagerService {
  ArchiveManagerService._();

  static const int _maxEntries = 10000;
  static const int _maxEntryBytes = ArchiveExtractionBounds.maxEntryBytes;
  static const int _maxContainerDecodeBytes = 128 * 1024 * 1024;
  static const int _maxTotalExtractBytes = 2 * 1024 * 1024 * 1024;

  static Future<List<ArchiveEntrySummary>> listArchive(
    String archivePath, {
    String? password,
  }) async {
    final archive = await openArchiveFile(
      archivePath,
      options: ArchiveReadOptions(
        password: password,
        verifyChecksums: true,
        maxEntrySize: _maxEntryBytes,
        maxEntryCount: _maxEntries,
        maxContainerDecodeSize: _maxContainerDecodeBytes,
      ),
    );
    try {
      return archive.entries
          .map(
            (entry) => ArchiveEntrySummary(
              path: entry.path,
              sizeBytes: entry.uncompressedSize,
              isDirectory: entry.isDirectory,
              isEncrypted: entry.isEncrypted,
              pathEscapedRoot: entry.pathEscapedRoot,
            ),
          )
          .toList(growable: false);
    } finally {
      await archive.close();
    }
  }

  /// Extracts supported ZIP/RAR/7z/TAR-family archives with bounded output.
  /// Existing files are never overwritten; hostile paths and links are skipped.
  static Future<int> extractArchive({
    required String archivePath,
    required String destinationDirectory,
    String? password,
    void Function(int completed, int total)? onProgress,
  }) async {
    final requestedRoot = p.normalize(
      Directory(destinationDirectory).absolute.path,
    );
    await Directory(requestedRoot).create(recursive: true);
    // Resolve the selected root once so all later containment checks use its
    // canonical path rather than a caller-supplied symlink alias.
    final root = await Directory(requestedRoot).resolveSymbolicLinks();

    final archive = await openArchiveFile(
      archivePath,
      options: ArchiveReadOptions(
        password: password,
        verifyChecksums: true,
        maxEntrySize: _maxEntryBytes,
        maxEntryCount: _maxEntries,
        maxContainerDecodeSize: _maxContainerDecodeBytes,
      ),
    );

    try {
      final entries = archive.entries;
      final files = entries.where((entry) => entry.isFile).toList();
      final totalBytes = files.fold<int>(
        0,
        (sum, entry) => sum + entry.uncompressedSize,
      );
      if (totalBytes > _maxTotalExtractBytes) {
        throw const FormatException(
          'الأرشيف أكبر من حد الاستخراج الآمن (2 GB).',
        );
      }

      for (final directory in entries.where((entry) => entry.isDirectory)) {
        if (directory.path.isEmpty || directory.pathEscapedRoot) continue;
        _validateArchiveEntryPath(directory.path);
        final target = p.normalize(p.join(root, directory.path));
        if (!_isInside(root, target)) {
          throw const FormatException('مسار مجلد غير آمن داخل الأرشيف.');
        }
        await _ensureSafeDirectory(root, target);
      }

      var completed = 0;
      var actualBytesWritten = 0;
      for (final entry in files) {
        if (entry.pathEscapedRoot || entry.path.isEmpty) {
          throw FormatException('مسار غير آمن داخل الأرشيف: ${entry.path}');
        }
        if (entry.uncompressedSize > _maxEntryBytes) {
          throw FormatException('ملف أكبر من الحد المسموح: ${entry.path}');
        }

        _validateArchiveEntryPath(entry.path);
        final target = p.normalize(p.join(root, entry.path));
        if (!_isInside(root, target)) {
          throw FormatException('تم رفض مسار خارج مجلد الاستخراج: ${entry.path}');
        }
        final outputPath = await _collisionFreePath(target);
        await _ensureSafeDirectory(root, p.dirname(outputPath));

        final outputFile = File(outputPath);
        var actualEntryBytesWritten = 0;
        final sink = outputFile.openWrite();
        try {
          await for (final chunk in archive.openRead(entry)) {
            // Enforce the per-entry limit against bytes actually decompressed,
            // not only the archive's declared uncompressed-size metadata.
            actualEntryBytesWritten += chunk.length;
            ArchiveExtractionBounds.validateActualEntryBytes(
              actualEntryBytesWritten,
              path: entry.path,
            );
            actualBytesWritten += chunk.length;
            if (actualBytesWritten > _maxTotalExtractBytes) {
              throw const FormatException(
                'تم إيقاف الاستخراج لتجاوز الحد الإجمالي الآمن (2 GB).',
              );
            }
            sink.add(chunk);
          }
          await sink.flush();
        } catch (_) {
          await sink.close();
          if (await outputFile.exists()) await outputFile.delete();
          rethrow;
        }
        await sink.close();

        completed++;
        onProgress?.call(completed, files.length);
      }
      return completed;
    } finally {
      await archive.close();
    }
  }

  /// Creates a ZIP archive. File contents are streamed, not loaded into RAM.
  static Future<String> createZip({
    required List<String> sourcePaths,
    required String destinationDirectory,
    String archiveName = 'TurboDrop_Archive',
    String? password,
    void Function(int completed, int total)? onProgress,
  }) async {
    final sources = sourcePaths
        .where((path) => path.trim().isNotEmpty)
        .toList(growable: false);
    if (sources.isEmpty) {
      throw const FormatException('لم يتم اختيار ملفات للضغط.');
    }

    final outputDirectory = Directory(destinationDirectory);
    await outputDirectory.create(recursive: true);
    final safeBase = _safeName(archiveName);
    final outputPath = await _collisionFreePath(
      p.join(outputDirectory.absolute.path, '$safeBase.zip'),
    );

    final writer = await createArchiveFile(
      outputPath,
      format: const ZipWriteFormat(),
      options: password == null || password.isEmpty
          ? const ArchiveWriteOptions()
          : ArchiveWriteOptions(password: password),
    );

    final usedNames = <String>{};
    var completed = 0;
    try {
      for (final sourcePath in sources) {
        final file = File(sourcePath);
        if (!await file.exists()) continue;
        final stat = await file.stat();
        if (stat.type != FileSystemEntityType.file) continue;

        final entryName = _uniqueEntryName(
          _safeName(p.basename(sourcePath)),
          usedNames,
        );
        await writer.addStream(
          ArchiveEntrySpec(path: entryName, modified: stat.modified.toUtc()),
          file.openRead().map(Uint8List.fromList),
          size: stat.size,
        );
        completed++;
        onProgress?.call(completed, sources.length);
      }
      if (completed == 0) {
        throw const FormatException('لم يتم العثور على ملفات صالحة للضغط.');
      }
      await writer.close();
    } catch (_) {
      try {
        await writer.close();
      } catch (_) {}
      final partialArchive = File(outputPath);
      if (await partialArchive.exists()) {
        await partialArchive.delete();
      }
      rethrow;
    }
    return outputPath;
  }

  static void _validateArchiveEntryPath(String path) {
    final normalized = path.replaceAll('\\', '/');
    if (normalized.startsWith('/') ||
        RegExp(r'^[A-Za-z]:').hasMatch(normalized) ||
        normalized.split('/').any((part) => part == '..')) {
      throw FormatException('مسار أرشيف غير آمن: $path');
    }
  }

  /// Creates parent directories one component at a time and rejects symlinks.
  /// This narrows symlink traversal risks; it cannot eliminate filesystem
  /// races on platforms without an openat/O_NOFOLLOW style API.
  static Future<void> _ensureSafeDirectory(String root, String directory) async {
    final normalized = p.normalize(directory);
    if (!_isInside(root, normalized)) {
      throw const FormatException('مجلد خارج نطاق الاستخراج.');
    }
    final relative = p.relative(normalized, from: root);
    if (relative == '.') return;
    var current = root;
    for (final part in p.split(relative)) {
      if (part.isEmpty || part == '.') continue;
      current = p.join(current, part);
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw FormatException('تم رفض مجلد رمزي داخل مسار الاستخراج: $current');
      }
      if (type == FileSystemEntityType.notFound) {
        await Directory(current).create();
      } else if (type != FileSystemEntityType.directory) {
        throw FormatException('المسار ليس مجلدًا: $current');
      }
    }
  }

  static bool _isInside(String root, String target) =>
      target == root || p.isWithin(root, target);

  static String _safeName(String value) {
    final cleaned = p.basename(value)
        .replaceAll(RegExp(r'[\\/:*?"<>|\u0000-\u001F]'), '_')
        .trim();
    return cleaned.isEmpty || cleaned == '.' || cleaned == '..'
        ? 'TurboDrop_File'
        : cleaned;
  }

  static String _uniqueEntryName(String name, Set<String> used) {
    if (used.add(name)) return name;
    final extension = p.extension(name);
    final stem = p.basenameWithoutExtension(name);
    var index = 2;
    while (true) {
      final candidate = '$stem ($index)$extension';
      if (used.add(candidate)) return candidate;
      index++;
    }
  }

  static Future<String> _collisionFreePath(String requested) async {
    final type = await FileSystemEntity.type(requested, followLinks: false);
    if (type == FileSystemEntityType.notFound) return requested;

    final directory = p.dirname(requested);
    final extension = p.extension(requested);
    final stem = p.basenameWithoutExtension(requested);
    for (var index = 2; index < 10000; index++) {
      final candidate = p.join(directory, '$stem ($index)$extension');
      final candidateType = await FileSystemEntity.type(
        candidate,
        followLinks: false,
      );
      if (candidateType == FileSystemEntityType.notFound) return candidate;
    }
    throw const FileSystemException('تعذر إيجاد اسم ملف غير مستخدم.');
  }
}

class ArchiveEntrySummary {
  const ArchiveEntrySummary({
    required this.path,
    required this.sizeBytes,
    required this.isDirectory,
    required this.isEncrypted,
    required this.pathEscapedRoot,
  });

  final String path;
  final int sizeBytes;
  final bool isDirectory;
  final bool isEncrypted;
  final bool pathEscapedRoot;
}
