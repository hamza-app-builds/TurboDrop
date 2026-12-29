import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/engine/pairing_crypto.dart';
import 'package:turbodrop/engine/resilient_download_manager.dart';
import 'package:turbodrop/engine/turbo_engine.dart';
import 'package:turbodrop/engine/vault_engine.dart';

/// Defect-register proof that does not need physical devices:
/// TD-012 lane wording, TD-013 resume after engine restart,
/// TD-014 concurrent/duplicate/reordered chunk stress,
/// TD-015 duplicate names, receipt idempotency and vault restore.
/// These tests do NOT close any register item by themselves; CI on the
/// merged head plus device evidence are still required where noted.

class _Receiver {
  _Receiver(this.engine, this.port, this.token, this.dir);
  final TurboEngine engine;
  final int port;
  final String token;
  final Directory dir;
  String get base => 'http://127.0.0.1:$port';
  // One X25519 session per uploadId (TD-001 fail-closed: plaintext
  // chunk/status/commit requests are rejected with HTTP 426).
  final Map<String, Future<SecretKey>> sessions = {};
}

Future<_Receiver> _startReceiver(Directory dir) async {
  final engine = TurboEngine();
  final status = await engine.startLocalServer(
    deviceName: 'Register Stress Receiver',
    destinationFolder: dir.path,
    speedProfile: SpeedProfile.hyperTurbo,
    preferredPort: 0,
  );
  await engine.setReceiveMode(true);
  return _Receiver(engine, status.port, status.sessionToken, dir);
}

const _senderName = 'Register Stress';

Future<SecretKey> _session(HttpClient client, _Receiver r, String uploadId) {
  return r.sessions.putIfAbsent(uploadId, () async {
    final ephemeral = await TurboDropPairingCrypto.createEphemeralKey();
    final rng = Random.secure();
    final clientNonce = List<int>.generate(32, (_) => rng.nextInt(256));
    final publicKeyB64 = base64Url.encode(ephemeral.publicKey);
    final clientNonceB64 = base64Url.encode(clientNonce);
    final proof = await TurboDropPairingCrypto.createTranscriptProof(
      secretKey: SecretKey(utf8.encode(r.token)),
      transcript:
          'TurboDrop/v1/handshake/client/$uploadId/$publicKeyB64/$clientNonceB64',
    );
    final req = await client.postUrl(
      Uri.parse('${r.base}/api/turbodrop/secure-session'),
    );
    req.headers.contentType = ContentType.json;
    req.write(
      jsonEncode({
        'uploadId': uploadId,
        'publicKey': publicKeyB64,
        'clientNonce': clientNonceB64,
        'proof': proof,
      }),
    );
    final res = await req.close();
    final body = await utf8.decoder.bind(res).join();
    if (res.statusCode != HttpStatus.ok) {
      throw StateError('secure-session failed: ${res.statusCode} $body');
    }
    final decoded = jsonDecode(body) as Map<String, dynamic>;
    return ephemeral.derivePeerSessionKey(
      remotePublicKey: base64Url.decode(decoded['publicKey'] as String),
      salt: base64Url.decode(decoded['salt'] as String),
      sessionContext: uploadId,
    );
  });
}

Future<String> _proof(
  SecretKey key,
  String method,
  String path,
  String uploadId,
  String detail,
) => TurboDropPairingCrypto.createTranscriptProof(
  secretKey: key,
  transcript: 'TurboDrop/v1/request/$method/$path/$uploadId/$detail',
);

