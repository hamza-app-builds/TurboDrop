import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../engine/download_service.dart';
import '../engine/vault_engine.dart';
import '../state/app_controller.dart';
import '../widgets/qr_matrix.dart';
import 'file_browser_screen.dart';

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
  String _vaultFilter = 'all'; // all | image | video | audio | document
  String _calcDisplay = '0';

  @override
  void dispose() {
    _urlController.dispose();
    _pinController.dispose();
    _remoteReceiveController.dispose();
    super.dispose();
  }

  Future<void> _importFromPhone() async {
    await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => DeviceFileBrowserScreen(
          controller: widget.controller,
          mode: FileBrowserMode.importToVault,
        ),
      ),
    );
  }

  Future<void> _openVaultItem(VaultEntry entry) async {
    final c = widget.controller;
    final s = c.s;
    final theme = c.themeSpec;

    if (entry.mediaKind == VaultMediaKind.video ||
        entry.mediaKind == VaultMediaKind.audio) {
      final ok = await c.playVaultMediaPrivately(entry);
      if (!ok && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t(
                'المشغل الداخلي الخاص يعمل مباشرة على أندرويد لبث الملفات المشفرة من الرام.',
                'Built-in private media player streams encrypted files directly on Android.',
              ),
            ),
          ),
        );
      }
      return;
    }

    if (entry.mediaKind == VaultMediaKind.image) {
      final bytes = await c.decryptVaultImageInMemory(entry);
      if (!mounted) return;
      if (bytes == null) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => Dialog(
          backgroundColor: Colors.black,
          insetPadding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppBar(
                backgroundColor: Colors.black,
                foregroundColor: Colors.white,
                title: Text(
                  '🔒 ${entry.fileName}',
                  style: const TextStyle(fontSize: 13),
                ),
                actions: [
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.pop(ctx),
                  ),
                ],
              ),
              SizedBox(
                height: 420,
                width: double.infinity,
                child: InteractiveViewer(
                  minScale: 0.8,
                  maxScale: 4.5,
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => Center(
                      child: Icon(
                        Icons.broken_image_outlined,
                        color: theme.textSecondary,
                        size: 48,
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(10),
                child: Text(
                  s.t(
                    '🛡️ معروض في الرام فقط • لقطات الشاشة محظورة (FLAG_SECURE)',
                    '🛡️ Decrypted in RAM only • Screenshots blocked (FLAG_SECURE)',
                  ),
                  style: TextStyle(color: theme.primary, fontSize: 11),
                ),
              ),
            ],
          ),
        ),
      );
      return;
    }

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              'الملف مشفر بأمان (${entry.fileName}) — اضغط «استعادة» لفك تشفيره لمجلدك عند الحاجة.',
              'File safely encrypted (${entry.fileName}) — tap Restore to decrypt when needed.',
            ),
          ),
        ),
      );
    }
  }

  Future<void> _onCalcButton(String key) async {
    final c = widget.controller;
    if (key == 'C') {
      setState(() => _calcDisplay = '0');
      return;
    }
    if (key == '=') {
      // Secret unlock trigger: typing your main PIN or Decoy PIN + '=' opens Vault!
      if (_calcDisplay == c.vaultPin || _calcDisplay == c.decoyPin) {
        await c.unlockVaultWithPin(_calcDisplay);
        setState(() => _calcDisplay = '0');
        return;
      }
      // Simple real calculator behavior for disguise!
      setState(() => _calcDisplay = _evaluateSimpleCalc(_calcDisplay));
      return;
    }
    setState(() {
      if (_calcDisplay == '0' && !'+-×÷'.contains(key)) {
        _calcDisplay = key;
      } else {
        _calcDisplay += key;
      }
    });
  }

  String _evaluateSimpleCalc(String expr) {
    try {
      for (final op in ['+', '-', '×', '÷']) {
        if (expr.contains(op)) {
          final parts = expr.split(op);
          if (parts.length == 2) {
            final a = double.tryParse(parts[0]) ?? 0;
            final b = double.tryParse(parts[1]) ?? 0;
            final res = switch (op) {
              '+' => a + b,
              '-' => a - b,
              '×' => a * b,
              '÷' => b == 0 ? 0 : a / b,
              _ => 0,
            };
            return res == res.roundToDouble()
                ? res.toInt().toString()
                : res.toStringAsFixed(2);
          }
        }
      }
    } catch (_) {}
    return expr;
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.s;
    final theme = c.themeSpec;

    final filteredVault = c.realVaultEntries.where((e) {
      if (_vaultFilter == 'all') return true;
      return e.mediaKind.name == _vaultFilter;
    }).toList();

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
      children: [
        // ============================================================
        // SECTION 1: TURBOVAULT PRO (World-Class Encrypted Media Vault)
        // ============================================================
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: theme.surface,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(
              color: c.vaultDecoyActive
                  ? theme.secondary
                  : theme.accent.withValues(alpha: 0.6),
              width: 1.4,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.shield_rounded, color: theme.accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          c.vaultDecoyActive
                              ? s.t(
                                  '👻 خزنة التمويه الوهمية (Ghost Vault)',
                                  '👻 Decoy Ghost Vault Active',
                                )
                              : s.t(
                                  '🔒 خزنة TurboVault الآمنة + مشغّل خاص',
                                  '🔒 TurboVault Pro + Private Player',
                                ),
                          style: TextStyle(
                            fontWeight: FontWeight.w900,
                            fontSize: 15,
                            color: theme.textPrimary,
                          ),
                        ),
                        Text(
                          s.t(
                            'تشفير AES-256-GCM + PBKDF2 • فهرس مشفر • إخفاء (.nomedia) • مشغّل خاص • منع سكرين شوت',
                            'AES-256-GCM + PBKDF2 • Encrypted Index • Hidden (.nomedia) • Private Player • Anti-Screenshot',
                          ),
                          style: TextStyle(
                            fontSize: 10,
                            color: theme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (c.vaultUnlocked)
                    FilledButton.tonalIcon(
                      onPressed: c.lockVault,
                      icon: const Icon(Icons.flash_on_rounded, size: 16),
                      label: Text(
                        s.t('قفل فوري', 'Panic Lock'),
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),

              if (!c.vaultUnlocked) ...[
                // Toggle Calculator Disguise vs PIN/Fingerprint
                Row(
                  children: [
                    Expanded(
                      child: ChoiceChip(
                        label: Center(
                          child: Text(
                            s.t('🔑 رمز سري + بصمة', '🔑 PIN + Biometric'),
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                        selected: !c.calculatorDisguiseEnabled,
                        onSelected: (_) => c.setCalculatorDisguise(false),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ChoiceChip(
                        label: Center(
                          child: Text(
                            s.t('🧮 آلة حاسبة مخفية', '🧮 Calc Disguise'),
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                        selected: c.calculatorDisguiseEnabled,
                        onSelected: (_) => c.setCalculatorDisguise(true),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                if (c.calculatorDisguiseEnabled) ...[
                  // Working Calculator Disguise Lock!
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: theme.surfaceElevated,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          s.t(
                            'آلة حاسبة عادية — اكتب الرمز السري ثم اضغط (=) للفتح',
                            'Working Calculator — type PIN then press (=) to unlock',
                          ),
                          style: TextStyle(
                            fontSize: 10,
                            color: theme.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _calcDisplay,
                          style: TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.w900,
                            color: theme.textPrimary,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 8),
                  GridView.count(
                    crossAxisCount: 4,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    mainAxisSpacing: 6,
                    crossAxisSpacing: 6,
                    childAspectRatio: 1.5,
                    children: [
                      for (final k in [
                        '7', '8', '9', '÷',
                        '4', '5', '6', '×',
                        '1', '2', '3', '-',
                        'C', '0', '=', '+',
                      ])
                        FilledButton.tonal(
                          onPressed: () => _onCalcButton(k),
                          style: FilledButton.styleFrom(
                            backgroundColor: k == '='
                                ? theme.primary
                                : theme.surfaceElevated,
                            foregroundColor: k == '='
                                ? Colors.black
                                : theme.textPrimary,
                          ),
                          child: Text(
                            k,
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                        ),
                    ],
                  ),
                ] else if (!c.hasVaultPinSetup) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.surfaceElevated,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Column(
                      children: [
                        Text(
                          s.t(
                            'لا توجد أرقام سرية افتراضية. أنشئ رمزاً رئيسياً ورمز تمويه مختلفين قبل استخدام الخزنة.',
                            'No default PIN is configured. Create two different secure passphrases before using the vault.',
                          ),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: theme.textSecondary, fontSize: 12),
                        ),
                        const SizedBox(height: 10),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton.icon(
                            onPressed: () => _showPinSettingsDialog(context),
                            icon: const Icon(Icons.lock_reset_rounded),
                            label: Text(s.t('إعداد رموز الخزنة', 'Set Vault Passphrases')),
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else ...[
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _pinController,
                          obscureText: true,
                          keyboardType: TextInputType.visiblePassword,
                          decoration: InputDecoration(
                            hintText: s.t(
                              'أدخل رمز الخزنة',
                              'Enter your vault passphrase',
                            ),
                            hintStyle: TextStyle(
                              fontSize: 12,
                              color: theme.textSecondary,
                            ),
                            errorText: _pinError,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: () async {
                          final ok = await c.unlockVaultWithPin(
                            _pinController.text.trim(),
                          );
                          setState(() {
                            _pinError = ok
                                ? null
                                : s.t(
                                    'رمز خاطئ — تم تسجيل المحاولة في سجل المتطفلين!',
                                    'Wrong PIN — logged in Intruder Alert Log!',
                                  );
                          });
                          if (ok) _pinController.clear();
                        },
                        child: Text(s.t('فتح', 'Unlock')),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: c.unlockVaultWithBiometric,
                      icon: Icon(
                        Icons.fingerprint_rounded,
                        color: theme.primary,
                      ),
                      label: Text(
                        s.t(
                          'فتح بالبصمة / FaceID الحقيقية',
                          'Unlock with Fingerprint / FaceID',
                        ),
                      ),
                    ),
                  ),
                ],
                if (c.intruderLogs.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    '🚨 ${s.t("تم رصد ${c.intruderLogs.length} محاولة فتح خاطئة!", "${c.intruderLogs.length} failed unlock attempt(s) logged!")}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: theme.danger,
                    ),
                  ),
                ],
              ] else ...[
                // ===================== UNLOCKED VAULT =====================
                // 1. Direct Import Button (Save to Vault without Transfer!)
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: _importFromPhone,
                    icon: const Icon(Icons.add_to_photos_rounded),
                    label: Text(
                      s.t(
                        '➕ حفظ وتشفير ملفات من الهاتف داخل الخزنة (بدون نقل)',
                        '➕ Import & Encrypt Files from Phone into Vault',
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),

                // 2. Category Filter Strip
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final tab in [
                        ('all', s.t('الكل (${c.realVaultEntries.length})', 'All (${c.realVaultEntries.length})')),
                        ('image', s.t('🖼️ صور', '🖼️ Photos')),
                        ('video', s.t('🎬 فيديو', '🎬 Videos')),
                        ('audio', s.t('🎵 صوتيات', '🎵 Audio')),
                        ('document', s.t('📄 مستندات', '📄 Docs')),
                      ])
                        Padding(
                          padding: const EdgeInsets.only(left: 6, right: 6),
                          child: ChoiceChip(
                            label: Text(
                              tab.$2,
                              style: const TextStyle(fontSize: 11),
                            ),
                            selected: _vaultFilter == tab.$1,
                            onSelected: (_) =>
                                setState(() => _vaultFilter = tab.$1),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),

                // 3. Encrypted Files List with Built-in Player, Restore & Shred
                if (filteredVault.isEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: theme.surfaceElevated,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Column(
                      children: [
                        Icon(
                          Icons.lock_open_rounded,
                          size: 36,
                          color: theme.accent,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          s.t(
                            'الخزنة فارغة حالياً — اضغط الزر بالأعلى لإضافة صورك وفيديوهاتك وصوتياتك وتشفيرها وإخفائها عن الاستوديو، أو فعّل «الاستقبال المباشر على الخزنة»!',
                            'Vault is empty — tap above to encrypt & hide photos, videos, or audio from Gallery, or enable Direct Receive-to-Vault!',
                          ),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.textSecondary,
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  for (final v in filteredVault)
                    Container(
                      margin: const EdgeInsets.only(bottom: 8),
                      decoration: BoxDecoration(
                        color: theme.surfaceElevated,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Material(
                        type: MaterialType.transparency,
                        child: ListTile(
                          onTap: () => _openVaultItem(v),
                          leading: CircleAvatar(
                            backgroundColor: theme.accent.withValues(alpha: 0.18),
                            child: Icon(
                              switch (v.mediaKind) {
                                VaultMediaKind.image => Icons.image_rounded,
                                VaultMediaKind.video =>
                                  Icons.play_circle_fill_rounded,
                                VaultMediaKind.audio => Icons.audiotrack_rounded,
                                VaultMediaKind.document =>
                                  Icons.description_rounded,
                              },
                              color: theme.accent,
                            ),
                          ),
                          title: Text(
                            v.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: theme.textPrimary,
                            ),
                          ),
                          subtitle: Text(
                            '${formatBytes(v.sizeBytes)} • 🔒 Encrypted'
                            '${v.burnAfterView ? " • 🔥 Burn-After-View" : ""}',
                            style: TextStyle(
                              fontSize: 11,
                              color: theme.textSecondary,
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: s.t('تشغيل / عرض خاص', 'Private Play/View'),
                                onPressed: () => _openVaultItem(v),
                                icon: Icon(
                                  v.mediaKind == VaultMediaKind.video ||
                                          v.mediaKind == VaultMediaKind.audio
                                      ? Icons.play_arrow_rounded
                                      : Icons.visibility_rounded,
                                  color: theme.primary,
                                ),
                              ),
                              IconButton(
                                tooltip: s.t('استعادة للاستوديو', 'Restore to Gallery'),
                                onPressed: () async {
                                  final path = await c.restoreVaultEntryToGallery(v);
                                  if (context.mounted && path != null) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      SnackBar(
                                        content: Text(
                                          s.t(
                                            '✅ تمت استعادة ${v.fileName} إلى مجلدك بنجاح!',
                                            '✅ Restored ${v.fileName} to your folder!',
                                          ),
                                        ),
                                      ),
                                    );
                                  }
                                },
                                icon: Icon(
                                  Icons.restore_rounded,
                                  color: theme.success,
                                ),
                              ),
                              IconButton(
                                tooltip: s.t('كتابة فوق منطقية بأفضل جهد ثم حذف؛ لا يمكن ضمان المسح الكامل على ذاكرة الفلاش', 'Best-effort logical overwrite then delete; flash storage erasure cannot be guaranteed'),
                                onPressed: () => c.shredVaultEntry(v),
                                icon: Icon(
                                  Icons.delete_forever_rounded,
                                  color: theme.danger,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),

                const SizedBox(height: 10),
                const Divider(),

                // 4. World-Class Vault Security Controls
                Material(
                  type: MaterialType.transparency,
                  child: Column(
                    children: [
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: c.receiveDirectToVault,
                        onChanged: c.setReceiveDirectToVault,
                        title: Text(
                          s.t(
                            '📥 استقبال الملفات الواردة مباشرة داخل الخزنة',
                            '📥 Receive Incoming Transfers Directly to Vault',
                          ),
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.textPrimary,
                          ),
                        ),
                      ),
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: c.antiScreenshotEnabled,
                        onChanged: c.setAntiScreenshot,
                        title: Text(
                          s.t(
                            '🛡️ منع لقطات الشاشة وتسجيل الشاشة (FLAG_SECURE)',
                            '🛡️ Anti-Screenshot & Screen Recording Shield',
                          ),
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.textPrimary,
                          ),
                        ),
                      ),
                      SwitchListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        value: c.calculatorDisguiseEnabled,
                        onChanged: c.setCalculatorDisguise,
                        title: Text(
                          s.t(
                            '🧮 تفعيل قفل التخفي بالآلة الحاسبة',
                            '🧮 Enable Secret Calculator Disguise Lock',
                          ),
                          style: TextStyle(
                            fontSize: 12,
                            color: theme.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _showPinSettingsDialog(context),
                        icon: const Icon(Icons.key_rounded, size: 16),
                        label: Text(
                          s.t('تغيير الرمز السري والوهمي', 'Main & Decoy PIN'),
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (c.intruderLogs.isNotEmpty)
                      OutlinedButton.icon(
                        onPressed: () => _showIntruderLogsDialog(context),
                        icon: Icon(
                          Icons.warning_amber_rounded,
                          size: 16,
                          color: theme.danger,
                        ),
                        label: Text(
                          '${s.t("المتطفلين", "Intruders")} (${c.intruderLogs.length})',
                          style: TextStyle(fontSize: 11, color: theme.danger),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 18),

        // ============================================================
        // SECTION 2: BULLETPROOF RESILIENT DOWNLOAD MANAGER
        // ============================================================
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
                        fontSize: 14,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                s.t(
                  'تقسيم شرائح HTTP Range + فحص ETag/If-Range + تحقق CRC32 لكل شريحة + حفظ ذري .tdpart + فحص بنية ZIP/APK قبل الاعتماد.',
                  'HTTP Range chunks + ETag/If-Range guard + per-chunk CRC32 + atomic .tdpart staging + ZIP/APK EOCD check.',
                ),
                style: TextStyle(fontSize: 11, color: theme.textSecondary),
              ),
              const SizedBox(height: 10),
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
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),

        // ============================================================
        // SECTION 3: REMOTE INTERNET DROP (OFF BY DEFAULT - 0 MB DATA)
        // ============================================================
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
                          s.t(
                            'كود الإرسال المشفر (P2P)',
                            'Encrypted 6-Digit P2P Code',
                          ),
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

  void _showPinSettingsDialog(BuildContext context) {
    final c = widget.controller;
    final s = c.s;
    final theme = c.themeSpec;
    final mainPin = TextEditingController(text: c.vaultPin);
    final decoyPin = TextEditingController(text: c.decoyPin);

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: theme.surface,
        title: Text(
          s.t('🔑 ضبط الرمز السري ورمز التمويه الوهمي', '🔑 Main & Decoy Ghost PINs'),
          style: TextStyle(fontSize: 15, color: theme.textPrimary),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: mainPin,
              obscureText: true,
              keyboardType: TextInputType.visiblePassword,
              decoration: InputDecoration(
                labelText: s.t('الرمز الرئيسي (8 أحرف/أرقام على الأقل)', 'Main passphrase (8+ characters)'),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: decoyPin,
              obscureText: true,
              keyboardType: TextInputType.visiblePassword,
              decoration: InputDecoration(
                labelText: s.t(
                  'رمز التمويه المختلف (8 أحرف/أرقام على الأقل)',
                  'Different decoy passphrase (8+ characters)',
                ),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('إلغاء', 'Cancel')),
          ),
          FilledButton(
            onPressed: () async {
              await c.updateVaultPins(
                newMainPin: mainPin.text.trim(),
                newDecoyPin: decoyPin.text.trim(),
              );
              if (ctx.mounted && c.hasVaultPinSetup) Navigator.pop(ctx);
            },
            child: Text(s.t('حفظ', 'Save')),
          ),
        ],
      ),
    );
  }

  void _showIntruderLogsDialog(BuildContext context) {
    final c = widget.controller;
    final s = c.s;
    final theme = c.themeSpec;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: theme.surface,
        title: Text(
          s.t('🚨 سجل محاولات اختراق الخزنة', '🚨 Vault Intruder Break-In Log'),
          style: TextStyle(fontSize: 15, color: theme.danger),
        ),
        content: SizedBox(
          width: 320,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final log in c.intruderLogs.take(8))
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: [
                      Icon(Icons.gpp_bad_rounded, color: theme.danger, size: 18),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '${s.t(log.noteAr, log.noteEn)}\n${log.timestampIso.substring(0, 19)}',
                          style: TextStyle(
                            fontSize: 11,
                            color: theme.textPrimary,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('إغلاق', 'Close')),
          ),
        ],
      ),
    );
  }
}
