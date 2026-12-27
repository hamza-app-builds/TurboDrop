import 'dart:async';
import '../core/models.dart';
import 'turbo_engine.dart';

abstract class TurboEnginePlatform {
  Stream<PeerDevice> get onPeerDiscovered;
  Stream<IncomingWebFile> get onIncomingWebFile;
  Stream<RealTransferProgress> get onIncomingProgress;

  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int preferredPort = 53318,
  });

  Future<void> updateDestinationFolder(String path);

  Future<void> setReceiveMode(bool ready);

  Future<void> setSharedSendQueue(List<String> filePaths);

  Future<void> broadcastDiscoveryPing({
    required String deviceName,
    required CompatMode mode,
  });

  /// Actively scans the local Wi-Fi/Hotspot subnet for real TurboDrop devices
  /// (works even on routers/hotspots that block UDP broadcast).
  Future<List<PeerDevice>> scanLanPeers({required String deviceName});

  /// Directly probes a peer by IP (and optional port) to pair immediately.
  Future<PeerDevice?> probePeerByIp(String ip, {int port = 53318});

  /// Sends a REAL file from disk to a discovered peer over HTTP chunked transfer
  /// with per-chunk CRC32 verification and real live progress callbacks.
  Future<RealSendResult> sendRealFileToPeer({
    required PeerDevice peer,
    required String filePath,
    required String fileName,
    required String senderName,
    required SpeedProfile speedProfile,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
  });

  /// Pulls all queued files staged on a Sender peer (used when the Receiver
  /// scans the Sender's QR code for bi-directional pairing!).
  Future<int> pullQueuedFilesFromPeer({
    required PeerDevice peer,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
  });

  Future<void> dispose();
}

TurboEnginePlatform createTurboEnginePlatform() => _StubEngine();

class _StubEngine implements TurboEnginePlatform {
  final _peers = StreamController<PeerDevice>.broadcast();
  final _files = StreamController<IncomingWebFile>.broadcast();
  final _inProgress = StreamController<RealTransferProgress>.broadcast();

  @override
  Stream<PeerDevice> get onPeerDiscovered => _peers.stream;

  @override
  Stream<IncomingWebFile> get onIncomingWebFile => _files.stream;

  @override
  Stream<RealTransferProgress> get onIncomingProgress => _inProgress.stream;

  @override
  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int preferredPort = 53318,
  }) async {
    return WebDropStatus(
      isRunning: false,
      url: 'http://127.0.0.1:$preferredPort',
      localIp: '127.0.0.1',
      port: preferredPort,
      receivedFilesCount: 0,
    );
  }

  @override
  Future<void> updateDestinationFolder(String path) async {}

  @override
  Future<void> setReceiveMode(bool ready) async {}

  @override
  Future<void> setSharedSendQueue(List<String> filePaths) async {}

  @override
  Future<void> broadcastDiscoveryPing({
    required String deviceName,
    required CompatMode mode,
  }) async {}

  @override
  Future<List<PeerDevice>> scanLanPeers({required String deviceName}) async =>
      const [];

  @override
  Future<PeerDevice?> probePeerByIp(String ip, {int port = 53318}) async =>
      null;

  @override
  Future<RealSendResult> sendRealFileToPeer({
    required PeerDevice peer,
    required String filePath,
    required String fileName,
    required String senderName,
    required SpeedProfile speedProfile,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
  }) async {
    return const RealSendResult(
      success: false,
      errorMessage: 'Native socket I/O unavailable on this platform',
    );
  }

  @override
  Future<int> pullQueuedFilesFromPeer({
    required PeerDevice peer,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
  }) async => 0;

  @override
  Future<void> dispose() async {
    await _peers.close();
    await _files.close();
    await _inProgress.close();
  }
}
