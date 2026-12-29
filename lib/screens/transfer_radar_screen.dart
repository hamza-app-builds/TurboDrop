import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/themes.dart';
import '../engine/turbo_engine.dart';
import '../engine/receiver_transfer_policy.dart';
import '../platform/native_bridge.dart';
import '../state/app_controller.dart';
import '../widgets/file_actions_sheet.dart';
import '../widgets/qr_matrix.dart';
import '../widgets/radar_speedometer.dart';
import 'file_browser_screen.dart';
import 'iphone_bridge_screen.dart';
import 'transfer_session_screen.dart';

enum TransferRadarMode { send, receive }

/// Full-screen Auto-Activation + Bi-directional QR / Camera Authentication +
/// Speed Mode Selector + Live 5GHz Radar screen.
class TransferRadarScreen extends StatefulWidget {
  const TransferRadarScreen({
    super.key,
    required this.controller,
    required this.mode,
    this.filesToSend = const [],
    this.vaultToVault = false,
  });

  final AppController controller;
  final TransferRadarMode mode;
  final List<DeviceFileEntry> filesToSend;
  final bool vaultToVault;

  @override
  State<TransferRadarScreen> createState() => _TransferRadarScreenState();
}

class _TransferRadarScreenState extends State<TransferRadarScreen>
    with WidgetsBindingObserver {
  final TextEditingController _ipController = TextEditingController();
  final TextEditingController _manualQrController = TextEditingController();
  bool _sendingNow = false;
  final Set<String> _selectedRecipientIds = <String>{};
  bool _scanningQr = false;
  String? _statusNote;

  // Automatic sequential permissions & hardware activation wizard state
  bool _autoWizardActive = false;
  bool _autoWizardCompleted = false;
  bool _awaitingSettingsResume = false;
  bool _stepInFlight = false;
  String _currentWizardLabel = '';
  final Set<String> _attemptedSteps = <String>{};

  // Auto-open TransferSessionScreen on Receiver when Sender connects!
  late int _lastHandledSessionCounter;
  bool _sessionScreenOpen = false;
  bool _startedFallbackHotspot = false;
  final ReceiverConnectionPlan _receiverConnectionPlan =
      ReceiverConnectionPlan();

  void _onControllerChanged() {
    if (!mounted || _sessionScreenOpen) return;
    final c = widget.controller;
    if (c.sessionOpenCounter > _lastHandledSessionCounter &&
        c.activeSession != null) {
      _receiverConnectionPlan.markConnected();
      _lastHandledSessionCounter = c.sessionOpenCounter;
      _openLiveTransferSessionScreen();
    }
  }

  Future<void> _openLiveTransferSessionScreen() async {
    if (!mounted || _sessionScreenOpen) return;
    _sessionScreenOpen = true;
    await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => TransferSessionScreen(controller: widget.controller),
      ),
    );
    _sessionScreenOpen = false;
  }

  @override
  void initState() {
    super.initState();
    _lastHandledSessionCounter = widget.controller.sessionOpenCounter;
    widget.controller.addListener(_onControllerChanged);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final c = widget.controller;
      if (widget.mode == TransferRadarMode.send) {
        await c.stageSelectedFilesForWebDrop(widget.filesToSend);
      } else {
        // The receiver listener and its QR ticket are available immediately;
        // complete nearby discovery before exposing QR as the second path.
        // startReceiveRadar completes a bounded nearby scan before returning.
        // Keep QR visible; offer hotspot only if this fresh scan found no peer.
        await c.startReceiveRadar();
        _receiverConnectionPlan.finishNearbyDiscovery(
          peersFound: c.lastScanPeers.isNotEmpty,
        );
      }
      final r = await c.refreshHardwareReadiness();
      if (!mounted) return;

      // Pairing wizard covers only what Wi-Fi pairing needs. Storage,
      // camera and Bluetooth are on-demand features (file browser, QR
      // scanner tap, Bluetooth invite tap) and are never auto-asked.
      if (!r.isReadyForPairing) {
        setState(() {
          _autoWizardActive = true;
          _autoWizardCompleted = false;
        });
        await _advanceAutoWizard();
      } else {
        await _finishWizardAndStartRadar();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Automatically continue the sequential wizard when returning from Android Settings!
      Future<void>.delayed(const Duration(milliseconds: 280), () async {
        if (!mounted) return;
        await widget.controller.refreshHardwareReadiness();
        if (_awaitingSettingsResume && _autoWizardActive) {
          _awaitingSettingsResume = false;
          await _advanceAutoWizard();
        }
      });
    }
  }

  /// Automatically walks through every missing permission/hardware step
  /// one after another without forcing the user to keep clicking buttons!
  Future<void> _advanceAutoWizard() async {
    if (!mounted || !_autoWizardActive || _stepInFlight) return;
    _stepInFlight = true;
    final c = widget.controller;
    final s = c.s;

    try {
      while (mounted && _autoWizardActive) {
        final r = await c.refreshHardwareReadiness();
        if (!mounted || !_autoWizardActive) return;

        // 1. Nearby Devices runtime permission (Wi-Fi discovery only)
        if (!r.permissionsGranted && !_attemptedSteps.contains('perms')) {
          _attemptedSteps.add('perms');
          setState(() {
            _currentWizardLabel = s.t(
              'خطوة 1/3: إذن الأجهزة القريبة لاكتشاف الهاتف الآخر عبر الواي فاي...',
              'Step 1/3: Nearby Devices permission to discover the other phone over Wi-Fi...',
            );
          });
          await c.activateTransferPermissions();
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }

        // 2. Wi-Fi quick panel (waits for user to close panel & return)
        if (!r.wifiEnabled &&
            !r.hotspotActive &&
            !_attemptedSteps.contains('wifi')) {
          _attemptedSteps.add('wifi');
          setState(() {
            _currentWizardLabel = s.t(
              'خطوة 2/3: تفعيل الواي فاي (Wi-Fi)...',
              'Step 2/3: Enabling Wi-Fi...',
            );
          });
          _awaitingSettingsResume = true;
          await c.activateWifi();
          await Future<void>.delayed(const Duration(milliseconds: 350));
          final after = await c.refreshHardwareReadiness();
          if (after.wifiEnabled) {
            _awaitingSettingsResume = false;
            continue;
          }
          return;
        }

        // 3. Location GPS toggle (required by Android for Hotspot & Nearby)
        if (!r.locationEnabled && !_attemptedSteps.contains('location')) {
          _attemptedSteps.add('location');
          setState(() {
            _currentWizardLabel = s.t(
              'خطوة 3/3: تفعيل الموقع (GPS) لاكتشاف الأجهزة والهوتسبوت...',
              'Step 3/3: Enabling Location (GPS) for Hotspot & Radar...',
            );
          });
          _awaitingSettingsResume = true;
          await c.activateLocation();
          await Future<void>.delayed(const Duration(milliseconds: 350));
          final after = await c.refreshHardwareReadiness();
          if (after.locationEnabled) {
            _awaitingSettingsResume = false;
            continue;
          }
          return;
        }

        // All steps done -> automatically reveal QR Code + Camera Scanner + Radar!
        await _finishWizardAndStartRadar();
        return;
      }
    } finally {
      _stepInFlight = false;
    }
  }

  Future<void> _finishWizardAndStartRadar() async {
    if (!mounted) return;
    setState(() {
      _autoWizardActive = false;
      _autoWizardCompleted = true;
      _awaitingSettingsResume = false;
      _currentWizardLabel = '';
    });
    final c = widget.controller;
    if (widget.mode == TransferRadarMode.receive) {
      // Discovery is the first connection path. QR is already visible as the
      // second path; a local hotspot is deliberately an explicit last resort.
      await c.scanRadar();
    } else {
      await c.stageSelectedFilesForWebDrop(widget.filesToSend);
      await c.scanRadar();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    WidgetsBinding.instance.removeObserver(this);
    _ipController.dispose();
    _manualQrController.dispose();
    if (widget.mode == TransferRadarMode.receive) {
      widget.controller.stopReceiveRadar();
      if (_startedFallbackHotspot) {
        unawaited(NativePlatformBridge.stopLocalHotspot());
      }
    }
    super.dispose();
  }

  Future<void> _openQrCameraScanner() async {
    if (_scanningQr || _sendingNow) return;
    final c = widget.controller;
    final isSend = widget.mode == TransferRadarMode.send;

    setState(() {
      _scanningQr = true;
      _statusNote = c.s.t(
        '📷 الكاميرا تُستخدم لمسح باركود الربط فقط — جاري طلب إذنها وفتح الماسح...',
        '📷 Camera is used only to scan the pairing QR — requesting it and opening the scanner...',
      );
    });

    try {
      // Camera is asked only here, at QR-scan tap time — never bundled
      // into pairing. If declined, the scanner still opens and Android
      // shows its own prompt; manual/IP pairing remains available.
      await NativePlatformBridge.requestCameraPermission();
      if (!mounted) return;

      final scanned = await NativePlatformBridge.scanQrCode(
        prompt: isSend
            ? c.s.t(
                'وجّه الكاميرا نحو باركود الجهاز المستقبل للإرسال الفوري',
                'Point camera at Receiver QR code to pair & send',
              )
            : c.s.t(
                'وجّه الكاميرا نحو باركود الجهاز المرسل للاستقبال الفوري',
                'Point camera at Sender QR code to pair & receive',
              ),
      );

      if (!mounted) return;
      if (scanned == null || scanned.isEmpty) {
        setState(() {
          _statusNote = c.s.t(
            'تم إغلاق كاشف الباركود — يمكنك المسح مجدداً أو جعل الطرف الآخر يمسح باركودك.',
            'QR scanner closed — scan again or let the other device scan your QR.',
          );
        });
        return;
      }

      await _pairWithQrText(scanned);
    } finally {
      if (mounted) {
        setState(() {
          _scanningQr = false;
        });
      }
    }
  }

  /// Single pairing contract for camera scans and the manual fallback:
  /// the same payload validation, candidate selection, authentication and
  /// transfer path runs regardless of how the QR text arrived.
  Future<void> _pairWithQrText(String scanned) async {
    final c = widget.controller;
    final isSend = widget.mode == TransferRadarMode.send;
    c.clearActiveSessionForPairing();
    setState(() {
      _sendingNow = true;
    });
    final pairingFuture = c.handleScannedQrPayload(
      scanned,
      isSendMode: isSend,
      filesToSend: widget.filesToSend,
      vaultToVault: widget.vaultToVault,
    );
    if (c.activeSession != null) {
      unawaited(
        pairingFuture.then((outcome) {
          if (mounted) {
            setState(() {
              _sendingNow = false;
              _statusNote = outcome.message;
            });
          }
        }),
      );
      await _openLiveTransferSessionScreen();
    } else {
      final outcome = await pairingFuture;
      if (mounted) {
        setState(() {
          _sendingNow = false;
          _statusNote = outcome.message;
        });
      }
    }
  }

  Future<void> _pairManualQr() async {
    final text = _manualQrController.text.trim();
    if (text.isEmpty || _sendingNow || _scanningQr) return;
    await _pairWithQrText(text);
  }

  Future<void> _sendToPeer(PeerDevice peer) async {
    if (_sendingNow || widget.filesToSend.isEmpty) return;
    final c = widget.controller;
    c.beginSessionForUi(
      isOutgoing: true,
      peerName: peer.name,
      files: widget.filesToSend,
      peer: peer,
      isConnecting: false,
      stageMessage: c.s.t(
        '⚡ جاري إرسال ${widget.filesToSend.length} ملف إلى ${peer.name}...',
        '⚡ Sending ${widget.filesToSend.length} file(s) to ${peer.name}...',
      ),
    );
    setState(() {
      _sendingNow = true;
    });
    unawaited(
      c
          .sendFilesToPeer(
            peer: peer,
            files: widget.filesToSend,
            vaultToVault: widget.vaultToVault,
          )
          .then((sentCount) {
            if (mounted) {
              setState(() {
                _sendingNow = false;
                _statusNote = sentCount == widget.filesToSend.length
                    ? c.s.t(
                        '✅ تم إرسال $sentCount ملف بنجاح 100% إلى ${peer.name}!',
                        '✅ Successfully sent $sentCount file(s) to ${peer.name}!',
                      )
                    : c.s.t(
                        '⚠️ تم إرسال $sentCount من ${widget.filesToSend.length} ملف.',
                        '⚠️ Sent $sentCount/${widget.filesToSend.length} file(s).',
                      );
              });
            }
          }),
    );
    await _openLiveTransferSessionScreen();
  }

  Future<void> _sendToSelectedPeers() async {
    if (_sendingNow || widget.filesToSend.isEmpty) return;
    final c = widget.controller;
    final selected = c.peers
        .where((peer) => _selectedRecipientIds.contains(peer.id))
        .toList(growable: false);
    if (selected.length < 2) return;
    setState(() => _sendingNow = true);
    final sendFuture = c.sendFilesToPeers(
      peers: selected,
      files: widget.filesToSend,
      vaultToVault: widget.vaultToVault,
    );
    unawaited(
      sendFuture.then((sentCount) {
        if (!mounted) return;
        setState(() {
          _sendingNow = false;
          _statusNote = c.s.t(
            'اكتمل $sentCount من ${selected.length * widget.filesToSend.length} عملية نقل إلى الأجهزة المحددة.',
            'Completed $sentCount of ${selected.length * widget.filesToSend.length} transfers to selected devices.',
          );
        });
      }),
    );
    await _openLiveTransferSessionScreen();
  }

  Future<void> _connectManualIp() async {
    final ip = _ipController.text.trim();
    if (ip.isEmpty) return;
    setState(() {
      _statusNote = widget.controller.s.t(
        'جاري البحث والاقتران بالعنوان $ip...',
        'Connecting to $ip...',
      );
    });
    final peer = await widget.controller.connectPeerByIp(ip);
    if (!mounted) return;
    if (peer == null) {
      setState(() {
        _statusNote = widget.controller.s.t(
          '❌ لم يتم العثور على TurboDrop على العنوان $ip — تأكد أن الجهازين على نفس الشبكة.',
          '❌ No TurboDrop device answered at $ip — verify both devices share Wi-Fi/Hotspot.',
        );
      });
      return;
    }
    setState(() {
      _statusNote = widget.controller.s.t(
        '✅ تم الاقتران بجهاز ${peer.name} (${peer.ip})!',
        '✅ Paired with ${peer.name} (${peer.ip})!',
      );
    });
    if (widget.mode == TransferRadarMode.send &&
        widget.filesToSend.isNotEmpty) {
      await _sendToPeer(peer);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        final s = c.s;
        final theme = c.themeSpec;
        final isSend = widget.mode == TransferRadarMode.send;
        final topTx = c.activeTopTransfer;
        final readiness = c.hardwareReadiness;
        final qrData = c.buildPairingQrData(
          isSendMode: isSend,
          vaultToVault: widget.vaultToVault,
        );

        return Scaffold(
          appBar: AppBar(
            title: Text(
              isSend
                  ? s.t(
                      '🚀 إرسال • المصادقة والباركود',
                      '🚀 Send • QR Auth & Speed',
                    )
                  : s.t(
                      '📥 استقبال • المصادقة والباركود',
                      '📥 Receive • QR Auth & Speed',
                    ),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w900,
                color: theme.textPrimary,
              ),
            ),
            actions: [
              TextButton.icon(
                onPressed: () {
                  Navigator.of(context).push<Object?>(
                    MaterialPageRoute<Object?>(
                      builder: (_) => IphoneBridgeScreen(
                        controller: c,
                        initialFilesToSend: widget.filesToSend,
                      ),
                    ),
                  );
                },
                icon: Icon(
                  Icons.phone_iphone_rounded,
                  size: 16,
                  color: theme.accent,
                ),
                label: Text(
                  s.t('آيفون 🍎', 'iPhone 🍎'),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w900,
                    color: theme.accent,
                  ),
                ),
              ),
              IconButton(
                tooltip: s.t('تحديث الحالة والرادار', 'Refresh Status & Radar'),
                onPressed: c.isScanningPeers
                    ? null
                    : () {
                        c.refreshHardwareReadiness();
                        c.scanRadar();
                      },
                icon: c.isScanningPeers
                    ? SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: theme.primary,
                        ),
                      )
                    : Icon(Icons.refresh_rounded, color: theme.primary),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
            children: [
              // 0. PINNED REAL TRANSFER PROGRESS BANNER AT THE VERY TOP
              if (topTx != null) ...[
                _buildLiveTransferBanner(context, c, topTx),
                const SizedBox(height: 12),
              ],

              // Summary header (files staged for Send OR Receive Save Folder / Vault)
              if (isSend)
                _buildSendBatchSummary(c)
              else
                _buildReceiveDestinationControls(context, c),
              const SizedBox(height: 12),

              // 1. PRE-CONNECTION SEQUENTIAL AUTO-ACTIVATION CHECKLIST PANEL
              _buildAutoActivationPanel(c, readiness, isSend),
              const SizedBox(height: 12),

              // While automatic sequential permissions are popping up, wait cleanly
              // before unveiling QR & Radar (with an always-available Skip button!)
              if (_autoWizardActive && !_autoWizardCompleted && isSend) ...[
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: theme.surfaceElevated,
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(
                      color: theme.primary.withValues(alpha: 0.55),
                    ),
                  ),
                  child: Column(
                    children: [
                      SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 3,
                          color: theme.primary,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        _currentWizardLabel.isNotEmpty
                            ? _currentWizardLabel
                            : s.t(
                                '⚡ جاري تفعيل الصلاحيات بالتتابع تلقائياً... سيظهر الباركود والرادار فوراً بعد الانتهاء.',
                                '⚡ Auto-enabling permissions sequentially... QR & Radar will appear right after.',
                              ),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          color: theme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: _finishWizardAndStartRadar,
                        icon: const Icon(Icons.skip_next_rounded, size: 18),
                        label: Text(
                          s.t(
                            'تخطي وفتح الباركود والرادار الآن ⏭️',
                            'Skip & Open QR + Radar Now ⏭️',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ] else ...[
                // 2. BI-DIRECTIONAL QR CODE & CAMERA AUTHENTICATION PANEL
                // Connection path 1: discover peers on the current local network.
                _buildLiveRadarPanel(c, isSend),
                const SizedBox(height: 12),

                // Connection path 2: QR pairing remains available if discovery misses.
                _buildQrAuthenticationPanel(c, readiness, qrData, isSend),
                const SizedBox(height: 12),

                // Transfer speed controls follow pairing choices.
                _buildSpeedProfileSelector(c, isSend),
                const SizedBox(height: 12),

                if (_statusNote != null || c.activationStatus != null)
                  Container(
                    padding: const EdgeInsets.all(12),
                    margin: const EdgeInsets.only(bottom: 12),
                    decoration: BoxDecoration(
                      color: theme.surfaceElevated,
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: theme.primary.withValues(alpha: 0.35),
                      ),
                    ),
                    child: Text(
                      _statusNote ?? c.activationStatus!,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: theme.primary,
                      ),
                    ),
                  ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildLiveTransferBanner(
    BuildContext context,
    AppController c,
    RealTransferProgress topTx,
  ) {
    final s = c.s;
    final theme = c.themeSpec;
    final Color accent = topTx.failed
        ? theme.danger
        : topTx.completed
        ? theme.success
        : theme.primary;

    final matchedTx = c.transfers.cast<TransferItem?>().firstWhere(
      (t) =>
          t != null &&
          (t.id == topTx.transferId || t.fileName == topTx.fileName),
      orElse: () => null,
    );

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [accent.withValues(alpha: 0.22), theme.surface],
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: accent, width: 1.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                topTx.isOutgoing
                    ? Icons.upload_rounded
                    : Icons.download_rounded,
                color: accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '${topTx.isOutgoing ? s.t("⬆️ إرسال", "⬆️ Sending") : s.t("⬇️ استقبال", "⬇️ Receiving")}: ${topTx.fileName}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 13,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              Text(
                '${(topTx.progress * 100).toStringAsFixed(0)}%',
                style: TextStyle(fontWeight: FontWeight.w900, color: accent),
              ),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(99),
            child: LinearProgressIndicator(
              value: topTx.progress,
              minHeight: 8,
              color: accent,
              backgroundColor: theme.background,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  '${formatBytes(topTx.transferredBytes)} / ${formatBytes(topTx.totalBytes)} • ⚡ ${topTx.speedMBps.toStringAsFixed(1)} MB/s • ${topTx.peerName}${topTx.isEncrypted ? " • 🔒 AES-256-GCM" : ""}',
                  style: TextStyle(fontSize: 11, color: theme.textSecondary),
                ),
              ),
              if (topTx.completed && matchedTx != null)
                FilledButton.tonalIcon(
                  onPressed: () => showTransferredFileActionsSheet(
                    context: context,
                    controller: c,
                    tx: matchedTx,
                  ),
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                  ),
                  icon: Icon(
                    matchedTx.isVideo || matchedTx.isAudio
                        ? Icons.play_arrow_rounded
                        : matchedTx.isApk
                        ? Icons.install_mobile_rounded
                        : Icons.open_in_new_rounded,
                    size: 16,
                  ),
                  label: Text(
                    matchedTx.isVideo || matchedTx.isAudio
                        ? s.t('تشغيل 🎬', 'Play 🎬')
                        : matchedTx.isApk
                        ? s.t('تثبيت 📦', 'Install 📦')
                        : s.t('فتح 📂', 'Open 📂'),
                    style: const TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSendBatchSummary(AppController c) {
    final s = c.s;
    final theme = c.themeSpec;
    final totalBytes = widget.filesToSend.fold<int>(
      0,
      (sum, item) => sum + item.sizeBytes,
    );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: theme.primary.withValues(alpha: 0.45)),
      ),
      child: Row(
        children: [
          Icon(
            widget.vaultToVault
                ? Icons.lock_rounded
                : Icons.file_present_rounded,
            color: widget.vaultToVault ? theme.accent : theme.primary,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t(
                    'جاهز لإرسال ${widget.filesToSend.length} ملف (${formatBytes(totalBytes)})',
                    'Ready to send ${widget.filesToSend.length} file(s) (${formatBytes(totalBytes)})',
                  ),
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 13,
                    color: theme.textPrimary,
                  ),
                ),
                Text(
                  widget.vaultToVault
                      ? s.t(
                          '🔒 وضع خزنة لخزنة: سيُحفظ مشفراً في خزنة المستقبل مباشرة',
                          '🔒 Vault-to-Vault: encrypts straight into receiver Vault',
                        )
                      : s.t(
                          'فعّل التجهيزات ثم امسح باركود المستقبل (أو اجعله يمسح باركودك) للبدء!',
                          'Enable toggles, then scan Receiver QR (or show yours) to start!',
                        ),
                  style: TextStyle(fontSize: 11, color: theme.textSecondary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildReceiveDestinationControls(
    BuildContext context,
    AppController c,
  ) {
    final s = c.s;
    final theme = c.themeSpec;
    return Column(
      children: [
        Material(
          color: c.receiveDirectToVault
              ? theme.accent.withValues(alpha: 0.16)
              : theme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(
              color: c.receiveDirectToVault ? theme.accent : theme.border,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: SwitchListTile(
            value: c.receiveDirectToVault,
            activeTrackColor: theme.accent,
            onChanged: c.setReceiveDirectToVault,
            secondary: Icon(Icons.lock_rounded, color: theme.accent),
            title: Text(
              s.t(
                '🔒 الحفظ المباشر داخل الخزنة الآمنة',
                '🔒 Save Directly to Encrypted Stealth Vault',
              ),
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: theme.textPrimary,
              ),
            ),
            subtitle: Text(
              s.t(
                'تشفير فوري للملفات المستلمة بدون ظهورها في الاستوديو',
                'Encrypt incoming files immediately & hide from Gallery',
              ),
              style: TextStyle(fontSize: 11, color: theme.textSecondary),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: theme.border),
          ),
          child: Row(
            children: [
              Icon(Icons.folder_rounded, color: theme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('📁 مجلد الحفظ:', '📁 Save Folder:'),
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: theme.textSecondary,
                      ),
                    ),
                    Text(
                      c.destinationFolder,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: theme.primary,
                      ),
                    ),
                  ],
                ),
              ),
              FilledButton.tonal(
                onPressed: () async {
                  await Navigator.of(context).push<Object?>(
                    MaterialPageRoute<Object?>(
                      builder: (_) => DeviceFileBrowserScreen(
                        controller: c,
                        mode: FileBrowserMode.pickDestinationFolder,
                      ),
                    ),
                  );
                },
                child: Text(
                  s.t('تغيير / مجلد جديد', 'Pick / New'),
                  style: const TextStyle(fontSize: 11),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  /// SECTION 1: Sequential Pre-Connection Hardware Activation Panel
  Widget _buildAutoActivationPanel(
    AppController c,
    HardwareReadiness r,
    bool isSend,
  ) {
    final s = c.s;
    final theme = c.themeSpec;
    final allReady = r.isReadyForPairing;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: allReady
              ? theme.success.withValues(alpha: 0.7)
              : const Color(0xFFFFB020).withValues(alpha: 0.7),
          width: 1.4,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                allReady
                    ? Icons.verified_rounded
                    : Icons.settings_suggest_rounded,
                color: allReady ? theme.success : const Color(0xFFFFB020),
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  s.t(
                    '⚙️ لوحة التفعيلات التلقائية (قبل المصادقة)',
                    '⚙️ Pre-Auth Auto-Activation Panel',
                  ),
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 13.5,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: (allReady ? theme.success : const Color(0xFFFFB020))
                      .withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  allReady ? s.t('جاهز ✅', 'Ready ✅') : s.t('تجهيز', 'Setup'),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w900,
                    color: allReady ? theme.success : const Color(0xFFFFB020),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            s.t(
              'اضغط على الزر بالأسفل أو على أي خيار لتفعيل الأذونات والواي فاي والبلوتوث والموقع والهوتسبوت تباعاً بدون استهلاك باقة:',
              'Tap the button below or any toggle to activate Permissions, Wi-Fi, Bluetooth, GPS & Direct Hotspot sequentially (0 MB mobile data):',
            ),
            style: TextStyle(fontSize: 11, color: theme.textSecondary),
          ),
          const SizedBox(height: 10),

          // Individual tappable activation tiles
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _ActivationChip(
                theme: theme,
                icon: Icons.folder_rounded,
                label: s.t('صلاحية الملفات', 'Storage'),
                active: r.storageGranted,
                onTap: c.activateStoragePermission,
              ),
              _ActivationChip(
                theme: theme,
                icon: Icons.camera_alt_rounded,
                label: s.t('الأجهزة القريبة', 'Nearby Devices'),
                active: r.permissionsGranted,
                onTap: c.activateTransferPermissions,
              ),
              _ActivationChip(
                theme: theme,
                icon: Icons.wifi_rounded,
                label: s.t('واي فاي Wi-Fi', 'Wi-Fi'),
                active: r.wifiEnabled,
                onTap: c.activateWifi,
              ),
              _ActivationChip(
                theme: theme,
                icon: Icons.bluetooth_rounded,
                label: s.t('بلوتوث', 'Bluetooth'),
                active: r.bluetoothEnabled,
                onTap: c.activateBluetooth,
              ),
              _ActivationChip(
                theme: theme,
                icon: Icons.location_on_rounded,
                label: s.t('الموقع GPS', 'Location GPS'),
                active: r.locationEnabled,
                onTap: c.activateLocation,
              ),
              _ActivationChip(
                theme: theme,
                icon: Icons.wifi_tethering_rounded,
                label: r.hotspotActive
                    ? s.t('هوتسبوت شغال 📡', 'Hotspot ON 📡')
                    : s.t('تشغيل هوتسبوت', 'Start Hotspot'),
                active: r.hotspotActive,
                onTap: c.toggleLocalHotspot,
              ),
            ],
          ),
          const SizedBox(height: 12),

          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _stepInFlight || c.isActivatingHardware
                  ? null
                  : () {
                      _attemptedSteps.clear();
                      setState(() {
                        _autoWizardActive = true;
                        _autoWizardCompleted = false;
                      });
                      _advanceAutoWizard();
                    },
              icon: c.isActivatingHardware
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Icon(
                      allReady
                          ? Icons.check_circle_rounded
                          : Icons.bolt_rounded,
                      size: 18,
                    ),
              label: Text(
                allReady
                    ? s.t(
                        '✅ تم التفعيل بالكامل — إعادة فحص التجهيزات',
                        '✅ All Ready — Re-verify Hardware',
                      )
                    : s.t(
                        '⚡ تفعيل كل المتطلبات بالتتابع تلقائياً',
                        '⚡ Auto-Activate All Sequentially',
                      ),
                style: const TextStyle(fontWeight: FontWeight.w900),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// SECTION 2: Bi-directional QR Code & Built-in Camera Scanner Panel
  Widget _buildQrAuthenticationPanel(
    AppController c,
    HardwareReadiness r,
    String qrData,
    bool isSend,
  ) {
    final s = c.s;
    final theme = c.themeSpec;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [theme.primary.withValues(alpha: 0.14), theme.surface],
        ),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: theme.primary.withValues(alpha: 0.65),
          width: 1.5,
        ),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Icon(Icons.qr_code_scanner_rounded, color: theme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  s.t(
                    '🔐 لوحة المصادقة بالباركود والكاميرا',
                    '🔐 QR & Camera Authentication Panel',
                  ),
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 14,
                    color: theme.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            isSend
                ? s.t(
                    'افتح الكاميرا لمسح باركود المستقبل للإرسال فوراً — أو اجعل المستقبل يمسح باركودك بالأسفل ليسحب الملفات تلقائياً!',
                    'Open camera to scan Receiver QR to push files — OR let Receiver scan your QR below to pull automatically!',
                  )
                : s.t(
                    'اجعل المرسل يمسح هذا الباركود — أو افتح الكاميرا لمسح باركود المرسل لسحب الملفات تلقائياً!',
                    'Let Sender scan this QR — OR open camera to scan Sender QR to pull files automatically!',
                  ),
            style: TextStyle(fontSize: 11.5, color: theme.textSecondary),
          ),
          const SizedBox(height: 14),

          // BIG PRIMARY CAMERA QR SCANNER BUTTON
          SizedBox(
            width: double.infinity,
            height: 50,
            child: FilledButton.icon(
              onPressed: (_scanningQr || _sendingNow)
                  ? null
                  : _openQrCameraScanner,
              style: FilledButton.styleFrom(
                backgroundColor: theme.primary,
                foregroundColor: Colors.black,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
              ),
              icon: _scanningQr
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.black,
                      ),
                    )
                  : const Icon(Icons.qr_code_scanner_rounded, size: 22),
              label: Text(
                isSend
                    ? s.t(
                        '📷 فتح كاشف الباركود (مسح باركود المستقبل)',
                        '📷 Open QR Scanner (Scan Receiver)',
                      )
                    : s.t(
                        '📷 فتح كاشف الباركود (مسح باركود المرسل)',
                        '📷 Open QR Scanner (Scan Sender)',
                      ),
                style: const TextStyle(
                  fontWeight: FontWeight.w900,
                  fontSize: 13.5,
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),

          Row(
            children: [
              Expanded(child: Divider(color: theme.border)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  s.t(
                    'أو اعرض باركود جهازك للجهاز الآخر',
                    'OR show your QR to the other device',
                  ),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w800,
                    color: theme.textSecondary,
                  ),
                ),
              ),
              Expanded(child: Divider(color: theme.border)),
            ],
          ),
          const SizedBox(height: 12),

          if (qrData.isEmpty)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: theme.surfaceElevated,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: theme.primary.withValues(alpha: 0.5)),
              ),
              child: Text(
                s.t(
                  'لسه مفيش عنوان شبكة حقيقي لعرض QR. وصّل الجهاز بنفس الواي فاي أو شغّل الهوتسبوت، وهيظهر الباركود تلقائيًا.',
                  'No real LAN address yet, so no QR is shown. Join the same Wi-Fi or start the hotspot and the QR will appear.',
                ),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: theme.textPrimary,
                ),
              ),
            )
          else
            LayoutBuilder(
              builder: (context, constraints) {
                final qrSize = constraints.maxWidth.clamp(220.0, 272.0);
                return Center(
                  child: QrMatrixView(data: qrData, size: qrSize),
                );
              },
            ),
          const SizedBox(height: 10),
          if (qrData.isNotEmpty)
            OutlinedButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: qrData));
                if (!mounted) return;
                setState(() {
                  _statusNote = s.t(
                    'تم نسخ رمز الربط. الصقه في الجهاز الآخر لو الكاميرا لم تقرأ الباركود.',
                    'Pairing code copied. Paste it on the other device if its camera cannot read the QR.',
                  );
                });
              },
              icon: const Icon(Icons.copy_rounded, size: 16),
              label: Text(
                s.t(
                  'نسخ رمز الربط كبديل يدوي',
                  'Copy pairing code as manual fallback',
                ),
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _manualQrController,
                  minLines: 1,
                  maxLines: 2,
                  decoration: InputDecoration(
                    hintText: s.t(
                      'الكاميرا مش قارية؟ الصق رمز ربط الجهاز الآخر هنا',
                      'Camera cannot read it? Paste the other device pairing code here',
                    ),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              FilledButton.tonal(
                onPressed: (_sendingNow || _scanningQr) ? null : _pairManualQr,
                child: Text(s.t('ربط', 'Pair')),
              ),
            ],
          ),
          const SizedBox(height: 10),

          if (!isSend &&
              c.capabilities.osName.startsWith('Android') &&
              _receiverConnectionPlan.allowHotspotFallback &&
              c.lastScanPeers.isEmpty &&
              !r.hotspotActive)
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _sendingNow
                    ? null
                    : () async {
                        if (!_receiverConnectionPlan.startHotspotFallback()) {
                          return;
                        }
                        final info = await c.toggleLocalHotspot();
                        if (!mounted) return;
                        if (info.active) _startedFallbackHotspot = true;
                        setState(() {
                          _statusNote = info.active
                              ? s.t(
                                  'تم تشغيل الشبكة المحلية الاحتياطية. امسح رمز QR المحدث للاتصال بها.',
                                  'Fallback local hotspot is active. Scan the refreshed QR code to join it.',
                                )
                              : (info.error ??
                                    s.t(
                                      'تعذر تشغيل الهوتسبوت.',
                                      'Could not start hotspot.',
                                    ));
                        });
                      },
                icon: const Icon(Icons.wifi_tethering_rounded),
                label: Text(
                  s.t(
                    'لم يظهر الجهاز؟ تشغيل هوتسبوت احتياطي',
                    'No device found? Start fallback hotspot',
                  ),
                ),
              ),
            ),
          if (!isSend &&
              c.capabilities.osName.startsWith('Android') &&
              _receiverConnectionPlan.allowHotspotFallback &&
              !r.hotspotActive)
            const SizedBox(height: 8),
          if (!isSend && c.capabilities.osName.startsWith('iPhone'))
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                s.t(
                  'على الآيفون: إذا تعذر الاكتشاف عبر الشبكة، فعّل نقطة الاتصال الشخصية من إعدادات iOS يدويًا ثم أعد مسح رمز QR.',
                  'On iPhone, if local discovery fails, enable Personal Hotspot in iOS Settings manually, then scan the QR again.',
                ),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11, color: theme.textSecondary),
              ),
            ),

          if (r.hotspotActive)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: theme.success.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(99),
                border: Border.all(color: theme.success.withValues(alpha: 0.6)),
              ),
              child: Text(
                s.t(
                  '📡 هوتسبوت مدمج داخل الباركود: ${r.hotspotSsid} (0 MB إنترنت)',
                  '📡 Hotspot embedded in QR: ${r.hotspotSsid} (0 MB data)',
                ),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: theme.success,
                ),
              ),
            )
          else
            OutlinedButton.icon(
              onPressed: c.isActivatingHardware ? null : c.toggleLocalHotspot,
              icon: Icon(
                Icons.wifi_tethering_rounded,
                size: 16,
                color: theme.accent,
              ),
              label: Text(
                s.t(
                  '📡 تشغيل هوتسبوت سريع مدمج داخل الباركود (بدون راوتر)',
                  '📡 Embed Direct Hotspot inside QR (No Router Needed)',
                ),
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color: theme.accent,
                ),
              ),
            ),
          const SizedBox(height: 6),
          SelectableText(
            c.effectiveLocalIp.isEmpty
                ? s.t('العنوان: لسه غير جاهز', 'Address: not ready yet')
                : 'IP: ${c.effectiveLocalIp}:${c.webDropStatus.port}',
            style: TextStyle(
              fontWeight: FontWeight.w800,
              fontSize: 12,
              color: theme.primary,
            ),
          ),
        ],
      ),
    );
  }

  /// SECTION 3: Transfer Speed Profiles DIRECTLY BELOW the QR Authentication Panel!
  Widget _buildSpeedProfileSelector(AppController c, bool isSend) {
    final s = c.s;
    final theme = c.themeSpec;
    final selected = c.speedProfile;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: theme.accent.withValues(alpha: 0.5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.speed_rounded, color: theme.accent, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  isSend
                      ? s.t(
                          '⚡ أوضاع الإرسال (اختر سرعة النقل قبل البدء)',
                          '⚡ Send Speed Modes (Choose Before Transfer)',
                        )
                      : s.t(
                          '⚡ أوضاع الاستقبال (اختر سرعة الاستقبال)',
                          '⚡ Receive Speed Modes (Choose Speed Profile)',
                        ),
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 13.5,
                    color: theme.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _SpeedModeTile(
            theme: theme,
            selected: selected == SpeedProfile.hyperTurbo,
            emoji: '🔥',
            title: s.t(
              'تربو التربو (Hyper-Turbo • فائق فائق السرعة)',
              'Hyper-Turbo (Maximum Overdrive)',
            ),
            subtitle: s.t(
              'حتى 20 مسارًا تطبيقيًا متزامنًا (طلبات نقل، ليست قنوات راديو Wi-Fi مستقلة) • شرائح 1MB • استكمال آمن مع فحص سلامة كل شريحة',
              'Up to 20 concurrent application lanes (transfer requests, not independent Wi-Fi radio channels) • 1MB chunks • verified chunks and safe resume',
            ),
            accent: theme.primary,
            onTap: () => c.setSpeedProfile(SpeedProfile.hyperTurbo),
          ),
          const SizedBox(height: 8),
          _SpeedModeTile(
            theme: theme,
            selected: selected == SpeedProfile.turboStandard,
            emoji: '⚡',
            title: s.t(
              'تربو قياسي (Turbo Standard)',
              'Turbo Standard (Balanced)',
            ),
            subtitle: s.t(
              'حتى 16 مسارًا تطبيقيًا متزامنًا (طلبات نقل، ليست قنوات راديو مستقلة) • شرائح 768KB • توازن بين السرعة والثبات',
              'Up to 16 concurrent application lanes (transfer requests, not independent radio channels) • 768KB chunks for balanced speed and stability',
            ),
            accent: theme.accent,
            onTap: () => c.setSpeedProfile(SpeedProfile.turboStandard),
          ),
          const SizedBox(height: 8),
          _SpeedModeTile(
            theme: theme,
            selected: selected == SpeedProfile.ecoBackground,
            emoji: '🌿',
            title: s.t(
              'وضع اقتصادي وهادئ (Eco Background)',
              'Eco Background (Cool & Battery Safe)',
            ),
            subtitle: s.t(
              'مساران تطبيقيان متزامنان كحد أقصى • شرائح 256KB • حمل أقل على البطارية والحرارة',
              'Up to 2 concurrent application lanes • 256KB chunks to reduce battery and thermal load',
            ),
            accent: theme.success,
            onTap: () => c.setSpeedProfile(SpeedProfile.ecoBackground),
          ),
        ],
      ),
    );
  }

  /// SECTION 4: Live 5GHz LAN Radar + Manual IP Quick-Pair
  Widget _buildLiveRadarPanel(AppController c, bool isSend) {
    final s = c.s;
    final theme = c.themeSpec;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: theme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.radar_rounded, color: theme.primary, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  c.isScanningPeers
                      ? s.t(
                          'جاري البحث التلقائي على الشبكة المحلية...',
                          'Scanning local Wi-Fi / Hotspot LAN...',
                        )
                      : s.t(
                          '📡 الرادار السريع (${c.peers.length} جهاز على نفس الشبكة)',
                          '📡 Quick LAN Radar (${c.peers.length} peer(s) found)',
                        ),
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w800,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              TextButton(
                onPressed: c.isScanningPeers ? null : c.scanRadar,
                child: Text(s.t('مسح 🔄', 'Scan 🔄')),
              ),
            ],
          ),
          TurboRadarWidget(
            theme: theme,
            peers: c.peers,
            selectedPeerId: c.selectedPeer?.id,
            onSelectPeer: (id) {
              c.selectPeer(id);
              if (isSend) {
                final target = c.peers.firstWhere((p) => p.id == id);
                _sendToPeer(target);
              }
            },
            isHyperTurbo: c.speedProfile == SpeedProfile.hyperTurbo,
          ),
          if (c.peers.isNotEmpty) ...[
            const Divider(),
            for (final peer in c.peers)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: CircleAvatar(
                  backgroundColor: theme.primary.withValues(alpha: 0.16),
                  child: Icon(Icons.smartphone_rounded, color: theme.primary),
                ),
                title: Text(
                  peer.name,
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    fontSize: 13,
                    color: theme.textPrimary,
                  ),
                ),
                subtitle: Text(
                  '${peer.ip}:${peer.port} • ${peer.protocolLabel}',
                  style: TextStyle(fontSize: 11, color: theme.success),
                ),
                trailing: isSend
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Checkbox(
                            value: _selectedRecipientIds.contains(peer.id),
                            onChanged: _sendingNow
                                ? null
                                : (selected) {
                                    setState(() {
                                      if (selected == true) {
                                        _selectedRecipientIds.add(peer.id);
                                      } else {
                                        _selectedRecipientIds.remove(peer.id);
                                      }
                                    });
                                  },
                          ),
                          FilledButton.icon(
                            onPressed: _sendingNow
                                ? null
                                : () => _sendToPeer(peer),
                            icon: const Icon(Icons.send_rounded, size: 15),
                            label: Text(
                              s.t('إرسال ⚡', 'Send ⚡'),
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      )
                    : Icon(Icons.check_circle_rounded, color: theme.success),
              ),
          ],
          if (isSend && _selectedRecipientIds.length >= 2) ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: _sendingNow ? null : _sendToSelectedPeers,
                icon: const Icon(Icons.groups_rounded),
                label: Text(
                  s.t(
                    'إرسال إلى ${_selectedRecipientIds.length} أجهزة معاً',
                    'Send to ${_selectedRecipientIds.length} devices together',
                  ),
                ),
              ),
            ),
          ],
          if (isSend) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ipController,
                    keyboardType: TextInputType.url,
                    decoration: InputDecoration(
                      hintText: s.t(
                        'أو اكتب IP المستقبل (مثال: 192.168.43.1)',
                        'Or type Receiver IP (e.g. 192.168.43.1)',
                      ),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonal(
                  onPressed: _sendingNow ? null : _connectManualIp,
                  child: Text(s.t('اقتران', 'Pair')),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ActivationChip extends StatelessWidget {
  const _ActivationChip({
    required this.theme,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final TurboThemeSpec theme;
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color color = active ? theme.success : const Color(0xFFFFB020);
    return Material(
      color: color.withValues(alpha: active ? 0.16 : 0.10),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: color.withValues(alpha: active ? 0.8 : 0.45)),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(width: 5),
              Icon(
                active ? Icons.check_circle_rounded : Icons.touch_app_rounded,
                size: 14,
                color: color,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SpeedModeTile extends StatelessWidget {
  const _SpeedModeTile({
    required this.theme,
    required this.selected,
    required this.emoji,
    required this.title,
    required this.subtitle,
    required this.accent,
    required this.onTap,
  });

  final TurboThemeSpec theme;
  final bool selected;
  final String emoji;
  final String title;
  final String subtitle;
  final Color accent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected ? accent.withValues(alpha: 0.16) : theme.surfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: selected ? accent : theme.border,
          width: selected ? 1.8 : 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          child: Row(
            children: [
              Text(emoji, style: const TextStyle(fontSize: 22)),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 12.5,
                        color: selected ? accent : theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                selected
                    ? Icons.radio_button_checked_rounded
                    : Icons.radio_button_off_rounded,
                color: selected ? accent : theme.textSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
