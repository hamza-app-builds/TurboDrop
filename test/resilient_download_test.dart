import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/resilient_download_manager.dart';

/// Builds a minimal, structurally valid ZIP archive (Local File Header +
/// Central Directory + End of Central Directory `PK\x05\x06`) of ~300 KB so
/// ArchiveIntegrityValidator and multi-chunk Range downloads can be tested live.
Uint8List buildValidTestZip(int payloadSize) {
  final out = BytesBuilder();
  final payload = Uint8List.fromList(
    List<int>.generate(payloadSize, (i) => (i * 31 + 7) & 0xFF),
  );
  final nameBytes = 'sample.bin'.codeUnits;
  final crc = Crc32.compute(payload);

  void writeU16(int v) => out.add([v & 0xFF, (v >> 8) & 0xFF]);
  void writeU32(int v) => out.add([
    v & 0xFF,
    (v >> 8) & 0xFF,
    (v >> 16) & 0xFF,
    (v >> 24) & 0xFF,
  ]);

  // Local file header
  writeU32(0x04034B50);
  writeU16(20);
  writeU16(0);
  writeU16(0);
  writeU16(0);
  writeU16(0);
  writeU32(crc);
  writeU32(payload.length);
  writeU32(payload.length);
  writeU16(nameBytes.length);
  writeU16(0);
  out.add(nameBytes);
  out.add(payload);

  final cdOffset = out.length;

  // Central directory header
  writeU32(0x02014B50);
  writeU16(20);
  writeU16(20);
  writeU16(0);
  writeU16(0);
  writeU16(0);
  writeU16(0);
  writeU32(crc);
  writeU32(payload.length);
  writeU32(payload.length);
  writeU16(nameBytes.length);
  writeU16(0);
  writeU16(0);
  writeU16(0);
  writeU16(0);
  writeU32(0);
  writeU32(0);
  out.add(nameBytes);

  final cdSize = out.length - cdOffset;

  // End of Central Directory (EOCD: PK\x05\x06)
  writeU32(0x06054B50);
  writeU16(0);
  writeU16(0);
  writeU16(1);
  writeU16(1);
  writeU32(cdSize);
  writeU32(cdOffset);
  writeU16(0);

  return out.takeBytes();
}

