/// Point 24 — local file translator (protocol unit, no platform calls).
///
/// Plans on-device conversions (image→PDF, PDF→images, audio→Arabic text,
/// document→PDF, media re-wrap, …) without executing them: format is
/// detected from magic bytes, never trusted from the extension alone; a
/// mismatch or unknown format blocks planning until verified. Conversion
/// routes are found by shortest-path search over *available* local
/// capabilities, lossy steps require explicit user consent, and every plan
/// carries a size estimate and pre/post validation steps. Nothing here
/// uploads, deletes, or overwrites the source.
library;

enum FileFormat {
  jpeg, png, webp, gif, bmp, heic,
  pdf, docx, xlsx, pptx, txt, rtf, odt,
  mp3, wav, m4a, ogg, flac,
  mp4, mkv, mov, webm,
  zip, sevenZip, rar, tar, gzip,
  transcript, unknown,
}

const _byExtension = <String, FileFormat>{
  'jpg': FileFormat.jpeg, 'jpeg': FileFormat.jpeg,
  'png': FileFormat.png, 'webp': FileFormat.webp, 'gif': FileFormat.gif,
  'bmp': FileFormat.bmp, 'heic': FileFormat.heic, 'heif': FileFormat.heic,
  'pdf': FileFormat.pdf, 'docx': FileFormat.docx, 'xlsx': FileFormat.xlsx,
  'pptx': FileFormat.pptx, 'txt': FileFormat.txt, 'rtf': FileFormat.rtf,
  'odt': FileFormat.odt,
  'mp3': FileFormat.mp3, 'wav': FileFormat.wav, 'm4a': FileFormat.m4a,
  'ogg': FileFormat.ogg, 'flac': FileFormat.flac,
  'mp4': FileFormat.mp4, 'mkv': FileFormat.mkv, 'mov': FileFormat.mov,
  'webm': FileFormat.webm,
  'zip': FileFormat.zip, '7z': FileFormat.sevenZip, 'rar': FileFormat.rar,
  'tar': FileFormat.tar, 'gz': FileFormat.gzip,
};

FileFormat formatForExtension(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot < 0 || dot == fileName.length - 1) return FileFormat.unknown;
  return _byExtension[fileName.substring(dot + 1).toLowerCase()] ??
      FileFormat.unknown;
}

bool _startsWith(List<int> b, List<int> magic, [int offset = 0]) {
  if (b.length < offset + magic.length) return false;
  for (var i = 0; i < magic.length; i++) {
    if (b[offset + i] != magic[i]) return false;
  }
  return true;
}

bool _asciiAt(List<int> b, String s, int offset) =>
    _startsWith(b, s.codeUnits, offset);

