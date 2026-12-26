import 'package:material_ui/material_ui.dart';

import '../state/app_controller.dart';

class AiStudioScreen extends StatefulWidget {
  const AiStudioScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<AiStudioScreen> createState() => _AiStudioScreenState();
}

class _AiStudioScreenState extends State<AiStudioScreen> {
  final TextEditingController _cmdController = TextEditingController();

  @override
  void dispose() {
    _cmdController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.s;
    final theme = c.themeSpec;
    final tuner = c.liveTuner;
    final visionReady = c.isPackInstalled('vision_pack');

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        // Offline AI Command Bar
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: theme.primary.withValues(alpha: 0.45)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.psychology_rounded, color: theme.primary),
                  const SizedBox(width: 8),
                  Text(
                    s.t(
                      '🧠 شريط أوامر الذكاء الصناعي المحلي (بدون إنترنت)',
                      '🧠 Offline AI Smart Command Bar',
                    ),
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      color: theme.textPrimary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _cmdController,
                      decoration: InputDecoration(
                        hintText: s.t(
                          'مثال: ابعت صور النهاردة للابتوب أو انقل للخزنة...',
                          'e.g. Send today photos to laptop or route to vault...',
                        ),
                        hintStyle: TextStyle(
                          fontSize: 12,
                          color: theme.textSecondary,
                        ),
                      ),
                      onSubmitted: (v) => c.runSmartCommand(v),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => c.runSmartCommand(_cmdController.text),
                    child: const Icon(Icons.auto_awesome_rounded),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final sample in [
                    s.t('ابعت صور النهاردة للابتوب', 'Send today photos to PC'),
                    s.t('انقل الفيديوهات للخزنة', 'Route videos to Vault'),
                    s.t('نظف الصور المكررة', 'Clean duplicate photos'),
                  ])
                    ActionChip(
                      label: Text(sample, style: const TextStyle(fontSize: 11)),
                      onPressed: () {
                        _cmdController.text = sample;
                        c.runSmartCommand(sample);
                      },
                    ),
                ],
              ),
              if (c.lastAiCommand != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: theme.surfaceElevated,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        s.t(
                          c.lastAiCommand!.summaryAr,
                          c.lastAiCommand!.summaryEn,
                        ),
                        style: TextStyle(
                          fontSize: 12,
                          color: theme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 8),
                      FilledButton(
                        onPressed: () => c.launchTransfer(
                          fileName: 'AI_Command_Smart_Batch.tbundle',
                          totalBytes: 310 * 1024 * 1024,
                          category: 'AI Smart Command',
                          sendToVault: c.lastAiCommand!.routeToVault,
                          microBundleCount: 24,
                        ),
                        child: Text(
                          s.t(
                            c.lastAiCommand!.actionLabelAr,
                            c.lastAiCommand!.actionLabelEn,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        // AI Link Medic & Auto-Tuner Live Readout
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
                  '📡 طبيب الشبكة ومُحسّن التربو (AI Link Medic)',
                  '📡 AI Link Medic & Turbo Auto-Tuner',
                ),
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  color: theme.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                s.t(tuner.diagnosisAr, tuner.diagnosisEn),
                style: TextStyle(fontSize: 12, color: theme.textSecondary),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  _MiniStat('${tuner.optimalStreams} Streams', theme.primary),
                  _MiniStat('${tuner.chunkSizeKb} KB Chunks', theme.secondary),
                  _MiniStat(
                    '~${tuner.predictedSpeedMBps.toStringAsFixed(0)} MB/s',
                    theme.success,
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // AI Face-Pick & Smart Redact Quick Studio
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
                  Expanded(
                    child: Text(
                      s.t(
                        '👨‍👩‍👧‍👦 التقاط صور بالوجه + طمس البيانات (Face-Pick & Smart Redact)',
                        '👨‍👩‍👧‍👦 AI Face-Pick & Smart Redact',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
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
                      color: (visionReady ? theme.success : theme.secondary)
                          .withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(99),
                    ),
                    child: Text(
                      visionReady
                          ? s.t('مفعّل أوفلاين', 'Offline Ready')
                          : s.t('يتطلب حزمة الرؤية', 'Needs Vision Pack'),
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: visionReady ? theme.success : theme.secondary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final person in [
                    (s.t('أحمد (42 صورة)', 'Ahmed (42)'), 42),
                    (s.t('العائلة (118 صورة)', 'Family (118)'), 118),
                    (s.t('رحلة الساحل (76)', 'Beach Trip (76)'), 76),
                  ])
                    FilledButton.tonalIcon(
                      onPressed: visionReady
                          ? () => c.launchTransfer(
                              fileName: 'FacePick_${person.$2}_Photos.tbundle',
                              totalBytes: person.$2 * 4 * 1024 * 1024,
                              category: 'AI Face-Pick Bundle',
                              microBundleCount: person.$2,
                            )
                          : () => c.installAiPack('vision_pack'),
                      icon: const Icon(Icons.face_retouching_natural, size: 16),
                      label: Text(
                        person.$1,
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Material(
                type: MaterialType.transparency,
                child: SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  value: c.aiSmartRedactEnabled,
                  onChanged: c.setAiSmartRedact,
                  title: Text(
                    s.t(
                      '🕵️‍♂️ طمس أرقام البطاقات والبيانات السرية تلقائياً قبل الإرسال',
                      '🕵️‍♂️ Auto-Blur IDs, Cards & Phone Numbers before sending',
                    ),
                    style: TextStyle(fontSize: 12, color: theme.textPrimary),
                  ),
                  subtitle: Text(
                    s.t(
                      'يطبق على النسخة المرسلة فقط ولا يعدّل صورتك الأصلية.',
                      'Applies only to the sent copy — original photo stays untouched.',
                    ),
                    style: TextStyle(fontSize: 11, color: theme.textSecondary),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),

        // AI APK & Threat Shield
        Text(
          s.t(
            '🛡️ درع فحص التطبيقات والـ OBB (AI APK Shield)',
            '🛡️ AI APK & Split-APK Threat Shield',
          ),
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w800,
            color: theme.textPrimary,
          ),
        ),
        const SizedBox(height: 8),
        for (final app in c.installedApps)
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.surface,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: app.trustScore < 50 ? theme.danger : theme.border,
              ),
            ),
            child: Row(
              children: [
                CircleAvatar(
                  backgroundColor:
                      (app.trustScore >= 80 ? theme.success : theme.danger)
                          .withValues(alpha: 0.16),
                  child: Text(
                    '${app.trustScore}',
                    style: TextStyle(
                      fontWeight: FontWeight.w900,
                      fontSize: 13,
                      color: app.trustScore >= 80
                          ? theme.success
                          : theme.danger,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${app.name} (${app.sizeMb.toStringAsFixed(0)} MB)',
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          color: theme.textPrimary,
                          fontSize: 13,
                        ),
                      ),
                      Text(
                        s.t(app.riskSummaryAr, app.riskSummaryEn),
                        style: TextStyle(
                          fontSize: 11,
                          color: app.trustScore < 50
                              ? theme.danger
                              : theme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: s.t('إرسال التطبيق', 'Send App'),
                  onPressed: () => c.launchTransfer(
                    fileName:
                        '${app.name.replaceAll(" ", "_")}${app.hasObbData ? "_OBB.xapk" : ".apk"}',
                    totalBytes: (app.sizeMb * 1024 * 1024).round(),
                    category: app.hasObbData ? 'Split APK + OBB' : 'APK',
                    isStreamable: false,
                  ),
                  icon: Icon(Icons.send_rounded, color: theme.primary),
                ),
              ],
            ),
          ),
        const SizedBox(height: 14),

        // Lite vs Ultra Modular AI Packs Manager
        Row(
          children: [
            Expanded(
              child: Text(
                s.t(
                  '📦 مدير حزم الذكاء الصناعي (${c.edition.badgeAr})',
                  '📦 On-Device AI Packs (${c.edition.badgeEn})',
                ),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w800,
                  color: theme.textPrimary,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        for (final pack in c.aiPacks)
          Container(
            margin: const EdgeInsets.only(bottom: 10),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: theme.surface,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: pack.isInstalled
                    ? theme.success.withValues(alpha: 0.45)
                    : theme.border,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        s.t(pack.titleAr, pack.titleEn),
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          color: theme.textPrimary,
                        ),
                      ),
                    ),
                    Text(
                      '${pack.sizeMb} MB',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  s.t(pack.descAr, pack.descEn),
                  style: TextStyle(fontSize: 11, color: theme.textSecondary),
                ),
                const SizedBox(height: 10),
                if (pack.isInstalled)
                  Row(
                    children: [
                      Icon(
                        Icons.check_circle_rounded,
                        color: theme.success,
                        size: 16,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        c.edition.isUltra && !pack.isCoreBuiltIn
                            ? s.t(
                                'مدمج جاهز في نسخة Ultra All-in-One — أوفلاين 100%',
                                'Pre-bundled in Ultra All-in-One — 100% Offline',
                              )
                            : s.t('مثبّت وجاهز أوفلاين', 'Installed & Offline Ready'),
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: theme.success,
                        ),
                      ),
                    ],
                  )
                else if (pack.isDownloading)
                  LinearProgressIndicator(
                    value: pack.downloadProgress,
                    color: theme.primary,
                    backgroundColor: theme.surfaceElevated,
                  )
                else
                  OutlinedButton.icon(
                    onPressed: () => c.installAiPack(pack.id),
                    icon: const Icon(Icons.download_rounded, size: 16),
                    label: Text(
                      s.t(
                        'تحميل الحزمة مرة واحدة (تعمل أوفلاين للأبد)',
                        'Download Pack Once (Works Offline Forever)',
                      ),
                      style: const TextStyle(fontSize: 11),
                    ),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}

class _MiniStat extends StatelessWidget {
  const _MiniStat(this.label, this.color);

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w800,
          color: color,
        ),
      ),
    );
  }
}
