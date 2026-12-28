import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/edition.dart';
import '../core/l10n.dart';
import '../core/models.dart';
import '../core/qr_payload.dart';
import '../core/themes.dart';
import '../engine/ai_engine.dart';
import '../engine/download_service.dart';
import '../engine/multi_recipient_scheduler.dart';
import '../engine/network_qos_probe.dart';
import '../engine/turbo_engine.dart';
import '../engine/transfer_policy.dart';
import '../engine/vault_engine.dart';
import '../platform/native_bridge.dart';

class QrPairingOutcome {
  const QrPairingOutcome({
    required this.success,
    required this.message,
    this.peer,
    this.transferredCount = 0,
  });

  final bool success;
  final String message;
  final PeerDevice? peer;
  final int transferredCount;
}

/// Real-time batch transfer session powering the SHAREit-style Live Transfer Screen
/// (master top overall progress indicator + per-file progress bars & post-completion actions).
class ActiveTransferSession {
  ActiveTransferSession({
    required this.sessionId,
    required this.peerName,
    required this.isOutgoing,
    required this.items,
    this.peer,
    this.stageMessage = '',
    this.isConnecting = false,
    this.hasError = false,
    this.errorMessage,
  });

  final String sessionId;
  String peerName;
  final bool isOutgoing;
  final List<TransferItem> items;
  PeerDevice? peer;
  String stageMessage;
  bool isConnecting;
  bool hasError;
  String? errorMessage;

  int get totalBytes => items.fold(0, (a, b) => a + b.totalBytes);
  int get transferredBytes => items.fold(0, (a, b) => a + b.transferredBytes);
  int get completedCount =>
      items.where((i) => i.status == TransferStatus.completed).length;
  int get failedCount =>
      items.where((i) => i.status == TransferStatus.failed).length;
  int get totalCount => items.length;

  double get overallProgress {
    if (items.isEmpty) return 0.0;
    if (totalBytes <= 0) {
      return (completedCount / items.length).clamp(0.0, 1.0);
    }
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  bool get isFinished =>
      !isConnecting &&
      items.isNotEmpty &&
      (completedCount + failedCount) >= items.length;

  int get remainingBytes =>
      (totalBytes - transferredBytes).clamp(0, totalBytes).toInt();

  double get activeSpeedMBps => items
      .where((item) => item.status == TransferStatus.transferring)
      .fold<double>(0, (sum, item) => sum + item.speedMBps);

  int? get estimatedRemainingSeconds {
    if (isConnecting || hasError || failedCount > 0 || isFinished || remainingBytes <= 0) {
      return null;
    }
    if (!items.any((item) => item.status == TransferStatus.transferring)) {
      return null;
    }
    final speedBytesPerSecond = activeSpeedMBps * 1024 * 1024;
    if (!speedBytesPerSecond.isFinite || speedBytesPerSecond <= 0) {
      return null;
    }
    final seconds = remainingBytes / speedBytesPerSecond;
    if (!seconds.isFinite || seconds < 1 || seconds > 604800) return null;
    return seconds.ceil();
  }
}

class AppController extends ChangeNotifier {
  AppController({bool autoStartServer = true}) {
    _edition = TurboDropEdition.fromEnv();
    _aiPacks = buildInitialAiPacks(_edition);
    _initDefaults();
    // Theme choice is a user preference and must restore even when the local
    // transfer server is disabled (for example during tests or app startup).
    _loadThemePreferences();
    if (autoStartServer) {
      _initAsync();
    }
  }

  final TurboEngine _engine = TurboEngine();
  final DownloadService _downloadService = DownloadService();
  final VaultEngine _vaultEngine = VaultEngine();
  final List<ResilientDownloadTask> _resilientDownloads = [];
  final Random _rng = Random();
  bool _disposed = false;
  int _themePreferenceRevision = 0;
  Future<void> _themeWriteQueue = Future<void>.value();

  void _safeNotify() {
    if (!_disposed) notifyListeners();
  }

  AppLang _lang = AppLang.ar;
  TurboThemeId _themeId = TurboThemeId.turboNight;
  bool _themeDark = true;
  late TurboDropEdition _edition;
  SpeedProfile _speedProfile = SpeedProfile.hyperTurbo;
  TransferPriority _transferPriority = TransferPriority.balanced;
  TransferLaneSelection _laneSelection = TransferLaneSelection.automatic;
  CompatMode _compatMode = CompatMode.turboDropNative;

  bool _preserveExifDates = true;
  bool _skipDuplicates = true;
  bool _zeroCorruptionCheck = true;
  bool _aiAutoTunerEnabled = true;
  bool _aiSmartRedactEnabled = true;
  // Disabled until a real HEIC/MOV conversion pipeline is integrated.
  bool _aiSmartTranscodeEnabled = false;
  bool _aiSmartShrinkOptional = false;
  // Fail closed until cryptographic peer identity and revocation are enforced.
  bool _trustedAutoAccept = false;

  bool _receiveDirectToVault = false;
  bool _remoteInternetEnabled = false;
  String _remoteShareCode = '492-817';

  // Real LAN Radar, Auto-Activation Readiness, Live Session & Active Transfer state
  bool _isScanningPeers = false;
  bool _isReceiveRadarActive = false;
  bool _isActivatingHardware = false;
  String? _activationStatus;
  RealTransferProgress? _activeTopTransfer;
  ActiveTransferSession? _activeSession;
  int _sessionOpenCounter = 0;
  HardwareReadiness _hardwareReadiness = const HardwareReadiness(
    storageGranted: false,
    wifiEnabled: false,
    wifiConnected: false,
    bluetoothEnabled: false,
    locationEnabled: false,
    permissionsGranted: false,
    hotspotActive: false,
    hotspotSsid: '',
    hotspotPassword: '',
    localIp: '',
  );

  // TurboVault Pro state
  bool _vaultUnlocked = false;
  bool _vaultDecoyActive = false;
  bool _calculatorDisguiseEnabled = false;
  bool _antiScreenshotEnabled = true;
  String _vaultPin = '';
  String _decoyPin = '';
  bool _vaultPinConfigured = false;
  int _failedVaultAttempts = 0;
  DateTime? _vaultLockoutUntil;
  int _defaultBurnMinutes = 10;
  List<VaultEntry> _realVaultEntries = [];
  final List<IntruderLogEntry> _intruderLogs = [];

  String _deviceName = 'TurboDrop Device';
  String _destinationFolder = '/storage/emulated/0/Download/TurboDrop';
  final List<String> _folderPresets = [
    '/storage/emulated/0/Download/TurboDrop',
    '/storage/emulated/0/DCIM/TurboDrop_Studio',
    '/storage/emulated/0/Documents/Work',
  ];

  NativeCapabilities _capabilities = const NativeCapabilities(
    osName: 'Android',
    supportsBluetoothApkShare: true,
    supportsSplitApkAndObb: true,
    supportsWifiDirect5Ghz: true,
    supportsWhatsAppLocalBackup: true,
    supportsBiometricVault: true,
    defaultDownloadFolder: '/storage/emulated/0/Download/TurboDrop',
    vaultRootDir: '',
    internalStorageRoot: '/storage/emulated/0',
    hasStoragePermission: false,
  );

  DeviceStorageOverview _storageOverview = const DeviceStorageOverview(
    totalBytes: 0,
    usedBytes: 0,
    freeBytes: 0,
    photosCount: 0,
    videosCount: 0,
    audioCount: 0,
    docsCount: 0,
    appsCount: 0,
    hasPermission: false,
    internalRoot: '/storage/emulated/0',
  );

  WebDropStatus _webDropStatus = const WebDropStatus(
    isRunning: false,
    url: 'http://127.0.0.1:53318',
    localIp: '127.0.0.1',
    port: 53318,
    receivedFilesCount: 0,
  );
  Timer? _pairingTicketRefreshTimer;
  bool _refreshingPairingTicket = false;

  late List<AiPackModel> _aiPacks;
  List<PeerDevice> _peers = []; // Strictly REAL discovered peers only!
  final Map<String, TransferNetworkSnapshot> _qosByPeer = {};
  String? _selectedPeerId;
  final List<TransferItem> _transfers = [];
  final List<double> _speedHistory = [0, 0, 0, 0, 0, 0];
  double _currentSpeedMBps = 0.0;
  int _activeStreamCount = 0;

  // Phone Clone & Real Duplicate Scanner state
  bool _isCloneSender = true;
  bool _isPreparingMigration = false;
  late List<PhoneCloneCategory> _cloneCategories;
  late List<InstalledAppRecord> _installedApps;

  bool _isScanningDuplicates = false;
  List<DuplicateFileGroup> _duplicateGroups = [];

  AiCommandAction? _lastAiCommand;
  String? _bannerMessage;

  // Getters
  AppLang get lang => _lang;
  S get s => S(_lang);
  TurboThemeId get themeId => _themeId;
  bool get isDarkTheme => _themeDark;
  TurboThemeSpec get themeSpec => TurboThemes.byId(
    _themeId, brightness: _themeDark ? Brightness.dark : Brightness.light,
  );
  TurboDropEdition get edition => _edition;
  SpeedProfile get speedProfile => _speedProfile;
  TransferPriority get transferPriority => _transferPriority;
  TransferLaneSelection get laneSelection => _laneSelection;
  TransferPolicyDecision get transferPolicy => transferPolicyFor(selectedPeer);

  TransferPolicyDecision transferPolicyFor(PeerDevice? peer) =>
      TransferPolicy.decide(
        priority: _transferPriority,
        selection: _laneSelection,
        network: peer == null
            ? const TransferNetworkSnapshot(
                peerMaxStreams: 20,
                estimatedMbps: 0,
              )
            : _qosByPeer[peer.id] ?? TransferNetworkSnapshot(
                peerMaxStreams: peer.maxParallelStreams,
                estimatedMbps: peer.estimatedMbps,
              ),
        profileMaxStreams: _speedProfile.maxStreams,
      );
  CompatMode get compatMode => _compatMode;
  NativeCapabilities get capabilities => _capabilities;
  DeviceStorageOverview get storageOverview => _storageOverview;
  WebDropStatus get webDropStatus => _webDropStatus;
  List<AiPackModel> get aiPacks => List.unmodifiable(_aiPacks);
  List<PeerDevice> get peers => List.unmodifiable(_peers);
  bool get isScanningPeers => _isScanningPeers;
  bool get isReceiveRadarActive => _isReceiveRadarActive;
  bool get isActivatingHardware => _isActivatingHardware;
  String? get activationStatus => _activationStatus;
  HardwareReadiness get hardwareReadiness => _hardwareReadiness;
  RealTransferProgress? get activeTopTransfer => _activeTopTransfer;
  ActiveTransferSession? get activeSession => _activeSession;
  int get sessionOpenCounter => _sessionOpenCounter;

  String get effectiveLocalIp =>
      _hardwareReadiness.localIp.isNotEmpty &&
          _hardwareReadiness.localIp != '127.0.0.1'
      ? _hardwareReadiness.localIp
      : _webDropStatus.localIp;

  PeerDevice? get selectedPeer => _peers.isEmpty
      ? null
      : _peers.firstWhere(
          (p) => p.id == _selectedPeerId,
          orElse: () => _peers.first,
        );
  List<TransferItem> get transfers => List.unmodifiable(_transfers);
  List<ResilientDownloadTask> get resilientDownloads =>
      List.unmodifiable(_resilientDownloads);
  List<double> get speedHistory => List.unmodifiable(_speedHistory);
  double get currentSpeedMBps => _currentSpeedMBps;
  int get activeStreamCount => _activeStreamCount;
  String get deviceName => _deviceName;
  String get destinationFolder => _destinationFolder;
  List<String> get folderPresets => List.unmodifiable(_folderPresets);
  bool get preserveExifDates => _preserveExifDates;
  bool get skipDuplicates => _skipDuplicates;
  bool get zeroCorruptionCheck => _zeroCorruptionCheck;
  bool get aiAutoTunerEnabled => _aiAutoTunerEnabled;
  bool get aiSmartRedactEnabled => _aiSmartRedactEnabled;
  bool get aiSmartTranscodeEnabled => _aiSmartTranscodeEnabled;
  bool get aiSmartShrinkOptional => _aiSmartShrinkOptional;
  bool get trustedAutoAccept => _trustedAutoAccept;
  bool get receiveDirectToVault => _receiveDirectToVault;
  bool get remoteInternetEnabled => _remoteInternetEnabled;
  String get remoteShareCode => _remoteShareCode;
  bool get vaultUnlocked => _vaultUnlocked;
  bool get vaultDecoyActive => _vaultDecoyActive;
  bool get calculatorDisguiseEnabled => _calculatorDisguiseEnabled;
  bool get antiScreenshotEnabled => _antiScreenshotEnabled;
  String get vaultPin => _vaultPin;
  String get decoyPin => _decoyPin;
  bool get hasVaultPinSetup => _vaultPinConfigured;
  int get defaultBurnMinutes => _defaultBurnMinutes;
  List<VaultEntry> get realVaultEntries => List.unmodifiable(_realVaultEntries);
  List<IntruderLogEntry> get intruderLogs => List.unmodifiable(_intruderLogs);
  bool get isCloneSender => _isCloneSender;
  bool get isPreparingMigration => _isPreparingMigration;
  List<PhoneCloneCategory> get cloneCategories =>
      List.unmodifiable(_cloneCategories);
  List<InstalledAppRecord> get installedApps =>
      List.unmodifiable(_installedApps);
  bool get isScanningDuplicates => _isScanningDuplicates;
  List<DuplicateFileGroup> get duplicateGroups =>
      List.unmodifiable(_duplicateGroups);
  int get totalDuplicateReclaimableBytes =>
      _duplicateGroups.fold<int>(0, (sum, g) => sum + g.reclaimableBytes);
  AiCommandAction? get lastAiCommand => _lastAiCommand;
  String? get bannerMessage => _bannerMessage;

  AiTunerRecommendation get liveTuner => TurboAiEngine.tuneForLink(
    profile: _speedProfile,
    peer: selectedPeer,
    isManySmallFiles: false,
  );

