import 'dart:async';
import '../core/models.dart';
import 'turbo_engine.dart';
import 'turbo_engine_stub.dart';

TurboEnginePlatform createTurboEnginePlatform() => _WebTurboEngine();

class _WebTurboEngine implements TurboEnginePlatform {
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
      isRunning: true,
      url: 'https://turbodrop.local:53318/web-drop',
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
