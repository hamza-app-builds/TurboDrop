import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'vault_engine.dart';
import 'vault_engine_stub.dart';

VaultEngineDelegate createVaultEngineDelegate() => _IoVaultEngine();

class _IoVaultEngine implements VaultEngineDelegate {
  final Random _rng = Random.secure();
  Directory? _rootDir;
  HttpServer? _streamServer;
  String _sessionToken = '';
  String _activePin = '';
  final List<VaultEntry> _entries = [];

  @override
  Future<void> initialize({required String rootDir, required String pin}) async {
    _activePin = pin;
    final path = rootDir.isEmpty
        ? '${Directory.systemTemp.path}${Platform.pathSeparator}turbodrop_vault'
        : rootDir;
    final dir = Directory(path);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _rootDir = dir;

    // Guarantee `.nomedia` exists so Android MediaStore NEVER indexes Vault files!
    final noMedia = File('${dir.path}${Platform.pathSeparator}.nomedia');
    if (!await noMedia.exists()) {
      await noMedia.writeAsString('');
    }

    await _loadIndex();
    await _ensureStreamServer();
  }

  File get _indexFile =>
      File('${_rootDir!.path}${Platform.pathSeparator}vault_index.json');

  File _entryFile(String id) =>
      File('${_rootDir!.path}${Platform.pathSeparator}$id.tdv');

  Future<void> _loadIndex() async {
    _entries.clear();
    if (_rootDir == null || !await _indexFile.exists()) return;
    try {
      final raw = jsonDecode(await _indexFile.readAsString()) as List<dynamic>;
      for (final item in raw) {
        if (item is Map<String, dynamic>) {
          _entries.add(VaultEntry.fromJson(item));
        }
      }
    } catch (_) {}
  }

  Future<void> _saveIndex() async {
    if (_rootDir == null) return;
    await _indexFile.writeAsString(
      jsonEncode(_entries.map((e) => e.toJson()).toList()),
      flush: true,
    );
  }

