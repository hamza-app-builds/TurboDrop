/// Point 15 — document reader compatibility matrix.
///
/// A format is only *claimed* supported on a platform when three fixture
/// kinds passed there: a valid file, a corrupt file (rejected cleanly),
/// and an encrypted file (password path). Extension alone never claims.
enum DocPlatform { android, ios, windows, macos, linux, web }

enum FixtureKind { valid, corrupt, encrypted }

enum ReaderRoute { builtIn, externalApp, unsupported }

class FormatSpec {
  const FormatSpec(this.extension, this.family, {this.macroRisk = false});
  final String extension;
  final String family;
  final bool macroRisk;
}

const documentFormats = <FormatSpec>[
  FormatSpec('pdf', 'pdf'),
  FormatSpec('docx', 'office'),
  FormatSpec('xlsx', 'office'),
  FormatSpec('pptx', 'office'),
  FormatSpec('doc', 'office-legacy', macroRisk: true),
  FormatSpec('xls', 'office-legacy', macroRisk: true),
  FormatSpec('ppt', 'office-legacy', macroRisk: true),
  FormatSpec('odt', 'opendocument'),
  FormatSpec('ods', 'opendocument'),
  FormatSpec('odp', 'opendocument'),
  FormatSpec('rtf', 'rich-text'),
  FormatSpec('txt', 'text'),
  FormatSpec('md', 'text'),
  FormatSpec('csv', 'text'),
  FormatSpec('tsv', 'text'),
  FormatSpec('log', 'text'),
  FormatSpec('epub', 'ebook'),
];

class FixtureResult {
  const FixtureResult(this.extension, this.platform, this.kind, this.passed);
  final String extension;
  final DocPlatform platform;
  final FixtureKind kind;
  final bool passed;
}

class ReaderDecision {
  const ReaderDecision(this.route, this.reasonAr, {this.warningsAr = const []});
  final ReaderRoute route;
  final String reasonAr;
  final List<String> warningsAr;
}

class DocumentCompatibility {
  DocumentCompatibility(List<FixtureResult> results)
      : _results = List.unmodifiable(results);
  final List<FixtureResult> _results;

  FormatSpec? specFor(String fileName) {
    final dot = fileName.lastIndexOf('.');
    if (dot < 0 || dot == fileName.length - 1) return null;
    final ext = fileName.substring(dot + 1).toLowerCase();
    for (final s in documentFormats) {
      if (s.extension == ext) return s;
    }
    return null;
  }

  bool _passed(String ext, DocPlatform p, FixtureKind k) => _results.any(
        (r) =>
            r.extension == ext && r.platform == p && r.kind == k && r.passed,
      );

  /// Claimed only with all three fixtures passing on this platform.
  bool isClaimed(String ext, DocPlatform p) =>
      FixtureKind.values.every((k) => _passed(ext, p, k));

  ReaderDecision decide(
    String fileName,
    DocPlatform platform, {
    bool encrypted = false,
    bool hasMacros = false,
    int sizeBytes = 0,
  }) {
    final spec = specFor(fileName);
    if (spec == null) {
      return const ReaderDecision(
          ReaderRoute.unsupported, 'صيغة غير مدعومة في القارئ المدمج');
    }
    final warnings = <String>[
      if (spec.macroRisk || hasMacros)
        'مستند قديم/فيه ماكرو: افتحه بحذر ولا تفعّل المحتوى النشط',
      if (sizeBytes > 100 * 1024 * 1024) 'ملف كبير: الفتح قد يبطأ',
    ];
    if (!isClaimed(spec.extension, platform)) {
      return ReaderDecision(
        ReaderRoute.externalApp,
        'غير مثبتة بعد على هذا النظام باختبارات سليم/تالف/مشفر، '
        'تُفتح بتطبيق خارجي حتى تكتمل الأدلة',
        warningsAr: warnings,
      );
    }
    if (encrypted && !_passed(spec.extension, platform, FixtureKind.encrypted)) {
      return ReaderDecision(ReaderRoute.externalApp,
          'ملف مشفر ومسار كلمة المرور غير مثبت', warningsAr: warnings);
    }
    return ReaderDecision(ReaderRoute.builtIn, 'مدعومة ومختبرة على هذا النظام',
        warningsAr: warnings);
  }

  /// Matrix rows for the accountability table: extension -> platform -> claim.
  Map<String, Map<DocPlatform, bool>> matrix() => {
        for (final s in documentFormats)
          s.extension: {
            for (final p in DocPlatform.values) p: isClaimed(s.extension, p),
          },
      };

  List<String> unclaimed() => [
        for (final s in documentFormats)
          for (final p in DocPlatform.values)
            if (!isClaimed(s.extension, p)) '${s.extension}@${p.name}',
      ];
}