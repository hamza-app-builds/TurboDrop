/// Point 38: vault send/receive mode.
///
/// Pure protocol/policy unit. It decides where transfers go and what may be
/// visible, but it does not itself encrypt, authenticate biometrics, or talk
/// to Android/iOS media stores. Integration must honor every guard in
/// [VaultTransferDecision] (encrypted staging, no plaintext temp file, no
/// media scan, `.nomedia`, generic notifications) and must call
/// [VaultTransferModeController.onAppBackgrounded] from the app lifecycle.
/// Until that wiring exists and is device-tested, this is a partial unit,
/// not a shipped privacy feature.
enum VaultTransferDirection { send, receive }

enum VaultAuthMethod { pin, biometric, pinAndBiometric }

enum VaultRoute {
  /// Normal user-visible storage (mode off).
  normalStorage,

  /// Encrypted vault storage; invisible outside the vault.
  encryptedVault,

  /// Refused; nothing may be written or read.
  denied,
}

/// One routing decision with the exact guards integration must apply.
class VaultTransferDecision {
  const VaultTransferDecision({
    required this.route,
    required this.reasonAr,
    required this.visibleInGallery,
    required this.visibleInFileManager,
    required this.visibleInAudioOrVideoApps,
    required this.visibleInSearch,
    required this.thumbnailOutsideVault,
    required this.notificationShowsFileName,
    required this.plaintextTempFileAllowed,
    required this.mediaScanAllowed,
    required this.requiresNomedia,
    required this.streamFromMemoryOnly,
  });

  final VaultRoute route;
  final String reasonAr;
  final bool visibleInGallery;
  final bool visibleInFileManager;
  final bool visibleInAudioOrVideoApps;
  final bool visibleInSearch;
  final bool thumbnailOutsideVault;
  final bool notificationShowsFileName;
  final bool plaintextTempFileAllowed;
  final bool mediaScanAllowed;
  final bool requiresNomedia;

  /// Sending from the vault decrypts in RAM/stream only, never to disk.
  final bool streamFromMemoryOnly;

  bool get allowed => route != VaultRoute.denied;
  bool get fullyHidden =>
      !visibleInGallery &&
      !visibleInFileManager &&
      !visibleInAudioOrVideoApps &&
      !visibleInSearch &&
      !thumbnailOutsideVault &&
      !notificationShowsFileName;
}

/// Controls vault transfer mode: enable, unlock, auto-lock, routing.
///
/// Receiving into the vault works while locked (encrypt on arrival; the
/// content cannot be listed or opened until unlock). Sending from the
/// vault, listing it, or disabling the mode require a fresh unlock.
/// Auto-lock fires on inactivity, on app backgrounding, and at a hard
/// session cap, whichever comes first.
class VaultTransferModeController {
  VaultTransferModeController({
    DateTime Function()? clock,
    Duration autoLockAfter = const Duration(minutes: 2),
    Duration maxUnlockedSession = const Duration(minutes: 15),
  }) : _clock = clock ?? DateTime.now,
       _autoLockAfter = autoLockAfter,
       _maxUnlockedSession = maxUnlockedSession {
    if (autoLockAfter <= Duration.zero ||
        autoLockAfter > const Duration(minutes: 10)) {
      throw ArgumentError.value(autoLockAfter, 'autoLockAfter');
    }
    if (maxUnlockedSession < autoLockAfter ||
        maxUnlockedSession > const Duration(hours: 1)) {
      throw ArgumentError.value(maxUnlockedSession, 'maxUnlockedSession');
    }
  }

  static const int maxFailedUnlocks = 5;
  static const Duration failedUnlockCooldown = Duration(minutes: 5);

  final DateTime Function() _clock;
  final Duration _autoLockAfter;
  final Duration _maxUnlockedSession;

  bool _enabled = false;
  bool _vaultInitialized = false;
  DateTime? _unlockedAt;
  DateTime? _lastActivityAt;
  int _failedUnlocks = 0;
  DateTime? _cooldownUntil;

  bool get enabled => _enabled;
  bool get vaultInitialized => _vaultInitialized;

  /// True only while unlocked and neither auto-lock nor the session cap
  /// has fired. Reading this after expiry locks the vault.
  bool get unlocked {
    final unlockedAt = _unlockedAt;
    if (!_enabled || unlockedAt == null) return false;
    final now = _clock();
    final idle = now.difference(_lastActivityAt ?? unlockedAt);
    final session = now.difference(unlockedAt);
    if (idle >= _autoLockAfter || session >= _maxUnlockedSession) {
      lock();
      return false;
    }
    return true;
  }

  /// Enables the mode. Refused unless the vault exists with a user PIN;
  /// there is no default-PIN vault to receive into.
  bool enable({required bool vaultInitialized, required bool pinSet}) {
    if (!vaultInitialized || !pinSet) return false;
    _vaultInitialized = true;
    _enabled = true;
    lock(); // enabling never implies unlocked
    return true;
  }

