import '../core/models.dart';

/// Session view-models split out of app_controller.dart (T7):
/// pairing outcome + live transfer session state. No behaviour change.

class QrPairingOutcome {
  const QrPairingOutcome({
    required this.success,
    required this.message,
    this.peer,
    this.transferredCount = 0,
  });

  final bool success;
  final String message;
  final PeerDevice? peer;
  final int transferredCount;
}

/// Real-time batch transfer session powering the SHAREit-style Live Transfer Screen
/// (master top overall progress indicator + per-file progress bars & post-completion actions).
class ActiveTransferSession {
  ActiveTransferSession({
    required this.sessionId,
    required this.peerName,
    required this.isOutgoing,
    required this.items,
    this.peer,
    this.stageMessage = '',
    this.isConnecting = false,
    this.hasError = false,
    this.errorMessage,
  });

  final String sessionId;
  String peerName;
  final bool isOutgoing;
  final List<TransferItem> items;
  PeerDevice? peer;
  String stageMessage;
  bool isConnecting;
  bool hasError;
  String? errorMessage;

  int get totalBytes => items.fold(0, (a, b) => a + b.totalBytes);
  int get transferredBytes => items.fold(0, (a, b) => a + b.transferredBytes);
  int get completedCount =>
      items.where((i) => i.status == TransferStatus.completed).length;
  int get failedCount =>
      items.where((i) => i.status == TransferStatus.failed).length;
  int get activeCount =>
      items.where((i) => i.status == TransferStatus.transferring).length;
  int get queuedCount =>
      items.where((i) => i.status == TransferStatus.queued).length;
  int get pausedCount =>
      items.where((i) => i.status == TransferStatus.paused).length;
  int get totalCount => items.length;

  // Honest measured speed stats for the sender/receiver panel:
  // instantaneous is the live rolling rate, average is transferred
  // bytes over elapsed transfer time, peak is the highest rolling
  // rate actually observed. None of them is a theoretical link rate.
  DateTime? _firstProgressAt;
  double peakSpeedMBps = 0;

  void recordProgressSample(double instantSpeedMBps) {
    _firstProgressAt ??= DateTime.now();
    if (instantSpeedMBps > peakSpeedMBps) {
      peakSpeedMBps = instantSpeedMBps;
    }
  }

  double get averageSpeedMBps {
    final started = _firstProgressAt;
    if (started == null || transferredBytes <= 0) return 0;
    final seconds = DateTime.now().difference(started).inMilliseconds / 1000.0;
    if (seconds < 0.05) return 0;
    return (transferredBytes / (1024 * 1024)) / seconds;
  }

  double get overallProgress {
    if (items.isEmpty) return 0.0;
    if (totalBytes <= 0) {
      return (completedCount / items.length).clamp(0.0, 1.0);
    }
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  bool get isFinished =>
      !isConnecting &&
      items.isNotEmpty &&
      (completedCount + failedCount) >= items.length;

  int get remainingBytes =>
      (totalBytes - transferredBytes).clamp(0, totalBytes).toInt();

  double get activeSpeedMBps => items
      .where((item) => item.status == TransferStatus.transferring)
      .fold<double>(0, (sum, item) => sum + item.speedMBps);

  int? get estimatedRemainingSeconds {
    if (isConnecting ||
        hasError ||
        failedCount > 0 ||
        isFinished ||
        remainingBytes <= 0) {
      return null;
    }
    if (!items.any((item) => item.status == TransferStatus.transferring)) {
      return null;
    }
    final speedBytesPerSecond = activeSpeedMBps * 1024 * 1024;
    if (!speedBytesPerSecond.isFinite || speedBytesPerSecond <= 0) {
      return null;
    }
    final seconds = remainingBytes / speedBytesPerSecond;
    if (!seconds.isFinite || seconds < 1 || seconds > 604800) return null;
    return seconds.ceil();
  }
}
