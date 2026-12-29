/// Point 30 — large APK / APKS / XAPK / OBB verification.
///
/// Pure protocol unit: platform code extracts each part's real package,
/// version and signer fingerprint (PackageManager / apksigner data) and
/// this verifier decides whether the bundle is coherent, unmodified and
/// safe to hand to the installer. It never trusts file names alone:
/// a part whose extracted identity is missing blocks the bundle.
library;

enum PackageKind { apk, apks, xapk }

enum PartRole { base, split, obbMain, obbPatch }

enum PackageVerdict { allow, warn, block }

class PackagePart {
  const PackagePart({
    required this.fileName,
    required this.role,
    required this.sizeBytes,
    this.packageName,
    this.versionCode,
    this.signerSha256,
    this.splitName,
    this.obbVersion,
  });

  final String fileName;
  final PartRole role;
  final int sizeBytes;

  /// Extracted from the part itself, never from its file name.
  final String? packageName;
  final int? versionCode;

  /// Lowercase hex SHA-256 of the signing certificate, if signed.
  final String? signerSha256;
  final String? splitName;
  final int? obbVersion;
}

class InstalledApp {
  const InstalledApp({
    required this.packageName,
    required this.versionCode,
    required this.signerSha256,
  });

  final String packageName;
  final int versionCode;
  final String signerSha256;
}

class PackageFinding {
  const PackageFinding(this.code, this.messageAr, {this.critical = false});

  final String code;
  final String messageAr;
  final bool critical;
}

class PackageReport {
  const PackageReport({
    required this.verdict,
    required this.findings,
    required this.installOrder,
    required this.totalBytes,
  });

  final PackageVerdict verdict;
  final List<PackageFinding> findings;

  /// File names in safe install order; empty when blocked.
  final List<String> installOrder;
  final int totalBytes;
}

class ApkPackageVerifier {
  static const int maxParts = 64;
  static const int maxTotalBytes = 16 * 1024 * 1024 * 1024;
  static const String debugSignerMarker = 'androiddebugkey';

  static final RegExp _obbName = RegExp(
    r'^(main|patch)\.(\d+)\.([a-zA-Z][\w]*(\.[a-zA-Z][\w]*)+)\.obb$',
  );

