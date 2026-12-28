import 'package:material_ui/material_ui.dart';

import '../core/qr_payload.dart';
import '../platform/native_bridge.dart';
import '../state/app_controller.dart';
import '../widgets/qr_matrix.dart';
import 'file_browser_screen.dart';
import 'transfer_session_screen.dart';

/// Dedicated Bidirectional Android ↔ iPhone Bridge Screen:
/// Works with ANY iPhone (zero App Store install required, 0 MB 4G data!) via
/// iPhone's native Camera app + Safari, AND with native iOS TurboDrop app!
/// 1) Step 1 QR: Standard ISO Wi-Fi QR (`WIFI:T:WPA;...`) -> iPhone joins Android's
///    offline LocalOnlyHotspot with 1 tap!
/// 2) Step 2 QR: Token-authenticated Safari Bridge URL (`http://<IP>:<PORT>/ios?token=...`)
///    -> iPhone sends Photos/4K Videos/Files to Android OR downloads Android's staged files!
class IphoneBridgeScreen extends StatefulWidget {
  const IphoneBridgeScreen({
    super.key,
    required this.controller,
    this.initialFilesToSend = const [],
  });

  final AppController controller;
  final List<DeviceFileEntry> initialFilesToSend;

  @override
  State<IphoneBridgeScreen> createState() => _IphoneBridgeScreenState();
}

class _IphoneBridgeScreenState extends State<IphoneBridgeScreen> {
  late List<DeviceFileEntry> _stagedFiles;
  late int _lastSessionCounter;
  bool _sessionOpen = false;
  bool _startingHotspot = false;

