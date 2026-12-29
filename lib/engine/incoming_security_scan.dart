import 'dart:typed_data';

/// Point 26: incoming-file security scan before opening/installing.
///
/// Pure protocol unit: callers pass the file name, its first bytes, its
/// size, and (when available) archive-entry / APK metadata obtained from
/// the existing archive manager and package parser. No file is executed,
/// extracted, or trusted here; the verdict is allow / warn / block with a
/// plain-Arabic report. A disguised executable, a signer-mismatched APK,
/// and a trapped archive (bomb, traversal, symlink, nested payload) must
/// never reach "allow".
enum ScanSeverity { info, warning, critical }

enum ScanVerdict { allow, warn, block }

class ScanFinding {
  const ScanFinding(this.code, this.severity, this.messageAr);

  /// Stable machine code, e.g. `disguised_executable`.
  final String code;
  final ScanSeverity severity;
  final String messageAr;
}

class ArchiveEntryInfo {
  const ArchiveEntryInfo({
    required this.path,
    required this.uncompressedBytes,
    required this.compressedBytes,
    this.isSymlink = false,
    this.isEncrypted = false,
  });

  final String path;
  final int uncompressedBytes;
  final int compressedBytes;
  final bool isSymlink;
  final bool isEncrypted;
}

class ApkInfo {
  const ApkInfo({
    required this.hasManifest,
    required this.dexCount,
    this.signerFingerprint,
    this.expectedSignerFingerprint,
    this.isDebugSigned = false,
  });

  final bool hasManifest;
  final int dexCount;
  final String? signerFingerprint;

  /// Fingerprint of the installed/known-good build, when known.
  final String? expectedSignerFingerprint;
  final bool isDebugSigned;
}

class IncomingFileScan {
  const IncomingFileScan({
    required this.fileName,
    required this.headerBytes,
    required this.sizeBytes,
    this.archiveEntries,
    this.apkInfo,
  });

  final String fileName;

  /// First bytes of the file (512+ recommended; less is tolerated).
  final Uint8List headerBytes;
  final int sizeBytes;
  final List<ArchiveEntryInfo>? archiveEntries;
  final ApkInfo? apkInfo;
}

class ScanReport {
  const ScanReport(this.verdict, this.findings, this.detectedKind);

  final ScanVerdict verdict;
  final List<ScanFinding> findings;

  /// Sniffed real kind: pe, elf, macho, script, zip, rar, 7z, tar, gzip,
  /// pdf, image, audio, video, unknown.
  final String detectedKind;

  List<String> get reportLinesAr => findings
      .map((f) => '${switch (f.severity) {
            ScanSeverity.critical => '⛔',
            ScanSeverity.warning => '⚠️',
            ScanSeverity.info => 'ℹ️',
          }} ${f.messageAr}')
      .toList(growable: false);
}

class IncomingSecurityScanner {
  IncomingSecurityScanner._();

  static const int maxArchiveEntries = 10000;
  static const int maxArchiveTotalBytes = 2 * 1024 * 1024 * 1024;
  static const double maxCompressionRatio = 100;
  static const int ratioMinTotalBytes = 10 * 1024 * 1024;

