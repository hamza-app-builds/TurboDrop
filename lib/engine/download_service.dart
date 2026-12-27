import 'download_service_stub.dart';
import 'download_service_stub.dart'
    if (dart.library.io) 'download_service_io.dart'
    if (dart.library.js_interop) 'download_service_web.dart'
    as impl;

enum ResilientDownloadPhase {
  probing,
  downloading,
  reconnecting,
  paused,
  verifying,
  completed,
  failed,
}

class ResilientDownloadTask {
  const ResilientDownloadTask({
    required this.id,
    required this.url,
    required this.fileName,
    required this.savedPath,
    required this.totalBytes,
    required this.downloadedBytes,
    required this.speedMBps,
    required this.phase,
    required this.retriesCount,
    required this.repairedChunks,
    required this.zipArchiveVerified,
    required this.crc32Hex,
    required this.statusAr,
    required this.statusEn,
  });

  final String id;
  final String url;
  final String fileName;
  final String savedPath;
  final int totalBytes;
  final int downloadedBytes;
  final double speedMBps;
  final ResilientDownloadPhase phase;
  final int retriesCount;
  final int repairedChunks;
  final bool zipArchiveVerified;
  final String crc32Hex;
  final String statusAr;
  final String statusEn;

  double get progress =>
      totalBytes <= 0 ? 0.0 : (downloadedBytes / totalBytes).clamp(0.0, 1.0);
}

class DownloadService {
  DownloadService() : _delegate = impl.createDownloadDelegate();

  final DownloadDelegate _delegate;

  Future<ResilientDownloadTask> startDownload({
    required String id,
    required String url,
    required String destinationDir,
    void Function(ResilientDownloadTask task)? onProgress,
  }) => _delegate.startDownload(
    id: id,
    url: url,
    destinationDir: destinationDir,
    onProgress: onProgress,
  );

  void pause(String id) => _delegate.pause(id);
}
