import 'dart:async';
import '../core/models.dart';
import 'turbo_engine.dart';

abstract class TurboEnginePlatform {
  Stream<PeerDevice> get onPeerDiscovered;
  Stream<IncomingWebFile> get onIncomingWebFile;

  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
  });

  Future<void> updateDestinationFolder(String path);

  Future<void> setSharedSendQueue(List<String> filePaths);

  Future<void> broadcastDiscoveryPing({
    required String deviceName,
    required CompatMode mode,
  });

  Future<void> dispose();
}

TurboEnginePlatform createTurboEnginePlatform() => _StubEngine();

class _StubEngine implements TurboEnginePlatform {
  final _peers = StreamController<PeerDevice>.broadcast();
  final _files = StreamController<IncomingWebFile>.broadcast();

  @override
  Stream<PeerDevice> get onPeerDiscovered => _peers.stream;

  @override
  Stream<IncomingWebFile> get onIncomingWebFile => _files.stream;

  @override
  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
  }) async {
    return const WebDropStatus(
      isRunning: false,
      url: 'http://192.168.1.42:53318',
      localIp: '192.168.1.42',
      port: 53318,
      receivedFilesCount: 0,
    );
  }

  @override
  Future<void> updateDestinationFolder(String path) async {}

  @override
  Future<void> setSharedSendQueue(List<String> filePaths) async {}

  @override
  Future<void> broadcastDiscoveryPing({
    required String deviceName,
    required CompatMode mode,
  }) async {}

  @override
  Future<void> dispose() async {
    await _peers.close();
    await _files.close();
  }
}
