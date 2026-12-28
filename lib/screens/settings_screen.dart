import 'package:material_ui/material_ui.dart';

import '../core/edition.dart';
import '../core/l10n.dart';
import '../core/themes.dart';
import '../state/app_controller.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final s = controller.s;
    final theme = controller.themeSpec;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        // Language Selector (Arabic RTL / English LTR)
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
              Text(
                s.t('🌍 اللغة (تبديل فوري)', '🌍 Language (Instant Switch)'),
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: ChoiceChip(
                      label: const Center(child: Text('العربية (RTL)')),
                      selected: controller.lang == AppLang.ar,
                      onSelected: (_) => controller.setLanguage(AppLang.ar),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: ChoiceChip(
                      label: const Center(child: Text('English (LTR)')),
                      selected: controller.lang == AppLang.en,
                      onSelected: (_) => controller.setLanguage(AppLang.en),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Five approved identities, each with an independent light/dark palette.
        Text(
          s.t('🎨 الثيمات الخمسة المعتمدة', '🎨 Five Approved Themes'),
          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w800, color: theme.textPrimary),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.surface, borderRadius: BorderRadius.circular(16),
            border: Border.all(color: theme.border),
          ),
          child: Row(
            children: [
              Expanded(child: Text(
                s.t('مظهر التطبيق', 'Appearance'),
                style: TextStyle(fontWeight: FontWeight.w800, color: theme.textPrimary),
              )),
              ChoiceChip(
                label: Text(s.t('فاتح', 'Light')),
                selected: !controller.isDarkTheme,
                onSelected: (_) => controller.setThemeBrightness(false),
              ),
              const SizedBox(width: 8),
              ChoiceChip(
                label: Text(s.t('داكن', 'Dark')),
                selected: controller.isDarkTheme,
                onSelected: (_) => controller.setThemeBrightness(true),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        for (final id in TurboThemes.ids)
          Builder(builder: (context) {
            final item = TurboThemes.byId(
              id, brightness: controller.isDarkTheme ? Brightness.dark : Brightness.light,
            );
            final selected = controller.themeId == id;
            return GestureDetector(
              onTap: () => controller.setTheme(id),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: item.surface,
                  borderRadius: BorderRadius.circular(item.focus ? 12 : 18),
                  border: Border.all(color: selected ? item.primary : item.border, width: selected ? 2 : 1),
                  boxShadow: item.glass ? [
                    BoxShadow(color: item.primary.withValues(alpha: 0.12), blurRadius: 18, spreadRadius: 1),
                  ] : const [],
                ),
                child: Row(
                  children: [
                    Container(
                      width: 48, height: 48,
                      decoration: BoxDecoration(
                        gradient: item.heroGradient,
                        borderRadius: BorderRadius.circular(item.focus ? 8 : 14),
                        border: item.glass ? Border.all(color: item.border, width: 1.5) : null,
                      ),
                      child: Icon(
                        item.rocket ? Icons.rocket_launch_rounded : item.glass
                            ? Icons.blur_on_rounded : item.focus
                            ? Icons.contrast_rounded : Icons.palette_rounded,
                        color: item.id == TurboThemeId.focus && controller.isDarkTheme
                            ? Colors.black : Colors.white,
                        size: 23,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(s.t(item.nameAr, item.nameEn),
                            style: TextStyle(fontWeight: FontWeight.w900, color: item.textPrimary)),
                          const SizedBox(height: 3),
                          Text(s.t(item.subtitleAr, item.subtitleEn),
                            style: TextStyle(fontSize: 11, color: item.textSecondary)),
                          if (item.rocket) ...[
                            const SizedBox(height: 7),
                            Row(children: List.generate(4, (i) => Expanded(
                              child: Container(
                                height: 4, margin: const EdgeInsetsDirectional.only(end: 3),
                                decoration: BoxDecoration(
                                  color: item.accent.withValues(alpha: i < 3 ? 1 : 0.3),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                            ))),
                          ],
                        ],
                      ),
                    ),
                    if (selected) Icon(Icons.check_circle_rounded, color: item.primary),
                  ],
                ),
              ),
            );
          }),
        const SizedBox(height: 12),

        // Edition Inspector (Lite vs Ultra All-in-One)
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
              Text(
                s.t(
                  '📦 إصدار التطبيق (Lite / Ultra All-in-One)',
                  '📦 App Edition (Lite / Ultra All-in-One)',
                ),
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                s.t(
                  'النسخة الخفيفة Lite تتيح تحميل حزم الذكاء عند الطلب، والنسخة الكاملة Ultra تأتي بكل المميزات مدمجة في APK واحد جاهز.',
                  'Lite lets you download AI packs on demand; Ultra bundles every AI pack inside one all-in-one APK.',
                ),
                style: TextStyle(fontSize: 11, color: theme.textSecondary),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: ChoiceChip(
                      label: Center(
                        child: Text(s.t('Lite (خفيفة)', 'Lite Edition')),
                      ),
                      selected: controller.edition.isLite,
                      onSelected: (_) =>
                          controller.switchEditionPreview(TurboDropEdition.lite),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ChoiceChip(
                      label: Center(
                        child: Text(
                          s.t('Ultra (كاملة مدمجة)', 'Ultra All-in-One'),
                        ),
                      ),
                      selected: controller.edition.isUltra,
                      onSelected: (_) => controller.switchEditionPreview(
                        TurboDropEdition.ultra,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Core Transfer & Integrity Settings
        Material(
          color: theme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
            side: BorderSide(color: theme.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              SwitchListTile(
                value: controller.preserveExifDates,
                onChanged: controller.setPreserveExifDates,
                title: Text(
                  s.t(
                    'حفظ التواريخ الأصلية للصور والفيديوهات (EXIF)',
                    'Preserve Original Photo/Video Timestamps (EXIF)',
                  ),
                  style: TextStyle(fontSize: 13, color: theme.textPrimary),
                ),
              ),
              SwitchListTile(
                value: controller.skipDuplicates,
                onChanged: controller.setSkipDuplicates,
                title: Text(
                  s.t(
                    'تخطي الملفات المكررة تلقائياً (Smart Deduplication)',
                    'Auto-Skip Duplicate Files (Smart Deduplication)',
                  ),
                  style: TextStyle(fontSize: 13, color: theme.textPrimary),
                ),
              ),
              SwitchListTile(
                value: controller.zeroCorruptionCheck,
                onChanged: controller.setZeroCorruptionCheck,
                title: Text(
                  s.t(
                    'التحقق من سلامة الملفات (Zero-Corruption Checksum)',
                    'Zero-Corruption Integrity Verification',
                  ),
                  style: TextStyle(fontSize: 13, color: theme.textPrimary),
                ),
              ),
              SwitchListTile(
                value: controller.aiSmartTranscodeEnabled,
                onChanged: null,
                title: Text(
                  s.t(
                    'تحويل HEIC/MOV التلقائي (غير متاح بعد)',
                    'Auto HEIC/MOV conversion (not available yet)',
                  ),
                  style: TextStyle(fontSize: 13, color: theme.textPrimary),
                ),
                subtitle: Text(
                  s.t(
                    'الخيار معطّل حتى يتم دمج واختبار محرك تحويل فعلي.',
                    'Disabled until a real conversion pipeline is integrated and tested.',
                  ),
                ),
              ),
              SwitchListTile(
                value: controller.aiSmartShrinkOptional,
                onChanged: null,
                title: Text(
                  s.t(
                    'تحسين حجم الفيديو (غير متاح بعد)',
                    'Video size optimization (not available yet)',
                  ),
                  style: TextStyle(fontSize: 13, color: theme.textPrimary),
                ),
                subtitle: Text(
                  s.t(
                    'لن يتم تفعيل ضغط إدراكي قبل إضافة محرك فعلي واختبار الجودة.',
                    'Disabled until a real perceptual encoding pipeline and quality tests exist.',
                  ),
                ),
              ),
              SwitchListTile(
                value: controller.trustedAutoAccept,
                // Fail closed: trusted-peer identity, secure key persistence,
                // and revocation are not implemented end-to-end yet.
                onChanged: null,
                title: Text(
                  s.t(
                    'القبول التلقائي من الأجهزة الموثوقة',
                    'Auto-Accept from Trusted Devices',
                  ),
                  style: TextStyle(fontSize: 13, color: theme.textPrimary),
                ),
                subtitle: Text(
                  s.t(
                    'غير متاح حاليًا لحماية الملفات؛ يلزم استكمال التحقق الآمن من هوية الأجهزة أولًا.',
                    'Unavailable until cryptographic device identity and revocation are fully enforced.',
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Local Server & Platform Capabilities Summary
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.surfaceElevated,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '⚡ TurboDrop v1.0.0 • ${controller.capabilities.osName}',
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  color: theme.primary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Web Drop LAN Server: ${controller.webDropStatus.url}',
                style: TextStyle(fontSize: 11, color: theme.textSecondary),
              ),
              Text(
                s.t(
                  'بدون إعلانات • الخزنة مشفّرة AES-256-GCM • نقل الشبكة غير مشفّر طرفًا لطرف حاليًا',
                  'No ads • Vault uses AES-256-GCM at rest • LAN transfers are not end-to-end encrypted yet',
                ),
                style: TextStyle(fontSize: 11, color: theme.success),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