void main() {
  test(
    'ResilientDownloadManager recovers from mid-transfer disconnect AND corrupted chunk to produce a 100% intact ZIP',
    () async {
      final zipBytes = buildValidTestZip(260 * 1024);
      final expectedFullCrc = Crc32.hex(zipBytes);
      final tempDir = await Directory.systemTemp.createTemp('td_resilient_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      var droppedChunk1Once = false;
      var corruptedChunk2Once = false;

      // Fault-injecting local HTTP server simulating flaky 4G mobile internet!
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.headers.set(HttpHeaders.etagHeader, '"v1-zip-etag"');

        if (req.method == 'HEAD') {
          req.response.headers.contentLength = zipBytes.length;
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }

        final range = req.headers.value(HttpHeaders.rangeHeader);
        if (range != null && range.startsWith('bytes=')) {
          final parts = range.substring(6).split('-');
          final start = int.parse(parts[0]);
          final end = min(int.parse(parts[1]), zipBytes.length - 1);
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${zipBytes.length}',
          );
          final slice = Uint8List.fromList(zipBytes.sublist(start, end + 1));
          final trueCrc = Crc32.hex(slice);

          // Fault #1: simulate sudden 4G drop (truncated response) on chunk 1!
          if (start == 65536 && !droppedChunk1Once) {
            droppedChunk1Once = true;
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set('X-Chunk-CRC32', trueCrc);
            req.response.add(slice.sublist(0, 12000)); // truncated!
            await req.response.close();
            return;
          }

          // Fault #2: simulate bit-flip corruption on chunk 2!
          if (start == 131072 && !corruptedChunk2Once) {
            corruptedChunk2Once = true;
            final damaged = Uint8List.fromList(slice);
            damaged[100] ^= 0xFF; // corrupt byte!
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.contentLength = damaged.length;
            req.response.headers.set('X-Chunk-CRC32', trueCrc);
            req.response.add(damaged);
            await req.response.close();
            return;
          }

          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.contentLength = slice.length;
          req.response.headers.set(
            'Content-Range',
            'bytes $start-$end/${zipBytes.length}',
          );
          req.response.headers.set('X-Chunk-CRC32', trueCrc);
          req.response.add(slice);
          await req.response.close();
          return;
        }
      });

      final manager = ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 5,
        retryBaseDelay: const Duration(milliseconds: 20),
      );

      final result = await manager.download(
        id: 'test_zip',
        url: 'http://127.0.0.1:${server.port}/TurboDrop-Test.zip',
        destinationDir: tempDir.path,
        fileName: 'TurboDrop-Test.zip',
        expectedShaOrCrc32: expectedFullCrc,
      );

      expect(result.state, DownloadState.completed);
      expect(result.zipArchiveVerified, isTrue);
      expect(result.crc32Hex, expectedFullCrc);
      expect(result.repairedChunks, greaterThanOrEqualTo(2));
      expect(result.retriesCount, greaterThanOrEqualTo(2));

      final outFile = File(result.finalPath);
      expect(await outFile.exists(), isTrue);
      expect(await outFile.readAsBytes(), equals(zipBytes));
      // Atomic staging artifacts must be cleaned up on commit.
      expect(await File('${result.finalPath}.tdpart').exists(), isFalse);
      expect(await File('${result.finalPath}.tdmeta.json').exists(), isFalse);
    },
  );

  test(
    'resume manifest is rejected when the source URL changes and validators are absent',
    () async {
      final zipBytes = buildValidTestZip(512 * 1024);
      final tempDir = await Directory.systemTemp.createTemp('td_source_identity_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      var failResourceAOnce = true;
      var resourceBFirstRangeRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        // Deliberately omit ETag and Last-Modified on both HEAD and GET.
        if (req.method == 'HEAD') {
          req.response.contentLength = zipBytes.length;
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }

        final range = req.headers.value(HttpHeaders.rangeHeader)!;
        final bounds = range.substring(6).split('-');
        final start = int.parse(bounds[0]);
        final end = int.parse(bounds[1]);

        if (req.uri.path == '/resource-a' &&
            start == 64 * 1024 &&
            failResourceAOnce) {
          failResourceAOnce = false;
          req.response.statusCode = HttpStatus.serviceUnavailable;
          await req.response.close();
          return;
        }
        if (req.uri.path == '/resource-b' && start == 0) {
          resourceBFirstRangeRequests++;
        }

        final bytes = Uint8List.fromList(zipBytes.sublist(start, end + 1));
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${zipBytes.length}',
        );
        req.response.headers.set('X-Chunk-CRC32', Crc32.hex(bytes));
        req.response.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
      });

      final baseUrl = 'http://127.0.0.1:${server.port}';
      final first = await ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 1,
        maxParallelChunks: 1,
      ).download(
        id: 'source-identity',
        url: '$baseUrl/resource-a?token=secret-a',
        destinationDir: tempDir.path,
        fileName: 'same-name.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );
      expect(first.state, DownloadState.failed);
      final firstManifest = File('${first.finalPath}.tdmeta.json');
      expect(await firstManifest.exists(), isTrue);
      expect(await firstManifest.readAsString(), isNot(contains('secret-a')));

      final resumed = await ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 2,
        maxParallelChunks: 1,
      ).download(
        id: 'source-identity',
        url: '$baseUrl/resource-b?token=secret-b',
        destinationDir: tempDir.path,
        fileName: 'same-name.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );

      expect(resumed.state, DownloadState.completed);
      expect(resourceBFirstRangeRequests, 1);
      expect(await File(resumed.finalPath).readAsBytes(), equals(zipBytes));
    },
  );

  test(
    'resume manifest is rejected when the server validator changes',
    () async {
      final zipBytes = buildValidTestZip(512 * 1024);
      final tempDir = await Directory.systemTemp.createTemp('td_etag_change_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      var etag = '"resource-v1"';
      var failSecondChunkOnce = true;
      var firstRangeRequests = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.headers.set(HttpHeaders.etagHeader, etag);
        if (req.method == 'HEAD') {
          req.response.contentLength = zipBytes.length;
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }

        final range = req.headers.value(HttpHeaders.rangeHeader)!;
        final bounds = range.substring(6).split('-');
        final start = int.parse(bounds[0]);
        final end = int.parse(bounds[1]);
        if (start == 0) firstRangeRequests++;
        if (start == 64 * 1024 && failSecondChunkOnce) {
          failSecondChunkOnce = false;
          req.response.statusCode = HttpStatus.serviceUnavailable;
          await req.response.close();
          return;
        }

        final bytes = Uint8List.fromList(zipBytes.sublist(start, end + 1));
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${zipBytes.length}',
        );
        req.response.headers.set('X-Chunk-CRC32', Crc32.hex(bytes));
        req.response.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/etag.zip';
      final first = await ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 1,
        maxParallelChunks: 1,
      ).download(
        id: 'etag-change',
        url: url,
        destinationDir: tempDir.path,
        fileName: 'etag.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );
      expect(first.state, DownloadState.failed);
      expect(firstRangeRequests, 1);

      etag = '"resource-v2"';
      final second = await ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 2,
        maxParallelChunks: 1,
      ).download(
        id: 'etag-change',
        url: url,
        destinationDir: tempDir.path,
        fileName: 'etag.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );

      expect(second.state, DownloadState.completed);
      expect(firstRangeRequests, 2);
      expect(await File(second.finalPath).readAsBytes(), equals(zipBytes));
    },
  );

  test(
    'ranged response must repeat the HEAD ETag before a chunk is accepted',
    () async {
      final zipBytes = buildValidTestZip(128 * 1024);
      final tempDir = await Directory.systemTemp.createTemp('td_missing_range_etag_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        if (req.method == 'HEAD') {
          req.response.headers.set(HttpHeaders.etagHeader, '"head-etag"');
          req.response.contentLength = zipBytes.length;
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }

        final range = req.headers.value(HttpHeaders.rangeHeader)!;
        final bounds = range.substring(6).split('-');
        final start = int.parse(bounds[0]);
        final end = int.parse(bounds[1]);
        final bytes = Uint8List.fromList(zipBytes.sublist(start, end + 1));
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${zipBytes.length}',
        );
        req.response.headers.set('X-Chunk-CRC32', Crc32.hex(bytes));
        req.response.contentLength = bytes.length;
        // Deliberately omit ETag from the range response.
        req.response.add(bytes);
        await req.response.close();
      });

      final result = await ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 1,
        maxParallelChunks: 1,
      ).download(
        id: 'missing-range-etag',
        url: 'http://127.0.0.1:${server.port}/missing-etag.zip',
        destinationDir: tempDir.path,
        fileName: 'missing-etag.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );

      expect(result.state, DownloadState.failed);
      final chunkFile = File(
        '${result.finalPath}.tdpart_chunks${Platform.pathSeparator}chunk_0.bin',
      );
      expect(await chunkFile.exists(), isFalse);
    },
  );

  test(
    'range response with an incorrect Content-Range is rejected before writing',
    () async {
      final zipBytes = buildValidTestZip(128 * 1024);
      final tempDir = await Directory.systemTemp.createTemp('td_bad_content_range_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.headers.set(HttpHeaders.etagHeader, '"range-etag"');
        if (req.method == 'HEAD') {
          req.response.contentLength = zipBytes.length;
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }

        final range = req.headers.value(HttpHeaders.rangeHeader)!;
        final bounds = range.substring(6).split('-');
        final start = int.parse(bounds[0]);
        final end = int.parse(bounds[1]);
        final bytes = Uint8List.fromList(zipBytes.sublist(start, end + 1));
        req.response.statusCode = HttpStatus.partialContent;
        // Wrong start byte: response body must never be written as chunk zero.
        req.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes ${start + 1}-$end/${zipBytes.length}',
        );
        req.response.headers.set('X-Chunk-CRC32', Crc32.hex(bytes));
        req.response.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
      });

      final result = await ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 1,
        maxParallelChunks: 1,
      ).download(
        id: 'bad-content-range',
        url: 'http://127.0.0.1:${server.port}/bad-range.zip',
        destinationDir: tempDir.path,
        fileName: 'bad-range.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );

      expect(result.state, DownloadState.failed);
      final chunkFile = File(
        '${result.finalPath}.tdpart_chunks${Platform.pathSeparator}chunk_0.bin',
      );
      expect(await chunkFile.exists(), isFalse);
    },
  );

  test(
    'ArchiveIntegrityValidator rejects truncated ZIP archive missing EOCD',
    () async {
      final zipBytes = buildValidTestZip(32 * 1024);
      final truncated = zipBytes.sublist(0, zipBytes.length - 40);
      final tempDir = await Directory.systemTemp.createTemp('td_corrupt_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final badZip = File('${tempDir.path}/broken.zip');
      await badZip.writeAsBytes(truncated, flush: true);

      final ok = await ArchiveIntegrityValidator.verifyFileIntegrity(badZip);
      expect(ok, isFalse);
    },
  );

  test(
    'ArchiveIntegrityValidator enforces ZIP structure for TurboDrop app bundles',
    () async {
      final zipBytes = buildValidTestZip(32 * 1024);
      final tempDir = await Directory.systemTemp.createTemp('td_app_bundle_zip_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      final validBundle = File('${tempDir.path}/valid.tdapp');
      await validBundle.writeAsBytes(zipBytes, flush: true);
      expect(await ArchiveIntegrityValidator.verifyFileIntegrity(validBundle), isTrue);

      final brokenBundle = File('${tempDir.path}/broken.tdapp');
      await brokenBundle.writeAsBytes(
        zipBytes.sublist(0, zipBytes.length - 40),
        flush: true,
      );
      expect(await ArchiveIntegrityValidator.verifyFileIntegrity(brokenBundle), isFalse);
    },
  );

  test(
    'Hyper-Turbo really runs at least 16 simultaneous verified Range lanes',
    () async {
      final zipBytes = buildValidTestZip(2 * 1024 * 1024);
      final tempDir = await Directory.systemTemp.createTemp('td_parallel_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      var active = 0;
      var peakActive = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.set(HttpHeaders.etagHeader, '"parallel-v1"');
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        if (req.method == 'HEAD') {
          req.response.headers.contentLength = zipBytes.length;
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }
        final range = req.headers.value(HttpHeaders.rangeHeader)!;
        final bounds = range.substring(6).split('-');
        final start = int.parse(bounds[0]);
        final end = int.parse(bounds[1]);
        active++;
        if (active > peakActive) peakActive = active;
        try {
          await Future<void>.delayed(const Duration(milliseconds: 80));
          final bytes = Uint8List.fromList(zipBytes.sublist(start, end + 1));
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set('Content-Range', 'bytes $start-$end/${zipBytes.length}');
          req.response.headers.set('X-Chunk-CRC32', Crc32.hex(bytes));
          req.response.headers.contentLength = bytes.length;
          req.response.add(bytes);
          await req.response.close();
        } finally {
          active--;
        }
      });

      final manager = ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 4,
        maxParallelChunks: 24,
      );
      final result = await manager.download(
        id: 'parallel-24',
        url: 'http://127.0.0.1:${server.port}/parallel.zip',
        destinationDir: tempDir.path,
        fileName: 'parallel.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );

      expect(result.state, DownloadState.completed);
      expect(peakActive, greaterThanOrEqualTo(16));
      expect(peakActive, lessThanOrEqualTo(24));
      expect(await File(result.finalPath).readAsBytes(), equals(zipBytes));
    },
  );

  test(
    'verified ZIP chunks survive a failed run and resume with a fresh manager instance',
    () async {
      final zipBytes = buildValidTestZip(1024 * 1024);
      final tempDir = await Directory.systemTemp.createTemp('td_restart_resume_test');
      addTearDown(() async {
        if (await tempDir.exists()) await tempDir.delete(recursive: true);
      });

      var failFirstRangeOnce = true;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) async {
        req.response.headers.set(HttpHeaders.etagHeader, '"resume-v1"');
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        if (req.method == 'HEAD') {
          req.response.headers.contentLength = zipBytes.length;
          req.response.statusCode = HttpStatus.ok;
          await req.response.close();
          return;
        }
        final range = req.headers.value(HttpHeaders.rangeHeader)!;
        final bounds = range.substring(6).split('-');
        final start = int.parse(bounds[0]);
        final end = int.parse(bounds[1]);
        if (start == 0 && failFirstRangeOnce) {
          failFirstRangeOnce = false;
          req.response.statusCode = HttpStatus.serviceUnavailable;
          await req.response.close();
          return;
        }
        final bytes = Uint8List.fromList(zipBytes.sublist(start, end + 1));
        req.response.statusCode = HttpStatus.partialContent;
        req.response.headers.set('Content-Range', 'bytes $start-$end/${zipBytes.length}');
        req.response.headers.set('X-Chunk-CRC32', Crc32.hex(bytes));
        req.response.headers.contentLength = bytes.length;
        req.response.add(bytes);
        await req.response.close();
      });

      final url = 'http://127.0.0.1:${server.port}/resume.zip';
      final first = await ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 1,
        maxParallelChunks: 16,
      ).download(
        id: 'restart-resume',
        url: url,
        destinationDir: tempDir.path,
        fileName: 'resume.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );
      expect(first.state, DownloadState.failed);
      expect(await File('${first.finalPath}.tdmeta.json').exists(), isTrue);

      // Simulate storage corruption after the app process exits. The manifest
      // still marks this chunk complete, but resume must detect the CRC mismatch
      // and fetch it again rather than trusting stale checkpoint metadata.
      final manifestFile = File('${first.finalPath}.tdmeta.json');
      final manifest =
          jsonDecode(await manifestFile.readAsString()) as Map<String, dynamic>;
      final checkpoints = manifest['chunks'] as List<dynamic>;
      final completed = checkpoints
          .map((entry) => entry as Map<String, dynamic>)
          .where((entry) => entry['completed'] == true)
          .toList();
      expect(completed, isNotEmpty);

      // Damage a chunk that the persisted manifest explicitly marks complete.
      final damagedIndex = completed.first['index'] as int;
      final damagedChunk = File(
        '${first.finalPath}.tdpart_chunks${Platform.pathSeparator}chunk_$damagedIndex.bin',
      );
      expect(await damagedChunk.exists(), isTrue);
      final damagedBytes = await damagedChunk.readAsBytes();
      damagedBytes[0] ^= 0xFF;
      await damagedChunk.writeAsBytes(damagedBytes, flush: true);

      final resumed = await ResilientDownloadManager(
        chunkSizeBytes: 64 * 1024,
        maxRetriesPerChunk: 4,
        maxParallelChunks: 16,
      ).download(
        id: 'restart-resume',
        url: url,
        destinationDir: tempDir.path,
        fileName: 'resume.zip',
        expectedShaOrCrc32: Crc32.hex(zipBytes),
      );
      expect(resumed.state, DownloadState.completed);
      expect(resumed.repairedChunks, greaterThanOrEqualTo(1));
      expect(await File(resumed.finalPath).readAsBytes(), equals(zipBytes));
      expect(await File('${resumed.finalPath}.tdmeta.json').exists(), isFalse);
    },
  );

}
