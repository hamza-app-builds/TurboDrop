import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:turbodrop/platform/native_bridge.dart';
import 'package:turbodrop/screens/file_browser_screen.dart';
import 'package:turbodrop/state/app_controller.dart';

const _internalRoot = '/storage/emulated/0';
const _sdRoot = '/storage/1234-ABCD';

StorageVolume _internal() => const StorageVolume(
  id: 'primary',
  path: _internalRoot,
  kind: StorageVolumeKind.internal,
  state: StorageVolumeState.mounted,
  isPrimary: true,
  totalBytes: 128 * 1024 * 1024 * 1024,
  freeBytes: 40 * 1024 * 1024 * 1024,
  readable: true,
);

StorageVolume _sd({
  StorageVolumeState state = StorageVolumeState.mounted,
}) => StorageVolume(
  id: '1234-ABCD',
  path: _sdRoot,
  kind: StorageVolumeKind.sdCard,
  state: state,
  isRemovable: true,
  totalBytes: state == StorageVolumeState.mounted ? 64 * 1024 * 1024 * 1024 : 0,
  freeBytes: state == StorageVolumeState.mounted ? 20 * 1024 * 1024 * 1024 : 0,
  readable: state == StorageVolumeState.mounted,
);

DeviceFileEntry _dir(String path) => DeviceFileEntry(
  name: path.split('/').last,
  path: path,
  sizeBytes: 0,
  dateModifiedSec: 0,
  mimeType: '',
  folder: '',
  isDirectory: true,
  childCount: 1,
);

DeviceFileEntry _file(String path) => DeviceFileEntry(
  name: path.split('/').last,
  path: path,
  sizeBytes: 2048,
  dateModifiedSec: 0,
  mimeType: 'application/pdf',
  folder: '',
  isDirectory: false,
);

DeviceStorageOverview _overview({
  required bool allFiles,
  required bool media,
}) => DeviceStorageOverview(
  totalBytes: 128 * 1024 * 1024 * 1024,
  usedBytes: 88 * 1024 * 1024 * 1024,
  freeBytes: 40 * 1024 * 1024 * 1024,
  photosCount: 200,
  videosCount: 120,
  audioCount: 50,
  docsCount: 150,
  appsCount: 43,
  // Native contract: hasPermission == browse-capable (all-files), a
  // media-only grant must keep it false.
  hasPermission: allFiles,
  internalRoot: _internalRoot,
  hasAllFilesAccess: allFiles,
  hasMediaPermission: media,
);

/// Mutable fake device: tests flip permission / card state and watch the
/// storage tab react without a real phone.
class _FakeDevice {
  _FakeDevice({required this.volumes, this.allFiles = true, this.media = true});

  List<StorageVolume> volumes;
  bool allFiles;
  bool media;
  int accessRequests = 0;
  int directoryLoads = 0;

  final Map<String, List<DeviceFileEntry>> folders = {
    _internalRoot: [
      _dir('$_internalRoot/Download'),
      _file('$_internalRoot/report.pdf'),
    ],
    '$_internalRoot/Download': [_file('$_internalRoot/Download/inside.pdf')],
    _sdRoot: [_file('$_sdRoot/card-file.pdf')],
  };

  FileBrowserDataSource get source => FileBrowserDataSource(
    loadOverview: () async => _overview(allFiles: allFiles, media: media),
    loadVolumes: () async => volumes,
    loadDirectory: (path) async {
      directoryLoads++;
      if (!allFiles) return const [];
      return folders[path] ?? const [];
    },
    loadMedia: (category, limit) async => const [],
    loadApps: () async => const [],
    requestAccess: () async {
      accessRequests++;
      allFiles = true;
      media = true;
      return true;
    },
  );
}

Future<void> _pumpBrowser(WidgetTester tester, _FakeDevice device) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final controller = AppController(autoStartServer: false);
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: DeviceFileBrowserScreen(
        controller: controller,
        mode: FileBrowserMode.sendFiles,
        initialTabIndex: 5, // مدير الملفات
        dataSource: device.source,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 50));
}

