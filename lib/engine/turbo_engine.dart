import 'dart:async';

import '../core/models.dart';
import 'multi_recipient_scheduler.dart';
import 'turbo_engine_stub.dart';
import 'turbo_engine_stub.dart'
    if (dart.library.io) 'turbo_engine_io.dart'
    if (dart.library.js_interop) 'turbo_engine_web.dart'
    as impl;

class WebDropStatus {
  const WebDropStatus({
    required this.isRunning,
    required this.url,
    required this.localIp,
    required this.port,
    required this.receivedFilesCount,
    this.localIps = const [],
    this.sessionToken = '',
    this.pairingTicket = '',
  });

  final bool isRunning;
  final String url;
  final String localIp;

  /// Ranked advertisable LAN/hotspot addresses; never loopback.
  final List<String> localIps;
  final int port;
  final int receivedFilesCount;
  final String sessionToken;
  final String pairingTicket;

  String get iphoneBridgeUrl => localIp.isEmpty
      ? ''
      : pairingTicket.isEmpty
      ? 'http://$localIp:$port/ios'
      : 'http://$localIp:$port/ios?ticket=$pairingTicket';
}

class IncomingWebFile {
  const IncomingWebFile({
    required this.fileName,
    required this.sizeBytes,
    required this.savedPath,
    required this.checksumHex,
    this.senderName = 'Nearby Device',
    this.vaultToVault = false,
  });

  final String fileName;
  final int sizeBytes;
  final String savedPath;
  final String checksumHex;
  final String senderName;
  final bool vaultToVault;
}

class RealTransferProgress {
  const RealTransferProgress({
    required this.transferId,
    required this.fileName,
    required this.peerName,
    this.peerId = '',
    required this.transferredBytes,
    required this.totalBytes,
    required this.speedMBps,
    required this.activeStreams,
    required this.isOutgoing,
    required this.completed,
    this.paused = false,
    this.failed = false,
    this.errorMessage,
    this.isEncrypted = false,
  });

  final String transferId;
  final String fileName;
  final String peerName;
  final String peerId;
  final int transferredBytes;
  final int totalBytes;
  final double speedMBps;
  final int activeStreams;
  final bool isOutgoing;
  final bool completed;
  final bool paused;
  final bool failed;
  final String? errorMessage;
  final bool isEncrypted;

  double get progress =>
      totalBytes <= 0 ? 0.0 : (transferredBytes / totalBytes).clamp(0.0, 1.0);
}

class RealSendResult {
  const RealSendResult({
    required this.success,
    this.bytesSent = 0,
    this.crc32Hex = '',
    this.avgSpeedMBps = 0,
    this.errorMessage,
  });

  final bool success;
  final int bytesSent;
  final String crc32Hex;
  final double avgSpeedMBps;
  final String? errorMessage;
}

/// One small file queued for batched sending (T4). Files above
/// SmallFileBatchLimits.smallFileMaxBytes are reported as per-file
/// failures by the batch sender; route them through sendRealFileToPeer.
class SmallFileBatchInput {
  const SmallFileBatchInput({required this.filePath, required this.fileName});

  final String filePath;
  final String fileName;
}

/// Per-file outcome of a batched send: verification and resume are
/// per file, so one failure never masks its batch mates.
class SmallFileBatchFileResult {
  const SmallFileBatchFileResult({
    required this.input,
    required this.success,
    this.uploadId = '',
    this.bytesSent = 0,
    this.crc32Hex = '',
    this.alreadyCommitted = false,
    this.errorMessage,
  });

  final SmallFileBatchInput input;
  final bool success;
  final String uploadId;
  final int bytesSent;
  final String crc32Hex;

  /// Receiver already held a verified copy (resume); no body was resent.
  final bool alreadyCommitted;
  final String? errorMessage;
}

/// Aggregate outcome of one batched send, including the HTTP request
/// count so callers/tests can prove the request reduction.
class SmallFileBatchResult {
  const SmallFileBatchResult({
    required this.results,
    this.requestsUsed = 0,
    this.batchesUsed = 0,
    this.resumedCount = 0,
    this.usedLegacyFallback = false,
  });

  final List<SmallFileBatchFileResult> results;

