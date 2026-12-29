import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../engine/transfer_policy.dart';
import '../platform/native_bridge.dart';
import '../state/app_controller.dart';
import '../widgets/app_icon_image.dart';
import '../widgets/file_actions_sheet.dart';
import '../widgets/qr_matrix.dart';
import '../widgets/radar_speedometer.dart';
import 'file_browser_screen.dart';
import 'iphone_bridge_screen.dart';
import 'transfer_radar_screen.dart';
import 'installed_apps_share_screen.dart';

class HomeTransferScreen extends StatelessWidget {
  const HomeTransferScreen({super.key, required this.controller});

  final AppController controller;

  Future<void> _openPicker(
    BuildContext context, {
    required FileBrowserMode mode,
    int initialTab = 0,
  }) async {
    await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => DeviceFileBrowserScreen(
          controller: controller,
          mode: mode,
          initialTabIndex: initialTab,
        ),
      ),
    );
  }

  Future<void> _openReceiveRadar(BuildContext context) async {
    await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => TransferRadarScreen(
          controller: controller,
          mode: TransferRadarMode.receive,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;
    final peer = controller.selectedPeer;
    final tuner = controller.liveTuner;
    final storage = controller.storageOverview;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        if (controller.bannerMessage != null) ...[
          Container(
            padding: const EdgeInsets.all(12),
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: theme.primary.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: theme.primary.withValues(alpha: 0.45)),
            ),
            child: Row(
              children: [
                Icon(Icons.auto_awesome, color: theme.primary, size: 18),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    controller.bannerMessage!,
                    style: TextStyle(fontSize: 12, color: theme.textPrimary),
                  ),
                ),
                IconButton(
                  icon: Icon(Icons.close, size: 16, color: theme.textSecondary),
                  onPressed: controller.clearBanner,
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ),
        ],

        // 1. HERO SEND & RECEIVE BAR (Primary Purpose First!)
        Row(
          children: [
            Expanded(
              child: GestureDetector(
                onTap: () => _openPicker(
                  context,
                  mode: FileBrowserMode.sendFiles,
                  initialTab: 0,
                ),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 20,
                  ),
                  decoration: BoxDecoration(
                    gradient: theme.heroGradient,
                    borderRadius: BorderRadius.circular(22),
                    boxShadow: [
                      BoxShadow(
                        color: theme.primary.withValues(alpha: 0.32),
                        blurRadius: 18,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Column(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.2),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.north_east_rounded,
                          color: Colors.white,
                          size: 28,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        s.t('إرسال 🚀', 'Send 🚀'),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        s.t('اختر ملفاتك وابحث بالرادار', 'Pick Files & Open Radar'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: GestureDetector(
                onTap: () => _openReceiveRadar(context),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 20,
                  ),
                  decoration: BoxDecoration(
                    color: theme.surface,
                    borderRadius: BorderRadius.circular(22),
                    border: Border.all(
                      color: theme.primary.withValues(alpha: 0.55),
                      width: 1.6,
                    ),
                  ),
                  child: Column(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: theme.success.withValues(alpha: 0.16),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.south_west_rounded,
                          color: theme.success,
                          size: 28,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        s.t('استقبال 📥', 'Receive 📥'),
                        style: TextStyle(
                          color: theme.textPrimary,
                          fontSize: 18,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        controller.receiveDirectToVault
                            ? s.t('🔒 مباشر على الخزنة الآمنة', '🔒 Direct to Vault')
                            : s.t('اختيار مجلد الحفظ أو الخزنة', 'Pick Folder or Vault'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: controller.receiveDirectToVault
                              ? theme.accent
                              : theme.textSecondary,
                          fontSize: 11,
                          fontWeight: controller.receiveDirectToVault
                              ? FontWeight.w700
                              : FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),

        // 1B. DEDICATED ANDROID <-> IPHONE DIRECT BRIDGE BUTTON (Zero App Store Install!)
        Material(
          color: theme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: theme.accent.withValues(alpha: 0.55)),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () {
              Navigator.of(context).push<Object?>(
                MaterialPageRoute<Object?>(
                  builder: (_) => IphoneBridgeScreen(controller: controller),
                ),
              );
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                children: [
                  CircleAvatar(
                    radius: 19,
                    backgroundColor: theme.accent.withValues(alpha: 0.16),
                    child: Icon(
                      Icons.phone_iphone_rounded,
                      color: theme.accent,
                      size: 21,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          s.t(
                            '🍎 إرسال واستقبال مع أجهزة الآيفون (iPhone ↔ Android)',
                            '🍎 Send & Receive with iPhone (iPhone ↔ Android)',
                          ),
                          style: TextStyle(
                            fontWeight: FontWeight.w900,
                            fontSize: 13,
                            color: theme.textPrimary,
                          ),
                        ),
                        Text(
                          s.t(
                            'بدون إنترنت وبدون تثبيت برنامج على الآيفون (عبر كاميرا الآيفون و Safari)',
                            'Zero internet & zero App Store install via iPhone Camera + Safari',
                          ),
                          style: TextStyle(
                            fontSize: 11,
                            color: theme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.chevron_right_rounded, color: theme.accent),
                ],
              ),
            ),
          ),
        ),
        if (controller.capabilities.osName.startsWith('Android')) ...[
          const SizedBox(height: 10),
          Material(
            color: theme.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(color: theme.primary.withValues(alpha: 0.45)),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () {
                Navigator.of(context).push<Object?>(
                  MaterialPageRoute<Object?>(
                    builder: (_) => InstalledAppsShareScreen(controller: controller),
                  ),
                );
              },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    CircleAvatar(
                      radius: 19,
                      backgroundColor: theme.primary.withValues(alpha: 0.14),
                      child: Icon(Icons.apps_rounded, color: theme.primary, size: 21),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            s.t('إرسال التطبيقات المثبتة 📦', 'Send installed apps 📦'),
                            style: TextStyle(
                              fontWeight: FontWeight.w900,
                              fontSize: 13,
                              color: theme.textPrimary,
                            ),
                          ),
                          Text(
                            s.t(
                              'APK الأساسي وملفات Split وبيانات OBB مع فحص التوقيع',
                              'Base APK, split APKs and OBB with signature verification',
                            ),
                            style: TextStyle(fontSize: 11, color: theme.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.chevron_right_rounded, color: theme.primary),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
        ],

        // 2. MODERN AI PHONE FILE HUB (Zero Ads! Real Device Categories + Internal Storage)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: theme.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.widgets_rounded, color: theme.primary, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.t(
                        'ملفات جهازك الذكية (بدون إعلانات)',
                        'Smart Phone File Hub (Zero Ads)',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 14,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () => _openPicker(
                      context,
                      mode: FileBrowserMode.sendFiles,
                      initialTab: 5,
                    ),
                    icon: const Icon(Icons.folder_open_rounded, size: 16),
                    label: Text(
                      s.t('كل الملفات', 'Explore'),
                      style: const TextStyle(fontSize: 11),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              GridView.count(
                crossAxisCount: 4,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: 10,
                crossAxisSpacing: 8,
                childAspectRatio: 0.86,
                children: [
                  _CategoryTile(
                    icon: Icons.photo_library_rounded,
                    color: const Color(0xFF10B981),
                    label: s.t('صور', 'Photos'),
                    count: storage.photosCount > 0 ? '${storage.photosCount}' : '',
                    theme: theme,
                    onTap: () => _openPicker(
                      context,
                      mode: FileBrowserMode.sendFiles,
                      initialTab: 0,
                    ),
                  ),
                  _CategoryTile(
                    icon: Icons.movie_creation_rounded,
                    color: const Color(0xFF8B5CF6),
                    label: s.t('فيديو', 'Videos'),
                    count: storage.videosCount > 0 ? '${storage.videosCount}' : '',
                    theme: theme,
                    onTap: () => _openPicker(
                      context,
                      mode: FileBrowserMode.sendFiles,
                      initialTab: 1,
                    ),
                  ),
                  _CategoryTile(
                    icon: Icons.android_rounded,
                    color: const Color(0xFF38BDF8),
                    label: s.t('تطبيقات', 'Apps+OBB'),
                    count: storage.appsCount > 0 ? '${storage.appsCount}' : '',
                    theme: theme,
                    onTap: () => _openPicker(
                      context,
                      mode: FileBrowserMode.sendFiles,
                      initialTab: 2,
                    ),
                  ),
                  _CategoryTile(
                    icon: Icons.music_note_rounded,
                    color: const Color(0xFFF43F5E),
                    label: s.t('صوتيات', 'Audio'),
                    count: storage.audioCount > 0 ? '${storage.audioCount}' : '',
                    theme: theme,
                    onTap: () => _openPicker(
                      context,
                      mode: FileBrowserMode.sendFiles,
                      initialTab: 3,
                    ),
                  ),
                  _CategoryTile(
                    icon: Icons.description_rounded,
                    color: const Color(0xFFF59E0B),
                    label: s.t('مستندات', 'Docs'),
                    count: storage.docsCount > 0 ? '${storage.docsCount}' : '',
                    theme: theme,
                    onTap: () => _openPicker(
                      context,
                      mode: FileBrowserMode.sendFiles,
                      initialTab: 4,
                    ),
                  ),
                  _CategoryTile(
                    icon: Icons.sd_storage_rounded,
                    color: theme.primary,
                    label: s.t('الذاكرة', 'Storage'),
                    count: s.t('مجلدات', 'Folders'),
                    theme: theme,
                    onTap: () => _openPicker(
                      context,
                      mode: FileBrowserMode.sendFiles,
                      initialTab: 5,
                    ),
                  ),
                  _CategoryTile(
                    icon: Icons.lock_rounded,
                    color: theme.accent,
                    label: s.t('حفظ للخزنة', 'To Vault'),
                    count: '${controller.realVaultEntries.length}',
                    theme: theme,
                    onTap: () => _openPicker(
                      context,
                      mode: FileBrowserMode.importToVault,
                      initialTab: 0,
                    ),
                  ),
                  _CategoryTile(
                    icon: Icons.bluetooth_audio_rounded,
                    color: const Color(0xFF0EA5E9),
                    label: s.t('بلوتوث APK', 'BT Invite'),
                    count: 'Share',
                    theme: theme,
                    onTap: () async {
                      await controller.inviteViaBluetooth();
                      if (context.mounted) _showSmartReceiveSheet(context);
                    },
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // Real Internal Storage Bar
              InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () => _openPicker(
                  context,
                  mode: FileBrowserMode.sendFiles,
                  initialTab: 5,
                ),
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: theme.surfaceElevated,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.smartphone_rounded,
                            color: theme.primary,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              s.t('وحدة التخزين الداخلية', 'Internal Storage'),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: theme.textPrimary,
                              ),
                            ),
                          ),
                          Text(
                            '${formatBytes(storage.usedBytes)} / ${formatBytes(storage.totalBytes)}',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: theme.primary,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(99),
                        child: LinearProgressIndicator(
                          value: storage.usedRatio,
                          minHeight: 6,
                          color: theme.primary,
                          backgroundColor: theme.background,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // 3. Speed Profile Selector (Hyper-Turbo / Standard / Eco)
        _SectionHeader(
          title: s.t('وضع سرعة النقل', 'Transfer Speed Profile'),
          trailing: Text(
            '0 MB ${s.t("استهلاك باقة", "Mobile Data")}',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: theme.success,
            ),
          ),
          theme: theme,
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            _SpeedChip(
              selected: controller.speedProfile == SpeedProfile.hyperTurbo,
              title: s.speedHyperTitle,
              subtitle: '20x',
              theme: theme,
              highlight: true,
              onTap: () => controller.setSpeedProfile(SpeedProfile.hyperTurbo),
            ),
            const SizedBox(width: 8),
            _SpeedChip(
              selected: controller.speedProfile == SpeedProfile.turboStandard,
              title: s.speedTurboTitle,
              subtitle: '16x',
              theme: theme,
              onTap: () =>
                  controller.setSpeedProfile(SpeedProfile.turboStandard),
            ),
            const SizedBox(width: 8),
            _SpeedChip(
              selected: controller.speedProfile == SpeedProfile.ecoBackground,
              title: s.speedEcoTitle,
              subtitle: '2x Eco',
              theme: theme,
              onTap: () =>
                  controller.setSpeedProfile(SpeedProfile.ecoBackground),
            ),
          ],
        ),
        const SizedBox(height: 12),

        // User-controlled network fairness and application-level lanes.
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.surfaceElevated,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: theme.border),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.t('أولوية النقل والإنترنت', 'Transfer & Internet Priority'),
                style: TextStyle(
                  color: theme.textPrimary,
                  fontWeight: FontWeight.w900,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                s.t(
                  'اختار مين له الأولوية وقت النقل. وضع الإنترنت يقلل ضغط النقل، لكنه لا يضمن انعدام التأثير على نفس شبكة Wi-Fi.',
                  'Choose what gets priority during transfer. Internet-first reduces transfer pressure but cannot guarantee zero impact on shared Wi-Fi.',
                ),
                style: TextStyle(color: theme.textSecondary, fontSize: 10.5),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final priority in TransferPriority.values)
                    ChoiceChip(
                      label: Text(s.t(
                        priority == TransferPriority.transferFirst
                            ? 'أولوية النقل'
                            : priority == TransferPriority.internetFirst
                                ? 'أولوية الإنترنت'
                                : 'متوازن',
                        priority == TransferPriority.transferFirst
                            ? 'Transfer first'
                            : priority == TransferPriority.internetFirst
                                ? 'Internet first'
                                : 'Balanced',
                      )),
                      selected: controller.transferPriority == priority,
                      onSelected: (_) => controller.setTransferPriority(priority),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                s.t('عدد مسارات النقل', 'Transfer lanes'),
                style: TextStyle(
                  color: theme.textPrimary,
                  fontWeight: FontWeight.w800,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final selection in TransferLaneSelection.values)
                    ChoiceChip(
                      label: Text(
                        selection == TransferLaneSelection.automatic
                            ? s.t('تلقائي', 'Auto')
                            : '${selection.requestedLanes}',
                      ),
                      selected: controller.laneSelection == selection,
                      onSelected: (_) => controller.setLaneSelection(selection),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                s.t(
                  'المسارات التطبيقية الفعلية: ${controller.transferPolicy.applicationLanes} طلب نقل متزامن (ليست قنوات راديو Wi-Fi مستقلة) • حسب قدرة الجهازين والأولوية',
                  'Effective application lanes: ${controller.transferPolicy.applicationLanes} concurrent transfer requests (not independent Wi-Fi radio channels) • limited by both devices and priority',
                ),
                style: TextStyle(
                  color: theme.primary,
                  fontWeight: FontWeight.w900,
                  fontSize: 11,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 4. Live Hyper-Turbo Speedometer
        HyperTurboSpeedometer(
          theme: theme,
          speedMBps: controller.currentSpeedMBps,
          peakPredictedMBps: tuner.predictedSpeedMBps,
          activeStreams: controller.activeStreamCount,
          maxStreams: controller.transferPolicy.applicationLanes,
          history: controller.speedHistory,
          bandLabel: peer?.linkBand ?? 'Local Wi-Fi',
          isAr: s.isAr,
        ),
        const SizedBox(height: 14),

        // 5. Compatibility Modes
        _SectionHeader(
          title: s.t(
            'وضع التوافق مع الأجهزة والبرامج الأخرى',
            'Cross-Device & Protocol Compatibility',
          ),
          theme: theme,
        ),
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              _CompatPill(
                label: s.compatNative,
                icon: Icons.bolt_rounded,
                selected: controller.compatMode == CompatMode.turboDropNative,
                theme: theme,
                onTap: () =>
                    controller.setCompatMode(CompatMode.turboDropNative),
              ),
              const SizedBox(width: 8),
              _CompatPill(
                label: s.compatWeb,
                icon: Icons.qr_code_2_rounded,
                selected:
                    controller.compatMode == CompatMode.universalWebBridge,
                theme: theme,
                onTap: () {
                  controller.setCompatMode(CompatMode.universalWebBridge);
                  _showSmartReceiveSheet(context);
                },
              ),
              const SizedBox(width: 8),
              _CompatPill(
                label: s.compatLocalSend,
                icon: Icons.radar_rounded,
                selected:
                    controller.compatMode == CompatMode.localSendProtocol,
                theme: theme,
                onTap: () =>
                    controller.setCompatMode(CompatMode.localSendProtocol),
              ),
              const SizedBox(width: 8),
              _CompatPill(
                label: s.compatPcUsb,
                icon: Icons.usb_rounded,
                selected: controller.compatMode == CompatMode.pcUsbBridge,
                theme: theme,
                onTap: () => controller.setCompatMode(CompatMode.pcUsbBridge),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // 6. Animated 5GHz Radar Card
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: theme.border),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  Icon(Icons.sensors_rounded, color: theme.primary, size: 18),
                  const SizedBox(width: 8),
                  Text(
                    s.t(
                      'رادار الأجهزة القريبة (${controller.peers.length})',
                      'Nearby Devices Radar (${controller.peers.length})',
                    ),
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: theme.textPrimary,
                    ),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: controller.scanRadar,
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: Text(s.t('مسح', 'Scan')),
                  ),
                ],
              ),
              TurboRadarWidget(
                theme: theme,
                peers: controller.peers,
                selectedPeerId: peer?.id,
                onSelectPeer: controller.selectPeer,
                isHyperTurbo:
                    controller.speedProfile == SpeedProfile.hyperTurbo,
              ),
              if (peer != null) ...[
                const Divider(),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            peer.name,
                            style: TextStyle(
                              fontWeight: FontWeight.w700,
                              color: theme.textPrimary,
                            ),
                          ),
                          Text(
                            '${peer.protocolLabel} • ${peer.ip}',
                            style: TextStyle(
                              fontSize: 11,
                              color: theme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    TextButton.icon(
                      // A visual trust toggle is not cryptographic identity.
                      // Keep it unavailable until persistent verification and
                      // revocation are implemented end-to-end.
                      onPressed: null,
                      icon: const Icon(Icons.lock_outline_rounded, size: 16),
                      label: Text(
                        s.t('الثقة الآمنة غير متاحة بعد', 'Secure trust unavailable'),
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        // 7. Direct Save Folder Quick Card
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: theme.border),
          ),
          child: Row(
            children: [
              Icon(
                controller.receiveDirectToVault
                    ? Icons.lock_rounded
                    : Icons.folder_open_rounded,
                color: controller.receiveDirectToVault
                    ? theme.accent
                    : theme.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      controller.receiveDirectToVault
                          ? s.t(
                              'الاستقبال مفعّل مباشرة على الخزنة الآمنة 🔒',
                              'Receiving directly into Stealth Vault 🔒',
                            )
                          : s.t(
                              'مجلد الحفظ المباشر (الذاكرة الداخلية / الكارت)',
                              'Direct Save Folder (Internal / SD Card)',
                            ),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: theme.textPrimary,
                      ),
                    ),
                    Text(
                      controller.receiveDirectToVault
                          ? s.t(
                              'الملفات المستلمة تُشفّر فوراً ولا تظهر في المعرض',
                              'Incoming files encrypt instantly & stay hidden from Gallery',
                            )
                          : controller.destinationFolder,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              OutlinedButton(
                onPressed: () => _openPicker(
                  context,
                  mode: FileBrowserMode.pickDestinationFolder,
                ),
                child: Text(
                  s.t('مدير الملفات', 'Browse'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),

        // 8. Active & Recent Transfers
        if (controller.transfers.isNotEmpty) ...[
          _SectionHeader(
            title: s.t(
              'عمليات النقل النشطة والسجل (${controller.transfers.length})',
              'Active & Recent Transfers (${controller.transfers.length})',
            ),
            theme: theme,
          ),
          const SizedBox(height: 8),
          for (final tx in controller.transfers) ...[
            _TransferCard(
              tx: tx,
              controller: controller,
              onPreviewStream: () => _showStreamPreviewDialog(context, tx),
            ),
            const SizedBox(height: 10),
          ],
        ],
      ],
    );
  }

  /// Smart Receive Sheet with:
  /// 1. Built-in Destination Folder Selector (opens real Device File Manager!)
  /// 2. Direct Receive-to-Vault switch (Vault-to-Vault encrypted drop!)
  /// 3. Live Web Drop / TurboDrop QR Code & LAN URL!
  void _showSmartReceiveSheet(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: controller.themeSpec.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
      ),
      builder: (ctx) => AnimatedBuilder(
        animation: controller,
        builder: (context, _) {
          final s = controller.s;
          final theme = controller.themeSpec;
          final web = controller.webDropStatus;

          return Padding(
            padding: const EdgeInsets.fromLTRB(20, 18, 20, 26),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 42,
                    height: 4,
                    decoration: BoxDecoration(
                      color: theme.border,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Icon(Icons.south_west_rounded, color: theme.success),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          s.t(
                            '📥 وضع الاستقبال الذكي (حدد مكان الحفظ)',
                            '📥 Smart Receive (Choose Save Destination)',
                          ),
                          style: TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w900,
                            color: theme.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // Built-in Destination Option 1: Direct to Encrypted Stealth Vault
                  Material(
                    color: controller.receiveDirectToVault
                        ? theme.accent.withValues(alpha: 0.16)
                        : theme.surfaceElevated,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                      side: BorderSide(
                        color: controller.receiveDirectToVault
                            ? theme.accent
                            : theme.border,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: SwitchListTile(
                      value: controller.receiveDirectToVault,
                      activeTrackColor: theme.accent,
                      onChanged: controller.setReceiveDirectToVault,
                      secondary: Icon(
                        Icons.enhanced_encryption_rounded,
                        color: theme.accent,
                      ),
                      title: Text(
                        s.t(
                          '🔒 الحفظ المباشر داخل الخزنة الآمنة (TurboVault)',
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
                          'الملفات المستلمة تُشفّر لحظياً ولا تظهر أبداً في المعرض (مثالي للنقل بين أجهزة TurboDrop).',
                          'Incoming files encrypt instantly and never appear in Gallery (ideal for TurboDrop-to-TurboDrop).',
                        ),
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.textSecondary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),

                  // Built-in Destination Option 2: Pick Custom Folder via Real File Manager
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.surfaceElevated,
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
                                s.t(
                                  '📁 مكان حفظ الملفات المستلمة:',
                                  '📁 Receive Destination Folder:',
                                ),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                  color: theme.textPrimary,
                                ),
                              ),
                              Text(
                                controller.destinationFolder,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: theme.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        FilledButton.tonal(
                          onPressed: () async {
                            await _openPicker(
                              context,
                              mode: FileBrowserMode.pickDestinationFolder,
                            );
                          },
                          child: Text(
                            s.t('فتح مدير الملفات', 'Pick Folder'),
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),

                  // Live QR Code & Web Drop Resilient Portal Link
                  QrMatrixView(data: web.url, size: 164),
                  const SizedBox(height: 10),
                  SelectableText(
                    web.url,
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      color: theme.primary,
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    s.t(
                      'جاهز للاستقبال بسرعة Hyper-Turbo! أي هاتف (أندرويد / آيفون / كمبيوتر) يمسح الـ QR أو يفتح الرابط أعلاه لإرسال أو استلام ملفاتك فوراً بدون إنترنت.',
                      'Ready for Hyper-Turbo Receive! Any phone or PC scans this QR or opens the URL above to transfer offline instantly.',
                    ),
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 11, color: theme.textSecondary),
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(s.t('إغلاق', 'Done')),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _showStreamPreviewDialog(BuildContext context, TransferItem tx) {
    final s = controller.s;
    final theme = controller.themeSpec;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: theme.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: Text(
          s.t(
            '🎬 المشاهدة أثناء النقل (Stream-While-Transfer)',
            '🎬 Stream-While-Transfer',
          ),
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w800,
            color: theme.textPrimary,
          ),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              height: 140,
              width: double.infinity,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(16),
                gradient: theme.heroGradient,
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(
                    Icons.play_circle_fill_rounded,
                    size: 52,
                    color: Colors.white,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tx.fileName,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                  Text(
                    '${(tx.progress * 100).toStringAsFixed(0)}% buffered • ${tx.speedMBps.toStringAsFixed(1)} MB/s',
                    style: const TextStyle(color: Colors.white70, fontSize: 11),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('تم', 'Done')),
          ),
        ],
      ),
    );
  }
}

class _CategoryTile extends StatelessWidget {
  const _CategoryTile({
    required this.icon,
    required this.color,
    required this.label,
    required this.count,
    required this.theme,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String label;
  final String count;
  final dynamic theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        decoration: BoxDecoration(
          color: theme.surfaceElevated,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: theme.border),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, color: color, size: 20),
            ),
            const SizedBox(height: 5),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w800,
                color: theme.textPrimary,
              ),
            ),
            if (count.isNotEmpty)
              Text(
                count,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 9, color: theme.textSecondary),
              ),
          ],
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.title,
    this.trailing,
    required this.theme,
  });

  final String title;
  final Widget? trailing;
  final dynamic theme;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w800,
            color: theme.textPrimary,
          ),
        ),
        const Spacer(),
        ?trailing,
      ],
    );
  }
}

class _SpeedChip extends StatelessWidget {
  const _SpeedChip({
    required this.selected,
    required this.title,
    required this.subtitle,
    required this.theme,
    required this.onTap,
    this.highlight = false,
  });

  final bool selected;
  final String title;
  final String subtitle;
  final dynamic theme;
  final VoidCallback onTap;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          decoration: BoxDecoration(
            gradient: selected && highlight ? theme.heroGradient : null,
            color: selected
                ? theme.primary.withValues(alpha: 0.2)
                : theme.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected ? theme.primary : theme.border,
              width: selected ? 1.6 : 1,
            ),
          ),
          child: Column(
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  color: selected && highlight
                      ? Colors.white
                      : theme.textPrimary,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 10,
                  color: selected && highlight
                      ? Colors.white70
                      : theme.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CompatPill extends StatelessWidget {
  const _CompatPill({
    required this.label,
    required this.icon,
    required this.selected,
    required this.theme,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final dynamic theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: selected
              ? theme.primary.withValues(alpha: 0.18)
              : theme.surface,
          borderRadius: BorderRadius.circular(99),
          border: Border.all(color: selected ? theme.primary : theme.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 15,
              color: selected ? theme.primary : theme.textSecondary,
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: selected ? theme.primary : theme.textPrimary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TransferCard extends StatelessWidget {
  const _TransferCard({
    required this.tx,
    required this.controller,
    required this.onPreviewStream,
  });

  final TransferItem tx;
  final AppController controller;
  final VoidCallback onPreviewStream;

  Future<void> _quickPrimaryAction(BuildContext context) async {
    final path = tx.resolvedFilePath;
    if (tx.isVaulted || path.isEmpty) {
      await showTransferredFileActionsSheet(
        context: context,
        controller: controller,
        tx: tx,
      );
      return;
    }
    if (tx.isVideo || tx.isAudio) {
      final ok = await NativePlatformBridge.playBuiltInMedia(
        filePath: path,
        title: tx.fileName,
        isAudio: tx.isAudio,
      );
      if (!ok && context.mounted) {
        await showTransferredFileActionsSheet(
          context: context,
          controller: controller,
          tx: tx,
        );
      }
      return;
    }
    if (tx.isApk) {
      final res = await NativePlatformBridge.installApk(path);
      if (res == 'permission_requested' && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              controller.s.t(
                '⚙️ أندرويد يطلب إذن «تثبيت تطبيقات غير معروفة» لـTurboDrop لهذا الـAPK فقط، وسيؤكد التثبيت بنفسه. فعّله من الإعدادات ثم اضغط تثبيت مجدداً — لا تعطّل Play Protect أو حماية الهاتف.',
                '⚙️ Android needs the per-app install permission for this APK only and confirms the install itself. Allow it in Settings, then tap Install again — do not turn off Play Protect or phone protection.',
              ),
            ),
          ),
        );
      } else if (res != 'launched' && context.mounted) {
        await showTransferredFileActionsSheet(
          context: context,
          controller: controller,
          tx: tx,
        );
      }
      return;
    }
    if (context.mounted) {
      await showTransferredFileActionsSheet(
        context: context,
        controller: controller,
        tx: tx,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;
    final isActive = tx.status == TransferStatus.transferring;
    final isPaused = tx.status == TransferStatus.paused;
    final isCompleted = tx.status == TransferStatus.completed;

    return Material(
      color: theme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: isActive
              ? theme.primary
              : isCompleted
              ? theme.success.withValues(alpha: 0.45)
              : theme.border,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => showTransferredFileActionsSheet(
          context: context,
          controller: controller,
          tx: tx,
        ),
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (tx.isApk &&
                      tx.resolvedFilePath.isNotEmpty &&
                      !tx.isVaulted)
                    AppIconImage(
                      apkPath: tx.resolvedFilePath,
                      size: 36,
                      fallbackColor: theme.primary,
                      backgroundColor:
                          theme.primary.withValues(alpha: 0.14),
                      borderRadius: 18,
                    )
                  else
                    CircleAvatar(
                      radius: 18,
                      backgroundColor:
                          (tx.isVaulted ? theme.accent : theme.primary)
                              .withValues(alpha: 0.14),
                      child: Icon(
                        tx.isVaulted
                            ? Icons.lock_rounded
                            : tx.isVideo
                            ? Icons.movie_rounded
                            : tx.isAudio
                            ? Icons.music_note_rounded
                            : tx.isApk
                            ? Icons.android_rounded
                            : tx.isImage
                            ? Icons.image_rounded
                            : tx.isOutgoing
                            ? Icons.upload_rounded
                            : Icons.download_rounded,
                        color: tx.isVaulted ? theme.accent : theme.primary,
                        size: 20,
                      ),
                    ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tx.fileName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            color: theme.textPrimary,
                            fontSize: 13,
                          ),
                        ),
                        Text(
                          '${tx.peerName} • ${formatBytes(tx.totalBytes)} • #${tx.checksumShort}',
                          style: TextStyle(
                            fontSize: 11,
                            color: theme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (isCompleted && !tx.isVaulted)
                    FilledButton.tonalIcon(
                      onPressed: () => _quickPrimaryAction(context),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        visualDensity: VisualDensity.compact,
                      ),
                      icon: Icon(
                        tx.isVideo || tx.isAudio
                            ? Icons.play_arrow_rounded
                            : tx.isApk
                            ? Icons.install_mobile_rounded
                            : Icons.open_in_new_rounded,
                        size: 16,
                      ),
                      label: Text(
                        tx.isVideo || tx.isAudio
                            ? s.t('تشغيل', 'Play')
                            : tx.isApk
                            ? s.t('تثبيت', 'Install')
                            : s.t('فتح', 'Open'),
                        style: const TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    )
                  else if (isActive || isPaused)
                    IconButton(
                      tooltip: isActive
                          ? s.t('إيقاف مؤقت', 'Pause')
                          : s.t('استكمال ذكي', 'Smart Resume'),
                      onPressed: () => controller.togglePauseTransfer(tx.id),
                      icon: Icon(
                        isActive
                            ? Icons.pause_circle_outline
                            : Icons.play_arrow_rounded,
                        color: theme.secondary,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: LinearProgressIndicator(
                  value: tx.progress,
                  minHeight: 6,
                  backgroundColor: theme.surfaceElevated,
                  valueColor: AlwaysStoppedAnimation(
                    isCompleted ? theme.success : theme.primary,
                  ),
                ),
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      tx.aiNote ?? tx.category,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.textSecondary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    isCompleted
                        ? '✅ ${tx.speedMBps.toStringAsFixed(1)} MB/s'
                        : isPaused
                        ? '⏸ ${s.t("جاهز للاستكمال", "Resume Ready")}'
                        : '⚡ ${tx.speedMBps.toStringAsFixed(1)} MB/s • ${tx.activeStreams}x',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: isCompleted ? theme.success : theme.primary,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