  @override
  void initState() {
    super.initState();
    _stagedFiles = List<DeviceFileEntry>.from(widget.initialFilesToSend);
    _lastSessionCounter = widget.controller.sessionOpenCounter;
    widget.controller.addListener(_onControllerChanged);

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final c = widget.controller;
      if (_stagedFiles.isNotEmpty) {
        await c.stageSelectedFilesForWebDrop(_stagedFiles);
      }
      setState(() => _startingHotspot = true);
      await c.ensureHotspotActiveIfOffline();
      await c.startReceiveRadar();
      if (mounted) setState(() => _startingHotspot = false);
    });
  }

  void _onControllerChanged() {
    if (!mounted || _sessionOpen) return;
    final c = widget.controller;
    if (c.sessionOpenCounter > _lastSessionCounter && c.activeSession != null) {
      _lastSessionCounter = c.sessionOpenCounter;
      _openSessionScreen();
    }
  }

  Future<void> _openSessionScreen() async {
    if (!mounted || _sessionOpen) return;
    _sessionOpen = true;
    await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => TransferSessionScreen(controller: widget.controller),
      ),
    );
    _sessionOpen = false;
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.stopReceiveRadar();
    super.dispose();
  }

  Future<void> _pickFilesForIphone() async {
    final picked = await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => DeviceFileBrowserScreen(
          controller: widget.controller,
          mode: FileBrowserMode.sendFiles,
          returnSelectedOnly: true,
        ),
      ),
    );
    if (!mounted) return;
    if (picked is List<DeviceFileEntry> && picked.isNotEmpty) {
      setState(() {
        _stagedFiles = picked;
      });
      await widget.controller.stageSelectedFilesForWebDrop(picked);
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
        final r = c.hardwareReadiness;
        final ip = c.effectiveLocalIp;
        final port = c.webDropStatus.port;
        final ticket = c.webDropStatus.pairingTicket;
        final safariUrl = TurboQrPayload.buildIphoneBridgeUrl(
          ip: ip,
          port: port,
          ticket: ticket,
        );
        final wifiQr = r.hotspotActive
            ? TurboQrPayload.buildWifiQr(
                ssid: r.hotspotSsid,
                password: r.hotspotPassword,
              )
            : '';

        return Scaffold(
          appBar: AppBar(
            title: Text(
              s.t('🍎 نقل مع الآيفون (iPhone ↔ Android)', '🍎 iPhone ↔ Android Transfer'),
              style: TextStyle(
                fontSize: 15.5,
                fontWeight: FontWeight.w900,
                color: theme.textPrimary,
              ),
            ),
            actions: [
              IconButton(
                tooltip: s.t('تحديث الشبكة', 'Refresh Network'),
                onPressed: c.refreshHardwareReadiness,
                icon: Icon(Icons.refresh_rounded, color: theme.primary),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
            children: [
              // Hero Banner
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  gradient: theme.heroGradient,
                  borderRadius: BorderRadius.circular(22),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t(
                        '🍎 الإرسال والاستقبال مع أي آيفون (بدون تثبيت وبدون نت!)',
                        '🍎 Send & Receive with Any iPhone (Zero Install, 0 MB Data!)',
                      ),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      s.t(
                        'يعمل مباشرة عبر كاميرا الآيفون العادية و Safari لنقل الصور والفيديوهات 4K والملفات في الاتجاهين بأقصى سرعة وبدون استهلاك باقة، وبمصادقة مؤمّنة برمز جلسة عشوائي.',
                        'Works natively with iPhone Camera + Safari for two-way Photos, 4K Videos & Files offline with per-session cryptographic token authentication.',
                      ),
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // Quick Controls: Pick Android Files to Send to iPhone + Receive Folder/Vault
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: theme.surface,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: theme.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(Icons.ios_share_rounded, color: theme.primary),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _stagedFiles.isEmpty
                                ? s.t(
                                    'ملفات الأندرويد الجاهزة للآيفون (0)',
                                    'Android Files Staged for iPhone (0)',
                                  )
                                : s.t(
                                    '✅ جاهز للآيفون: ${_stagedFiles.length} ملف مختار',
                                    '✅ Ready for iPhone: ${_stagedFiles.length} file(s)',
                                  ),
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 13,
                              color: theme.textPrimary,
                            ),
                          ),
                        ),
                        FilledButton.tonalIcon(
                          onPressed: _pickFilesForIphone,
                          icon: const Icon(Icons.add_rounded, size: 16),
                          label: Text(
                            s.t('اختيار ملفات', 'Pick Files'),
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                      ],
                    ),
                    const Divider(height: 18),
                    Material(
                      color: c.receiveDirectToVault
                          ? theme.accent.withValues(alpha: 0.14)
                          : Colors.transparent,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: SwitchListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 6,
                        ),
                        value: c.receiveDirectToVault,
                        activeTrackColor: theme.accent,
                        onChanged: c.setReceiveDirectToVault,
                        secondary: Icon(Icons.lock_rounded, color: theme.accent),
                        title: Text(
                          s.t(
                            'حفظ ملفات الآيفون في الخزنة المشفرة AES-256',
                            'Save iPhone Files Directly to AES-256 Vault',
                          ),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w800,
                            color: theme.textPrimary,
                          ),
                        ),
                        subtitle: Text(
                          c.receiveDirectToVault
                              ? s.t('🔒 تشفير فوري وإخفاء من المعرض', '🔒 Encrypted & hidden')
                              : '📁 ${c.destinationFolder}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: theme.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // STEP 1 CARD: Connect iPhone to Same Wi-Fi OR Offline Android Hotspot via Standard Wi-Fi QR
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: theme.surface,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: r.hotspotActive
                        ? theme.success.withValues(alpha: 0.7)
                        : theme.primary.withValues(alpha: 0.45),
                  ),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        CircleAvatar(
                          radius: 14,
                          backgroundColor: theme.primary,
                          child: const Text(
                            '1',
                            style: TextStyle(
                              color: Colors.black,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            s.t(
                              'ربط شبكة الآيفون (بمسح باركود الواي فاي)',
                              'Connect iPhone Network (Scan Wi-Fi QR)',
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
                    const SizedBox(height: 8),
                    if (_startingHotspot)
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: CircularProgressIndicator(color: theme.primary),
                      )
                    else if (r.hotspotActive && wifiQr.isNotEmpty) ...[
                      Text(
                        s.t(
                          'افتح كاميرا الآيفون العادية ووجّهها لهذا الباركود ثم اضغط «انضمام / Join»:',
                          'Point iPhone Camera at this QR and tap "Join Network":',
                        ),
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: theme.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 12),
                      QrMatrixView(data: wifiQr, size: 176),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: theme.success.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: SelectableText(
                          '📡 ${r.hotspotSsid}  •  🔑 ${r.hotspotPassword}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: theme.success,
                          ),
                        ),
                      ),
                    ] else ...[
                      Text(
                        r.wifiConnected
                            ? s.t(
                                '✅ جهازك متصل بشبكة واي فاي — وصّل الآيفون بنفس شبكة الواي فاي ثم انتقل للخطوة 2، أو شغّل هوتسبوت مستقل بالأسفل:',
                                '✅ Connected to Wi-Fi — connect iPhone to the same Wi-Fi & go to Step 2, or start a Direct Hotspot below:',
                              )
                            : s.t(
                                'اضغط بالأسفل لتشغيل هوتسبوت مباشر للآيفون بدون إنترنت:',
                                'Tap below to start a zero-data Direct Hotspot for iPhone:',
                              ),
                        style: TextStyle(
                          fontSize: 12,
                          color: theme.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 10),
                      FilledButton.tonalIcon(
                        onPressed: c.toggleLocalHotspot,
                        icon: const Icon(Icons.wifi_tethering_rounded),
                        label: Text(
                          s.t(
                            '📡 تشغيل هوتسبوت مباشر للآيفون',
                            '📡 Start Direct Hotspot for iPhone',
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),

              // STEP 2 CARD: Open Authenticated Safari iPhone Portal via Standard URL QR
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      theme.primary.withValues(alpha: 0.14),
                      theme.surface,
                    ],
                  ),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: theme.primary.withValues(alpha: 0.7),
                    width: 1.5,
                  ),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        CircleAvatar(
                          radius: 14,
                          backgroundColor: theme.success,
                          child: const Text(
                            '2',
                            style: TextStyle(
                              color: Colors.black,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            s.t(
                              'فتح بوابة النقل على الآيفون (Safari)',
                              'Open iPhone Transfer Portal (Safari)',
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
                    const SizedBox(height: 8),
                    Text(
                      s.t(
                        'وجّه كاميرا الآيفون لهذا الباركود واضغط على الرابط — سيفتح فوراً في Safari لإرسال صور وفيديوهات الآيفون أو استلام ملفات الأندرويد!',
                        'Scan with iPhone Camera and tap the Safari banner to send iPhone Photos/Videos or save Android files instantly!',
                      ),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: theme.textSecondary,
                      ),
                    ),
                    const SizedBox(height: 12),
                    QrMatrixView(data: safariUrl, size: 196),
                    const SizedBox(height: 10),
                    SelectableText(
                      'http://$ip:$port/ios',
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 13,
                        color: theme.primary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      s.t(
                        '🔒 الرابط مشمول برمز جلسة عشوائي مؤقت يمنع أي جهاز غريب من الدخول',
                        '🔒 Link includes a cryptographic session token blocking unauthorized devices',
                      ),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 10.5,
                        color: theme.success,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
