import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/engine/pairing_crypto.dart';
import 'package:turbodrop/engine/resilient_download_manager.dart';
import 'package:turbodrop/engine/small_file_batch.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

Uint8List pseudoRandomBytes(int seed, int length) {
  var state = seed * 2654435761 & 0xFFFFFFFF;
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    state = (state * 1664525 + 1013904223) & 0xFFFFFFFF;
    bytes[i] = (state >> 24) & 0xFF;
  }
  return bytes;
}

Future<String> sha256Hex(List<int> bytes) async {
  final digest = await Sha256().hash(bytes);
  return digest.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

void main() {
  group('small-file batch planner and framing', () {
    test('planner bounds batches by count and by plaintext bytes', () {
      final byCount = planSmallFileBatches(List.filled(5000, 6000));
      expect(byCount.length, 79); // ceil(5000 / 64)
      expect(byCount.every((b) => b.length <= 64), isTrue);

      final byBytes = planSmallFileBatches(List.filled(100, 256 * 1024));
      expect(byBytes.length, 7); // 16 x 256 KiB = 4 MiB per batch
      expect(
        byBytes.every(
          (b) =>
              b.length * 256 * 1024 <= SmallFileBatchLimits.maxBatchPlainBytes,
        ),
        isTrue,
      );
      expect(planSmallFileBatches(const []), isEmpty);
    });

    test('frame round-trips manifest and bodies in order', () {
      final bodies = [
        pseudoRandomBytes(1, 100),
        pseudoRandomBytes(2, 0),
        pseudoRandomBytes(3, 5000),
      ];
      final entries = [
        for (var i = 0; i < bodies.length; i++)
          SmallBatchManifestEntry(
            index: i,
            uploadId: 'tx_test_$i',
            fileName: 'img_$i.jpg',
            sizeBytes: bodies[i].length,
            crc32Hex: Crc32.hex(bodies[i]),
            wireBytes: bodies[i].length,
          ),
      ];
      final manifest = encodeSmallBatchManifest(
        batchId: 'batch_test',
        senderName: 'Tester',
        vaultToVault: false,
        sealed: false,
        entries: entries,
      );
      final decoded = decodeSmallBatchFrame(
        encodeSmallBatchFrame(manifest, bodies),
      );
      expect(decoded.batchId, 'batch_test');
      expect(decoded.entries.length, 3);
      for (var i = 0; i < bodies.length; i++) {
        expect(decoded.bodies[i], equals(bodies[i]));
        expect(decoded.entries[i].crc32Hex, Crc32.hex(bodies[i]));
      }
    });

    test('decoder rejects truncated, oversized and duplicate frames', () {
      final body = pseudoRandomBytes(7, 64);
      SmallBatchManifestEntry entry(String id) => SmallBatchManifestEntry(
        index: 0,
        uploadId: id,
        fileName: 'a.jpg',
        sizeBytes: body.length,
        crc32Hex: Crc32.hex(body),
        wireBytes: body.length,
      );
      final manifest = encodeSmallBatchManifest(
        batchId: 'batch_test',
        senderName: 'Tester',
        vaultToVault: false,
        sealed: false,
        entries: [entry('tx_a')],
      );
      final frame = encodeSmallBatchFrame(manifest, [body]);
      expect(
        () => decodeSmallBatchFrame(
          Uint8List.sublistView(frame, 0, frame.length - 1),
        ),
        throwsFormatException,
      );
      final dupManifest = encodeSmallBatchManifest(
        batchId: 'batch_test',
        senderName: 'Tester',
        vaultToVault: false,
        sealed: false,
        entries: [entry('tx_a'), entry('tx_a')],
      );
      expect(
        () => decodeSmallBatchFrame(
          encodeSmallBatchFrame(dupManifest, [body, body]),
        ),
        throwsFormatException,
      );
    });
  });

  test('T4 simulation: 5000 small photos arrive intact in 82 requests, '
      'then resume resends nothing', () async {
    final tempRoot = await Directory.systemTemp.createTemp('td_batch5000');
    addTearDown(() async {
      if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
    });
    final senderDir = Directory('${tempRoot.path}/sender')..createSync();
    final receiverDir = Directory('${tempRoot.path}/receiver')..createSync();

    const fileCount = 5000;
    final inputs = <SmallFileBatchInput>[];
    final expectedSha = <String, String>{};
    for (var i = 0; i < fileCount; i++) {
      final name = 'img_${i.toString().padLeft(4, '0')}.jpg';
      final size = 1500 + (i * 37) % 7500;
      final bytes = pseudoRandomBytes(i + 1, size);
      await File('${senderDir.path}/$name').writeAsBytes(bytes);
      inputs.add(
        SmallFileBatchInput(
          filePath: '${senderDir.path}/$name',
          fileName: name,
        ),
      );
      expectedSha[name] = await sha256Hex(bytes);
    }

    final receiver = TurboEngine();
    final sender = TurboEngine();
    addTearDown(receiver.dispose);
    addTearDown(sender.dispose);
    final recvStatus = await receiver.startLocalServer(
      deviceName: 'Receiver',
      destinationFolder: receiverDir.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    await receiver.setReceiveMode(true);
    await sender.startLocalServer(
      deviceName: 'Sender',
      destinationFolder: senderDir.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    final peer = await sender.probePeerByIp(
      '127.0.0.1',
      port: recvStatus.port,
      sessionToken: recvStatus.sessionToken,
    );
    expect(peer, isNotNull);

    final stopwatch = Stopwatch()..start();
    final result = await sender.sendSmallFilesBatchToPeer(
      peer: peer!,
      files: inputs,
      senderName: 'Sender',
      speedProfile: SpeedProfile.hyperTurbo,
    );
    stopwatch.stop();
    // ignore: avoid_print
    print(
      'T4 5000-file batch: ${result.requestsUsed} requests, '
      '${result.batchesUsed} batches, ${stopwatch.elapsedMilliseconds} ms',
    );

    expect(
      result.allSucceeded,
      isTrue,
      reason: result.results
          .where((r) => !r.success)
          .take(5)
          .map((r) => '${r.input.fileName}: ${r.errorMessage}')
          .join('; '),
    );
    expect(result.successCount, fileCount);
    expect(result.batchesUsed, 79);
    // 1 secure-session + 1 batch-status + 79 batch-upload + 1 close.
    expect(result.requestsUsed, 82);
    // Legacy per-file sequence would have been ~4 x 5000 = 20000.
    expect(result.requestsUsed, lessThan(fileCount ~/ 50));

    final counts = receiver.debugRequestCounts;
    expect(counts['/api/turbodrop/batch-upload'], 79);
    expect(counts['/api/turbodrop/batch-status'], 1);
    expect(counts['/api/turbodrop/secure-session'], 1);
    expect(counts['/api/turbodrop/upload-chunk'] ?? 0, 0);
    expect(counts['/api/turbodrop/commit-upload'] ?? 0, 0);
    expect(counts['/api/turbodrop/upload-status'] ?? 0, 0);

    // Every file landed byte-identical (SHA-256) and CRC-verified.
    for (var i = 0; i < fileCount; i++) {
      final name = inputs[i].fileName;
      final landed = File('${receiverDir.path}/$name');
      expect(await landed.exists(), isTrue, reason: name);
      expect(
        await sha256Hex(await landed.readAsBytes()),
        expectedSha[name],
        reason: name,
      );
      expect(result.results[i].crc32Hex, Crc32.hex(await landed.readAsBytes()));
    }

    // Resume: the same set again must resend no bodies at all.
    final resumed = await sender.sendSmallFilesBatchToPeer(
      peer: peer,
      files: inputs,
      senderName: 'Sender',
      speedProfile: SpeedProfile.hyperTurbo,
    );
    expect(resumed.allSucceeded, isTrue);
    expect(resumed.resumedCount, fileCount);
    expect(resumed.batchesUsed, 0);
    // session + status + close only.
    expect(resumed.requestsUsed, 3);
    expect(receiver.debugRequestCounts['/api/turbodrop/batch-upload'], 79);
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('browser sealed batch (TD-001): X25519/AES-GCM bodies commit, '
      'per-file CRC failure does not fail mates, staged chunk commits '
      'body-less, plaintext/unauthenticated batch is rejected fail-closed', () async {
    final tempRoot = await Directory.systemTemp.createTemp('td_batch_web');
    addTearDown(() async {
      if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
    });
    final receiverDir = Directory('${tempRoot.path}/receiver')..createSync();
    final receiver = TurboEngine();
    addTearDown(receiver.dispose);
    final status = await receiver.startLocalServer(
      deviceName: 'Receiver',
      destinationFolder: receiverDir.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    await receiver.setReceiveMode(true);
    final base = 'http://127.0.0.1:${status.port}';
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    final goodA = pseudoRandomBytes(11, 3000);
    final badB = pseudoRandomBytes(12, 3000);
    final stagedC = pseudoRandomBytes(13, 2000);
    // Simulate an interrupted legacy browser upload of C: its single
    // chunk is staged but never committed.
    final stageDir = Directory('${receiverDir.path}/.td_stage_ios_test_2')
      ..createSync(recursive: true);
    await File('${stageDir.path}/chunk_000000.part').writeAsBytes(stagedC);

    List<SmallBatchManifestEntry> entries({required bool sealed}) => [
      SmallBatchManifestEntry(
        index: 0,
        uploadId: 'ios_test_0',
        fileName: 'good_a.jpg',
        sizeBytes: goodA.length,
        crc32Hex: Crc32.hex(goodA),
        wireBytes:
            goodA.length +
            (sealed ? SmallFileBatchLimits.sealedOverheadBytes : 0),
      ),
      SmallBatchManifestEntry(
        index: 1,
        uploadId: 'ios_test_1',
        fileName: 'bad_b.jpg',
        sizeBytes: badB.length,
        crc32Hex: 'DEADBEEF',
        wireBytes:
            badB.length +
            (sealed ? SmallFileBatchLimits.sealedOverheadBytes : 0),
      ),
      SmallBatchManifestEntry(
        index: 2,
        uploadId: 'ios_test_2',
        fileName: 'staged_c.jpg',
        sizeBytes: stagedC.length,
        crc32Hex: Crc32.hex(stagedC),
        wireBytes: 0,
        staged: true,
      ),
    ];

    Future<({int status, String body})> post(
      String path,
      List<int> body, {
      Map<String, String> headers = const {},
    }) async {
      final req = await client.postUrl(Uri.parse('$base$path'));
      headers.forEach(req.headers.set);
      req.headers.contentLength = body.length;
      req.add(body);
      final res = await req.close();
      return (
        status: res.statusCode,
        body: await utf8.decoder.bind(res).join(),
      );
    }

    // Plaintext batch, unauthenticated: rejected, nothing stored.
    final plainManifest = encodeSmallBatchManifest(
      batchId: 'iosbatch_plain',
      senderName: 'iPhone',
      vaultToVault: false,
      sealed: false,
      entries: entries(sealed: false),
    );
    final plainFrame = encodeSmallBatchFrame(plainManifest, [
      goodA,
      badB,
      const [],
    ]);
    var res = await post('/api/turbodrop/batch-upload', plainFrame);
    expect(res.status, HttpStatus.unauthorized);
    expect(await File('${receiverDir.path}/good_a.jpg').exists(), isFalse);

    // Plaintext batch with a valid token (cookie-equivalent): still
    // fail-closed 426 — no downgrade path exists for any client.
    res = await post(
      '/api/turbodrop/batch-upload',
      plainFrame,
      headers: {'X-Turbo-Token': status.sessionToken},
    );
    expect(res.status, HttpStatus.upgradeRequired, reason: res.body);
    expect(await File('${receiverDir.path}/good_a.jpg').exists(), isFalse);

    // Plaintext batch-status with a valid token: also 426.
    res = await post(
      '/api/turbodrop/batch-status',
      utf8.encode(jsonEncode({'files': const []})),
      headers: {
        'X-Turbo-Token': status.sessionToken,
        HttpHeaders.contentTypeHeader: 'application/json',
      },
    );
    expect(res.status, HttpStatus.upgradeRequired, reason: res.body);

    // Portal handshake exactly as the Safari JS does it: ticket ->
    // cookie + embedded portal secret -> web-secure-session (v2).
    final portalReq = await client.getUrl(
      Uri.parse('$base/ios?ticket=${status.pairingTicket}'),
    );
    final portalRes = await portalReq.close();
    final html = await utf8.decoder.bind(portalRes).join();
    expect(portalRes.statusCode, HttpStatus.ok);
    final cookie = (portalRes.headers.value('set-cookie') ?? '')
        .split(';')
        .first;
    final secretMatch = RegExp(
      r"TD_WEB_SECRET\s*=\s*TD\.b64urlDecode\('([A-Za-z0-9_-]+={0,2})'\)",
    ).firstMatch(html);
    expect(secretMatch, isNotNull);
    final webSecret = base64Url.decode(secretMatch!.group(1)!);
    // The shipped portal must seal batches, never send them plaintext.
    expect(html, contains('sealed:true'));
    expect(html, isNot(contains('sealed:false')));

    const batchId = 'iosbatch_test';
    final ephemeral = await TurboDropPairingCrypto.createEphemeralKey();
    final clientNonce = List<int>.generate(32, (i) => (i * 17 + 3) & 0xFF);
    final publicKeyB64 = base64Url.encode(ephemeral.publicKey);
    final clientNonceB64 = base64Url.encode(clientNonce);
    final proof = await TurboDropPairingCrypto.createTranscriptProof(
      secretKey: SecretKey(webSecret),
      transcript:
          'TurboDrop/v2/web-handshake/client/$batchId/$publicKeyB64/$clientNonceB64',
    );
    res = await post(
      '/api/turbodrop/web-secure-session',
      utf8.encode(
        jsonEncode({
          'transferId': batchId,
          'publicKey': publicKeyB64,
          'clientNonce': clientNonceB64,
          'proof': proof,
        }),
      ),
      headers: {
        HttpHeaders.cookieHeader: cookie,
        HttpHeaders.contentTypeHeader: 'application/json',
      },
    );
    expect(res.status, HttpStatus.ok, reason: res.body);
    final handshake = jsonDecode(res.body) as Map<String, dynamic>;
    final sessionKey = await ephemeral.derivePeerSessionKey(
      remotePublicKey: base64Url.decode(handshake['publicKey'] as String),
      salt: base64Url.decode(handshake['salt'] as String),
      sessionContext: batchId,
    );

    Future<Map<String, String>> secureHeaders(
      String path,
      String shaHex,
    ) async => {
      'X-Turbo-Secure-Version': '1',
      'X-Turbo-Upload-Id': batchId,
      'X-Turbo-Batch-Sha256': shaHex,
      'X-Turbo-Session-Proof':
          await TurboDropPairingCrypto.createTranscriptProof(
            secretKey: sessionKey,
            transcript: 'TurboDrop/v1/request/POST/$path/$batchId/$shaHex',
          ),
    };

    Future<List<int>> seal(List<int> plain, String uploadId, int index) async {
      final chunk = await TurboDropPairingCrypto.encryptChunk(
        sessionKey: sessionKey,
        plaintext: plain,
        transferId: uploadId,
        chunkIndex: index,
      );
      return [...chunk.nonce, ...chunk.mac, ...chunk.cipherText];
    }

    final sealedManifest = encodeSmallBatchManifest(
      batchId: batchId,
      senderName: 'iPhone',
      vaultToVault: false,
      sealed: true,
      entries: entries(sealed: true),
    );
    final sealedFrame = encodeSmallBatchFrame(sealedManifest, [
      await seal(goodA, 'ios_test_0', 0),
      await seal(badB, 'ios_test_1', 1),
      const [],
    ]);
    res = await post(
      '/api/turbodrop/batch-upload',
      sealedFrame,
      headers: {
        HttpHeaders.cookieHeader: cookie,
        ...await secureHeaders(
          '/api/turbodrop/batch-upload',
          await sha256Hex(sealedManifest),
        ),
      },
    );
    expect(res.status, HttpStatus.ok, reason: res.body);
    final decoded = jsonDecode(res.body) as Map<String, dynamic>;
    final results = (decoded['results'] as List).cast<Map<String, dynamic>>();
    expect(results.map((r) => r['ok']).toList(), [true, false, true]);
    expect(
      await File('${receiverDir.path}/good_a.jpg').readAsBytes(),
      equals(goodA),
    );
    expect(await File('${receiverDir.path}/bad_b.jpg').exists(), isFalse);
    expect(
      await File('${receiverDir.path}/staged_c.jpg').readAsBytes(),
      equals(stagedC),
    );

    // Sealed batch-status now reports A and C committed, B missing.
    final statusBody = utf8.encode(
      jsonEncode({
        'batchId': batchId,
        'files': [
          {
            'id': 'ios_test_0',
            'name': 'good_a.jpg',
            'size': goodA.length,
            'crc': Crc32.hex(goodA),
          },
          {
            'id': 'ios_test_1',
            'name': 'bad_b.jpg',
            'size': badB.length,
            'crc': Crc32.hex(badB),
          },
          {
            'id': 'ios_test_2',
            'name': 'staged_c.jpg',
            'size': stagedC.length,
            'crc': Crc32.hex(stagedC),
          },
        ],
      }),
    );
    res = await post(
      '/api/turbodrop/batch-status',
      statusBody,
      headers: {
        HttpHeaders.cookieHeader: cookie,
        HttpHeaders.contentTypeHeader: 'application/json',
        ...await secureHeaders(
          '/api/turbodrop/batch-status',
          await sha256Hex(statusBody),
        ),
      },
    );
    expect(res.status, HttpStatus.ok, reason: res.body);
    final statusJson = jsonDecode(res.body) as Map<String, dynamic>;
    expect(statusJson['committed'], containsAll(['ios_test_0', 'ios_test_2']));
    expect(statusJson['committed'], isNot(contains('ios_test_1')));
  });
}
