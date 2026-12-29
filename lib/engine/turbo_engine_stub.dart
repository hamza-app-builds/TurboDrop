import 'dart:async';

import '../core/models.dart';
import 'multi_recipient_scheduler.dart';
import 'turbo_engine.dart';

abstract class TurboEnginePlatform {
  Stream<PeerDevice> get onPeerDiscovered;
  Stream<IncomingWebFile> get onIncomingWebFile;
  Stream<RealTransferProgress> get onIncomingProgress;
  Stream<IncomingTransferSession> get onIncomingSession;

  String get sessionToken;

  void setTransferPaused(String transferId, bool paused);
  void setWebLaneLimit(int lanes);
  bool isTransferPaused(String transferId);
  void cancelTransfer(String transferId);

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

  Future<List<PeerDevice>> scanLanPeers({required String deviceName});

  Future<PeerDevice?> probePeerByIp(
    String ip, {
    int port = 53318,
    String sessionToken = '',
  });

  Future<String?> redeemPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
    String claimId = '',
  });

  Future<PairingRedeemResult> redeemPairingTicketDetailed(
    String ip, {
    int port = 53318,
    required String ticket,
    required String claimId,
  });

  Future<bool> confirmPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
    required String claimId,
  });

  Future<bool> notifySessionStart({
    required PeerDevice peer,
    required String sessionId,
    required String senderName,
    required List<SessionManifestFile> files,
  });

  Future<RealSendResult> sendRealFileToPeer({
    required PeerDevice peer,
    required String filePath,
    required String fileName,
    required String senderName,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    MultiRecipientChunkDispatcher? scheduleChunk,
    String? schedulerSessionId,
    String? transferIdOverride,
  });

  Future<SmallFileBatchResult> sendSmallFilesBatchToPeer({
    required PeerDevice peer,
    required List<SmallFileBatchInput> files,
    required String senderName,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(SmallFileBatchInput file, RealTransferProgress progress)?
    onFileProgress,
  });

  Map<String, int> get debugRequestCounts;

  Future<int> pullQueuedFilesFromPeer({
    required PeerDevice peer,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    void Function(List<SessionManifestFile> manifest)? onManifestLoaded,
  });

  Future<void> dispose();
}

TurboEnginePlatform createTurboEnginePlatform() => _StubEngine();

class _StubEngine implements TurboEnginePlatform {
  final _peers = StreamController<PeerDevice>.broadcast();
  final _files = StreamController<IncomingWebFile>.broadcast();
  final _inProgress = StreamController<RealTransferProgress>.broadcast();
  final _sessions = StreamController<IncomingTransferSession>.broadcast();
  final Set<String> _paused = {};
  final Set<String> _cancelled = {};

  @override
  Stream<PeerDevice> get onPeerDiscovered => _peers.stream;

  @override
  Stream<IncomingWebFile> get onIncomingWebFile => _files.stream;

  @override
  Stream<RealTransferProgress> get onIncomingProgress => _inProgress.stream;

  @override
  Stream<IncomingTransferSession> get onIncomingSession => _sessions.stream;

  @override
  String get sessionToken => '';

  @override
  @override
  void setWebLaneLimit(int lanes) {}

  @override
  void setTransferPaused(String transferId, bool paused) {
    if (paused) {
      _paused.add(transferId);
    } else {
      _paused.remove(transferId);
    }
  }

  @override
  bool isTransferPaused(String transferId) => _paused.contains(transferId);

  @override
  void cancelTransfer(String transferId) {
    _cancelled.add(transferId);
    _paused.remove(transferId);
  }

  @override
  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int preferredPort = 53318,
  }) async {
    return WebDropStatus(
      isRunning: false,
      url: '',
      localIp: '',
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
  Future<PeerDevice?> probePeerByIp(
    String ip, {
    int port = 53318,
    String sessionToken = '',
  }) async => null;

  @override
  Future<String?> redeemPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
    String claimId = '',
  }) async => null;

  @override
  Future<PairingRedeemResult> redeemPairingTicketDetailed(
    String ip, {
    int port = 53318,
    required String ticket,
    required String claimId,
  }) async =>
      const PairingRedeemResult(failure: PairingRedeemFailure.unreachable);

  @override
  Future<bool> confirmPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
    required String claimId,
  }) async => false;

  @override
  Future<bool> notifySessionStart({
    required PeerDevice peer,
    required String sessionId,
    required String senderName,
    required List<SessionManifestFile> files,
  }) async => false;

  @override
  Future<RealSendResult> sendRealFileToPeer({
    required PeerDevice peer,
    required String filePath,
    required String fileName,
    required String senderName,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    MultiRecipientChunkDispatcher? scheduleChunk,
    String? schedulerSessionId,
    String? transferIdOverride,
  }) async {
    return const RealSendResult(
      success: false,
      errorMessage: 'Native socket I/O unavailable on this platform',
    );
  }

  @override
  Future<SmallFileBatchResult> sendSmallFilesBatchToPeer({
    required PeerDevice peer,
    required List<SmallFileBatchInput> files,
    required String senderName,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(SmallFileBatchInput file, RealTransferProgress progress)?
    onFileProgress,
  }) async {
    return SmallFileBatchResult(
      results: files
          .map(
            (f) => SmallFileBatchFileResult(
              input: f,
              success: false,
              errorMessage: 'Native socket I/O unavailable on this platform',
            ),
          )
          .toList(),
    );
  }

  @override
  Map<String, int> get debugRequestCounts => const {};

  @override
  Future<int> pullQueuedFilesFromPeer({
    required PeerDevice peer,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    void Function(List<SessionManifestFile> manifest)? onManifestLoaded,
  }) async => 0;

  @override
  Future<void> dispose() async {
    await _peers.close();
    await _files.close();
    await _inProgress.close();
    await _sessions.close();
  }
}
