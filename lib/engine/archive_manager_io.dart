import 'dart:async';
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

/// Archive formats a caller may ask this manager to create. Only ZIP is
/// writable; RAR exists in the enum so requests for it fail explicitly
/// instead of silently producing a differently-formatted file.
enum ArchiveCreationFormat { zip, rar }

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

    final createdFiles = <String>[];
    final createdDirectories = <String>[];
    try {
      final entries = archive.entries;
      if (entries.length > _maxEntries) {
        throw const FormatException('عدد ملفات الأرشيف يتجاوز الحد الآمن.');
      }
      final files = entries.where((entry) => entry.isFile).toList();

      // TD-021 preflight: validate every path and declared size with
      // overflow-checked totals before writing a single byte, so a
      // hostile or bomb entry late in the archive cannot leave a
      // partially extracted prefix behind.
      var totalBytes = 0;
      for (final entry in entries) {
        if (entry.path.isEmpty) continue;
        if (entry.pathEscapedRoot) {
          throw FormatException('مسار غير آمن داخل الأرشيف: ${entry.path}');
        }
        _validateArchiveEntryPath(entry.path);
        final target = p.normalize(p.join(root, entry.path));
        if (!_isInside(root, target)) {
          throw FormatException('تم رفض مسار خارج مجلد الاستخراج: ${entry.path}');
        }
      }
      for (final entry in files) {
        if (entry.path.isEmpty) {
          throw const FormatException('مسار غير آمن داخل الأرشيف.');
        }
        if (entry.uncompressedSize < 0 ||
            entry.uncompressedSize > _maxEntryBytes) {
          throw FormatException('ملف أكبر من الحد المسموح: ${entry.path}');
        }
        if (totalBytes > _maxTotalExtractBytes - entry.uncompressedSize) {
          throw const FormatException(
            'الأرشيف أكبر من حد الاستخراج الآمن (2 GB).',
          );
        }
        totalBytes += entry.uncompressedSize;
      }

      for (final directory in entries.where((entry) => entry.isDirectory)) {
        if (directory.path.isEmpty) continue;
        final target = p.normalize(p.join(root, directory.path));
        createdDirectories.addAll(await _ensureSafeDirectory(root, target));
      }

      var completed = 0;
      var actualBytesWritten = 0;
      for (final entry in files) {
        final target = p.normalize(p.join(root, entry.path));
        // Reserve the name exclusively so a concurrent extraction or a
        // duplicate entry can never truncate an existing file; if a
        // racer wins the candidate, pick the next free suffix.
        late String outputPath;
        late File outputFile;
        for (var attempt = 0; ; attempt++) {
          outputPath = await _collisionFreePath(target);
          createdDirectories.addAll(
            await _ensureSafeDirectory(root, p.dirname(outputPath)),
          );
          outputFile = File(outputPath);
          try {
            await outputFile.create(exclusive: true);
            break;
          } on FileSystemException {
            if (attempt >= 999 ||
                await FileSystemEntity.type(outputPath, followLinks: false) ==
                    FileSystemEntityType.notFound) {
              rethrow;
            }
          }
        }
        createdFiles.add(outputPath);
        var actualEntryBytesWritten = 0;
        final sink = outputFile.openWrite();
        try {
          await for (final chunk in _entryContentStream(
            () => archive.openRead(entry),
          )) {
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
          rethrow;
        }
        await sink.close();
        if (actualEntryBytesWritten != entry.uncompressedSize) {
          throw FormatException(
            'حجم فعلي مخالف للمعلن داخل الأرشيف: ${entry.path}',
          );
        }

        completed++;
        onProgress?.call(completed, files.length);
      }
      return completed;
    } catch (_) {
      // TD-021: a failed extraction removes every file/directory it
      // created; pre-existing destination content is never touched.
      for (final path in createdFiles.reversed) {
        try {
          final file = File(path);
          if (await file.exists()) await file.delete();
        } catch (_) {}
      }
      final directories = createdDirectories.toSet().toList()
        ..sort((a, b) => b.length.compareTo(a.length));
      for (final path in directories) {
        try {
          final directory = Directory(path);
          if (await directory.exists() &&
              await directory.list(followLinks: false).isEmpty) {
            await directory.delete();
          }
        } catch (_) {}
      }
      rethrow;
    } finally {
      await archive.close();
    }
  }

  /// Creates an archive in [format]. RAR creation is refused explicitly
  /// (TD-020) before any file is touched; ZIP is the only writable format.
  static Future<String> createArchive({
    required ArchiveCreationFormat format,
    required List<String> sourcePaths,
    required String destinationDirectory,
    String archiveName = 'TurboDrop_Archive',
    String? password,
    void Function(int completed, int total)? onProgress,
  }) async {
    if (format == ArchiveCreationFormat.rar) {
      throw UnsupportedError(
        'إنشاء RAR غير مدعوم؛ RAR للفك فقط. RAR creation is not supported.',
      );
    }
    return createZip(
      sourcePaths: sourcePaths,
      destinationDirectory: destinationDirectory,
      archiveName: archiveName,
      password: password,
      onProgress: onProgress,
    );
  }

  static Future<void> _createZipTail = Future<void>.value();

  /// Creates a ZIP archive. File contents are streamed, not loaded into RAM.
  /// Creations are serialized in-process so concurrent same-name calls
  /// cannot select the same output path and truncate each other.
  static Future<String> createZip({
    required List<String> sourcePaths,
    required String destinationDirectory,
    String archiveName = 'TurboDrop_Archive',
    String? password,
    void Function(int completed, int total)? onProgress,
  }) {
    final previous = _createZipTail;
    final release = Completer<void>();
    _createZipTail = release.future;
    return () async {
      await previous;
      try {
        return await _createZipImpl(
          sourcePaths: sourcePaths,
          destinationDirectory: destinationDirectory,
          archiveName: archiveName,
          password: password,
          onProgress: onProgress,
        );
      } finally {
        release.complete();
      }
    }();
  }

  static Future<String> _createZipImpl({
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

  /// Entry content with entry-scoped open failures delivered as stream
  /// errors instead of hanging the extraction.
  ///
  /// koni_archive 0.9.0 documents that entry-scoped problems (encrypted
  /// entry without a password, unsupported compression, stored sizes that
  /// disagree with the declared size) throw synchronously from the format
  /// reader's `openRead`, but its facade only calls that reader inside a
  /// `StreamController.onListen`. Dart routes a synchronous throw from
  /// `onListen` to the zone as an uncaught error and the stream then never
  /// emits or closes, so a plain `await for` over `archive.openRead(entry)`
  /// hangs forever and the partial-output cleanup below never runs.
  /// Listening inside a guarded zone converts that throw into an ordinary
  /// stream error, so the same rejection and cleanup path handles it; no
  /// archive check is skipped or softened.
  static Stream<Uint8List> _entryContentStream(
    Stream<Uint8List> Function() open,
  ) {
    late StreamController<Uint8List> controller;
    StreamSubscription<Uint8List>? subscription;
    void fail(Object error, StackTrace stackTrace) {
      if (controller.isClosed) return;
      controller.addError(error, stackTrace);
      unawaited(controller.close());
    }

    controller = StreamController<Uint8List>(
      onListen: () {
        runZonedGuarded(() {
          subscription = open().listen(
            controller.add,
            onError: fail,
            onDone: () {
              if (!controller.isClosed) unawaited(controller.close());
            },
          );
        }, fail);
      },
      onPause: () => subscription?.pause(),
      onResume: () => subscription?.resume(),
      onCancel: () async => subscription?.cancel(),
    );
    return controller.stream;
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
  /// Returns the directories actually created, for partial cleanup.
  static Future<List<String>> _ensureSafeDirectory(
    String root,
    String directory,
  ) async {
    final normalized = p.normalize(directory);
    if (!_isInside(root, normalized)) {
      throw const FormatException('مجلد خارج نطاق الاستخراج.');
    }
    final relative = p.relative(normalized, from: root);
    if (relative == '.') return const [];
    final created = <String>[];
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
        created.add(current);
      } else if (type != FileSystemEntityType.directory) {
        throw FormatException('المسار ليس مجلدًا: $current');
      }
    }
    return created;
  }

  static bool _isInside(String root, String target) =>
      target == root || p.isWithin(root, target);

  static String _safeName(String value) {
    var cleaned = p.basename(value)
        .replaceAll(RegExp(r'[\\/:*?"<>|\u0000-\u001F]'), '_')
        .replaceAll(RegExp(r'[. ]+$'), '')
        .trim();
    if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') {
      return 'TurboDrop_File';
    }
    const maxNameLength = 180;
    if (cleaned.length > maxNameLength) {
      final extension = p.extension(cleaned);
      cleaned = extension.length <= 32
          ? '${cleaned.substring(0, maxNameLength - extension.length)}$extension'
          : cleaned.substring(0, maxNameLength);
    }
    return cleaned;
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