Future<(int, Map<String, dynamic>)> _postChunk(
  HttpClient client,
  _Receiver r, {
  required String uploadId,
  required int index,
  required int totalChunks,
  required int totalBytes,
  required String fileName,
  required List<int> bytes,
}) async {
  final key = await _session(client, r, uploadId);
  final crc = Crc32.hex(bytes);
  final sealed = await TurboDropPairingCrypto.encryptChunk(
    sessionKey: key,
    plaintext: bytes,
    transferId: uploadId,
    chunkIndex: index,
  );
  final wire = [...sealed.nonce, ...sealed.mac, ...sealed.cipherText];
  final req = await client.postUrl(
    Uri.parse('${r.base}/api/turbodrop/upload-chunk'),
  );
  req.headers.set('X-Turbo-Secure-Version', '1');
  req.headers.set('X-Turbo-Upload-Id', uploadId);
  req.headers.set('X-Turbo-Chunk-Index', '$index');
  req.headers.set('X-Turbo-Total-Chunks', '$totalChunks');
  req.headers.set('X-Turbo-Total-Bytes', '$totalBytes');
  req.headers.set('X-Turbo-Parallel-Streams', '20');
  req.headers.set('X-Turbo-File-Name', Uri.encodeComponent(fileName));
  req.headers.set('X-Turbo-Sender-Name', Uri.encodeComponent(_senderName));
  req.headers.set('X-Chunk-CRC32', crc);
  req.headers.set(
    'X-Turbo-Session-Proof',
    await _proof(
      key,
      'POST',
      '/api/turbodrop/upload-chunk',
      uploadId,
      [
        '$index',
        '$totalChunks',
        '$totalBytes',
        Uri.encodeComponent(fileName),
        Uri.encodeComponent(_senderName),
        '20',
        crc,
      ].join('|'),
    ),
  );
  req.contentLength = wire.length;
  req.add(wire);
  final res = await req.close();
  final body = await utf8.decoder.bind(res).join();
  return (
    res.statusCode,
    body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(body) as Map<String, dynamic>,
  );
}

Future<(int, Map<String, dynamic>)> _commit(
  HttpClient client,
  _Receiver r, {
  required String uploadId,
  required String fileName,
  required int totalChunks,
  required int totalBytes,
  required String expectedCrc32,
  bool renegotiated = false,
}) async {
  final key = await _session(client, r, uploadId);
  final commitContext = [
    Uri.encodeComponent(fileName),
    Uri.encodeComponent(_senderName),
    '$totalChunks',
    '$totalBytes',
    expectedCrc32,
    '20',
    '0',
  ].join('|');
  final req = await client.postUrl(
    Uri.parse('${r.base}/api/turbodrop/commit-upload'),
  );
  req.headers.set('X-Turbo-Secure-Version', '1');
  req.headers.set('X-Turbo-Upload-Id', uploadId);
  req.headers.set('X-Turbo-Commit-Context', commitContext);
  req.headers.set(
    'X-Turbo-Session-Proof',
    await _proof(
      key,
      'POST',
      '/api/turbodrop/commit-upload',
      uploadId,
      commitContext,
    ),
  );
  req.headers.contentType = ContentType.json;
  req.write(
    jsonEncode({
      'uploadId': uploadId,
      'fileName': fileName,
      'senderName': _senderName,
      'totalChunks': totalChunks,
      'totalBytes': totalBytes,
      'expectedCrc32': expectedCrc32,
      'parallelStreams': 20,
    }),
  );
  final res = await req.close();
  final body = await utf8.decoder.bind(res).join();
  // A successful commit closes the secure session; a lost-ack retry
  // renegotiates a fresh one (exactly what the native sender does on
  // its next attempt) and must then return the durable receipt.
  if (res.statusCode == HttpStatus.unauthorized && !renegotiated) {
    r.sessions.remove(uploadId);
    return _commit(
      client,
      r,
      uploadId: uploadId,
      fileName: fileName,
      totalChunks: totalChunks,
      totalBytes: totalBytes,
      expectedCrc32: expectedCrc32,
      renegotiated: true,
    );
  }
  return (
    res.statusCode,
    body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(body) as Map<String, dynamic>,
  );
}

Future<(int, Map<String, dynamic>)> _status(
  HttpClient client,
  _Receiver r, {
  required String uploadId,
  required int totalBytes,
  required int totalChunks,
  required int chunkSize,
}) async {
  final uri = Uri.parse('${r.base}/api/turbodrop/upload-status').replace(
    queryParameters: {
      'uploadId': uploadId,
      'totalBytes': '$totalBytes',
      'totalChunks': '$totalChunks',
      'chunkSize': '$chunkSize',
    },
  );
  final key = await _session(client, r, uploadId);
  final req = await client.getUrl(uri);
  req.headers.set('X-Turbo-Secure-Version', '1');
  req.headers.set(
    'X-Turbo-Session-Proof',
    await _proof(
      key,
      'GET',
      '/api/turbodrop/upload-status',
      uploadId,
      '$totalBytes/$totalChunks/$chunkSize',
    ),
  );
  final res = await req.close();
  final body = await utf8.decoder.bind(res).join();
  return (
    res.statusCode,
    body.isEmpty
        ? <String, dynamic>{}
        : jsonDecode(body) as Map<String, dynamic>,
  );
}

