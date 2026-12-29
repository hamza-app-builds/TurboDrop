import 'package:material_ui/material_ui.dart';

import '../core/l10n.dart';
import '../core/models.dart';
import '../platform/native_bridge.dart';
import '../state/app_controller.dart';
import '../widgets/file_actions_sheet.dart';
import '../widgets/live_metrics_panel.dart';
import 'file_browser_screen.dart';

/// Dedicated SHAREit-style Live Transfer Screen (shown automatically on BOTH
/// Sender and Receiver immediately after QR scan / pairing!):
/// 1) Top Master Overall Progress Card:
///    - Total percentage, live speed (MB/s), transferred vs total bytes, file count,
///      and active Speed Mode badge (Hyper-Turbo / Standard / Eco).
/// 2) Full Live Transfer Queue Below:
///    - Lists EVERY file in the batch (videos, games/APKs, folders, photos, audio, docs)
///      with an individual live progress bar & percentage in front of each file.
///    - The moment each file finishes (100%), displays instant action buttons right on
///      the row: [▶ تشغيل] for Video/Audio, [📦 تثبيت] for APK/Games, [👁️ فتح] for files,
///      plus tapping the row opens the full Action Sheet (Open Folder, Share, Vault, External).
/// 3) Bottom Quick Actions: "إرسال المزيد لنفس الجهاز" + "تم".
class TransferSessionScreen extends StatelessWidget {
  const TransferSessionScreen({super.key, required this.controller});

  final AppController controller;

