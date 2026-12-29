/// Point 16 — decompress every format with corruption protection.
///
/// Pure protocol layer above the platform archive manager: sniff the real
/// format from magic bytes (never the extension), plan extraction only for
/// formats the installed engine actually supports, and refuse or quarantine
/// anything corrupt, hostile, or unverifiable. No format is claimed without
/// an engine capability behind it.
enum ArchiveFormat {
  zip,
  sevenZip,
  rar,
  tar,
  gzip,
  bzip2,
  xz,
  zstd,
  unknown,
}

enum ExtractionDecision { allow, warn, block }

class ArchiveEntryPlan {
  const ArchiveEntryPlan({
    required this.path,
    required this.declaredBytes,
    this.compressedBytes,
    this.isDirectory = false,
    this.isSymlink = false,
    this.isEncrypted = false,
    this.checksumOk,
    this.actualBytes,
  });

  final String path;
  final int declaredBytes;
  final int? compressedBytes;
  final bool isDirectory;
  final bool isSymlink;
  final bool isEncrypted;

  /// null = engine could not verify; false = corrupt entry.
  final bool? checksumOk;

  /// Bytes actually produced while streaming, when known.
  final int? actualBytes;
}

class ExtractionPlan {
  const ExtractionPlan({
    required this.format,
    required this.decision,
    required this.reasonsAr,
    required this.totalDeclaredBytes,
    required this.needsPassword,
    required this.quarantinePaths,
  });

  final ArchiveFormat format;
  final ExtractionDecision decision;
  final List<String> reasonsAr;
  final int totalDeclaredBytes;
  final bool needsPassword;

  /// Entries that must be isolated, never written to the destination.
  final List<String> quarantinePaths;

  bool get canExtract => decision != ExtractionDecision.block;
}

class ArchiveExtractionGuard {
  const ArchiveExtractionGuard({
    this.supportedFormats = const {
      ArchiveFormat.zip,
      ArchiveFormat.sevenZip,
      ArchiveFormat.rar,
      ArchiveFormat.tar,
      ArchiveFormat.gzip,
      ArchiveFormat.bzip2,
      ArchiveFormat.xz,
    },
    this.maxEntries = 10000,
    this.maxEntryBytes = 512 * 1024 * 1024,
    this.maxTotalBytes = 2 * 1024 * 1024 * 1024,
    this.maxRatio = 100,
    this.maxNestedDepth = 3,
  });

  final Set<ArchiveFormat> supportedFormats;
  final int maxEntries;
  final int maxEntryBytes;
  final int maxTotalBytes;
  final int maxRatio;
  final int maxNestedDepth;