  static const _executableExts = {
    'exe', 'dll', 'scr', 'com', 'bat', 'cmd', 'ps1', 'vbs', 'js', 'jar',
    'msi', 'apk', 'apks', 'xapk', 'elf', 'so', 'dylib', 'sh', 'run', 'bin',
  };
  static const _benignExts = {
    'jpg', 'jpeg', 'png', 'gif', 'webp', 'mp4', 'mp3', 'pdf', 'doc', 'docx',
    'txt', 'xls', 'xlsx', 'ppt', 'pptx',
  };
  static const _archiveExts = {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'};

  static ScanReport scan(IncomingFileScan input) {
    final findings = <ScanFinding>[];
    final name = input.fileName.trim();
    final lower = name.toLowerCase();
    final ext = lower.contains('.') ? lower.split('.').last : '';
    final kind = _sniff(input.headerBytes);
    final isExecutableKind = const {'pe', 'elf', 'macho', 'script'}
        .contains(kind);

    if (input.sizeBytes < 0 ||
        (input.sizeBytes > 0 && input.headerBytes.isEmpty)) {
      findings.add(const ScanFinding('unreadable_header',
          ScanSeverity.critical, 'تعذر قراءة بداية الملف للفحص.'));
    }
    if (name.contains('\u202e') || name.contains('\u202d')) {
      findings.add(const ScanFinding('rtl_override_name',
          ScanSeverity.critical,
          'اسم الملف يحتوي حرف إخفاء اتجاه يخفي امتداده الحقيقي.'));
    }
    final parts = lower.split('.');
    if (parts.length >= 3 &&
        _benignExts.contains(parts[parts.length - 2]) &&
        _executableExts.contains(ext)) {
      findings.add(ScanFinding('double_extension', ScanSeverity.critical,
          'امتداد مزدوج مضلل: .$ext بعد امتداد مستند/صورة.'));
    }

    // Disguised executable: real content runs code, name claims otherwise.
    if (isExecutableKind && !_executableExts.contains(ext)) {
      findings.add(ScanFinding('disguised_executable',
          ScanSeverity.critical,
          'الملف تنفيذي متنكر: محتواه الحقيقي ($kind) لا يطابق امتداده .$ext.'));
    } else if (isExecutableKind) {
      findings.add(ScanFinding('executable_file', ScanSeverity.warning,
          'ملف تنفيذي ($kind) — افتحه فقط من مصدر تثق به.'));
    }
    if (kind == 'zip' && ext == 'apk') {
      _scanApk(input, findings);
    } else if (ext == 'apk' && kind != 'zip') {
      findings.add(const ScanFinding('apk_not_zip', ScanSeverity.critical,
          'ملف APK تالف أو مزيف: بنيته ليست حزمة صالحة.'));
    }
    // APK is a ZIP container, but its dedicated manifest/dex/signer checks
    // above are authoritative; an absent generic archive listing must not
    // downgrade a verified APK to a generic unlisted-archive warning.
    if (ext != 'apk' &&
        (_archiveExts.contains(ext) ||
            const {'zip', 'rar', '7z', 'tar', 'gzip'}.contains(kind))) {
      if (!_archiveExts.contains(ext) && ext != 'apk') {
        findings.add(ScanFinding('disguised_archive', ScanSeverity.warning,
            'المحتوى أرشيف ($kind) رغم امتداد .$ext.'));
      }
      _scanArchive(input, findings);
    }
    if (kind == 'unknown' && _benignExts.contains(ext)) {
      findings.add(ScanFinding('unknown_content', ScanSeverity.warning,
          'محتوى الملف لا يطابق نوعه المعلن .$ext.'));
    }

    final verdict = findings.any((f) => f.severity == ScanSeverity.critical)
        ? ScanVerdict.block
        : findings.any((f) => f.severity == ScanSeverity.warning)
            ? ScanVerdict.warn
            : ScanVerdict.allow;
    return ScanReport(
        verdict, List.unmodifiable(findings), kind);
  }

  static void _scanApk(IncomingFileScan input, List<ScanFinding> findings) {
    final apk = input.apkInfo;
    if (apk == null) {
      findings.add(const ScanFinding('apk_unverified', ScanSeverity.warning,
          'APK لم يُتحقق من توقيعه بعد — لا تثبته قبل الفحص الكامل.'));
      return;
    }
    if (!apk.hasManifest || apk.dexCount == 0) {
      findings.add(const ScanFinding('apk_incomplete',
          ScanSeverity.critical,
          'APK ناقص أو معدل: بلا مانيفست أو بلا كود (dex).'));
    }
    final signer = apk.signerFingerprint?.toLowerCase();
    final expected = apk.expectedSignerFingerprint?.toLowerCase();
    if (signer == null || signer.isEmpty) {
      findings.add(const ScanFinding('apk_unsigned', ScanSeverity.critical,
          'APK بلا توقيع — قد يكون معدلًا.'));
    } else if (expected != null && signer != expected) {
      findings.add(const ScanFinding('apk_signer_mismatch',
          ScanSeverity.critical,
          'توقيع APK مختلف عن النسخة المعروفة — نسخة معدلة محتملة.'));
    }
    if (apk.isDebugSigned) {
      findings.add(const ScanFinding('apk_debug_signed',
          ScanSeverity.warning, 'APK موقّع بمفتاح تجريبي (debug).'));
    }
  }

  static void _scanArchive(
      IncomingFileScan input, List<ScanFinding> findings) {
    final entries = input.archiveEntries;
    if (entries == null) {
      findings.add(const ScanFinding('archive_unlisted',
          ScanSeverity.warning,
          'لم تُفحص محتويات الأرشيف بعد — افحص قبل الفك.'));
      return;
    }
    if (entries.length > maxArchiveEntries) {
      findings.add(ScanFinding('archive_too_many_entries',
          ScanSeverity.critical,
          'الأرشيف يحوي ${entries.length} ملفًا فوق الحد الآمن.'));
    }
    var totalOut = 0;
    var totalIn = 0;
    for (final e in entries) {
      totalOut += e.uncompressedBytes;
      totalIn += e.compressedBytes;
      final p = e.path.replaceAll('\\', '/');
      if (p.startsWith('/') ||
          p.split('/').contains('..') ||
          RegExp(r'^[a-zA-Z]:').hasMatch(p)) {
        findings.add(ScanFinding('archive_path_traversal',
            ScanSeverity.critical,
            'مسار هارب داخل الأرشيف: ${e.path}'));
      }
      if (e.isSymlink) {
        findings.add(ScanFinding('archive_symlink', ScanSeverity.critical,
            'رابط رمزي داخل الأرشيف قد يهرب لمكان حساس: ${e.path}'));
      }
      final entryExt =
          p.contains('.') ? p.split('.').last.toLowerCase() : '';
      if (_executableExts.contains(entryExt)) {
        findings.add(ScanFinding('archive_executable_entry',
            ScanSeverity.warning,
            'الأرشيف يحوي ملفًا تنفيذيًا: ${e.path}'));
      }
      if (_archiveExts.contains(entryExt)) {
        findings.add(ScanFinding('archive_nested', ScanSeverity.warning,
            'أرشيف داخل أرشيف يحتاج فحصًا متداخلًا: ${e.path}'));
      }
      if (e.isEncrypted) {
        findings.add(ScanFinding('archive_encrypted_entry',
            ScanSeverity.warning,
            'ملف مشفر داخل الأرشيف لا يمكن فحصه: ${e.path}'));
      }
    }
    if (totalOut > maxArchiveTotalBytes) {
      findings.add(const ScanFinding('archive_too_large',
          ScanSeverity.critical, 'حجم الفك الكلي فوق حد 2 GB الآمن.'));
    }
    if (totalOut > ratioMinTotalBytes &&
        totalIn > 0 &&
        totalOut / totalIn > maxCompressionRatio) {
      findings.add(ScanFinding('archive_bomb_ratio', ScanSeverity.critical,
          'نسبة ضغط مريبة (${(totalOut / totalIn).toStringAsFixed(0)}×) — قنبلة أرشيف محتملة.'));
    }
  }

  static String _sniff(Uint8List b) {
    bool starts(List<int> magic, [int offset = 0]) {
      if (b.length < offset + magic.length) return false;
      for (var i = 0; i < magic.length; i++) {
        if (b[offset + i] != magic[i]) return false;
      }
      return true;
    }

    if (starts([0x4D, 0x5A])) return 'pe'; // MZ
    if (starts([0x7F, 0x45, 0x4C, 0x46])) return 'elf';
    if (starts([0xFE, 0xED, 0xFA, 0xCE]) ||
        starts([0xCE, 0xFA, 0xED, 0xFE]) ||
        starts([0xFE, 0xED, 0xFA, 0xCF]) ||
        starts([0xCF, 0xFA, 0xED, 0xFE]) ||
        starts([0xCA, 0xFE, 0xBA, 0xBE])) {
      return 'macho';
    }
    if (starts([0x23, 0x21])) return 'script'; // #!
    if (starts([0x50, 0x4B, 0x03, 0x04]) ||
        starts([0x50, 0x4B, 0x05, 0x06])) {
      return 'zip';
    }
    if (starts([0x52, 0x61, 0x72, 0x21])) return 'rar'; // Rar!
    if (starts([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) return '7z';
    if (starts([0x1F, 0x8B])) return 'gzip';
    if (starts([0x75, 0x73, 0x74, 0x61, 0x72], 257)) return 'tar';
    if (starts([0x25, 0x50, 0x44, 0x46])) return 'pdf'; // %PDF
    if (starts([0xFF, 0xD8, 0xFF]) ||
        starts([0x89, 0x50, 0x4E, 0x47]) ||
        starts([0x47, 0x49, 0x46, 0x38])) {
      return 'image';
    }
    if (starts([0x49, 0x44, 0x33]) || starts([0xFF, 0xFB])) return 'audio';
    if (starts([0x66, 0x74, 0x79, 0x70], 4)) return 'video'; // ftyp
    return 'unknown';
  }
}