import 'dart:collection';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../platform/native_bridge.dart';

typedef AppIconLoader = Future<Uint8List?> Function();

/// Real installed-app / APK icon with a bounded in-memory cache.
///
/// Only visible list rows trigger a load. The generic Android glyph remains
/// the fallback while loading, on non-Android platforms, and whenever Android
/// cannot read an icon.
class AppIconImage extends StatelessWidget {
  const AppIconImage({
    super.key,
    this.packageName,
    this.apkPath,
    this.size = 44,
    required this.fallbackColor,
    this.backgroundColor,
    this.borderRadius = 10,
    this.iconLoader,
  });

  final String? packageName;
  final String? apkPath;
  final double size;
  final Color fallbackColor;
  final Color? backgroundColor;
  final double borderRadius;

  /// Test seam; production uses [NativePlatformBridge.getAppIconBytes].
  final AppIconLoader? iconLoader;

  static final LinkedHashMap<String, Future<Uint8List?>> _cache =
      LinkedHashMap<String, Future<Uint8List?>>();
  static const int _maxCachedIcons = 160;

  static void clearCacheForTest() => _cache.clear();

  Future<Uint8List?> _load() {
    final pkg = packageName?.trim() ?? '';
    final path = apkPath?.trim() ?? '';
    if (pkg.isEmpty && path.isEmpty) return Future<Uint8List?>.value(null);
    final key = pkg.isNotEmpty ? 'pkg:$pkg' : 'apk:$path';
    final cached = _cache.remove(key);
    if (cached != null) {
      _cache[key] = cached; // refresh LRU position
      return cached;
    }
    final future =
        (iconLoader ??
                () => NativePlatformBridge.getAppIconBytes(
                  packageName: pkg.isEmpty ? null : pkg,
                  apkPath: path.isEmpty ? null : path,
                  sizePx: (size * 2).round().clamp(48, 192),
                ))()
            .catchError((Object _) => null);
    _cache[key] = future;
    while (_cache.length > _maxCachedIcons) {
      _cache.remove(_cache.keys.first);
    }
    return future;
  }

  @override
  Widget build(BuildContext context) {
    final fallback = Icon(
      Icons.android_rounded,
      color: fallbackColor,
      size: size * 0.58,
    );
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(borderRadius),
      ),
      clipBehavior: Clip.antiAlias,
      child: FutureBuilder<Uint8List?>(
        future: _load(),
        builder: (context, snapshot) {
          final bytes = snapshot.data;
          if (bytes == null || bytes.isEmpty) return Center(child: fallback);
          return Image.memory(
            bytes,
            width: size,
            height: size,
            fit: BoxFit.cover,
            cacheWidth: (size * 2).round(),
            cacheHeight: (size * 2).round(),
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            errorBuilder: (_, _, _) => Center(child: fallback),
          );
        },
      ),
    );
  }
}