  bool isPackInstalled(String packId) =>
      _aiPacks.any((p) => p.id == packId && p.isInstalled);

  void _initDefaults() {
    _peers = []; // Strictly real LAN devices only!
    _cloneCategories = [
      const PhoneCloneCategory(
        id: 'photos',
        titleAr: 'الصور (Gallery Photos)',
        titleEn: 'Gallery Photos',
        subtitleAr: 'نقل صور الاستوديو الحقيقية بالجودة الأصلية بدون ضغط',
        subtitleEn: 'Transfer real gallery photos at original lossless quality',
        itemCount: 0,
        sizeGb: 0,
        clutterGb: 0,
        selected: true,
        androidOnly: false,
        includesExifOrObbNoteAr: 'يعمل مع أندرويد وآيفون عبر جسر Wi-Fi المباشر',
        includesExifOrObbNoteEn: 'Works on Android & iPhone over direct Wi-Fi',
      ),
      const PhoneCloneCategory(
        id: 'videos',
        titleAr: 'الفيديوهات (Videos)',
        titleEn: 'Videos',
        subtitleAr: 'نقل مقاطع الفيديو الحقيقية بوضع المسارات المتوازية',
        subtitleEn: 'Transfer real video clips over multi-lane Hyper-Turbo',
        itemCount: 0,
        sizeGb: 0,
        clutterGb: 0,
        selected: true,
        androidOnly: false,
        includesExifOrObbNoteAr: 'تدفق مباشر من القرص بدون استهلاك الذاكرة',
        includesExifOrObbNoteEn: 'Streaming disk-to-socket I/O with low RAM use',
      ),
      const PhoneCloneCategory(
        id: 'contacts',
        titleAr: 'جهات الاتصال والأسماء (vCard .vcf حقيقي)',
        titleEn: 'Contacts & Phonebook (Real .vcf)',
        subtitleAr: 'تصدير حقيقي لكل الأسماء والأرقام مع إزالة التكرار تلقائياً',
        subtitleEn: 'Real ContactsContract export to deduplicated vCard 3.0 .vcf',
        itemCount: 0,
        sizeGb: 0,
        clutterGb: 0,
        selected: true,
        androidOnly: false,
        includesExifOrObbNoteAr: 'ملف .vcf قياسي يفتح مباشرة على أندرويد وآيفون',
        includesExifOrObbNoteEn: 'Standard .vcf imports natively on Android & iPhone',
      ),
      const PhoneCloneCategory(
        id: 'audio',
        titleAr: 'الصوتيات والتسجيلات (Audio)',
        titleEn: 'Audio & Recordings',
        subtitleAr: 'جميع المقاطع الصوتية والتسجيلات المحفوظة على جهازك',
        subtitleEn: 'All saved audio tracks and voice recordings on device',
        itemCount: 0,
        sizeGb: 0,
        clutterGb: 0,
        selected: true,
        androidOnly: false,
        includesExifOrObbNoteAr: 'نقل مباشر 100% بدون تعديل الجودة',
        includesExifOrObbNoteEn: '100% lossless direct file transfer',
      ),
      const PhoneCloneCategory(
        id: 'docs',
        titleAr: 'المستندات وملفات PDF',
        titleEn: 'Documents & PDFs',
        subtitleAr: 'ملفات PDF والأوفيس والملفات المضغوطة من ذاكرة الجهاز',
        subtitleEn: 'PDFs, Office documents, and archives from device storage',
        itemCount: 0,
        sizeGb: 0,
        clutterGb: 0,
        selected: true,
        androidOnly: false,
        includesExifOrObbNoteAr: 'تخطي التكرار بفضل الفحص الحقيقي',
        includesExifOrObbNoteEn: 'Verified byte-for-byte with CRC32',
      ),
      const PhoneCloneCategory(
        id: 'apps_apk',
        titleAr: 'ملفات تثبيت التطبيقات المثبتة (APKs)',
        titleEn: 'Installed App APKs (Android)',
        subtitleAr: 'استخراج ملفات APK للتطبيقات المثبتة لنقلها لأندرويد آخر',
        subtitleEn: 'Extracts installed user APKs for transfer to another Android',
        itemCount: 0,
        sizeGb: 0,
        clutterGb: 0,
        selected: false,
        androidOnly: true,
        includesExifOrObbNoteAr: 'ملاحظة: أندرويد لا يسمح بنقل بيانات التطبيقات الخاصة أو قاعدة بيانات واتساب بدون Root',
        includesExifOrObbNoteEn: 'Note: Android sandboxes private app data & WhatsApp DBs without root',
      ),
    ];

    _installedApps = [];
  }

  Future<void> _initAsync() async {
    await _loadTransferPreferences();
    if (_disposed) return;
    _capabilities = await NativePlatformBridge.loadCapabilities();
    if (_disposed) return;
    _destinationFolder = _capabilities.defaultDownloadFolder;
    _deviceName = _capabilities.osName;

    await _vaultEngine.initialize(
      rootDir: _capabilities.vaultRootDir,
      pin: _vaultPin,
    );
    if (_disposed) return;
    _vaultPinConfigured = await _vaultEngine.hasPersistedPinConfig();
    if (_disposed) return;
    // Never provision a predictable default PIN. First-run setup is explicit.
    // Existing encrypted vaults are loaded only after the user authenticates.
    _realVaultEntries = [];

    _webDropStatus = await _engine.startLocalServer(
      deviceName: _deviceName,
      destinationFolder: _destinationFolder,
      speedProfile: _speedProfile,
    );
    if (_disposed) return;
    _startPairingTicketRefresh();

    await refreshDeviceStorage();
    if (_disposed) return;

    _engine.onPeerDiscovered.listen((peer) {
      if (_disposed) return;
      _upsertPeer(peer);
    });

    // Receiver immediately receives full file batch manifest -> opens SHAREit-style Live Transfer Screen!
    _engine.onIncomingSession.listen((incomingSession) {
      if (_disposed) return;
      final items = incomingSession.files
          .map(
            (f) => TransferItem(
              id: '${incomingSession.sessionId}_${f.fileName}',
              fileName: f.fileName,
              peerName: incomingSession.peerName,
              totalBytes: f.sizeBytes,
              transferredBytes: 0,
              speedMBps: 0,
              activeStreams: 0,
              status: TransferStatus.queued,
              isOutgoing: false,
              destinationFolder: _destinationFolder,
              checksumShort: 'WAIT',
              category: f.category,
              isStreamable: true,
            ),
          )
          .toList();
      _activeSession = ActiveTransferSession(
        sessionId: incomingSession.sessionId,
        peerName: incomingSession.peerName,
        isOutgoing: false,
        items: items,
        isConnecting: false,
        stageMessage: s.t(
          '⚡ متصل مع ${incomingSession.peerName} — جاري استقبال ${items.length} ملف...',
          '⚡ Connected to ${incomingSession.peerName} — receiving ${items.length} file(s)...',
        ),
      );
      _sessionOpenCounter++;
      _safeNotify();
    });

    // Real-time incoming byte progress for Receiver's pinned top bar & Live Session!
    _engine.onIncomingProgress.listen((prog) {
      if (_disposed) return;
      _applyLiveProgress(prog);
    });

    // Real completed incoming file commit (save to folder OR encrypt to Vault!)
    _engine.onIncomingWebFile.listen((incoming) async {
      if (_disposed) return;

      var routedVault = false;
      final shouldVault = _receiveDirectToVault || incoming.vaultToVault;
      if (shouldVault && !incoming.savedPath.startsWith('memory://')) {
        final imported = await _vaultEngine.importRealFile(
          sourcePath: incoming.savedPath,
          fileName: incoming.fileName,
          pin: _vaultPin,
          decoyMode: false,
          redactedSensitiveData: _aiSmartRedactEnabled,
        );
        if (imported != null) {
          routedVault = true;
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(
            incoming.savedPath,
          );
          final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
          _realVaultEntries = await _vaultEngine.loadEntries(
            decoyMode: _vaultDecoyActive,
            pin: activePin,
          );
        }
      } else if (!incoming.savedPath.startsWith('memory://')) {
        await NativePlatformBridge.scanMediaFile(incoming.savedPath);
      }

      final existingIdx = _transfers.indexWhere(
        (t) =>
            !t.isOutgoing &&
            t.fileName == incoming.fileName &&
            (t.localFilePath == null || t.localFilePath!.isEmpty),
      );
      final completedItem = TransferItem(
        id: existingIdx != -1
            ? _transfers[existingIdx].id
            : 'recv_${incoming.fileName}_${DateTime.now().millisecondsSinceEpoch}',
        fileName: incoming.fileName,
        peerName: incoming.senderName,
        totalBytes: incoming.sizeBytes,
        transferredBytes: incoming.sizeBytes,
        speedMBps: existingIdx != -1 && _transfers[existingIdx].speedMBps > 0
            ? _transfers[existingIdx].speedMBps
            : (_currentSpeedMBps > 0 ? _currentSpeedMBps : 12.0),
        activeStreams: 4,
        status: TransferStatus.completed,
        isOutgoing: false,
        destinationFolder: routedVault
            ? '🔒 TurboVault (Encrypted & Hidden)'
            : incoming.savedPath,
        localFilePath: routedVault ? null : incoming.savedPath,
        checksumShort: incoming.checksumHex,
        category: routedVault ? 'Direct-to-Vault 🔒' : 'Received File',
        isVaulted: routedVault,
        isStreamable: true,
        aiSafetyScore: 99,
        aiNote: routedVault
            ? '🔒 تم الاستقبال والتشفير مباشرة في الخزنة الآمنة!'
            : '✅ اضغط للتشغيل أو الفتح • ${incoming.savedPath}',
      );
      if (existingIdx != -1) {
        _transfers[existingIdx] = completedItem;
      } else {
        _upsertTransferRecord(completedItem);
      }
      _syncItemIntoActiveSession(completedItem, createIfMissing: true);
      _safeNotify();
    });

    _safeNotify();
  }

  void _syncItemIntoActiveSession(
    TransferItem item, {
    bool createIfMissing = false,
  }) {
    if (_activeSession == null) {
      if (!createIfMissing) return;
      _activeSession = ActiveTransferSession(
        sessionId: 'auto_${DateTime.now().millisecondsSinceEpoch}',
        peerName: item.peerName,
        isOutgoing: item.isOutgoing,
        items: [item],
        isConnecting: false,
      );
      _sessionOpenCounter++;
      return;
    }
    final sess = _activeSession!;
    sess.isConnecting = false;
    final idx = sess.items.indexWhere(
      (i) =>
          i.id == item.id ||
          (i.peerId == item.peerId &&
              i.localFilePath != null &&
              item.localFilePath != null &&
              i.localFilePath == item.localFilePath) ||
          (i.peerId == item.peerId &&
              i.localFilePath == null &&
              item.localFilePath == null &&
              i.fileName == item.fileName),
    );
    if (idx == -1) {
      sess.items.add(item);
    } else {
      sess.items[idx] = item;
    }
    if (sess.failedCount > 0) {
      sess.hasError = true;
      sess.errorMessage ??= s.t(
        'بعض الملفات لم يكتمل نقلها. يمكنك إعادة محاولة الملفات الفاشلة.',
        'Some files did not finish. Retry the failed files to complete the batch.',
      );
      if (sess.isFinished) {
        sess.stageMessage = s.t(
          '⚠️ اكتمل نقل ${sess.completedCount} من ${sess.totalCount} ملف؛ ${sess.failedCount} ملف فشل.',
          '⚠️ ${sess.completedCount}/${sess.totalCount} files completed; ${sess.failedCount} failed.',
        );
      }
    } else if (sess.isFinished) {
      sess
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = s.t(
          '✅ اكتمل نقل ${sess.completedCount} من ${sess.totalCount} ملف بنجاح 100%!',
          '✅ Completed ${sess.completedCount}/${sess.totalCount} file(s) 100%!',
        );
    }
  }

  void _upsertPeer(PeerDevice peer) {
    final idx = _peers.indexWhere((p) => p.ip == peer.ip && p.port == peer.port);
    if (idx == -1) {
      _peers = [peer, ..._peers];
      _selectedPeerId ??= peer.id;
    } else {
      _peers = List<PeerDevice>.from(_peers)
        ..[idx] = peer.copyWith(isTrusted: _peers[idx].isTrusted);
    }
    _safeNotify();
  }

  void _applyLiveProgress(
    RealTransferProgress prog, {
    String? localFilePath,
  }) {
    _activeTopTransfer = prog;
    _currentSpeedMBps = prog.completed || prog.failed ? 0.0 : prog.speedMBps;
    _activeStreamCount = prog.completed || prog.failed ? 0 : prog.activeStreams;
    if (prog.speedMBps > 0) {
      _speedHistory.add(prog.speedMBps);
      if (_speedHistory.length > 18) _speedHistory.removeAt(0);
    }

    final idx = _transfers.indexWhere((t) => t.id == prog.transferId);
    final existingPath = idx != -1 ? _transfers[idx].localFilePath : null;
    final resolvedPath =
        localFilePath ??
        existingPath ??
        (!prog.isOutgoing && _destinationFolder.startsWith('/')
            ? '${_destinationFolder.endsWith('/') ? _destinationFolder : '$_destinationFolder/'}${prog.fileName}'
            : null);

    final status = prog.failed
        ? TransferStatus.failed
        : prog.completed
        ? TransferStatus.completed
        : prog.paused
        ? TransferStatus.paused
        : TransferStatus.transferring;

    final updated = TransferItem(
      id: prog.transferId,
      fileName: prog.fileName,
      peerName: prog.peerName,
      peerId: prog.peerId,
      totalBytes: prog.totalBytes,
      transferredBytes: prog.transferredBytes,
      speedMBps: prog.paused ? 0.0 : prog.speedMBps,
      activeStreams: prog.paused ? 0 : prog.activeStreams,
      status: status,
      isOutgoing: prog.isOutgoing,
      isEncrypted: prog.isEncrypted,
      destinationFolder: resolvedPath ?? _destinationFolder,
      localFilePath: resolvedPath,
      checksumShort: prog.completed ? 'CRC32 OK' : (prog.paused ? 'PAUSED' : 'LIVE'),
      category: prog.isOutgoing ? 'Real LAN Send' : 'Real LAN Receive',
      isStreamable: true,
      aiNote: prog.failed
          ? (prog.errorMessage ?? 'Transfer failed')
          : prog.completed
          ? '✅ اكتمل بنجاح (${prog.speedMBps.toStringAsFixed(1)} MB/s) — اضغط للفتح أو التشغيل'
          : prog.paused
          ? '⏸️ متوقف مؤقتاً — اضغط استكمال للمتابعة من نفس النقطة'
          : '⚡ ${prog.speedMBps.toStringAsFixed(1)} MB/s • ${prog.activeStreams}x Lanes',
    );
    if (idx == -1) {
      _transfers.insert(0, updated);
    } else {
      _transfers[idx] = updated;
    }
    _syncItemIntoActiveSession(updated, createIfMissing: !prog.isOutgoing);
    _safeNotify();
  }

