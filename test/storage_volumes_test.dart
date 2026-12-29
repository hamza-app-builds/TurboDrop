import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/platform/native_bridge.dart';

StorageVolume _internal({
  String path = '/storage/emulated/0',
  StorageVolumeState state = StorageVolumeState.mounted,
  bool readable = true,
  int totalBytes = 128 * 1024 * 1024 * 1024,
  int freeBytes = 40 * 1024 * 1024 * 1024,
}) {
  return StorageVolume(
    id: 'primary',
    path: path,
    kind: StorageVolumeKind.internal,
    state: state,
    isPrimary: true,
    totalBytes: totalBytes,
    freeBytes: freeBytes,
    readable: readable,
  );
}

StorageVolume _sdCard({
  String id = '1234-ABCD',
  String path = '/storage/1234-ABCD',
  StorageVolumeState state = StorageVolumeState.mounted,
  bool readable = true,
  int totalBytes = 64 * 1024 * 1024 * 1024,
  int freeBytes = 20 * 1024 * 1024 * 1024,
}) {
  return StorageVolume(
    id: id,
    path: path,
    kind: StorageVolumeKind.sdCard,
    state: state,
    isRemovable: true,
    totalBytes: totalBytes,
    freeBytes: freeBytes,
    readable: readable,
  );
}

DeviceFileEntry _file(String path) {
  return DeviceFileEntry(
    name: path.split('/').last,
    path: path,
    sizeBytes: 1024,
    dateModifiedSec: 0,
    mimeType: '',
    folder: '',
    isDirectory: false,
  );
}

