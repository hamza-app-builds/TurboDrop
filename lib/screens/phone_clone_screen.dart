import 'package:material_ui/material_ui.dart';

import '../state/app_controller.dart';
import 'iphone_bridge_screen.dart';
import 'transfer_radar_screen.dart';

/// Real Smart Migration (Phone Clone) Screen:
/// - Displays REAL device counts from Android MediaStore & PackageManager.
/// - Exports REAL Contacts to standard vCard 3.0 (.vcf) via ContactsContract.
/// - Sends REAL files directly via TransferRadarScreen (Android) or IphoneBridgeScreen (iPhone).
/// - Zero fake timers or fabricated GB estimates.
class PhoneCloneScreen extends StatelessWidget {
  const PhoneCloneScreen({super.key, required this.controller});

  final AppController controller;

  Future<void> _launchMigration(
    BuildContext context, {
    required bool toIphone,
  }) async {
    final s = controller.s;
    final files = await controller.prepareRealSmartMigrationFiles();
    if (!context.mounted) return;
    if (files.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '⚠️ لم يتم العثور على ملفات في الفئات المحددة — تأكد من منح صلاحية الوصول للملفات أو اختر فئة أخرى.',
              '⚠️ No files found in selected categories — grant storage permission or pick another category.',
            ),
          ),
        ),
      );
      return;
    }

    if (toIphone) {
      await Navigator.of(context).push<Object?>(
        MaterialPageRoute<Object?>(
          builder: (_) => IphoneBridgeScreen(
            controller: controller,
            initialFilesToSend: files,
          ),
        ),
      );
    } else {
      await Navigator.of(context).push<Object?>(
        MaterialPageRoute<Object?>(
          builder: (_) => TransferRadarScreen(
            controller: controller,
            mode: TransferRadarMode.send,
            filesToSend: files,
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        // Role Selector (Old Phone vs New Phone)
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
                  '📱 الترحيل الذكي للهاتف (Real Smart Migration)',
                  '📱 Smart Phone Migration (Real Files + VCF)',
                ),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w900,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                s.t(
                  'انقل صورك وفيديوهاتك وجهات الاتصال (ملف vCard .vcf حقيقي) والصوتيات والمستندات وتطبيقات APK مباشرة لأندرويد أو آيفون بدون إنترنت.',
                  'Transfer real photos, videos, Contacts (.vcf), audio, documents, and APKs directly to Android or iPhone offline.',
                ),
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: _RoleButton(
                      selected: controller.isCloneSender,
                      icon: Icons.send_to_mobile_rounded,
                      label: s.t('هذا الهاتف القديم (إرسال)', 'Old Phone (Send)'),
                      onTap: () => controller.setCloneRole(isSender: true),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _RoleButton(
                      selected: !controller.isCloneSender,
                      icon: Icons.install_mobile_rounded,
                      label: s.t(
                        'هذا الهاتف الجديد (استقبال)',
                        'New Phone (Receive)',
                      ),
                      onTap: () => controller.setCloneRole(isSender: false),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Transparent Android / iOS Capabilities Note (Honest Engineering)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: theme.primary.withValues(alpha: 0.45)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.verified_user_rounded, color: theme.primary, size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t(
                        '🛡️ نقل حقيقي 100% بتحقق CRC32 + رمز جلسة آمن',
                        '🛡️ 100% Real Transfer with CRC32 & Session Token',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 12.5,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      s.t(
                        'يتم تجميع ملفاتك الحقيقية وتصدير جهات الاتصال لملف .vcf فعلي ثم إرسالها عبر محرك TurboEngine بمسارات تطبيقية متزامنة (طلبات نقل، ليست قنوات راديو مستقلة).\nملاحظة أمان النظام: أندرويد يمنع أي تطبيق (بدون Root) من نسخ بيانات التطبيقات الخاصة أو قاعدة محادثات واتساب المشفرة.',
                        'Stages real device files & exports Contacts to a real .vcf file, then streams via TurboEngine over concurrent application lanes (transfer requests, not independent radio channels).\nOS Sandbox note: Android prevents non-root apps from copying private app data or WhatsApp chat databases.',
                      ),
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        if (!controller.isCloneSender) ...[
          // New Phone (Receiver) Direct Launch Cards
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: theme.surface,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: theme.success.withValues(alpha: 0.5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  s.t(
                    '📥 وضع الهاتف الجديد (جاهز لاستقبال الترحيل)',
                    '📥 New Phone Receiver Mode',
                  ),
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 14,
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  s.t(
                    'اختر نوع الهاتف القديم لفتح باركود الاستقبال المناسب فوراً (0 MB استهلاك إنترنت):',
                    'Pick the old phone type to open the matching receive QR immediately (0 MB mobile data):',
                  ),
                  style: TextStyle(fontSize: 12, color: theme.textSecondary),
                ),
                const SizedBox(height: 14),
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton.icon(
                    onPressed: () {
                      Navigator.of(context).push<Object?>(
                        MaterialPageRoute<Object?>(
                          builder: (_) => TransferRadarScreen(
                            controller: controller,
                            mode: TransferRadarMode.receive,
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.qr_code_2_rounded),
                    label: Text(
                      s.t(
                        '📥 استقبال من هاتف أندرويد (QR / هوتسبوت تلقائي)',
                        '📥 Receive from Android (Auto-Hotspot QR)',
                      ),
                      style: const TextStyle(fontWeight: FontWeight.w900),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(context).push<Object?>(
                        MaterialPageRoute<Object?>(
                          builder: (_) =>
                              IphoneBridgeScreen(controller: controller),
                        ),
                      );
                    },
                    icon: const Icon(Icons.phone_iphone_rounded),
                    label: Text(
                      s.t(
                        '🍎 استقبال من آيفون (iPhone ↔ Android Bridge)',
                        '🍎 Receive from iPhone (iPhone Bridge)',
                      ),
                      style: const TextStyle(fontWeight: FontWeight.w800),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ] else ...[
          // Old Phone (Sender): Selectable Real Categories
          Row(
            children: [
              Expanded(
                child: Text(
                  s.t(
                    'اختر البيانات الحقيقية لنقلها:',
                    'Select real data categories to migrate:',
                  ),
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 13.5,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: controller.refreshDeviceStorage,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: Text(s.t('تحديث الأعداد', 'Refresh Counts')),
              ),
            ],
          ),
          const SizedBox(height: 8),

          for (final cat in controller.cloneCategories)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Material(
                color: theme.surface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: BorderSide(
                    color: cat.selected
                        ? theme.primary.withValues(alpha: 0.45)
                        : theme.border,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: CheckboxListTile(
                  value: cat.selected,
                  activeColor: theme.primary,
                  onChanged: (_) => controller.toggleCloneCategory(cat.id),
                  title: Row(
                    children: [
                      Expanded(
                        child: Text(
                          s.t(cat.titleAr, cat.titleEn),
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            fontSize: 13,
                            color: theme.textPrimary,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: theme.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          cat.id == 'contacts'
                              ? s.t('تصدير .vcf', 'Export .vcf')
                              : '${cat.itemCount} ${s.t("عنصر", "items")}',
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: 11,
                            color: theme.primary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const SizedBox(height: 3),
                      Text(
                        s.t(cat.subtitleAr, cat.subtitleEn),
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '✦ ${s.t(cat.includesExifOrObbNoteAr, cat.includesExifOrObbNoteEn)}',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: theme.success,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          const SizedBox(height: 10),

          if (controller.isPreparingMigration)
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: theme.surface,
                borderRadius: BorderRadius.circular(18),
                border: Border.all(color: theme.primary),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 22,
                    height: 22,
                    child: CircularProgressIndicator(
                      strokeWidth: 2.5,
                      color: theme.primary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      s.t(
                        'جاري تجميع الملفات الحقيقية وتصدير جهات الاتصال (.vcf)...',
                        'Staging real device files & exporting Contacts (.vcf)...',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 12.5,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            )
          else ...[
            SizedBox(
              width: double.infinity,
              height: 50,
              child: FilledButton.icon(
                onPressed: () => _launchMigration(context, toIphone: false),
                icon: const Icon(Icons.rocket_launch_rounded),
                label: Text(
                  s.t(
                    '⚡ نقل إلى أندرويد جديد (QR / رادار • ${controller.totalSelectedMigrationItems}+ عنصر)',
                    '⚡ Migrate to New Android (QR / Radar • ${controller.totalSelectedMigrationItems}+ items)',
                  ),
                  style: const TextStyle(fontWeight: FontWeight.w900),
                ),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              height: 48,
              child: OutlinedButton.icon(
                onPressed: () => _launchMigration(context, toIphone: true),
                icon: const Icon(Icons.phone_iphone_rounded),
                label: Text(
                  s.t(
                    '🍎 نقل إلى آيفون جديد (جسر الآيفون بدون تطبيق)',
                    '🍎 Migrate to New iPhone (Zero-Install Bridge)',
                  ),
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
            ),
          ],
        ],
      ],
    );
  }
}

class _RoleButton extends StatelessWidget {
  const _RoleButton({
    required this.selected,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final bool selected;
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
        decoration: BoxDecoration(
          color: selected ? Colors.white : Colors.white.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(14),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              icon,
              size: 16,
              color: selected ? const Color(0xFF0A1628) : Colors.white,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: selected ? const Color(0xFF0A1628) : Colors.white,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