/// Detect format from the first bytes of the file. Returns
/// [FileFormat.unknown] when no signature matches; container formats that
/// share a signature (ZIP family, ISO-BMFF) are refined by [fileName].
FileFormat detectFormat(String fileName, List<int> header) {
  final declared = formatForExtension(fileName);
  if (_startsWith(header, const [0xFF, 0xD8, 0xFF])) return FileFormat.jpeg;
  if (_startsWith(header, const [0x89, 0x50, 0x4E, 0x47])) {
    return FileFormat.png;
  }
  if (_asciiAt(header, 'GIF8', 0)) return FileFormat.gif;
  if (_asciiAt(header, 'BM', 0)) return FileFormat.bmp;
  if (_asciiAt(header, 'RIFF', 0) && _asciiAt(header, 'WEBP', 8)) {
    return FileFormat.webp;
  }
  if (_asciiAt(header, 'RIFF', 0) && _asciiAt(header, 'WAVE', 8)) {
    return FileFormat.wav;
  }
  if (_asciiAt(header, '%PDF-', 0)) return FileFormat.pdf;
  if (_startsWith(header, const [0x50, 0x4B, 0x03, 0x04])) {
    // ZIP container: Office formats are ZIPs; keep the declared subtype.
    const office = {FileFormat.docx, FileFormat.xlsx, FileFormat.pptx, FileFormat.odt};
    return office.contains(declared) ? declared : FileFormat.zip;
  }
  if (_startsWith(header, const [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) {
    return FileFormat.sevenZip;
  }
  if (_asciiAt(header, 'Rar!', 0)) return FileFormat.rar;
  if (_startsWith(header, const [0x1F, 0x8B])) return FileFormat.gzip;
  if (_asciiAt(header, 'ID3', 0) ||
      _startsWith(header, const [0xFF, 0xFB])) {
    return FileFormat.mp3;
  }
  if (_asciiAt(header, 'OggS', 0)) return FileFormat.ogg;
  if (_asciiAt(header, 'fLaC', 0)) return FileFormat.flac;
  if (_startsWith(header, const [0x1A, 0x45, 0xDF, 0xA3])) {
    return declared == FileFormat.webm ? FileFormat.webm : FileFormat.mkv;
  }
  if (_asciiAt(header, 'ftyp', 4)) {
    final brand = header.length >= 12
        ? String.fromCharCodes(header.sublist(8, 12))
        : '';
    if (brand.startsWith('heic') || brand.startsWith('heix') ||
        brand.startsWith('mif1')) {
      return FileFormat.heic;
    }
    if (brand.startsWith('M4A')) return FileFormat.m4a;
    return declared == FileFormat.mov ? FileFormat.mov : FileFormat.mp4;
  }
  if (_asciiAt(header, '{\\rtf', 0)) return FileFormat.rtf;
  // Plain text has no signature: accept only when declared and printable.
  if (declared == FileFormat.txt &&
      header.isNotEmpty &&
      header.every((c) => c == 0x09 || c == 0x0A || c == 0x0D || c >= 0x20)) {
    return FileFormat.txt;
  }
  return FileFormat.unknown;
}

class FormatInspection {
  const FormatInspection({
    required this.fileName,
    required this.declared,
    required this.detected,
    required this.bytes,
  });

  final String fileName;
  final FileFormat declared;
  final FileFormat detected;
  final int bytes;

  bool get mismatch =>
      detected != FileFormat.unknown &&
      declared != FileFormat.unknown &&
      declared != detected;

  /// Safe to plan from: signature known and not contradicting the name.
  bool get trusted => detected != FileFormat.unknown && !mismatch;
}

FormatInspection inspectFile(String fileName, List<int> header, int bytes) =>
    FormatInspection(
      fileName: fileName,
      declared: formatForExtension(fileName),
      detected: detectFormat(fileName, header),
      bytes: bytes,
    );

/// One local conversion engine the device may or may not have.
class ConverterCapability {
  const ConverterCapability({
    required this.id,
    required this.from,
    required this.to,
    required this.available,
    this.lossy = false,
    this.estimatedRatio = 1.0,
  }) : assert(estimatedRatio > 0);

  final String id;
  final Set<FileFormat> from;
  final FileFormat to;

  /// False when the engine/model is not bundled on this device; such
  /// capabilities are never planned around silently.
  final bool available;

  /// Lossy steps (re-encode, transcription) need explicit consent.
  final bool lossy;

  /// Estimated output/input size ratio for this step.
  final double estimatedRatio;
}

/// Capabilities TurboDrop aims to bundle; availability is injected by the
/// platform layer after probing real engines/models.
List<ConverterCapability> defaultCapabilities({
  bool imageEngine = true,
  bool pdfEngine = true,
  bool officeEngine = false,
  bool speechModel = false,
  bool mediaEngine = true,
}) =>
    [
      ConverterCapability(
        id: 'image-to-pdf',
        from: const {FileFormat.jpeg, FileFormat.png, FileFormat.webp,
            FileFormat.bmp, FileFormat.heic},
        to: FileFormat.pdf,
        available: imageEngine && pdfEngine,
        estimatedRatio: 1.05,
      ),
      ConverterCapability(
        id: 'image-recode',
        from: const {FileFormat.jpeg, FileFormat.png, FileFormat.webp,
            FileFormat.bmp, FileFormat.heic, FileFormat.gif},
        to: FileFormat.jpeg,
        available: imageEngine,
        lossy: true,
        estimatedRatio: 0.7,
      ),
      ConverterCapability(
        id: 'pdf-to-images',
        from: const {FileFormat.pdf},
        to: FileFormat.png,
        available: pdfEngine,
        estimatedRatio: 2.5,
      ),
      ConverterCapability(
        id: 'office-to-pdf',
        from: const {FileFormat.docx, FileFormat.xlsx, FileFormat.pptx,
            FileFormat.odt, FileFormat.rtf, FileFormat.txt},
        to: FileFormat.pdf,
        available: officeEngine && pdfEngine,
        estimatedRatio: 0.6,
      ),
      ConverterCapability(
        id: 'audio-to-arabic-text',
        from: const {FileFormat.mp3, FileFormat.wav, FileFormat.m4a,
            FileFormat.ogg, FileFormat.flac},
        to: FileFormat.transcript,
        available: speechModel,
        lossy: true,
        estimatedRatio: 0.01,
      ),
      ConverterCapability(
        id: 'video-rewrap',
        from: const {FileFormat.mkv, FileFormat.mov, FileFormat.webm},
        to: FileFormat.mp4,
        available: mediaEngine,
        estimatedRatio: 1.0,
      ),
      ConverterCapability(
        id: 'audio-recode',
        from: const {FileFormat.wav, FileFormat.flac, FileFormat.ogg},
        to: FileFormat.mp3,
        available: mediaEngine,
        lossy: true,
        estimatedRatio: 0.15,
      ),
    ];

class ConversionStep {
  const ConversionStep({
    required this.capabilityId,
    required this.from,
    required this.to,
    required this.lossy,
  });

  final String capabilityId;
  final FileFormat from;
  final FileFormat to;
  final bool lossy;
}

enum PlanBlock { none, untrustedFormat, noRoute, lossyNeedsConsent }

class ConversionPlan {
  const ConversionPlan({
    required this.source,
    required this.target,
    required this.steps,
    required this.estimatedOutputBytes,
    required this.block,
    required this.warnings,
  });

  final FileFormat source;
  final FileFormat target;
  final List<ConversionStep> steps;
  final int estimatedOutputBytes;
  final PlanBlock block;

  /// Arabic, user-facing notes (validation, consent, estimate caveat).
  final List<String> warnings;

  bool get ready => block == PlanBlock.none;
  bool get isNoOp => steps.isEmpty && ready;
}

/// Plan the shortest available local route from the inspected file to
/// [target]. Never plans from an untrusted format, never uses an
/// unavailable engine, and never includes a lossy step without
/// [allowLossy]. The source file is never modified by a plan.
ConversionPlan planConversion({
  required FormatInspection inspection,
  required FileFormat target,
  required List<ConverterCapability> capabilities,
  bool allowLossy = false,
}) {
  final source = inspection.detected;
  ConversionPlan blocked(PlanBlock block, String warning) => ConversionPlan(
        source: source,
        target: target,
        steps: const [],
        estimatedOutputBytes: 0,
        block: block,
        warnings: [warning],
      );

  if (!inspection.trusted) {
    return blocked(
      PlanBlock.untrustedFormat,
      inspection.mismatch
          ? 'امتداد الملف لا يطابق محتواه الفعلي؛ تحقق منه قبل التحويل.'
          : 'تعذر التعرف على صيغة الملف من محتواه؛ لن يُحوَّل بالتخمين.',
    );
  }
  if (source == target) {
    return ConversionPlan(
      source: source,
      target: target,
      steps: const [],
      estimatedOutputBytes: inspection.bytes,
      block: PlanBlock.none,
      warnings: const ['الملف بالصيغة المطلوبة أصلًا؛ لا تحويل لازم.'],
    );
  }

  // Breadth-first search over formats; edges are available capabilities.
  final usable = capabilities.where((c) => c.available).toList();
  final prev = <FileFormat, (FileFormat, ConverterCapability)>{};
  final queue = <FileFormat>[source];
  final seen = <FileFormat>{source};
  while (queue.isNotEmpty) {
    final current = queue.removeAt(0);
    if (current == target) break;
    for (final cap in usable) {
      if (!cap.from.contains(current) || seen.contains(cap.to)) continue;
      seen.add(cap.to);
      prev[cap.to] = (current, cap);
      queue.add(cap.to);
    }
  }
  if (!prev.containsKey(target)) {
    final anyRoute = capabilities.any((c) => c.to == target);
    return blocked(
      PlanBlock.noRoute,
      anyRoute
          ? 'محرك التحويل لهذه الصيغة غير متوفر على هذا الجهاز حاليًا.'
          : 'لا يوجد مسار تحويل محلي معروف لهذه الصيغة.',
    );
  }

  final steps = <ConversionStep>[];
  var ratio = 1.0;
  var cursor = target;
  while (cursor != source) {
    final (from, cap) = prev[cursor]!;
    steps.add(ConversionStep(
      capabilityId: cap.id,
      from: from,
      to: cursor,
      lossy: cap.lossy,
    ));
    ratio *= cap.estimatedRatio;
    cursor = from;
  }
  final ordered = steps.reversed.toList();

  if (!allowLossy && ordered.any((s) => s.lossy)) {
    return ConversionPlan(
      source: source,
      target: target,
      steps: ordered,
      estimatedOutputBytes: (inspection.bytes * ratio).round(),
      block: PlanBlock.lossyNeedsConsent,
      warnings: const [
        'هذا المسار فيه خطوة بفقدان جودة؛ يحتاج موافقتك الصريحة.',
      ],
    );
  }

  return ConversionPlan(
    source: source,
    target: target,
    steps: ordered,
    estimatedOutputBytes: (inspection.bytes * ratio).round(),
    block: PlanBlock.none,
    warnings: const [
      'الحجم تقديري ويُقاس فعليًا بعد التحويل.',
      'يُتحقق من سلامة الناتج قبل الاستبدال، والأصل لا يُمس.',
    ],
  );
}