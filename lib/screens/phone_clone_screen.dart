import 'package:material_ui/material_ui.dart';

import '../state/app_controller.dart';

class PhoneCloneScreen extends StatelessWidget {
  const PhoneCloneScreen({super.key, required this.controller});

  final AppController controller;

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
                  '📱 استنساخ الهاتف الكامل (Hyper-Turbo Clone)',
                  '📱 Full Phone Clone (Hyper-Turbo)',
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
                  'انقل الاستوديو بالتواريخ الأصلية، الأسماء، التطبيقات وملفات OBB، والنسخ الاحتياطي المحلي لواتساب بأقصى سرعة 5GHz بدون إنترنت.',
                  'Clone full Gallery with EXIF dates, Contacts, Split APKs + OBB, and WhatsApp local backups over 5GHz offline.',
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

        // AI Phone Clone Doctor Card
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: controller.cloneDoctorApplied
                  ? theme.success
                  : theme.primary.withValues(alpha: 0.5),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.medical_services_rounded,
                    color: controller.cloneDoctorApplied
                        ? theme.success
                        : theme.primary,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.t(
                        '🩺 طبيب استنساخ الهاتف الذكي (AI Clone Doctor)',
                        '🩺 AI Phone Clone Doctor',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                controller.cloneDoctorApplied
                    ? s.t(
                        '✅ تم التنظيف الذكي! وفّرت ${controller.totalCloneClutterGb.toStringAsFixed(1)} GB من الصور المهزوزة وميمز واتساب المكررة + دمج 48 جهة اتصال مكررة.',
                        '✅ Cleaned! Saved ${controller.totalCloneClutterGb.toStringAsFixed(1)} GB of blurry shots & WhatsApp duplicates + merged 48 duplicate contacts.',
                      )
                    : s.t(
                        'اكتشف الذكاء الصناعي ${controller.totalCloneClutterGb.toStringAsFixed(1)} GB ملفات مكررة وصور مهزوزة و48 اسماً مكرراً — اضغط لتنظيفها قبل الاستنساخ.',
                        'On-device AI found ${controller.totalCloneClutterGb.toStringAsFixed(1)} GB of duplicates/blurry clutter & 48 duplicate contacts — clean before cloning.',
                      ),
                style: TextStyle(fontSize: 12, color: theme.textSecondary),
              ),
              if (!controller.cloneDoctorApplied) ...[
                const SizedBox(height: 10),
                FilledButton.icon(
                  onPressed: controller.applyCloneDoctorCleanup,
                  icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                  label: Text(
                    s.t(
                      'تنظيف ذكي وتوفير ${controller.totalCloneClutterGb.toStringAsFixed(1)} GB',
                      'AI Clean & Save ${controller.totalCloneClutterGb.toStringAsFixed(1)} GB',
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Selectable Categories
        for (final cat in controller.cloneCategories) ...[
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
                  Text(
                    '${(controller.cloneDoctorApplied ? cat.sizeGb - cat.clutterGb : cat.sizeGb).toStringAsFixed(2)} GB',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 12,
                      color: theme.primary,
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
                    style: TextStyle(fontSize: 11, color: theme.textSecondary),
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
        ],

        const SizedBox(height: 8),

        // Live Clone Progress or Start CTA
        if (controller.isCloning)
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: theme.surface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: theme.primary),
            ),
            child: Column(
              children: [
                Row(
                  children: [
                    Text(
                      s.t(
                        'جاري الاستنساخ بوضع تربو التربو...',
                        'Cloning in Hyper-Turbo Mode...',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        color: theme.textPrimary,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '${(controller.cloneProgress * 100).toStringAsFixed(0)}%',
                      style: TextStyle(
                        fontWeight: FontWeight.w900,
                        color: theme.primary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  value: controller.cloneProgress,
                  minHeight: 8,
                  borderRadius: BorderRadius.circular(99),
                  color: theme.primary,
                  backgroundColor: theme.surfaceElevated,
                ),
                const SizedBox(height: 8),
                Text(
                  '16 Parallel Streams • 5GHz Direct • ~195 MB/s',
                  style: TextStyle(fontSize: 11, color: theme.textSecondary),
                ),
              ],
            ),
          )
        else
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: controller.startPhoneClone,
              icon: const Icon(Icons.rocket_launch_rounded),
              label: Text(
                s.t(
                  'بدء استنساخ الهاتف الآن (${controller.totalCloneGb.toStringAsFixed(1)} GB)',
                  'Start Hyper-Turbo Clone (${controller.totalCloneGb.toStringAsFixed(1)} GB)',
                ),
              ),
            ),
          ),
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
