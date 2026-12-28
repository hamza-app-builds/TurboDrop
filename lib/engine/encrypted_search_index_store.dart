import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:path/path.dart' as p;

import 'arabic_search_index.dart';

/// Durable on-disk home for the encrypted local search index (TD-036).
///
/// Only the AES-256-GCM sealed form produced by [ArabicSearchIndex.seal]
/// ever touches disk: no titles, names or OCR text in plaintext. Writes
/// are atomic (temp file in the same directory, flush, rename) so a
/// process death mid-save leaves either the old or the new sealed index,
/// never a torn one. Loading fails closed: a corrupt file or a wrong key
/// throws and the sealed file is left untouched for recovery; it is never
/// silently replaced with an empty index. The key is supplied by the
/// caller (vault session); this store never derives or stores it.
class EncryptedSearchIndexStore {
  EncryptedSearchIndexStore(this.filePath, {this.maxSealedBytes = 64 * 1024 * 1024}) {
    if (filePath.trim().isEmpty) {
      throw ArgumentError.value(filePath, 'filePath');
    }
    if (maxSealedBytes < 1024) {
      throw ArgumentError.value(maxSealedBytes, 'maxSealedBytes');
    }
  }

  final String filePath;

  /// Refuse to write or read a sealed index larger than this, so a
  /// runaway index cannot fill the device or exhaust memory on load.
  final int maxSealedBytes;

  File get _file => File(filePath);
  File get _tempFile => File('$filePath.tmp');

  Future<bool> exists() => _file.exists();

  Future<void> save(ArabicSearchIndex index, SecretKey key) async {
    final sealed = await index.seal(key);
    final encoded = jsonEncode(sealed);
    if (encoded.length > maxSealedBytes) {
      throw StateError(
        'Sealed search index is ${encoded.length} bytes, over the '
        '$maxSealedBytes byte limit; not written.',
      );
    }
    await Directory(p.dirname(p.absolute(filePath))).create(recursive: true);
    await _tempFile.writeAsString(encoded, flush: true);
    try {
      await _tempFile.rename(filePath);
    } on FileSystemException {
      // Windows cannot rename over an existing file.
      if (await _file.exists()) await _file.delete();
      await _tempFile.rename(filePath);
    }
  }

  /// Returns null only when no sealed index exists yet (first run).
  /// Corruption, an oversize file or a wrong key throw; nothing is
  /// partially loaded and the file on disk is preserved.
  Future<ArabicSearchIndex?> load(
    SecretKey key, {
    int maxDocuments = 50000,
  }) async {
    if (!await _file.exists()) return null;
    final length = await _file.length();
    if (length > maxSealedBytes) {
      throw StateError(
        'Sealed search index is $length bytes, over the '
        '$maxSealedBytes byte limit; refusing to load.',
      );
    }
    final decoded = jsonDecode(await _file.readAsString());
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Sealed search index is not an object.');
    }
    return ArabicSearchIndex.open(decoded, key, maxDocuments: maxDocuments);
  }

  /// Deletes the sealed index and any leftover temp file. Returns true
  /// when something was actually removed.
  Future<bool> delete() async {
    var removed = false;
    if (await _file.exists()) {
      await _file.delete();
      removed = true;
    }
    if (await _tempFile.exists()) {
      await _tempFile.delete();
      removed = true;
    }
    return removed;
  }
}
