import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'apk_package_verifier.dart';
import 'archive_extraction_guard.dart';
import 'archive_integrity.dart';
import 'emergency_pack.dart';
import 'hardware_vault.dart';
import 'incoming_security_scan.dart';
import 'vault_transfer_mode.dart';

/// Integration 3 — receive/open coordinator.
///
/// This is the single path a received file (or emergency pack) must take
/// before it is stored, extracted, installed, or handed back opened. It
/// wires the previously standalone units together in a fail-closed order:
///
/// 1. [VaultTransferModeController] routes the receive (normal storage,
///    encrypted vault, or denied) and dictates visibility/notification
///    guards. Nothing is written before this decision.
/// 2. [ArchiveIntegrity] verifies sender-manifest blocks when a manifest is
///    supplied; damaged/missing blocks stop the receive with an exact
///    repair request, and only the reassembled bytes continue.
/// 3. [IncomingSecurityScanner] scans name/header/archive/APK metadata.
/// 4. [ArchiveExtractionGuard] plans extraction for archives and
///    [ApkPackageVerifier] verifies APK/APKS/XAPK bundles; a block from
///    either stops the receive even if the scan only warned.
/// 5. Any warning (scan, guard, or package) requires explicit user
///    confirmation; unconfirmed warnings store and open nothing.
/// 6. Storage: normal files go through [ReceiveStoragePort.storeNormal]
///    (or [ArchiveAtomicCommitter] when an [ArchiveTempSink] is supplied
///    with a manifest); vault receives are encrypted with
///    [HardwareVaultProtocol.encryptBlob] under an open [VaultSession] and
///    stored only as ciphertext — a locked vault holds the receive
///    instead of ever writing plaintext.
/// 7. Extraction/install callbacks run only after a successful store, and
///    never for vault receives (plaintext stays in memory only).
///
/// [EmergencyPackProtocol] packs enter through [receiveEmergencyPack]:
/// the pack is opened whole, every document is scanned, and either all
/// documents are stored (normal or vault-encrypted) with the authenticated
/// receipt released, or nothing is stored and no receipt is released.
///
/// Platform code supplies [ReceiveStoragePort] and the extract/install
/// callbacks; this coordinator owns no files, media scanning, or installer
/// calls itself. Callers must still honor [VaultTransferDecision] guards
/// (`.nomedia`, no media scan, generic notification) — the coordinator
/// enforces the parts it controls and surfaces the rest in the outcome.
enum ReceiveOpenStatus {
  storedNormal,
  storedVault,
  extracted,
  installReady,
  emergencyStored,
  openedFromVault,

  /// Vault mode is on but the vault is locked / no session: nothing was
  /// written; retry after unlock. Plaintext is never staged on disk.
  heldForVaultUnlock,

  /// A warning needs explicit user confirmation; nothing was stored.
  needsConfirmation,

  /// Encrypted archive entries need a user password first.
  needsPassword,

  /// Manifest blocks are damaged/missing; request exactly those blocks.
  repairNeeded,

  blockedByScan,
  extractionBlocked,
  packageBlocked,
  emergencyRejected,
  denied,

  /// Stored successfully, but the extract/install callback failed.
  actionFailed,
}

class ReceiveOpenOutcome {
  const ReceiveOpenOutcome({
    required this.status,
    required this.route,
    required this.notificationTextAr,
    this.reasonsAr = const [],
    this.scanReport,
    this.extractionPlan,
    this.packageReport,
    this.verification,
    this.storedNames = const [],
    this.installOrder = const [],
    this.receipt,
    this.openedBytes,
  });

  final ReceiveOpenStatus status;
  final VaultTransferDecision route;

  /// Safe to show as-is: generic while vault mode is on, never a file name.
  final String notificationTextAr;
  final List<String> reasonsAr;
  final ScanReport? scanReport;
  final ExtractionPlan? extractionPlan;
  final PackageReport? packageReport;
  final ArchiveVerification? verification;

  /// Names actually stored (normal names or vault blob ids).
  final List<String> storedNames;
  final List<String> installOrder;

  /// Emergency receipt, released only when every document was stored.
  final EmergencyReceipt? receipt;

  /// Decrypted bytes, only for a successful [ReceiveOpenCoordinator
  /// .openVaultBlob] that also passed the scan/guard gates.
  final Uint8List? openedBytes;

