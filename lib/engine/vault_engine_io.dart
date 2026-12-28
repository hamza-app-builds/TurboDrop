import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'vault_engine.dart';
import 'vault_engine_stub.dart';
import 'vault_master_key_store.dart';

VaultEngineDelegate createVaultEngineDelegate({VaultMasterKeyStore? keyStore}) =>
    _IoVaultEngine(keyStore: keyStore);

class _FlutterSecureVaultMasterKeyStore implements VaultMasterKeyStore {
  static const _storageKey = 'turbodrop.vault.master-key.v1';
  static const _storage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );

  @override
  Future<Uint8List?> readKey() async {
    final encoded = await _storage.read(key: _storageKey);
    if (encoded == null) return null;
    final key = base64Decode(encoded);
    if (key.length != 32) {
      throw const FormatException('Stored vault master key has invalid length.');
    }
    return Uint8List.fromList(key);
  }

  @override
  Future<void> writeKey(Uint8List key) async {
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key.length', 'Expected 32 bytes');
    }
    await _storage.write(key: _storageKey, value: base64Encode(key));
  }

  @override
  Future<void> deleteKey() => _storage.delete(key: _storageKey);
}

class _IoVaultEngine implements VaultEngineDelegate {
  _IoVaultEngine({VaultMasterKeyStore? keyStore})
      : _keyStore = keyStore ?? _FlutterSecureVaultMasterKeyStore();

  final VaultMasterKeyStore _keyStore;
  Uint8List? _vaultMasterKey;
  final Random _rng = Random.secure();
  Directory? _rootDir;
  HttpServer? _streamServer;
  String _sessionToken = '';
  String _activePin = '';
  bool _activeDecoy = false;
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

    // Fail closed if secure storage is unavailable. Never fall back to a PIN-only
    // key for TDV3 data or silently replace a missing device master key.
    final storedMasterKey = await _keyStore.readKey();
    if (storedMasterKey == null) {
      if (await _containsV3VaultData(dir)) {
        throw StateError(
          'Vault master key is missing while TDV3 data exists; restore the key or use recovery.',
        );
      }
      final generated = TurboVaultCipher.randomBytes(32);
      await _keyStore.writeKey(generated);
      _vaultMasterKey = generated;
    } else {
      if (storedMasterKey.length != 32) {
        throw const FormatException('Vault master key must be 32 bytes.');
      }
      _vaultMasterKey = Uint8List.fromList(storedMasterKey);
    }

    // Guarantee `.nomedia` exists so Android MediaStore NEVER indexes Vault files!
    final noMedia = File('${dir.path}${Platform.pathSeparator}.nomedia');
    if (!await noMedia.exists()) {
      await noMedia.writeAsString('');
    }

    // Remove any legacy unencrypted plaintext index if present.
    final legacyPlainIndex = File(
      '${dir.path}${Platform.pathSeparator}vault_index.json',
    );
    if (await legacyPlainIndex.exists()) {
      try {
        await legacyPlainIndex.delete();
      } catch (_) {}
    }

