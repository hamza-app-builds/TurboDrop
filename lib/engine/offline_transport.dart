import 'dart:convert';

/// Point 20: transfer with no network at all.
///
/// This is the protocol layer: compact Bluetooth advertisements, a
/// negotiation that picks a common data path and a deterministic group
/// owner, and a path switcher driven only by measured throughput.
///
/// Honest integration boundary: this file does not itself open Bluetooth,
/// Wi-Fi Direct, or NFC. The platform layer must supply real discovery
/// (BLE scan/advertise, NFC tap), create the Wi-Fi Direct group or LAN
/// socket, bind sockets to that interface so cellular is never used, and
/// feed measured samples back in. Until that binding exists and is tested
/// on two real devices, point 20 is a tested protocol, not a shipped
/// radio feature. No speed is ever invented here: unmeasured paths rank
/// below measured ones and are never advertised with a number.
enum OfflinePath {
  /// Wi-Fi Direct group: the fast no-network data path.
  wifiDirect,

  /// Same local Wi-Fi/LAN when both devices already share one.
  wifiLan,

  /// Bluetooth: discovery/negotiation and tiny files only.
  bluetooth,
}

/// What one device can actually do right now, as reported by the platform.
class PathCapability {
  const PathCapability({
    required this.path,
    required this.available,
    this.measuredBytesPerSecond,
    this.rttMs,
    this.lossRate,
  });

  final OfflinePath path;
  final bool available;

  /// Null until measured on this device pair. Never a marketing number.
  final double? measuredBytesPerSecond;
  final double? rttMs;

  /// 0..1 fraction of lost chunks in the last measurement window.
  final double? lossRate;

  bool get usableForBulk =>
      available && path != OfflinePath.bluetooth;

  Map<String, Object?> toJson() => {
        'path': path.name,
        'available': available,
        if (measuredBytesPerSecond != null)
          'bps': measuredBytesPerSecond,
        if (rttMs != null) 'rttMs': rttMs,
        if (lossRate != null) 'loss': lossRate,
      };

  static PathCapability? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final path = OfflinePath.values
        .where((p) => p.name == raw['path'])
        .firstOrNull;
    if (path == null || raw['available'] is! bool) return null;
    double? num_(Object? v) => v is num && v.isFinite && v >= 0
        ? v.toDouble()
        : null;
    final loss = num_(raw['loss']);
    if (loss != null && loss > 1) return null;
    return PathCapability(
      path: path,
      available: raw['available'] as bool,
      measuredBytesPerSecond: num_(raw['bps']),
      rttMs: num_(raw['rttMs']),
      lossRate: loss,
    );
  }
}

/// Compact advertisement fit for a BLE payload or an NFC handoff.
///
/// Carries no file names, no permanent secret, and no speed claim: a
/// short-lived session nonce, a capability bitmask, and protocol version.
class OfflineAdvertisement {
  const OfflineAdvertisement({
    required this.deviceFingerprint,
    required this.sessionNonce,
    required this.paths,
    required this.expiresAt,
    this.protocolVersion = 1,
  });

  /// Short hash of the device public key, for display/matching only.
  final String deviceFingerprint;

  /// One-time nonce; the pairing ticket itself travels after contact.
  final String sessionNonce;
  final Set<OfflinePath> paths;
  final DateTime expiresAt;
  final int protocolVersion;

  bool isExpired(DateTime now) => !now.isBefore(expiresAt);

  String encode() {
    var mask = 0;
    for (final path in paths) {
      mask |= 1 << path.index;
    }
    final body = [
      protocolVersion,
      deviceFingerprint,
      sessionNonce,
      mask,
      expiresAt.millisecondsSinceEpoch,
    ].join('.');
    return '$body.${_checksum(body)}';
  }

  static OfflineAdvertisement? decode(String raw, {required DateTime now}) {
    final parts = raw.split('.');
    if (parts.length != 6) return null;
    final body = parts.sublist(0, 5).join('.');
    if (parts[5] != _checksum(body)) return null;
    final version = int.tryParse(parts[0]);
    final mask = int.tryParse(parts[3]);
    final expiryMs = int.tryParse(parts[4]);
    if (version == null || mask == null || expiryMs == null) return null;
    if (parts[1].isEmpty || parts[2].isEmpty) return null;
    final paths = <OfflinePath>{
      for (final path in OfflinePath.values)
        if (mask & (1 << path.index) != 0) path,
    };
    if (paths.isEmpty) return null;
    final ad = OfflineAdvertisement(
      deviceFingerprint: parts[1],
      sessionNonce: parts[2],
      paths: paths,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expiryMs),
      protocolVersion: version,
    );
    return ad.isExpired(now) ? null : ad;
  }

  static String _checksum(String body) {
    var hash = 0x811c9dc5;
    for (final byte in utf8.encode(body)) {
      hash ^= byte;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }
}

/// The agreed plan both devices execute after negotiation.
class OfflinePlan {
  const OfflinePlan({
    required this.path,
    required this.groupOwnerFingerprint,
    required this.reasonAr,
  });