List<Uint8List> _chunksOf(Uint8List payload, int chunkSize) {
  final chunks = <Uint8List>[];
  for (var i = 0; i < payload.length; i += chunkSize) {
    chunks.add(
      Uint8List.sublistView(payload, i, min(i + chunkSize, payload.length)),
    );
  }
  return chunks;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // These are real loopback HTTP tests: undo the binding's mock
  // HttpClient (which answers every request with 400).
  HttpOverrides.global = null;

  test('TD-012: lane wording never claims radio channels or >20 lanes', () {
    final sources = <String>[];
    for (final root in ['lib', 'docs']) {
      for (final entity in Directory(root).listSync(recursive: true)) {
        if (entity is File &&
            (entity.path.endsWith('.dart') || entity.path.endsWith('.md')) &&
            !entity.path.endsWith('DEFECT_REGISTER.md')) {
          sources.add(entity.readAsStringSync());
        }
      }
    }
    sources.add(File('README.md').readAsStringSync());
    final all = sources.join('\n');
    for (final forbidden in [
      '24 real parallel lanes',
      '24 مسار',
      'real parallel lanes',
      'مسارات متوازية حقيقية',
      'independent HTTP lanes',
      '16 قناة',
      '8 قنوات',
      '16 parallel streams',
      '8 parallel lanes',
      'قنوات متوازية',
    ]) {
      expect(all, isNot(contains(forbidden)), reason: forbidden);
    }
    // The honest disclaimer must be present in UI-facing copy.
    expect(all, contains('not independent Wi-Fi radio channels'));
    expect(all, contains('ليست قنوات راديو'));
    // Caps stay 20/16/2 application lanes.
    expect(SpeedProfile.hyperTurbo.maxStreams, 20);
    expect(SpeedProfile.turboStandard.maxStreams, 16);
    expect(SpeedProfile.ecoBackground.maxStreams, 2);
  });

  test('TD-014: concurrent duplicate and reordered chunks commit byte-exact, '
      'and concurrent duplicate commits create exactly one file', () async {
    final root = await Directory.systemTemp.createTemp('td014_stress');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final dest = Directory('${root.path}/dest')..createSync();
    final r = await _startReceiver(dest);
    addTearDown(r.engine.dispose);
    final client = HttpClient()..maxConnectionsPerHost = 32;
    addTearDown(() => client.close(force: true));

    const chunkSize = 64 * 1024;
    final payload = Uint8List.fromList(
      List<int>.generate(40 * chunkSize + 12345, (i) => (i * 31 + 7) & 0xFF),
    );
    final chunks = _chunksOf(payload, chunkSize);
    // Every chunk sent twice, in shuffled order, all concurrently.
    final order = <int>[
      for (var i = 0; i < chunks.length; i++) i,
      for (var i = 0; i < chunks.length; i++) i,
    ]..shuffle(Random(20261229));
    final results = await Future.wait([
      for (final i in order)
        _postChunk(
          client,
          r,
          uploadId: 'td014stress',
          index: i,
          totalChunks: chunks.length,
          totalBytes: payload.length,
          fileName: 'stress.bin',
          bytes: chunks[i],
        ),
    ]);
    expect(
      results.every((e) => e.$1 == HttpStatus.ok),
      isTrue,
      reason: '$results',
    );

    // Three concurrent commits of the same upload (lost-ack retries):
    // exactly one assembles, the rest return the durable receipt.
    final commits = await Future.wait([
      for (var i = 0; i < 3; i++)
        _commit(
          client,
          r,
          uploadId: 'td014stress',
          fileName: 'stress.bin',
          totalChunks: chunks.length,
          totalBytes: payload.length,
          expectedCrc32: Crc32.hex(payload),
        ),
    ]);
    expect(
      commits.every((e) => e.$1 == HttpStatus.ok),
      isTrue,
      reason: '$commits',
    );
    expect(
      commits.where((e) => e.$2['alreadyCommitted'] == true),
      hasLength(2),
    );
    expect(commits.map((e) => e.$2['fileName']).toSet(), {'stress.bin'});
    expect(
      await File('${dest.path}/stress.bin').readAsBytes(),
      equals(payload),
    );
    expect(await File('${dest.path}/stress (1).bin').exists(), isFalse);
    // Staging is cleaned after commit; no partial leftovers.
    expect(
      await Directory('${dest.path}/.td_stage_td014stress').exists(),
      isFalse,
    );
  });

  test('TD-015: concurrent same-named uploads from different uploadIds '
      'both survive, neither overwrites the other', () async {
    final root = await Directory.systemTemp.createTemp('td015_names');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final dest = Directory('${root.path}/dest')..createSync();
    final r = await _startReceiver(dest);
    addTearDown(r.engine.dispose);
    final client = HttpClient()..maxConnectionsPerHost = 32;
    addTearDown(() => client.close(force: true));

    const chunkSize = 32 * 1024;
    final payloads = [
      for (var k = 0; k < 3; k++)
        Uint8List.fromList(
          List<int>.generate(
            12 * chunkSize + k,
            (i) => (i * (17 + k) + k * 101) & 0xFF,
          ),
        ),
    ];
    // Interleave all chunks of all three uploads concurrently.
    final sends = <Future<(int, Map<String, dynamic>)>>[];
    for (var k = 0; k < payloads.length; k++) {
      final chunks = _chunksOf(payloads[k], chunkSize);
      for (var i = 0; i < chunks.length; i++) {
        sends.add(
          _postChunk(
            client,
            r,
            uploadId: 'td015upload$k',
            index: i,
            totalChunks: chunks.length,
            totalBytes: payloads[k].length,
            fileName: 'same-name.bin',
            bytes: chunks[i],
          ),
        );
      }
    }
    final sent = await Future.wait(sends);
    expect(sent.every((e) => e.$1 == HttpStatus.ok), isTrue, reason: '$sent');

    final commits = await Future.wait([
      for (var k = 0; k < payloads.length; k++)
        _commit(
          client,
          r,
          uploadId: 'td015upload$k',
          fileName: 'same-name.bin',
          totalChunks: _chunksOf(payloads[k], chunkSize).length,
          totalBytes: payloads[k].length,
          expectedCrc32: Crc32.hex(payloads[k]),
        ),
    ]);
    expect(
      commits.every((e) => e.$1 == HttpStatus.ok),
      isTrue,
      reason: '$commits',
    );
    final savedNames = commits.map((e) => e.$2['fileName'] as String).toSet();
    expect(savedNames, hasLength(3), reason: '$savedNames');
    final landed = <String>{};
    for (final name in savedNames) {
      landed.add(Crc32.hex(await File('${dest.path}/$name').readAsBytes()));
    }
    expect(landed, payloads.map(Crc32.hex).toSet());
  });

  test(
    'TD-013/TD-015: staged chunks survive an engine restart, corrupt '
    'chunk fails commit with staging retained, fixed retry succeeds',
    () async {
      final root = await Directory.systemTemp.createTemp('td013_resume');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final dest = Directory('${root.path}/dest')..createSync();
      final client = HttpClient()..maxConnectionsPerHost = 16;
      addTearDown(() => client.close(force: true));

      const chunkSize = 16 * 1024;
      final payload = Uint8List.fromList(
        List<int>.generate(6 * chunkSize + 999, (i) => (i * 13 + 3) & 0xFF),
      );
      final chunks = _chunksOf(payload, chunkSize);

      // First engine life: upload all but the last chunk, then "die".
      var r = await _startReceiver(dest);
      for (var i = 0; i < chunks.length - 1; i++) {
        final res = await _postChunk(
          client,
          r,
          uploadId: 'td013resume',
          index: i,
          totalChunks: chunks.length,
          totalBytes: payload.length,
          fileName: 'resume.bin',
          bytes: chunks[i],
        );
        expect(res.$1, HttpStatus.ok, reason: '$res');
      }
      await r.engine.dispose();

      // Second engine life on the same destination: status must report the
      // staged chunk checksums so a sender only re-sends what is missing.
      r = await _startReceiver(dest);
      addTearDown(r.engine.dispose);
      final status = await _status(
        client,
        r,
        uploadId: 'td013resume',
        totalBytes: payload.length,
        totalChunks: chunks.length,
        chunkSize: chunkSize,
      );
      expect(status.$1, HttpStatus.ok, reason: '$status');
      final reported = (status.$2['chunks'] as Map<String, dynamic>)
          .cast<String, String>();
      expect(reported.keys.toSet(), {
        for (var i = 0; i < chunks.length - 1; i++) '$i',
      });
      for (var i = 0; i < chunks.length - 1; i++) {
        expect(reported['$i'], Crc32.hex(chunks[i]));
      }

      // Corrupt the last chunk on the wire is rejected by chunk CRC; a
      // same-length wrong chunk with its own CRC stages, then full-file
      // CRC must fail the commit and retain staging for retry.
      final wrong = Uint8List.fromList(
        List<int>.filled(chunks.last.length, 0x5A),
      );
      var res = await _postChunk(
        client,
        r,
        uploadId: 'td013resume',
        index: chunks.length - 1,
        totalChunks: chunks.length,
        totalBytes: payload.length,
        fileName: 'resume.bin',
        bytes: wrong,
      );
      expect(res.$1, HttpStatus.ok, reason: '$res');
      final badCommit = await _commit(
        client,
        r,
        uploadId: 'td013resume',
        fileName: 'resume.bin',
        totalChunks: chunks.length,
        totalBytes: payload.length,
        expectedCrc32: Crc32.hex(payload),
      );
      expect(badCommit.$1, HttpStatus.conflict, reason: '$badCommit');
      expect(await File('${dest.path}/resume.bin').exists(), isFalse);
      expect(
        await Directory('${dest.path}/.td_stage_td013resume').exists(),
        isTrue,
      );

      // Retry with the correct chunk: commit succeeds byte-exact, and a
      // repeated commit returns the receipt instead of a second copy.
      res = await _postChunk(
        client,
        r,
        uploadId: 'td013resume',
        index: chunks.length - 1,
        totalChunks: chunks.length,
        totalBytes: payload.length,
        fileName: 'resume.bin',
        bytes: chunks.last,
      );
      expect(res.$1, HttpStatus.ok, reason: '$res');
      final commit = await _commit(
        client,
        r,
        uploadId: 'td013resume',
        fileName: 'resume.bin',
        totalChunks: chunks.length,
        totalBytes: payload.length,
        expectedCrc32: Crc32.hex(payload),
      );
      expect(commit.$1, HttpStatus.ok, reason: '$commit');
      expect(
        await File('${dest.path}/resume.bin').readAsBytes(),
        equals(payload),
      );
      final again = await _commit(
        client,
        r,
        uploadId: 'td013resume',
        fileName: 'resume.bin',
        totalChunks: chunks.length,
        totalBytes: payload.length,
        expectedCrc32: Crc32.hex(payload),
      );
      expect(again.$1, HttpStatus.ok, reason: '$again');
      expect(again.$2['alreadyCommitted'], isTrue);
      expect(await File('${dest.path}/resume (1).bin').exists(), isFalse);
    },
  );

  test('TD-015: concurrent vault restores of same-named entries claim '
      'distinct files and never overwrite', () async {
    final root = await Directory.systemTemp.createTemp('td015_vault');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final outDir = Directory('${root.path}/out')..createSync();
    final engine = VaultEngine(keyStore: InMemoryVaultMasterKeyStore());
    addTearDown(engine.dispose);
    await engine.initialize(rootDir: '${root.path}/vault', pin: '7319');
    final payload = Uint8List.fromList(
      List<int>.generate(300 * 1024, (i) => (i * 7 + 1) & 0xFF),
    );
    final entry = await engine.importBytes(
      plainBytes: payload,
      fileName: '../../report.bin',
      pin: '7319',
      decoyMode: false,
    );
    final restored = await Future.wait([
      for (var i = 0; i < 3; i++)
        engine.restoreEntryToFolder(
          entry: entry,
          pin: '7319',
          destinationDir: outDir.path,
        ),
    ]);
    expect(restored.every((p) => p != null), isTrue, reason: '$restored');
    expect(restored.toSet(), hasLength(3), reason: '$restored');
    for (final path in restored) {
      expect(File(path!).parent.path, outDir.path);
      expect(await File(path).readAsBytes(), equals(payload));
    }
    // No temp restore leftovers.
    final leftovers = outDir
        .listSync()
        .where((e) => e.path.contains('.tdrestore-'))
        .toList();
    expect(leftovers, isEmpty);
  });
}