  void _upsertTransferRecord(TransferItem item) {
    _transfers.insert(0, item);
  }

  void dismissTopTransferBar() {
    _activeTopTransfer = null;
    notifyListeners();
  }

  Future<void> refreshDeviceStorage() async {
    _storageOverview = await NativePlatformBridge.getStorageOverview();
    final realApps = await NativePlatformBridge.listInstalledApps();
    if (realApps.isNotEmpty) {
      _installedApps = realApps.take(40).map((a) {
        final shield = TurboAiEngine.inspectApk(
          appName: a.name,
          packageName: a.packageName ?? '',
          permissions: a.permissions,
        );
        return InstalledAppRecord(
          name: a.name,
          packageName: a.packageName ?? '',
          sizeMb: a.sizeBytes / (1024 * 1024),
          splitApkCount: a.splitApkCount,
          hasObbData: a.hasObbData,
          permissions: a.permissions,
          trustScore: shield.trustScore,
          riskSummaryAr: shield.verdictAr,
          riskSummaryEn: shield.verdictEn,
        );
      }).toList();
    }

    // Update Smart Migration categories with REAL counts from this device!
    _cloneCategories = _cloneCategories.map((cat) {
      return switch (cat.id) {
        'photos' => PhoneCloneCategory(
            id: cat.id,
            titleAr: cat.titleAr,
            titleEn: cat.titleEn,
            subtitleAr: cat.subtitleAr,
            subtitleEn: cat.subtitleEn,
            itemCount: _storageOverview.photosCount,
            sizeGb: 0,
            clutterGb: 0,
            selected: cat.selected,
            androidOnly: cat.androidOnly,
            includesExifOrObbNoteAr: cat.includesExifOrObbNoteAr,
            includesExifOrObbNoteEn: cat.includesExifOrObbNoteEn,
          ),
        'videos' => PhoneCloneCategory(
            id: cat.id,
            titleAr: cat.titleAr,
            titleEn: cat.titleEn,
            subtitleAr: cat.subtitleAr,
            subtitleEn: cat.subtitleEn,
            itemCount: _storageOverview.videosCount,
            sizeGb: 0,
            clutterGb: 0,
            selected: cat.selected,
            androidOnly: cat.androidOnly,
            includesExifOrObbNoteAr: cat.includesExifOrObbNoteAr,
            includesExifOrObbNoteEn: cat.includesExifOrObbNoteEn,
          ),
        'audio' => PhoneCloneCategory(
            id: cat.id,
            titleAr: cat.titleAr,
            titleEn: cat.titleEn,
            subtitleAr: cat.subtitleAr,
            subtitleEn: cat.subtitleEn,
            itemCount: _storageOverview.audioCount,
            sizeGb: 0,
            clutterGb: 0,
            selected: cat.selected,
            androidOnly: cat.androidOnly,
            includesExifOrObbNoteAr: cat.includesExifOrObbNoteAr,
            includesExifOrObbNoteEn: cat.includesExifOrObbNoteEn,
          ),
        'docs' => PhoneCloneCategory(
            id: cat.id,
            titleAr: cat.titleAr,
            titleEn: cat.titleEn,
            subtitleAr: cat.subtitleAr,
            subtitleEn: cat.subtitleEn,
            itemCount: _storageOverview.docsCount,
            sizeGb: 0,
            clutterGb: 0,
            selected: cat.selected,
            androidOnly: cat.androidOnly,
            includesExifOrObbNoteAr: cat.includesExifOrObbNoteAr,
            includesExifOrObbNoteEn: cat.includesExifOrObbNoteEn,
          ),
        'apps_apk' => PhoneCloneCategory(
            id: cat.id,
            titleAr: cat.titleAr,
            titleEn: cat.titleEn,
            subtitleAr: cat.subtitleAr,
            subtitleEn: cat.subtitleEn,
            itemCount: _storageOverview.appsCount,
            sizeGb: 0,
            clutterGb: 0,
            selected: cat.selected,
            androidOnly: cat.androidOnly,
            includesExifOrObbNoteAr: cat.includesExifOrObbNoteAr,
            includesExifOrObbNoteEn: cat.includesExifOrObbNoteEn,
          ),
        _ => cat,
      };
    }).toList();

    _safeNotify();
  }

  Future<bool> requestStorageAccessAndRefresh() async {
    final ok = await NativePlatformBridge.requestStoragePermissions();
    await refreshDeviceStorage();
    return ok;
  }

  // ===================== REAL RADAR & REAL FILE TRANSFER =====================

  Future<void> startReceiveRadar() async {
    _isReceiveRadarActive = true;
    await _engine.setReceiveMode(true);
    _webDropStatus = await _engine.startLocalServer(
      deviceName: _deviceName,
      destinationFolder: _destinationFolder,
      speedProfile: _speedProfile,
    );
    _safeNotify();
    unawaited(scanRadar());
  }

  Future<void> stopReceiveRadar() async {
    _isReceiveRadarActive = false;
    await _engine.setReceiveMode(false);
    _safeNotify();
  }

  Future<void> scanRadar() async {
    if (_isScanningPeers) return;
    _isScanningPeers = true;
    _safeNotify();
    try {
      await _engine.scanLanPeers(deviceName: _deviceName);
    } finally {
      _isScanningPeers = false;
      _safeNotify();
    }
  }

  Future<PeerDevice?> connectPeerByIp(
    String rawIp, {
    int port = 53318,
    String sessionToken = '',
  }) async {
    final ip = rawIp.trim().replaceAll('http://', '').split('/').first;
    String host = ip;
    int parsedPort = port;
    if (ip.contains(':')) {
      final parts = ip.split(':');
      host = parts[0];
      parsedPort = int.tryParse(parts[1]) ?? port;
    }
    final peer = await _engine.probePeerByIp(
      host,
      port: parsedPort,
      sessionToken: sessionToken,
    );
    if (peer != null) {
      _upsertPeer(peer);
      _selectedPeerId = peer.id;
      _safeNotify();
    }
    return peer;
  }

  /// Measures the peer's real UDP RTT/probe-loss and reads native battery/
  /// thermal telemetry before lane policy is evaluated for this transfer.
  Future<void> _refreshPeerQos(PeerDevice peer) async {
    try {
      final measured = await TransferQosMonitor.measure(
        host: peer.ip,
        port: 53317,
        attempts: 4,
        timeout: const Duration(milliseconds: 250),
      );
      _qosByPeer[peer.id] = measured.toPolicySnapshot(
        peerMaxStreams: peer.maxParallelStreams,
        estimatedMbps: peer.estimatedMbps,
      );
      _safeNotify();
    } catch (_) {
      // Keep the explicitly unmeasured fallback; never fabricate telemetry.
    }
  }

  void clearActiveSessionForPairing() {
    _activeSession = null;
    _safeNotify();
  }

  /// Starts an immediate SHAREit-style Live Transfer Session in UI so user sees
  /// the dedicated transfer screen the millisecond QR is scanned or peer is tapped!
  void beginSessionForUi({
    required bool isOutgoing,
    required String peerName,
    List<DeviceFileEntry> files = const [],
    PeerDevice? peer,
    bool isConnecting = true,
    String stageMessage = '',
  }) {
    final sessionId = 'sess_${DateTime.now().millisecondsSinceEpoch}';
    final items = files
        .where((f) => !f.isDirectory && f.path.isNotEmpty)
        .map(
          (f) => TransferItem(
            id: '${sessionId}_${f.name}',
            fileName: f.name,
            peerName: peerName,
            peerId: peer?.id ?? '',
            totalBytes: f.sizeBytes,
            transferredBytes: 0,
            speedMBps: 0,
            activeStreams: 0,
            status: TransferStatus.queued,
            isOutgoing: isOutgoing,
            destinationFolder: f.path,
            localFilePath: f.path,
            checksumShort: 'WAIT',
            category: f.folder.isNotEmpty ? f.folder : 'File',
            isStreamable: true,
          ),
        )
        .toList();
    _activeSession = ActiveTransferSession(
      sessionId: sessionId,
      peerName: peerName,
      isOutgoing: isOutgoing,
      items: items,
      peer: peer,
      isConnecting: isConnecting,
      stageMessage: stageMessage,
    );
    _safeNotify();
  }

  /// Automatically starts LocalOnlyHotspot when the device is NOT connected to a
  /// Wi-Fi router (e.g. 4G only), so the QR code ALWAYS embeds a real reachable
  /// Hotspot SSID + Password + SoftAP IP instead of an unreachable 4G IP!
  Future<HotspotInfo> ensureHotspotActiveIfOffline() async {
    final r = await refreshHardwareReadiness();
    if (r.hotspotActive) {
      return HotspotInfo(
        active: true,
        ssid: r.hotspotSsid,
        password: r.hotspotPassword,
        ip: r.localIp,
      );
    }
    if (r.wifiConnected &&
        r.localIp.startsWith('192.168.') &&
        r.localIp != '192.168.43.1') {
      return HotspotInfo(active: false, ip: r.localIp);
    }
    // Not connected to a Wi-Fi router -> auto-start LocalOnlyHotspot just like SHAREit!
    return toggleLocalHotspot();
  }

  /// Sends every selected file to several paired recipients in parallel.
  /// A shared chunk coordinator enforces one global 20-lane budget and rotates
  /// work fairly between independent peer sessions.
  Future<int> sendFilesToPeers({
    required List<PeerDevice> peers,
    required List<DeviceFileEntry> files,
    bool vaultToVault = false,
  }) async {
    final sendable = files
        .where((file) => !file.isDirectory && file.path.isNotEmpty)
        .toList(growable: false);
    final uniquePeers = <String, PeerDevice>{};
    for (final peer in peers) {
      if (peer.sessionToken.isNotEmpty) uniquePeers[peer.id] = peer;
    }
    final recipients = uniquePeers.values.toList(growable: false);
    if (sendable.isEmpty || recipients.length < 2) return 0;

    final batchId =
        'multi_${DateTime.now().microsecondsSinceEpoch}_${_rng.nextInt(1 << 30).toRadixString(16)}';
    final transferIds = <String, String>{};
    final sessionItems = <TransferItem>[];
    for (var peerIndex = 0; peerIndex < recipients.length; peerIndex++) {
      final peer = recipients[peerIndex];
      for (var fileIndex = 0; fileIndex < sendable.length; fileIndex++) {
        final file = sendable[fileIndex];
        final transferId = '${batchId}_p${peerIndex}_f$fileIndex';
        transferIds['${peer.id}:$fileIndex'] = transferId;
        sessionItems.add(
          TransferItem(
            id: transferId,
            fileName: file.name,
            peerName: peer.name,
            peerId: peer.id,
            totalBytes: file.sizeBytes,
            transferredBytes: 0,
            speedMBps: 0,
            activeStreams: 0,
            status: TransferStatus.queued,
            isOutgoing: true,
            destinationFolder: vaultToVault ? '🔒 TurboVault' : _destinationFolder,
            localFilePath: file.path,
            checksumShort: 'QUEUED',
            category: file.folder.isNotEmpty ? file.folder : 'File',
            isVaulted: vaultToVault,
          ),
        );
      }
    }

    _activeSession = ActiveTransferSession(
      sessionId: batchId,
      peerName: '${recipients.length} recipients',
      isOutgoing: true,
      peer: recipients.first,
      items: sessionItems,
      isConnecting: true,
      stageMessage: s.t(
        '⚡ جاري تجهيز إرسال ${sendable.length} ملف إلى ${recipients.length} أجهزة...',
        '⚡ Preparing ${sendable.length} file(s) for ${recipients.length} recipients...',
      ),
    );
    _sessionOpenCounter++;
    for (final item in sessionItems) {
      _upsertTransferRecord(item);
    }
    _safeNotify();

    final coordinator = MultiRecipientChunkCoordinator(
      expectedPeerIds: recipients.map((peer) => peer.id).toSet(),
      maxConcurrentChunks: 20,
    );
    var succeeded = 0;
    final total = recipients.length * sendable.length;

    void setItemFailed(String transferId, String reason) {
      final index = _transfers.indexWhere((item) => item.id == transferId);
      if (index < 0) return;
      final failed = _transfers[index].copyWith(
        status: TransferStatus.failed,
        speedMBps: 0,
        activeStreams: 0,
        checksumShort: 'FAILED',
        aiNote: reason,
      );
      _transfers[index] = failed;
      _syncItemIntoActiveSession(failed, createIfMissing: true);
    }

    await _engine.setSharedSendQueue(sendable.map((file) => file.path).toList());
    try {
      final results = await Future.wait(
        recipients.asMap().entries.map((entry) async {
          final peerIndex = entry.key;
          final peer = entry.value;
          final peerSessionId = '${batchId}_peer_$peerIndex';
          var peerSucceeded = 0;
          try {
            final manifestAccepted = await _engine.notifySessionStart(
              peer: peer,
              sessionId: peerSessionId,
              senderName: _deviceName,
              files: sendable
                  .map(
                    (file) => SessionManifestFile(
                      fileName: file.name,
                      sizeBytes: file.sizeBytes,
                      category: file.folder.isNotEmpty ? file.folder : 'File',
                      localPath: file.path,
                    ),
                  )
                  .toList(growable: false),
            );
            if (!manifestAccepted) {
              coordinator.markPeerFailed(peer.id);
              for (var fileIndex = 0; fileIndex < sendable.length; fileIndex++) {
                setItemFailed(
                  transferIds['${peer.id}:$fileIndex']!,
                  'Receiver did not acknowledge this recipient manifest.',
                );
              }
              return 0;
            }

            for (var fileIndex = 0; fileIndex < sendable.length; fileIndex++) {
              final file = sendable[fileIndex];
              final transferId = transferIds['${peer.id}:$fileIndex']!;
              final lanes = min(8, transferPolicyFor(peer).applicationLanes).clamp(1, 8).toInt();
              final result = await _engine.sendRealFileToPeer(
                peer: peer,
                filePath: file.path,
                fileName: file.name,
                senderName: _deviceName,
                speedProfile: _speedProfile,
                maxParallelStreams: lanes,
                vaultToVault: vaultToVault,
                transferIdOverride: transferId,
                schedulerSessionId: peerSessionId,
                scheduleChunk: coordinator.schedule,
                onProgress: (progress) => _applyLiveProgress(
                  progress,
                  localFilePath: file.path,
                ),
              );
              if (result.success) {
                peerSucceeded++;
              } else {
                setItemFailed(
                  transferId,
                  result.errorMessage ?? 'Transfer failed for ${peer.name}.',
                );
                coordinator.markPeerFailed(peer.id);
                for (var remaining = fileIndex + 1;
                    remaining < sendable.length;
                    remaining++) {
                  setItemFailed(
                    transferIds['${peer.id}:$remaining']!,
                    'Recipient session stopped after an earlier file failed.',
                  );
                }
                break;
              }
            }
            coordinator.markPeerComplete(peer.id);
            return peerSucceeded;
          } catch (error) {
            coordinator.markPeerFailed(peer.id);
            for (var fileIndex = 0; fileIndex < sendable.length; fileIndex++) {
              setItemFailed(
                transferIds['${peer.id}:$fileIndex']!,
                error.toString(),
              );
            }
            return peerSucceeded;
          }
        }),
      );

      succeeded = results.fold<int>(0, (sum, value) => sum + value);
    } finally {
      await _engine.setSharedSendQueue(const []);
    }

    if (_activeSession != null) {
      _activeSession!
        ..isConnecting = false
        ..stageMessage = succeeded == total
            ? s.t(
                '✅ اكتمل الإرسال إلى كل الأجهزة: $succeeded من $total عملية نقل.',
                '✅ All recipients completed: $succeeded of $total file transfers.',
              )
            : s.t(
                '⚠️ اكتمل $succeeded من $total عملية نقل. راجع حالة كل جهاز وملف.',
                '⚠️ Completed $succeeded of $total transfers. Review each recipient and file.',
              );
      if (succeeded < total) {
        _activeSession!
          ..hasError = true
          ..errorMessage = s.t(
            'بعض عمليات النقل فشلت. كل جهاز وملف له حالة مستقلة ويمكن إعادة محاولته.',
            'Some transfers failed. Each recipient/file has an independent status and can be retried.',
          );
      }
    }
    _bannerMessage = _activeSession?.stageMessage;
    _safeNotify();
    return succeeded;
  }

