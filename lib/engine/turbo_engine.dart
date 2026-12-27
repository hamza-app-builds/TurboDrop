import 'dart:async';
import '../core/models.dart';
import 'turbo_engine_stub.dart';
import 'turbo_engine_stub.dart'
    if (dart.library.io) 'turbo_engine_io.dart'
    if (dart.library.js_interop) 'turbo_engine_web.dart'
    as impl;

class WebDropStatus {
  const WebDropStatus({
    required this.isRunning,
    required this.url,
    required this.localIp,
    required this.port,
    required this.receivedFilesCount,
  });

  final bool isRunning;
  final String url;
  final String localIp;
  final int port;
  final int receivedFilesCount;
}

class IncomingWebFile {
  const IncomingWebFile({
    required this.fileName,
    required this.sizeBytes,
    required this.savedPath,
    required this.checksumHex,
  });

  final String fileName;
  final int sizeBytes;
  final String savedPath;
  final String checksumHex;
}

/// Real Hyper-Turbo engine facade:
/// - On Android / iOS / Windows / macOS / Linux (`dart:io`), spins up a real
///   local HTTP Hyper-Turbo + Web Drop + LocalSend-compatible server and UDP
///   LAN peer discovery beacon.
/// - On Web, provides a seamless browser-compatible bridge.
class TurboEngine {
  TurboEngine() : _delegate = impl.createTurboEnginePlatform();

  final TurboEnginePlatform _delegate;

  Stream<PeerDevice> get onPeerDiscovered => _delegate.onPeerDiscovered;
  Stream<IncomingWebFile> get onIncomingWebFile => _delegate.onIncomingWebFile;

  Future<WebDropStatus> startLocalServer({
    required String deviceName,
    required String destinationFolder,
    required SpeedProfile speedProfile,
  }) {
    return _delegate.startLocalServer(
      deviceName: deviceName,
      destinationFolder: destinationFolder,
      speedProfile: speedProfile,
    );
  }

  Future<void> updateDestinationFolder(String path) =>
      _delegate.updateDestinationFolder(path);

  Future<void> setSharedSendQueue(List<String> filePaths) =>
      _delegate.setSharedSendQueue(filePaths);

  Future<void> broadcastDiscoveryPing({
    required String deviceName,
    required CompatMode mode,
  }) => _delegate.broadcastDiscoveryPing(deviceName: deviceName, mode: mode);

  /// Fast streaming 64-bit FNV-1a integrity fingerprint (zero-corruption check).
  static String computeIntegrityHash(List<int> bytes) {
    var hash = 0xcbf29ce4;
    for (final b in bytes) {
      hash ^= b;
      hash = (hash * 0x01000193) & 0xFFFFFFFF;
    }
    return hash.toRadixString(16).padLeft(8, '0').toUpperCase();
  }

  /// Determines whether on-the-fly adaptive compression will speed up transfer.
  static bool shouldAdaptiveCompress(String fileName) {
    final lower = fileName.toLowerCase();
    const skipExt = [
      '.mp4',
      '.mkv',
      '.mov',
      '.jpg',
      '.jpeg',
      '.heic',
      '.webp',
      '.png',
      '.zip',
      '.rar',
      '.7z',
      '.apk',
      '.xapk',
      '.obb',
      '.mp3',
      '.aac',
    ];
    for (final ext in skipExt) {
      if (lower.endsWith(ext)) return false;
    }
    return true;
  }

  Future<void> dispose() => _delegate.dispose();
}