    await _ensureStreamServer();
  }

  Future<bool> _containsV3VaultData(Directory dir) async {
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      if (!entity.path.endsWith('.tdv') &&
          !entity.path.endsWith('.tdv2')) {
        continue;
      }
      final raf = await entity.open();
      try {
        final header = await raf.read(4);
        if (TurboVaultCipher.isV3Header(header)) return true;
      } finally {
        await raf.close();
      }
    }
    return false;
  }

  File get _authFile =>
      File('${_rootDir!.path}${Platform.pathSeparator}vault_auth.json');

  File _indexFile(bool decoyMode) => File(
    '${_rootDir!.path}${Platform.pathSeparator}${decoyMode ? "vault_decoy_index.tdv2" : "vault_main_index.tdv2"}',
  );

  File _entryFile(String id) =>
      File('${_rootDir!.path}${Platform.pathSeparator}$id.tdv');

  @override
  Future<bool> hasPersistedPinConfig() async {
    if (_rootDir == null) return false;
    return _authFile.exists();
  }

  @override
  Future<void> savePinHashes({
    required String mainPin,
    required String decoyPin,
  }) async {
    if (_rootDir == null) return;
    final mainSalt = TurboVaultCipher.randomBytes(16);
    final decoySalt = TurboVaultCipher.randomBytes(16);
    final mainHash = await TurboVaultCipher.hashPin(
      pin: mainPin,
      salt: mainSalt,
    );
    final decoyHash = await TurboVaultCipher.hashPin(
      pin: decoyPin,
      salt: decoySalt,
    );
    await _authFile.writeAsString(
      jsonEncode({
        'version': 2,
        'kdf': 'PBKDF2-HMAC-SHA256',
        'iterations': TurboVaultCipher.authPbkdf2Iterations,
        'mainSalt': base64Encode(mainSalt),
        'mainHash': mainHash,
        'decoySalt': base64Encode(decoySalt),
        'decoyHash': decoyHash,
      }),
      flush: true,
    );
  }

  @override
  Future<String?> verifyPin(String enteredPin) async {
    if (_rootDir == null || !await _authFile.exists()) return null;
    try {
      final decoded =
          jsonDecode(await _authFile.readAsString()) as Map<String, dynamic>;
      final mainSalt = base64Decode((decoded['mainSalt'] ?? '').toString());
      final mainHash = (decoded['mainHash'] ?? '').toString();
      final computedMain = await TurboVaultCipher.hashPin(
        pin: enteredPin,
        salt: mainSalt,
      );
      if (TurboVaultCipher.constantTimeEquals(computedMain, mainHash)) {
        return 'main';
      }

      final decoySalt = base64Decode((decoded['decoySalt'] ?? '').toString());
      final decoyHash = (decoded['decoyHash'] ?? '').toString();
      final computedDecoy = await TurboVaultCipher.hashPin(
        pin: enteredPin,
        salt: decoySalt,
      );
      if (TurboVaultCipher.constantTimeEquals(computedDecoy, decoyHash)) {
        return 'decoy';
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Loads and decrypts the AES-256-GCM encrypted index for [decoyMode].
  Future<void> _loadEncryptedIndex({
    required String pin,
    required bool decoyMode,
  }) async {
    _entries.clear();
    _activePin = pin;
    _activeDecoy = decoyMode;
    if (_rootDir == null) return;
    final idxFile = _indexFile(decoyMode);
    if (!await idxFile.exists()) return;
    try {
      final enc = await idxFile.readAsBytes();
      final plain = await TurboVaultCipher.decryptBytes(
        containerBytes: enc,
        pin: pin,
        deviceKey: _vaultMasterKey,
      );
      final raw = jsonDecode(utf8.decode(plain)) as List<dynamic>;
      for (final item in raw) {
        if (item is Map<String, dynamic>) {
          _entries.add(VaultEntry.fromJson(item));
        }
      }
    } catch (_) {
      // Wrong PIN or corrupted index -> refuse silently without leaking metadata!
      _entries.clear();
    }
  }

  /// Encrypts the entire index JSON with AES-256-GCM before writing to disk.
  Future<void> _saveEncryptedIndex({
    required String pin,
    required bool decoyMode,
  }) async {
    if (_rootDir == null) return;
    final plain = Uint8List.fromList(
      utf8.encode(jsonEncode(_entries.map((e) => e.toJson()).toList())),
    );
    final enc = await TurboVaultCipher.encryptBytes(
      plainBytes: plain,
      pin: pin,
      deviceKey: _vaultMasterKey,
    );
    await _indexFile(decoyMode).writeAsBytes(enc, flush: true);
  }

  String _randomHex(int bytes) => List.generate(
    bytes,
    (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<void> _ensureStreamServer() async {
    if (_streamServer != null) return;
    _sessionToken = _randomHex(24);
    try {
      _streamServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      _streamServer!.listen(_handleStreamRequest);
    } catch (_) {}
  }

  Future<void> _handleStreamRequest(HttpRequest req) async {
    final segs = req.uri.pathSegments;
    // Expected: /vault-stream/<token>/<entryId> (loopback 127.0.0.1 only!)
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

    final raf = await encFile.open();
    var burnAfterSuccessfulFullRead = false;
    final pinForBurn = _activePin;
    final decoyForBurn = _activeDecoy;
    try {
      final headerBytes = await raf.read(TurboVaultCipher.headerLength);
      final meta = TurboVaultCipher.parseHeader(headerBytes);
      final totalLen = meta.plainLength;
      final fileSecret = TurboVaultCipher.vaultSecret(
        pin: _activePin,
        formatVersion: meta.formatVersion,
        deviceKey: _vaultMasterKey,
      );
      final fileKey = await TurboVaultCipher.deriveKey(
        secret: fileSecret,
        salt: meta.salt,
      );

      req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      req.response.headers.set(
        HttpHeaders.contentTypeHeader,
        _mimeForFile(entry.fileName),
      );

      var start = 0;
      var end = max(0, totalLen - 1);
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

      final length = totalLen == 0 ? 0 : (end - start + 1);
      req.response.statusCode = isPartial
          ? HttpStatus.partialContent
          : HttpStatus.ok;
      if (isPartial) {
        req.response.headers.set('Content-Range', 'bytes $start-$end/$totalLen');
      }
      req.response.headers.contentLength = length;

      // O(1) seekable AES-256-GCM chunk decryption directly in RAM!
      var cursor = start;
      var remaining = length;
      while (remaining > 0) {
        final chunkIdx = cursor ~/ TurboVaultCipher.plainChunkSize;
        final offsetInChunk = cursor % TurboVaultCipher.plainChunkSize;
        final chunkPlainLen = min(
          TurboVaultCipher.plainChunkSize,
          totalLen - chunkIdx * TurboVaultCipher.plainChunkSize,
        );
        final diskPos =
            TurboVaultCipher.headerLength +
            chunkIdx * TurboVaultCipher.encChunkStride;
        await raf.setPosition(diskPos);
        final encChunk = await raf.read(
          chunkPlainLen + TurboVaultCipher.macLength,
        );
        final plainChunk = await TurboVaultCipher.decryptChunk(
          encChunkWithMac: encChunk,
          key: fileKey,
          baseNonce8: meta.baseNonce8,
          chunkIndex: chunkIdx,
        );
        final take = min(remaining, plainChunk.length - offsetInChunk);
        req.response.add(
          Uint8List.sublistView(
            plainChunk,
            offsetInChunk,
            offsetInChunk + take,
          ),
        );
        cursor += take;
        remaining -= take;
      }
      await req.response.flush();

      // A Range request that happens to include the final byte can be a seek,
      // not a completed viewing session. Burn only after a successful full-body
      // GET (no Range header) has been closed successfully.
      burnAfterSuccessfulFullRead =
          VaultPlaybackPolicy.shouldBurnAfterSuccessfulRead(
        enabled: entry.burnAfterView,
        method: req.method,
        rangeHeader: range,
        totalLength: totalLen,
      );
    } on SecretBoxAuthenticationError {
      req.response.statusCode = HttpStatus.unauthorized;
    } catch (_) {
      // Player closed stream early during seek.
    } finally {
      await raf.close();
      await req.response.close();
      if (burnAfterSuccessfulFullRead) {
        Future<void>.delayed(const Duration(seconds: 2), () {
          shredEntry(entry.id, pin: pinForBurn, decoyMode: decoyForBurn);
        });
      }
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
  Future<List<VaultEntry>> loadEntries({
    required bool decoyMode,
    required String pin,
  }) async {
    await _loadEncryptedIndex(pin: pin, decoyMode: decoyMode);
    return List.unmodifiable(_entries);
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
    final src = File(sourcePath);
    if (!await src.exists() || _rootDir == null) return null;

    await _loadEncryptedIndex(pin: pin, decoyMode: decoyMode);

    final id = 'v_${DateTime.now().millisecondsSinceEpoch}_${_rng.nextInt(9999)}';
    final salt = TurboVaultCipher.randomBytes(TurboVaultCipher.saltLength);
    final baseNonce8 = TurboVaultCipher.randomBytes(
      TurboVaultCipher.baseNonceLength,
    );
    final fileSecret = TurboVaultCipher.vaultSecret(
      pin: pin,
      formatVersion: 3,
      deviceKey: _vaultMasterKey,
    );
    final fileKey = await TurboVaultCipher.deriveKey(
      secret: fileSecret,
      salt: salt,
    );
    final dst = _entryFile(id);
    final totalSize = await src.length();

    // Stream-encrypt file in authenticated 256KB AES-256-GCM chunks (supports multi-GB 4K videos!)
    final raf = await src.open();
    final sink = dst.openWrite(mode: FileMode.write);
    try {
      sink.add(
        TurboVaultCipher.buildHeader(
          salt: salt,
          baseNonce8: baseNonce8,
          plainLength: totalSize,
          formatVersion: 3,
        ),
      );
      if (totalSize == 0) {
        sink.add(
          await TurboVaultCipher.encryptChunk(
            plainChunk: Uint8List(0),
            key: fileKey,
            baseNonce8: baseNonce8,
            chunkIndex: 0,
          ),
        );
      } else {
        var offset = 0;
        var chunkIdx = 0;
        while (offset < totalSize) {
          final chunk = await raf.read(TurboVaultCipher.plainChunkSize);
          if (chunk.isEmpty) break;
          final enc = await TurboVaultCipher.encryptChunk(
            plainChunk: chunk,
            key: fileKey,
            baseNonce8: baseNonce8,
            chunkIndex: chunkIdx,
          );
          sink.add(enc);
          offset += chunk.length;
          chunkIdx++;
        }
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
      nonceHex: base64Encode(baseNonce8),
      isDecoy: decoyMode,
      redactedSensitiveData: redactedSensitiveData,
      burnAfterView: burnAfterView,
    );
    _entries.insert(0, entry);
    await _saveEncryptedIndex(pin: pin, decoyMode: decoyMode);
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
    await _loadEncryptedIndex(pin: pin, decoyMode: decoyMode);

    final id = 'v_${DateTime.now().millisecondsSinceEpoch}_${_rng.nextInt(9999)}';
    final enc = await TurboVaultCipher.encryptBytes(
      plainBytes: plainBytes,
      pin: pin,
      deviceKey: _vaultMasterKey,
    );
    await _entryFile(id).writeAsBytes(enc, flush: true);

    final entry = VaultEntry(
      id: id,
      fileName: fileName,
      originalPath: 'direct://$fileName',
      sizeBytes: plainBytes.length,
      addedAtIso: DateTime.now().toIso8601String(),
      mediaKind: TurboVaultCipher.detectKind(fileName),
      nonceHex: 'AES256GCM',
      isDecoy: decoyMode,
      redactedSensitiveData: redactedSensitiveData,
      burnAfterView: burnAfterView,
    );
    _entries.insert(0, entry);
    await _saveEncryptedIndex(pin: pin, decoyMode: decoyMode);
    return entry;
  }

  @override
  Future<Uint8List?> decryptBytesInMemory({
    required VaultEntry entry,
    required String pin,
  }) async {
    final f = _entryFile(entry.id);
    if (!await f.exists()) return null;
    try {
      final enc = await f.readAsBytes();
      return await TurboVaultCipher.decryptBytes(
        containerBytes: enc,
        pin: pin,
        deviceKey: _vaultMasterKey,
      );
    } catch (_) {
      return null;
    }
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

    // Treat vault metadata as untrusted when choosing a filesystem path.
    final requestedName = entry.fileName.replaceAll(String.fromCharCode(92), '/').split('/').last.trim();
    final safeName = requestedName
        .replaceAll(RegExp(r'[\x00-\x1F<>:"/\\|?*]'), '_')
        .replaceAll(RegExp(r'^\.+'), '')
        .trim();
    if (safeName.isEmpty) return null;
    final dot = safeName.lastIndexOf('.');
    final stem = dot > 0 ? safeName.substring(0, dot) : safeName;
    final extension = dot > 0 ? safeName.substring(dot) : '';
    var outputName = safeName;
    var suffix = 2;
    var outFile = File('${dir.path}${Platform.pathSeparator}$outputName');
    while (await outFile.exists() || await Directory(outFile.path).exists()) {
      outputName = '$stem ($suffix)$extension';
      suffix++;
      outFile = File('${dir.path}${Platform.pathSeparator}$outputName');
    }

    final tempFile = File('${outFile.path}.tdrestore-${_rng.nextInt(1 << 32)}.tmp');
    final raf = await encFile.open();
    final sink = tempFile.openWrite(mode: FileMode.write);
    try {
      final headerBytes = await raf.read(TurboVaultCipher.headerLength);
      final meta = TurboVaultCipher.parseHeader(headerBytes);
      final fileSecret = TurboVaultCipher.vaultSecret(
        pin: pin,
        formatVersion: meta.formatVersion,
        deviceKey: _vaultMasterKey,
      );
      final fileKey = await TurboVaultCipher.deriveKey(
        secret: fileSecret,
        salt: meta.salt,
      );

      var plainWritten = 0;
      var chunkIdx = 0;
      while (plainWritten < meta.plainLength) {
        final expectedPlain = min(
          TurboVaultCipher.plainChunkSize,
          meta.plainLength - plainWritten,
        );
        final encChunk = await raf.read(
          expectedPlain + TurboVaultCipher.macLength,
        );
        if (encChunk.length != expectedPlain + TurboVaultCipher.macLength) {
          throw const FormatException('Vault entry is truncated.');
        }
        final plain = await TurboVaultCipher.decryptChunk(
          encChunkWithMac: encChunk,
          key: fileKey,
          baseNonce8: meta.baseNonce8,
          chunkIndex: chunkIdx,
        );
        sink.add(plain);
        plainWritten += plain.length;
        chunkIdx++;
      }
      await sink.flush();
      await sink.close();
      if (await outFile.exists()) {
        throw const FileSystemException('Restore destination already exists.');
      }
      await tempFile.rename(outFile.path);
      return outFile.path;
    } catch (_) {
      try {
        await sink.close();
        if (await tempFile.exists()) await tempFile.delete();
      } catch (_) {}
      return null;
    } finally {
      await raf.close();
      try {
        await sink.close();
      } catch (_) {}
    }
  }

  /// Best-effort logical overwrite before unlinking. Flash storage controllers,
  /// wear-leveling, snapshots, and backups can retain old physical blocks; this
  /// operation is NOT a guarantee of secure erasure.
  @override
  Future<void> shredEntry(
    String entryId, {
    required String pin,
    required bool decoyMode,
  }) async {
    final f = _entryFile(entryId);
    if (await f.exists()) {
      try {
        final len = await f.length();
        final raf = await f.open(mode: FileMode.writeOnly);
        try {
          await raf.setPosition(0);
          final wipeBuf = Uint8List(256 * 1024);
          var left = len;
          while (left > 0) {
            final n = min(left, wipeBuf.length);
            await raf.writeFrom(wipeBuf, 0, n);
            left -= n;
          }
          await raf.flush();
        } finally {
          await raf.close();
        }
      } catch (_) {}
      try {
        await f.delete();
      } catch (_) {}
    }
    _entries.removeWhere((e) => e.id == entryId);
    await _saveEncryptedIndex(pin: pin, decoyMode: decoyMode);
  }

  @override
  Future<void> dispose() async {
    await _streamServer?.close(force: true);
    _vaultMasterKey?.fillRange(0, _vaultMasterKey!.length, 0);
    _vaultMasterKey = null;
    _activePin = '';
    _sessionToken = '';
  }
}