  /// Publishes real selected files to Web Drop queue, notifies Receiver with the
  /// full batch manifest so Receiver opens the Live Transfer Screen, AND streams
  /// every real file byte-by-byte over HTTP Chunked + CRC32 directly to [peer]!
  Future<int> sendFilesToPeer({
    required PeerDevice peer,
    required List<DeviceFileEntry> files,
    bool vaultToVault = false,
  }) async {
    final sendable = files
        .where((f) => !f.isDirectory && f.path.isNotEmpty)
        .toList();
    if (sendable.isEmpty) return 0;

    if (_activeSession == null || !_activeSession!.isOutgoing) {
      beginSessionForUi(
        isOutgoing: true,
        peerName: peer.name,
        files: sendable,
        peer: peer,
        isConnecting: false,
        stageMessage: s.t(
          '⚡ متصل بـ ${peer.name} — جاري إرسال ${sendable.length} ملف...',
          '⚡ Connected to ${peer.name} — sending ${sendable.length} file(s)...',
        ),
      );
    } else {
      _activeSession!
        ..peer = peer
        ..peerName = peer.name
        ..isConnecting = false
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = s.t(
          '⚡ متصل بـ ${peer.name} — جاري إرسال ${sendable.length} ملف...',
          '⚡ Connected to ${peer.name} — sending ${sendable.length} file(s)...',
        );
      _safeNotify();
    }

    await _engine.setSharedSendQueue(sendable.map((f) => f.path).toList());

    // Push full file list manifest to Receiver so Receiver opens TransferSessionScreen immediately!
    final manifestAccepted = await _engine.notifySessionStart(
      peer: peer,
      sessionId:
          _activeSession?.sessionId ??
          'sess_${DateTime.now().millisecondsSinceEpoch}',
      senderName: _deviceName,
      files: sendable
          .map(
            (f) => SessionManifestFile(
              fileName: f.name,
              sizeBytes: f.sizeBytes,
              category: f.folder.isNotEmpty ? f.folder : 'File',
              localPath: f.path,
            ),
          )
          .toList(),
    );
    if (!manifestAccepted) {
      await _engine.setSharedSendQueue(const []);
      const messageAr = 'تعذّر تأكيد قائمة الملفات على الجهاز المستقبل. لم يبدأ النقل؛ أعد الاقتران وحاول مرة أخرى.';
      const messageEn = 'The receiving device did not acknowledge the file manifest. Transfer was not started; pair again and retry.';
      if (_activeSession != null) {
        _activeSession!
          ..isConnecting = false
          ..hasError = true
          ..errorMessage = s.t(messageAr, messageEn)
          ..stageMessage = s.t('❌ فشل تأكيد قائمة الملفات', '❌ File manifest was not acknowledged');
      }
      _bannerMessage = s.t(messageAr, messageEn);
      _safeNotify();
      return 0;
    }

    var succeeded = 0;
    for (final f in sendable) {
      final res = await _engine.sendRealFileToPeer(
        peer: peer,
        filePath: f.path,
        fileName: f.name,
        senderName: _deviceName,
        speedProfile: _speedProfile,
        maxParallelStreams: transferPolicyFor(peer).applicationLanes,
        vaultToVault: vaultToVault,
        onProgress: (prog) => _applyLiveProgress(prog, localFilePath: f.path),
      );
      if (res.success) {
        succeeded++;
      }
    }

    if (_activeSession != null) {
      _activeSession!.stageMessage = succeeded == sendable.length
          ? s.t(
              '✅ اكتمل إرسال $succeeded من ${sendable.length} ملف إلى ${peer.name} بنجاح 100%!',
              '✅ Sent $succeeded/${sendable.length} file(s) to ${peer.name}!',
            )
          : s.t(
              '⚠️ تم إرسال $succeeded من ${sendable.length} ملف.',
              '⚠️ Sent $succeeded/${sendable.length} file(s).',
            );
      if (succeeded < sendable.length) {
        _activeSession!.hasError = true;
        _activeSession!.errorMessage = s.t(
          'فشل نقل بعض الملفات. راجع حالة كل ملف واضغط إعادة المحاولة للملفات الفاشلة.',
          'Some files failed. Check each file and retry the failed items.',
        );
      }
    }

    _bannerMessage = succeeded == sendable.length
        ? s.t(
            '✅ تم إرسال $succeeded ملف حقيقي إلى ${peer.name} بنجاح 100%!',
            '✅ Successfully sent $succeeded real file(s) to ${peer.name}!',
          )
        : s.t(
            'تم إرسال $succeeded من ${sendable.length} — تأكد أن الجهاز الآخر على نفس الواي فاي أو الهوتسبوت.',
            'Sent $succeeded/${sendable.length} — ensure both devices share Wi-Fi or Hotspot.',
          );
    _safeNotify();
    return succeeded;
  }

  /// Prepares selected real files for Web Drop / Receiver QR pull.
  Future<void> stageSelectedFilesForWebDrop(List<DeviceFileEntry> files) async {
    final paths = files
        .where((f) => !f.isDirectory && f.path.isNotEmpty)
        .map((f) => f.path)
        .toList();
    await _engine.setSharedSendQueue(paths);
    _safeNotify();
  }

  // ===================== AUTO-ACTIVATION, HOTSPOT & BI-DIRECTIONAL QR =====================

  String buildPairingQrData({
    required bool isSendMode,
    bool vaultToVault = false,
  }) {
    return TurboQrPayload(
      ip: effectiveLocalIp,
      port: _webDropStatus.port,
      deviceName: _deviceName,
      role: isSendMode ? 'send' : 'receive',
      speedProfile: _speedProfile,
      hotspotSsid: _hardwareReadiness.hotspotActive
          ? _hardwareReadiness.hotspotSsid
          : '',
      hotspotPassword: _hardwareReadiness.hotspotActive
          ? _hardwareReadiness.hotspotPassword
          : '',
      vaultToVault: vaultToVault || (!isSendMode && _receiveDirectToVault),
      pairingTicket: _webDropStatus.pairingTicket,
    ).encode();
  }

  void _startPairingTicketRefresh() {
    if (_pairingTicketRefreshTimer != null) return;
    _pairingTicketRefreshTimer = Timer.periodic(
      const Duration(seconds: 45),
      (_) async {
        if (_disposed ||
            _refreshingPairingTicket ||
            !_webDropStatus.isRunning) {
          return;
        }
        _refreshingPairingTicket = true;
        try {
          final refreshed = await _engine.startLocalServer(
            deviceName: _deviceName,
            destinationFolder: _destinationFolder,
            speedProfile: _speedProfile,
          );
          if (!_disposed) {
            _webDropStatus = refreshed;
            _safeNotify();
          }
        } catch (_) {
          // The current QR expires naturally after 60 seconds; never invent
          // a replacement ticket when the local server cannot refresh.
        } finally {
          _refreshingPairingTicket = false;
        }
      },
    );
  }

  Future<HardwareReadiness> refreshHardwareReadiness() async {
    _hardwareReadiness = await NativePlatformBridge.getHardwareReadiness();
    _safeNotify();
    return _hardwareReadiness;
  }

  Future<bool> activateStoragePermission() async {
    _activationStatus = s.t(
      'جاري طلب إذن الوصول للملفات والوسائط لحفظ واستقبال الملفات...',
      'Requesting storage permission to save received files...',
    );
    _safeNotify();
    final ok = await NativePlatformBridge.requestStoragePermissions();
    await refreshHardwareReadiness();
    _safeNotify();
    return ok;
  }

  Future<bool> activateTransferPermissions() async {
    _activationStatus = s.t(
      'جاري طلب أذونات الكاميرا والموقع والأجهزة القريبة...',
      'Requesting Camera, Location & Nearby permissions...',
    );
    _safeNotify();
    final ok = await NativePlatformBridge.requestTransferPermissions();
    await refreshHardwareReadiness();
    _activationStatus = ok
        ? s.t('✅ تم منح جميع أذونات النقل والكاميرا!', '✅ Permissions granted!')
        : s.t(
            '⚠️ يرجى الموافقة على أذونات الكاميرا والموقع',
            '⚠️ Please grant Camera & Location permissions',
          );
    _safeNotify();
    return ok;
  }

  Future<void> activateWifi() async {
    _activationStatus = s.t('جاري تفعيل الواي فاي...', 'Enabling Wi-Fi...');
    _safeNotify();
    await NativePlatformBridge.enableWifi();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    await refreshHardwareReadiness();
    _safeNotify();
  }

  Future<void> activateBluetooth() async {
    _activationStatus = s.t('جاري تفعيل البلوتوث...', 'Enabling Bluetooth...');
    _safeNotify();
    await NativePlatformBridge.enableBluetooth();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await refreshHardwareReadiness();
    _safeNotify();
  }

  Future<void> activateLocation() async {
    _activationStatus = s.t(
      'جاري فتح إعدادات الموقع (GPS) لاكتشاف الأجهزة والهوتسبوت...',
      'Opening Location (GPS) required for Hotspot & Nearby discovery...',
    );
    _safeNotify();
    await NativePlatformBridge.enableLocation();
    await Future<void>.delayed(const Duration(milliseconds: 400));
    await refreshHardwareReadiness();
    _safeNotify();
  }

  Future<HotspotInfo> toggleLocalHotspot() async {
    if (_hardwareReadiness.hotspotActive) {
      await NativePlatformBridge.stopLocalHotspot();
      await refreshHardwareReadiness();
      _activationStatus = s.t(
        'تم إيقاف نقطة الاتصال المباشرة (Hotspot)',
        'Direct Local Hotspot stopped',
      );
      _safeNotify();
      return const HotspotInfo(active: false);
    }

    _isActivatingHardware = true;
    _activationStatus = s.t(
      '📡 جاري تشغيل هوتسبوت سريع تلقائي (بدون استهلاك باقة)...',
      '📡 Starting zero-data Direct Hotspot...',
    );
    _safeNotify();

    try {
      var r = await refreshHardwareReadiness();
      if (!r.permissionsGranted) {
        await NativePlatformBridge.requestTransferPermissions();
        r = await refreshHardwareReadiness();
      }
      if (!r.locationEnabled) {
        await NativePlatformBridge.enableLocation();
      }
      final info = await NativePlatformBridge.startLocalHotspot();
      await refreshHardwareReadiness();
      if (info.active) {
        _webDropStatus = await _engine.startLocalServer(
          deviceName: _deviceName,
          destinationFolder: _destinationFolder,
          speedProfile: _speedProfile,
        );
        _activationStatus = s.t(
          '✅ تم تشغيل الهوتسبوت تلقائياً: ${info.ssid} — وجّه الجهاز الآخر لمسح الباركود!',
          '✅ Hotspot active: ${info.ssid} — scan the QR on the other phone!',
        );
      } else {
        _activationStatus = s.t(
          '⚠️ تعذّر تشغيل الهوتسبوت (${info.error ?? "فعّل الموقع والأذونات أولاً"})',
          '⚠️ Hotspot could not start (${info.error ?? "enable Location & Permissions"})',
        );
      }
      return info;
    } finally {
      _isActivatingHardware = false;
      _safeNotify();
    }
  }

