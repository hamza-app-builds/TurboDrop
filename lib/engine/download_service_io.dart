import 'download_service.dart';
import 'download_service_stub.dart';
import 'resilient_download_manager.dart';

DownloadDelegate createDownloadDelegate() => _IoDownloadDelegate();

class _IoDownloadDelegate implements DownloadDelegate {
  final ResilientDownloadManager _manager = ResilientDownloadManager();

  ResilientDownloadPhase _mapPhase(DownloadState s) => switch (s) {
    DownloadState.idle || DownloadState.probing => ResilientDownloadPhase.probing,
    DownloadState.downloading => ResilientDownloadPhase.downloading,
    DownloadState.reconnecting => ResilientDownloadPhase.reconnecting,
    DownloadState.paused => ResilientDownloadPhase.paused,
    DownloadState.verifying => ResilientDownloadPhase.verifying,
    DownloadState.completed => ResilientDownloadPhase.completed,
    DownloadState.failed => ResilientDownloadPhase.failed,
  };

  ResilientDownloadTask _toTask(ResilientDownloadSnapshot snap) =>
      ResilientDownloadTask(
        id: snap.id,
        url: snap.url,
        fileName: snap.fileName,
        savedPath: snap.finalPath,
        totalBytes: snap.totalBytes,
        downloadedBytes: snap.downloadedBytes,
        speedMBps: snap.speedMBps,
        phase: _mapPhase(snap.state),
        retriesCount: snap.retriesCount,
        repairedChunks: snap.repairedChunks,
        zipArchiveVerified: snap.zipArchiveVerified,
        crc32Hex: snap.crc32Hex,
        statusAr: snap.statusMessageAr,
        statusEn: snap.statusMessageEn,
      );

  @override
  Future<ResilientDownloadTask> startDownload({
    required String id,
    required String url,
    required String destinationDir,
    void Function(ResilientDownloadTask task)? onProgress,
  }) async {
    final res = await _manager.download(
      id: id,
      url: url,
      destinationDir: destinationDir,
      onProgress: (snap) => onProgress?.call(_toTask(snap)),
    );
    return _toTask(res);
  }

  @override
  void pause(String id) => _manager.pause(id);
}
