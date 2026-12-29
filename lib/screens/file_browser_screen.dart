import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../engine/ai_engine.dart';
import '../platform/native_bridge.dart';
import '../state/app_controller.dart';
import '../widgets/app_icon_image.dart';
import '../widgets/file_thumb.dart';
import 'iphone_bridge_screen.dart';
import 'transfer_radar_screen.dart';

enum FileBrowserMode { sendFiles, importToVault, pickDestinationFolder }

/// Data seam for the file browser. Production uses [FileBrowserDataSource.native]
/// (controller + platform channel); widget tests inject a fake so the
/// storage tab can be exercised without a device.
class FileBrowserDataSource {
  const FileBrowserDataSource({
    required this.loadOverview,
    required this.loadVolumes,
    required this.loadDirectory,
    required this.loadMedia,
    required this.loadApps,
    required this.requestAccess,
  });

  factory FileBrowserDataSource.native(AppController controller) {
    return FileBrowserDataSource(
      loadOverview: () async {
        await controller.refreshDeviceStorage();
        return controller.storageOverview;
      },
      loadVolumes: NativePlatformBridge.listStorageVolumes,
      loadDirectory: NativePlatformBridge.listDirectory,
      loadMedia: (category, limit) =>
          NativePlatformBridge.listMediaItems(category, limit: limit),
      loadApps: NativePlatformBridge.listInstalledApps,
      requestAccess: controller.requestStorageAccessAndRefresh,
    );
  }

  final Future<DeviceStorageOverview> Function() loadOverview;
  final Future<List<StorageVolume>> Function() loadVolumes;
  final Future<List<DeviceFileEntry>> Function(String path) loadDirectory;
  final Future<List<DeviceFileEntry>> Function(String category, int limit)
  loadMedia;
  final Future<List<DeviceFileEntry>> Function() loadApps;
  final Future<bool> Function() requestAccess;
}

class DeviceFileBrowserScreen extends StatefulWidget {
  const DeviceFileBrowserScreen({
    super.key,
    required this.controller,
    required this.mode,
    this.initialTabIndex = 0,
    this.initialDirectory,
    this.returnSelectedOnly = false,
    this.dataSource,
  });

  final AppController controller;
  final FileBrowserMode mode;
  final int initialTabIndex;
  final String? initialDirectory;
  final bool returnSelectedOnly;

  /// Test seam; null in production (native bridge via [controller]).
  final FileBrowserDataSource? dataSource;

  @override
  State<DeviceFileBrowserScreen> createState() =>
      _DeviceFileBrowserScreenState();
}