  final OfflinePath path;

  /// Deterministic owner: both sides compute the same answer offline.
  final String groupOwnerFingerprint;
  final String reasonAr;
}

/// Picks a common path from both sides' real capabilities.
///
/// Bulk data never rides Bluetooth when a Wi-Fi path is common; Bluetooth
/// alone is accepted only with an explicit small-file reason. Measured
/// throughput outranks path preference, so a measured fast LAN beats an
/// unmeasured Wi-Fi Direct guess.
OfflinePlan? negotiateOffline({
  required String localFingerprint,
  required String remoteFingerprint,
  required List<PathCapability> local,
  required List<PathCapability> remote,
  required int totalBytes,
}) {
  if (localFingerprint.isEmpty ||
      remoteFingerprint.isEmpty ||
      localFingerprint == remoteFingerprint ||
      totalBytes < 0) {
    return null;
  }
  PathCapability? find(List<PathCapability> caps, OfflinePath path) =>
      caps.where((c) => c.path == path && c.available).firstOrNull;

  final common = <(OfflinePath, double?)>[];
  for (final path in OfflinePath.values) {
    final a = find(local, path);
    final b = find(remote, path);
    if (a == null || b == null) continue;
    final speeds = [
      a.measuredBytesPerSecond,
      b.measuredBytesPerSecond,
    ].whereType<double>();
    // The slower measured side bounds the pair; unmeasured stays null.
    common.add((path, speeds.isEmpty ? null : speeds.reduce(
        (x, y) => x < y ? x : y)));
  }
  if (common.isEmpty) return null;

  const preference = [
    OfflinePath.wifiDirect,
    OfflinePath.wifiLan,
    OfflinePath.bluetooth,
  ];
  common.sort((x, y) {
    final xs = x.$2;
    final ys = y.$2;
    if (xs != null && ys != null && xs != ys) return ys.compareTo(xs);
    if ((xs == null) != (ys == null)) return xs == null ? 1 : -1;
    return preference.indexOf(x.$1).compareTo(preference.indexOf(y.$1));
  });

  var chosen = common.first;
  if (chosen.$1 == OfflinePath.bluetooth && totalBytes > 5 * 1024 * 1024) {
    // Refuse to pretend Bluetooth can carry bulk; caller must surface
    // this instead of starting a transfer that will crawl or die.
    return null;
  }
  final owner = localFingerprint.compareTo(remoteFingerprint) < 0
      ? localFingerprint
      : remoteFingerprint;
  return OfflinePlan(
    path: chosen.$1,
    groupOwnerFingerprint: owner,
    reasonAr: switch (chosen.$1) {
      OfflinePath.wifiDirect => 'نقل مباشر بلا شبكة عبر Wi-Fi Direct',
      OfflinePath.wifiLan => 'نفس الشبكة المحلية بسرعة مقاسة',
      OfflinePath.bluetooth => 'بلوتوث لملف صغير فقط',
    },
  );
}

/// Switches paths only on sustained measured evidence, never on a blip.
///
/// A candidate must beat the current path by 25% for three consecutive
/// samples, and switches cool down, so the transfer does not flap. A
/// failed current path switches immediately to the best measured
/// alternative. Unmeasured candidates never trigger a switch.
class PathSwitcher {
  PathSwitcher({required OfflinePath initial, this.cooldownSamples = 5})
      : _current = initial;

  final int cooldownSamples;
  OfflinePath _current;
  OfflinePath? _candidate;
  var _candidateWins = 0;
  var _sinceSwitch = 1 << 30;

  OfflinePath get current => _current;

  /// Feeds one measurement round; returns the path to use now.
  OfflinePath observe(Map<OfflinePath, double> measuredBps,
      {Set<OfflinePath> failed = const {}}) {
    _sinceSwitch++;
    if (failed.contains(_current)) {
      final alternatives = measuredBps.entries
          .where((e) => e.key != _current && !failed.contains(e.key))
          .toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      if (alternatives.isNotEmpty) {
        _switchTo(alternatives.first.key);
      }
      return _current;
    }
    final currentSpeed = measuredBps[_current];
    if (currentSpeed == null || currentSpeed <= 0) return _current;
    final best = measuredBps.entries
        .where((e) => e.key != _current && !failed.contains(e.key))
        .fold<MapEntry<OfflinePath, double>?>(
          null,
          (acc, e) => acc == null || e.value > acc.value ? e : acc,
        );
    if (best == null || best.value < currentSpeed * 1.25) {
      _candidate = null;
      _candidateWins = 0;
      return _current;
    }
    if (_candidate == best.key) {
      _candidateWins++;
    } else {
      _candidate = best.key;
      _candidateWins = 1;
    }
    if (_candidateWins >= 3 && _sinceSwitch >= cooldownSamples) {
      _switchTo(best.key);
    }
    return _current;
  }

  void _switchTo(OfflinePath path) {
    _current = path;
    _candidate = null;
    _candidateWins = 0;
    _sinceSwitch = 0;
  }
}