  /// Disabling requires an unlocked vault, so a borrowed unlocked phone
  /// cannot silently reroute future receives to visible storage.
  bool disable() {
    if (!_enabled) return true;
    if (!unlocked) return false;
    _enabled = false;
    lock();
    return true;
  }

  /// Records a platform-verified unlock (PIN and/or biometric prompt
  /// succeeded outside this unit). Returns false during cooldown.
  bool unlock({required VaultAuthMethod method, required bool verified}) {
    if (!_enabled || !_vaultInitialized) return false;
    final cooldown = _cooldownUntil;
    if (cooldown != null && _clock().isBefore(cooldown)) return false;
    if (!verified) {
      _failedUnlocks++;
      if (_failedUnlocks >= maxFailedUnlocks) {
        _failedUnlocks = 0;
        _cooldownUntil = _clock().add(failedUnlockCooldown);
        lock();
      }
      return false;
    }
    _failedUnlocks = 0;
    _cooldownUntil = null;
    _unlockedAt = _clock();
    _lastActivityAt = _clock();
    return true;
  }

  void lock() {
    _unlockedAt = null;
    _lastActivityAt = null;
  }

  /// Lifecycle hook: switching apps hides and locks the vault at once.
  void onAppBackgrounded() => lock();

  /// Any vault interaction postpones idle auto-lock (not the session cap).
  void recordActivity() {
    if (unlocked) _lastActivityAt = _clock();
  }

  /// Routes one transfer. [fromVault] marks a send whose source is inside
  /// the vault; normal sends are unaffected by the mode.
  VaultTransferDecision route({
    required VaultTransferDirection direction,
    bool fromVault = false,
  }) {
    if (!_enabled) {
      if (fromVault) {
        return _denied('الخزنة مقفولة الوضع؛ فعّل وضع الخزنة وافتحها أولًا.');
      }
      return _normalDecision();
    }
    if (direction == VaultTransferDirection.receive) {
      // Encrypt on arrival even while locked; opening still needs unlock.
      return _vaultDecision(
        unlocked
            ? 'يُستقبل داخل الخزنة المشفرة مباشرة.'
            : 'يُستقبل مشفرًا داخل الخزنة، ولا يُفتح إلا بعد الفتح ببصمة أو PIN.',
      );
    }
    if (!fromVault) {
      // The mode reroutes receives and vault sends; sending an ordinary
      // visible file stays an ordinary visible send.
      return _normalDecision();
    }
    if (!unlocked) {
      return _denied('الخزنة مقفولة؛ افتحها ببصمة أو PIN قبل الإرسال منها.');
    }
    recordActivity();
    return _vaultDecision(
      'يُرسل من الخزنة بفك تشفير في الذاكرة فقط، بلا نسخة مكشوفة على القرص.',
    );
  }

  /// Generic notification text: never a file name, thumbnail, or sender
  /// detail while the mode is on.
  String notificationTextAr() => _enabled
      ? 'وصل محتوى إلى الخزنة المشفرة.'
      : 'اكتمل النقل.';

  VaultTransferDecision _normalDecision() => const VaultTransferDecision(
    route: VaultRoute.normalStorage,
    reasonAr: 'نقل عادي ظاهر للمستخدم خارج الخزنة.',
    visibleInGallery: true,
    visibleInFileManager: true,
    visibleInAudioOrVideoApps: true,
    visibleInSearch: true,
    thumbnailOutsideVault: true,
    notificationShowsFileName: true,
    plaintextTempFileAllowed: true,
    mediaScanAllowed: true,
    requiresNomedia: false,
    streamFromMemoryOnly: false,
  );

  VaultTransferDecision _vaultDecision(String reasonAr) {
    return VaultTransferDecision(
      route: VaultRoute.encryptedVault,
      reasonAr: reasonAr,
      visibleInGallery: false,
      visibleInFileManager: false,
      visibleInAudioOrVideoApps: false,
      visibleInSearch: false,
      thumbnailOutsideVault: false,
      notificationShowsFileName: false,
      plaintextTempFileAllowed: false,
      mediaScanAllowed: false,
      requiresNomedia: true,
      streamFromMemoryOnly: true,
    );
  }

  VaultTransferDecision _denied(String reasonAr) => VaultTransferDecision(
    route: VaultRoute.denied,
    reasonAr: reasonAr,
    visibleInGallery: false,
    visibleInFileManager: false,
    visibleInAudioOrVideoApps: false,
    visibleInSearch: false,
    thumbnailOutsideVault: false,
    notificationShowsFileName: false,
    plaintextTempFileAllowed: false,
    mediaScanAllowed: false,
    requiresNomedia: true,
    streamFromMemoryOnly: true,
  );
}