  /// HTTP requests issued by the batch sender (session + status +
  /// batch uploads + retries + close), or the legacy per-file count
  /// when [usedLegacyFallback] is true.
  final int requestsUsed;
  final int batchesUsed;

  /// Files skipped because the receiver already held a verified copy.
  final int resumedCount;

  /// True when the receiver predates batching and files went one by one.
  final bool usedLegacyFallback;

  int get successCount => results.where((r) => r.success).length;
  bool get allSucceeded => results.every((r) => r.success);
}

/// Why a QR ticket redemption did not return a session token.
///
/// [unreachable] is transient (hotspot DHCP/routing still settling, lost
/// response): the same ticket may be retried with the same claim id.
/// [ticketRejected] is final for that ticket (expired, already claimed by
/// another device, or already confirmed): only a fresh QR helps.
enum PairingRedeemFailure { unreachable, ticketRejected, rateLimited, invalid }

class PairingRedeemResult {
  const PairingRedeemResult({this.sessionToken, this.failure});

  final String? sessionToken;
  final PairingRedeemFailure? failure;

  bool get ok => sessionToken != null && sessionToken!.isNotEmpty;
}

class SessionManifestFile {
  const SessionManifestFile({
    required this.fileName,
    required this.sizeBytes,
    this.category = 'File',
    this.localPath,
  });

  final String fileName;
  final int sizeBytes;
  final String category;
  final String? localPath;
}

class IncomingTransferSession {
  const IncomingTransferSession({
    required this.sessionId,
    required this.peerName,
    required this.files,
  });

  final String sessionId;
  final String peerName;
  final List<SessionManifestFile> files;
}

/// Real cross-platform Hyper-Turbo P2P, Android ↔ iPhone & Web Drop engine facade.
class TurboEngine {
  TurboEngine() : _delegate = impl.createTurboEnginePlatform();

  final TurboEnginePlatform _delegate;

  Stream<PeerDevice> get onPeerDiscovered => _delegate.onPeerDiscovered;
  Stream<IncomingWebFile> get onIncomingWebFile => _delegate.onIncomingWebFile;
  Stream<RealTransferProgress> get onIncomingProgress =>
      _delegate.onIncomingProgress;
  Stream<IncomingTransferSession> get onIncomingSession =>
      _delegate.onIncomingSession;

  String get sessionToken => _delegate.sessionToken;

  void setTransferPaused(String transferId, bool paused) =>
      _delegate.setTransferPaused(transferId, paused);

  /// TD-011: browser (Safari/Web Drop) concurrency follows the same lane
  /// preference as native transfers instead of a hardcoded 20.
  void setWebLaneLimit(int lanes) => _delegate.setWebLaneLimit(lanes);

  bool isTransferPaused(String transferId) =>
      _delegate.isTransferPaused(transferId);