void main() {
  testWidgets('storage tab shows both roots, current path, folders and files; '
      'navigate, search, cross-root select and refresh work', (tester) async {
    final device = _FakeDevice(
      volumes: normalizeStorageVolumes([_sd(), _internal()]),
    );
    await _pumpBrowser(tester, device);

    // Regression: the root-cards Row used CrossAxisAlignment.stretch
    // inside a Column (unbounded height), which threw a layout error
    // and blanked the whole tab below search/filters in release.
    expect(tester.takeException(), isNull);
    expect(find.text('ذاكرة الجهاز'), findsOneWidget);
    expect(find.text('الميموري كارد'), findsOneWidget);
    expect(find.text(_internalRoot), findsOneWidget);
    expect(find.text('Download'), findsOneWidget);
    expect(find.text('report.pdf'), findsOneWidget);

    // Forward into a folder, then back up.
    await tester.tap(find.text('Download'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('$_internalRoot/Download'), findsOneWidget);
    expect(find.text('inside.pdf'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text('report.pdf'), findsOneWidget);

    // Search filters the current folder (folders and files).
    await tester.enterText(find.byType(TextField).first, 'report');
    await tester.pump();
    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.text('Download'), findsNothing);
    await tester.enterText(find.byType(TextField).first, 'zzz-no-match');
    await tester.pump();
    expect(find.textContaining('لا نتائج'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '');
    await tester.pump();

    // Select on device storage, switch root, select on the card too:
    // the selection must survive the switch.
    await tester.tap(find.text('report.pdf'));
    await tester.pump();
    expect(find.textContaining('1 ملف محدد'), findsOneWidget);
    await tester.tap(find.text('الميموري كارد'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.text(_sdRoot), findsOneWidget);
    expect(find.text('card-file.pdf'), findsOneWidget);
    await tester.tap(find.text('card-file.pdf'));
    await tester.pump();
    expect(find.textContaining('2 ملف محدد'), findsOneWidget);

    // Refresh reloads the current folder and picks up new files.
    device.folders[_sdRoot] = [
      _file('$_sdRoot/card-file.pdf'),
      _file('$_sdRoot/new-arrival.pdf'),
    ];
    final loadsBefore = device.directoryLoads;
    await tester.tap(find.byIcon(Icons.refresh_rounded).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 50));
    expect(device.directoryLoads, greaterThan(loadsBefore));
    expect(find.text('new-arrival.pdf'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'media-only permission keeps the all-files banner and grant button; '
    'granting reveals the folders',
    (tester) async {
      final device = _FakeDevice(
        volumes: normalizeStorageVolumes([_internal(), _sd()]),
        allFiles: false,
        media: true, // photos visible, folders not listable
      );
      await _pumpBrowser(tester, device);

      expect(tester.takeException(), isNull);
      // Both root cards stay visible with an honest permission state,
      // never a silently empty tab.
      expect(find.text('ذاكرة الجهاز'), findsOneWidget);
      expect(find.text('الميموري كارد'), findsOneWidget);
      expect(find.textContaining('الصور والوسائط ظاهرة'), findsOneWidget);
      expect(find.text('منح الصلاحية'), findsWidgets);
      expect(find.text('report.pdf'), findsNothing);

      await tester.tap(find.text('منح الصلاحية').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      expect(device.accessRequests, 1);
      expect(find.text('report.pdf'), findsOneWidget);
      expect(find.text('منح الصلاحية'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('absent SD card shows its card and state, device files '
      'still listed', (tester) async {
    final device = _FakeDevice(volumes: normalizeStorageVolumes([_internal()]));
    await _pumpBrowser(tester, device);

    expect(tester.takeException(), isNull);
    expect(find.text('ذاكرة الجهاز'), findsOneWidget);
    expect(find.text('الميموري كارد'), findsOneWidget);
    expect(find.text('لا يوجد كارت ميموري'), findsOneWidget);
    expect(find.text('report.pdf'), findsOneWidget);
  });

  testWidgets('unmounted SD card is shown as not mounted, device files '
      'still listed', (tester) async {
    final device = _FakeDevice(
      volumes: normalizeStorageVolumes([
        _internal(),
        _sd(state: StorageVolumeState.unmounted),
      ]),
    );
    await _pumpBrowser(tester, device);

    expect(tester.takeException(), isNull);
    expect(find.text('الميموري كارد'), findsOneWidget);
    expect(find.textContaining('غير مركّب'), findsWidgets);
    expect(find.text('report.pdf'), findsOneWidget);
  });

  test('Android overview fallback never invents a permission grant', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    // No method-channel handler in tests: the native call fails, and the
    // fallback must report "no access" instead of hiding the banner.
    final overview = await NativePlatformBridge.getStorageOverview();
    expect(overview.hasAllFilesAccess, isFalse);
    expect(overview.hasPermission, isFalse);
    expect(overview.hasMediaPermission, isFalse);
  });
}
