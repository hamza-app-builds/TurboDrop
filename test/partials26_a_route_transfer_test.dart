import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/engine/pairing_crypto.dart';
import 'package:turbodrop/engine/resilient_download_manager.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

Future<(int, String, HttpHeaders)> _request(
  HttpClient client,
  String method,
  String url, {
  Map<String, String> headers = const {},
  List<int>? body,
}) async {
  final req = await client.openUrl(method, Uri.parse(url));
  headers.forEach(req.headers.set);
  if (body != null) {
    req.headers.contentLength = body.length;
    req.add(body);
  }
  final res = await req.close();
  final text = await utf8.decoder.bind(res).join();
  return (res.statusCode, text, res.headers);
}

void main() {
  test(
    'TD-008 route matrix rejects unauthorized and wrong-method requests',
    () async {
      final root = await Directory.systemTemp.createTemp('td_route_matrix_');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final engine = TurboEngine();
      addTearDown(engine.dispose);
      final status = await engine.startLocalServer(
        deviceName: 'Route Matrix',
        destinationFolder: root.path,
        speedProfile: SpeedProfile.turboStandard,
        preferredPort: 0,
      );
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final base = 'http://127.0.0.1:${status.port}';
      final token = {'X-Turbo-Token': status.sessionToken};

      // Unauthenticated discovery is GET/HEAD only and leaks no secret.
      var (code, body, _) = await _request(client, 'GET', '$base/api/turbodrop/info');
      expect(code, HttpStatus.ok);
      expect(body, isNot(contains(status.sessionToken)));
      expect(body, isNot(contains(root.path)));
      (code, _, _) = await _request(client, 'POST', '$base/api/turbodrop/info');
      expect(code, HttpStatus.methodNotAllowed);
      (code, _, _) = await _request(client, 'DELETE', '$base/api/localsend/v2/info');
      expect(code, HttpStatus.methodNotAllowed);
      (code, _, _) = await _request(client, 'GET', '$base/api/turbodrop/pairing/redeem');
      expect(code, HttpStatus.methodNotAllowed);

      // Every protected route refuses anonymous callers, including
      // unknown paths (no route-existence oracle before auth).
      final protectedRoutes = <(String, String)>[
        ('GET', '/api/turbodrop/auth'),
        ('GET', '/api/turbodrop/files'),
        ('GET', '/api/turbodrop/download?name=x.txt'),
        ('POST', '/api/turbodrop/download-ticket'),
        ('POST', '/api/turbodrop/session-start'),
        ('GET', '/api/turbodrop/upload-status?uploadId=x&totalBytes=1&totalChunks=1&chunkSize=1'),
        ('POST', '/api/turbodrop/upload-chunk'),
        ('POST', '/api/turbodrop/commit-upload'),
        ('POST', '/api/turbodrop/secure-session-close'),
        ('GET', '/ios'),
        ('GET', '/'),
        ('GET', '/no-such-route'),
        ('DELETE', '/api/turbodrop/files'),
      ];
      for (final (method, path) in protectedRoutes) {
        final (routeCode, _, _) = await _request(client, method, '$base$path');
        expect(routeCode, HttpStatus.unauthorized, reason: '$method $path');
      }

      // Query-string tokens never authorize; wrong methods with a valid
      // token reach no handler.
      (code, _, _) = await _request(
        client,
        'GET',
        '$base/api/turbodrop/files?token=${status.sessionToken}',
      );
      expect(code, HttpStatus.unauthorized);
      for (final (method, path) in <(String, String)>[
        ('DELETE', '/api/turbodrop/files'),
        ('GET', '/api/turbodrop/upload-chunk'),
        ('POST', '/api/turbodrop/files'),
        ('PUT', '/api/turbodrop/commit-upload'),
      ]) {
        final (routeCode, _, _) =
            await _request(client, method, '$base$path', headers: token);
        expect(routeCode, HttpStatus.notFound, reason: '$method $path');
      }

      // CORS: foreign origins get no grant and no preflight; the exact
      // loopback origin does. Foreign-Origin writes are refused even
      // with a valid token (CSRF defense in depth).
      var headers = (await _request(
        client,
        'OPTIONS',
        '$base/api/turbodrop/files',
        headers: {'Origin': 'http://evil.example'},
      ));
      expect(headers.$1, HttpStatus.forbidden);
      expect(headers.$3.value('access-control-allow-origin'), isNull);
      headers = await _request(
        client,
        'OPTIONS',
        '$base/api/turbodrop/files',
        headers: {'Origin': 'http://127.0.0.1:${status.port}'},
      );
      expect(headers.$1, HttpStatus.noContent);
      expect(
        headers.$3.value('access-control-allow-origin'),
        'http://127.0.0.1:${status.port}',
      );
      (code, _, _) = await _request(
        client,
        'POST',
        '$base/api/turbodrop/session-start',
        headers: {...token, 'Origin': 'http://evil.example'},
        body: utf8.encode('{"sessionId":"csrf","files":[]}'),
      );
      expect(code, HttpStatus.forbidden);

      // Bounded JSON control bodies. The download-ticket route was
      // removed with the encrypted browser path, so it is simply absent.
      (code, _, _) = await _request(
        client,
        'POST',
        '$base/api/turbodrop/download-ticket',
        headers: token,
        body: utf8.encode('{"name":"${'x' * 5000}"}'),
      );
      expect(code, HttpStatus.notFound);
      // Token-only plaintext commit is refused fail-closed (426) before
      // any body parsing; sealed commits carry session proofs.
      (code, _, _) = await _request(
        client,
        'POST',
        '$base/api/turbodrop/commit-upload',
        headers: token,
        body: utf8.encode('not json'),
      );
      expect(code, HttpStatus.upgradeRequired);

      // HEAD must not consume the one-use portal ticket; GET does, and
      // the issued cookie then authorizes the portal API. POSTing the
      // portal itself is refused.
      final portalStatus = await engine.startLocalServer(
        deviceName: 'Route Matrix',
        destinationFolder: root.path,
        speedProfile: SpeedProfile.turboStandard,
        preferredPort: status.port,
      );
      (code, _, _) = await _request(
        client,
        'HEAD',
        '$base/ios?ticket=${portalStatus.pairingTicket}',
      );
      expect(code, HttpStatus.unauthorized);
      final portal = await _request(
        client,
        'GET',
        '$base/ios?ticket=${portalStatus.pairingTicket}',
      );
      expect(portal.$1, HttpStatus.ok);
      final cookie = (portal.$3.value('set-cookie') ?? '').split(';').first;
      expect(cookie, startsWith('td_session='));
      (code, _, _) = await _request(
        client,
        'POST',
        '$base/ios',
        headers: {'Cookie': cookie},
      );
      expect(code, HttpStatus.methodNotAllowed);
    },
  );

  test('TD-008 log audit: engine sources contain no print/log of secrets',
      () {
    for (final path in [
      'lib/engine/turbo_engine_io.dart',
      'lib/engine/vault_engine_io.dart',
      'lib/engine/archive_manager_io.dart',
    ]) {
      final source = File(path).readAsStringSync();
      expect(source, isNot(contains('debugPrint(')), reason: path);
      expect(
        RegExp(r'(?<![A-Za-z])print\(').hasMatch(source),
        isFalse,
        reason: path,
      );
      expect(source, isNot(contains("'error': e.toString()")), reason: path);
    }
  });

  group('TD-014/015 chunk accounting, duplicate names and receipt rollback',
      () {
    late Directory root;
    late TurboEngine engine;
    late WebDropStatus status;
    late HttpClient client;
    late String base;
    late Map<String, Future<SecretKey>> sessions;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('td_chunk_stress_');
      engine = TurboEngine();
      status = await engine.startLocalServer(
        deviceName: 'Chunk Stress',
        destinationFolder: root.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );
      client = HttpClient()..maxConnectionsPerHost = 32;
      base = 'http://127.0.0.1:${status.port}';
      sessions = {};
    });

    tearDown(() async {
      client.close(force: true);
      await engine.dispose();
      if (await root.exists()) await root.delete(recursive: true);
    });

    // TD-001 fail-closed: payload routes accept only a sealed session
    // (X25519 handshake authenticated by the session token, AES-GCM
    // chunks, per-request transcript proof), exactly like the native
    // sender in real_p2p_transfer_test.dart. One handshake per uploadId,
    // cached as a Future so concurrent chunks share the same session key
    // instead of renegotiating under each other.
    Future<SecretKey> openSession(String uploadId) async {
      final ephemeral = await TurboDropPairingCrypto.createEphemeralKey();
      final rng = Random.secure();
      final clientNonce = List<int>.generate(32, (_) => rng.nextInt(256));
      final clientPublicKeyB64 = base64Url.encode(ephemeral.publicKey);
      final clientNonceB64 = base64Url.encode(clientNonce);
      final clientProof = await TurboDropPairingCrypto.createTranscriptProof(
        secretKey: SecretKey(utf8.encode(status.sessionToken)),
        transcript:
            'TurboDrop/v1/handshake/client/$uploadId/$clientPublicKeyB64/$clientNonceB64',
      );
      final (code, body, _) = await _request(
        client,
        'POST',
        '$base/api/turbodrop/secure-session',
        headers: {'Content-Type': 'application/json'},
        body: utf8.encode(jsonEncode({
          'uploadId': uploadId,
          'publicKey': clientPublicKeyB64,
          'clientNonce': clientNonceB64,
          'proof': clientProof,
        })),
      );
      expect(code, HttpStatus.ok, reason: 'secure-session for $uploadId');
      final handshake = jsonDecode(body) as Map<String, dynamic>;
      final serverPublicKeyB64 = handshake['publicKey'] as String;
      final saltB64 = handshake['salt'] as String;
      expect(
        handshake['serverProof'],
        await TurboDropPairingCrypto.createTranscriptProof(
          secretKey: SecretKey(utf8.encode(status.sessionToken)),
          transcript:
              'TurboDrop/v1/handshake/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64',
        ),
      );
      return ephemeral.derivePeerSessionKey(
        remotePublicKey: base64Url.decode(serverPublicKeyB64),
        salt: base64Url.decode(saltB64),
        sessionContext: uploadId,
      );
    }

    Future<SecretKey> sessionFor(String uploadId) =>
        sessions.putIfAbsent(uploadId, () => openSession(uploadId));

    Future<String> sessionProof(
      SecretKey sessionKey,
      String path,
      String uploadId,
      String detail,
    ) => TurboDropPairingCrypto.createTranscriptProof(
      secretKey: sessionKey,
      transcript: 'TurboDrop/v1/request/POST/$path/$uploadId/$detail',
    );

    Future<int> postChunk({
      required String uploadId,
      required int index,
      required List<int> bytes,
      required int totalChunks,
      required int totalBytes,
      required int chunkSize,
      String fileName = 'stress.bin',
    }) async {
      final sessionKey = await sessionFor(uploadId);
      final crc = Crc32.hex(bytes);
      final encrypted = await TurboDropPairingCrypto.encryptChunk(
        sessionKey: sessionKey,
        plaintext: bytes,
        transferId: uploadId,
        chunkIndex: index,
      );
      final wire = <int>[
        ...encrypted.nonce,
        ...encrypted.mac,
        ...encrypted.cipherText,
      ];
      final detail = [
        '$index',
        '$totalChunks',
        '$totalBytes',
        Uri.encodeComponent(fileName),
        Uri.encodeComponent('Stress'),
        '8',
        crc,
      ].join('|');
      final (code, _, _) = await _request(
        client,
        'POST',
        '$base/api/turbodrop/upload-chunk',
        headers: {
          'X-Turbo-Secure-Version': '1',
          'X-Turbo-Session-Proof': await sessionProof(
            sessionKey,
            '/api/turbodrop/upload-chunk',
            uploadId,
            detail,
          ),
          'X-Turbo-Upload-Id': uploadId,
          'X-Turbo-Chunk-Index': '$index',
          'X-Turbo-Total-Chunks': '$totalChunks',
          'X-Turbo-Total-Bytes': '$totalBytes',
          'X-Turbo-Chunk-Size': '$chunkSize',
          'X-Turbo-Parallel-Streams': '8',
          'X-Turbo-File-Name': Uri.encodeComponent(fileName),
          'X-Turbo-Sender-Name': Uri.encodeComponent('Stress'),
          'X-Chunk-CRC32': crc,
        },
        body: wire,
      );
      return code;
    }

    Future<(int, Map<String, dynamic>)> commit({
      required String uploadId,
      required String fileName,
      required int totalChunks,
      required int totalBytes,
      required List<int> payload,
    }) async {
      final sessionKey = await sessionFor(uploadId);
      final expectedCrc32 = Crc32.hex(payload);
      final commitContext = [
        Uri.encodeComponent(fileName),
        Uri.encodeComponent('Stress'),
        '$totalChunks',
        '$totalBytes',
        expectedCrc32,
        '8',
        '0',
      ].join('|');
      final (code, body, _) = await _request(
        client,
        'POST',
        '$base/api/turbodrop/commit-upload',
        headers: {
          'X-Turbo-Secure-Version': '1',
          'X-Turbo-Upload-Id': uploadId,
          'X-Turbo-Commit-Context': commitContext,
          'X-Turbo-Session-Proof': await sessionProof(
            sessionKey,
            '/api/turbodrop/commit-upload',
            uploadId,
            commitContext,
          ),
          'Content-Type': 'application/json',
        },
        body: utf8.encode(jsonEncode({
          'uploadId': uploadId,
          'fileName': fileName,
          'senderName': 'Stress',
          'totalChunks': totalChunks,
          'totalBytes': totalBytes,
          'expectedCrc32': expectedCrc32,
          'parallelStreams': 8,
        })),
      );
      return (code, jsonDecode(body) as Map<String, dynamic>);
    }

    test('duplicate and reordered concurrent chunks never double-count',
        () async {
      const chunkSize = 1000;
      const totalChunks = 8;
      final payload = List<int>.generate(
        chunkSize * totalChunks,
        (i) => (i * 31 + 7) & 0xFF,
      );
      final progress = <RealTransferProgress>[];
      final subscription = engine.onIncomingProgress.listen(progress.add);
      addTearDown(subscription.cancel);

      final order = [5, 2, 7, 0, 3, 6, 1, 4];
      final requests = <Future<int>>[];
      for (final index in order) {
        final slice =
            payload.sublist(index * chunkSize, (index + 1) * chunkSize);
        // Every chunk is sent twice, concurrently and out of order.
        requests.add(postChunk(
          uploadId: 'stress_dup',
          index: index,
          bytes: slice,
          totalChunks: totalChunks,
          totalBytes: payload.length,
          chunkSize: chunkSize,
        ));
        requests.add(postChunk(
          uploadId: 'stress_dup',
          index: index,
          bytes: slice,
          totalChunks: totalChunks,
          totalBytes: payload.length,
          chunkSize: chunkSize,
        ));
      }
      expect(await Future.wait(requests), everyElement(HttpStatus.ok));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final chunkProgress = progress
          .where((e) => e.transferId == 'stress_dup' && !e.completed)
          .toList();
      expect(chunkProgress, isNotEmpty);
      expect(
        chunkProgress.map((e) => e.transferredBytes),
        everyElement(lessThanOrEqualTo(payload.length)),
      );
      expect(
        chunkProgress.map((e) => e.transferredBytes).reduce(
              (a, b) => a > b ? a : b,
            ),
        payload.length,
      );

      // Concurrent duplicate commits produce exactly one file; the loser
      // observes the durable receipt instead of writing a second copy.
      final commits = await Future.wait([
        commit(
          uploadId: 'stress_dup',
          fileName: 'stress.bin',
          totalChunks: totalChunks,
          totalBytes: payload.length,
          payload: payload,
        ),
        commit(
          uploadId: 'stress_dup',
          fileName: 'stress.bin',
          totalChunks: totalChunks,
          totalBytes: payload.length,
          payload: payload,
        ),
      ]);
      expect(commits.map((c) => c.$1), everyElement(HttpStatus.ok));
      expect(await File('${root.path}/stress.bin').readAsBytes(), payload);
      expect(await File('${root.path}/stress (1).bin').exists(), isFalse);
    });

    test('accounting rebuilds from staged chunks after a restart', () async {
      const chunkSize = 1000;
      final payload =
          List<int>.generate(3000, (i) => (i * 17 + 3) & 0xFF);
      // Simulate chunks staged by a previous receiver process.
      final stage = Directory('${root.path}/.td_stage_restart_test')
        ..createSync(recursive: true);
      await File('${stage.path}/chunk_000000.part')
          .writeAsBytes(payload.sublist(0, chunkSize));
      await File('${stage.path}/chunk_000002.part')
          .writeAsBytes(payload.sublist(2 * chunkSize));

      final progress = <RealTransferProgress>[];
      final subscription = engine.onIncomingProgress.listen(progress.add);
      addTearDown(subscription.cancel);

      // A duplicate of an already-staged chunk replaces, never adds.
      expect(
        await postChunk(
          uploadId: 'restart_test',
          index: 0,
          bytes: payload.sublist(0, chunkSize),
          totalChunks: 3,
          totalBytes: payload.length,
          chunkSize: chunkSize,
          fileName: 'restart.bin',
        ),
        HttpStatus.ok,
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(progress.last.transferredBytes, 2000);

      expect(
        await postChunk(
          uploadId: 'restart_test',
          index: 1,
          bytes: payload.sublist(chunkSize, 2 * chunkSize),
          totalChunks: 3,
          totalBytes: payload.length,
          chunkSize: chunkSize,
          fileName: 'restart.bin',
        ),
        HttpStatus.ok,
      );
      final (code, _) = await commit(
        uploadId: 'restart_test',
        fileName: 'restart.bin',
        totalChunks: 3,
        totalBytes: payload.length,
        payload: payload,
      );
      expect(code, HttpStatus.ok);
      expect(await File('${root.path}/restart.bin').readAsBytes(), payload);
    });

    test('concurrent same-name commits keep both payloads', () async {
      final payloadA = List<int>.filled(500, 0x41);
      final payloadB = List<int>.filled(700, 0x42);
      expect(
        await postChunk(
          uploadId: 'name_a',
          index: 0,
          bytes: payloadA,
          totalChunks: 1,
          totalBytes: payloadA.length,
          chunkSize: 1000,
          fileName: 'same.txt',
        ),
        HttpStatus.ok,
      );
      expect(
        await postChunk(
          uploadId: 'name_b',
          index: 0,
          bytes: payloadB,
          totalChunks: 1,
          totalBytes: payloadB.length,
          chunkSize: 1000,
          fileName: 'same.txt',
        ),
        HttpStatus.ok,
      );
      final commits = await Future.wait([
        commit(
          uploadId: 'name_a',
          fileName: 'same.txt',
          totalChunks: 1,
          totalBytes: payloadA.length,
          payload: payloadA,
        ),
        commit(
          uploadId: 'name_b',
          fileName: 'same.txt',
          totalChunks: 1,
          totalBytes: payloadB.length,
          payload: payloadB,
        ),
      ]);
      expect(commits.map((c) => c.$1), everyElement(HttpStatus.ok));
      final contents = <String>{
        await File('${root.path}/same.txt').readAsString(),
        await File('${root.path}/same (1).txt').readAsString(),
      };
      expect(contents, {
        String.fromCharCodes(payloadA),
        String.fromCharCodes(payloadB),
      });
    });

    test('receipt write failure rolls back payload and retry succeeds',
        () async {
      final payload = List<int>.generate(600, (i) => i & 0xFF);
      expect(
        await postChunk(
          uploadId: 'receipt_test',
          index: 0,
          bytes: payload,
          totalChunks: 1,
          totalBytes: payload.length,
          chunkSize: 1000,
          fileName: 'receipt.bin',
        ),
        HttpStatus.ok,
      );
      // Block receipt persistence: .td_receipts exists as a plain file.
      final blocker = File('${root.path}/.td_receipts')
        ..writeAsStringSync('blocked');
      final (failedCode, _) = await commit(
        uploadId: 'receipt_test',
        fileName: 'receipt.bin',
        totalChunks: 1,
        totalBytes: payload.length,
        payload: payload,
      );
      expect(failedCode, HttpStatus.internalServerError);
      expect(await File('${root.path}/receipt.bin').exists(), isFalse);
      expect(
        await Directory('${root.path}/.td_stage_receipt_test').exists(),
        isTrue,
      );

      await blocker.delete();
      final (retryCode, _) = await commit(
        uploadId: 'receipt_test',
        fileName: 'receipt.bin',
        totalChunks: 1,
        totalBytes: payload.length,
        payload: payload,
      );
      expect(retryCode, HttpStatus.ok);
      expect(await File('${root.path}/receipt.bin').readAsBytes(), payload);
    });

    test('zero-byte file chunks and commits successfully', () async {
      expect(
        await postChunk(
          uploadId: 'empty_test',
          index: 0,
          bytes: const [],
          totalChunks: 1,
          totalBytes: 0,
          chunkSize: 1000,
          fileName: 'empty.bin',
        ),
        HttpStatus.ok,
      );
      final (code, _) = await commit(
        uploadId: 'empty_test',
        fileName: 'empty.bin',
        totalChunks: 1,
        totalBytes: 0,
        payload: const [],
      );
      expect(code, HttpStatus.ok);
      expect(await File('${root.path}/empty.bin').length(), 0);
    });

    test('invalid chunks do not exhaust the active-upload budget', () async {
      // Three distinct uploads send a wrong-length chunk; none may hold
      // one of the three active slots afterwards.
      for (var i = 0; i < 3; i++) {
        expect(
          await postChunk(
            uploadId: 'bad_$i',
            index: 0,
            bytes: List<int>.filled(999, 1),
            totalChunks: 2,
            totalBytes: 2000,
            chunkSize: 1000,
          ),
          HttpStatus.badRequest,
        );
      }
      final payload = List<int>.filled(400, 9);
      expect(
        await postChunk(
          uploadId: 'good_after_bad',
          index: 0,
          bytes: payload,
          totalChunks: 1,
          totalBytes: payload.length,
          chunkSize: 1000,
          fileName: 'good.bin',
        ),
        HttpStatus.ok,
      );
    });
  });
}
