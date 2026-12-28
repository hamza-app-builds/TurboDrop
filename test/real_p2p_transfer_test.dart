import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:cryptography/cryptography.dart';
import 'package:turbodrop/engine/pairing_crypto.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/qr_payload.dart';
import 'package:turbodrop/engine/multi_recipient_scheduler.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

void main() {
  test('Speed profiles expose real 20/16/2 application lane budgets', () {
    expect(SpeedProfile.hyperTurbo.maxStreams, 20);
    expect(SpeedProfile.turboStandard.maxStreams, 16);
    expect(SpeedProfile.ecoBackground.maxStreams, 2);
  });


  test(
    'Security & Penetration Check: P2P server rejects unauthenticated requests (HTTP 401), never leaks destinationFolder files, and serves authenticated /ios iPhone Bridge',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('td_sec_audit');
      addTearDown(() async {
        if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
      });

      final secretDownloadDir = Directory('${tempRoot.path}/downloads')
        ..createSync();
      // Place an UNSTAGED private file inside destinationFolder — MUST NEVER be exposed!
      await File('${secretDownloadDir.path}/private_tax_return.pdf')
          .writeAsString('TOP_SECRET_DATA');

      final stagedDir = Directory('${tempRoot.path}/staged')..createSync();
      final stagedFile = File('${stagedDir.path}/shared_photo.jpg');
      await stagedFile.writeAsBytes([1, 2, 3, 4, 5, 6, 7, 8]);

      final engine = TurboEngine();
      addTearDown(engine.dispose);

      final status = await engine.startLocalServer(
        deviceName: 'Hardened Android',
        destinationFolder: secretDownloadDir.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );
      await engine.setSharedSendQueue([stagedFile.path]);
      expect(status.sessionToken.length, greaterThanOrEqualTo(16));
      expect(status.pairingTicket.length, greaterThanOrEqualTo(32));
      expect(status.url, contains('ticket='));
      expect(status.url, isNot(contains('token=')));

      // Native QR redemption exchanges the short-lived ticket exactly once.
      final redeemedToken = await engine.redeemPairingTicket(
        '127.0.0.1',
        port: status.port,
        ticket: status.pairingTicket,
      );
      expect(redeemedToken, status.sessionToken);
      expect(
        await engine.redeemPairingTicket(
          '127.0.0.1',
          port: status.port,
          ticket: status.pairingTicket,
        ),
        isNull,
      );

      // Issue a separate short-lived ticket for the Safari portal flow.
      final portalStatus = await engine.startLocalServer(
        deviceName: 'Hardened Android',
        destinationFolder: secretDownloadDir.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: status.port,
      );

      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final base = 'http://127.0.0.1:${status.port}';

      // Receive session creation and chunk writes must also require the
      // session bearer credential; discovery visibility is not receive approval.
      var req = await client.postUrl(
        Uri.parse('$base/api/turbodrop/session-start'),
      );
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({
        'sessionId': 'unauthenticated-session',
        'senderName': 'Untrusted Sender',
        'files': [{'name': 'payload.bin', 'sizeBytes': 1}],
      }));
      var res = await req.close();
      expect(res.statusCode, HttpStatus.unauthorized);
      await res.drain<void>();

      req = await client.postUrl(
        Uri.parse('$base/api/turbodrop/upload-chunk?uploadId=unauthenticated_upload&chunk=0'),
      );
      req.headers.set('X-Turbo-Upload-Id', 'unauthenticated_upload');
      req.headers.set('X-Turbo-Chunk-Index', '0');
      req.headers.set('X-Turbo-Total-Chunks', '1');
      req.headers.set('X-Turbo-Total-Bytes', '1');
      req.headers.set('X-Turbo-File-Name', 'payload.bin');
      req.contentLength = 1;
      req.add([0x41]);
      res = await req.close();
      expect(res.statusCode, HttpStatus.unauthorized);
      await res.drain<void>();

      // 1. Unauthenticated /api/turbodrop/files -> HTTP 401
      req = await client.getUrl(Uri.parse('$base/api/turbodrop/files'));
      res = await req.close();
      expect(res.statusCode, HttpStatus.unauthorized);
      await res.drain<void>();

      // URL query tokens must never authorize API endpoints.
      req = await client.getUrl(
        Uri.parse('$base/api/turbodrop/files?token=${status.sessionToken}'),
      );
      res = await req.close();
      expect(res.statusCode, HttpStatus.unauthorized);
      await res.drain<void>();

      // 2. Unauthenticated /api/turbodrop/download -> HTTP 401
      req = await client.getUrl(
        Uri.parse('$base/api/turbodrop/download?name=shared_photo.jpg'),
      );
      res = await req.close();
      expect(res.statusCode, HttpStatus.unauthorized);
      await res.drain<void>();

      // 3. Unauthenticated /ios iPhone portal -> HTTP 401
      req = await client.getUrl(Uri.parse('$base/ios'));
      res = await req.close();
      expect(res.statusCode, HttpStatus.unauthorized);
      await res.drain<void>();

      // 4. /api/turbodrop/info must NEVER leak destinationFolder!
      req = await client.getUrl(Uri.parse('$base/api/turbodrop/info'));
      res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      final infoBody = await utf8.decoder.bind(res).join();
      expect(infoBody.contains('destinationFolder'), isFalse);
      expect(infoBody.contains(secretDownloadDir.path), isFalse);
      expect(infoBody.contains('pairingToken'), isFalse);

      // 5. Authenticated /api/turbodrop/files returns ONLY staged files — never destinationFolder!
      req = await client.getUrl(Uri.parse('$base/api/turbodrop/files'));
      req.headers.set('X-Turbo-Token', status.sessionToken);
      res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      final filesBody = await utf8.decoder.bind(res).join();
      expect(filesBody.contains('shared_photo.jpg'), isTrue);
      expect(filesBody.contains('private_tax_return.pdf'), isFalse);

      // 6. Download tickets are short-lived, one-use, and never expose the session token.
      req = await client.postUrl(Uri.parse('$base/api/turbodrop/download-ticket'));
      req.headers.set('X-Turbo-Token', status.sessionToken);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'name': 'shared_photo.jpg'}));
      res = await req.close();
      expect(res.statusCode, HttpStatus.created);
      final grant = jsonDecode(await utf8.decoder.bind(res).join())
          as Map<String, dynamic>;
      final ticketUrl = Uri.parse('$base${grant['url']}');
      expect(ticketUrl.queryParameters.containsKey('token'), isFalse);

      final headRequest = await client.headUrl(ticketUrl);
      final headResponse = await headRequest.close();
      expect(headResponse.statusCode, HttpStatus.ok);
      await headResponse.drain<void>();

      req = await client.getUrl(ticketUrl);
      res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      expect(await res.fold<List<int>>(<int>[], (all, bytes) => all..addAll(bytes)),
          [1, 2, 3, 4, 5, 6, 7, 8]);

      req = await client.getUrl(ticketUrl);
      res = await req.close();
      expect(res.statusCode, HttpStatus.unauthorized);
      await res.drain<void>();

      // Concurrent redemption must allow exactly one GET to consume the grant.
      req = await client.postUrl(Uri.parse('$base/api/turbodrop/download-ticket'));
      req.headers.set('X-Turbo-Token', status.sessionToken);
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'name': 'shared_photo.jpg'}));
      res = await req.close();
      expect(res.statusCode, HttpStatus.created);
      final concurrentGrant = jsonDecode(await utf8.decoder.bind(res).join())
          as Map<String, dynamic>;
      final concurrentTicketUrl = Uri.parse('$base${concurrentGrant['url']}');

      Future<HttpClientResponse> redeemTicket() async {
        final concurrentRequest = await client.getUrl(concurrentTicketUrl);
        return concurrentRequest.close();
      }

      final concurrentResponses = await Future.wait([
        redeemTicket(),
        redeemTicket(),
      ]);
      expect(
        concurrentResponses.where((response) => response.statusCode == HttpStatus.ok),
        hasLength(1),
      );
      expect(
        concurrentResponses.where((response) => response.statusCode == HttpStatus.unauthorized),
        hasLength(1),
      );
      for (final response in concurrentResponses) {
        await response.drain<void>();
      }

      // 7. Safari consumes a one-use ticket, receives an HttpOnly cookie,
      // and never receives a session token in the URL or HTML source.
      req = await client.getUrl(
        Uri.parse('$base/ios?ticket=${portalStatus.pairingTicket}'),
      );
      res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      final setCookie = res.headers.value('set-cookie') ?? '';
      expect(setCookie, contains('td_session='));
      final sessionCookie = setCookie.split(';').first;
      final iosHtml = await utf8.decoder.bind(res).join();
      expect(iosHtml.contains('TurboDrop'), isTrue);
      expect(iosHtml.contains('iPhone'), isTrue);
      // Safari bridge is local HTTP, not HTTPS: the portal must disclose
      // the lack of transport encryption before users select or upload files.
      expect(iosHtml.contains('تنبيه أمان الاتصال'), isTrue);
      expect(iosHtml.contains('ليس HTTPS'), isTrue);
      expect(iosHtml.contains('محتوى النقل غير مشفّر'), isTrue);
      // The iPhone page starts conservatively, then reads the measured
      // engine lane cap and clamps it to the hard 20-stream ceiling.
      expect(iosHtml.contains('let MAX_STREAMS = 8'), isTrue);
      expect(iosHtml.contains('Math.min(20'), isTrue);
      expect(iosHtml.contains('/api/turbodrop/upload-status'), isTrue);
      expect(iosHtml.contains('Promise.allSettled'), isTrue);
      // 429 throttling must honor the server's Retry-After instead of
      // retrying earlier than the advertised 10-second window.
      expect(iosHtml.contains("r.headers.get('Retry-After')"), isTrue);
      expect(iosHtml.contains('retryAfterMs'), isTrue);
      expect(iosHtml.contains('Math.min(60000'), isTrue);
      expect(iosHtml.contains('expectedCrc32'), isTrue);
      expect(iosHtml.contains(status.sessionToken), isFalse);
      expect(iosHtml.contains('const TOKEN'), isFalse);
      expect(iosHtml.contains("'X-Turbo-Token':TOKEN"), isFalse);

      // The HttpOnly cookie authorizes same-origin portal API calls.
      req = await client.getUrl(Uri.parse('$base/api/turbodrop/files'));
      req.headers.set(HttpHeaders.cookieHeader, sessionCookie);
      res = await req.close();
      expect(res.statusCode, HttpStatus.ok);
      await res.drain<void>();

      // A second browser without the cookie cannot replay the consumed ticket.
      final replayClient = HttpClient();
      addTearDown(() => replayClient.close(force: true));
      req = await replayClient.getUrl(
        Uri.parse('$base/ios?ticket=${portalStatus.pairingTicket}'),
      );
      res = await req.close();
      expect(res.statusCode, HttpStatus.unauthorized);
      await res.drain<void>();

      // Authenticated upload endpoint rejects a chunk larger than its hard cap.
      req = await client.postUrl(
        Uri.parse('$base/api/turbodrop/upload-chunk?uploadId=oversized_test&chunk=0'),
      );
      req.headers.set('X-Turbo-Token', status.sessionToken);
      req.headers.set('X-Turbo-Upload-Id', 'oversized_test');
      req.headers.set('X-Turbo-Chunk-Index', '0');
      req.headers.set('X-Turbo-Total-Chunks', '1');
      req.headers.set('X-Turbo-Total-Bytes', '${8 * 1024 * 1024 + 1}');
      req.headers.set('X-Turbo-File-Name', 'large.bin');
      req.contentLength = 8 * 1024 * 1024 + 1;
      req.add(Uint8List(8 * 1024 * 1024 + 1));
      res = await req.close();
      expect(res.statusCode, HttpStatus.requestEntityTooLarge);
      await res.drain<void>();
    },
  );

  test(
    'Two real TurboEngine devices authenticate with sessionToken and transfer a real 1.5MB file byte-for-byte with parallel lanes',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('td_real_p2p');
      addTearDown(() async {
        if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
      });

      final senderDir = Directory('${tempRoot.path}/sender')..createSync();
      final receiverNewFolder = Directory(
        '${tempRoot.path}/receiver/My_New_Folder',
      )..createSync(recursive: true);

      // Real 1.5 MB binary payload (exercises multi-chunk parallel lanes!)
      final payload = Uint8List.fromList(
        List<int>.generate(1536 * 1024, (i) => (i * 41 + 13) & 0xFF),
      );
      final srcFile = File('${senderDir.path}/real_family_photo.jpg');
      await srcFile.writeAsBytes(payload, flush: true);

      final receiver = TurboEngine();
      final sender = TurboEngine();
      addTearDown(receiver.dispose);
      addTearDown(sender.dispose);

      final recvStatus = await receiver.startLocalServer(
        deviceName: 'Receiver Phone B',
        destinationFolder: receiverNewFolder.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );
      await receiver.setReceiveMode(true);

      await sender.startLocalServer(
        deviceName: 'Sender Phone A',
        destinationFolder: senderDir.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );

      final recvProgressEvents = <RealTransferProgress>[];
      final recvFiles = <IncomingWebFile>[];
      receiver.onIncomingProgress.listen(recvProgressEvents.add);
      receiver.onIncomingWebFile.listen(recvFiles.add);

      // Probe Receiver using the session token obtained from its explicit QR.
      final discoveredPeer = await sender.probePeerByIp(
        '127.0.0.1',
        port: recvStatus.port,
        sessionToken: recvStatus.sessionToken,
      );
      expect(discoveredPeer, isNotNull);
      expect(discoveredPeer!.name, 'Receiver Phone B');
      expect(discoveredPeer.sessionToken, recvStatus.sessionToken);

      final sendProgressEvents = <RealTransferProgress>[];
      final result = await sender.sendRealFileToPeer(
        peer: discoveredPeer,
        filePath: srcFile.path,
        fileName: 'real_family_photo.jpg',
        senderName: 'Sender Phone A',
        speedProfile: SpeedProfile.hyperTurbo,
        onProgress: sendProgressEvents.add,
      );

      expect(result.success, isTrue, reason: result.errorMessage);
      expect(result.bytesSent, payload.length);
      expect(sendProgressEvents.any((e) => e.completed), isTrue);
      expect(sendProgressEvents.where((e) => e.completed).every((e) => e.isEncrypted), isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(recvProgressEvents.any((e) => e.completed), isTrue);
      expect(recvProgressEvents.where((e) => e.completed).every((e) => e.isEncrypted), isTrue);
      expect(recvFiles.length, 1);

      final landedFile = File('${receiverNewFolder.path}/real_family_photo.jpg');
      expect(await landedFile.exists(), isTrue);
      expect(await landedFile.readAsBytes(), equals(payload));

      // A second transfer with the same filename must never delete the first file.
      final secondPayload = Uint8List.fromList(
        List<int>.generate(384 * 1024, (i) => (i * 17 + 91) & 0xFF),
      );
      final secondSrcFile = File('${senderDir.path}/second_source.bin');
      await secondSrcFile.writeAsBytes(secondPayload, flush: true);
      final secondResult = await sender.sendRealFileToPeer(
        peer: discoveredPeer,
        filePath: secondSrcFile.path,
        fileName: 'real_family_photo.jpg',
        senderName: 'Sender Phone A',
        speedProfile: SpeedProfile.hyperTurbo,
      );
      expect(secondResult.success, isTrue, reason: secondResult.errorMessage);
      expect(await landedFile.readAsBytes(), equals(payload));

      final collisionSafeFile = File(
        '${receiverNewFolder.path}/real_family_photo (1).jpg',
      );
      expect(await collisionSafeFile.exists(), isTrue);
      expect(await collisionSafeFile.readAsBytes(), equals(secondPayload));

      // Lost commit acknowledgements are idempotent: retrying the same transfer
      // must return the saved receipt rather than create a third copy.
      final repeatedResult = await sender.sendRealFileToPeer(
        peer: discoveredPeer,
        filePath: secondSrcFile.path,
        fileName: 'real_family_photo.jpg',
        senderName: 'Sender Phone A',
        speedProfile: SpeedProfile.hyperTurbo,
      );
      expect(repeatedResult.success, isTrue, reason: repeatedResult.errorMessage);
      expect(
        await File('${receiverNewFolder.path}/real_family_photo (2).jpg').exists(),
        isFalse,
      );
      expect(await collisionSafeFile.readAsBytes(), equals(secondPayload));
    },
  );

  test(
    'TurboQrPayload encodes/decodes one-use ticket, Hotspot credentials, Wi-Fi QR, and iPhone Bridge URL',
    () {
      const original = TurboQrPayload(
        ip: '192.168.43.1',
        port: 53318,
        deviceName: 'Galaxy S25 Ultra',
        role: 'send',
        speedProfile: SpeedProfile.hyperTurbo,
        hotspotSsid: 'AndroidShare_9421',
        hotspotPassword: 'td-secret-pass',
        vaultToVault: true,
        pairingTicket: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      );
      final encoded = original.encode();
      expect(encoded, startsWith('turbodrop://pair?'));

      final parsed = TurboQrPayload.tryParse(encoded);
      expect(parsed, isNotNull);
      expect(parsed!.ip, '192.168.43.1');
      expect(parsed.port, 53318);
      expect(parsed.deviceName, 'Galaxy S25 Ultra');
      expect(parsed.isSenderQr, isTrue);
      expect(parsed.speedProfile, SpeedProfile.hyperTurbo);
      expect(parsed.hasHotspotCredentials, isTrue);
      expect(parsed.hotspotSsid, 'AndroidShare_9421');
      expect(parsed.hotspotPassword, 'td-secret-pass');
      expect(parsed.vaultToVault, isTrue);
      expect(parsed.pairingTicket, 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA');
      expect(encoded, isNot(contains('tok=')));

      expect(
        TurboQrPayload.buildWifiQr(ssid: 'MyHotspot', password: 'pass;123'),
        'WIFI:T:WPA;S:MyHotspot;P:pass\\;123;;',
      );
      expect(
        TurboQrPayload.buildIphoneBridgeUrl(
          ip: '192.168.43.1',
          port: 53318,
          ticket: 'ttttttttttttttttttttttttttttttttttttttttttt',
        ),
        'http://192.168.43.1:53318/ios?ticket=ttttttttttttttttttttttttttttttttttttttttttt',
      );

      final httpFallback = TurboQrPayload.tryParse('http://192.168.1.55:53318');
      expect(httpFallback, isNotNull);
      expect(httpFallback!.ip, '192.168.1.55');

      final rawIpFallback = TurboQrPayload.tryParse('192.168.49.1:53318');
      expect(rawIpFallback, isNotNull);
      expect(rawIpFallback!.ip, '192.168.49.1');
    },
  );

  test(
    'Bi-directional Parallel QR Pull: Receiver scans Sender QR with sessionToken and pulls real file byte-for-byte',
    () async {
      final tempRoot = await Directory.systemTemp.createTemp('td_qr_pull');
      addTearDown(() async {
        if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
      });

      final senderDir = Directory('${tempRoot.path}/sender')..createSync();
      final receiverDir = Directory('${tempRoot.path}/receiver')..createSync();

      final payload = Uint8List.fromList(
        List<int>.generate(1200 * 1024, (i) => (i * 73 + 9) & 0xFF),
      );
      final srcFile = File('${senderDir.path}/vacation_clip.mp4');
      await srcFile.writeAsBytes(payload, flush: true);

      final sender = TurboEngine();
      final receiver = TurboEngine();
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);

      final senderStatus = await sender.startLocalServer(
        deviceName: 'Sender Phone A',
        destinationFolder: senderDir.path,
        speedProfile: SpeedProfile.turboStandard,
        preferredPort: 0,
      );
      await sender.setSharedSendQueue([srcFile.path]);

      await receiver.startLocalServer(
        deviceName: 'Receiver Phone B',
        destinationFolder: receiverDir.path,
        speedProfile: SpeedProfile.turboStandard,
        preferredPort: 0,
      );

      // Sender displays authenticated QR -> Receiver scans and parses it!
      final qrStr = TurboQrPayload(
        ip: '127.0.0.1',
        port: senderStatus.port,
        deviceName: 'Sender Phone A',
        role: 'send',
        speedProfile: SpeedProfile.turboStandard,
        pairingTicket: senderStatus.pairingTicket,
      ).encode();
      final parsed = TurboQrPayload.tryParse(qrStr)!;
      expect(parsed.isSenderQr, isTrue);
      expect(parsed.pairingTicket, senderStatus.pairingTicket);
      expect(qrStr, isNot(contains('tok=')));

      final redeemedToken = await receiver.redeemPairingTicket(
        parsed.ip,
        port: parsed.port,
        ticket: parsed.pairingTicket,
      );
      expect(redeemedToken, senderStatus.sessionToken);
      final peer = await receiver.probePeerByIp(
        parsed.ip,
        port: parsed.port,
        sessionToken: redeemedToken!,
      );
      expect(peer, isNotNull);

      final pullProgress = <RealTransferProgress>[];
      final incomingFiles = <IncomingWebFile>[];
      receiver.onIncomingWebFile.listen(incomingFiles.add);

      final pulledCount = await receiver.pullQueuedFilesFromPeer(
        peer: peer!,
        destinationFolder: receiverDir.path,
        speedProfile: parsed.speedProfile,
        onProgress: pullProgress.add,
      );

      expect(pulledCount, 1);
      expect(pullProgress.any((p) => p.completed), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(incomingFiles.length, 1);

      final savedFile = File('${receiverDir.path}/vacation_clip.mp4');
      expect(await savedFile.exists(), isTrue);
      expect(await savedFile.readAsBytes(), equals(payload));
    },
  );

  test(
    'outgoing Hyper-Turbo upload opens at least 16 real concurrent HTTP chunk requests',
    () async {
      final tempDir = await Directory.systemTemp.createTemp('td_upload_lanes_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });
      final payload = Uint8List.fromList(
        List<int>.generate(17 * 1024 * 1024, (i) => (i * 31 + 7) & 0xFF),
      );
      final source = File('${tempDir.path}/many-lanes.bin');
      await source.writeAsBytes(payload, flush: true);

      var active = 0;
      var peakActive = 0;
      final secureSessions = <String, SecretKey>{};
      final server = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        0,
        backlog: 128,
      );
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        if (req.uri.path == '/api/turbodrop/secure-session') {
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
          final uploadId = body['uploadId'].toString();
          final clientPublicKey = base64Url.decode(body['publicKey'].toString());
          final clientNonce = base64Url.decode(body['clientNonce'].toString());
          final clientPublicKeyB64 = base64Url.encode(clientPublicKey);
          final clientNonceB64 = base64Url.encode(clientNonce);
          const psk = 'test-session-token';
          final clientTranscript = 'TurboDrop/v1/handshake/client/$uploadId/$clientPublicKeyB64/$clientNonceB64';
          final expectedClientProof = await TurboDropPairingCrypto.createTranscriptProof(
            secretKey: SecretKey(utf8.encode(psk)),
            transcript: clientTranscript,
          );
          expect(body['proof'], expectedClientProof);
          final ephemeral = await TurboDropPairingCrypto.createEphemeralKey();
          final salt = List<int>.generate(32, (i) => i + 1);
          secureSessions[uploadId] = await ephemeral.derivePeerSessionKey(
            remotePublicKey: clientPublicKey,
            salt: salt,
            sessionContext: uploadId,
          );
          final serverPublicKeyB64 = base64Url.encode(ephemeral.publicKey);
          final saltB64 = base64Url.encode(salt);
          final serverTranscript = 'TurboDrop/v1/handshake/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
          final serverProof = await TurboDropPairingCrypto.createTranscriptProof(
            secretKey: SecretKey(utf8.encode(psk)),
            transcript: serverTranscript,
          );
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'version': 1,
            'publicKey': serverPublicKeyB64,
            'salt': saltB64,
            'serverProof': serverProof,
          }));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/turbodrop/upload-status') {
          final uploadId = req.uri.queryParameters['uploadId']!;
          final detail = '${req.uri.queryParameters['totalBytes']}/${req.uri.queryParameters['totalChunks']}/${req.uri.queryParameters['chunkSize']}';
          final expectedProof = await TurboDropPairingCrypto.createTranscriptProof(
            secretKey: secureSessions[uploadId]!,
            transcript: 'TurboDrop/v1/request/GET//api/turbodrop/upload-status/$uploadId/$detail',
          );
          expect(req.headers.value('x-turbo-session-proof'), expectedProof);
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({'ok': true, 'chunks': <String, String>{}}));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/turbodrop/upload-chunk') {
          active++;
          if (active > peakActive) peakActive = active;
          try {
            final wire = await req.fold<List<int>>(<int>[], (all, part) => all..addAll(part));
            expect(req.headers.value('x-turbo-secure-version'), '1');
            final uploadId = req.headers.value('x-turbo-upload-id')!;
            final chunkIndex = int.parse(req.headers.value('x-turbo-chunk-index')!);
            final chunkProofDetail = [
              '$chunkIndex',
              req.headers.value('x-turbo-total-chunks') ?? '',
              req.headers.value('x-turbo-total-bytes') ?? '',
              req.headers.value('x-turbo-file-name') ?? '',
              req.headers.value('x-turbo-sender-name') ?? '',
              req.headers.value('x-turbo-parallel-streams') ?? '',
              req.headers.value('x-chunk-crc32') ?? '',
            ].join('|');
            final expectedProof = await TurboDropPairingCrypto.createTranscriptProof(
              secretKey: secureSessions[uploadId]!,
              transcript: 'TurboDrop/v1/request/POST//api/turbodrop/upload-chunk/$uploadId/$chunkProofDetail',
            );
            expect(req.headers.value('x-turbo-session-proof'), expectedProof);
            expect(wire.length, greaterThanOrEqualTo(28));
            final plaintext = await TurboDropPairingCrypto.decryptChunk(
              sessionKey: secureSessions[uploadId]!,
              encrypted: EncryptedTransferChunk(
                nonce: wire.sublist(0, 12),
                mac: wire.sublist(12, 28),
                cipherText: wire.sublist(28),
              ),
              transferId: uploadId,
              chunkIndex: chunkIndex,
            );
            expect(plaintext, isNotEmpty);
            // Hold each accepted request long enough to observe the full
            // concurrent batch rather than measuring loopback scheduling jitter.
            await Future<void>.delayed(const Duration(seconds: 2));
            req.response.statusCode = HttpStatus.ok;
            req.response.write('{"ok":true}');
            await req.response.close();
          } finally {
            active--;
          }
          return;
        }
        if (req.uri.path == '/api/turbodrop/commit-upload') {
          final uploadId = req.headers.value('x-turbo-upload-id')!;
          final commitContext = req.headers.value('x-turbo-commit-context')!;
          final expectedProof = await TurboDropPairingCrypto.createTranscriptProof(
            secretKey: secureSessions[uploadId]!,
            transcript: 'TurboDrop/v1/request/POST//api/turbodrop/commit-upload/$uploadId/$commitContext',
          );
          expect(req.headers.value('x-turbo-session-proof'), expectedProof);
          final body = jsonDecode(await utf8.decoder.bind(req).join())
              as Map<String, dynamic>;
          final expectedContext = [
            body['fileName'], body['senderName'], body['totalChunks'],
            body['totalBytes'], body['expectedCrc32'], body['parallelStreams'],
            body['vaultToVault'] == true ? '1' : '0',
          ].join('|');
          expect(commitContext, expectedContext);
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'ok': true,
            'crc32': body['expectedCrc32'],
          }));
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      final sender = TurboEngine();
      addTearDown(sender.dispose);
      final peer = PeerDevice(
        id: 'fake-24-lane-peer',
        name: 'Fake Receiver',
        platform: DevicePlatformKind.android,
        ip: '127.0.0.1',
        port: server.port,
        protocolLabel: 'Test',
        linkBand: 'LAN',
        estimatedMbps: 0,
        sessionToken: 'test-session-token',
        maxParallelStreams: 24,
      );

      final result = await sender.sendRealFileToPeer(
        peer: peer,
        filePath: source.path,
        fileName: 'many-lanes.bin',
        senderName: 'Test Sender',
        speedProfile: SpeedProfile.hyperTurbo,
      );

      expect(result.success, isTrue, reason: result.errorMessage);
      expect(peakActive, greaterThanOrEqualTo(16));
      expect(peakActive, lessThanOrEqualTo(24));
    },
  );


  test('peer probe authenticates a QR token instead of trusting public discovery', () async {
    final root = await Directory.systemTemp.createTemp('td_pair_auth');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });

    final receiver = TurboEngine();
    final sender = TurboEngine();
    addTearDown(receiver.dispose);
    addTearDown(sender.dispose);

    final status = await receiver.startLocalServer(
      deviceName: 'Auth Receiver',
      destinationFolder: root.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );

    final discovered = await sender.probePeerByIp(
      '127.0.0.1',
      port: status.port,
    );
    expect(discovered, isNotNull);
    expect(discovered!.sessionToken, isEmpty);

    final wrongToken = await sender.probePeerByIp(
      status.localIp,
      port: status.port,
      sessionToken: List<String>.filled(32, '0').join(),
    );
    expect(wrongToken, isNull);

    final authenticated = await sender.probePeerByIp(
      status.localIp,
      port: status.port,
      sessionToken: status.sessionToken,
    );
    expect(authenticated, isNotNull);
    expect(authenticated!.sessionToken, status.sessionToken);
    expect(authenticated.name, 'Auth Receiver');
  });


  test('shared queue preserves same-named files from different folders', () async {
    final root = await Directory.systemTemp.createTemp('td_duplicate_queue');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final firstDir = Directory('${root.path}/first')..createSync();
    final secondDir = Directory('${root.path}/second')..createSync();
    final first = File('${firstDir.path}/photo.jpg')..writeAsStringSync('first');
    final second = File('${secondDir.path}/photo.jpg')..writeAsStringSync('second');

    final engine = TurboEngine();
    addTearDown(engine.dispose);
    final status = await engine.startLocalServer(
      deviceName: 'Duplicate Queue Test',
      destinationFolder: root.path,
      speedProfile: SpeedProfile.turboStandard,
      preferredPort: 0,
    );
    await engine.setSharedSendQueue([first.path, second.path, first.path]);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:${status.port}/api/turbodrop/files'),
    );
    request.headers.set('X-Turbo-Token', status.sessionToken);
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    final payload = jsonDecode(await utf8.decoder.bind(response).join())
        as Map<String, dynamic>;
    final files = (payload['files'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    expect(files.map((file) => file['name']).toSet(),
        {'photo.jpg', 'photo (2).jpg'});
    expect(files, hasLength(2));
  });


  test('session-start uses PSK proof for native peers and keeps Safari token fallback', () async {
    final root = await Directory.systemTemp.createTemp('td_session_proof');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final receiver = TurboEngine();
    final sender = TurboEngine();
    addTearDown(receiver.dispose);
    addTearDown(sender.dispose);
    final status = await receiver.startLocalServer(
      deviceName: 'Session Receiver',
      destinationFolder: root.path,
      speedProfile: SpeedProfile.turboStandard,
      preferredPort: 0,
    );
    final peer = PeerDevice(
      id: 'session-proof-peer',
      name: 'Session Receiver',
      platform: DevicePlatformKind.android,
      ip: '127.0.0.1',
      port: status.port,
      protocolLabel: 'Test',
      linkBand: 'LAN',
      estimatedMbps: 0,
      sessionToken: status.sessionToken,
      maxParallelStreams: 8,
    );
    final nativeAccepted = await sender.notifySessionStart(
      peer: peer,
      sessionId: 'native_session_123',
      senderName: 'Native Sender',
      files: [
        SessionManifestFile(fileName: 'one.txt', sizeBytes: 12, category: 'Document'),
      ],
    );
    expect(nativeAccepted, isTrue);

    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final webRequest = await client.postUrl(Uri.parse(
      'http://127.0.0.1:${status.port}/api/turbodrop/session-start',
    ));
    webRequest.headers.set('X-Turbo-Token', status.sessionToken);
    webRequest.headers.contentType = ContentType.json;
    webRequest.write(jsonEncode({
      'sessionId': 'safari_session_456',
      'senderName': 'Safari Sender',
      'files': <Map<String, dynamic>>[],
    }));
    final webResponse = await webRequest.close();
    expect(webResponse.statusCode, HttpStatus.ok);
    await webResponse.drain<void>();
  });

  test('native pull authenticates files and Range requests with pairing proofs', () async {
    final root = await Directory.systemTemp.createTemp('td_secure_pull');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final sourceDir = Directory('${root.path}/source')..createSync();
    final targetDir = Directory('${root.path}/target')..createSync();
    final sourceFile = File('${sourceDir.path}/pull.bin');
    final sourceBytes = List<int>.generate(2 * 1024 * 1024 + 17, (i) => (i * 13) & 0xff);
    await sourceFile.writeAsBytes(sourceBytes);

    final receiver = TurboEngine();
    final sender = TurboEngine();
    addTearDown(receiver.dispose);
    addTearDown(sender.dispose);
    await receiver.setSharedSendQueue([sourceFile.path]);
    final status = await receiver.startLocalServer(
      deviceName: 'Pull Receiver',
      destinationFolder: sourceDir.path,
      speedProfile: SpeedProfile.turboStandard,
      preferredPort: 0,
    );
    final peer = PeerDevice(
      id: 'secure-pull-peer',
      name: 'Pull Receiver',
      platform: DevicePlatformKind.android,
      ip: '127.0.0.1',
      port: status.port,
      protocolLabel: 'TurboDrop',
      linkBand: 'LAN',
      estimatedMbps: 500,
      sessionToken: status.sessionToken,
      maxParallelStreams: 12,
    );

    final pullProgress = <RealTransferProgress>[];
    final pulled = await sender.pullQueuedFilesFromPeer(
      peer: peer,
      destinationFolder: targetDir.path,
      speedProfile: SpeedProfile.turboStandard,
      onProgress: pullProgress.add,
    );
    expect(pulled, 1);
    expect(pullProgress.any((event) => event.completed && event.isEncrypted), isTrue);
    final saved = File('${targetDir.path}/pull.bin');
    expect(await saved.exists(), isTrue);
    expect(await saved.readAsBytes(), sourceBytes);
  });

  test('multi-recipient scheduler sends encrypted chunks to independent peers', () async {
    final root = await Directory.systemTemp.createTemp('td_multi_peer');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final sourceDir = Directory('${root.path}/source')..createSync();
    final targetA = Directory('${root.path}/target-a')..createSync();
    final targetB = Directory('${root.path}/target-b')..createSync();
    final source = File('${sourceDir.path}/multi.bin');
    final bytes = List<int>.generate(3 * 1024 * 1024 + 29, (i) => (i * 19) & 0xff);
    await source.writeAsBytes(bytes);

    final receiverA = TurboEngine();
    final receiverB = TurboEngine();
    final sender = TurboEngine();
    addTearDown(receiverA.dispose);
    addTearDown(receiverB.dispose);
    addTearDown(sender.dispose);
    final statusA = await receiverA.startLocalServer(
      deviceName: 'Multi A',
      destinationFolder: targetA.path,
      speedProfile: SpeedProfile.turboStandard,
      preferredPort: 0,
    );
    final statusB = await receiverB.startLocalServer(
      deviceName: 'Multi B',
      destinationFolder: targetB.path,
      speedProfile: SpeedProfile.turboStandard,
      preferredPort: 0,
    );
    final peerA = PeerDevice(
      id: 'multi-peer-A',
      name: 'Multi A',
      platform: DevicePlatformKind.android,
      ip: '127.0.0.1',
      port: statusA.port,
      protocolLabel: 'TurboDrop',
      linkBand: 'LAN',
      estimatedMbps: 500,
      sessionToken: statusA.sessionToken,
      maxParallelStreams: 12,
    );
    final peerB = PeerDevice(
      id: 'multi-peer-B',
      name: 'Multi B',
      platform: DevicePlatformKind.android,
      ip: '127.0.0.1',
      port: statusB.port,
      protocolLabel: 'TurboDrop',
      linkBand: 'LAN',
      estimatedMbps: 500,
      sessionToken: statusB.sessionToken,
      maxParallelStreams: 12,
    );
    for (final entry in [
      (peerA, 'session-peer-A'),
      (peerB, 'session-peer-B'),
    ]) {
      final accepted = await sender.notifySessionStart(
        peer: entry.$1,
        sessionId: entry.$2,
        senderName: 'Multi Sender',
        files: [
          SessionManifestFile(
            fileName: 'multi.bin',
            sizeBytes: bytes.length,
            category: 'File',
          ),
        ],
      );
      expect(accepted, isTrue);
    }

    final coordinator = MultiRecipientChunkCoordinator(
      expectedPeerIds: {peerA.id, peerB.id},
      maxConcurrentChunks: 4,
    );
    final progress = <RealTransferProgress>[];
    final results = await Future.wait([
      sender.sendRealFileToPeer(
        peer: peerA,
        filePath: source.path,
        fileName: 'multi.bin',
        senderName: 'Multi Sender',
        speedProfile: SpeedProfile.turboStandard,
        maxParallelStreams: 4,
        transferIdOverride: 'multi_batch_peerA_file0',
        schedulerSessionId: 'session-peer-A',
        scheduleChunk: coordinator.schedule,
        onProgress: progress.add,
      ),
      sender.sendRealFileToPeer(
        peer: peerB,
        filePath: source.path,
        fileName: 'multi.bin',
        senderName: 'Multi Sender',
        speedProfile: SpeedProfile.turboStandard,
        maxParallelStreams: 4,
        transferIdOverride: 'multi_batch_peerB_file0',
        schedulerSessionId: 'session-peer-B',
        scheduleChunk: coordinator.schedule,
        onProgress: progress.add,
      ),
    ]);
    coordinator.markPeerComplete(peerA.id);
    coordinator.markPeerComplete(peerB.id);

    // Keep the exact per-recipient transport error visible in CI diagnostics.
    // ignore: avoid_print
    print('MULTI_RECIPIENT_RESULTS: ${results.map((result) => 'success=${result.success}, error=${result.errorMessage}').join(' || ')}');
    expect(
      results.every((result) => result.success),
      isTrue,
      reason: results.map((result) => result.errorMessage ?? 'no error detail').join(' | '),
    );
    // The initial progress event is emitted before the authenticated secure
    // session handshake and therefore must not claim that payload is encrypted.
    // Assert encryption only for events that report actual transferred bytes.
    final payloadProgress = progress
        .where((event) => event.isOutgoing && event.transferredBytes > 0)
        .toList(growable: false);
    expect(
      payloadProgress.map((event) => event.peerId).toSet(),
      {peerA.id, peerB.id},
    );
    expect(payloadProgress, isNotEmpty);
    expect(payloadProgress.every((event) => event.isEncrypted), isTrue);
    expect(await File('${targetA.path}/multi.bin').readAsBytes(), bytes);
    expect(await File('${targetB.path}/multi.bin').readAsBytes(), bytes);
    expect(coordinator.pendingCount, 0);
  });

  test('secure upload rejects AEAD tampering and cross-index nonce replay', () async {
    final root = await Directory.systemTemp.createTemp('td_secure_chunk');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final receiver = TurboEngine();
    addTearDown(receiver.dispose);
    final status = await receiver.startLocalServer(
      deviceName: 'Secure Receiver',
      destinationFolder: root.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final base = 'http://127.0.0.1:${status.port}';
    const uploadId = 'secure_nonce_replay_test';

    final ephemeral = await TurboDropPairingCrypto.createEphemeralKey();
    final clientNonce = List<int>.generate(32, (i) => i + 5);
    final clientPublicKeyB64 = base64Url.encode(ephemeral.publicKey);
    final clientNonceB64 = base64Url.encode(clientNonce);
    final clientTranscript = 'TurboDrop/v1/handshake/client/$uploadId/$clientPublicKeyB64/$clientNonceB64';
    final clientProof = await TurboDropPairingCrypto.createTranscriptProof(
      secretKey: SecretKey(utf8.encode(status.sessionToken)),
      transcript: clientTranscript,
    );
    final rejectedRequest = await client.postUrl(Uri.parse('$base/api/turbodrop/secure-session'));
    rejectedRequest.headers.contentType = ContentType.json;
    rejectedRequest.write(jsonEncode({
      'uploadId': uploadId,
      'publicKey': clientPublicKeyB64,
      'clientNonce': clientNonceB64,
      'proof': 'invalid-proof',
    }));
    final rejectedResponse = await rejectedRequest.close();
    expect(rejectedResponse.statusCode, HttpStatus.unauthorized);
    await rejectedResponse.drain<void>();

    var request = await client.postUrl(Uri.parse('$base/api/turbodrop/secure-session'));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({
      'uploadId': uploadId,
      'publicKey': clientPublicKeyB64,
      'clientNonce': clientNonceB64,
      'proof': clientProof,
    }));
    var response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    final handshake = jsonDecode(await utf8.decoder.bind(response).join()) as Map<String, dynamic>;
    final serverPublicKeyB64 = handshake['publicKey'] as String;
    final saltB64 = handshake['salt'] as String;
    final serverTranscript = 'TurboDrop/v1/handshake/server/$uploadId/$clientPublicKeyB64/$serverPublicKeyB64/$saltB64/$clientNonceB64';
    final expectedServerProof = await TurboDropPairingCrypto.createTranscriptProof(
      secretKey: SecretKey(utf8.encode(status.sessionToken)),
      transcript: serverTranscript,
    );
    expect(handshake['serverProof'], expectedServerProof);
    final sessionKey = await ephemeral.derivePeerSessionKey(
      remotePublicKey: base64Url.decode(serverPublicKeyB64),
      salt: base64Url.decode(saltB64),
      sessionContext: uploadId,
    );
    final encrypted = await TurboDropPairingCrypto.encryptChunk(
      sessionKey: sessionKey,
      plaintext: [0x41],
      transferId: uploadId,
      chunkIndex: 0,
    );
    final validWire = <int>[
      ...encrypted.nonce,
      ...encrypted.mac,
      ...encrypted.cipherText,
    ];
    final tampered = List<int>.from(validWire);
    tampered[tampered.length - 1] ^= 0x01;

    final noProofRequest = await client.postUrl(Uri.parse('$base/api/turbodrop/upload-chunk'));
    noProofRequest.headers.set('X-Turbo-Secure-Version', '1');
    noProofRequest.headers.set('X-Turbo-Upload-Id', uploadId);
    noProofRequest.headers.set('X-Turbo-Chunk-Index', '0');
    final noProofResponse = await noProofRequest.close();
    expect(noProofResponse.statusCode, HttpStatus.unauthorized);
    await noProofResponse.drain<void>();

    Future<HttpClientResponse> postChunk(List<int> wire, int index) async {
      final req = await client.postUrl(Uri.parse('$base/api/turbodrop/upload-chunk'));
      req.headers.set('X-Turbo-Secure-Version', '1');
      req.headers.set('X-Turbo-Upload-Id', uploadId);
      req.headers.set('X-Turbo-Chunk-Index', '$index');
      req.headers.set('X-Turbo-Total-Chunks', '2');
      req.headers.set('X-Turbo-Total-Bytes', '2');
      req.headers.set('X-Turbo-File-Name', 'secure.bin');
      req.headers.set('X-Turbo-Sender-Name', 'Tester');
      req.headers.set('X-Turbo-Parallel-Streams', '1');
      final chunkProofDetail = [
        '$index', '2', '2', 'secure.bin', 'Tester', '1', '',
      ].join('|');
      req.headers.set('X-Turbo-Session-Proof', await TurboDropPairingCrypto.createTranscriptProof(
        secretKey: sessionKey,
        transcript: 'TurboDrop/v1/request/POST//api/turbodrop/upload-chunk/$uploadId/$chunkProofDetail',
      ));
      req.headers.contentLength = wire.length;
      req.add(wire);
      return req.close();
    }

    response = await postChunk(tampered, 0);
    expect(response.statusCode, HttpStatus.badRequest);
    await response.drain<void>();

    response = await postChunk(validWire, 0);
    expect(response.statusCode, HttpStatus.ok);
    await response.drain<void>();

    response = await postChunk(validWire, 1);
    expect(response.statusCode, HttpStatus.conflict);
    await response.drain<void>();
  });

}
