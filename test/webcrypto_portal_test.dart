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

/// TD-001 browser/iPhone path: simulates exactly what the portal JS does
/// (X25519 + HKDF-SHA256 + AES-256-GCM per chunk with AAD, HMAC proofs,
/// fail closed). The JS primitives themselves are cross-checked against
/// OpenSSL/RFC 7748 vectors outside Dart; this test pins the wire protocol
/// and the server's refusal of every plaintext/downgrade variant.
void main() {
  test('Safari portal upload/download are encrypted and plaintext is rejected', () async {
    final tempRoot = await Directory.systemTemp.createTemp('td_webcrypto');
    addTearDown(() async {
      if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
    });
    final destDir = Directory('${tempRoot.path}/dest')..createSync();
    final sharedDir = Directory('${tempRoot.path}/shared')..createSync();
    final sharedPayload = Uint8List.fromList(
      List<int>.generate(150000, (i) => (i * 31 + 7) & 0xFF),
    );
    final sharedFile = File('${sharedDir.path}/shared.bin');
    await sharedFile.writeAsBytes(sharedPayload, flush: true);

    final engine = TurboEngine();
    addTearDown(engine.dispose);
    final status = await engine.startLocalServer(
      deviceName: 'WebCrypto Host',
      destinationFolder: destDir.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    await engine.setSharedSendQueue([sharedFile.path]);
    final base = 'http://127.0.0.1:${status.port}';
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final rng = Random.secure();

    Future<({int status, String body, HttpHeaders headers})> send(
      String method,
      String url, {
      Map<String, String> headers = const {},
      Object? body,
    }) async {
      final req = await client.openUrl(method, Uri.parse(url));
      headers.forEach(req.headers.set);
      if (body is String) {
        req.headers.contentType = ContentType.json;
        req.write(body);
      } else if (body is List<int>) {
        req.contentLength = body.length;
        req.add(body);
      }
      final res = await req.close();
      final bytes = await res.fold<List<int>>(
        <int>[],
        (all, part) => all..addAll(part),
      );
      return (
        status: res.statusCode,
        body: utf8.decode(bytes, allowMalformed: true),
        headers: res.headers,
      );
    }

    // Portal page: authenticated by one-use ticket, carries the portal
    // secret (never the session token) and no plaintext download path.
    final portal = await send(
      'GET',
      '$base/ios?ticket=${status.pairingTicket}',
    );
    expect(portal.status, HttpStatus.ok);
    final cookie = (portal.headers.value('set-cookie') ?? '').split(';').first;
    expect(cookie, startsWith('td_session='));
    final html = portal.body;
    expect(html, contains('/api/turbodrop/web-secure-session'));
    expect(html, contains('AES-256-GCM'));
    expect(html, contains('محتوى الملفات مشفّر'));
    expect(html, isNot(contains('download-ticket')));
    expect(html, isNot(contains(status.sessionToken)));
    final secretMatch = RegExp(
      r"TD_WEB_SECRET = TD\.b64urlDecode\('([A-Za-z0-9_-]+={0,2})'\)",
    ).firstMatch(html);
    expect(secretMatch, isNotNull);
    final webSecret = base64Url.decode(secretMatch!.group(1)!);
    expect(webSecret.length, 32);

    Future<SecretKey> establish(
      String transferId, {
      bool badProof = false,
    }) async {
      final ephemeral = await TurboDropPairingCrypto.createEphemeralKey();
      final clientNonce = List<int>.generate(32, (_) => rng.nextInt(256));
      final publicKeyB64 = base64Url.encode(ephemeral.publicKey);
      final clientNonceB64 = base64Url.encode(clientNonce);
      var proof = await TurboDropPairingCrypto.createTranscriptProof(
        secretKey: SecretKey(webSecret),
        transcript:
            'TurboDrop/v2/web-handshake/client/$transferId/$publicKeyB64/$clientNonceB64',
      );
      if (badProof) proof = base64Url.encode(List<int>.filled(32, 0));
      final res = await send(
        'POST',
        '$base/api/turbodrop/web-secure-session',
        headers: {HttpHeaders.cookieHeader: cookie},
        body: jsonEncode({
          'transferId': transferId,
          'publicKey': publicKeyB64,
          'clientNonce': clientNonceB64,
          'proof': proof,
        }),
      );
      if (badProof) {
        expect(res.status, HttpStatus.unauthorized);
        return SecretKey(const []);
      }
      expect(res.status, HttpStatus.ok, reason: res.body);
      final decoded = jsonDecode(res.body) as Map<String, dynamic>;
      expect(decoded['version'], 2);
      final expectedServerProof =
          await TurboDropPairingCrypto.createTranscriptProof(
            secretKey: SecretKey(webSecret),
            transcript:
                'TurboDrop/v2/web-handshake/server/$transferId/$publicKeyB64/${decoded['publicKey']}/${decoded['salt']}/$clientNonceB64',
          );
      expect(decoded['serverProof'], expectedServerProof);
      return ephemeral.derivePeerSessionKey(
        remotePublicKey: base64Url.decode(decoded['publicKey'].toString()),
        salt: base64Url.decode(decoded['salt'].toString()),
        sessionContext: transferId,
      );
    }

    Future<String> requestProof(
      SecretKey key,
      String method,
      String path,
      String transferId,
      String detail,
    ) => TurboDropPairingCrypto.createTranscriptProof(
      secretKey: key,
      transcript: 'TurboDrop/v1/request/$method/$path/$transferId/$detail',
    );

    // Bootstrap without the portal cookie, and with a forged proof, fail.
    final noCookie = await send(
      'POST',
      '$base/api/turbodrop/web-secure-session',
      body: jsonEncode({'transferId': 'ios_x_0'}),
    );
    expect(noCookie.status, HttpStatus.unauthorized);
    await establish('ios_bad_0', badProof: true);

    // ---- Encrypted upload (Arabic filename exercises header encoding) ----
    const uploadId = 'ios_test_0';
    const fileName = 'صورة العيلة.jpg';
    const senderName = 'iPhone Safari';
    const chunkSize = 1024 * 1024;
    final payload = Uint8List.fromList(
      List<int>.generate(chunkSize + 12345, (i) => (i * 17 + 3) & 0xFF),
    );
    final totalChunks = 2;
    final sessionKey = await establish(uploadId);

    // Plaintext chunk with only the cookie: fail closed (426).
    final plaintext = await send(
      'POST',
      '$base/api/turbodrop/upload-chunk?uploadId=$uploadId&chunk=0',
      headers: {
        HttpHeaders.cookieHeader: cookie,
        'X-Turbo-Upload-Id': uploadId,
        'X-Turbo-Chunk-Index': '0',
        'X-Turbo-Total-Chunks': '$totalChunks',
        'X-Turbo-Total-Bytes': '${payload.length}',
        'X-Turbo-File-Name': Uri.encodeComponent(fileName),
      },
      body: payload.sublist(0, 100),
    );
    expect(plaintext.status, HttpStatus.upgradeRequired);

    // Resume status requires the session proof.
    final statusRes = await send(
      'GET',
      '$base/api/turbodrop/upload-status?uploadId=$uploadId'
          '&totalBytes=${payload.length}&totalChunks=$totalChunks&chunkSize=$chunkSize',
      headers: {
        HttpHeaders.cookieHeader: cookie,
        'X-Turbo-Secure-Version': '1',
        'X-Turbo-Session-Proof': await requestProof(
          sessionKey,
          'GET',
          '/api/turbodrop/upload-status',
          uploadId,
          '${payload.length}/$totalChunks/$chunkSize',
        ),
      },
    );
    expect(statusRes.status, HttpStatus.ok, reason: statusRes.body);

    Future<int> uploadChunk(
      int index, {
      bool tamper = false,
      bool badProof = false,
    }) async {
      final start = index * chunkSize;
      final slice = payload.sublist(
        start,
        min(payload.length, start + chunkSize),
      );
      final crc = Crc32.hex(slice);
      final encrypted = await TurboDropPairingCrypto.encryptChunk(
        sessionKey: sessionKey,
        plaintext: slice,
        transferId: uploadId,
        chunkIndex: index,
      );
      final wire = Uint8List.fromList([
        ...encrypted.nonce,
        ...encrypted.mac,
        ...encrypted.cipherText,
      ]);
      if (tamper) wire[wire.length - 1] ^= 0x01;
      final detail = [
        '$index',
        '$totalChunks',
        '${payload.length}',
        Uri.encodeComponent(fileName),
        Uri.encodeComponent(senderName),
        '8',
        crc,
      ].join('|');
      final res = await send(
        'POST',
        '$base/api/turbodrop/upload-chunk?uploadId=$uploadId&chunk=$index&crc32=$crc',
        headers: {
          HttpHeaders.cookieHeader: cookie,
          'X-Turbo-Secure-Version': '1',
          'X-Turbo-Session-Proof': badProof
              ? base64Url.encode(List<int>.filled(32, 0))
              : await requestProof(
                  sessionKey,
                  'POST',
                  '/api/turbodrop/upload-chunk',
                  uploadId,
                  detail,
                ),
          'X-Turbo-Upload-Id': uploadId,
          'X-Turbo-Chunk-Index': '$index',
          'X-Turbo-Total-Chunks': '$totalChunks',
          'X-Turbo-Total-Bytes': '${payload.length}',
          'X-Turbo-Parallel-Streams': '8',
          'X-Turbo-File-Name': Uri.encodeComponent(fileName),
          'X-Turbo-Sender-Name': Uri.encodeComponent(senderName),
          'X-Chunk-CRC32': crc,
        },
        body: wire,
      );
      return res.status;
    }

    expect(await uploadChunk(1, badProof: true), HttpStatus.unauthorized);
    expect(await uploadChunk(0, tamper: true), HttpStatus.badRequest);
    expect(await uploadChunk(0), HttpStatus.ok);
    expect(await uploadChunk(1), HttpStatus.ok);

    final expectedCrc = Crc32.hex(payload);
    final commitContext = [
      Uri.encodeComponent(fileName),
      Uri.encodeComponent(senderName),
      '$totalChunks',
      '${payload.length}',
      expectedCrc,
      '8',
      '0',
    ].join('|');
    final commit = await send(
      'POST',
      '$base/api/turbodrop/commit-upload',
      headers: {
        HttpHeaders.cookieHeader: cookie,
        'X-Turbo-Secure-Version': '1',
        'X-Turbo-Upload-Id': uploadId,
        'X-Turbo-Commit-Context': commitContext,
        'X-Turbo-Session-Proof': await requestProof(
          sessionKey,
          'POST',
          '/api/turbodrop/commit-upload',
          uploadId,
          commitContext,
        ),
      },
      body: jsonEncode({
        'uploadId': uploadId,
        'fileName': fileName,
        'senderName': senderName,
        'totalChunks': totalChunks,
        'totalBytes': payload.length,
        'expectedCrc32': expectedCrc,
        'parallelStreams': 8,
      }),
    );
    expect(commit.status, HttpStatus.ok, reason: commit.body);
    final saved = File('${destDir.path}/$fileName');
    expect(await saved.exists(), isTrue);
    expect(await saved.readAsBytes(), payload);

    // ---- Encrypted download; plaintext/ticket variants fail closed ----
    final plainDownload = await send(
      'GET',
      '$base/api/turbodrop/download?name=shared.bin',
      headers: {HttpHeaders.cookieHeader: cookie},
    );
    expect(plainDownload.status, HttpStatus.upgradeRequired);
    final ticketDownload = await send(
      'GET',
      '$base/api/turbodrop/download?ticket=whatever',
      headers: {HttpHeaders.cookieHeader: cookie},
    );
    expect(ticketDownload.status, HttpStatus.upgradeRequired);
    final ticketRoute = await send(
      'POST',
      '$base/api/turbodrop/download-ticket',
      headers: {HttpHeaders.cookieHeader: cookie},
      body: jsonEncode({'name': 'shared.bin'}),
    );
    expect(ticketRoute.status, HttpStatus.notFound);

    const downloadId = 'webdl_test';
    final downloadKey = await establish(downloadId);
    final dlReq = await client.getUrl(
      Uri.parse('$base/api/turbodrop/download?name=shared.bin'),
    );
    dlReq.headers.set(HttpHeaders.cookieHeader, cookie);
    dlReq.headers.set(
      HttpHeaders.rangeHeader,
      'bytes=0-${sharedPayload.length - 1}',
    );
    dlReq.headers.set('X-Turbo-Secure-Version', '1');
    dlReq.headers.set('X-Turbo-Download-Id', downloadId);
    dlReq.headers.set('X-Turbo-Download-Chunk-Size', '$chunkSize');
    final dlRes = await dlReq.close();
    expect(dlRes.statusCode, HttpStatus.partialContent);
    expect(dlRes.headers.value('x-turbo-secure-version'), '1');
    final wire = await dlRes.fold<List<int>>(
      <int>[],
      (all, part) => all..addAll(part),
    );
    expect(wire.length, sharedPayload.length + 28);
    expect(wire.sublist(28), isNot(sharedPayload));
    final decrypted = await TurboDropPairingCrypto.decryptChunk(
      sessionKey: downloadKey,
      encrypted: EncryptedTransferChunk(
        nonce: wire.sublist(0, 12),
        mac: wire.sublist(12, 28),
        cipherText: wire.sublist(28),
      ),
      transferId: downloadId,
      chunkIndex: 0,
    );
    expect(decrypted, sharedPayload);
    // AAD binding: the same wire bytes under another chunk index fail.
    await expectLater(
      TurboDropPairingCrypto.decryptChunk(
        sessionKey: downloadKey,
        encrypted: EncryptedTransferChunk(
          nonce: wire.sublist(0, 12),
          mac: wire.sublist(12, 28),
          cipherText: wire.sublist(28),
        ),
        transferId: downloadId,
        chunkIndex: 1,
      ),
      throwsA(anything),
    );

    // Closing the session revokes further chunk fetches.
    final close = await send(
      'POST',
      '$base/api/turbodrop/secure-session-close',
      headers: {
        HttpHeaders.cookieHeader: cookie,
        'X-Turbo-Secure-Version': '1',
        'X-Turbo-Upload-Id': downloadId,
        'X-Turbo-Session-Proof': await requestProof(
          downloadKey,
          'POST',
          '/api/turbodrop/secure-session-close',
          downloadId,
          'close',
        ),
      },
    );
    expect(close.status, HttpStatus.ok);
    final afterClose = await send(
      'GET',
      '$base/api/turbodrop/download?name=shared.bin',
      headers: {
        HttpHeaders.cookieHeader: cookie,
        HttpHeaders.rangeHeader: 'bytes=0-99',
        'X-Turbo-Secure-Version': '1',
        'X-Turbo-Download-Id': downloadId,
        'X-Turbo-Download-Chunk-Size': '$chunkSize',
      },
    );
    expect(afterClose.status, HttpStatus.preconditionFailed);
  });
}