  Future<void> _quickRowAction(BuildContext context, TransferItem item) async {
    final path = item.resolvedFilePath;
    if (item.isVaulted || path.isEmpty) {
      await showTransferredFileActionsSheet(
        context: context,
        controller: controller,
        tx: item,
      );
      return;
    }
    if (item.isVideo || item.isAudio) {
      final ok = await NativePlatformBridge.playBuiltInMedia(
        filePath: path,
        title: item.fileName,
        isAudio: item.isAudio,
      );
      if (!ok && context.mounted) {
        await showTransferredFileActionsSheet(
          context: context,
          controller: controller,
          tx: item,
        );
      }
      return;
    }
    if (item.isApk) {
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
          tx: item,
        );
      }
      return;
    }
    if (context.mounted) {
      await showTransferredFileActionsSheet(
        context: context,
        controller: controller,
        tx: item,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        final s = controller.s;
        final theme = controller.themeSpec;
        final session = controller.activeSession;

        if (session == null) {
          return Scaffold(
            appBar: AppBar(title: Text(s.t('شاشة النقل', 'Transfer'))),
            body: Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(s.t('رجوع', 'Back')),
              ),
            ),
          );
        }

        final pct = (session.overallProgress * 100).clamp(0, 100).round();
        final isDone =
            session.isFinished &&
            !session.hasError &&
            session.failedCount == 0 &&
            session.completedCount == session.totalCount;
        final accent = session.hasError
            ? theme.danger
            : isDone
            ? theme.success
            : theme.primary;

        final speedLabel = switch (controller.speedProfile) {
          SpeedProfile.hyperTurbo => s.t('🚀 Turbo Plus', '🚀 Turbo Plus'),
          SpeedProfile.turboStandard => s.t(
            '⚡ Turbo Standard',
            '⚡ Turbo Standard',
          ),
          SpeedProfile.ecoBackground => s.t('🌿 اقتصادي', '🌿 Eco'),
        };
        final etaSeconds = session.estimatedRemainingSeconds;

        return Scaffold(
          appBar: AppBar(
            title: Text(
              session.isOutgoing
                  ? s.t(
                      '⬆️ جاري الإرسال إلى ${session.peerName}',
                      '⬆️ Sending to ${session.peerName}',
                    )
                  : s.t(
                      '⬇️ جاري الاستقبال من ${session.peerName}',
                      '⬇️ Receiving from ${session.peerName}',
                    ),
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w900,
                color: theme.textPrimary,
              ),
            ),
            actions: [
              Container(
                margin: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 10,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: theme.primary.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(99),
                  border: Border.all(
                    color: theme.primary.withValues(alpha: 0.5),
                  ),
                ),
                child: Text(
                  speedLabel,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w900,
                    color: theme.primary,
                  ),
                ),
              ),
            ],
          ),
          body: Column(
            children: [
              // Coordinator state: pre-send phase + per-device dispatch,
              // driven by the same PreSendCoordinator the controller owns.
              if (controller.preSendState.plan != null)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: theme.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: theme.primary),
                  ),
                  child: Text(
                    '${s.t('حالة الإرسال المنسق', 'Coordinated send')}: '
                    '${controller.preSendState.phase.name} • '
                    '${controller.preSendState.dispatchStatuses.length} '
                    '${s.t('جهاز', 'device(s)')}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: theme.textPrimary,
                    ),
                  ),
                ),
              // 1. MASTER TOP OVERALL PROGRESS HEADER (SHAREit-style!)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(16, 8, 16, 10),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [accent.withValues(alpha: 0.24), theme.surface],
                  ),
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: accent, width: 1.6),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        // Overall Percentage Ring Badge
                        Container(
                          width: 64,
                          height: 64,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: accent.withValues(alpha: 0.14),
                            border: Border.all(color: accent, width: 2.5),
                          ),
                          alignment: Alignment.center,
                          child: session.isConnecting
                              ? SizedBox(
                                  width: 26,
                                  height: 26,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 3,
                                    color: accent,
                                  ),
                                )
                              : Text(
                                  '$pct%',
                                  style: TextStyle(
                                    fontSize: 18,
                                    fontWeight: FontWeight.w900,
                                    color: accent,
                                  ),
                                ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                session.hasError
                                    ? s.t(
                                        '❌ تعذّر إكمال النقل',
                                        '❌ Transfer Interrupted',
                                      )
                                    : session.isConnecting
                                    ? s.t(
                                        '📡 جاري الربط والمصادقة...',
                                        '📡 Connecting & Authenticating...',
                                      )
                                    : isDone
                                    ? s.t(
                                        '✅ اكتمل النقل بنجاح 100%!',
                                        '✅ All Files Transferred 100%!',
                                      )
                                    : session.isOutgoing
                                    ? s.t(
                                        '⚡ جاري الإرسال فائق السرعة...',
                                        '⚡ Hyper-Turbo Sending...',
                                      )
                                    : s.t(
                                        '⚡ جاري الاستقبال فائق السرعة...',
                                        '⚡ Hyper-Turbo Receiving...',
                                      ),
                                style: TextStyle(
                                  fontSize: 15,
                                  fontWeight: FontWeight.w900,
                                  color: theme.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                session.stageMessage.isNotEmpty
                                    ? session.stageMessage
                                    : '${session.completedCount} / ${session.totalCount} ${s.t("ملف", "files")} • ${formatBytes(session.transferredBytes)} / ${formatBytes(session.totalBytes)}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w700,
                                  color: theme.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),

                    // Master Overall Linear Progress Bar
                    ClipRRect(
                      borderRadius: BorderRadius.circular(99),
                      child: LinearProgressIndicator(
                        value: session.isConnecting
                            ? null
                            : session.overallProgress,
                        minHeight: 10,
                        color: accent,
                        backgroundColor: theme.background,
                      ),
                    ),
                    const SizedBox(height: 10),

                    // Stats Strip (Speed + Files Count + Total Size)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          '⚡ ${session.activeSpeedMBps.toStringAsFixed(1)} MB/s',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w900,
                            color: accent,
                          ),
                        ),
                        Text(
                          '📦 ${session.completedCount} / ${session.totalCount} ${s.t("ملفات", "Files")}',
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w800,
                            color: theme.textPrimary,
                          ),
                        ),
                        Text(
                          '${formatBytes(session.transferredBytes)} / ${formatBytes(session.totalBytes)}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: theme.textSecondary,
                          ),
                        ),
                      ],
                    ),

                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 12,
                      runSpacing: 6,
                      children: [
                        Text(
                          '✅ ${s.t("اكتمل", "Done")} ${session.completedCount}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: theme.success,
                          ),
                        ),
                        Text(
                          '⚡ ${s.t("جارٍ", "Active")} ${session.activeCount}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: accent,
                          ),
                        ),
                        Text(
                          '⏳ ${s.t("انتظار", "Waiting")} ${session.queuedCount}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: theme.textSecondary,
                          ),
                        ),
                        if (session.pausedCount > 0)
                          Text(
                            '⏸️ ${s.t("متوقف", "Paused")} ${session.pausedCount}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFFFFB020),
                            ),
                          ),
                        if (session.failedCount > 0)
                          Text(
                            '❌ ${s.t("فشل", "Failed")} ${session.failedCount}',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              color: theme.danger,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 14,
                      runSpacing: 6,
                      children: [
                        Text(
                          '${s.t("الآن", "Now")} ${session.activeSpeedMBps.toStringAsFixed(1)} MB/s',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w900,
                            color: accent,
                          ),
                        ),
                        Text(
                          '${s.t("المتوسط", "Average")} ${session.averageSpeedMBps.toStringAsFixed(1)} MB/s',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: theme.textPrimary,
                          ),
                        ),
                        Text(
                          '${s.t("الذروة", "Peak")} ${session.peakSpeedMBps.toStringAsFixed(1)} MB/s',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: theme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 16,
                      runSpacing: 6,
                      children: [
                        Text(
                          '📥 ${s.t("متبقي", "Remaining")}: ${formatBytes(session.remainingBytes)}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w800,
                            color: theme.textSecondary,
                          ),
                        ),
                        if (etaSeconds != null)
                          Text(
                            '⏱️ ${s.t("المتبقي", "ETA")}: ${etaSeconds ~/ 60 > 0 ? "${etaSeconds ~/ 60} ${s.t("د", "m")} " : ""}${etaSeconds % 60} ${s.t("ث", "s")}',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w800,
                              color: accent,
                            ),
                          ),
                      ],
                    ),

                    if (session.hasError && session.errorMessage != null) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: theme.danger.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Text(
                          session.errorMessage!,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w700,
                            color: theme.danger,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),

              // Point 29: live measurement dashboard (measured values only).
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: SessionLiveMetricsPanel(
                  transferredBytes: session.transferredBytes,
                  totalBytes: session.totalBytes,
                  speedMBps: session.activeSpeedMBps,
                  activeLanes: session.items
                      .where(
                        (item) => item.status == TransferStatus.transferring,
                      )
                      .fold<int>(0, (sum, item) => sum + item.activeStreams),
                  theme: theme,
                  isArabic: controller.lang == AppLang.ar,
                ),
              ),

              // Section Header for Batch Files Box
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 18,
                  vertical: 4,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.playlist_play_rounded,
                      color: theme.primary,
                      size: 20,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      s.t(
                        'الملفات المشمولة في عملية النقل (${session.items.length})',
                        'Files in This Transfer (${session.items.length})',
                      ),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w900,
                        color: theme.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),

              // 2. SCROLLABLE BOX OF ALL FILES WITH INDIVIDUAL PROGRESS BARS & ACTIONS!
              Expanded(
                child: session.items.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              CircularProgressIndicator(color: theme.primary),
                              const SizedBox(height: 12),
                              Text(
                                s.t(
                                  'في انتظار قائمة الملفات من ${session.peerName}...',
                                  'Waiting for file list from ${session.peerName}...',
                                ),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontWeight: FontWeight.w700,
                                  color: theme.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : ListView.separated(
                        padding: const EdgeInsets.fromLTRB(16, 6, 16, 16),
                        itemCount: session.items.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final item = session.items[index];
                          return _SessionFileRow(
                            item: item,
                            controller: controller,
                            onPrimaryAction: () =>
                                _quickRowAction(context, item),
                            onOpenMenu: () => showTransferredFileActionsSheet(
                              context: context,
                              controller: controller,
                              tx: item,
                            ),
                          );
                        },
                      ),
              ),

              // 3. BOTTOM STICKY BAR (Send More to Same Peer + Done)
              SafeArea(
                top: false,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                  decoration: BoxDecoration(
                    color: theme.surface,
                    border: Border(top: BorderSide(color: theme.border)),
                  ),
                  child: Row(
                    children: [
                      if (session.peer != null) ...[
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () async {
                              await Navigator.of(context).push<Object?>(
                                MaterialPageRoute<Object?>(
                                  builder: (_) => DeviceFileBrowserScreen(
                                    controller: controller,
                                    mode: FileBrowserMode.sendFiles,
                                  ),
                                ),
                              );
                            },
                            icon: const Icon(Icons.add_circle_outline_rounded),
                            label: Text(
                              s.t('إرسال ملفات أخرى', 'Send More'),
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                      ],
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () => Navigator.of(context).pop(),
                          icon: Icon(
                            isDone
                                ? Icons.check_circle_rounded
                                : Icons.arrow_back_rounded,
                          ),
                          label: Text(
                            isDone
                                ? s.t('تم ✅', 'Done ✅')
                                : s.t('العودة للباركود', 'Back'),
                            style: const TextStyle(fontWeight: FontWeight.w900),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SessionFileRow extends StatelessWidget {
  const _SessionFileRow({
    required this.item,
    required this.controller,
    required this.onPrimaryAction,
    required this.onOpenMenu,
  });

  final TransferItem item;
  final AppController controller;
  final VoidCallback onPrimaryAction;
  final VoidCallback onOpenMenu;

  @override
  Widget build(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;
    final isDone = item.status == TransferStatus.completed;
    final isFailed = item.status == TransferStatus.failed;
    final isPaused = item.status == TransferStatus.paused;
    final isActive = item.status == TransferStatus.transferring;
    final pct = (item.progress * 100).clamp(0, 100).round();

    final IconData typeIcon = item.isVaulted
        ? Icons.lock_rounded
        : item.isVideo
        ? Icons.movie_rounded
        : item.isAudio
        ? Icons.music_note_rounded
        : item.isApk
        ? Icons.sports_esports_rounded
        : item.isImage
        ? Icons.image_rounded
        : Icons.insert_drive_file_rounded;

    final Color statusColor = isFailed
        ? theme.danger
        : isDone
        ? theme.success
        : isPaused
        ? const Color(0xFFFFB020)
        : isActive
        ? theme.primary
        : theme.textSecondary;

    return Material(
      color: theme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(
          color: isActive
              ? theme.primary
              : isPaused
              ? const Color(0xFFFFB020)
              : isDone
              ? theme.success.withValues(alpha: 0.45)
              : isFailed
              ? theme.danger.withValues(alpha: 0.6)
              : theme.border,
          width: isActive || isPaused ? 1.5 : 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: isDone ? onOpenMenu : null,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              // File Type Avatar
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(typeIcon, color: statusColor, size: 22),
              ),
              const SizedBox(width: 10),

              // Name, Size & Per-File Progress Bar
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.fileName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        Text(
                          '${formatBytes(item.transferredBytes)} / ${formatBytes(item.totalBytes)}',
                          style: TextStyle(
                            fontSize: 11,
                            color: theme.textSecondary,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          isDone
                              ? '✅ 100%'
                              : isFailed
                              ? s.t('❌ فشل', '❌ Failed')
                              : isPaused
                              ? s.t('⏸️ متوقف ($pct%)', '⏸️ Paused ($pct%)')
                              : isActive
                              ? '$pct% • ⚡ ${item.speedMBps.toStringAsFixed(1)} MB/s${item.speedMBps > 0 && item.totalBytes > item.transferredBytes ? ' • ⏱️ ${(((item.totalBytes - item.transferredBytes) / (item.speedMBps * 1024 * 1024)).ceil())} ${s.t("ث", "s")}' : ''}'
                              : s.t('⏳ في الانتظار', '⏳ Waiting'),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                            color: statusColor,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(99),
                      child: LinearProgressIndicator(
                        value: isDone ? 1.0 : item.progress,
                        minHeight: 5,
                        color: statusColor,
                        backgroundColor: theme.surfaceElevated,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),

              // Right-side Post-Completion Action Buttons OR Live Pause/Resume Control!
              if (isDone)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: onPrimaryAction,
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                      ),
                      icon: Icon(
                        item.isVideo || item.isAudio
                            ? Icons.play_arrow_rounded
                            : item.isApk
                            ? Icons.install_mobile_rounded
                            : Icons.open_in_new_rounded,
                        size: 16,
                      ),
                      label: Text(
                        item.isVideo || item.isAudio
                            ? s.t('تشغيل', 'Play')
                            : item.isApk
                            ? s.t('تثبيت', 'Install')
                            : s.t('فتح', 'Open'),
                        style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w900,
                        ),
                      ),
                    ),
                    IconButton(
                      onPressed: onOpenMenu,
                      icon: Icon(
                        Icons.more_vert_rounded,
                        size: 18,
                        color: theme.textSecondary,
                      ),
                      visualDensity: VisualDensity.compact,
                      tooltip: s.t('خيارات الملف', 'More Options'),
                    ),
                  ],
                )
              else if (isFailed &&
                  item.isOutgoing &&
                  controller.activeSession?.peer != null)
                IconButton.filledTonal(
                  onPressed: () => controller.retryTransferItem(item.id),
                  tooltip: s.t('إعادة المحاولة', 'Retry'),
                  icon: Icon(
                    Icons.refresh_rounded,
                    color: theme.primary,
                    size: 20,
                  ),
                )
              else if (isActive || isPaused)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton.filledTonal(
                      onPressed: () => controller.togglePauseTransfer(item.id),
                      tooltip: isPaused
                          ? s.t('استكمال النقل', 'Resume')
                          : s.t('إيقاف مؤقت', 'Pause'),
                      icon: Icon(
                        isPaused
                            ? Icons.play_arrow_rounded
                            : Icons.pause_rounded,
                        color: isPaused ? theme.success : theme.primary,
                        size: 20,
                      ),
                    ),
                    IconButton.filledTonal(
                      onPressed: () => controller.cancelTransferItem(item.id),
                      tooltip: s.t('إلغاء النقل', 'Cancel transfer'),
                      icon: Icon(
                        Icons.close_rounded,
                        color: theme.danger,
                        size: 20,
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