  String _randomHex(int bytes) => List.generate(
    bytes,
    (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<void> _ensureStreamServer() async {
    if (_streamServer != null) return;
    _sessionToken = _randomHex(16);
    try {
      _streamServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _streamServer!.listen(_handleStreamRequest);
    } catch (_) {}
  }

  Future<void> _handleStreamRequest(HttpRequest req) async {
    final segs = req.uri.pathSegments;
    // Expected: /vault-stream/<token>/<entryId>
    if (segs.length != 3 ||
        segs[0] != 'vault-stream' ||
        segs[1] != _sessionToken) {
      req.response.statusCode = HttpStatus.forbidden;
      await req.response.close();
      return;
    }

    final entryId = segs[2];
    final entry = _entries.where((e) => e.id == entryId).firstOrNull;
    if (entry == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    final encFile = _entryFile(entry.id);
    if (!await encFile.exists()) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    final totalLen = await encFile.length();
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    req.response.headers.set(
      HttpHeaders.contentTypeHeader,
      _mimeForFile(entry.fileName),
    );

    var start = 0;
    var end = totalLen - 1;
    final range = req.headers.value(HttpHeaders.rangeHeader);
    var isPartial = false;
    if (range != null && range.startsWith('bytes=')) {
      final parts = range.substring(6).split('-');
      start = int.tryParse(parts[0]) ?? 0;
      if (parts.length > 1 && parts[1].isNotEmpty) {
        end = min(int.tryParse(parts[1]) ?? (totalLen - 1), totalLen - 1);
      }
      if (start >= 0 && start < totalLen && end >= start) {
        isPartial = true;
      } else {
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        await req.response.close();
        return;
      }
    }

    final length = end - start + 1;
    req.response.statusCode = isPartial
        ? HttpStatus.partialContent
        : HttpStatus.ok;
    if (isPartial) {
      req.response.headers.set('Content-Range', 'bytes $start-$end/$totalLen');
    }
    req.response.headers.contentLength = length;

    // Stream-decrypt directly from `.tdv` into RAM chunks and pipe to player!
    final raf = await encFile.open();
    try {
      await raf.setPosition(start);
      var remaining = length;
      var cursor = start;
      while (remaining > 0) {
        final take = min(remaining, 128 * 1024);
        final encChunk = await raf.read(take);
        if (encChunk.isEmpty) break;
        final plainChunk = TurboVaultCipher.transform(
          encChunk,
          pin: _activePin,
          nonceHex: entry.nonceHex,
          byteOffset: cursor,
        );
        req.response.add(plainChunk);
        remaining -= encChunk.length;
        cursor += encChunk.length;
      }
      await req.response.flush();
    } catch (_) {
      // Player closed stream early during seek.
    } finally {
      await raf.close();
      await req.response.close();
    }
  }

  String _mimeForFile(String name) {
    final l = name.toLowerCase();
    if (l.endsWith('.mp4')) return 'video/mp4';
    if (l.endsWith('.mkv')) return 'video/x-matroska';
    if (l.endsWith('.mov')) return 'video/quicktime';
    if (l.endsWith('.webm')) return 'video/webm';
    if (l.endsWith('.mp3')) return 'audio/mpeg';
    if (l.endsWith('.m4a') || l.endsWith('.aac')) return 'audio/aac';
    if (l.endsWith('.wav')) return 'audio/wav';
    if (l.endsWith('.ogg')) return 'audio/ogg';
    if (l.endsWith('.png')) return 'image/png';
    if (l.endsWith('.jpg') || l.endsWith('.jpeg')) return 'image/jpeg';
    return 'application/octet-stream';
  }

  @override
  Future<List<VaultEntry>> loadEntries({required bool decoyMode}) async {
    return _entries.where((e) => e.isDecoy == decoyMode).toList();
  }

  @override
  Future<VaultEntry?> importRealFile({
    required String sourcePath,
    required String fileName,
    required String pin,
    required bool decoyMode,
    bool burnAfterView = false,
    bool redactedSensitiveData = false,
  }) async {
    _activePin = pin;
    final src = File(sourcePath);
    if (!await src.exists() || _rootDir == null) return null;

    final id = 'v_${DateTime.now().millisecondsSinceEpoch}_${_rng.nextInt(9999)}';
    final nonce = _randomHex(8);
    final dst = _entryFile(id);
    final totalSize = await src.length();

    // Stream-encrypt file in 256KB blocks (supports multi-GB videos effortlessly!).
    final raf = await src.open();
    final sink = dst.openWrite(mode: FileMode.write);
    try {
      var offset = 0;
      while (offset < totalSize) {
        final chunk = await raf.read(256 * 1024);
        if (chunk.isEmpty) break;
        final enc = TurboVaultCipher.transform(
          chunk,
          pin: pin,
          nonceHex: nonce,
          byteOffset: offset,
        );
        sink.add(enc);
        offset += chunk.length;
      }
      await sink.flush();
    } finally {
      await raf.close();
      await sink.close();
    }

    final entry = VaultEntry(
      id: id,
      fileName: fileName,
      originalPath: sourcePath,
      sizeBytes: totalSize,
      addedAtIso: DateTime.now().toIso8601String(),
      mediaKind: TurboVaultCipher.detectKind(fileName),
      nonceHex: nonce,
      isDecoy: decoyMode,
      redactedSensitiveData: redactedSensitiveData,
      burnAfterView: burnAfterView,
    );
    _entries.insert(0, entry);
    await _saveIndex();
    return entry;
  }

  @override
  Future<VaultEntry> importBytes({
    required Uint8List plainBytes,
    required String fileName,
    required String pin,
    required bool decoyMode,
    bool burnAfterView = false,
    bool redactedSensitiveData = false,
  }) async {
    _activePin = pin;
    final id = 'v_${DateTime.now().millisecondsSinceEpoch}_${_rng.nextInt(9999)}';
    final nonce = _randomHex(8);
    final enc = TurboVaultCipher.transform(
      plainBytes,
      pin: pin,
      nonceHex: nonce,
    );
    await _entryFile(id).writeAsBytes(enc, flush: true);

    final entry = VaultEntry(
      id: id,
      fileName: fileName,
      originalPath: 'direct://$fileName',
      sizeBytes: plainBytes.length,
      addedAtIso: DateTime.now().toIso8601String(),
      mediaKind: TurboVaultCipher.detectKind(fileName),
      nonceHex: nonce,
      isDecoy: decoyMode,
      redactedSensitiveData: redactedSensitiveData,
      burnAfterView: burnAfterView,
    );
    _entries.insert(0, entry);
    await _saveIndex();
    return entry;
  }

  @override
  Future<Uint8List?> decryptBytesInMemory({
    required VaultEntry entry,
    required String pin,
  }) async {
    final f = _entryFile(entry.id);
    if (!await f.exists()) return null;
    final enc = await f.readAsBytes();
    return TurboVaultCipher.transform(
      enc,
      pin: pin,
      nonceHex: entry.nonceHex,
    );
  }

  @override
  Future<String?> buildPrivateStreamUrl({
    required VaultEntry entry,
    required String pin,
  }) async {
    _activePin = pin;
    await _ensureStreamServer();
    if (_streamServer == null) return null;
    return 'http://127.0.0.1:${_streamServer!.port}/vault-stream/$_sessionToken/${entry.id}';
  }

  @override
  Future<String?> restoreEntryToFolder({
    required VaultEntry entry,
    required String pin,
    required String destinationDir,
  }) async {
    final encFile = _entryFile(entry.id);
    if (!await encFile.exists()) return null;

    final dir = Directory(destinationDir);
    if (!await dir.exists()) await dir.create(recursive: true);
    final outFile = File('${dir.path}${Platform.pathSeparator}${entry.fileName}');
    final totalSize = await encFile.length();

    final raf = await encFile.open();
    final sink = outFile.openWrite(mode: FileMode.write);
    try {
      var offset = 0;
      while (offset < totalSize) {
        final chunk = await raf.read(256 * 1024);
        if (chunk.isEmpty) break;
        final plain = TurboVaultCipher.transform(
          chunk,
          pin: pin,
          nonceHex: entry.nonceHex,
          byteOffset: offset,
        );
        sink.add(plain);
        offset += chunk.length;
      }
      await sink.flush();
    } finally {
      await raf.close();
      await sink.close();
    }
    return outFile.path;
  }

  @override
  Future<void> shredEntry(String entryId) async {
    final f = _entryFile(entryId);
    if (await f.exists()) {
      try {
        final len = await f.length();
        final zeroBlock = Uint8List(min(len, 64 * 1024));
        await f.writeAsBytes(zeroBlock, flush: true);
      } catch (_) {}
      await f.delete();
    }
    _entries.removeWhere((e) => e.id == entryId);
    await _saveIndex();
  }

  @override
  Future<void> dispose() async {
    await _streamServer?.close(force: true);
  }
}