  static PackageReport verify({
    required PackageKind kind,
    required List<PackagePart> parts,
    InstalledApp? installed,
    Set<String> declaredSplits = const {},
    bool allowDowngrade = false,
  }) {
    final findings = <PackageFinding>[];
    void block(String code, String ar) =>
        findings.add(PackageFinding(code, ar, critical: true));
    void warn(String code, String ar) =>
        findings.add(PackageFinding(code, ar));

    final total = parts.fold<int>(0, (s, p) => s + p.sizeBytes);
    if (parts.isEmpty) {
      block('empty_bundle', 'الحزمة فارغة.');
    }
    if (parts.length > maxParts) {
      block('too_many_parts', 'عدد أجزاء الحزمة غير معقول.');
    }
    if (total > maxTotalBytes) {
      block('too_large', 'حجم الحزمة يتجاوز الحد الآمن.');
    }
    if (parts.any((p) => p.sizeBytes <= 0)) {
      block('empty_part', 'يوجد جزء فارغ أو تالف في الحزمة.');
    }

    final bases = parts.where((p) => p.role == PartRole.base).toList();
    if (bases.length != 1) {
      block('base_count', 'لازم ملف أساسي واحد بالضبط في الحزمة.');
    }
    final base = bases.length == 1 ? bases.single : null;

    if (kind == PackageKind.apk &&
        parts.any((p) => p.role == PartRole.split)) {
      block('apk_with_splits',
          'ملف APK منفرد لا يحمل تقسيمات؛ الحزمة متناقضة.');
    }

    // Identity coherence across every code part.
    for (final p in parts.where((p) => p.role != PartRole.obbMain &&
        p.role != PartRole.obbPatch)) {
      if (p.packageName == null || p.versionCode == null) {
        block('identity_missing',
            'تعذر استخراج هوية ${p.fileName} من داخله؛ لن نثق بالاسم.');
        continue;
      }
      if (p.signerSha256 == null || p.signerSha256!.isEmpty) {
        block('unsigned', '${p.fileName} غير موقّع.');
      }
      if (base != null && !identical(p, base)) {
        if (p.packageName != base.packageName) {
          block('package_mismatch',
              'جزء ${p.fileName} لحزمة مختلفة عن الأساسي.');
        }
        if (p.versionCode != base.versionCode) {
          block('version_mismatch',
              'إصدار ${p.fileName} مختلف عن الأساسي.');
        }
        if (p.signerSha256 != null &&
            base.signerSha256 != null &&
            p.signerSha256!.toLowerCase() !=
                base.signerSha256!.toLowerCase()) {
          block('signer_mismatch',
              'توقيع ${p.fileName} مختلف؛ الحزمة معدّلة أو مخلوطة.');
        }
      }
    }

    // Duplicate splits and declared-but-missing splits.
    final splitNames = <String>{};
    for (final p in parts.where((p) => p.role == PartRole.split)) {
      final name = p.splitName;
      if (name == null || name.isEmpty) {
        block('split_unnamed', 'تقسيمة ${p.fileName} بلا اسم داخلي.');
      } else if (!splitNames.add(name)) {
        block('split_duplicate', 'تقسيمة $name مكررة.');
      }
    }
    for (final declared in declaredSplits) {
      if (!splitNames.contains(declared)) {
        block('split_missing', 'تقسيمة مطلوبة مفقودة: $declared.');
      }
    }

    // OBB naming must match the base package and carry a sane version.
    for (final p in parts.where((p) =>
        p.role == PartRole.obbMain || p.role == PartRole.obbPatch)) {
      final m = _obbName.firstMatch(p.fileName);
      if (m == null) {
        block('obb_name', 'اسم ملف OBB غير صالح: ${p.fileName}.');
        continue;
      }
      final expectMain = p.role == PartRole.obbMain;
      if ((m.group(1) == 'main') != expectMain) {
        block('obb_role', 'نوع OBB لا يطابق اسمه: ${p.fileName}.');
      }
      if (base?.packageName != null && m.group(3) != base!.packageName) {
        block('obb_package',
            'ملف OBB لحزمة مختلفة عن التطبيق: ${p.fileName}.');
      }
      final v = int.tryParse(m.group(2)!);
      if (v == null || v <= 0 || (p.obbVersion != null && p.obbVersion != v)) {
        block('obb_version', 'إصدار OBB غير متسق: ${p.fileName}.');
      } else if (base?.versionCode != null && v != base!.versionCode) {
        block('obb_base_version_mismatch',
            'إصدار OBB لا يطابق إصدار التطبيق الأساسي: ${p.fileName}.');
      }
    }

    // Against the installed app: signature change means modified build.
    if (base != null && installed != null) {
      if (base.packageName == installed.packageName) {
        if (base.signerSha256 != null &&
            base.signerSha256!.toLowerCase() !=
                installed.signerSha256.toLowerCase()) {
          block('modified_signature',
              'توقيع الحزمة مختلف عن النسخة المثبتة؛ نسخة معدّلة.');
        }
        if (base.versionCode != null &&
            base.versionCode! < installed.versionCode &&
            !allowDowngrade) {
          block('downgrade',
              'الحزمة أقدم من المثبتة؛ الرجوع لإصدار أقدم محظور.');
        }
      }
    }
    if (base?.signerSha256 != null &&
        base!.signerSha256!.toLowerCase().contains(debugSignerMarker)) {
      warn('debug_signer', 'الحزمة موقّعة بمفتاح تطوير، ليست إصدارًا رسميًا.');
    }

    final blocked = findings.any((f) => f.critical);
    final order = blocked
        ? const <String>[]
        : <String>[
            if (base != null) base.fileName,
            ...parts
                .where((p) => p.role == PartRole.split)
                .map((p) => p.fileName),
            ...parts
                .where((p) => p.role == PartRole.obbMain)
                .map((p) => p.fileName),
            ...parts
                .where((p) => p.role == PartRole.obbPatch)
                .map((p) => p.fileName),
          ];
    return PackageReport(
      verdict: blocked
          ? PackageVerdict.block
          : (findings.isEmpty ? PackageVerdict.allow : PackageVerdict.warn),
      findings: findings,
      installOrder: order,
      totalBytes: total,
    );
  }
}