void main() {
  group('normalizeStorageVolumes', () {
    test('internal storage first, SD card second, both labelled', () {
      // Native order is not trusted: card arrives before primary.
      final volumes = normalizeStorageVolumes([_sdCard(), _internal()]);

      expect(volumes, hasLength(2));
      expect(volumes[0].kind, StorageVolumeKind.internal);
      expect(volumes[0].labelAr, 'ذاكرة الجهاز');
      expect(volumes[0].path, '/storage/emulated/0');
      expect(volumes[0].canBrowse, isTrue);
      expect(volumes[1].kind, StorageVolumeKind.sdCard);
      expect(volumes[1].labelAr, 'الميموري كارد');
      expect(volumes[1].path, '/storage/1234-ABCD');
      expect(volumes[1].freeBytes, greaterThan(0));
      expect(volumes[1].canBrowse, isTrue);
    });

    test('missing SD card becomes an explicit notPresent entry', () {
      final volumes = normalizeStorageVolumes([_internal()]);

      expect(volumes, hasLength(2));
      final card = volumes[1];
      expect(card.kind, StorageVolumeKind.sdCard);
      expect(card.state, StorageVolumeState.notPresent);
      expect(card.isPresent, isFalse);
      expect(card.canBrowse, isFalse);
      expect(card.labelAr, 'الميموري كارد');
    });

    test('no synthetic card when the slot is not requested', () {
      final volumes = normalizeStorageVolumes([
        _internal(),
      ], ensureSdCardSlot: false);
      expect(volumes, hasLength(1));
    });

    test('unmounted card stays visible with its state, not browsable', () {
      final volumes = normalizeStorageVolumes([
        _internal(),
        _sdCard(
          state: StorageVolumeState.unmounted,
          readable: false,
          totalBytes: 0,
          freeBytes: 0,
        ),
      ]);

      expect(volumes, hasLength(2));
      final card = volumes[1];
      expect(card.state, StorageVolumeState.unmounted);
      expect(card.isPresent, isTrue);
      expect(card.isMounted, isFalse);
      expect(card.canBrowse, isFalse);
      // A present-but-unmounted card must not also spawn an absent slot.
      expect(
        volumes.where((v) => v.state == StorageVolumeState.notPresent),
        isEmpty,
      );
    });

    test('duplicate roots are de-duplicated keeping the readable copy', () {
      final volumes = normalizeStorageVolumes([
        _internal(),
        // Same root reported twice (storageVolumes + fallback probe);
        // the stale copy is unreadable and unsized.
        _sdCard(readable: false, totalBytes: 0, freeBytes: 0),
        _sdCard(),
        _internal(),
      ]);

      expect(volumes, hasLength(2));
      expect(volumes[1].readable, isTrue);
      expect(volumes[1].totalBytes, greaterThan(0));
    });

    test('empty native list still yields device storage + absent card', () {
      final volumes = normalizeStorageVolumes(const []);

      expect(volumes, hasLength(2));
      expect(volumes[0].kind, StorageVolumeKind.internal);
      expect(volumes[0].labelAr, 'ذاكرة الجهاز');
      expect(volumes[0].path, '/storage/emulated/0');
      // Unproven root: not claimed readable until listing works.
      expect(volumes[0].readable, isFalse);
      expect(volumes[1].state, StorageVolumeState.notPresent);
    });

    test('card-only native list still gets a device-storage card', () {
      final volumes = normalizeStorageVolumes([_sdCard()]);

      expect(volumes.map((v) => v.kind), [
        StorageVolumeKind.internal,
        StorageVolumeKind.sdCard,
      ]);
    });

    test('two cards are numbered after the first', () {
      final volumes = normalizeStorageVolumes([
        _internal(),
        _sdCard(id: 'AAAA-1111', path: '/storage/AAAA-1111'),
        _sdCard(id: 'BBBB-2222', path: '/storage/BBBB-2222'),
      ]);

      expect(volumes.map((v) => v.labelAr), [
        'ذاكرة الجهاز',
        'الميموري كارد',
        'الميموري كارد 2',
      ]);
    });
  });

  group('StorageVolume.fromNativeMap', () {
    test('parses native volume maps and states', () {
      final card = StorageVolume.fromNativeMap({
        'id': '1234-ABCD',
        'path': '/storage/1234-ABCD',
        'description': 'SD card',
        'isPrimary': false,
        'isRemovable': true,
        'state': 'mounted',
        'totalBytes': 64000000000,
        'freeBytes': 20000000000,
        'readable': true,
      });
      expect(card.kind, StorageVolumeKind.sdCard);
      expect(card.state, StorageVolumeState.mounted);
      expect(card.canBrowse, isTrue);

      final unmounted = StorageVolume.fromNativeMap({
        'id': '1234-ABCD',
        'path': '',
        'isPrimary': false,
        'isRemovable': true,
        'state': 'unmounted',
        'totalBytes': 0,
        'freeBytes': 0,
        'readable': false,
      });
      expect(unmounted.state, StorageVolumeState.unmounted);
      expect(unmounted.canBrowse, isFalse);
    });
  });

  group('classifyDirectoryView', () {
    test('permission denied is distinct from an empty folder', () {
      // Media permission granted but all-files access missing: the
      // native listing comes back empty, yet this is NOT an empty folder.
      expect(
        classifyDirectoryView(
          volume: _internal(readable: false),
          hasAllFilesAccess: false,
          entryCount: 0,
        ),
        DirectoryViewState.permissionDenied,
      );
      expect(
        classifyDirectoryView(
          volume: _internal(),
          hasAllFilesAccess: true,
          entryCount: 0,
        ),
        DirectoryViewState.emptyFolder,
      );
      expect(
        classifyDirectoryView(
          volume: _internal(),
          hasAllFilesAccess: true,
          entryCount: 12,
        ),
        DirectoryViewState.hasEntries,
      );
    });

    test('listed entries are shown even if permission flag is missing', () {
      // A stale/absent all-files flag must not hide files that did
      // list; the banner prompts separately.
      expect(
        classifyDirectoryView(
          volume: _internal(readable: false),
          hasAllFilesAccess: false,
          entryCount: 7,
        ),
        DirectoryViewState.hasEntries,
      );
    });

    test('absent and unmounted cards get their own states', () {
      final absent = normalizeStorageVolumes([_internal()])[1];
      expect(
        classifyDirectoryView(
          volume: absent,
          hasAllFilesAccess: true,
          entryCount: 0,
        ),
        DirectoryViewState.sdCardAbsent,
      );
      expect(
        classifyDirectoryView(
          volume: _sdCard(state: StorageVolumeState.unmounted),
          hasAllFilesAccess: true,
          entryCount: 0,
        ),
        DirectoryViewState.volumeUnmounted,
      );
    });
  });

  group('CrossRootSelection', () {
    test('selection from both roots survives switching roots', () {
      final selection = CrossRootSelection();
      final fromDevice = _file('/storage/emulated/0/Download/report.pdf');
      final fromCard = _file('/storage/1234-ABCD/DCIM/photo.jpg');

      // Pick on device storage, switch root to the card, pick there,
      // switch back: nothing is lost (root switching never clears it).
      expect(selection.toggle(fromDevice), isTrue);
      expect(selection.toggle(fromCard), isTrue);

      expect(selection.length, 2);
      expect(selection.contains(fromDevice.path), isTrue);
      expect(selection.contains(fromCard.path), isTrue);
      expect(selection.totalBytes, 2048);
      expect(
        selection.values.map((e) => e.path),
        containsAll([fromDevice.path, fromCard.path]),
      );

      // Toggling one off leaves the other root's pick intact.
      expect(selection.toggle(fromCard), isFalse);
      expect(selection.length, 1);
      expect(selection.contains(fromDevice.path), isTrue);
    });

    test('directories are never selectable', () {
      final selection = CrossRootSelection();
      const folder = DeviceFileEntry(
        name: 'DCIM',
        path: '/storage/1234-ABCD/DCIM',
        sizeBytes: 0,
        dateModifiedSec: 0,
        mimeType: '',
        folder: '',
        isDirectory: true,
      );
      expect(selection.toggle(folder), isFalse);
      expect(selection.isEmpty, isTrue);
    });
  });
}
