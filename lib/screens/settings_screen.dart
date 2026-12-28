import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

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

        const SizedBox(height: 14),
        VaultRecoverySettingsCard(controller: controller),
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

/// User-facing recovery workflow for the live TDV3 vault master key.
/// Export is available only for the main unlocked vault; import is intended
/// for a new installation whose platform key store is empty.
class VaultRecoverySettingsCard extends StatefulWidget {
  const VaultRecoverySettingsCard({super.key, required this.controller});

  final AppController controller;

  @override
  State<VaultRecoverySettingsCard> createState() =>
      _VaultRecoverySettingsCardState();
}

class _VaultRecoverySettingsCardState extends State<VaultRecoverySettingsCard> {
  void _message(String message, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: error ? Colors.red.shade800 : null,
      ),
    );
  }

  Future<void> _exportRecovery() async {
    final passphrase = TextEditingController();
    final confirmation = TextEditingController();
    try {
      final chosen = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(widget.controller.s.t(
            'تصدير مفتاح استعادة الخزنة',
            'Export vault recovery key',
          )),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(widget.controller.s.t(
                  'استخدم كلمة مرور قوية من 12 حرفًا على الأقل. احتفظ بها منفصلة عن نص الاستعادة.',
                  'Use a strong passphrase of at least 12 characters. Store it separately from the recovery text.',
                )),
                const SizedBox(height: 12),
                TextField(
                  controller: passphrase,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: widget.controller.s.t(
                      'كلمة مرور الاستعادة',
                      'Recovery passphrase',
                    ),
                  ),
                ),
                TextField(
                  controller: confirmation,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: widget.controller.s.t(
                      'تأكيد كلمة المرور',
                      'Confirm passphrase',
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(widget.controller.s.t('إلغاء', 'Cancel')),
            ),
            FilledButton(
              onPressed: () {
                if (passphrase.text.length < 12 ||
                    passphrase.text != confirmation.text) {
                  _message(widget.controller.s.t(
                    'كلمة المرور يجب أن تكون 12 حرفًا على الأقل ومتطابقة.',
                    'Passphrases must match and contain at least 12 characters.',
                  ), error: true);
                  return;
                }
                Navigator.of(dialogContext).pop(passphrase.text);
              },
              child: Text(widget.controller.s.t('تصدير', 'Export')),
            ),
          ],
        ),
      );
      if (chosen == null || !mounted) return;

      final exported = await widget.controller.exportVaultRecovery(chosen);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(widget.controller.s.t(
            'نسخة الاستعادة جاهزة',
            'Recovery export ready',
          )),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: SelectableText(exported),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(widget.controller.s.t('إغلاق', 'Close')),
            ),
            FilledButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: exported));
                if (dialogContext.mounted) {
                  Navigator.of(dialogContext).pop();
                }
                _message(widget.controller.s.t(
                  'تم نسخ نسخة الاستعادة. لا تشاركها مع كلمة المرور.',
                  'Recovery export copied. Never share it together with the passphrase.',
                ));
              },
              icon: const Icon(Icons.copy),
              label: Text(widget.controller.s.t('نسخ', 'Copy')),
            ),
          ],
        ),
      );
    } catch (error) {
      _message(
        widget.controller.s.t(
          'تعذر تصدير الاستعادة: $error',
          'Recovery export failed: $error',
        ),
        error: true,
      );
    } finally {
      passphrase.dispose();
      confirmation.dispose();
    }
  }

  Future<void> _importRecovery() async {
    final exported = TextEditingController();
    final passphrase = TextEditingController();
    try {
      final values = await showDialog<Map<String, String>>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(widget.controller.s.t(
            'استيراد مفتاح استعادة الخزنة',
            'Import vault recovery key',
          )),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(widget.controller.s.t(
                  'متاح عند استعادة الخزنة على تثبيت جديد وفارغ. لن يستبدل مفتاحًا موجودًا.',
                  'Use on a new installation with an empty key store. An existing key will never be replaced.',
                )),
                const SizedBox(height: 12),
                TextField(
                  controller: exported,
                  minLines: 3,
                  maxLines: 6,
                  decoration: InputDecoration(
                    labelText: widget.controller.s.t(
                      'نص الاستعادة',
                      'Recovery export text',
                    ),
                    alignLabelWithHint: true,
                  ),
                ),
                TextField(
                  controller: passphrase,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: widget.controller.s.t(
                      'كلمة مرور الاستعادة',
                      'Recovery passphrase',
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(widget.controller.s.t('إلغاء', 'Cancel')),
            ),
            FilledButton(
              onPressed: () {
                if (exported.text.trim().isEmpty ||
                    passphrase.text.length < 12) {
                  _message(widget.controller.s.t(
                    'أدخل نص الاستعادة وكلمة المرور الصحيحة.',
                    'Enter the recovery text and a passphrase of at least 12 characters.',
                  ), error: true);
                  return;
                }
                Navigator.of(dialogContext).pop({
                  'exported': exported.text.trim(),
                  'passphrase': passphrase.text,
                });
              },
              child: Text(widget.controller.s.t('استعادة', 'Restore')),
            ),
          ],
        ),
      );
      if (values == null || !mounted) return;

      await widget.controller.importVaultRecovery(
        exported: values['exported']!,
        passphrase: values['passphrase']!,
      );
      _message(widget.controller.s.t(
        'تم استيراد المفتاح. الخزنة ما زالت مقفلة؛ افتحها برقم PIN الأصلي.',
        'Key restored. The vault remains locked; unlock it with the original PIN.',
      ));
    } catch (error) {
      _message(
        widget.controller.s.t(
          'تعذرت الاستعادة: $error',
          'Recovery import failed: $error',
        ),
        error: true,
      );
    } finally {
      exported.dispose();
      passphrase.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.controller.s;
    final theme = widget.controller.themeSpec;
    final canExport =
        widget.controller.vaultUnlocked && !widget.controller.vaultDecoyActive;
    final canImport = !widget.controller.vaultUnlocked;
    return Container(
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
            s.t('🔐 استعادة الخزنة', '🔐 Vault Recovery'),
            style: TextStyle(
              fontWeight: FontWeight.w900,
              color: theme.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            s.t(
              'نسخة مشفّرة لمفتاح الخزنة. احفظ نص الاستعادة وكلمة المرور في مكانين منفصلين. الاستيراد لا يستبدل مفتاحًا موجودًا.',
              'An encrypted backup of the vault key. Store the export and passphrase separately. Import refuses to replace an existing key.',
            ),
            style: TextStyle(fontSize: 12, color: theme.textSecondary),
          ),
          if (!canExport) ...[
            const SizedBox(height: 6),
            Text(
              s.t(
                'التصدير يتطلب فتح الخزنة الرئيسية، ولا يعمل من وضع الخزنة الوهمية.',
                'Export requires the main vault to be unlocked; decoy mode cannot export it.',
              ),
              style: TextStyle(fontSize: 11, color: theme.textSecondary),
            ),
          ],
          const SizedBox(height: 12),
          if (!canImport) ...[
            const SizedBox(height: 6),
            Text(
              s.t(
                'اقفل الخزنة الرئيسية أو اخرج من الوضع الوهمي قبل الاستيراد.',
                'Lock the main vault or exit decoy mode before importing.',
              ),
              style: TextStyle(fontSize: 11, color: theme.textSecondary),
            ),
          ],
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: canExport ? _exportRecovery : null,
                  icon: const Icon(Icons.key_outlined),
                  label: Text(s.t('تصدير', 'Export')),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: canImport ? _importRecovery : null,
                  icon: const Icon(Icons.restore),
                  label: Text(s.t('استيراد', 'Import')),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

