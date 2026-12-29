import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/offline_transport.dart';

PathCapability cap(OfflinePath path, {double? bps, bool available = true}) =>
    PathCapability(
      path: path,
      available: available,
      measuredBytesPerSecond: bps,
    );

void main() {
  final now = DateTime(2026, 12, 28, 10);

  test('advertisement round-trips and carries no secret or speed', () {
    final ad = OfflineAdvertisement(
      deviceFingerprint: 'abc123',
      sessionNonce: 'nonce-1',
      paths: {OfflinePath.wifiDirect, OfflinePath.bluetooth},
      expiresAt: now.add(const Duration(minutes: 2)),
    );
    final decoded = OfflineAdvertisement.decode(ad.encode(), now: now);
    expect(decoded, isNotNull);
    expect(decoded!.deviceFingerprint, 'abc123');
    expect(decoded.paths,
        {OfflinePath.wifiDirect, OfflinePath.bluetooth});
    expect(ad.encode().contains('Mbps'), isFalse);
  });

  test('expired or tampered advertisement is rejected', () {
    final ad = OfflineAdvertisement(
      deviceFingerprint: 'abc123',
      sessionNonce: 'nonce-1',
      paths: {OfflinePath.wifiDirect},
      expiresAt: now.add(const Duration(minutes: 2)),
    );
    final encoded = ad.encode();
    expect(
      OfflineAdvertisement.decode(encoded,
          now: now.add(const Duration(minutes: 3))),
      isNull,
    );
    expect(
      OfflineAdvertisement.decode(
          encoded.replaceFirst('abc123', 'xyz999'),
          now: now),
      isNull,
    );
  });

  test('negotiation picks Wi-Fi Direct and a deterministic owner', () {
    final caps = [
      cap(OfflinePath.wifiDirect),
      cap(OfflinePath.bluetooth),
    ];
    final plan = negotiateOffline(
      localFingerprint: 'bbb',
      remoteFingerprint: 'aaa',
      local: caps,
      remote: caps,
      totalBytes: 500 * 1024 * 1024,
    );
    expect(plan, isNotNull);
    expect(plan!.path, OfflinePath.wifiDirect);
    expect(plan.groupOwnerFingerprint, 'aaa');
    // The other side computes the same owner offline.
    final mirrored = negotiateOffline(
      localFingerprint: 'aaa',
      remoteFingerprint: 'bbb',
      local: caps,
      remote: caps,
      totalBytes: 500 * 1024 * 1024,
    );
    expect(mirrored!.groupOwnerFingerprint, 'aaa');
  });

  test('measured LAN beats unmeasured Wi-Fi Direct', () {
    final caps = [
      cap(OfflinePath.wifiDirect),
      cap(OfflinePath.wifiLan, bps: 40 * 1024 * 1024),
    ];
    final plan = negotiateOffline(
      localFingerprint: 'aaa',
      remoteFingerprint: 'bbb',
      local: caps,
      remote: caps,
      totalBytes: 100 * 1024 * 1024,
    );
    expect(plan!.path, OfflinePath.wifiLan);
  });

  test('bluetooth alone refuses bulk but accepts a small file', () {
    final caps = [cap(OfflinePath.bluetooth)];
    expect(
      negotiateOffline(
        localFingerprint: 'aaa',
        remoteFingerprint: 'bbb',
        local: caps,
        remote: caps,
        totalBytes: 100 * 1024 * 1024,
      ),
      isNull,
    );
    final small = negotiateOffline(
      localFingerprint: 'aaa',
      remoteFingerprint: 'bbb',
      local: caps,
      remote: caps,
      totalBytes: 1024 * 1024,
    );
    expect(small!.path, OfflinePath.bluetooth);
  });

  test('no common path or same device yields no plan', () {
    expect(
      negotiateOffline(
        localFingerprint: 'aaa',
        remoteFingerprint: 'bbb',
        local: [cap(OfflinePath.wifiDirect)],
        remote: [cap(OfflinePath.wifiLan)],
        totalBytes: 10,
      ),
      isNull,
    );
    expect(
      negotiateOffline(
        localFingerprint: 'aaa',
        remoteFingerprint: 'aaa',
        local: [cap(OfflinePath.wifiDirect)],
        remote: [cap(OfflinePath.wifiDirect)],
        totalBytes: 10,
      ),
      isNull,
    );
  });

  test('switcher needs sustained measured wins, not a blip', () {
    final switcher = PathSwitcher(initial: OfflinePath.wifiLan);
    final sample = {
      OfflinePath.wifiLan: 10.0,
      OfflinePath.wifiDirect: 20.0,
    };
    expect(switcher.observe(sample), OfflinePath.wifiLan);
    expect(switcher.observe(sample), OfflinePath.wifiLan);
    expect(switcher.observe(sample), OfflinePath.wifiDirect);
  });

  test('switcher ignores small gains and unmeasured candidates', () {
    final switcher = PathSwitcher(initial: OfflinePath.wifiLan);
    for (var i = 0; i < 5; i++) {
      expect(
        switcher.observe({
          OfflinePath.wifiLan: 10.0,
          OfflinePath.wifiDirect: 11.0,
        }),
        OfflinePath.wifiLan,
      );
    }
    expect(
      switcher.observe({OfflinePath.wifiLan: 10.0}),
      OfflinePath.wifiLan,
    );
  });

  test('failed current path switches immediately to best measured', () {
    final switcher = PathSwitcher(initial: OfflinePath.wifiDirect);
    final path = switcher.observe(
      {
        OfflinePath.wifiLan: 8.0,
        OfflinePath.bluetooth: 0.2,
      },
      failed: {OfflinePath.wifiDirect},
    );
    expect(path, OfflinePath.wifiLan);
  });

  test('capability JSON is strict about bad values', () {
    expect(PathCapability.fromJson({'path': 'nope', 'available': true}),
        isNull);
    expect(
      PathCapability.fromJson(
          {'path': 'wifiLan', 'available': true, 'loss': 2}),
      isNull,
    );
    final ok = PathCapability.fromJson(
        {'path': 'wifiLan', 'available': true, 'bps': 123});
    expect(ok!.measuredBytesPerSecond, 123);
  });
}