  void cancelTransfer(String transferId) =>
      _delegate.cancelTransfer(transferId);

  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int preferredPort = 53318,
  }) {
    return _delegate.startLocalServer(
      deviceName: deviceName,
      destinationFolder: destinationFolder,
      speedProfile: speedProfile,
      preferredPort: preferredPort,
    );
  }

  Future<void> updateDestinationFolder(String path) =>
      _delegate.updateDestinationFolder(path);

  Future<void> setReceiveMode(bool ready) => _delegate.setReceiveMode(ready);

  Future<void> setSharedSendQueue(List<String> filePaths) =>
      _delegate.setSharedSendQueue(filePaths);

  Future<void> broadcastDiscoveryPing({
    required String deviceName,
    required CompatMode mode,
  }) => _delegate.broadcastDiscoveryPing(deviceName: deviceName, mode: mode);

  Future<List<PeerDevice>> scanLanPeers({required String deviceName}) =>
      _delegate.scanLanPeers(deviceName: deviceName);

  Future<PeerDevice?> probePeerByIp(
    String ip, {
    int port = 53318,
    String sessionToken = '',
  }) => _delegate.probePeerByIp(ip, port: port, sessionToken: sessionToken);

  Future<String?> redeemPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
    String claimId = '',
  }) => _delegate.redeemPairingTicket(
    ip,
    port: port,
    ticket: ticket,
    claimId: claimId,
  );

  /// Redeem with a caller-stable [claimId] so transient failures can be
  /// retried idempotently; see PairingTicketAuthority.claimBootstrap.
  Future<PairingRedeemResult> redeemPairingTicketDetailed(
    String ip, {
    int port = 53318,
    required String ticket,
    required String claimId,
  }) => _delegate.redeemPairingTicketDetailed(
    ip,
    port: port,
    ticket: ticket,
    claimId: claimId,
  );

  /// Finalize a claimed ticket after the authenticated handshake probe
  /// succeeded. Failure is non-fatal: the claim stays locked to this
  /// device and expires on its own.
  Future<bool> confirmPairingTicket(
    String ip, {
    int port = 53318,
    required String ticket,
    required String claimId,
  }) => _delegate.confirmPairingTicket(
    ip,
    port: port,
    ticket: ticket,
    claimId: claimId,
  );

  Future<bool> notifySessionStart({
    required PeerDevice peer,
    required String sessionId,
    required String senderName,
    required List<SessionManifestFile> files,
  }) => _delegate.notifySessionStart(
    peer: peer,
    sessionId: sessionId,
    senderName: senderName,
    files: files,
  );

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
  }) => _delegate.sendRealFileToPeer(
    peer: peer,
    filePath: filePath,
    fileName: fileName,
    senderName: senderName,
    speedProfile: speedProfile,
    maxParallelStreams: maxParallelStreams,
    vaultToVault: vaultToVault,
    onProgress: onProgress,
    scheduleChunk: scheduleChunk,
    schedulerSessionId: schedulerSessionId,
    transferIdOverride: transferIdOverride,
  );

  /// Sends many small files in a few batched requests (T4): one secure
  /// session + one resume-status request + one request per batch of up
  /// to 64 files / 4 MiB, instead of ~4 requests per file. Per-file
  /// CRC verification, receipts and resume are preserved.
  Future<SmallFileBatchResult> sendSmallFilesBatchToPeer({
    required PeerDevice peer,
    required List<SmallFileBatchInput> files,
    required String senderName,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(SmallFileBatchInput file, RealTransferProgress progress)?
    onFileProgress,
  }) => _delegate.sendSmallFilesBatchToPeer(
    peer: peer,
    files: files,
    senderName: senderName,
    speedProfile: speedProfile,
    maxParallelStreams: maxParallelStreams,
    vaultToVault: vaultToVault,
    onFileProgress: onFileProgress,
  );

  /// Receiver-side request counts by path (diagnostics/tests).
  Map<String, int> get debugRequestCounts => _delegate.debugRequestCounts;

  Future<int> pullQueuedFilesFromPeer({
    required PeerDevice peer,
    required String destinationFolder,
    required SpeedProfile speedProfile,
    int? maxParallelStreams,
    bool vaultToVault = false,
    void Function(RealTransferProgress progress)? onProgress,
    void Function(List<SessionManifestFile> manifest)? onManifestLoaded,
  }) => _delegate.pullQueuedFilesFromPeer(
    peer: peer,
    destinationFolder: destinationFolder,
    speedProfile: speedProfile,
    maxParallelStreams: maxParallelStreams,
    vaultToVault: vaultToVault,
    onProgress: onProgress,
    onManifestLoaded: onManifestLoaded,
  );

  /// Fast streaming 32-bit FNV-1a integrity fingerprint.
  static String computeIntegrityHash(List<int> bytes) {
    var hash = 0xcbf29ce4;
    for (final b in bytes) {
      hash ^= b;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0').toUpperCase();
  }

  static bool shouldAdaptiveCompress(String fileName) {
    final lower = fileName.toLowerCase();
    const skipExt = [
      '.mp4',
      '.mkv',
      '.mov',
      '.jpg',
      '.jpeg',
      '.heic',
      '.webp',
      '.png',
      '.zip',
      '.tdapp',
      '.rar',
      '.7z',
      '.apk',
      '.xapk',
      '.obb',
      '.mp3',
      '.aac',
    ];
    for (final ext in skipExt) {
      if (lower.endsWith(ext)) return false;
    }
    return true;
  }

  Future<void> dispose() => _delegate.dispose();
}