  bool get stored =>
      status == ReceiveOpenStatus.storedNormal ||
      status == ReceiveOpenStatus.storedVault ||
      status == ReceiveOpenStatus.extracted ||
      status == ReceiveOpenStatus.installReady ||
      status == ReceiveOpenStatus.emergencyStored ||
      status == ReceiveOpenStatus.actionFailed;

  List<int> get repairRequest => verification?.repairRequest ?? const [];
}

/// Platform storage boundary. Implementations must keep vault blobs inside
/// the app-private vault directory (with `.nomedia`) and must not media-scan
/// or thumbnail them; normal files may be media-scanned by the caller only
/// when the outcome route allows it.
abstract interface class ReceiveStoragePort {
  Future<void> storeNormal(String fileName, List<int> bytes);
  Future<void> storeVaultBlob(String blobId, Uint8List encrypted);
  Future<void> ensureVaultNomedia();
}

class ReceiveOpenRequest {
  const ReceiveOpenRequest({
    required this.fileName,
    required this.bytes,
    this.blobId,
    this.archiveEntries,
    this.extractionEntries,
    this.apkInfo,
    this.packageKind,
    this.packageParts,
    this.installedApp,
    this.declaredSplits = const {},
    this.allowDowngrade = false,
    this.manifest,
    this.receivedBlocks,
    this.archiveSink,
    this.freeSpaceBytes,
    this.passwordProvided = false,
    this.nestedDepth = 0,
    this.wantExtract = false,
    this.wantInstall = false,
    this.userConfirmedWarnings = false,
    this.vaultSession,
  });

  final String fileName;

  /// Received bytes. When [manifest] is supplied, [receivedBlocks] (or these
  /// bytes split by the manifest block size) must verify completely and the
  /// reassembled bytes replace these as the canonical content.
  final List<int> bytes;

  /// Vault blob id; derived from [fileName] when omitted.
  final String? blobId;

  /// Archive metadata from the platform parser. Either list may be given;
  /// the coordinator derives the other so scan and guard see the same
  /// entries.
  final List<ArchiveEntryInfo>? archiveEntries;
  final List<ArchiveEntryPlan>? extractionEntries;

  final ApkInfo? apkInfo;
  final PackageKind? packageKind;
  final List<PackagePart>? packageParts;
  final InstalledApp? installedApp;
  final Set<String> declaredSplits;
  final bool allowDowngrade;

  final ArchiveManifest? manifest;
  final Map<int, List<int>>? receivedBlocks;

  /// Optional atomic-commit sink for a manifest-verified archive stored to
  /// normal storage (temp + fsync + rename owned by the platform).
  final ArchiveTempSink? archiveSink;

  final int? freeSpaceBytes;
  final bool passwordProvided;
  final int nestedDepth;
  final bool wantExtract;
  final bool wantInstall;
  final bool userConfirmedWarnings;

  /// Open hardware-vault session; required to store into the vault.
  final VaultSession? vaultSession;
}

typedef ReceiveExtractAction =
    Future<void> Function(ExtractionPlan plan, List<int> bytes);
typedef ReceiveInstallAction =
    Future<void> Function(List<String> installOrder, List<int> bytes);

class ReceiveOpenCoordinator {
  ReceiveOpenCoordinator({
    required this.storage,
    required this.vaultMode,
    HardwareVaultProtocol? hardwareVault,
    EmergencyPackProtocol? emergencyPack,
    this.guard = const ArchiveExtractionGuard(),
    this.integrity = const ArchiveIntegrity(),
    this.onExtract,
    this.onInstall,
  }) : hardwareVault = hardwareVault ?? HardwareVaultProtocol(),
       emergencyPack = emergencyPack ?? EmergencyPackProtocol();

  final ReceiveStoragePort storage;
  final VaultTransferModeController vaultMode;
  final HardwareVaultProtocol hardwareVault;
  final EmergencyPackProtocol emergencyPack;
  final ArchiveExtractionGuard guard;
  final ArchiveIntegrity integrity;
  final ReceiveExtractAction? onExtract;
  final ReceiveInstallAction? onInstall;

