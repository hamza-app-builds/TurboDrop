import 'dart:io';

import 'package:path/path.dart' as p;

/// Media isolation for vault storage (TD-038).
///
/// Android's MediaStore/gallery scanners skip any directory containing a
/// `.nomedia` file, including its subdirectories. This unit guarantees
/// that marker in the vault root and every existing subdirectory, audits
/// the tree for plaintext media that should never be there, and fails
/// closed: if a marker cannot be created as a regular file (for example
/// a directory or symlink squats on the marker path), it throws instead
/// of letting callers write vault content into a scannable folder.
/// Callers must ensure isolation BEFORE writing any vault blob.
const vaultPlaintextMediaExtensions = <String>{
  '.jpg', '.jpeg', '.png', '.gif', '.webp', '.heic', '.heif', '.bmp',
  '.mp4', '.m4v', '.mov', '.mkv', '.webm', '.avi', '.3gp',
  '.mp3', '.m4a', '.aac', '.ogg', '.opus', '.flac', '.wav',
};

class VaultIsolationAudit {
  const VaultIsolationAudit({
    required this.markerPresent,
    required this.markerMissingDirectories,
    required this.plaintextMediaPaths,
    required this.totalFiles,
  });

  /// `.nomedia` present as a regular file in the vault root.
  final bool markerPresent;

  /// Directories (root or subdirectories) without a regular `.nomedia`.
  final List<String> markerMissingDirectories;

  /// Plaintext media files found inside the vault tree. Vault content
  /// must be ciphertext (`.tdv`/`.blob`); any entry here is a leak into
  /// gallery-visible form even with the marker present.
  final List<String> plaintextMediaPaths;

  final int totalFiles;

  bool get isolated =>
      markerPresent &&
      markerMissingDirectories.isEmpty &&
      plaintextMediaPaths.isEmpty;
}

/// Creates [vaultDirectory] if needed and guarantees a regular `.nomedia`
/// file in it and every existing subdirectory. Throws [StateError] when
/// a marker path is blocked by a non-regular entry, so vault writes fail
/// closed instead of landing in a media-scannable folder. Returns the
/// number of directories verified.
Future<int> ensureVaultMediaIsolation(Directory vaultDirectory) async {
  await vaultDirectory.create(recursive: true);
  var verified = 0;
  final pending = <Directory>[vaultDirectory];
  while (pending.isNotEmpty) {
    final dir = pending.removeLast();
    await _ensureMarker(dir);
    verified++;
    await for (final entity in dir.list(followLinks: false)) {
      // Never descend into symlinked directories: they may point outside
      // the vault, and writing markers there would touch foreign trees.
      if (entity is Directory) pending.add(entity);
    }
  }
  return verified;
}

Future<void> _ensureMarker(Directory dir) async {
  final markerPath = p.join(dir.path, '.nomedia');
  final type = await FileSystemEntity.type(markerPath, followLinks: false);
  if (type == FileSystemEntityType.file) return;
  if (type != FileSystemEntityType.notFound) {
    throw StateError(
      'Vault .nomedia marker path is blocked by a non-file entry: '
      '$markerPath. Refusing to use this vault directory.',
    );
  }
  await File(markerPath).writeAsBytes(const [], flush: true);
  final after = await FileSystemEntity.type(markerPath, followLinks: false);
  if (after != FileSystemEntityType.file) {
    throw StateError('Vault .nomedia marker could not be verified: $markerPath');
  }
}

/// Read-only audit; never creates or deletes anything.
Future<VaultIsolationAudit> auditVaultMediaIsolation(
  Directory vaultDirectory,
) async {
  final missing = <String>[];
  final plaintext = <String>[];
  var totalFiles = 0;
  var rootMarker = false;
  if (!await vaultDirectory.exists()) {
    return VaultIsolationAudit(
      markerPresent: false,
      markerMissingDirectories: [vaultDirectory.path],
      plaintextMediaPaths: const [],
      totalFiles: 0,
    );
  }
  final pending = <Directory>[vaultDirectory];
  while (pending.isNotEmpty) {
    final dir = pending.removeLast();
    final markerPath = p.join(dir.path, '.nomedia');
    final markerType =
        await FileSystemEntity.type(markerPath, followLinks: false);
    if (markerType == FileSystemEntityType.file) {
      if (p.equals(dir.path, vaultDirectory.path)) rootMarker = true;
    } else {
      missing.add(dir.path);
    }
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is Directory) {
        pending.add(entity);
      } else if (entity is File) {
        totalFiles++;
        if (vaultPlaintextMediaExtensions
            .contains(p.extension(entity.path).toLowerCase())) {
          plaintext.add(entity.path);
        }
      }
    }
  }
  missing.sort();
  plaintext.sort();
  return VaultIsolationAudit(
    markerPresent: rootMarker,
    markerMissingDirectories: List.unmodifiable(missing),
    plaintextMediaPaths: List.unmodifiable(plaintext),
    totalFiles: totalFiles,
  );
}

/// Ensures markers, then audits; throws when plaintext media is present.
/// Use before accepting vault content into a directory whose history is
/// not fully trusted.
Future<VaultIsolationAudit> assertVaultMediaIsolated(
  Directory vaultDirectory,
) async {
  await ensureVaultMediaIsolation(vaultDirectory);
  final audit = await auditVaultMediaIsolation(vaultDirectory);
  if (!audit.isolated) {
    throw StateError(
      'Vault directory is not media-isolated: '
      'missing markers=${audit.markerMissingDirectories}, '
      'plaintext media=${audit.plaintextMediaPaths}',
    );
  }
  return audit;
}

/// True when [path] is the vault root or inside it, after normalization.
/// Directory listings and media-scan candidate lists must drop such paths
/// so vault content never surfaces in library/gallery views.
bool isPathInsideVault(String path, String vaultRoot) {
  final normalizedPath = p.normalize(p.absolute(path));
  final normalizedRoot = p.normalize(p.absolute(vaultRoot));
  return normalizedPath == normalizedRoot ||
      p.isWithin(normalizedRoot, normalizedPath);
}

/// Returns [paths] with every vault-internal path removed.
List<String> excludeVaultPaths(Iterable<String> paths, String vaultRoot) =>
    paths.where((path) => !isPathInsideVault(path, vaultRoot)).toList();