  /// Runs all pre-connection activations sequentially step-by-step on one tap:
  /// 1) Camera/Location/Nearby Permissions -> 2) Location GPS -> 3) Bluetooth
  /// -> 4) Wi-Fi -> 5) Optional LocalOnlyHotspot!
  Future<HardwareReadiness> runSequentialAutoActivation({
    bool startHotspot = false,
  }) async {
    if (_isActivatingHardware) return _hardwareReadiness;
    _isActivatingHardware = true;
    _safeNotify();

    try {
      var r = await refreshHardwareReadiness();

      if (!r.permissionsGranted) {
        _activationStatus = s.t(
          '1/4 جاري تفعيل أذونات الكاميرا والأجهزة القريبة...',
          '1/4 Enabling Camera & Nearby permissions...',
        );
        _safeNotify();
        await NativePlatformBridge.requestTransferPermissions();
        r = await refreshHardwareReadiness();
      }

      if (!r.bluetoothEnabled) {
        _activationStatus = s.t(
          '2/4 جاري تفعيل البلوتوث تلقائياً...',
          '2/4 Enabling Bluetooth automatically...',
        );
        _safeNotify();
        await NativePlatformBridge.enableBluetooth();
        await Future<void>.delayed(const Duration(milliseconds: 350));
        r = await refreshHardwareReadiness();
      }

      if (!r.wifiEnabled && !r.hotspotActive) {
        _activationStatus = s.t(
          '3/4 جاري تفعيل الواي فاي...',
          '3/4 Enabling Wi-Fi...',
        );
        _safeNotify();
        await NativePlatformBridge.enableWifi();
        await Future<void>.delayed(const Duration(milliseconds: 450));
        r = await refreshHardwareReadiness();
      }

      if (!r.locationEnabled) {
        _activationStatus = s.t(
          '4/4 يرجى تفعيل الموقع (GPS) المطلوب من أندرويد للربط السريع...',
          '4/4 Please enable Location (GPS) required by Android for direct pairing...',
        );
        _safeNotify();
        await NativePlatformBridge.enableLocation();
        await Future<void>.delayed(const Duration(milliseconds: 400));
        r = await refreshHardwareReadiness();
      }

      if (startHotspot && !r.hotspotActive) {
        _activationStatus = s.t(
          '📡 جاري تشغيل الهوتسبوت المباشر تلقائياً...',
          '📡 Starting Direct Hotspot automatically...',
        );
        _safeNotify();
        await NativePlatformBridge.startLocalHotspot();
        r = await refreshHardwareReadiness();
      }

      // Refresh local server binding & IP after network changes.
      _webDropStatus = await _engine.startLocalServer(
        deviceName: _deviceName,
        destinationFolder: _destinationFolder,
        speedProfile: _speedProfile,
      );
      r = await refreshHardwareReadiness();

      _activationStatus = r.isReadyForPairing
          ? s.t(
              '✅ جميع التفعيلات جاهزة! المصادقة بالباركود والكاميرا مفتوحة الآن.',
              '✅ All activations ready! QR & Camera authentication is now unlocked.',
            )
          : s.t(
              'اضغط على أي عنصر غير مفعّل لإكماله، ثم امسح الباركود أو اعرضه.',
              'Tap any pending toggle to finish, then scan or show QR.',
            );
      return r;
    } finally {
      _isActivatingHardware = false;
      _safeNotify();
    }
  }

  /// Pulls staged files directly from a Sender peer (used when Receiver scans Sender QR).
  Future<int> pullQueuedFilesFromPeer(
    PeerDevice senderPeer, {
    bool vaultToVault = false,
  }) async {
    if (_activeSession == null || _activeSession!.isOutgoing) {
      beginSessionForUi(
        isOutgoing: false,
        peerName: senderPeer.name,
        peer: senderPeer,
        isConnecting: false,
        stageMessage: s.t(
          '⚡ متصل بـ ${senderPeer.name} — جاري جلب قائمة الملفات...',
          '⚡ Connected to ${senderPeer.name} — fetching file queue...',
        ),
      );
    } else {
      _activeSession!
        ..peer = senderPeer
        ..peerName = senderPeer.name
        ..isConnecting = false
        ..stageMessage = s.t(
          '⚡ متصل بـ ${senderPeer.name} — جاري سحب الملفات...',
          '⚡ Connected to ${senderPeer.name} — pulling files...',
        );
      _safeNotify();
    }

    final pulled = await _engine.pullQueuedFilesFromPeer(
      peer: senderPeer,
      destinationFolder: _destinationFolder,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(senderPeer).applicationLanes,
      vaultToVault: vaultToVault || _receiveDirectToVault,
      onManifestLoaded: (manifest) {
        if (_activeSession == null) return;
        _activeSession!.items
          ..clear()
          ..addAll(
            manifest.map(
              (m) => TransferItem(
                id: 'pull_${m.fileName}',
                fileName: m.fileName,
                peerName: senderPeer.name,
                totalBytes: m.sizeBytes,
                transferredBytes: 0,
                speedMBps: 0,
                activeStreams: 0,
                status: TransferStatus.queued,
                isOutgoing: false,
                destinationFolder: _destinationFolder,
                checksumShort: 'WAIT',
                category: m.category,
                isStreamable: true,
              ),
            ),
          );
        _activeSession!.stageMessage = s.t(
          '⚡ جاري استقبال ${manifest.length} ملف من ${senderPeer.name}...',
          '⚡ Receiving ${manifest.length} file(s) from ${senderPeer.name}...',
        );
        _safeNotify();
      },
      onProgress: _applyLiveProgress,
    );

    if (_activeSession != null) {
      _activeSession!.stageMessage = pulled > 0
          ? s.t(
              '✅ تم استقبال $pulled ملف حقيقي من ${senderPeer.name} بنجاح 100%!',
              '✅ Received $pulled real file(s) from ${senderPeer.name}!',
            )
          : s.t(
              '✅ متصل بـ ${senderPeer.name} — لا توجد ملفات محددة للإرسال حالياً.',
              '✅ Connected to ${senderPeer.name} — no staged files found.',
            );
    }

    _bannerMessage = pulled > 0
        ? s.t(
            '✅ تم استقبال $pulled ملف حقيقي من ${senderPeer.name} بنجاح 100%!',
            '✅ Pulled $pulled real file(s) from ${senderPeer.name}!',
          )
        : s.t(
            '✅ تم الاقتران بجهاز ${senderPeer.name} — في انتظار بدء الإرسال.',
            '✅ Paired with ${senderPeer.name} — waiting for files.',
          );
    _safeNotify();
    return pulled;
  }

  /// Handles any scanned QR code bi-directionally with live TransferSessionScreen updates:
  /// - Auto-connects to peer's LocalOnlyHotspot (binding sockets to Wi-Fi -> 0 MB 4G data!)
  /// - Probes payload IP AND common Android SoftAP gateways up to 12 times while DHCP settles
  /// - If Sender scans Receiver QR -> sends manifest & pushes [filesToSend] immediately!
  /// - If Receiver scans Sender QR -> loads manifest & pulls sender's staged files immediately!
  Future<QrPairingOutcome> handleScannedQrPayload(
    String rawQr, {
    required bool isSendMode,
    List<DeviceFileEntry> filesToSend = const [],
    bool vaultToVault = false,
  }) async {
    final payload = TurboQrPayload.tryParse(rawQr);
    if (payload == null) {
      if (_activeSession != null) {
        _activeSession!
          ..isConnecting = false
          ..hasError = true
          ..errorMessage = s.t(
            '❌ هذا الباركود ليس باركود TurboDrop صالحاً.',
            '❌ Invalid TurboDrop QR code.',
          );
        _safeNotify();
      }
      return QrPairingOutcome(
        success: false,
        message: s.t(
          '❌ هذا الباركود ليس باركود TurboDrop صالحاً.',
          '❌ Invalid TurboDrop QR code.',
        ),
      );
    }

    // A sender scans a receiver QR; a receiver scans a sender QR.
    // Reject mismatched roles before opening a session or probing the network.
    if (isSendMode == payload.isSenderQr) {
      final message = s.t(
        '❌ اتجاه الباركود لا يطابق العملية المختارة. المرسل يمسح QR الاستقبال، والمستقبل يمسح QR الإرسال.',
        '❌ QR role mismatch. Sender must scan a receiver QR; receiver must scan a sender QR.',
      );
      return QrPairingOutcome(success: false, message: message);
    }

    final hasOneUseTicket = RegExp(r'^[A-Za-z0-9_-]{32,128}

    if (!isSendMode) {
      setSpeedProfile(payload.speedProfile);
    }

    // Ensure ActiveTransferSession exists & shows live connecting feedback!
    if (_activeSession == null) {
      beginSessionForUi(
        isOutgoing: isSendMode,
        peerName: payload.deviceName,
        files: isSendMode ? filesToSend : const [],
        isConnecting: true,
        stageMessage: payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              ),
      );
    } else {
      _activeSession!
        ..peerName = payload.deviceName
        ..isConnecting = true
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              );
      _safeNotify();
    }

    if (payload.hasHotspotCredentials) {
      _activationStatus = _activeSession!.stageMessage;
      _safeNotify();
      final joined = await NativePlatformBridge.connectToHotspot(
        ssid: payload.hotspotSsid,
        password: payload.hotspotPassword,
      );
      if (joined) {
        _activeSession!.stageMessage = s.t(
          '✅ تم الاتصال بالهوتسبوت ${payload.hotspotSsid} — جاري المصادقة وبدء النقل...',
          '✅ Joined Hotspot ${payload.hotspotSsid} — authenticating & starting transfer...',
        );
        _safeNotify();
        await Future<void>.delayed(const Duration(milliseconds: 900));
      } else {
        _activeSession!.stageMessage = s.t(
          '⚠️ جاري محاولة الاتصال المباشر عبر ${payload.ip}...',
          '⚠️ Trying direct connection to ${payload.ip}...',
        );
        _safeNotify();
      }
    }

    // Build ordered candidate IPs (payload IP first, then common Android SoftAP gateways if Hotspot used!)
    final candidateIps = <String>[
      payload.ip,
      if (payload.hasHotspotCredentials && payload.ip != '192.168.43.1')
        '192.168.43.1',
      if (payload.hasHotspotCredentials && payload.ip != '192.168.49.1')
        '192.168.49.1',
    ];

    // Redeem the 60-second QR ticket only after joining the target hotspot.
    // The returned token is held in memory and is never embedded in a QR URL.
    var sessionToken = payload.sessionToken;
    if (hasOneUseTicket) {
      sessionToken = '';
      for (final ip in candidateIps) {
        sessionToken = await _engine.redeemPairingTicket(
              ip,
              port: payload.port,
              ticket: payload.pairingTicket,
            ) ??
            '';
        if (RegExp(r'^[a-fA-F0-9]{32,}
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _pairingTicketRefreshTimer?.cancel();
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
)
        .hasMatch(payload.pairingTicket);
    final hasLegacyToken = RegExp(r'^[a-fA-F0-9]{32,}

    if (!isSendMode) {
      setSpeedProfile(payload.speedProfile);
    }

    // Ensure ActiveTransferSession exists & shows live connecting feedback!
    if (_activeSession == null) {
      beginSessionForUi(
        isOutgoing: isSendMode,
        peerName: payload.deviceName,
        files: isSendMode ? filesToSend : const [],
        isConnecting: true,
        stageMessage: payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              ),
      );
    } else {
      _activeSession!
        ..peerName = payload.deviceName
        ..isConnecting = true
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              );
      _safeNotify();
    }

    if (payload.hasHotspotCredentials) {
      _activationStatus = _activeSession!.stageMessage;
      _safeNotify();
      final joined = await NativePlatformBridge.connectToHotspot(
        ssid: payload.hotspotSsid,
        password: payload.hotspotPassword,
      );
      if (joined) {
        _activeSession!.stageMessage = s.t(
          '✅ تم الاتصال بالهوتسبوت ${payload.hotspotSsid} — جاري المصادقة وبدء النقل...',
          '✅ Joined Hotspot ${payload.hotspotSsid} — authenticating & starting transfer...',
        );
        _safeNotify();
        await Future<void>.delayed(const Duration(milliseconds: 900));
      } else {
        _activeSession!.stageMessage = s.t(
          '⚠️ جاري محاولة الاتصال المباشر عبر ${payload.ip}...',
          '⚠️ Trying direct connection to ${payload.ip}...',
        );
        _safeNotify();
      }
    }

    // Build ordered candidate IPs (payload IP first, then common Android SoftAP gateways if Hotspot used!)
    final candidateIps = <String>[
      payload.ip,
      if (payload.hasHotspotCredentials && payload.ip != '192.168.43.1')
        '192.168.43.1',
      if (payload.hasHotspotCredentials && payload.ip != '192.168.49.1')
        '192.168.49.1',
    ];

    // Probe peer generously (up to 10 rounds) while Android Hotspot routing/DHCP stabilizes!
    PeerDevice? peer;
    for (var round = 0; round < 10 && peer == null; round++) {
      for (final ip in candidateIps) {
        peer = await connectPeerByIp(
          ip,
          port: payload.port,
          sessionToken: payload.sessionToken,
        );
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
)
        .hasMatch(payload.sessionToken);
    if (!hasOneUseTicket && !hasLegacyToken) {
      final message = s.t(
        '❌ تذكرة الاقتران غير صالحة أو انتهت صلاحيتها. اعرض رمز QR الحالي على الجهاز الآخر.',
        '❌ Pairing ticket is invalid or expired. Show the current QR code on the other device.',
      );
      return QrPairingOutcome(success: false, message: message);
    }

    if (!isSendMode) {
      setSpeedProfile(payload.speedProfile);
    }

    // Ensure ActiveTransferSession exists & shows live connecting feedback!
    if (_activeSession == null) {
      beginSessionForUi(
        isOutgoing: isSendMode,
        peerName: payload.deviceName,
        files: isSendMode ? filesToSend : const [],
        isConnecting: true,
        stageMessage: payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              ),
      );
    } else {
      _activeSession!
        ..peerName = payload.deviceName
        ..isConnecting = true
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              );
      _safeNotify();
    }

    if (payload.hasHotspotCredentials) {
      _activationStatus = _activeSession!.stageMessage;
      _safeNotify();
      final joined = await NativePlatformBridge.connectToHotspot(
        ssid: payload.hotspotSsid,
        password: payload.hotspotPassword,
      );
      if (joined) {
        _activeSession!.stageMessage = s.t(
          '✅ تم الاتصال بالهوتسبوت ${payload.hotspotSsid} — جاري المصادقة وبدء النقل...',
          '✅ Joined Hotspot ${payload.hotspotSsid} — authenticating & starting transfer...',
        );
        _safeNotify();
        await Future<void>.delayed(const Duration(milliseconds: 900));
      } else {
        _activeSession!.stageMessage = s.t(
          '⚠️ جاري محاولة الاتصال المباشر عبر ${payload.ip}...',
          '⚠️ Trying direct connection to ${payload.ip}...',
        );
        _safeNotify();
      }
    }

    // Build ordered candidate IPs (payload IP first, then common Android SoftAP gateways if Hotspot used!)
    final candidateIps = <String>[
      payload.ip,
      if (payload.hasHotspotCredentials && payload.ip != '192.168.43.1')
        '192.168.43.1',
      if (payload.hasHotspotCredentials && payload.ip != '192.168.49.1')
        '192.168.49.1',
    ];

    // Probe peer generously (up to 10 rounds) while Android Hotspot routing/DHCP stabilizes!
    PeerDevice? peer;
    for (var round = 0; round < 10 && peer == null; round++) {
      for (final ip in candidateIps) {
        peer = await connectPeerByIp(
          ip,
          port: payload.port,
          sessionToken: payload.sessionToken,
        );
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
).hasMatch(sessionToken)) break;
      }
    }
    if (!RegExp(r'^[a-fA-F0-9]{32,}
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
)
        .hasMatch(payload.pairingTicket);
    final hasLegacyToken = RegExp(r'^[a-fA-F0-9]{32,}

    if (!isSendMode) {
      setSpeedProfile(payload.speedProfile);
    }

    // Ensure ActiveTransferSession exists & shows live connecting feedback!
    if (_activeSession == null) {
      beginSessionForUi(
        isOutgoing: isSendMode,
        peerName: payload.deviceName,
        files: isSendMode ? filesToSend : const [],
        isConnecting: true,
        stageMessage: payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              ),
      );
    } else {
      _activeSession!
        ..peerName = payload.deviceName
        ..isConnecting = true
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              );
      _safeNotify();
    }

