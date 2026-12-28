enum ArchiveCreationFormat { zip, rar }

class ArchiveManagerService {
  ArchiveManagerService._();

  static Future<List<ArchiveEntrySummary>> listArchive(
    String archivePath, {
    String? password,
  }) async => throw UnsupportedError(
    'إدارة الأرشيفات غير متاحة في هذا الإصدار من المنصة.',
  );

  static Future<int> extractArchive({
    required String archivePath,
    required String destinationDirectory,
    String? password,
    void Function(int completed, int total)? onProgress,
  }) async => throw UnsupportedError(
    'فك الأرشيفات غير متاح في هذا الإصدار من المنصة.',
  );

  static Future<String> createArchive({
    required ArchiveCreationFormat format,
    required List<String> sourcePaths,
    required String destinationDirectory,
    String archiveName = 'TurboDrop_Archive',
    String? password,
    void Function(int completed, int total)? onProgress,
  }) async {
    if (format == ArchiveCreationFormat.rar) {
      throw UnsupportedError(
        'إنشاء RAR غير مدعوم؛ RAR للفك فقط. RAR creation is not supported.',
      );
    }
    return createZip(
      sourcePaths: sourcePaths,
      destinationDirectory: destinationDirectory,
      archiveName: archiveName,
      password: password,
      onProgress: onProgress,
    );
  }

  static Future<String> createZip({
    required List<String> sourcePaths,
    required String destinationDirectory,
    String archiveName = 'TurboDrop_Archive',
    String? password,
    void Function(int completed, int total)? onProgress,
  }) async => throw UnsupportedError(
    'إنشاء ZIP غير متاح في هذا الإصدار من المنصة.',
  );
}

class ArchiveEntrySummary {
  const ArchiveEntrySummary({
    required this.path,
    required this.sizeBytes,
    required this.isDirectory,
    required this.isEncrypted,
    required this.pathEscapedRoot,
  });

  final String path;
  final int sizeBytes;
  final bool isDirectory;
  final bool isEncrypted;
  final bool pathEscapedRoot;
}
