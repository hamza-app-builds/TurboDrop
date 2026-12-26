import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../engine/download_service.dart';
import '../state/app_controller.dart';
import '../widgets/qr_matrix.dart';

class VaultRemoteScreen extends StatefulWidget {
  const VaultRemoteScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<VaultRemoteScreen> createState() => _VaultRemoteScreenState();
}

class _VaultRemoteScreenState extends State<VaultRemoteScreen> {
  final TextEditingController _urlController = TextEditingController();
  final TextEditingController _pinController = TextEditingController();
  final TextEditingController _remoteReceiveController =
      TextEditingController();
  String? _pinError;

  @override
  void dispose() {
    _urlController.dispose();
    _pinController.dispose();
    _remoteReceiveController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.s;
    final theme = c.themeSpec;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        // SECTION 0: BULLETPROOF RESILIENT DOWNLOAD MANAGER
        Container(
          padding: const EdgeInsets.all(16),
          margin: const EdgeInsets.only(bottom: 18),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: theme.primary.withValues(alpha: 0.55)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.downloading_rounded, color: theme.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.t(
                        '🛡️ مدير التحميل المقاوم للانقطاع (مضاد لتلف ZIP/APK)',
                        '🛡️ Bulletproof Resilient Download Manager',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 15,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                s.t(
                  'يتلافى تماماً تلف الملفات المضغوطة عند انقطاع النت وعودته: تقسيم شرائح HTTP Range + فحص ETag/If-Range + تحقق CRC32 لكل شريحة + حفظ ذري .tdpart + فحص بنية ZIP/APK قبل الاعتماد.',
                  'Eliminates corrupted ZIP/APK downloads on flaky networks: HTTP Range chunks + ETag/If-Range guard + per-chunk CRC32 + atomic .tdpart staging + ZIP/APK EOCD validation.',
                ),
                style: TextStyle(fontSize: 11, color: theme.textSecondary),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final pill in [
                    'HTTP Range + ETag',
                    'Per-Chunk CRC32',
                    'Auto-Reconnect',
                    'Atomic .tdpart',
                    'ZIP/APK EOCD Check',
                  ])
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
                        pill,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: theme.primary,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _urlController,
                      keyboardType: TextInputType.url,
                      decoration: InputDecoration(
                        hintText: s.t(
                          'الصق أي رابط مباشر (APK / ZIP / فيديو)...',
                          'Paste any direct URL (APK / ZIP / Video)...',
                        ),
                        hintStyle: TextStyle(
                          fontSize: 12,
                          color: theme.textSecondary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: () {
                      final target = _urlController.text.trim();
                      if (target.isNotEmpty) {
                        c.startResilientUrlDownload(target);
                      }
                    },
                    icon: const Icon(Icons.download_rounded, size: 18),
                    label: Text(s.t('تحميل آمن', 'Safe DL')),
                  ),
                ],
              ),
              if (c.resilientDownloads.isNotEmpty) ...[
                const SizedBox(height: 12),
                for (final dl in c.resilientDownloads)
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.surfaceElevated,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                dl.fileName,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                  color: theme.textPrimary,
                                ),
                              ),
                            ),
                            if (dl.phase == ResilientDownloadPhase.downloading ||
                                dl.phase == ResilientDownloadPhase.reconnecting)
                              IconButton(
                                onPressed: () => c.pauseResilientDownload(dl.id),
                                icon: Icon(
                                  Icons.pause_circle_outline,
                                  size: 18,
                                  color: theme.secondary,
                                ),
                                visualDensity: VisualDensity.compact,
                              )
                            else if (dl.phase == ResilientDownloadPhase.paused ||
                                dl.phase == ResilientDownloadPhase.failed)
                              IconButton(
                                onPressed: () =>
                                    c.startResilientUrlDownload(dl.url),
                                icon: Icon(
                                  Icons.play_arrow_rounded,
                                  size: 20,
                                  color: theme.primary,
                                ),
                                visualDensity: VisualDensity.compact,
                              ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        LinearProgressIndicator(
                          value: dl.progress,
                          minHeight: 6,
                          borderRadius: BorderRadius.circular(99),
                          color: dl.phase == ResilientDownloadPhase.completed
                              ? theme.success
                              : theme.primary,
                          backgroundColor: theme.background,
                        ),
                        const SizedBox(height: 6),
                        Text(
                          s.t(dl.statusAr, dl.statusEn),
                          style: TextStyle(
                            fontSize: 11,
                            color: dl.phase == ResilientDownloadPhase.completed
                                ? theme.success
                                : theme.textSecondary,
                          ),
                        ),
                        Text(
                          '${formatBytes(dl.downloadedBytes)} / ${formatBytes(dl.totalBytes)}'
                          ' • Retries: ${dl.retriesCount} • Repaired: ${dl.repairedChunks}'
                          '${dl.crc32Hex.isNotEmpty ? " • CRC32: ${dl.crc32Hex}" : ""}',
                          style: TextStyle(
                            fontSize: 10,
                            color: theme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),

        // SECTION 1: STEALTH VAULT
        Container(
          padding: const EdgeInsets.all(16),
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
                  Icon(Icons.shield_rounded, color: theme.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      s.t(
                        '🔒 الخزنة السرية والتدمير الذاتي (Stealth Vault)',
                        '🔒 Stealth Vault & Burn-After-Read',
                      ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 15,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                  if (c.vaultUnlocked)
                    TextButton.icon(
                      onPressed: c.lockVault,
                      icon: const Icon(Icons.lock_outline, size: 16),
                      label: Text(s.t('قفل', 'Lock')),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                s.t(
                  'الملفات المستلمة هنا مشفرة ولا تظهر أبداً في الاستوديو أو مدير الملفات العادي.',
                  'Files received here stay encrypted and never appear in the system Gallery or File Manager.',
                ),
                style: TextStyle(fontSize: 12, color: theme.textSecondary),
              ),
              const SizedBox(height: 12),
              if (!c.vaultUnlocked) ...[
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _pinController,
                        obscureText: true,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          hintText: s.t(
                            'أدخل الرمز السري (الافتراضي 2026)',
                            'Enter PIN (default 2026)',
                          ),
                          errorText: _pinError,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () {
                        final ok = c.unlockVault(_pinController.text.trim());
                        setState(() {
                          _pinError = ok
                              ? null
                              : s.t('رمز غير صحيح (جرب 2026)', 'Wrong PIN (try 2026)');
                        });
                      },
                      child: Text(s.t('فتح', 'Unlock')),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: () => c.unlockVault('biometric'),
                  icon: const Icon(Icons.fingerprint_rounded),
                  label: Text(
                    s.t(
                      'فتح بالبصمة / FaceID فوراً',
                      'Unlock with Biometrics / FaceID',
                    ),
                  ),
                ),
              ] else ...[
                Row(
                  children: [
                    Text(
                      s.t('مؤقت التدمير الذاتي:', 'Burn-After-Read Timer:'),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 8),
                    for (final m in [5, 10, 60])
                      Padding(
                        padding: const EdgeInsets.only(right: 6),
                        child: ChoiceChip(
                          label: Text('${m}m'),
                          selected: c.defaultBurnMinutes == m,
                          onSelected: (_) => c.setBurnMinutes(m),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                for (final v in c.vaultItems)
                  Material(
                    type: MaterialType.transparency,
                    child: ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(
                        Icons.verified_user_rounded,
                        color: theme.accent,
                      ),
                      title: Text(
                        v.fileName,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: theme.textPrimary,
                        ),
                      ),
                      subtitle: Text(
                        '${v.sizeMb.toStringAsFixed(1)} MB • ${v.addedAt}'
                        '${v.redactedSensitiveData ? " • AI Redacted" : ""}'
                        '${v.burnMinutesRemaining != null ? " • ⏱ ${v.burnMinutesRemaining}m" : ""}',
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.textSecondary,
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 6),
                FilledButton.icon(
                  onPressed: () => c.launchTransfer(
                    fileName: 'Passport_Scan_SmartRedacted.png',
                    totalBytes: 4 * 1024 * 1024,
                    category: 'Stealth Vault Drop',
                    sendToVault: true,
                    burnMinutes: c.defaultBurnMinutes,
                  ),
                  icon: const Icon(Icons.enhanced_encryption_rounded, size: 18),
                  label: Text(
                    s.t(
                      'إرسال ملف مشفر للخزنة (تدمير ذاتي ${c.defaultBurnMinutes} د)',
                      'Send Encrypted Vault File (Burn ${c.defaultBurnMinutes}m)',
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 18),

        // SECTION 2: REMOTE INTERNET DROP (OFF BY DEFAULT - ZERO DATA GUARANTEE)
        Material(
          color: theme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(
              color: c.remoteInternetEnabled ? theme.primary : theme.border,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: c.remoteInternetEnabled,
                onChanged: c.setRemoteInternetEnabled,
                title: Text(
                  s.t(
                    '🌐 النقل عن بُعد عبر الإنترنت (اختياري)',
                    '🌐 Remote Internet Drop (Optional)',
                  ),
                  style: TextStyle(
                    fontWeight: FontWeight.w800,
                    color: theme.textPrimary,
                  ),
                ),
                subtitle: Text(
                  c.remoteInternetEnabled
                      ? s.t(
                          'مفعّل الآن لإرسال ملف لشخص بعيد بكود 6 أرقام أو لكمبيوتر البيت.',
                          'Enabled to send via encrypted 6-digit P2P code or to your Home PC.',
                        )
                      : s.t(
                          'مغلق افتراضياً — 0 MB استهلاك باقة! كل النقل المحلي يعمل بدون إنترنت.',
                          'OFF by default — 0 MB mobile data! All local transfers stay 100% offline.',
                        ),
                  style: TextStyle(
                    fontSize: 12,
                    color: c.remoteInternetEnabled
                        ? theme.primary
                        : theme.success,
                  ),
                ),
              ),
              if (c.remoteInternetEnabled) ...[
                const Divider(),
                const SizedBox(height: 8),
                Center(
                  child: Column(
                    children: [
                      Text(
                        s.t('كود الإرسال المشفر (P2P)', 'Encrypted 6-Digit P2P Code'),
                        style: TextStyle(
                          fontSize: 12,
                          color: theme.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        c.remoteShareCode,
                        style: TextStyle(
                          fontSize: 32,
                          letterSpacing: 6,
                          fontWeight: FontWeight.w900,
                          color: theme.primary,
                        ),
                      ),
                      const SizedBox(height: 10),
                      QrMatrixView(
                        data: 'turbodrop://remote/${c.remoteShareCode}',
                        size: 130,
                      ),
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        onPressed: c.regenerateRemoteCode,
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: Text(s.t('توليد كود جديد', 'New 6-Digit Code')),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _remoteReceiveController,
                        keyboardType: TextInputType.number,
                        decoration: InputDecoration(
                          hintText: s.t(
                            'أدخل كود من 6 أرقام للاستلام...',
                            'Enter 6-digit code to receive...',
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: () => c.launchTransfer(
                        fileName:
                            'Remote_P2P_${_remoteReceiveController.text.isEmpty ? c.remoteShareCode : _remoteReceiveController.text}.zip',
                        totalBytes: 128 * 1024 * 1024,
                        category: 'Remote Internet P2P',
                      ),
                      child: Text(s.t('استلام', 'Receive')),
                    ),
                  ],
                ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}