  static const _archiveExts = {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'};
  static const _packageExts = {'apk', 'apks', 'xapk'};

  /// Lifecycle hook: backgrounding locks the mode controller and closes the
  /// session (zeroizing its key copy) together.
  void onAppBackgrounded({VaultSession? session}) {
    vaultMode.onAppBackgrounded();
    session?.close();
  }

  Future<ReceiveOpenOutcome> receive(ReceiveOpenRequest request) async {
    final route = vaultMode.route(
      direction: VaultTransferDirection.receive,
    );
    ReceiveOpenOutcome outcome(
      ReceiveOpenStatus status, {
      List<String> reasonsAr = const [],
      ScanReport? scanReport,
      ExtractionPlan? extractionPlan,
      PackageReport? packageReport,
      ArchiveVerification? verification,
      List<String> storedNames = const [],
      List<String> installOrder = const [],
    }) => ReceiveOpenOutcome(
      status: status,
      route: route,
      notificationTextAr: vaultMode.notificationTextAr(),
      reasonsAr: reasonsAr,
      scanReport: scanReport,
      extractionPlan: extractionPlan,
      packageReport: packageReport,
      verification: verification,
      storedNames: storedNames,
      installOrder: installOrder,
    );

    if (!route.allowed) {
      return outcome(ReceiveOpenStatus.denied, reasonsAr: [route.reasonAr]);
    }
    final toVault = route.route == VaultRoute.encryptedVault;
    if (toVault && !_vaultReady(request.vaultSession)) {
      // Encrypt-on-arrival needs the data key; without an unlocked session
      // the only safe state is "held" — never a plaintext staging file.
      return outcome(
        ReceiveOpenStatus.heldForVaultUnlock,
        reasonsAr: const [
          'وضع الخزنة مفعّل والخزنة مقفولة؛ لم يُكتب شيء، افتح الخزنة لإتمام الاستقبال المشفر.',
        ],
      );
    }

    // --- Integrity: manifest blocks must verify before anything trusts
    // the bytes; repair asks for exactly the damaged/missing blocks.
    var bytes = request.bytes;
    ArchiveVerification? verification;
    final manifest = request.manifest;
    if (manifest != null) {
      if (!await manifestIsSelfConsistent(manifest)) {
        return outcome(
          ReceiveOpenStatus.denied,
          reasonsAr: const ['بيان سلامة الأرشيف غير متسق؛ رُفض الاستقبال.'],
        );
      }
      final blocks = _blocksFor(request, manifest, bytes);
      verification = await integrity.verifyReceived(
        manifest: manifest,
        received: blocks,
      );
      if (!verification.isComplete) {
        return outcome(
          ReceiveOpenStatus.repairNeeded,
          reasonsAr: [verification.arabicSummary],
          verification: verification,
        );
      }
      bytes = integrity.reassemble(
        manifest: manifest,
        received: blocks,
        verification: verification,
      );
    }

    final ext = _extension(request.fileName);
    final scanEntries = _scanEntries(request);
    final planEntries = _planEntries(request);
    final packageParts = request.packageParts;
    final isPackage = _packageExts.contains(ext) || packageParts != null;

    // --- Scan (APK metadata derived from verified parts when not given).
    // APKS/XAPK containers are scanned as APK so the scanner applies its
    // signer checks instead of treating the bundle as a disguised archive;
    // the stem (and any name trickery in it) is preserved.
    final scanName = !isPackage
        ? request.fileName
        : ext.isEmpty
        ? '${request.fileName}.apk'
        : '${request.fileName.substring(0, request.fileName.length - ext.length)}apk';
    final scan = IncomingSecurityScanner.scan(
      IncomingFileScan(
        fileName: scanName,
        headerBytes: Uint8List.fromList(
          bytes.length <= 512 ? bytes : bytes.sublist(0, 512),
        ),
        sizeBytes: bytes.length,
        archiveEntries: scanEntries,
        apkInfo: request.apkInfo ?? _apkInfoFromParts(request),
      ),
    );

    // --- Extraction guard for archives (by extension or sniffed kind).
    final isArchive =
        _archiveExts.contains(ext) ||
        const {'zip', 'rar', '7z', 'tar', 'gzip'}.contains(scan.detectedKind);
    ExtractionPlan? plan;
    if (isArchive && !isPackage) {
      if (planEntries == null) {
        if (request.wantExtract) {
          return outcome(
            ReceiveOpenStatus.extractionBlocked,
            reasonsAr: const [
              'لم تُفحص محتويات الأرشيف؛ لا فك قبل قائمة ملفات موثقة.',
            ],
            scanReport: scan,
            verification: verification,
          );
        }
        // Storing unlisted archive: scan already warned (archive_unlisted),
        // so the confirmation gate below decides.
      } else {
        plan = guard.plan(
          headBytes: bytes.length <= 512 ? bytes : bytes.sublist(0, 512),
          entries: planEntries,
          freeSpaceBytes: request.freeSpaceBytes,
          passwordProvided: request.passwordProvided,
          nestedDepth: request.nestedDepth,
        );
      }
    }

    // --- Package verification; an APK with no extracted parts blocks.
    PackageReport? packageReport;
    if (isPackage) {
      packageReport = ApkPackageVerifier.verify(
        kind: request.packageKind ?? _packageKindFor(ext),
        parts: packageParts ?? const [],
        installed: request.installedApp,
        declaredSplits: request.declaredSplits,
        allowDowngrade: request.allowDowngrade,
      );
    }

    // --- Blocks win over warnings, in scan → guard → package order.
    if (scan.verdict == ScanVerdict.block) {
      return outcome(
        ReceiveOpenStatus.blockedByScan,
        reasonsAr: scan.reportLinesAr,
        scanReport: scan,
        extractionPlan: plan,
        packageReport: packageReport,
        verification: verification,
      );
    }
    if (plan != null && plan.decision == ExtractionDecision.block) {
      return outcome(
        ReceiveOpenStatus.extractionBlocked,
        reasonsAr: plan.reasonsAr,
        scanReport: scan,
        extractionPlan: plan,
        packageReport: packageReport,
        verification: verification,
      );
    }
    if (packageReport != null &&
        packageReport.verdict == PackageVerdict.block) {
      return outcome(
        ReceiveOpenStatus.packageBlocked,
        reasonsAr: [for (final f in packageReport.findings) f.messageAr],
        scanReport: scan,
        extractionPlan: plan,
        packageReport: packageReport,
        verification: verification,
      );
    }
    if (plan != null && plan.needsPassword && !request.passwordProvided) {
      return outcome(
        ReceiveOpenStatus.needsPassword,
        reasonsAr: plan.reasonsAr,
        scanReport: scan,
        extractionPlan: plan,
        packageReport: packageReport,
        verification: verification,
      );
    }

    // --- Warning gate across every unit that spoke.
    final warnings = <String>[
      if (scan.verdict == ScanVerdict.warn) ...scan.reportLinesAr,
      if (plan != null && plan.decision == ExtractionDecision.warn)
        ...plan.reasonsAr,
      if (packageReport != null &&
          packageReport.verdict == PackageVerdict.warn)
        for (final f in packageReport.findings) f.messageAr,
    ];
    if (warnings.isNotEmpty && !request.userConfirmedWarnings) {
      return outcome(
        ReceiveOpenStatus.needsConfirmation,
        reasonsAr: warnings,
        scanReport: scan,
        extractionPlan: plan,
        packageReport: packageReport,
        verification: verification,
      );
    }

    // --- Store. Vault: ciphertext only, `.nomedia` first, no media scan.
    final storedNames = <String>[];
    if (toVault) {
      final blobId = request.blobId ?? _blobIdFor(request.fileName);
      if (!_isBlobId(blobId)) {
        return outcome(
          ReceiveOpenStatus.denied,
          reasonsAr: const ['معرّف الخزنة غير صالح؛ لم يُكتب شيء.'],
          scanReport: scan,
          extractionPlan: plan,
          packageReport: packageReport,
          verification: verification,
        );
      }
      final encrypted = await hardwareVault.encryptBlob(
        session: request.vaultSession!,
        blobId: blobId,
        plaintext: bytes,
      );
      await storage.ensureVaultNomedia();
      await storage.storeVaultBlob(blobId, encrypted);
      storedNames.add(blobId);
      vaultMode.recordActivity();
      final deferred = request.wantExtract || request.wantInstall;
      return outcome(
        ReceiveOpenStatus.storedVault,
        reasonsAr: [
          route.reasonAr,
          if (deferred)
            'الفك/التثبيت مؤجل: محتوى الخزنة لا يخرج نصًا مكشوفًا على القرص.',
        ],
        scanReport: scan,
        extractionPlan: plan,
        packageReport: packageReport,
        verification: verification,
        storedNames: storedNames,
        installOrder: packageReport?.installOrder ?? const [],
      );
    }

    if (manifest != null && request.archiveSink != null) {
      final commit = await ArchiveAtomicCommitter(integrity: integrity)
          .commit(
            manifest: manifest,
            received: _blocksFor(request, manifest, bytes),
            sink: request.archiveSink!,
            structureCheck: (_) async =>
                scan.verdict != ScanVerdict.block &&
                (plan == null || plan.canExtract),
          );
      if (!commit.committed) {
        return outcome(
          ReceiveOpenStatus.denied,
          reasonsAr: [commit.arabicReport],
          scanReport: scan,
          extractionPlan: plan,
          packageReport: packageReport,
          verification: verification,
        );
      }
    } else {
      await storage.storeNormal(request.fileName, bytes);
    }
    storedNames.add(request.fileName);

    // --- Post-store actions, only through platform callbacks.
    try {
      if (request.wantExtract && plan != null && onExtract != null) {
        await onExtract!(plan, bytes);
        return outcome(
          ReceiveOpenStatus.extracted,
          reasonsAr: plan.reasonsAr,
          scanReport: scan,
          extractionPlan: plan,
          packageReport: packageReport,
          verification: verification,
          storedNames: storedNames,
        );
      }
      if (request.wantInstall &&
          packageReport != null &&
          onInstall != null) {
        await onInstall!(packageReport.installOrder, bytes);
        return outcome(
          ReceiveOpenStatus.installReady,
          reasonsAr: [
            for (final f in packageReport.findings) f.messageAr,
          ],
          scanReport: scan,
          extractionPlan: plan,
          packageReport: packageReport,
          verification: verification,
          storedNames: storedNames,
          installOrder: packageReport.installOrder,
        );
      }
    } catch (_) {
      return outcome(
        ReceiveOpenStatus.actionFailed,
        reasonsAr: const ['حُفظ الملف لكن فشل الفك/التثبيت؛ لم يُفتح شيء.'],
        scanReport: scan,
        extractionPlan: plan,
        packageReport: packageReport,
        verification: verification,
        storedNames: storedNames,
        installOrder: packageReport?.installOrder ?? const [],
      );
    }
    return outcome(
      ReceiveOpenStatus.storedNormal,
      reasonsAr: warnings,
      scanReport: scan,
      extractionPlan: plan,
      packageReport: packageReport,
      verification: verification,
      storedNames: storedNames,
      installOrder: packageReport?.installOrder ?? const [],
    );
  }

  /// Opens a vault blob back into memory only: mode must be unlocked, the
  /// session open, and the decrypted bytes must pass scan (+ extraction
  /// guard when entries are supplied) before they are handed back.
  Future<ReceiveOpenOutcome> openVaultBlob({
    required String blobId,
    required String fileName,
    required Uint8List encrypted,
    required VaultSession session,
    List<ArchiveEntryPlan>? extractionEntries,
    int? freeSpaceBytes,
    bool userConfirmedWarnings = false,
  }) async {
    final route = vaultMode.route(
      direction: VaultTransferDirection.send,
      fromVault: true,
    );
    ReceiveOpenOutcome outcome(
      ReceiveOpenStatus status, {
      List<String> reasonsAr = const [],
      ScanReport? scanReport,
      ExtractionPlan? extractionPlan,
      Uint8List? openedBytes,
    }) => ReceiveOpenOutcome(
      status: status,
      route: route,
      notificationTextAr: vaultMode.notificationTextAr(),
      reasonsAr: reasonsAr,
      scanReport: scanReport,
      extractionPlan: extractionPlan,
      openedBytes: openedBytes,
    );

    if (!route.allowed || session.closed) {
      return outcome(
        ReceiveOpenStatus.heldForVaultUnlock,
        reasonsAr: [route.reasonAr],
      );
    }
    Uint8List plain;
    try {
      plain = await hardwareVault.decryptBlob(
        session: session,
        blobId: blobId,
        container: encrypted,
      );
    } catch (_) {
      return outcome(
        ReceiveOpenStatus.denied,
        reasonsAr: const ['تعذر فك محتوى الخزنة؛ قد يكون تالفًا أو لملف آخر.'],
      );
    }
    final scan = IncomingSecurityScanner.scan(
      IncomingFileScan(
        fileName: fileName,
        headerBytes: Uint8List.fromList(
          plain.length <= 512 ? plain : plain.sublist(0, 512),
        ),
        sizeBytes: plain.length,
        archiveEntries: extractionEntries == null
            ? null
            : [
                for (final e in extractionEntries)
                  ArchiveEntryInfo(
                    path: e.path,
                    uncompressedBytes: e.declaredBytes,
                    compressedBytes: e.compressedBytes ?? 0,
                    isSymlink: e.isSymlink,
                    isEncrypted: e.isEncrypted,
                  ),
              ],
      ),
    );
    if (scan.verdict == ScanVerdict.block) {
      return outcome(
        ReceiveOpenStatus.blockedByScan,
        reasonsAr: scan.reportLinesAr,
        scanReport: scan,
      );
    }
    ExtractionPlan? plan;
    if (extractionEntries != null) {
      plan = guard.plan(
        headBytes: plain.length <= 512 ? plain : plain.sublist(0, 512),
        entries: extractionEntries,
        freeSpaceBytes: freeSpaceBytes,
      );
      if (plan.decision == ExtractionDecision.block) {
        return outcome(
          ReceiveOpenStatus.extractionBlocked,
          reasonsAr: plan.reasonsAr,
          scanReport: scan,
          extractionPlan: plan,
        );
      }
    }
    final warned =
        scan.verdict == ScanVerdict.warn ||
        (plan != null && plan.decision == ExtractionDecision.warn);
    if (warned && !userConfirmedWarnings) {
      return outcome(
        ReceiveOpenStatus.needsConfirmation,
        reasonsAr: [
          ...scan.reportLinesAr,
          if (plan != null) ...plan.reasonsAr,
        ],
        scanReport: scan,
        extractionPlan: plan,
      );
    }
    vaultMode.recordActivity();
    return outcome(
      ReceiveOpenStatus.openedFromVault,
      scanReport: scan,
      extractionPlan: plan,
      openedBytes: plain,
    );
  }

  /// Receives an emergency pack: route first, open whole, scan every
  /// document, then store all-or-nothing and only then release the
  /// authenticated receipt for the sender.
  Future<ReceiveOpenOutcome> receiveEmergencyPack({
    required SealedEmergencyPack pack,
    required String ownIdentity,
    required SecretKey sessionKey,
    VaultSession? vaultSession,
    bool userConfirmedWarnings = false,
  }) async {
    final route = vaultMode.route(
      direction: VaultTransferDirection.receive,
    );
    ReceiveOpenOutcome outcome(
      ReceiveOpenStatus status, {
      List<String> reasonsAr = const [],
      List<String> storedNames = const [],
      EmergencyReceipt? receipt,
      ScanReport? scanReport,
    }) => ReceiveOpenOutcome(
      status: status,
      route: route,
      notificationTextAr: vaultMode.notificationTextAr(),
      reasonsAr: reasonsAr,
      storedNames: storedNames,
      receipt: receipt,
      scanReport: scanReport,
    );

    if (!route.allowed) {
      return outcome(ReceiveOpenStatus.denied, reasonsAr: [route.reasonAr]);
    }
    final toVault = route.route == VaultRoute.encryptedVault;
    if (toVault && !_vaultReady(vaultSession)) {
      return outcome(
        ReceiveOpenStatus.heldForVaultUnlock,
        reasonsAr: const [
          'حزمة الطوارئ تنتظر فتح الخزنة؛ لم تُفتح ولم يُكتب شيء.',
        ],
      );
    }

    OpenedEmergencyPack opened;
    try {
      opened = await emergencyPack.open(
        pack: pack,
        ownIdentity: ownIdentity,
        sessionKey: sessionKey,
      );
    } catch (_) {
      // Wrong recipient, expired, or tampered: reject whole, no receipt.
      return outcome(
        ReceiveOpenStatus.emergencyRejected,
        reasonsAr: const [
          'رُفضت حزمة الطوارئ كاملة: منتهية أو لجهاز آخر أو معدّلة.',
        ],
      );
    }

    // Scan every document before storing any of them.
    final warnings = <String>[];
    for (final doc in opened.documents) {
      final scan = IncomingSecurityScanner.scan(
        IncomingFileScan(
          fileName: doc.name,
          headerBytes: Uint8List.fromList(
            doc.bytes.length <= 512
                ? doc.bytes
                : doc.bytes.sublist(0, 512),
          ),
          sizeBytes: doc.bytes.length,
        ),
      );
      if (scan.verdict == ScanVerdict.block) {
        return outcome(
          ReceiveOpenStatus.blockedByScan,
          reasonsAr: scan.reportLinesAr,
          scanReport: scan,
        );
      }
      if (scan.verdict == ScanVerdict.warn) {
        warnings.addAll(scan.reportLinesAr);
      }
    }
    if (warnings.isNotEmpty && !userConfirmedWarnings) {
      return outcome(
        ReceiveOpenStatus.needsConfirmation,
        reasonsAr: warnings,
      );
    }

    final storedNames = <String>[];
    if (toVault) {
      await storage.ensureVaultNomedia();
      for (var i = 0; i < opened.documents.length; i++) {
        final doc = opened.documents[i];
        final blobId = _blobIdFor('emergency-${pack.packId}-$i-${doc.name}');
        final encrypted = await hardwareVault.encryptBlob(
          session: vaultSession!,
          blobId: blobId,
          plaintext: doc.bytes,
        );
        await storage.storeVaultBlob(blobId, encrypted);
        storedNames.add(blobId);
      }
      vaultMode.recordActivity();
    } else {
      for (final doc in opened.documents) {
        await storage.storeNormal(doc.name, doc.bytes);
        storedNames.add(doc.name);
      }
    }
    return outcome(
      ReceiveOpenStatus.emergencyStored,
      reasonsAr: warnings,
      storedNames: storedNames,
      receipt: opened.receipt,
    );
  }

  Map<int, List<int>> _blocksFor(
    ReceiveOpenRequest request,
    ArchiveManifest manifest,
    List<int> bytes,
  ) {
    if (request.receivedBlocks != null) return request.receivedBlocks!;
    final split = integrity.splitBlocks(bytes, manifest.blockSize);
    return {for (var i = 0; i < split.length; i++) i: split[i]};
  }

  bool _vaultReady(VaultSession? session) =>
      vaultMode.enabled &&
      vaultMode.unlocked &&
      session != null &&
      !session.closed;

  static String _extension(String fileName) {
    final lower = fileName.trim().toLowerCase();
    return lower.contains('.') ? lower.split('.').last : '';
  }

  static PackageKind _packageKindFor(String ext) => switch (ext) {
    'apks' => PackageKind.apks,
    'xapk' => PackageKind.xapk,
    _ => PackageKind.apk,
  };

  List<ArchiveEntryInfo>? _scanEntries(ReceiveOpenRequest request) {
    if (request.archiveEntries != null) return request.archiveEntries;
    final plan = request.extractionEntries;
    if (plan == null) return null;
    return [
      for (final e in plan)
        ArchiveEntryInfo(
          path: e.path,
          uncompressedBytes: e.declaredBytes,
          compressedBytes: e.compressedBytes ?? 0,
          isSymlink: e.isSymlink,
          isEncrypted: e.isEncrypted,
        ),
    ];
  }

  List<ArchiveEntryPlan>? _planEntries(ReceiveOpenRequest request) {
    if (request.extractionEntries != null) return request.extractionEntries;
    final entries = request.archiveEntries;
    if (entries == null) return null;
    return [
      for (final e in entries)
        ArchiveEntryPlan(
          path: e.path,
          declaredBytes: e.uncompressedBytes,
          compressedBytes: e.compressedBytes,
          isSymlink: e.isSymlink,
          isEncrypted: e.isEncrypted,
        ),
    ];
  }

  ApkInfo? _apkInfoFromParts(ReceiveOpenRequest request) {
    final parts = request.packageParts;
    if (parts == null) return null;
    final bases = parts.where((p) => p.role == PartRole.base).toList();
    if (bases.length != 1) {
      return const ApkInfo(hasManifest: false, dexCount: 0);
    }
    final base = bases.single;
    final installed = request.installedApp;
    return ApkInfo(
      hasManifest: base.packageName != null,
      dexCount: base.packageName == null ? 0 : 1,
      signerFingerprint: base.signerSha256,
      expectedSignerFingerprint:
          installed != null && installed.packageName == base.packageName
          ? installed.signerSha256
          : null,
    );
  }

  static bool _isBlobId(String blobId) =>
      blobId.isNotEmpty &&
      blobId.length <= 128 &&
      RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(blobId) &&
      !blobId.contains('..');

  static String _blobIdFor(String seed) {
    final cleaned = seed
        .replaceAll(RegExp(r'[^a-zA-Z0-9_.-]+'), '-')
        .replaceAll('..', '-');
    final trimmed = cleaned.length > 128
        ? cleaned.substring(0, 128)
        : cleaned;
    return trimmed.isEmpty ? 'received-blob' : trimmed;
  }
}