    if (payload.hasHotspotCredentials) {
      _activationStatus = _activeSession!.stageMessage;
      _safeNotify();
      final joined = await NativePlatformBridge.connectToHotspot(
        ssid: payload.hotspotSsid,
        password: payload.hotspotPassword,
      );
      if (joined) {
        _activeSession!.stageMessage = s.t(
          '✅ تم الاتصال بالهوتسبوت ${payload.hotspotSsid} — جاري المصادقة وبدء النقل...',
          '✅ Joined Hotspot ${payload.hotspotSsid} — authenticating & starting transfer...',
        );
        _safeNotify();
        await Future<void>.delayed(const Duration(milliseconds: 900));
      } else {
        _activeSession!.stageMessage = s.t(
          '⚠️ جاري محاولة الاتصال المباشر عبر ${payload.ip}...',
          '⚠️ Trying direct connection to ${payload.ip}...',
        );
        _safeNotify();
      }
    }

    // Build ordered candidate IPs (payload IP first, then common Android SoftAP gateways if Hotspot used!)
    final candidateIps = <String>[
      payload.ip,
      if (payload.hasHotspotCredentials && payload.ip != '192.168.43.1')
        '192.168.43.1',
      if (payload.hasHotspotCredentials && payload.ip != '192.168.49.1')
        '192.168.49.1',
    ];

