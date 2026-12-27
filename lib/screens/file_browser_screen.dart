import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../engine/ai_engine.dart';
import '../platform/native_bridge.dart';
import '../state/app_controller.dart';
import '../widgets/file_thumb.dart';
import 'iphone_bridge_screen.dart';
import 'transfer_radar_screen.dart';

enum FileBrowserMode { sendFiles, importToVault, pickDestinationFolder }

class DeviceFileBrowserScreen extends StatefulWidget {
  const DeviceFileBrowserScreen({
    super.key,
    required this.controller,
    required this.mode,
    this.initialTabIndex = 0,
    this.initialDirectory,
    this.returnSelectedOnly = false,
  });

  final AppController controller;
  final FileBrowserMode mode;
  final int initialTabIndex;
  final String? initialDirectory;
  final bool returnSelectedOnly;

  @override
  State<DeviceFileBrowserScreen> createState() =>
      _DeviceFileBrowserScreenState();
}

class _DeviceFileBrowserScreenState extends State<DeviceFileBrowserScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  final TextEditingController _searchController = TextEditingController();

  bool _loading = true;
  bool _hasPermission = false;
  bool _hideOriginalFromGallery = true;
  bool _burnAfterView = false;
  String _searchQuery = '';
  String _aiFilter = 'all'; // all | today | no_screenshots | large

  final Map<String, DeviceFileEntry> _selected = {};

  List<DeviceFileEntry> _photos = [];
  List<DeviceFileEntry> _videos = [];
  List<DeviceFileEntry> _apps = [];
  List<DeviceFileEntry> _audio = [];
  List<DeviceFileEntry> _docs = [];
  List<DeviceFileEntry> _dirEntries = [];

  late String _currentDirPath;
  final List<String> _dirStack = [];

  @override
  void initState() {
    super.initState();
    final isFolderMode = widget.mode == FileBrowserMode.pickDestinationFolder;
    _tabController = TabController(
      length: isFolderMode ? 1 : 6,
      vsync: this,
      initialIndex: isFolderMode ? 0 : widget.initialTabIndex.clamp(0, 5),
    );
    _currentDirPath =
        (widget.initialDirectory != null &&
            widget.initialDirectory!.startsWith('/'))
        ? widget.initialDirectory!
        : widget.controller.capabilities.internalStorageRoot;
    _loadAll();
  }

  @override
  void dispose() {
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadAll() async {
    setState(() => _loading = true);
    await widget.controller.refreshDeviceStorage();
    _hasPermission = widget.controller.storageOverview.hasPermission;

    final dirFuture = NativePlatformBridge.listDirectory(_currentDirPath);
    if (widget.mode == FileBrowserMode.pickDestinationFolder) {
      _dirEntries = await dirFuture;
    } else {
      final results = await Future.wait([
        NativePlatformBridge.listMediaItems('photos', limit: 200),
        NativePlatformBridge.listMediaItems('videos', limit: 120),
        NativePlatformBridge.listInstalledApps(),
        NativePlatformBridge.listMediaItems('audio', limit: 150),
        NativePlatformBridge.listMediaItems('docs', limit: 150),
        dirFuture,
      ]);
      _photos = results[0];
      _videos = results[1];
      _apps = results[2];
      _audio = results[3];
      _docs = results[4];
      _dirEntries = results[5];
    }

    if (mounted) setState(() => _loading = false);
  }

  Future<void> _openDirectory(String path) async {
    _dirStack.add(_currentDirPath);
    _currentDirPath = path;
    setState(() => _loading = true);
    _dirEntries = await NativePlatformBridge.listDirectory(path);
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _navigateUp() async {
    if (_dirStack.isEmpty) return;
    _currentDirPath = _dirStack.removeLast();
    setState(() => _loading = true);
    _dirEntries = await NativePlatformBridge.listDirectory(_currentDirPath);
    if (mounted) setState(() => _loading = false);
  }

  void _toggleSelect(DeviceFileEntry item) {
    if (item.isDirectory) return;
    setState(() {
      if (_selected.containsKey(item.path)) {
        _selected.remove(item.path);
      } else {
        _selected[item.path] = item;
      }
    });
  }

  List<DeviceFileEntry> _applyFilters(List<DeviceFileEntry> list) {
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    return list.where((e) {
      if (_searchQuery.isNotEmpty &&
          !e.name.toLowerCase().contains(_searchQuery.toLowerCase()) &&
          !e.folder.toLowerCase().contains(_searchQuery.toLowerCase())) {
        return false;
      }
      if (_aiFilter == 'today' && e.dateModifiedSec > 0) {
        return (nowSec - e.dateModifiedSec) <= 86400;
      }
      if (_aiFilter == 'no_screenshots') {
        final l = '${e.name} ${e.folder}'.toLowerCase();
        return !l.contains('screenshot') && !l.contains('screen_shot');
      }
      if (_aiFilter == 'large') {
        return e.sizeBytes >= 10 * 1024 * 1024;
      }
      return true;
    }).toList();
  }

  int get _selectedTotalBytes =>
      _selected.values.fold<int>(0, (sum, e) => sum + e.sizeBytes);

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.s;
    final theme = c.themeSpec;
    final isFolderMode = widget.mode == FileBrowserMode.pickDestinationFolder;

    final title = switch (widget.mode) {
      FileBrowserMode.sendFiles => s.t(
        'اختر الملفات للإرسال السريع ⚡',
        'Select Files to Send ⚡',
      ),
      FileBrowserMode.importToVault => s.t(
        'اختر ملفات لحفظها وتشفيرها في الخزنة 🔒',
        'Import & Encrypt Files to Vault 🔒',
      ),
      FileBrowserMode.pickDestinationFolder => s.t(
        'اختر مجلد الحفظ المباشر 📁',
        'Choose Direct Save Folder 📁',
      ),
    };

    return Scaffold(
      appBar: AppBar(
        title: Text(
          title,
          style: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w800,
            color: theme.textPrimary,
          ),
        ),
        actions: [
          IconButton(
            tooltip: s.t('تحديث الملفات', 'Refresh'),
            onPressed: _loadAll,
            icon: Icon(Icons.refresh_rounded, color: theme.primary),
          ),
        ],
        bottom: isFolderMode
            ? null
            : TabBar(
                controller: _tabController,
                isScrollable: true,
                labelColor: theme.primary,
                unselectedLabelColor: theme.textSecondary,
                indicatorColor: theme.primary,
                tabs: [
                  Tab(text: '${s.t("صور", "Photos")} (${_photos.length})'),
                  Tab(text: '${s.t("فيديو", "Videos")} (${_videos.length})'),
                  Tab(text: '${s.t("تطبيقات", "Apps")} (${_apps.length})'),
                  Tab(text: '${s.t("صوتيات", "Audio")} (${_audio.length})'),
                  Tab(text: '${s.t("مستندات", "Docs")} (${_docs.length})'),
                  Tab(text: s.t('مدير الملفات', 'Storage')),
                ],
              ),
      ),
      body: Column(
        children: [
          // Permission banner if Android hasn't granted storage access yet
          if (!_hasPermission)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 10, 12, 4),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: theme.primary.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: theme.primary.withValues(alpha: 0.45)),
              ),
              child: Row(
                children: [
                  Icon(Icons.folder_special_rounded, color: theme.primary),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      s.t(
                        'امنح صلاحية الوصول للملفات والوسائط لعرض جميع صورك وتطبيقاتك ومجلدات الذاكرة الداخلية.',
                        'Grant storage & media permission to browse all your real photos, videos, apps, and folders.',
                      ),
                      style: TextStyle(fontSize: 12, color: theme.textPrimary),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () async {
                      await c.requestStorageAccessAndRefresh();
                      await _loadAll();
                    },
                    child: Text(s.t('منح الصلاحية', 'Allow')),
                  ),
                ],
              ),
            ),

          // Search + AI Smart Filter Chips
          if (!isFolderMode)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
              child: Column(
                children: [
                  TextField(
                    controller: _searchController,
                    onChanged: (v) => setState(() => _searchQuery = v.trim()),
                    decoration: InputDecoration(
                      prefixIcon: Icon(
                        Icons.search_rounded,
                        color: theme.primary,
                      ),
                      hintText: s.t(
                        'ابحث في ملفات موبايلك بالاسم أو المجلد...',
                        'Search your phone files by name or folder...',
                      ),
                      isDense: true,
                    ),
                  ),
                  const SizedBox(height: 8),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (final f in [
                          ('all', s.t('الكل', 'All')),
                          ('today', s.t('✨ ملفات اليوم (AI)', '✨ Today (AI)')),
                          (
                            'no_screenshots',
                            s.t('✨ بدون سكرين شوت', '✨ No Screenshots'),
                          ),
                          ('large', s.t('✨ أكبر من 10MB', '✨ >10MB Large')),
                        ])
                          Padding(
                            padding: const EdgeInsets.only(left: 6, right: 6),
                            child: ChoiceChip(
                              label: Text(
                                f.$2,
                                style: const TextStyle(fontSize: 11),
                              ),
                              selected: _aiFilter == f.$1,
                              onSelected: (_) =>
                                  setState(() => _aiFilter = f.$1),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

          // Main Content
          Expanded(
            child: _loading
                ? Center(
                    child: CircularProgressIndicator(color: theme.primary),
                  )
                : isFolderMode
                ? _buildDirectoryExplorer(theme, s)
                : TabBarView(
                    controller: _tabController,
                    children: [
                      _buildPhotosGrid(theme, s),
                      _buildFileList(_applyFilters(_videos), theme, s, Icons.movie_rounded),
                      _buildAppsList(_applyFilters(_apps), theme, s),
                      _buildFileList(_applyFilters(_audio), theme, s, Icons.music_note_rounded),
                      _buildFileList(_applyFilters(_docs), theme, s, Icons.description_rounded),
                      _buildDirectoryExplorer(theme, s),
                    ],
                  ),
          ),

          // Bottom Action Bar
          if (isFolderMode)
            _buildFolderConfirmBar(theme, s)
          else if (_selected.isNotEmpty)
            _buildSelectionBottomBar(theme, s),
        ],
      ),
    );
  }

  Widget _buildPhotosGrid(dynamic theme, dynamic s) {
    final items = _applyFilters(_photos);
    if (items.isEmpty) {
      return _EmptyHint(
        icon: Icons.photo_library_outlined,
        text: s.t(
          'لا توجد صور معروضة — تأكد من منح صلاحية الوصول للصور ثم اضغط تحديث.',
          'No photos found — grant photo access above and tap refresh.',
        ),
        theme: theme,
      );
    }
    return GridView.builder(
      padding: const EdgeInsets.all(10),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 3,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
      ),
      itemCount: items.length,
      itemBuilder: (ctx, i) {
        final item = items[i];
        final picked = _selected.containsKey(item.path);
        return GestureDetector(
          onTap: () => _toggleSelect(item),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Container(
                decoration: BoxDecoration(
                  color: theme.surface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: picked ? theme.primary : theme.border,
                    width: picked ? 2.4 : 1,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: buildFileThumbnail(
                  item.path,
                  size: 140,
                  fallbackIcon: Icons.image_rounded,
                  color: theme.primary,
                ),
              ),
              Positioned(
                top: 6,
                right: 6,
                child: Container(
                  width: 24,
                  height: 24,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: picked
                        ? theme.primary
                        : Colors.black.withValues(alpha: 0.45),
                    border: Border.all(color: Colors.white, width: 1.5),
                  ),
                  child: picked
                      ? const Icon(Icons.check, size: 15, color: Colors.black)
                      : null,
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  color: Colors.black.withValues(alpha: 0.55),
                  child: Text(
                    formatBytes(item.sizeBytes),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 10,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildFileList(
    List<DeviceFileEntry> items,
    dynamic theme,
    dynamic s,
    IconData icon,
  ) {
    if (items.isEmpty) {
      return _EmptyHint(
        icon: icon,
        text: s.t(
          'لا توجد ملفات في هذا التصنيف حالياً — يمكنك أيضاً فتح تبويب «مدير الملفات» لتصفح كل مجلدات الجهاز.',
          'No files in this category — you can also browse all device folders in Storage tab.',
        ),
        theme: theme,
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: items.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (ctx, i) {
        final item = items[i];
        final picked = _selected.containsKey(item.path);
        return Material(
          color: picked
              ? theme.primary.withValues(alpha: 0.14)
              : theme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: picked ? theme.primary : theme.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: CheckboxListTile(
            value: picked,
            activeColor: theme.primary,
            onChanged: (_) => _toggleSelect(item),
            secondary: Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: theme.surfaceElevated,
                borderRadius: BorderRadius.circular(10),
              ),
              child: item.isImage
                  ? buildFileThumbnail(item.path, size: 44, color: theme.primary)
                  : Icon(icon, color: theme.primary),
            ),
            title: Text(
              item.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: theme.textPrimary,
              ),
            ),
            subtitle: Text(
              '${formatBytes(item.sizeBytes)} • ${item.folder}',
              style: TextStyle(fontSize: 11, color: theme.textSecondary),
            ),
          ),
        );
      },
    );
  }

  Widget _buildAppsList(List<DeviceFileEntry> apps, dynamic theme, dynamic s) {
    if (apps.isEmpty) {
      return _EmptyHint(
        icon: Icons.android_rounded,
        text: s.t(
          'قائمة التطبيقات المثبتة + Split APKs + OBB تظهر هنا مباشرة على هواتف أندرويد.',
          'Installed apps with Split APKs & OBB appear directly on Android devices.',
        ),
        theme: theme,
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.all(12),
      itemCount: apps.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (ctx, i) {
        final app = apps[i];
        final picked = _selected.containsKey(app.path);
        final shield = TurboAiEngine.inspectApk(
          appName: app.name,
          packageName: app.packageName ?? '',
          permissions: app.permissions,
        );
        return Material(
          color: picked
              ? theme.primary.withValues(alpha: 0.14)
              : theme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: picked ? theme.primary : theme.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: CheckboxListTile(
            value: picked,
            activeColor: theme.primary,
            onChanged: (_) => _toggleSelect(app),
            secondary: CircleAvatar(
              backgroundColor:
                  (shield.trustScore >= 80 ? theme.success : theme.danger)
                      .withValues(alpha: 0.16),
              child: Text(
                '${shield.trustScore}',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w900,
                  color: shield.trustScore >= 80 ? theme.success : theme.danger,
                ),
              ),
            ),
            title: Text(
              app.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: theme.textPrimary,
              ),
            ),
            subtitle: Text(
              '${formatBytes(app.sizeBytes)}'
              ' • ${app.splitApkCount > 1 ? "${app.splitApkCount} Split APKs" : "APK"}'
              '${app.hasObbData ? " + OBB 🎮" : ""}',
              style: TextStyle(fontSize: 11, color: theme.textSecondary),
            ),
          ),
        );
      },
    );
  }

  Future<void> _showCreateFolderDialog() async {
    final s = widget.controller.s;
    final theme = widget.controller.themeSpec;
    final nameCtrl = TextEditingController();
    final createdName = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: theme.surface,
        title: Text(
          s.t('➕ إنشاء مجلد جديد للتخزين', '➕ Create New Folder'),
          style: TextStyle(fontSize: 15, color: theme.textPrimary),
        ),
        content: TextField(
          controller: nameCtrl,
          autofocus: true,
          decoration: InputDecoration(
            hintText: s.t('مثال: ملفاتي_المستلمة', 'e.g. Received_Videos'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(s.t('إلغاء', 'Cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, nameCtrl.text.trim()),
            child: Text(s.t('إنشاء وفتح', 'Create')),
          ),
        ],
      ),
    );
    nameCtrl.dispose();
    if (createdName == null || createdName.isEmpty) return;

    final createdPath = await NativePlatformBridge.createDirectory(
      parentPath: _currentDirPath,
      folderName: createdName,
    );
    if (!mounted) return;
    if (createdPath != null) {
      await _openDirectory(createdPath);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              s.t(
                '✅ تم إنشاء المجلد «$createdName» بنجاح!',
                '✅ Created folder "$createdName"!',
              ),
            ),
          ),
        );
      }
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t(
              '⚠️ تعذر إنشاء المجلد — تأكد من منح صلاحية «الوصول لكل الملفات» بالأعلى.',
              '⚠️ Could not create folder — grant All Files Access above first.',
            ),
          ),
        ),
      );
    }
  }

  Widget _buildDirectoryExplorer(dynamic theme, dynamic s) {
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          color: theme.surface,
          child: Row(
            children: [
              if (_dirStack.isNotEmpty)
                IconButton(
                  onPressed: _navigateUp,
                  icon: Icon(Icons.arrow_upward_rounded, color: theme.primary),
                  tooltip: s.t('المجلد الأعلى', 'Up'),
                  visualDensity: VisualDensity.compact,
                ),
              Icon(Icons.folder_open_rounded, color: theme.primary, size: 18),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _currentDirPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: theme.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              FilledButton.tonalIcon(
                onPressed: _showCreateFolderDialog,
                icon: const Icon(Icons.create_new_folder_rounded, size: 16),
                label: Text(
                  s.t('مجلد جديد', 'New Folder'),
                  style: const TextStyle(fontSize: 11),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: _dirEntries.isEmpty
              ? _EmptyHint(
                  icon: Icons.folder_off_outlined,
                  text: s.t(
                    'المجلد فارغ أو يحتاج صلاحية «الوصول لكل الملفات» من الزر بالأعلى.',
                    'Folder is empty or requires All Files Access permission above.',
                  ),
                  theme: theme,
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: _dirEntries.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (ctx, i) {
                    final e = _dirEntries[i];
                    if (e.isDirectory) {
                      return Material(
                        color: theme.surface,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: BorderSide(color: theme.border),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: ListTile(
                          leading: Icon(
                            Icons.folder_rounded,
                            color: theme.primary,
                            size: 28,
                          ),
                          title: Text(
                            e.name,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: theme.textPrimary,
                            ),
                          ),
                          subtitle: Text(
                            '${e.childCount} ${s.t("عنصر", "items")}',
                            style: TextStyle(
                              fontSize: 11,
                              color: theme.textSecondary,
                            ),
                          ),
                          trailing: Icon(
                            Icons.chevron_right_rounded,
                            color: theme.textSecondary,
                          ),
                          onTap: () => _openDirectory(e.path),
                        ),
                      );
                    }
                    if (widget.mode == FileBrowserMode.pickDestinationFolder) {
                      return Material(
                        color: theme.surface.withValues(alpha: 0.6),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: ListTile(
                          dense: true,
                          leading: Icon(
                            Icons.insert_drive_file_outlined,
                            color: theme.textSecondary,
                            size: 18,
                          ),
                          title: Text(
                            e.name,
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.textSecondary,
                            ),
                          ),
                        ),
                      );
                    }
                    final picked = _selected.containsKey(e.path);
                    return Material(
                      color: picked
                          ? theme.primary.withValues(alpha: 0.14)
                          : theme.surface,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(14),
                        side: BorderSide(
                          color: picked ? theme.primary : theme.border,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: CheckboxListTile(
                        value: picked,
                        activeColor: theme.primary,
                        onChanged: (_) => _toggleSelect(e),
                        secondary: e.isImage
                            ? buildFileThumbnail(
                                e.path,
                                size: 40,
                                color: theme.primary,
                              )
                            : Icon(
                                e.isVideo
                                    ? Icons.movie_rounded
                                    : e.isAudio
                                    ? Icons.music_note_rounded
                                    : Icons.insert_drive_file_rounded,
                                color: theme.primary,
                              ),
                        title: Text(
                          e.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: theme.textPrimary,
                          ),
                        ),
                        subtitle: Text(
                          formatBytes(e.sizeBytes),
                          style: TextStyle(
                            fontSize: 11,
                            color: theme.textSecondary,
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildFolderConfirmBar(dynamic theme, dynamic s) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        border: Border(top: BorderSide(color: theme.border)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: () async {
                    await widget.controller.chooseDestinationFolder(
                      _currentDirPath,
                    );
                    if (mounted) Navigator.pop(context, _currentDirPath);
                  },
                  icon: const Icon(Icons.check_circle_rounded),
                  label: Text(
                    s.t(
                      'حفظ الملفات المستلمة في هذا المجلد 📁',
                      'Save Received Files Here 📁',
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          TextButton.icon(
            onPressed: () async {
              await widget.controller.chooseDestinationFolder(null);
              if (mounted) {
                Navigator.pop(context, widget.controller.destinationFolder);
              }
            },
            icon: const Icon(Icons.sd_storage_rounded, size: 16),
            label: Text(
              s.t(
                'أو اختيار مجلد من كارت الميموري (منتقي النظام)',
                'Or pick SD Card folder (System Picker)',
              ),
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSelectionBottomBar(dynamic theme, dynamic s) {
    final c = widget.controller;
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        border: Border(top: BorderSide(color: theme.primary)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text(
                '${_selected.length} ${s.t("ملف محدد", "selected")} • ${formatBytes(_selectedTotalBytes)}',
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  color: theme.textPrimary,
                ),
              ),
              const Spacer(),
              TextButton(
                onPressed: () => setState(() => _selected.clear()),
                child: Text(s.t('إلغاء التحديد', 'Clear')),
              ),
            ],
          ),
          if (widget.mode == FileBrowserMode.importToVault) ...[
            Material(
              type: MaterialType.transparency,
              child: CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: _hideOriginalFromGallery,
                activeColor: theme.primary,
                onChanged: (v) =>
                    setState(() => _hideOriginalFromGallery = v ?? true),
                title: Text(
                  s.t(
                    'إخفاء وحذف النسخة الأصلية من الاستوديو بعد التشفير 🔒',
                    'Hide & remove original from Gallery after encryption 🔒',
                  ),
                  style: TextStyle(fontSize: 12, color: theme.textPrimary),
                ),
              ),
            ),
            Material(
              type: MaterialType.transparency,
              child: CheckboxListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: _burnAfterView,
                activeColor: theme.accent,
                onChanged: (v) => setState(() => _burnAfterView = v ?? false),
                title: Text(
                  s.t(
                    'تدمير ذاتي بعد المشاهدة الأولى (Burn-After-View) 🔥',
                    'Auto-shred after first view (Burn-After-View) 🔥',
                  ),
                  style: TextStyle(fontSize: 12, color: theme.textPrimary),
                ),
              ),
            ),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () async {
                  final imported = await c.importFilesIntoVault(
                    _selected.values.toList(),
                    hideOriginalFromGallery: _hideOriginalFromGallery,
                    burnAfterView: _burnAfterView,
                  );
                  if (mounted) Navigator.pop(context, imported);
                },
                icon: const Icon(Icons.lock_rounded),
                label: Text(
                  s.t(
                    'حفظ وتشفير (${_selected.length}) داخل الخزنة الآن 🔒',
                    'Encrypt & Save (${_selected.length}) to Vault 🔒',
                  ),
                ),
              ),
            ),
          ] else if (widget.returnSelectedOnly) ...[
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () {
                  Navigator.pop(context, _selected.values.toList());
                },
                icon: const Icon(Icons.check_circle_rounded),
                label: Text(
                  s.t(
                    'تأكيد اختيار (${_selected.length}) للآيفون 🍎',
                    'Confirm (${_selected.length}) for iPhone 🍎',
                  ),
                ),
              ),
            ),
          ] else ...[
            Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: () {
                      final picked = _selected.values.toList();
                      Navigator.of(context).pushReplacement<Object?, Object?>(
                        MaterialPageRoute<Object?>(
                          builder: (_) => TransferRadarScreen(
                            controller: c,
                            mode: TransferRadarMode.send,
                            filesToSend: picked,
                            vaultToVault: false,
                          ),
                        ),
                      );
                    },
                    icon: const Icon(Icons.radar_rounded, size: 18),
                    label: Text(
                      s.t(
                        'إرسال (${_selected.length}) ⚡',
                        'Send (${_selected.length}) ⚡',
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                FilledButton.tonalIcon(
                  onPressed: () {
                    final picked = _selected.values.toList();
                    Navigator.of(context).pushReplacement<Object?, Object?>(
                      MaterialPageRoute<Object?>(
                        builder: (_) => IphoneBridgeScreen(
                          controller: c,
                          initialFilesToSend: picked,
                        ),
                      ),
                    );
                  },
                  icon: const Icon(Icons.phone_iphone_rounded, size: 16),
                  label: Text(
                    s.t('آيفون 🍎', 'iPhone 🍎'),
                    style: const TextStyle(fontSize: 11.5),
                  ),
                ),
                const SizedBox(width: 6),
                OutlinedButton(
                  onPressed: () {
                    final picked = _selected.values.toList();
                    Navigator.of(context).pushReplacement<Object?, Object?>(
                      MaterialPageRoute<Object?>(
                        builder: (_) => TransferRadarScreen(
                          controller: c,
                          mode: TransferRadarMode.send,
                          filesToSend: picked,
                          vaultToVault: true,
                        ),
                      ),
                    );
                  },
                  child: Icon(Icons.shield_rounded, color: theme.accent, size: 18),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint({
    required this.icon,
    required this.text,
    required this.theme,
  });

  final IconData icon;
  final String text;
  final dynamic theme;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: theme.textSecondary),
            const SizedBox(height: 12),
            Text(
              text,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: theme.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}
