import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../state/app_controller.dart';
import '../widgets/qr_matrix.dart';
import '../widgets/radar_speedometer.dart';

class HomeTransferScreen extends StatelessWidget {
  const HomeTransferScreen({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;
    final peer = controller.selectedPeer;
    final tuner = controller.liveTuner;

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

        // Predictive Zero-Tap AI Drop Card
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: [
                theme.primary.withValues(alpha: 0.18),
                theme.secondary.withValues(alpha: 0.12),
              ],
            ),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: theme.primary.withValues(alpha: 0.35)),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: theme.primary.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(Icons.bolt_rounded, color: theme.primary, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t(
                        '🔮 التنبؤ الذكي (Zero-Tap Drop)',
                        '🔮 Predictive Zero-Tap Drop',
                      ),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        color: theme.primary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      s.t(
                        '${peer?.name ?? "PC"} متصل على 5GHz — إرسال 18 صورة جديدة التقطتها اليوم في 1.1 ثانية؟',
                        '${peer?.name ?? "PC"} ready on 5GHz — send 18 new photos from today in ~1.1s?',
                      ),
                      style: TextStyle(fontSize: 12, color: theme.textPrimary),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => controller.launchTransfer(
                  fileName: 'Today_18_Photos_EXIF.tbundle',
                  totalBytes: 145 * 1024 * 1024,
                  category: 'AI Zero-Tap Bundle',
                  microBundleCount: 18,
                ),
                style: FilledButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
                child: Text(
                  s.t('إرسال ⚡', 'Send ⚡'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Speed Profile Selector (Hyper-Turbo / Standard / Eco)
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
              subtitle: '16x • 5GHz',
              theme: theme,
              highlight: true,
              onTap: () => controller.setSpeedProfile(SpeedProfile.hyperTurbo),
            ),
            const SizedBox(width: 8),
            _SpeedChip(
              selected: controller.speedProfile == SpeedProfile.turboStandard,
              title: s.speedTurboTitle,
              subtitle: '8x',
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

        // Live Hyper-Turbo Speedometer
        HyperTurboSpeedometer(
          theme: theme,
          speedMBps: controller.currentSpeedMBps,
          peakPredictedMBps: tuner.predictedSpeedMBps,
          activeStreams: controller.activeStreamCount,
          maxStreams: controller.speedProfile.maxStreams,
          history: controller.speedHistory,
          bandLabel: peer?.linkBand ?? '5GHz Wi-Fi 6 Direct',
          isAr: s.isAr,
        ),
        const SizedBox(height: 14),

        // Compatibility Modes (Native / Universal Web QR / LocalSend / PC-USB)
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
                  _showWebDropQrModal(context);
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

        // Animated 5GHz Radar Card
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
                      onPressed: () => controller.toggleTrustedPeer(peer.id),
                      icon: Icon(
                        peer.isTrusted
                            ? Icons.verified_user_rounded
                            : Icons.add_moderator_outlined,
                        size: 16,
                        color: peer.isTrusted
                            ? theme.success
                            : theme.textSecondary,
                      ),
                      label: Text(
                        peer.isTrusted
                            ? s.t('دائرة ثقة', 'Trusted')
                            : s.t('إضافة للثقة', 'Trust'),
                        style: TextStyle(
                          fontSize: 11,
                          color: peer.isTrusted
                              ? theme.success
                              : theme.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Quick Send Actions + Bluetooth APK Invite + QR Web Drop
        _SectionHeader(
          title: s.t('إرسال سريع ومشاركة التطبيق', 'Quick Send & App Invite'),
          theme: theme,
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _ActionTile(
              icon: Icons.movie_creation_rounded,
              label: s.t('فيديو 4K (بث مباشر)', '4K Video (Stream)'),
              color: theme.primary,
              theme: theme,
              onTap: () => controller.launchTransfer(
                fileName: 'Holiday_4K_HDR_60fps.mp4',
                totalBytes: 1820 * 1024 * 1024,
                category: 'Video 4K',
                isStreamable: true,
              ),
            ),
            _ActionTile(
              icon: Icons.photo_library_rounded,
              label: s.t('الاستوديو (EXIF محفوظ)', 'Studio (EXIF Safe)'),
              color: theme.secondary,
              theme: theme,
              onTap: () => controller.launchTransfer(
                fileName: 'Camera_Roll_320_Photos.tbundle',
                totalBytes: 940 * 1024 * 1024,
                category: 'Micro-Bundle (320 Photos)',
                microBundleCount: 320,
              ),
            ),
            _ActionTile(
              icon: Icons.android_rounded,
              label: s.t('تطبيقات + OBB', 'Apps + OBB'),
              color: theme.success,
              theme: theme,
              onTap: () => controller.launchTransfer(
                fileName: 'PUBG_Mobile_SplitAPKs_OBB.xapk',
                totalBytes: 1840 * 1024 * 1024,
                category: 'Split APK + OBB',
                isStreamable: false,
              ),
            ),
            _ActionTile(
              icon: Icons.groups_rounded,
              label: s.t('إرسال جماعي', 'Group Share'),
              color: theme.accent,
              theme: theme,
              onTap: () => controller.launchTransfer(
                fileName: 'Project_Presentation_Pack.zip',
                totalBytes: 420 * 1024 * 1024,
                category: 'Group Share',
                isGroupShare: true,
              ),
            ),
            _ActionTile(
              icon: Icons.bluetooth_audio_rounded,
              label: s.t('إرسال البرنامج بالبلوتوث', 'Send App via BT'),
              color: const Color(0xFF38BDF8),
              theme: theme,
              onTap: () async {
                await controller.inviteViaBluetooth();
                if (context.mounted) _showWebDropQrModal(context);
              },
            ),
            _ActionTile(
              icon: Icons.qr_code_scanner_rounded,
              label: s.t('Web Drop QR (لأي جهاز)', 'Web Drop QR'),
              color: theme.primary,
              theme: theme,
              onTap: () => _showWebDropQrModal(context),
            ),
          ],
        ),
        const SizedBox(height: 14),

        // Custom Destination Folder Selector (Internal / SD Card)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: theme.border),
          ),
          child: Row(
            children: [
              Icon(Icons.folder_open_rounded, color: theme.primary),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t(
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
                      controller.destinationFolder,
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
                onPressed: () => _showFolderPickerSheet(context),
                child: Text(
                  s.t('تغيير', 'Change'),
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),

        // Active & Recent Transfers with Smart Resume + Stream-While-Transfer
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
    );
  }

  void _showFolderPickerSheet(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: theme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) => Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              s.t('اختر مجلد الحفظ المباشر', 'Choose Direct Save Folder'),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: 12),
            for (final preset in controller.folderPresets)
              ListTile(
                leading: Icon(
                  preset.contains('SDCard')
                      ? Icons.sd_storage_rounded
                      : Icons.folder_rounded,
                  color: theme.primary,
                ),
                title: Text(
                  preset,
                  style: TextStyle(fontSize: 13, color: theme.textPrimary),
                ),
                trailing: controller.destinationFolder == preset
                    ? Icon(Icons.check_circle, color: theme.success)
                    : null,
                onTap: () {
                  controller.chooseDestinationFolder(preset);
                  Navigator.pop(ctx);
                },
              ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () async {
                  await controller.chooseDestinationFolder(null);
                  if (ctx.mounted) Navigator.pop(ctx);
                },
                icon: const Icon(Icons.create_new_folder_rounded),
                label: Text(
                  s.t(
                    'استعراض مجلدات النظام (داخلي / SD)',
                    'Browse System Folders (Internal / SD)',
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showWebDropQrModal(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;
    final web = controller.webDropStatus;

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: theme.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        title: Row(
          children: [
            Icon(Icons.qr_code_2_rounded, color: theme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                s.t('Web Drop & مشاركة التطبيق', 'Web Drop & App Invite'),
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: theme.textPrimary,
                ),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            QrMatrixView(data: web.url, size: 170),
            const SizedBox(height: 12),
            SelectableText(
              web.url,
              style: TextStyle(
                fontWeight: FontWeight.w700,
                color: theme.primary,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              s.t(
                'امسح الرمز من أي آيفون أو أندرويد أو كمبيوتر لإرسال واستقبال الملفات فوراً من المتصفح بدون تثبيت تطبيق — أو لتحميل TurboDrop APK في ثانيتين!',
                'Scan from any iPhone, Android, or PC to transfer via browser with zero install — or download TurboDrop APK in 2 seconds!',
              ),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: theme.textSecondary),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('إغلاق', 'Close')),
          ),
        ],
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
          s.t('🎬 المشاهدة أثناء النقل (Stream-While-Transfer)', '🎬 Stream-While-Transfer'),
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
            const SizedBox(height: 10),
            Text(
              s.t(
                'البث الفوري يقرأ الشرائح المستلمة من محرك Hyper-Turbo مباشرة قبل اكتمال التحميل 100%.',
                'Instant streaming plays received Hyper-Turbo chunks directly before transfer reaches 100%.',
              ),
              style: TextStyle(fontSize: 12, color: theme.textSecondary),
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

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.icon,
    required this.label,
    required this.color,
    required this.theme,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final dynamic theme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        width: 158,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.surface,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: theme.border),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, color: color, size: 18),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: theme.textPrimary,
                ),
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

  @override
  Widget build(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;
    final isActive = tx.status == TransferStatus.transferring;
    final isPaused = tx.status == TransferStatus.paused;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: isActive ? theme.primary : theme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                tx.isVaulted
                    ? Icons.lock_rounded
                    : tx.isOutgoing
                    ? Icons.upload_rounded
                    : Icons.download_rounded,
                color: tx.isVaulted ? theme.accent : theme.primary,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      tx.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w700,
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
              if (tx.isStreamable)
                IconButton(
                  tooltip: s.t('مشاهدة أثناء النقل', 'Stream While Transfer'),
                  onPressed: onPreviewStream,
                  icon: Icon(Icons.play_circle_outline, color: theme.primary),
                ),
              if (isActive || isPaused)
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
                tx.status == TransferStatus.completed
                    ? theme.success
                    : theme.primary,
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
                  style: TextStyle(fontSize: 11, color: theme.textSecondary),
                ),
              ),
              Text(
                tx.status == TransferStatus.completed
                    ? '✅ ${tx.speedMBps.toStringAsFixed(1)} MB/s'
                    : isPaused
                    ? '⏸ ${s.t("جاهز للاستكمال", "Resume Ready")}'
                    : '⚡ ${tx.speedMBps.toStringAsFixed(1)} MB/s • ${tx.activeStreams}x',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: tx.status == TransferStatus.completed
                      ? theme.success
                      : theme.primary,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
