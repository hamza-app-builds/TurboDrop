import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

Future<String> _sha256(File file) async {
  final digest = await Sha256().hash(await file.readAsBytes());
  return digest.bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

void main() {
  test('five queued videos pull completely with per-file hash and speed measurement', () async {
    final root = await Directory.systemTemp.createTemp('td_five_pull');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final senderDir = Directory('${root.path}/sender')..createSync();
    final receiverDir = Directory('${root.path}/receiver')..createSync();
    final sources = <File>[];
    final sizes = <int>[
      7 * 1024 * 1024 + 123,
      5 * 1024 * 1024 + 456,
      3 * 1024 * 1024 + 789,
      2 * 1024 * 1024 + 321,
      1024 * 1024 + 654,
    ];
    for (var i = 0; i < sizes.length; i++) {
      final bytes = Uint8List(sizes[i]);
      for (var j = 0; j < bytes.length; j++) {
        bytes[j] = (j * 31 + i * 17 + (j >> 8)) & 0xff;
      }
      final file = File('${senderDir.path}/video_${i + 1}.mp4');
      await file.writeAsBytes(bytes, flush: true);
      sources.add(file);
    }

    final sender = TurboEngine();
    final receiver = TurboEngine();
    addTearDown(sender.dispose);
    addTearDown(receiver.dispose);
    final status = await sender.startLocalServer(
      deviceName: 'Five Sender',
      destinationFolder: senderDir.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    await sender.setSharedSendQueue(sources.map((f) => f.path).toList());
    await receiver.startLocalServer(
      deviceName: 'Five Receiver',
      destinationFolder: receiverDir.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    final peer = PeerDevice(
      id: 'five-sender',
      name: 'Five Sender',
      platform: DevicePlatformKind.android,
      ip: '127.0.0.1',
      port: status.port,
      protocolLabel: 'TurboDrop',
      linkBand: 'LAN',
      estimatedMbps: 0,
      sessionToken: status.sessionToken,
      maxParallelStreams: 6,
    );
    final progress = <RealTransferProgress>[];
    final manifestAt = Stopwatch()..start();
    int? manifestMs;
    int? firstByteMs;
    final totalBytes = sizes.fold<int>(0, (a, b) => a + b);
    final pulled = await receiver
        .pullQueuedFilesFromPeer(
          peer: peer,
          destinationFolder: receiverDir.path,
          speedProfile: SpeedProfile.hyperTurbo,
          maxParallelStreams: 6,
          onManifestLoaded: (_) => manifestMs = manifestAt.elapsedMilliseconds,
          onProgress: (event) {
            if (firstByteMs == null && event.transferredBytes > 0) {
              firstByteMs = manifestAt.elapsedMilliseconds;
            }
            progress.add(event);
          },
        )
        .timeout(const Duration(seconds: 60));
    manifestAt.stop();
    final seconds = manifestAt.elapsedMilliseconds / 1000;
    // ignore: avoid_print
    print(
      'FIVE_PULL totalBytes=$totalBytes elapsedMs=${manifestAt.elapsedMilliseconds} '
      'manifestMs=$manifestMs firstByteMs=$firstByteMs '
      'speedMiBps=${(totalBytes / 1048576 / seconds).toStringAsFixed(2)}',
    );
    expect(pulled, 5);
    expect(manifestMs, isNotNull);
    expect(firstByteMs, isNotNull);
    for (final source in sources) {
      final saved = File('${receiverDir.path}/${source.uri.pathSegments.last}');
      expect(await saved.exists(), isTrue, reason: saved.path);
      expect(await _sha256(saved), await _sha256(source));
      expect(
        progress.any(
          (event) =>
              event.fileName == source.uri.pathSegments.last && event.completed,
        ),
        isTrue,
      );
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('five pushed videos complete sequentially with per-file hash and speed measurement', () async {
    final root = await Directory.systemTemp.createTemp('td_five_push');
    addTearDown(() async {
      if (await root.exists()) await root.delete(recursive: true);
    });
    final senderDir = Directory('${root.path}/sender')..createSync();
    final receiverDir = Directory('${root.path}/receiver')..createSync();
    final sources = <File>[];
    for (var i = 0; i < 5; i++) {
      final size = (i + 2) * 1024 * 1024 + i * 977;
      final bytes = Uint8List(size);
      for (var j = 0; j < size; j++) {
        bytes[j] = (j * 37 + i * 11 + (j >> 7)) & 0xff;
      }
      final file = File('${senderDir.path}/push_${i + 1}.mp4');
      await file.writeAsBytes(bytes, flush: true);
      sources.add(file);
    }
    final sender = TurboEngine();
    final receiver = TurboEngine();
    addTearDown(sender.dispose);
    addTearDown(receiver.dispose);
    await sender.startLocalServer(
      deviceName: 'Push Sender',
      destinationFolder: senderDir.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    final status = await receiver.startLocalServer(
      deviceName: 'Push Receiver',
      destinationFolder: receiverDir.path,
      speedProfile: SpeedProfile.hyperTurbo,
      preferredPort: 0,
    );
    final peer = PeerDevice(
      id: 'push-receiver',
      name: 'Push Receiver',
      platform: DevicePlatformKind.android,
      ip: '127.0.0.1',
      port: status.port,
      protocolLabel: 'TurboDrop',
      linkBand: 'LAN',
      estimatedMbps: 0,
      sessionToken: status.sessionToken,
      maxParallelStreams: 6,
    );
    final progress = <RealTransferProgress>[];
    final watch = Stopwatch()..start();
    var succeeded = 0;
    for (final source in sources) {
      final result = await sender
          .sendRealFileToPeer(
            peer: peer,
            filePath: source.path,
            fileName: source.uri.pathSegments.last,
            senderName: 'Push Sender',
            speedProfile: SpeedProfile.hyperTurbo,
            maxParallelStreams: 6,
            onProgress: progress.add,
          )
          .timeout(const Duration(seconds: 60));
      expect(result.success, isTrue, reason: result.errorMessage);
      succeeded++;
    }
    watch.stop();
    final totalBytes = sources.fold<int>(
      0,
      (sum, file) => sum + file.lengthSync(),
    );
    // ignore: avoid_print
    print(
      'FIVE_PUSH totalBytes=$totalBytes elapsedMs=${watch.elapsedMilliseconds} '
      'speedMiBps=${(totalBytes / 1048576 / (watch.elapsedMilliseconds / 1000)).toStringAsFixed(2)}',
    );
    expect(succeeded, 5);
    for (final source in sources) {
      final saved = File('${receiverDir.path}/${source.uri.pathSegments.last}');
      expect(await _sha256(saved), await _sha256(source));
      expect(
        progress.any(
          (event) =>
              event.fileName == source.uri.pathSegments.last &&
              event.completed &&
              event.isOutgoing,
        ),
        isTrue,
      );
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'one large file pull completes with hash and speed measurement',
    () async {
      final root = await Directory.systemTemp.createTemp('td_large_pull');
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final senderDir = Directory('${root.path}/sender')..createSync();
      final receiverDir = Directory('${root.path}/receiver')..createSync();
      const size = 48 * 1024 * 1024 + 12345;
      final bytes = Uint8List(size);
      for (var j = 0; j < size; j++) {
        bytes[j] = (j * 29 + (j >> 9)) & 0xff;
      }
      final source = File('${senderDir.path}/large.mp4');
      await source.writeAsBytes(bytes, flush: true);
      final sender = TurboEngine();
      final receiver = TurboEngine();
      addTearDown(sender.dispose);
      addTearDown(receiver.dispose);
      final status = await sender.startLocalServer(
        deviceName: 'Large Sender',
        destinationFolder: senderDir.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );
      await sender.setSharedSendQueue([source.path]);
      await receiver.startLocalServer(
        deviceName: 'Large Receiver',
        destinationFolder: receiverDir.path,
        speedProfile: SpeedProfile.hyperTurbo,
        preferredPort: 0,
      );
      final peer = PeerDevice(
        id: 'large-sender',
        name: 'Large Sender',
        platform: DevicePlatformKind.android,
        ip: '127.0.0.1',
        port: status.port,
        protocolLabel: 'TurboDrop',
        linkBand: 'LAN',
        estimatedMbps: 0,
        sessionToken: status.sessionToken,
        maxParallelStreams: 20,
      );
      final watch = Stopwatch()..start();
      final pulled = await receiver
          .pullQueuedFilesFromPeer(
            peer: peer,
            destinationFolder: receiverDir.path,
            speedProfile: SpeedProfile.hyperTurbo,
            maxParallelStreams: 6,
          )
          .timeout(const Duration(seconds: 90));
      watch.stop();
      // ignore: avoid_print
      print(
        'LARGE_PULL totalBytes=$size elapsedMs=${watch.elapsedMilliseconds} '
        'speedMiBps=${(size / 1048576 / (watch.elapsedMilliseconds / 1000)).toStringAsFixed(2)}',
      );
      expect(pulled, 1);
      expect(
        await _sha256(File('${receiverDir.path}/large.mp4')),
        await _sha256(source),
      );
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
