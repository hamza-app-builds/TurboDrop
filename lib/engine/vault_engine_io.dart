import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'vault_engine.dart';
import 'vault_engine_stub.dart';
import 'vault_media_isolation.dart';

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
  Future<void> _vaultIoTail = Future<void>.value();

  /// Serializes index migration and destructive vault operations. A playback
  /// burn must never zero a blob while another request is migrating it.
  Future<T> _runVaultIo<T>(Future<T> Function() operation) {
    final previous = _vaultIoTail;
    final release = Completer<void>();
    _vaultIoTail = release.future;
    return () async {
      await previous;
      try {
        return await operation();
      } finally {
        release.complete();
      }
    }();
  }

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
    await _recoverVaultMigrationArtifacts(dir);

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

    // Guarantee `.nomedia` in the vault root and every subdirectory so
    // Android MediaStore NEVER indexes Vault files. Fails closed when a
    // marker path is blocked, instead of unlocking into a scannable tree.
    await ensureVaultMediaIsolation(dir);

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

  File _entryFile(String id) {
    if (!VaultEntry.isValidId(id)) {
      throw ArgumentError.value(id, 'id', 'Invalid vault entry id');
    }
    return File('${_rootDir!.path}${Platform.pathSeparator}$id.tdv');
  }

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

  /// Loads the encrypted index and upgrades legacy TDV2 entries in place.
  /// Each blob is streamed through bounded 256 KB buffers and replaced only
  /// after every destination chunk has been re-authenticated.
  Future<void> _loadEncryptedIndex({
    required String pin,
    required bool decoyMode,
  }) => _runVaultIo(
    () => _loadEncryptedIndexUnlocked(pin: pin, decoyMode: decoyMode),
  );

  Future<void> _loadEncryptedIndexUnlocked({
    required String pin,
    required bool decoyMode,
  }) async {
    _entries.clear();
    _activePin = pin;
    _activeDecoy = decoyMode;
    if (_rootDir == null) return;
    final idxFile = _indexFile(decoyMode);
    if (!await idxFile.exists()) return;

    late Uint8List encryptedIndex;
    late Uint8List plainIndex;
    late List<dynamic> rawEntries;
    late int indexVersion;
    try {
      encryptedIndex = await idxFile.readAsBytes();
      indexVersion = TurboVaultCipher.parseHeader(encryptedIndex).formatVersion;
      plainIndex = await TurboVaultCipher.decryptBytes(
        containerBytes: encryptedIndex,
        pin: pin,
        deviceKey: _vaultMasterKey,
      );
      rawEntries = jsonDecode(utf8.decode(plainIndex)) as List<dynamic>;
    } catch (_) {
      // Wrong PIN or corrupt index: do not expose partially decoded metadata.
      _entries.clear();
      return;
    }

    for (final item in rawEntries) {
      if (item is Map<String, dynamic>) {
        final entry = VaultEntry.fromJson(item);
        // TD-015: never let stored metadata address files outside the
        // vault root through a crafted entry ID.
        if (VaultEntry.isValidId(entry.id)) {
          _entries.add(entry);
        }
      }
    }

    var migratedAnyEntry = false;
    try {
      for (final entry in List<VaultEntry>.from(_entries)) {
        final migrated = await _migrateLegacyEntryToTdv3(
          entry: entry,
          pin: pin,
        );
        migratedAnyEntry = migratedAnyEntry || migrated;
      }
      // The index is rewritten only after all existing legacy blobs were
      // migrated. If interrupted, a mixed TDV2/TDV3 set remains readable.
      if (migratedAnyEntry || indexVersion == 2) {
        await _saveEncryptedIndex(pin: pin, decoyMode: decoyMode);
      }
    } catch (_) {
      _entries.clear();
      rethrow;
    }
  }

  Future<void> _recoverVaultMigrationArtifacts(Directory dir) async {
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is! File) continue;
      final name = entity.uri.pathSegments.isEmpty
          ? entity.path
          : entity.uri.pathSegments.last;
      if (name.endsWith('.tdv2-backup')) {
        final targetPath = entity.path.substring(
          0,
          entity.path.length - '.tdv2-backup'.length,
        );
        final target = File(targetPath);
        if (!await target.exists()) {
          await entity.rename(targetPath);
          continue;
        }
        final targetRaf = await target.open();
        late int targetVersion;
        try {
          targetVersion = TurboVaultCipher.parseHeader(
            await targetRaf.read(TurboVaultCipher.headerLength),
          ).formatVersion;
        } on FormatException {
          // Unknown/corrupt target format: fail closed and leave the
          // preserved backup untouched for manual recovery.
          throw StateError(
            'Vault migration recovery found an unknown target format.',
          );
        } finally {
          await targetRaf.close();
        }
        if (targetVersion == 2) {
          // A TDV2 target means the replacement did not complete. Restore the
          // preserved original over the target rather than discarding it.
          await target.delete();
          await entity.rename(targetPath);
          continue;
        }
        if (targetVersion == 3) {
          // The verified TDV3 replacement completed; the old backup is obsolete.
          await entity.delete();
          continue;
        }
        throw StateError('Vault migration recovery found an unknown target format.');
      } else if (name.contains('.tdv3-migration-') && name.endsWith('.tmp')) {
        await entity.delete();
      }
    }
  }

  Future<void> _replaceVaultFileAtomically({
    required File temporary,
    required File target,
  }) async {
    final backup = File('${target.path}.tdv2-backup');
    if (await backup.exists()) {
      throw StateError('Unrecovered vault migration backup exists.');
    }
    final hadTarget = await target.exists();
    if (hadTarget) await target.rename(backup.path);
    try {
      await temporary.rename(target.path);
    } catch (_) {
      if (hadTarget && await backup.exists() && !await target.exists()) {
        await backup.rename(target.path);
      }
      rethrow;
    }
    if (hadTarget && await backup.exists()) {
      await backup.delete();
    }
  }

  bool _sameVaultBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var difference = 0;
    for (var i = 0; i < a.length; i++) {
      difference |= a[i] ^ b[i];
    }
    return difference == 0;
  }

  Future<bool> _migrateLegacyEntryToTdv3({
    required VaultEntry entry,
    required String pin,
  }) async {
    if (_rootDir == null) return false;
    final deviceKey = _vaultMasterKey;
    if (deviceKey == null || deviceKey.length != 32) {
      throw StateError('Cannot migrate TDV2 without the platform vault master key.');
    }
    final source = _entryFile(entry.id);
    if (!await source.exists()) return false;

    final sourceRaf = await source.open();
    File? temporary;
    IOSink? sink;
    try {
      final headerBytes = await sourceRaf.read(TurboVaultCipher.headerLength);
      final metadata = TurboVaultCipher.parseHeader(headerBytes);
      if (metadata.formatVersion == 3) return false;

      final chunkCount = metadata.plainLength == 0
          ? 1
          : (metadata.plainLength + TurboVaultCipher.plainChunkSize - 1) ~/
              TurboVaultCipher.plainChunkSize;
      final expectedLength = TurboVaultCipher.headerLength +
          metadata.plainLength +
          chunkCount * TurboVaultCipher.macLength;
      if (await sourceRaf.length() != expectedLength) {
        throw const FormatException(
          'Legacy TDV2 vault entry is truncated or has trailing bytes.',
        );
      }

      final oldKey = await TurboVaultCipher.deriveKey(
        secret: TurboVaultCipher.vaultSecret(
          pin: pin,
          formatVersion: 2,
        ),
        salt: metadata.salt,
      );
      final newSalt = TurboVaultCipher.randomBytes(TurboVaultCipher.saltLength);
      final newNonce = TurboVaultCipher.randomBytes(
        TurboVaultCipher.baseNonceLength,
      );
      final newKey = await TurboVaultCipher.deriveKey(
        secret: TurboVaultCipher.vaultSecret(
          pin: pin,
          formatVersion: 3,
          deviceKey: deviceKey,
        ),
        salt: newSalt,
      );
      temporary = File(
        '${source.path}.tdv3-migration-${_randomHex(8)}.tmp',
      );
      sink = temporary.openWrite(mode: FileMode.write);
      sink.add(
        TurboVaultCipher.buildHeader(
          salt: newSalt,
          baseNonce8: newNonce,
          plainLength: metadata.plainLength,
          formatVersion: 3,
        ),
      );
      var plainRead = 0;
      var chunkIndex = 0;
      do {
        final expectedPlain = metadata.plainLength == 0
            ? 0
            : min(
                TurboVaultCipher.plainChunkSize,
                metadata.plainLength - plainRead,
              );
        final encryptedOld = await sourceRaf.read(
          expectedPlain + TurboVaultCipher.macLength,
        );
        if (encryptedOld.length != expectedPlain + TurboVaultCipher.macLength) {
          throw const FormatException('Legacy TDV2 vault chunk is truncated.');
        }
        final plain = await TurboVaultCipher.decryptChunk(
          encChunkWithMac: encryptedOld,
          key: oldKey,
          baseNonce8: metadata.baseNonce8,
          chunkIndex: chunkIndex,
        );
        if (plain.length != expectedPlain) {
          throw const FormatException('Legacy TDV2 vault chunk length mismatch.');
        }
        final encryptedNew = await TurboVaultCipher.encryptChunk(
          plainChunk: plain,
          key: newKey,
          baseNonce8: newNonce,
          chunkIndex: chunkIndex,
        );
        final verifiedPlain = await TurboVaultCipher.decryptChunk(
          encChunkWithMac: encryptedNew,
          key: newKey,
          baseNonce8: newNonce,
          chunkIndex: chunkIndex,
        );
        if (!_sameVaultBytes(plain, verifiedPlain)) {
          throw StateError('TDV3 migration verification failed.');
        }
        sink.add(encryptedNew);
        plainRead += plain.length;
        chunkIndex++;
      } while (plainRead < metadata.plainLength);

      await sink.flush();
      await sink.close();
      sink = null;
      await _replaceVaultFileAtomically(
        temporary: temporary,
        target: source,
      );
      temporary = null;
      return true;
    } catch (_) {
      if (sink != null) {
        try {
          await sink.close();
        } catch (_) {}
      }
      if (temporary != null && await temporary.exists()) {
        try {
          await temporary.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      await sourceRaf.close();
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
    final target = _indexFile(decoyMode);
    final temporary = File('${target.path}.tdv3-migration-${_randomHex(8)}.tmp');
    await temporary.writeAsBytes(enc, flush: true);
    await _replaceVaultFileAtomically(temporary: temporary, target: target);
  }

  String _randomHex(int bytes) => List.generate(
    bytes,
    (_) => _rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  /// Collision-proof entry ID: 128 random bits, verified unused on disk
  /// and in the loaded index before any blob is written.
  Future<String> _newEntryId() async {
    while (true) {
      final id = 'v_${_randomHex(16)}';
      if (_entries.any((entry) => entry.id == id)) continue;
      if (!await _entryFile(id).exists()) return id;
    }
  }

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
        _sessionToken.isEmpty ||
        !TurboVaultCipher.constantTimeEquals(segs[1], _sessionToken) ||
        (req.method != 'GET' && req.method != 'HEAD')) {
      req.response.statusCode = HttpStatus.forbidden;
      await req.response.close();
      return;
    }

    final entryId = segs[2];
    if (!VaultEntry.isValidId(entryId)) {
      req.response.statusCode = HttpStatus.forbidden;
      await req.response.close();
      return;
    }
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
      final chunkCount = totalLen == 0
          ? 1
          : (totalLen + TurboVaultCipher.plainChunkSize - 1) ~/
              TurboVaultCipher.plainChunkSize;
      final expectedFileLength = TurboVaultCipher.headerLength +
          totalLen +
          chunkCount * TurboVaultCipher.macLength;
      if (await raf.length() != expectedFileLength) {
        throw const FormatException(
          'Vault entry is truncated or has trailing bytes.',
        );
      }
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
      if (range != null) {
        final parts = range.startsWith('bytes=')
            ? range.substring(6).split('-')
            : const <String>[];
        final parsedStart = parts.length == 2 ? int.tryParse(parts[0]) : null;
        final parsedEnd = parts.length == 2 && parts[1].isNotEmpty
            ? int.tryParse(parts[1])
            : null;
        start = parsedStart ?? -1;
        if (parsedEnd != null) {
          end = min(parsedEnd, totalLen - 1);
        }
        if (parsedStart != null &&
            (parts[1].isEmpty || parsedEnd != null) &&
            start >= 0 &&
            start < totalLen &&
            end >= start) {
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
      var remaining = req.method == 'HEAD' ? 0 : length;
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

    final id = await _newEntryId();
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
    var plainWritten = 0;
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
        var chunkIdx = 0;
        while (plainWritten < totalSize) {
          final remaining = totalSize - plainWritten;
          final chunk = await raf.read(
            min(TurboVaultCipher.plainChunkSize, remaining),
          );
          if (chunk.isEmpty) break;
          final enc = await TurboVaultCipher.encryptChunk(
            plainChunk: chunk,
            key: fileKey,
            baseNonce8: baseNonce8,
            chunkIndex: chunkIdx,
          );
          sink.add(enc);
          plainWritten += chunk.length;
          chunkIdx++;
        }
      }
      await sink.flush();
    } catch (_) {
      try {
        await sink.close();
        if (await dst.exists()) await dst.delete();
      } catch (_) {}
      rethrow;
    } finally {
      await raf.close();
      await sink.close();
    }
    if (plainWritten != totalSize) {
      // Source shrank mid-import: never index a truncated blob whose
      // header promises bytes that were never encrypted.
      try {
        if (await dst.exists()) await dst.delete();
      } catch (_) {}
      return null;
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
    try {
      await _saveEncryptedIndex(pin: pin, decoyMode: decoyMode);
    } catch (_) {
      _entries.removeWhere((candidate) => candidate.id == entry.id);
      try {
        final blob = _entryFile(entry.id);
        if (await blob.exists()) await blob.delete();
      } catch (_) {}
      rethrow;
    }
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

    final id = await _newEntryId();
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
    try {
      await _saveEncryptedIndex(pin: pin, decoyMode: decoyMode);
    } catch (_) {
      _entries.removeWhere((candidate) => candidate.id == entry.id);
      try {
        final blob = _entryFile(entry.id);
        if (await blob.exists()) await blob.delete();
      } catch (_) {}
      rethrow;
    }
    return entry;
  }

  @override
  Future<Uint8List?> decryptBytesInMemory({
    required VaultEntry entry,
    required String pin,
  }) async {
    if (!VaultEntry.isValidId(entry.id)) return null;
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
    if (!VaultEntry.isValidId(entry.id)) return null;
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
    if (!VaultEntry.isValidId(entry.id)) return null;
    final encFile = _entryFile(entry.id);
    if (!await encFile.exists()) return null;

    final dir = Directory(destinationDir);
    if (!await dir.exists()) await dir.create(recursive: true);

    // Treat vault metadata as untrusted when choosing a filesystem path.
    final requestedName = entry.fileName.replaceAll(String.fromCharCode(92), '/').split('/').last.trim();
    var safeName = requestedName
        .replaceAll(RegExp(r'[\x00-\x1F<>:"/\\|?*]'), '_')
        .replaceAll(RegExp(r'^\.+'), '')
        .replaceAll(RegExp(r'[. ]+$'), '')
        .trim();
    if (safeName.isEmpty) return null;
    var dot = safeName.lastIndexOf('.');
    var stem = dot > 0 ? safeName.substring(0, dot) : safeName;
    var extension = dot > 0 ? safeName.substring(dot) : '';
    if (extension.length > 32) {
      stem = safeName;
      extension = '';
    }
    stem = stem.replaceAll(RegExp(r'[. ]+$'), '');
    if (stem.isEmpty) return null;
    // Windows device names must never be restored as plain files.
    if (RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])$', caseSensitive: false)
        .hasMatch(stem)) {
      stem = '${stem}_';
    }
    // Truncate overlong metadata names while preserving the extension
    // and leaving room for a collision suffix.
    const maxNameLength = 180;
    if (stem.length + extension.length > maxNameLength) {
      stem = stem.substring(0, maxNameLength - extension.length);
    }
    safeName = '$stem$extension';
    dot = safeName.lastIndexOf('.');
    stem = dot > 0 ? safeName.substring(0, dot) : safeName;
    extension = dot > 0 ? safeName.substring(dot) : '';

    // TD-015: reserve the destination name atomically with an exclusive
    // placeholder; concurrent restores of the same name each own a
    // distinct path from the moment it is reserved, and the final
    // rename can never overwrite someone else's file.
    late final File outFile;
    var reserved = false;
    var suffix = 1;
    while (!reserved) {
      final outputName =
          suffix == 1 ? safeName : '$stem ($suffix)$extension';
      final candidate =
          File('${dir.path}${Platform.pathSeparator}$outputName');
      try {
        await candidate.create(exclusive: true);
        outFile = candidate;
        reserved = true;
      } on FileSystemException {
        // Something already occupies this name (file, directory or a
        // concurrent restore's placeholder): try the next suffix. A
        // notFound type means the failure was not a collision (for
        // example the destination directory vanished), so fail closed
        // instead of spinning through suffixes.
        if (await FileSystemEntity.type(candidate.path,
                followLinks: false) ==
            FileSystemEntityType.notFound) {
          return null;
        }
        suffix++;
        if (suffix > 10000) return null;
      }
    }

    final tempFile = File('${outFile.path}.tdrestore-${_rng.nextInt(1 << 32)}.tmp');
    final RandomAccessFile raf;
    try {
      raf = await encFile.open();
    } catch (_) {
      // Release only our own empty placeholder.
      try {
        if (await outFile.exists() && await outFile.length() == 0) {
          await outFile.delete();
        }
      } catch (_) {}
      return null;
    }
    final sink = tempFile.openWrite(mode: FileMode.write);
    try {
      final headerBytes = await raf.read(TurboVaultCipher.headerLength);
      final meta = TurboVaultCipher.parseHeader(headerBytes);
      if (meta.plainLength != entry.sizeBytes) {
        throw const FormatException('Vault entry size metadata mismatch.');
      }
      final chunkCount = meta.plainLength == 0
          ? 1
          : (meta.plainLength + TurboVaultCipher.plainChunkSize - 1) ~/
              TurboVaultCipher.plainChunkSize;
      final expectedFileLength = TurboVaultCipher.headerLength +
          meta.plainLength +
          chunkCount * TurboVaultCipher.macLength;
      if (await raf.length() != expectedFileLength) {
        throw const FormatException(
          'Vault entry is truncated or has trailing bytes.',
        );
      }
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
      // do-while: a zero-length entry still has one authenticated chunk
      // whose MAC must verify before an empty file is restored.
      do {
        final expectedPlain = meta.plainLength == 0
            ? 0
            : min(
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
        if (plain.length != expectedPlain) {
          throw const FormatException('Vault entry chunk length mismatch.');
        }
        sink.add(plain);
        plainWritten += plain.length;
        chunkIdx++;
      } while (plainWritten < meta.plainLength);
      await sink.flush();
      await sink.close();
      try {
        // POSIX rename atomically replaces only our own placeholder.
        await tempFile.rename(outFile.path);
      } on FileSystemException {
        // Windows refuses rename-over-existing: drop the empty
        // placeholder we reserved, then rename into the reserved name.
        // If the placeholder is no longer our empty file, do not touch
        // it and fail instead of overwriting someone else's file.
        if (!await outFile.exists() || await outFile.length() != 0) {
          rethrow;
        }
        await outFile.delete();
        await tempFile.rename(outFile.path);
      }
      return outFile.path;
    } catch (_) {
      try {
        await sink.close();
        if (await tempFile.exists()) await tempFile.delete();
        // Remove only the empty placeholder we reserved.
        if (await outFile.exists() && await outFile.length() == 0) {
          await outFile.delete();
        }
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
  }) => _runVaultIo(
    () => _shredEntryUnlocked(entryId, pin: pin, decoyMode: decoyMode),
  );

  Future<void> _shredEntryUnlocked(
    String entryId, {
    required String pin,
    required bool decoyMode,
  }) async {
    if (!VaultEntry.isValidId(entryId)) {
      _entries.removeWhere((e) => e.id == entryId);
      await _saveEncryptedIndex(pin: pin, decoyMode: decoyMode);
      return;
    }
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