  ArchiveFormat sniff(List<int> head) {
    bool starts(List<int> magic, [int offset = 0]) {
      if (head.length < offset + magic.length) return false;
      for (var i = 0; i < magic.length; i++) {
        if (head[offset + i] != magic[i]) return false;
      }
      return true;
    }

    if (starts(const [0x50, 0x4B, 0x03, 0x04]) ||
        starts(const [0x50, 0x4B, 0x05, 0x06]) ||
        starts(const [0x50, 0x4B, 0x07, 0x08])) {
      return ArchiveFormat.zip;
    }
    if (starts(const [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) {
      return ArchiveFormat.sevenZip;
    }
    if (starts(const [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07])) {
      return ArchiveFormat.rar;
    }
    if (starts(const [0x1F, 0x8B])) return ArchiveFormat.gzip;
    if (starts(const [0x42, 0x5A, 0x68])) return ArchiveFormat.bzip2;
    if (starts(const [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])) {
      return ArchiveFormat.xz;
    }
    if (starts(const [0x28, 0xB5, 0x2F, 0xFD])) return ArchiveFormat.zstd;
    if (head.length >= 262 &&
        String.fromCharCodes(head.sublist(257, 262)) == 'ustar') {
      return ArchiveFormat.tar;
    }
    return ArchiveFormat.unknown;
  }

  ExtractionPlan plan({
    required List<int> headBytes,
    required List<ArchiveEntryPlan> entries,
    int? freeSpaceBytes,
    bool passwordProvided = false,
    int nestedDepth = 0,
  }) {
    final format = sniff(headBytes);
    final reasons = <String>[];
    final quarantine = <String>[];
    var decision = ExtractionDecision.allow;
    void warn(String r) {
      reasons.add(r);
      if (decision == ExtractionDecision.allow) {
        decision = ExtractionDecision.warn;
      }
    }

    void block(String r) {
      reasons.add(r);
      decision = ExtractionDecision.block;
    }

    if (format == ArchiveFormat.unknown) {
      block('صيغة غير معروفة من محتوى الملف، لن يتم الفك.');
    } else if (!supportedFormats.contains(format)) {
      block('صيغة ${format.name} غير مدعومة بمحرك الفك الحالي.');
    }
    if (nestedDepth > maxNestedDepth) {
      block('أرشيف متداخل بعمق زائد، تم الإيقاف.');
    }
    if (entries.length > maxEntries) {
      block('عدد الملفات يتجاوز الحد الآمن.');
    }

    var total = 0;
    final seenLower = <String>{};
    var needsPassword = false;
    for (final e in entries) {
      total += e.declaredBytes < 0 ? 0 : e.declaredBytes;
      final normalized = e.path.replaceAll('\\', '/');
      final hostile = normalized.startsWith('/') ||
          RegExp(r'^[A-Za-z]:').hasMatch(normalized) ||
          normalized.split('/').contains('..') ||
          normalized.contains('\u202E');
      if (hostile || e.isSymlink) {
        quarantine.add(e.path);
        block('مسار أو رابط غير آمن داخل الأرشيف: ${e.path}');
      }
      if (!seenLower.add(normalized.toLowerCase())) {
        warn('اسم مكرر أو متصادم داخل الأرشيف: ${e.path}');
      }
      if (e.declaredBytes < 0 || e.declaredBytes > maxEntryBytes) {
        quarantine.add(e.path);
        block('ملف يتجاوز حد الحجم الآمن: ${e.path}');
      }
      final compressed = e.compressedBytes;
      if (compressed != null &&
          compressed > 0 &&
          e.declaredBytes / compressed > maxRatio) {
        quarantine.add(e.path);
        block('نسبة ضغط مريبة كقنبلة فك: ${e.path}');
      }
      if (e.checksumOk == false) {
        quarantine.add(e.path);
        block('ملف تالف فشل تحقق البصمة: ${e.path}');
      } else if (e.checksumOk == null && !e.isDirectory) {
        warn('تعذر التحقق من بصمة: ${e.path}');
      }
      if (e.actualBytes != null && e.actualBytes != e.declaredBytes) {
        quarantine.add(e.path);
        block('حجم فعلي مخالف للمعلن، تلف محتمل: ${e.path}');
      }
      if (e.isEncrypted) needsPassword = true;
    }
    if (total > maxTotalBytes) block('الحجم الكلي يتجاوز حد الفك الآمن.');
    if (freeSpaceBytes != null && total > freeSpaceBytes) {
      block('المساحة الحرة لا تكفي للفك الكامل.');
    } else if (freeSpaceBytes == null) {
      warn('المساحة الحرة غير مقاسة.');
    }
    if (needsPassword && !passwordProvided) {
      warn('الأرشيف مشفر ويحتاج كلمة مرور من المستخدم.');
    }
    return ExtractionPlan(
      format: format,
      decision: decision,
      reasonsAr: reasons,
      totalDeclaredBytes: total,
      needsPassword: needsPassword,
      quarantinePaths: quarantine,
    );
  }

  /// After streaming, an entry is committed only when size and checksum
  /// both verify; otherwise it stays quarantined and the original archive
  /// is kept untouched for repair/retry.
  bool canCommitEntry(ArchiveEntryPlan entry) =>
      entry.checksumOk == true &&
      entry.actualBytes != null &&
      entry.actualBytes == entry.declaredBytes &&
      !entry.isSymlink;
}