    // Probe peer generously (up to 10 rounds) while Android Hotspot routing/DHCP stabilizes!
    PeerDevice? peer;
    for (var round = 0; round < 10 && peer == null; round++) {
      for (final ip in candidateIps) {
        peer = await connectPeerByIp(
          ip,
          port: payload.port,
          sessionToken: payload.sessionToken,
        );
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
)
        .hasMatch(payload.sessionToken);
    if (!hasOneUseTicket && !hasLegacyToken) {
      final message = s.t(
        '❌ تذكرة الاقتران غير صالحة أو انتهت صلاحيتها. اعرض رمز QR الحالي على الجهاز الآخر.',
        '❌ Pairing ticket is invalid or expired. Show the current QR code on the other device.',
      );
      return QrPairingOutcome(success: false, message: message);
    }

    if (!isSendMode) {
      setSpeedProfile(payload.speedProfile);
    }

    // Ensure ActiveTransferSession exists & shows live connecting feedback!
    if (_activeSession == null) {
      beginSessionForUi(
        isOutgoing: isSendMode,
        peerName: payload.deviceName,
        files: isSendMode ? filesToSend : const [],
        isConnecting: true,
        stageMessage: payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              ),
      );
    } else {
      _activeSession!
        ..peerName = payload.deviceName
        ..isConnecting = true
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              );
      _safeNotify();
    }

    if (payload.hasHotspotCredentials) {
      _activationStatus = _activeSession!.stageMessage;
      _safeNotify();
      final joined = await NativePlatformBridge.connectToHotspot(
        ssid: payload.hotspotSsid,
        password: payload.hotspotPassword,
      );
      if (joined) {
        _activeSession!.stageMessage = s.t(
          '✅ تم الاتصال بالهوتسبوت ${payload.hotspotSsid} — جاري المصادقة وبدء النقل...',
          '✅ Joined Hotspot ${payload.hotspotSsid} — authenticating & starting transfer...',
        );
        _safeNotify();
        await Future<void>.delayed(const Duration(milliseconds: 900));
      } else {
        _activeSession!.stageMessage = s.t(
          '⚠️ جاري محاولة الاتصال المباشر عبر ${payload.ip}...',
          '⚠️ Trying direct connection to ${payload.ip}...',
        );
        _safeNotify();
      }
    }

    // Build ordered candidate IPs (payload IP first, then common Android SoftAP gateways if Hotspot used!)
    final candidateIps = <String>[
      payload.ip,
      if (payload.hasHotspotCredentials && payload.ip != '192.168.43.1')
        '192.168.43.1',
      if (payload.hasHotspotCredentials && payload.ip != '192.168.49.1')
        '192.168.49.1',
    ];

    // Probe peer generously (up to 10 rounds) while Android Hotspot routing/DHCP stabilizes!
    PeerDevice? peer;
    for (var round = 0; round < 10 && peer == null; round++) {
      for (final ip in candidateIps) {
        peer = await connectPeerByIp(
          ip,
          port: payload.port,
          sessionToken: payload.sessionToken,
        );
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
).hasMatch(sessionToken)) {
      final message = s.t(
        '❌ تذكرة QR انتهت أو استُخدمت بالفعل، أو تعذّر الوصول إلى الجهاز. اعرض QR جديداً ثم أعد المسح.',
        '❌ QR ticket expired, was already used, or the peer is unreachable. Refresh the QR and scan again.',
      );
      if (_activeSession != null) {
        _activeSession!
          ..isConnecting = false
          ..hasError = true
          ..errorMessage = message;
        _safeNotify();
      }
      return QrPairingOutcome(success: false, message: message);
    }

    // Probe peer generously (up to 10 rounds) while Android Hotspot routing/DHCP stabilizes!
    PeerDevice? peer;
    for (var round = 0; round < 10 && peer == null; round++) {
      for (final ip in candidateIps) {
        peer = await connectPeerByIp(
          ip,
          port: payload.port,
          sessionToken: sessionToken,
        );
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
)
        .hasMatch(payload.pairingTicket);
    final hasLegacyToken = RegExp(r'^[a-fA-F0-9]{32,}

    if (!isSendMode) {
      setSpeedProfile(payload.speedProfile);
    }

    // Ensure ActiveTransferSession exists & shows live connecting feedback!
    if (_activeSession == null) {
      beginSessionForUi(
        isOutgoing: isSendMode,
        peerName: payload.deviceName,
        files: isSendMode ? filesToSend : const [],
        isConnecting: true,
        stageMessage: payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              ),
      );
    } else {
      _activeSession!
        ..peerName = payload.deviceName
        ..isConnecting = true
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              );
      _safeNotify();
    }

    if (payload.hasHotspotCredentials) {
      _activationStatus = _activeSession!.stageMessage;
      _safeNotify();
      final joined = await NativePlatformBridge.connectToHotspot(
        ssid: payload.hotspotSsid,
        password: payload.hotspotPassword,
      );
      if (joined) {
        _activeSession!.stageMessage = s.t(
          '✅ تم الاتصال بالهوتسبوت ${payload.hotspotSsid} — جاري المصادقة وبدء النقل...',
          '✅ Joined Hotspot ${payload.hotspotSsid} — authenticating & starting transfer...',
        );
        _safeNotify();
        await Future<void>.delayed(const Duration(milliseconds: 900));
      } else {
        _activeSession!.stageMessage = s.t(
          '⚠️ جاري محاولة الاتصال المباشر عبر ${payload.ip}...',
          '⚠️ Trying direct connection to ${payload.ip}...',
        );
        _safeNotify();
      }
    }

    // Build ordered candidate IPs (payload IP first, then common Android SoftAP gateways if Hotspot used!)
    final candidateIps = <String>[
      payload.ip,
      if (payload.hasHotspotCredentials && payload.ip != '192.168.43.1')
        '192.168.43.1',
      if (payload.hasHotspotCredentials && payload.ip != '192.168.49.1')
        '192.168.49.1',
    ];

    // Probe peer generously (up to 10 rounds) while Android Hotspot routing/DHCP stabilizes!
    PeerDevice? peer;
    for (var round = 0; round < 10 && peer == null; round++) {
      for (final ip in candidateIps) {
        peer = await connectPeerByIp(
          ip,
          port: payload.port,
          sessionToken: payload.sessionToken,
        );
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
)
        .hasMatch(payload.sessionToken);
    if (!hasOneUseTicket && !hasLegacyToken) {
      final message = s.t(
        '❌ تذكرة الاقتران غير صالحة أو انتهت صلاحيتها. اعرض رمز QR الحالي على الجهاز الآخر.',
        '❌ Pairing ticket is invalid or expired. Show the current QR code on the other device.',
      );
      return QrPairingOutcome(success: false, message: message);
    }

    if (!isSendMode) {
      setSpeedProfile(payload.speedProfile);
    }

    // Ensure ActiveTransferSession exists & shows live connecting feedback!
    if (_activeSession == null) {
      beginSessionForUi(
        isOutgoing: isSendMode,
        peerName: payload.deviceName,
        files: isSendMode ? filesToSend : const [],
        isConnecting: true,
        stageMessage: payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              ),
      );
    } else {
      _activeSession!
        ..peerName = payload.deviceName
        ..isConnecting = true
        ..hasError = false
        ..errorMessage = null
        ..stageMessage = payload.hasHotspotCredentials
            ? s.t(
                '📡 جاري الاتصال بشبكة ${payload.hotspotSsid} (اضغط «اتصال / Connect» في نافذة أندرويد)...',
                '📡 Connecting to ${payload.hotspotSsid} (tap Connect in Android prompt)...',
              )
            : s.t(
                '🔐 جاري المصادقة مع ${payload.deviceName} (${payload.ip})...',
                '🔐 Authenticating with ${payload.deviceName} (${payload.ip})...',
              );
      _safeNotify();
    }

    if (payload.hasHotspotCredentials) {
      _activationStatus = _activeSession!.stageMessage;
      _safeNotify();
      final joined = await NativePlatformBridge.connectToHotspot(
        ssid: payload.hotspotSsid,
        password: payload.hotspotPassword,
      );
      if (joined) {
        _activeSession!.stageMessage = s.t(
          '✅ تم الاتصال بالهوتسبوت ${payload.hotspotSsid} — جاري المصادقة وبدء النقل...',
          '✅ Joined Hotspot ${payload.hotspotSsid} — authenticating & starting transfer...',
        );
        _safeNotify();
        await Future<void>.delayed(const Duration(milliseconds: 900));
      } else {
        _activeSession!.stageMessage = s.t(
          '⚠️ جاري محاولة الاتصال المباشر عبر ${payload.ip}...',
          '⚠️ Trying direct connection to ${payload.ip}...',
        );
        _safeNotify();
      }
    }

    // Build ordered candidate IPs (payload IP first, then common Android SoftAP gateways if Hotspot used!)
    final candidateIps = <String>[
      payload.ip,
      if (payload.hasHotspotCredentials && payload.ip != '192.168.43.1')
        '192.168.43.1',
      if (payload.hasHotspotCredentials && payload.ip != '192.168.49.1')
        '192.168.49.1',
    ];

    // Probe peer generously (up to 10 rounds) while Android Hotspot routing/DHCP stabilizes!
    PeerDevice? peer;
    for (var round = 0; round < 10 && peer == null; round++) {
      for (final ip in candidateIps) {
        peer = await connectPeerByIp(
          ip,
          port: payload.port,
          sessionToken: payload.sessionToken,
        );
        if (peer != null) break;
      }
      if (peer == null) {
        await Future<void>.delayed(const Duration(milliseconds: 650));
      }
    }

    if (peer == null) {
      final errMsg = s.t(
        '⚠️ تعذّر الوصول إلى ${payload.deviceName} (${payload.ip}).\nتأكد من:\n1) الموافقة على نافذة الاتصال بالواي فاي/الهوتسبوت.\n2) أو توصيل الجهازين بنفس شبكة الواي فاي.',
        '⚠️ Could not reach ${payload.deviceName} (${payload.ip}).\nMake sure you accepted the Hotspot Wi-Fi prompt or both phones share the same Wi-Fi.',
      );
      _activeSession!
        ..isConnecting = false
        ..hasError = true
        ..errorMessage = errMsg
        ..stageMessage = s.t('❌ فشل الاتصال بالجهاز', '❌ Connection failed');
      _safeNotify();
      return QrPairingOutcome(success: false, message: errMsg);
    }

    await _refreshPeerQos(peer);

    if (isSendMode && filesToSend.isNotEmpty) {
      final sent = await sendFilesToPeer(
        peer: peer,
        files: filesToSend,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: sent == filesToSend.length,
        peer: peer,
        transferredCount: sent,
        message: sent == filesToSend.length
            ? s.t(
                '✅ تمت المصادقة وإرسال $sent ملف حقيقي إلى ${peer.name} بنجاح 100%!',
                '✅ Authenticated & sent $sent real file(s) to ${peer.name}!',
              )
            : s.t(
                '⚠️ تم الاقتران بـ ${peer.name} وإرسال $sent من ${filesToSend.length} ملف.',
                '⚠️ Paired with ${peer.name}; sent $sent/${filesToSend.length} file(s).',
              ),
      );
    }

    if (!isSendMode && payload.isSenderQr) {
      final pulled = await pullQueuedFilesFromPeer(
        peer,
        vaultToVault: vaultToVault || payload.vaultToVault,
      );
      return QrPairingOutcome(
        success: true,
        peer: peer,
        transferredCount: pulled,
        message: pulled > 0
            ? s.t(
                '✅ تمت المصادقة واستقبال $pulled ملف حقيقي من ${peer.name} بنجاح 100%!',
                '✅ Authenticated & received $pulled real file(s) from ${peer.name}!',
              )
            : s.t(
                '✅ تمت المصادقة والاقتران بـ ${peer.name} بنجاح! جاهز للاستقبال.',
                '✅ Authenticated & paired with ${peer.name}! Ready to receive.',
              ),
      );
    }

    _activeSession!
      ..peer = peer
      ..peerName = peer.name
      ..isConnecting = false
      ..stageMessage = s.t(
        '✅ تمت المصادقة مع ${peer.name} — جاهز للنقل!',
        '✅ Paired with ${peer.name} — ready!',
      );
    _safeNotify();

    return QrPairingOutcome(
      success: true,
      peer: peer,
      message: s.t(
        '✅ تمت المصادقة والاقتران بـ ${peer.name} (${peer.ip}) بنجاح!',
        '✅ Authenticated & paired with ${peer.name} (${peer.ip})!',
      ),
    );
  }

  // Language & Theme
  void toggleLanguage() {
    _lang = _lang == AppLang.ar ? AppLang.en : AppLang.ar;
    notifyListeners();
  }

  void setLanguage(AppLang value) {
    _lang = value;
    notifyListeners();
  }

  static const String _themeIdPreferenceKey = 'turbodrop.theme_id.v2';
  static const String _themeModePreferenceKey = 'turbodrop.theme_dark.v2';

  void setTheme(TurboThemeId id) {
    _themePreferenceRevision++;
    _themeId = id;
    _persistThemePreferences();
    notifyListeners();
  }

  void setThemeBrightness(bool dark) {
    _themePreferenceRevision++;
    _themeDark = dark;
    _persistThemePreferences();
    notifyListeners();
  }

  Future<void> _persistThemePreferences() {
    // Snapshot both values and serialize writes so rapid UI changes cannot
    // interleave an old theme ID with a newer brightness value.
    final themeId = _themeId.name;
    final themeDark = _themeDark;
    _themeWriteQueue = _themeWriteQueue.then((_) async {
      try {
        final preferences = await SharedPreferences.getInstance();
        await preferences.setString(_themeIdPreferenceKey, themeId);
        await preferences.setBool(_themeModePreferenceKey, themeDark);
      } catch (_) {
        // Theme selection still applies in memory if preferences are unavailable.
      }
    });
    return _themeWriteQueue;
  }

  Future<void> _loadThemePreferences() async {
    final revisionAtStart = _themePreferenceRevision;
    try {
      // Use the same store as the rest of the app and the test harness.
      final preferences = await SharedPreferences.getInstance();
      final savedId = preferences.getString(_themeIdPreferenceKey);
      final savedDark = preferences.getBool(_themeModePreferenceKey);
      // A delayed startup read must never overwrite a newer user selection.
      if (revisionAtStart != _themePreferenceRevision) return;
      final match = TurboThemeId.values.where((value) => value.name == savedId);
      if (match.isNotEmpty) _themeId = match.first;
      if (savedDark != null) _themeDark = savedDark;
      _safeNotify();
    } catch (_) {
      // Keep safe defaults on unsupported or corrupt preference stores.
    }
  }

  void switchEditionPreview(TurboDropEdition next) {
    _edition = next;
    _aiPacks = buildInitialAiPacks(next);
    notifyListeners();
  }

  void setSpeedProfile(SpeedProfile profile) {
    _speedProfile = profile;
    if (profile == SpeedProfile.hyperTurbo) {
      NativePlatformBridge.prioritizeWifi5Ghz();
    }
    notifyListeners();
  }

  static const String _transferPriorityPreferenceKey =
      'turbodrop.transfer_priority.v1';
  static const String _laneSelectionPreferenceKey =
      'turbodrop.transfer_lanes.v1';

  Future<void> _loadTransferPreferences() async {
    try {
      final preferences = SharedPreferencesAsync();
      final savedPriority = await preferences.getString(
        _transferPriorityPreferenceKey,
      );
      final savedLanes = await preferences.getString(_laneSelectionPreferenceKey);

      _transferPriority = TransferPriority.values.firstWhere(
        (value) => value.name == savedPriority,
        orElse: () => TransferPriority.balanced,
      );
      _laneSelection = TransferLaneSelection.values.firstWhere(
        (value) => value.name == savedLanes,
        orElse: () => TransferLaneSelection.automatic,
      );
      _safeNotify();
    } catch (_) {
      // Storage may be unavailable on restricted/test platforms. Keep safe
      // balanced defaults rather than preventing the transfer service startup.
    }
  }

  Future<void> _pendingTransferPreferenceWrite = Future<void>.value();

  Future<void> _persistTransferPreferences() {
    // Capture one consistent snapshot and serialize writes. Rapid UI changes
    // must not let an older asynchronous write overtake the newest selection.
    final priority = _transferPriority.name;
    final lanes = _laneSelection.name;
    _pendingTransferPreferenceWrite = _pendingTransferPreferenceWrite
        .then((_) async {
          final preferences = SharedPreferencesAsync();
          await preferences.setString(_transferPriorityPreferenceKey, priority);
          await preferences.setString(_laneSelectionPreferenceKey, lanes);
        })
        .catchError((_) {
          // Preference persistence is best-effort; it must never block a transfer.
        });
    return _pendingTransferPreferenceWrite;
  }

  void setTransferPriority(TransferPriority priority) {
    if (_transferPriority == priority) return;
    _transferPriority = priority;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setLaneSelection(TransferLaneSelection selection) {
    if (_laneSelection == selection) return;
    _laneSelection = selection;
    _safeNotify();
    unawaited(_persistTransferPreferences());
  }

  void setCompatMode(CompatMode mode) {
    _compatMode = mode;
    _engine.broadcastDiscoveryPing(deviceName: _deviceName, mode: mode);
    notifyListeners();
  }

  void setReceiveDirectToVault(bool enabled) {
    _receiveDirectToVault = enabled;
    notifyListeners();
  }

  void selectPeer(String peerId) {
    _selectedPeerId = peerId;
    notifyListeners();
  }

  Future<void> chooseDestinationFolder(String? preset) async {
    if (preset != null) {
      _destinationFolder = preset;
      if (!_folderPresets.contains(preset)) {
        _folderPresets.insert(0, preset);
      }
    } else {
      final picked = await NativePlatformBridge.pickDestinationFolder();
      if (picked != null && picked.isNotEmpty) {
        _destinationFolder = picked;
        if (!_folderPresets.contains(picked)) {
          _folderPresets.insert(0, picked);
        }
      }
    }
    await _engine.updateDestinationFolder(_destinationFolder);
    notifyListeners();
  }

  Future<String> inviteViaBluetooth() async {
    final res = await NativePlatformBridge.shareAppViaBluetooth();
    _bannerMessage = res == 'fallback_qr'
        ? s.t(
            'البلوتوث متاح لمشاركة الـ APK مباشرة على أندرويد — ويمكنك أيضاً مشاركة رابط Web Drop QR في ثانيتين!',
            'Bluetooth APK share runs natively on Android — or share via Web Drop QR in 2 seconds!',
          )
        : s.t(
            'تم فتح قائمة البلوتوث لإرسال ملف TurboDrop.apk مباشرة!',
            'Opened Bluetooth share sheet to send TurboDrop.apk directly!',
          );
    notifyListeners();
    return res;
  }

  void launchTransfer({
    required String fileName,
    required int totalBytes,
    required String category,
    bool isStreamable = true,
    bool sendToVault = false,
    bool isGroupShare = false,
    int microBundleCount = 1,
    int? burnMinutes,
  }) {
    final targetName = selectedPeer?.name ?? s.t('اختر جهازاً من الرادار', 'Select peer on Radar');
    _bannerMessage = s.t(
      'اختر ملفات حقيقية من زر «إرسال 🚀» وحدد الجهاز المستقبل على الرادار لبدء النقل الفعلي.',
      'Tap Send 🚀 to pick real files and choose a receiver on the live Radar.',
    );
    _transfers.insert(
      0,
      TransferItem(
        id: 'q_${DateTime.now().millisecondsSinceEpoch}',
        fileName: fileName,
        peerName: targetName,
        totalBytes: totalBytes,
        transferredBytes: 0,
        speedMBps: 0,
        activeStreams: 0,
        status: TransferStatus.queued,
        isOutgoing: true,
        destinationFolder: sendToVault ? '🔒 TurboVault' : _destinationFolder,
        checksumShort: 'QUEUED',
        category: category,
        isVaulted: sendToVault,
      ),
    );
    notifyListeners();
  }

  Future<bool> retryTransferItem(String itemId) async {
    final session = _activeSession;
    if (session == null || !session.isOutgoing || session.peer == null) {
      return false;
    }
    final index = session.items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    final item = session.items[index];
    final path = item.localFilePath ?? item.resolvedFilePath;
    if (path.isEmpty) return false;

    final peer = item.peerId.isNotEmpty
        ? _peers.firstWhere(
            (candidate) => candidate.id == item.peerId,
            orElse: () => session.peer!,
          )
        : session.peer!;
    session
      ..hasError = false
      ..errorMessage = null
      ..isConnecting = false
      ..stageMessage = s.t(
        '🔁 إعادة محاولة إرسال ${item.fileName} إلى ${peer.name}...',
        '🔁 Retrying ${item.fileName} to ${peer.name}...',
      );
    session.items[index] = item.copyWith(
      transferredBytes: 0,
      speedMBps: 0,
      activeStreams: 0,
      status: TransferStatus.transferring,
      checksumShort: 'RETRY',
    );
    _safeNotify();

    final result = await _engine.sendRealFileToPeer(
      peer: peer,
      filePath: path,
      fileName: item.fileName,
      senderName: _deviceName,
      speedProfile: _speedProfile,
      maxParallelStreams: transferPolicyFor(peer).applicationLanes,
      transferIdOverride: item.id,
      onProgress: (progress) => _applyLiveProgress(
        progress,
        localFilePath: path,
      ),
    );

    if (!result.success) {
      final currentIndex = session.items.indexWhere(
        (entry) => entry.localFilePath == path || entry.id == item.id,
      );
      if (currentIndex >= 0) {
        session.items[currentIndex] = session.items[currentIndex].copyWith(
          status: TransferStatus.failed,
          speedMBps: 0,
          activeStreams: 0,
        );
      }
      session
        ..hasError = true
        ..errorMessage = result.errorMessage ??
            s.t('تعذّرت إعادة المحاولة.', 'Retry failed.')
        ..stageMessage = s.t('❌ فشلت إعادة المحاولة', '❌ Retry failed');
    } else {
      session.stageMessage = s.t(
        '✅ اكتملت إعادة إرسال ${item.fileName}.',
        '✅ Retried ${item.fileName} successfully.',
      );
    }
    _safeNotify();
    return result.success;
  }

  void togglePauseTransfer(String id) {
    final currentlyPaused = _engine.isTransferPaused(id);
    final nextPaused = !currentlyPaused;
    _engine.setTransferPaused(id, nextPaused);

    final txIdx = _transfers.indexWhere((t) => t.id == id);
    if (txIdx != -1) {
      final cur = _transfers[txIdx];
      _transfers[txIdx] = cur.copyWith(
        status: nextPaused ? TransferStatus.paused : TransferStatus.transferring,
        speedMBps: nextPaused ? 0.0 : cur.speedMBps,
        activeStreams: nextPaused ? 0 : cur.activeStreams,
      );
      _syncItemIntoActiveSession(_transfers[txIdx]);
    } else if (_activeSession != null) {
      final sIdx = _activeSession!.items.indexWhere((i) => i.id == id);
      if (sIdx != -1) {
        final cur = _activeSession!.items[sIdx];
        _activeSession!.items[sIdx] = cur.copyWith(
          status:
              nextPaused ? TransferStatus.paused : TransferStatus.transferring,
          speedMBps: nextPaused ? 0.0 : cur.speedMBps,
          activeStreams: nextPaused ? 0 : cur.activeStreams,
        );
      }
    }
    _safeNotify();
  }

  // ===================== TURBOVAULT PRO (AES-256-GCM + PBKDF2) =====================

  Future<bool> unlockVaultWithPin(String enteredPin) async {
    if (!_vaultPinConfigured) return false;
    final now = DateTime.now();
    final lockout = _vaultLockoutUntil;
    if (lockout != null && now.isBefore(lockout)) return false;
    final role = await _vaultEngine.verifyPin(enteredPin);

    if (role == 'main') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _vaultPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = false;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: false,
        pin: _vaultPin,
      );
      if (_antiScreenshotEnabled) {
        await NativePlatformBridge.setScreenSecurity(true);
      }
      _safeNotify();
      return true;
    }
    if (role == 'decoy') {
      _failedVaultAttempts = 0;
      _vaultLockoutUntil = null;
      _decoyPin = enteredPin;
      _vaultUnlocked = true;
      _vaultDecoyActive = true;
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: true,
        pin: _decoyPin,
      );
      _safeNotify();
      return true;
    }

    _failedVaultAttempts++;
    if (_failedVaultAttempts >= 5) {
      final lockoutSeconds = (30 * (1 << (_failedVaultAttempts - 5).clamp(0, 5)))
          .clamp(30, 900)
          .toInt();
      _vaultLockoutUntil = now.add(Duration(seconds: lockoutSeconds));
    }
    final masked = '•' * enteredPin.length.clamp(1, 8);
    _intruderLogs.insert(
      0,
      IntruderLogEntry(
        timestampIso: DateTime.now().toIso8601String(),
        maskedAttempt: masked,
        noteAr: 'محاولة فتح فاشلة برمز خاطئ ($masked)',
        noteEn: 'Failed unlock attempt with wrong PIN ($masked)',
      ),
    );
    _safeNotify();
    return false;
  }

  Future<bool> unlockVaultWithBiometric() async {
    // Fail closed: the current Vault derives its data key from the PIN and
    // does not yet wrap that key with an Android Keystore/iOS Keychain
    // biometric-bound key. A successful OS prompt alone must never mark the
    // vault unlocked or attempt decryption with an empty in-memory PIN.
    _bannerMessage = s.t(
      'فتح الخزنة بالبصمة متوقف مؤقتاً حتى ربط المفتاح المشفر بالتخزين العتادي.',
      'Biometric unlock is unavailable until the vault key is hardware-bound.',
    );
    _safeNotify();
    return false;
  }

  Future<void> lockVault() async {
    _vaultUnlocked = false;
    _vaultDecoyActive = false;
    await NativePlatformBridge.setScreenSecurity(false);
    _safeNotify();
  }

  void setCalculatorDisguise(bool enabled) {
    _calculatorDisguiseEnabled = enabled;
    notifyListeners();
  }

  Future<void> setAntiScreenshot(bool enabled) async {
    _antiScreenshotEnabled = enabled;
    if (_vaultUnlocked) {
      await NativePlatformBridge.setScreenSecurity(enabled);
    }
    notifyListeners();
  }

  Future<void> updateVaultPins({
    required String newMainPin,
    required String newDecoyPin,
  }) async {
    if (_vaultPinConfigured) {
      _bannerMessage =
          'تغيير PIN مع وجود خزنة سابقة متوقف مؤقتاً لحماية ملفاتك. نحتاج ترحيل مفاتيح مشفّر قبل السماح بالتغيير.';
      _safeNotify();
      return;
    }
    if (newMainPin.length < 8 ||
        newDecoyPin.length < 8 ||
        newMainPin == newDecoyPin) {
      _bannerMessage =
          'استخدم رمزين مختلفين، طول كل منهما 8 أحرف أو أرقام على الأقل.';
      _safeNotify();
      return;
    }
    await _vaultEngine.savePinHashes(
      mainPin: newMainPin,
      decoyPin: newDecoyPin,
    );
    _vaultPin = newMainPin;
    _decoyPin = newDecoyPin;
    _vaultPinConfigured = true;
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: false,
      pin: _vaultPin,
    );
    _bannerMessage = 'تم إعداد الخزنة برمزين جديدين. احفظهما في مكان آمن.';
    _safeNotify();
  }

  Future<int> importFilesIntoVault(
    List<DeviceFileEntry> files, {
    required bool hideOriginalFromGallery,
    bool burnAfterView = false,
  }) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    var count = 0;
    for (final f in files) {
      if (f.isDirectory) continue;
      final imported = await _vaultEngine.importRealFile(
        sourcePath: f.path,
        fileName: f.name,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
        burnAfterView: burnAfterView,
        redactedSensitiveData: _aiSmartRedactEnabled,
      );
      if (imported != null) {
        count++;
        if (hideOriginalFromGallery) {
          await NativePlatformBridge.deleteOriginalAndRefreshGallery(f.path);
        }
      }
    }
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    await refreshDeviceStorage();
    _safeNotify();
    return count;
  }

  Future<Uint8List?> decryptVaultImageInMemory(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final bytes = await _vaultEngine.decryptBytesInMemory(
      entry: entry,
      pin: activePin,
    );
    if (entry.burnAfterView && bytes != null) {
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      _safeNotify();
    }
    return bytes;
  }

  Future<bool> playVaultMediaPrivately(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final url = await _vaultEngine.buildPrivateStreamUrl(
      entry: entry,
      pin: activePin,
    );
    if (url == null) return false;
    final ok = await NativePlatformBridge.openPrivateMediaPlayer(
      streamUrl: url,
      title: entry.fileName,
      isAudio: entry.mediaKind == VaultMediaKind.audio,
    );
    if (entry.burnAfterView && ok) {
      // Refresh list once burn-after-view completes in VaultEngine.
      Future<void>.delayed(const Duration(seconds: 2), () async {
        if (_disposed) return;
        _realVaultEntries = await _vaultEngine.loadEntries(
          decoyMode: _vaultDecoyActive,
          pin: activePin,
        );
        _safeNotify();
      });
    }
    return ok;
  }

  Future<String?> restoreVaultEntryToGallery(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    final restoredPath = await _vaultEngine.restoreEntryToFolder(
      entry: entry,
      pin: activePin,
      destinationDir: _destinationFolder,
    );
    if (restoredPath != null) {
      await NativePlatformBridge.scanMediaFile(restoredPath);
      await _vaultEngine.shredEntry(
        entry.id,
        pin: activePin,
        decoyMode: _vaultDecoyActive,
      );
      _realVaultEntries = await _vaultEngine.loadEntries(
        decoyMode: _vaultDecoyActive,
        pin: activePin,
      );
      await refreshDeviceStorage();
      _safeNotify();
    }
    return restoredPath;
  }

  Future<void> shredVaultEntry(VaultEntry entry) async {
    final activePin = _vaultDecoyActive ? _decoyPin : _vaultPin;
    await _vaultEngine.shredEntry(
      entry.id,
      pin: activePin,
      decoyMode: _vaultDecoyActive,
    );
    _realVaultEntries = await _vaultEngine.loadEntries(
      decoyMode: _vaultDecoyActive,
      pin: activePin,
    );
    _safeNotify();
  }

  // Real SHA-256 Duplicate File Scanner (Zero Fake Results!)
  Future<List<DuplicateFileGroup>> scanRealDuplicateFiles() async {
    if (_isScanningDuplicates) return _duplicateGroups;
    _isScanningDuplicates = true;
    _safeNotify();

    try {
      final allFiles = <DeviceFileEntry>[];
      for (final cat in ['photos', 'videos', 'audio', 'documents']) {
        final items = await NativePlatformBridge.listMediaItems(
          cat,
          limit: 250,
        );
        allFiles.addAll(
          items.where((f) => !f.isDirectory && f.sizeBytes > 0 && f.path.isNotEmpty),
        );
      }

      // 1) Group by exact byte size (O(N) fast pre-filter — avoids hashing unique files).
      final bySize = <int, List<DeviceFileEntry>>{};
      for (final f in allFiles) {
        bySize.putIfAbsent(f.sizeBytes, () => []).add(f);
      }

      // 2) Compute real streaming SHA-256 only for same-size candidates!
      final byHash = <String, List<DeviceFileEntry>>{};
      for (final entry in bySize.entries) {
        if (entry.value.length < 2) continue;
        for (final file in entry.value) {
          final hash = await NativePlatformBridge.computeFileSha256(file.path);
          if (hash == null || hash.isEmpty) continue;
          byHash.putIfAbsent(hash, () => []).add(file);
        }
      }

      final groups = <DuplicateFileGroup>[];
      for (final entry in byHash.entries) {
        if (entry.value.length >= 2) {
          groups.add(
            DuplicateFileGroup(
              sha256: entry.key,
              sizeBytes: entry.value.first.sizeBytes,
              files: entry.value,
            ),
          );
        }
      }
      groups.sort((a, b) => b.reclaimableBytes.compareTo(a.reclaimableBytes));
      _duplicateGroups = groups;
      return groups;
    } finally {
      _isScanningDuplicates = false;
      _safeNotify();
    }
  }

  void runSmartCommand(String command) {
    if (command.trim().isEmpty) return;
    _lastAiCommand = TurboAiEngine.parseSmartCommand(command);
    if (_lastAiCommand!.enableHyperTurbo) {
      _speedProfile = SpeedProfile.hyperTurbo;
    }
    notifyListeners();
  }

  // Real Smart Migration (Phone Clone) — Stages Real Files & Real Contacts VCF!
  void setCloneRole({required bool isSender}) {
    _isCloneSender = isSender;
    notifyListeners();
  }

  void toggleCloneCategory(String id) {
    _cloneCategories = _cloneCategories
        .map((c) => c.id == id ? c.copyWith(selected: !c.selected) : c)
        .toList();
    notifyListeners();
  }

  int get totalSelectedMigrationItems {
    var count = 0;
    for (final c in _cloneCategories.where((e) => e.selected)) {
      count += c.itemCount;
    }
    return count;
  }

  /// Collects REAL device files from every selected Smart Migration category
  /// (Photos, Videos, Audio, Documents, Installed APKs, and real Contacts `.vcf`)
  /// so they can be sent via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone)!
  Future<List<DeviceFileEntry>> prepareRealSmartMigrationFiles({
    int limitPerCategory = 200,
  }) async {
    if (_isPreparingMigration) return const [];
    _isPreparingMigration = true;
    _speedProfile = SpeedProfile.hyperTurbo;
    _safeNotify();

    try {
      final selectedIds = _cloneCategories
          .where((c) => c.selected)
          .map((c) => c.id)
          .toSet();
      final result = <DeviceFileEntry>[];

      if (selectedIds.contains('contacts')) {
        final vcf = await NativePlatformBridge.exportContactsToVcf();
        if (vcf.ok && vcf.path.isNotEmpty) {
          result.add(
            DeviceFileEntry(
              name: vcf.path.split('/').last,
              path: vcf.path,
              sizeBytes: vcf.sizeBytes > 0 ? vcf.sizeBytes : 1024,
              dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
              mimeType: 'text/vcard',
              folder: 'Contacts',
              isDirectory: false,
            ),
          );
        }
      }

      if (selectedIds.contains('photos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'photos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('videos')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'videos',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('audio')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'audio',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('docs')) {
        result.addAll(
          await NativePlatformBridge.listMediaItems(
            'documents',
            limit: limitPerCategory,
          ),
        );
      }
      if (selectedIds.contains('apps_apk')) {
        final apps = await NativePlatformBridge.listInstalledApps();
        result.addAll(apps.take(50));
      }

      return result.where((f) => !f.isDirectory && f.path.isNotEmpty).toList();
    } finally {
      _isPreparingMigration = false;
      _safeNotify();
    }
  }

  void setBurnMinutes(int mins) {
    _defaultBurnMinutes = mins;
    notifyListeners();
  }

  void setRemoteInternetEnabled(bool enabled) {
    _remoteInternetEnabled = enabled;
    if (enabled) {
      regenerateRemoteCode();
    } else {
      notifyListeners();
    }
  }

  void regenerateRemoteCode() {
    final a = 100 + _rng.nextInt(900);
    final b = 100 + _rng.nextInt(900);
    _remoteShareCode = '$a-$b';
    notifyListeners();
  }

  void setPreserveExifDates(bool v) {
    _preserveExifDates = v;
    notifyListeners();
  }

  void setSkipDuplicates(bool v) {
    _skipDuplicates = v;
    notifyListeners();
  }

  void setZeroCorruptionCheck(bool v) {
    _zeroCorruptionCheck = v;
    notifyListeners();
  }

  void setAiAutoTuner(bool v) {
    _aiAutoTunerEnabled = v;
    notifyListeners();
  }

  void setAiSmartRedact(bool v) {
    _aiSmartRedactEnabled = v;
    notifyListeners();
  }

  void setAiSmartTranscode(bool _) {
    // Do not expose an enabled state while no conversion implementation exists.
    _aiSmartTranscodeEnabled = false;
    notifyListeners();
  }

  void setAiSmartShrinkOptional(bool _) {
    // No perceptual video shrink pipeline is currently implemented.
    _aiSmartShrinkOptional = false;
    notifyListeners();
  }

  void setTrustedAutoAccept(bool v) {
    // Auto-accept is intentionally disabled until every receive path verifies
    // a persistent cryptographic peer identity and its revocation state.
    _trustedAutoAccept = false;
    notifyListeners();
  }

  void clearBanner() {
    _bannerMessage = null;
    notifyListeners();
  }

  Future<void> startResilientUrlDownload(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) return;
    final id = 'dl_${url.hashCode.abs()}';

    void upsert(ResilientDownloadTask task) {
      final idx = _resilientDownloads.indexWhere((t) => t.id == task.id);
      if (idx == -1) {
        _resilientDownloads.insert(0, task);
      } else {
        _resilientDownloads[idx] = task;
      }
      _safeNotify();
    }

    await _downloadService.startDownload(
      id: id,
      url: url,
      destinationDir: _destinationFolder,
      onProgress: upsert,
    );
  }

  void pauseResilientDownload(String id) {
    _downloadService.pause(id);
    _safeNotify();
  }

  @override
  void dispose() {
    _disposed = true;
    _engine.dispose();
    _vaultEngine.dispose();
    super.dispose();
  }
}