class _DeviceFileBrowserScreenState extends State<DeviceFileBrowserScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final TabController _tabController;
  final TextEditingController _searchController = TextEditingController();

  bool _loading = true;
  bool _dirLoading = false;
  bool _dirLoadFailed = false;

  /// All-files access (browse-capable). Media permission alone does not
  /// make directory listing work on Android 11+, so the two are tracked
  /// separately and the banner keys off all-files access only.
  bool _hasAllFilesAccess = false;
  bool _hasMediaPermission = false;
  bool _hideOriginalFromGallery = true;
  bool _burnAfterView = false;
  String _searchQuery = '';
  String _aiFilter = 'all'; // all | today | no_screenshots | large

  /// Keyed by absolute path; survives switching storage roots so files
  /// can be picked from device storage and the SD card together.
  final CrossRootSelection _selected = CrossRootSelection();

  List<StorageVolume> _volumes = [];
  StorageVolume? _activeVolume;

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
    WidgetsBinding.instance.addObserver(this);
    _loadAll();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tabController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Returning from the all-files-access settings screen (or inserting
    // / removing an SD card while away) must refresh roots, permission
    // state and the current folder without reopening the browser.
    if (state == AppLifecycleState.resumed) {
      _refreshStorageRoots();
    }
  }

  FileBrowserDataSource get _data =>
      widget.dataSource ?? FileBrowserDataSource.native(widget.controller);

  void _applyPermissionState(DeviceStorageOverview overview) {
    // All-files access only. OR-ing a generic permission flag here is
    // how a media-only grant could hide the banner while every folder
    // listed empty on Android 11+.
    _hasAllFilesAccess = overview.hasAllFilesAccess;
    _hasMediaPermission = overview.hasMediaPermission;
  }

  void _syncActiveVolumeWithCurrentDir() {
    StorageVolume? match;
    final active = _activeVolume;
    if (active != null && active.id.isNotEmpty) {
      match = _volumes.where((v) => v.id == active.id).firstOrNull;
    }
    if (match == null) {
      for (final volume in _volumes) {
        if (volume.path.isNotEmpty &&
            _currentDirPath.startsWith(volume.path) &&
            (match == null || volume.path.length > match.path.length)) {
          match = volume;
        }
      }
    }
    match ??=
        _volumes.where((v) => v.isPrimary).firstOrNull ?? _volumes.firstOrNull;
    _activeVolume = match;
  }

  /// Loads one folder, recording failure instead of letting it look
  /// like a genuinely empty folder.
  Future<List<DeviceFileEntry>> _loadDirectory(String path) async {
    try {
      final entries = await _data.loadDirectory(path);
      _dirLoadFailed = false;
      return entries;
    } catch (_) {
      _dirLoadFailed = true;
      return const [];
    }
  }

  Future<void> _refreshStorageRoots() async {
    try {
      final overview = await _data.loadOverview();
      final volumes = await _data.loadVolumes();
      if (!mounted) return;
      setState(() {
        _volumes = volumes;
        _applyPermissionState(overview);
        _syncActiveVolumeWithCurrentDir();
        // Card removed while browsing it: fall back to a mounted root
        // instead of showing a dead path as an empty folder.
        final insideMounted = _volumes.any(
          (v) =>
              v.isMounted &&
              v.path.isNotEmpty &&
              _currentDirPath.startsWith(v.path),
        );
        if (!insideMounted &&
            _activeVolume != null &&
            _activeVolume!.isMounted &&
            _activeVolume!.path.isNotEmpty) {
          _dirStack.clear();
          _currentDirPath = _activeVolume!.path;
        }
      });
    } catch (_) {
      _dirLoadFailed = true;
    }
    final entries = await _loadDirectory(_currentDirPath);
    if (mounted) setState(() => _dirEntries = entries);
  }

  Future<void> _grantStorageAccess() async {
    await _data.requestAccess();
    await _loadAll();
  }

  /// Switches the explorer root (device storage <-> SD card), resetting
  /// the navigation stack. The current selection is kept on purpose.
  Future<void> _switchRoot(StorageVolume volume) async {
    if (!volume.isPresent || !volume.isMounted || volume.path.isEmpty) {
      return;
    }
    _activeVolume = volume;
    _dirStack.clear();
    _currentDirPath = volume.path;
    setState(() => _dirLoading = true);
    _dirEntries = await _loadDirectory(volume.path);
    if (mounted) setState(() => _dirLoading = false);
  }

  Future<void> _loadAll() async {
    setState(() => _loading = true);
    try {
      await _loadAllInner();
    } catch (_) {
      _dirLoadFailed = true;
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _loadAllInner() async {
    _applyPermissionState(await _data.loadOverview());
    _volumes = await _data.loadVolumes();
    _syncActiveVolumeWithCurrentDir();

    final dirFuture = _loadDirectory(_currentDirPath);
    if (widget.mode == FileBrowserMode.pickDestinationFolder) {
      _dirEntries = await dirFuture;
    } else {
      final results = await Future.wait([
        _data.loadMedia('photos', 200),
        _data.loadMedia('videos', 120),
        _data.loadApps(),
        _data.loadMedia('audio', 150),
        _data.loadMedia('docs', 150),
        dirFuture,
      ]);
      _photos = results[0];
      _videos = results[1];
      _apps = results[2];
      _audio = results[3];
      _docs = results[4];
      _dirEntries = results[5];
    }
  }

  Future<void> _openDirectory(String path) async {
    _dirStack.add(_currentDirPath);
    _currentDirPath = path;
    setState(() => _dirLoading = true);
    _dirEntries = await _loadDirectory(path);
    if (mounted) setState(() => _dirLoading = false);
  }

  Future<void> _navigateUp() async {
    if (_dirStack.isEmpty) return;
    _currentDirPath = _dirStack.removeLast();
    setState(() => _dirLoading = true);
    _dirEntries = await _loadDirectory(_currentDirPath);
    if (mounted) setState(() => _dirLoading = false);
  }

  void _toggleSelect(DeviceFileEntry item) {
    setState(() => _selected.toggle(item));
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

  int get _selectedTotalBytes => _selected.totalBytes;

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

    return PopScope(
      canPop: _dirStack.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _dirStack.isNotEmpty) _navigateUp();
      },
      child: Scaffold(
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
            // Permission banner while all-files access is missing. A
            // media-only grant must not hide it: folders would list empty.
            if (!_hasAllFilesAccess)
              Container(
                width: double.infinity,
                margin: const EdgeInsets.fromLTRB(12, 10, 12, 4),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.primary.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color: theme.primary.withValues(alpha: 0.45),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.folder_special_rounded, color: theme.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        _hasMediaPermission
                            ? s.t(
                                'الصور والوسائط ظاهرة، لكن تصفح مجلدات ذاكرة الجهاز والميموري كارد يحتاج صلاحية «الوصول لكل الملفات».',
                                'Photos & media are visible, but browsing device-storage and SD-card folders needs All Files Access.',
                              )
                            : s.t(
                                'امنح صلاحية «الوصول لكل الملفات» والوسائط لتصفح مجلدات ذاكرة الجهاز والميموري كارد وكل ملفاتك.',
                                'Grant All Files Access & media permission to browse device-storage and SD-card folders and all your files.',
                              ),
                        style: TextStyle(
                          fontSize: 12,
                          color: theme.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _grantStorageAccess,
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
                            (
                              'today',
                              s.t('✨ ملفات اليوم (AI)', '✨ Today (AI)'),
                            ),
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
                        _buildFileList(
                          _applyFilters(_videos),
                          theme,
                          s,
                          Icons.movie_rounded,
                        ),
                        _buildAppsList(_applyFilters(_apps), theme, s),
                        _buildFileList(
                          _applyFilters(_audio),
                          theme,
                          s,
                          Icons.music_note_rounded,
                        ),
                        _buildFileList(
                          _applyFilters(_docs),
                          theme,
                          s,
                          Icons.description_rounded,
                        ),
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
        final picked = _selected.contains(item.path);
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
        final picked = _selected.contains(item.path);
        return Material(
          color: picked ? theme.primary.withValues(alpha: 0.14) : theme.surface,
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
                  ? buildFileThumbnail(
                      item.path,
                      size: 44,
                      color: theme.primary,
                    )
                  : (item.packageName?.isNotEmpty == true ||
                        item.name.toLowerCase().endsWith('.apk'))
                  ? AppIconImage(
                      packageName: item.packageName,
                      apkPath: item.path,
                      size: 44,
                      fallbackColor: theme.primary,
                    )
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
        final picked = _selected.contains(app.path);
        final shield = TurboAiEngine.inspectApk(
          appName: app.name,
          packageName: app.packageName ?? '',
          permissions: app.permissions,
        );
        return Material(
          color: picked ? theme.primary.withValues(alpha: 0.14) : theme.surface,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: picked ? theme.primary : theme.border),
          ),
          clipBehavior: Clip.antiAlias,
          child: CheckboxListTile(
            value: picked,
            activeColor: theme.primary,
            onChanged: (_) => _toggleSelect(app),
            secondary: Stack(
              clipBehavior: Clip.none,
              children: [
                AppIconImage(
                  packageName: app.packageName,
                  apkPath: app.path,
                  size: 46,
                  fallbackColor: theme.primary,
                  backgroundColor: theme.surfaceElevated,
                  borderRadius: 12,
                ),
                PositionedDirectional(
                  end: -5,
                  bottom: -5,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: shield.trustScore >= 80
                          ? theme.success
                          : theme.danger,
                      borderRadius: BorderRadius.circular(99),
                      border: Border.all(color: theme.surface, width: 1.5),
                    ),
                    child: Text(
                      '${shield.trustScore}',
                      style: const TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w900,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ],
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

  String _volumeStateText(StorageVolume volume, dynamic s) {
    return switch (volume.state) {
      StorageVolumeState.notPresent => s.t(
        'لا يوجد كارت ميموري',
        'No SD card inserted',
      ),
      StorageVolumeState.unmounted ||
      StorageVolumeState.removed ||
      StorageVolumeState.badRemoval => s.t(
        'غير مركّب — ركّب الكارت من إعدادات التخزين',
        'Not mounted — mount it in storage settings',
      ),
      StorageVolumeState.checking => s.t('جاري فحص الكارت…', 'Checking card…'),
      StorageVolumeState.ejecting => s.t('جاري إخراج الكارت…', 'Ejecting…'),
      StorageVolumeState.shared => s.t(
        'الكارت مستخدم من الكمبيوتر',
        'Card in use by computer',
      ),
      StorageVolumeState.mounted || StorageVolumeState.mountedReadOnly =>
        volume.totalBytes > 0
            ? s.t(
                'متاح ${formatBytes(volume.freeBytes)} من ${formatBytes(volume.totalBytes)}',
                '${formatBytes(volume.freeBytes)} free of ${formatBytes(volume.totalBytes)}',
              )
            : s.t('مركّب', 'Mounted'),
      StorageVolumeState.unknown => s.t('حالة غير معروفة', 'Unknown state'),
    };
  }

  Widget _buildStorageRootCards(dynamic theme, dynamic s) {
    // Always show device storage + SD card (or its honest absent
    // state), even if the native volume list came back empty.
    final volumes = _volumes.isEmpty
        ? normalizeStorageVolumes(const [])
        : _volumes;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      // IntrinsicHeight is load-bearing: this Row sits in a Column, so
      // CrossAxisAlignment.stretch without a bounded height throws
      // "BoxConstraints forces an infinite height" and blanks the
      // whole storage tab in release builds.
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final volume in volumes) ...[
              Expanded(child: _buildStorageRootCard(volume, theme, s)),
              if (volume != volumes.last) const SizedBox(width: 8),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildStorageRootCard(StorageVolume volume, dynamic theme, dynamic s) {
    final isActive =
        _activeVolume != null &&
        volume.path.isNotEmpty &&
        volume.path == _activeVolume!.path;
    final openable =
        volume.isPresent && volume.isMounted && volume.path.isNotEmpty;
    final needsPermission = openable && !_hasAllFilesAccess;
    return Material(
      color: isActive ? theme.primary.withValues(alpha: 0.14) : theme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: isActive ? theme.primary : theme.border,
          width: isActive ? 1.8 : 1,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          if (openable) {
            _switchRoot(volume);
          } else {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  '${s.t(volume.labelAr, volume.labelEn)}: '
                  '${_volumeStateText(volume, s)}',
                ),
              ),
            );
          }
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(
                    volume.kind == StorageVolumeKind.internal
                        ? Icons.smartphone_rounded
                        : Icons.sd_card_rounded,
                    size: 20,
                    color: openable ? theme.primary : theme.textSecondary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      s.t(volume.labelAr, volume.labelEn),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: openable
                            ? theme.textPrimary
                            : theme.textSecondary,
                      ),
                    ),
                  ),
                  if (isActive)
                    Icon(
                      Icons.check_circle_rounded,
                      size: 16,
                      color: theme.primary,
                    ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                needsPermission
                    ? s.t(
                        'يحتاج صلاحية «الوصول لكل الملفات»',
                        'Needs All Files Access',
                      )
                    : _volumeStateText(volume, s),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: theme.textSecondary),
              ),
              if (volume.isMounted && volume.totalBytes > 0) ...[
                const SizedBox(height: 6),
                LinearProgressIndicator(
                  value: volume.usedRatio,
                  minHeight: 4,
                  color: theme.primary,
                  backgroundColor: theme.border,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDirectoryExplorer(dynamic theme, dynamic s) {
    final viewState = classifyDirectoryView(
      volume: _activeVolume,
      hasAllFilesAccess: _hasAllFilesAccess,
      entryCount: _dirEntries.length,
    );
    // Search applies inside the current folder too, not only to the
    // media category tabs.
    final visibleEntries = _searchQuery.isEmpty
        ? _dirEntries
        : _dirEntries
              .where(
                (e) =>
                    e.name.toLowerCase().contains(_searchQuery.toLowerCase()),
              )
              .toList();
    return Column(
      children: [
        _buildStorageRootCards(theme, s),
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
              IconButton(
                onPressed: _refreshStorageRoots,
                icon: Icon(Icons.refresh_rounded, color: theme.primary),
                tooltip: s.t('تحديث', 'Refresh'),
                visualDensity: VisualDensity.compact,
              ),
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
          child: _dirLoading
              ? Center(child: CircularProgressIndicator(color: theme.primary))
              : _dirLoadFailed && _dirEntries.isEmpty
              ? _EmptyHint(
                  icon: Icons.error_outline_rounded,
                  text: s.t(
                    'تعذر قراءة هذا المجلد — اضغط تحديث للمحاولة مرة أخرى.',
                    'Could not read this folder — tap refresh to retry.',
                  ),
                  theme: theme,
                  actionLabel: s.t('تحديث', 'Refresh'),
                  onAction: _refreshStorageRoots,
                )
              : viewState == DirectoryViewState.permissionDenied
              ? _EmptyHint(
                  icon: Icons.lock_outline_rounded,
                  text: s.t(
                    'صلاحية «الوصول لكل الملفات» غير ممنوحة، فلا يمكن عرض مجلدات ذاكرة الجهاز أو الميموري كارد.',
                    'All Files Access is not granted, so device-storage and SD-card folders cannot be listed.',
                  ),
                  theme: theme,
                  actionLabel: s.t('منح الصلاحية', 'Grant Access'),
                  onAction: _grantStorageAccess,
                )
              : viewState == DirectoryViewState.sdCardAbsent
              ? _EmptyHint(
                  icon: Icons.sd_card_outlined,
                  text: s.t(
                    'لا يوجد كارت ميموري مركّب في الجهاز.',
                    'No SD card is inserted in this device.',
                  ),
                  theme: theme,
                )
              : viewState == DirectoryViewState.volumeUnmounted
              ? _EmptyHint(
                  icon: Icons.sd_card_alert_outlined,
                  text: s.t(
                    'الكارت موجود لكنه غير مركّب — ركّبه من إعدادات التخزين ثم اضغط تحديث.',
                    'The card is present but not mounted — mount it in storage settings, then refresh.',
                  ),
                  theme: theme,
                  actionLabel: s.t('تحديث', 'Refresh'),
                  onAction: _refreshStorageRoots,
                )
              : visibleEntries.isEmpty && _searchQuery.isNotEmpty
              ? _EmptyHint(
                  icon: Icons.search_off_rounded,
                  text: s.t(
                    'لا نتائج لبحث «$_searchQuery» في هذا المجلد.',
                    'No results for "$_searchQuery" in this folder.',
                  ),
                  theme: theme,
                  actionLabel: s.t('مسح البحث', 'Clear Search'),
                  onAction: () => setState(() {
                    _searchController.clear();
                    _searchQuery = '';
                  }),
                )
              : _dirEntries.isEmpty
              ? _EmptyHint(
                  icon: Icons.folder_off_outlined,
                  text: s.t('المجلد فارغ.', 'This folder is empty.'),
                  theme: theme,
                )
              : ListView.separated(
                  padding: const EdgeInsets.all(12),
                  itemCount: visibleEntries.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (ctx, i) {
                    final e = visibleEntries[i];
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
                    final picked = _selected.contains(e.path);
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
                    _selected.values,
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
                  Navigator.pop(context, _selected.values);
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
                      final picked = _selected.values;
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
                    final picked = _selected.values;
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
                    final picked = _selected.values;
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
                  child: Icon(
                    Icons.shield_rounded,
                    color: theme.accent,
                    size: 18,
                  ),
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
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String text;
  final dynamic theme;
  final String? actionLabel;
  final VoidCallback? onAction;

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
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: 14),
              FilledButton(onPressed: onAction, child: Text(actionLabel!)),
            ],
          ],
        ),
      ),
    );
  }
}
