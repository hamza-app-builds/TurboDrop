import 'download_service.dart';

abstract class DownloadDelegate {
  Future<ResilientDownloadTask> startDownload({
    required String id,
    required String url,
    required String destinationDir,
    void Function(ResilientDownloadTask task)? onProgress,
  });

  void pause(String id);
}

DownloadDelegate createDownloadDelegate() =>
    throw UnsupportedError('DownloadDelegate requires IO or Web platform.');
