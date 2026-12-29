import 'package:material_ui/material_ui.dart';

import '../platform/native_bridge.dart';
import '../widgets/app_icon_image.dart';
import '../state/app_controller.dart';
import 'transfer_radar_screen.dart';

/// Lets the user export selected installed Android apps as verifiable bundles.
class InstalledAppsShareScreen extends StatefulWidget {
  const InstalledAppsShareScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<InstalledAppsShareScreen> createState() =>
      _InstalledAppsShareScreenState();
}

class _InstalledAppsShareScreenState extends State<InstalledAppsShareScreen> {
  List<DeviceFileEntry> _apps = const [];
  final Set<String> _selectedPackages = <String>{};
  bool _loading = true;
  bool _exporting = false;
  String? _error;
  int _exportedCount = 0;

  @override
  void initState() {
    super.initState();
    _loadApps();
  }

  Future<void> _loadApps() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    final apps = await NativePlatformBridge.listInstalledApps();
    if (!mounted) return;
    setState(() {
      _apps = apps
          .where((app) => (app.packageName ?? '').isNotEmpty && app.path.isNotEmpty)
          .toList(growable: false);
      _loading = false;
      if (_apps.isEmpty) {
        _error = widget.controller.s.t(
          'لم يعثر أندرويد على تطبيقات قابلة للتصدير. تحقق من صلاحية عرض التطبيقات.',
          'No exportable installed apps were returned by Android.',
        );
      }
    });
  }

  Future<void> _exportAndSend() async {
    if (_exporting || _selectedPackages.isEmpty) return;
    setState(() {
      _exporting = true;
      _exportedCount = 0;
      _error = null;
    });
    final selected = _apps
        .where((app) => _selectedPackages.contains(app.packageName))
        .toList(growable: false);
    final bundles = <DeviceFileEntry>[];
    final failures = <String>[];

    for (final app in selected) {
      final exported = await NativePlatformBridge.exportInstalledAppBundle(
        app.packageName!,
      );
      if (!exported.ok || exported.path.isEmpty || exported.sizeBytes <= 0) {
        failures.add('${app.name}: ${exported.error ?? 'export failed'}');
      } else {
        bundles.add(
          DeviceFileEntry(
            name: '${app.packageName}.tdapp',
            path: exported.path,
            sizeBytes: exported.sizeBytes,
            dateModifiedSec: DateTime.now().millisecondsSinceEpoch ~/ 1000,
            mimeType: 'application/vnd.turbodrop.app-bundle',
            folder: 'TurboDrop App Bundles',
            isDirectory: false,
            packageName: app.packageName,
            splitApkCount: app.splitApkCount,
            hasObbData: app.hasObbData,
          ),
        );
      }
      if (mounted) setState(() => _exportedCount = bundles.length);
    }

    if (!mounted) return;
    setState(() => _exporting = false);
    if (bundles.isEmpty) {
      setState(() {
        _error = failures.isEmpty
            ? widget.controller.s.t('لم يتم إنشاء أي حزمة.', 'No app bundle was created.')
            : failures.join('\n');
      });
      return;
    }

    if (failures.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            widget.controller.s.t(
              'تم تجهيز ${bundles.length} تطبيق، وتعذر تجهيز ${failures.length}.',
              'Prepared ${bundles.length} app(s); ${failures.length} could not be exported.',
            ),
          ),
        ),
      );
    }

    await Navigator.of(context).push<Object?>(
      MaterialPageRoute<Object?>(
        builder: (_) => TransferRadarScreen(
          controller: widget.controller,
          mode: TransferRadarMode.send,
          filesToSend: bundles,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.controller.s;
    final theme = widget.controller.themeSpec;
    final selectedBytes = _apps
        .where((app) => _selectedPackages.contains(app.packageName))
        .fold<int>(0, (sum, app) => sum + app.sizeBytes);

    return Scaffold(
      appBar: AppBar(
        title: Text(s.t('إرسال التطبيقات المثبتة', 'Send installed apps')),
        actions: [
          IconButton(
            tooltip: s.t('تحديث القائمة', 'Refresh list'),
            onPressed: _loading || _exporting ? null : _loadApps,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _apps.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text(
                  _error ?? s.t('لا توجد تطبيقات.', 'No apps available.'),
                  textAlign: TextAlign.center,
                ),
              ),
            )
          : Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: theme.surface,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: theme.border),
                    ),
                    child: Text(
                      s.t(
                        'اختر التطبيقات التي تريد إرسالها. سيجمع TurboDrop ملف APK الأساسي وكل ملفات split APK وبيانات OBB المتاحة في حزمة واحدة، وويفحص المستقبل سلامة توقيع APK وتطابق بصمات الأجزاء داخل الحزمة. هذا لا يثبت هوية الناشر أو موثوقيته بمفرده؛ تحقّق من المصدر قبل التثبيت.',
                        'Choose apps to send. TurboDrop bundles the base APK, available split APKs and OBB data, and the receiver checks APK signature integrity and signer consistency across bundle parts. This does not independently establish publisher identity or trust; verify the source before installing.',
                      ),
                      style: TextStyle(
                        color: theme.textSecondary,
                        fontSize: 12,
                        height: 1.45,
                      ),
                    ),
                  ),
                ),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      _error!,
                      style: TextStyle(color: theme.danger, fontSize: 11),
                    ),
                  ),
                Expanded(
                  child: ListView.builder(
                    itemCount: _apps.length,
                    itemBuilder: (context, index) {
                      final app = _apps[index];
                      final packageName = app.packageName!;
                      final selected = _selectedPackages.contains(packageName);
                      return CheckboxListTile(
                        value: selected,
                        onChanged: _exporting
                            ? null
                            : (value) {
                                setState(() {
                                  if (value == true) {
                                    _selectedPackages.add(packageName);
                                  } else {
                                    _selectedPackages.remove(packageName);
                                  }
                                });
                              },
                        secondary: AppIconImage(
                          packageName: packageName,
                          apkPath: app.path,
                          size: 46,
                          fallbackColor: theme.primary,
                          backgroundColor:
                              theme.primary.withValues(alpha: 0.12),
                          borderRadius: 12,
                        ),
                        title: Text(
                          app.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w800),
                        ),
                        subtitle: Text(
                          '$packageName\n${app.splitApkCount} APK • ${app.hasObbData ? 'OBB' : 'بدون OBB'} • ${_formatBytes(app.sizeBytes)}',
                          style: TextStyle(fontSize: 10, color: theme.textSecondary),
                        ),
                        isThreeLine: true,
                        controlAffinity: ListTileControlAffinity.leading,
                      );
                    },
                  ),
                ),
                SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                    child: SizedBox(
                      width: double.infinity,
                      child: FilledButton.icon(
                        onPressed: _selectedPackages.isEmpty || _exporting
                            ? null
                            : _exportAndSend,
                        icon: _exporting
                            ? const SizedBox(
                                width: 18,
                                height: 18,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: Colors.white,
                                ),
                              )
                            : const Icon(Icons.send_rounded),
                        label: Text(
                          _exporting
                              ? s.t('تجهيز الحزم... $_exportedCount', 'Preparing bundles... $_exportedCount')
                              : s.t(
                                  'تجهيز وإرسال ${_selectedPackages.length} تطبيق • ${_formatBytes(selectedBytes)}',
                                  'Prepare & send ${_selectedPackages.length} app(s) • ${_formatBytes(selectedBytes)}',
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
