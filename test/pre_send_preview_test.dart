import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/pre_send_preview.dart';
import 'package:turbodrop/engine/transfer_memory.dart';

void main() {
  const builder = PreSendPreviewBuilder();
  const dest = PreviewDestination(name: 'هاتف حمزة', trusted: true);

  test('empty selection blocks sending', () {
    final p = builder.build(selection: const [], destination: dest);
    expect(p.canSend, isFalse);
    expect(p.fileCount, 0);
    expect(p.notes.any((n) => n.severity == PreviewSeverity.blocker),
        isTrue);
  });

  test('summary by kind, totals and thumbnails', () {
    final p = builder.build(
      selection: const [
        PreviewItem(name: 'a.jpg', bytes: 1000, thumbnailAvailable: true),
        PreviewItem(name: 'b.jpg', bytes: 2000, thumbnailAvailable: true),
        PreviewItem(name: 'c.mp4', bytes: 9000),
      ],
      destination: dest,
    );
    expect(p.canSend, isTrue);
    expect(p.totalBytes, 12000);
    expect(p.effectiveBytes, 12000);
    expect(p.thumbnailsReady, 2);
    expect(p.byKind.first.kind, TransferKind.videos);
    final photos =
        p.byKind.firstWhere((k) => k.kind == TransferKind.photos);
    expect(photos.count, 2);
    expect(photos.bytes, 3000);
  });

  test('excluded items are visible in selection but not sent', () {
    final p = builder.build(
      selection: const [
        PreviewItem(name: 'keep.pdf', bytes: 500),
        PreviewItem(name: 'drop.pdf', bytes: 700, excluded: true),
      ],
      destination: dest,
    );
    expect(p.fileCount, 1);
    expect(p.totalBytes, 500);
  });

  test('measured delta and compression reduce effective size only',
      () {
    final p = builder.build(
      selection: const [
        // Receiver already has 80% -> only 200 cross the wire.
        PreviewItem(name: 'big.zip', bytes: 1000, receiverHasBytes: 800),
        // Measured compression to 300.
        PreviewItem(name: 'doc.txt', bytes: 1000,
            measuredCompressedBytes: 300),
        // No measurement: full size, no invented saving.
        PreviewItem(name: 'raw.bin', bytes: 1000),
      ],
      destination: dest,
    );
    expect(p.totalBytes, 3000);
    expect(p.effectiveBytes, 1500);
    expect(p.savedBytes, 1500);
  });

  test('delta and compression do not stack blindly', () {
    const item = PreviewItem(
      name: 'x.dat',
      bytes: 1000,
      receiverHasBytes: 900, // delta alone -> 100
      measuredCompressedBytes: 400, // compression alone -> 400
    );
    expect(item.effectiveBytes, 100);
  });

  test('file fully on receiver sends nothing and says so', () {
    final p = builder.build(
      selection: const [
        PreviewItem(name: 'same.mp4', bytes: 5000,
            receiverHasBytes: 5000),
      ],
      destination: dest,
    );
    expect(p.effectiveBytes, 0);
    expect(p.notes.any((n) => n.textAr.contains('موجود كاملًا')), isTrue);
  });

  test('known insufficient free space blocks, unknown only warns', () {
    final blocked = builder.build(
      selection: const [PreviewItem(name: 'a.mp4', bytes: 10000)],
      destination: const PreviewDestination(
          name: 'جهاز', freeBytes: 5000, trusted: true),
    );
    expect(blocked.canSend, isFalse);

    final unknown = builder.build(
      selection: const [PreviewItem(name: 'a.mp4', bytes: 10000)],
      destination: dest,
    );
    expect(unknown.canSend, isTrue);
    expect(
        unknown.notes.any((n) =>
            n.severity == PreviewSeverity.warning &&
            n.textAr.contains('غير معروفة')),
        isTrue);
  });

  test('ETA only from measured throughput, with honest slow bound',
      () {
    final unmeasured = builder.build(
      selection: const [PreviewItem(name: 'a.mp4', bytes: 1000000)],
      destination: dest,
    );
    expect(unmeasured.etaSeconds, isNull);

    final measured = builder.build(
      selection: const [PreviewItem(name: 'a.mp4', bytes: 1000000)],
      destination: dest,
      measuredThroughputMbps: const [80, 40, 60],
    );
    // Median 60 Mbps: 8e6 bits / 60e6 = 0.133s; slowest 40 -> 0.2s.
    expect(measured.etaSeconds, closeTo(0.1333, 0.001));
    expect(measured.etaSlowSeconds, closeTo(0.2, 0.001));
  });

  test('duplicates and repeated names are flagged with waste', () {
    final p = builder.build(
      selection: const [
        PreviewItem(name: 'a.jpg', bytes: 1000, contentHash: 'h'),
        PreviewItem(name: 'A.jpg', bytes: 1000, contentHash: 'h'),
      ],
      destination: dest,
    );
    expect(p.duplicateWastedBytes, 1000);
    expect(p.notes.where((n) => n.severity == PreviewSeverity.warning),
        hasLength(greaterThanOrEqualTo(2)));
  });

  test('fingerprint changes when selection or destination changes',
      () {
    const sel = [PreviewItem(name: 'a.jpg', bytes: 100)];
    final p1 = builder.build(selection: sel, destination: dest);
    final p2 = builder.build(selection: sel, destination: dest);
    final p3 = builder.build(
      selection: const [PreviewItem(name: 'a.jpg', bytes: 101)],
      destination: dest,
    );
    final p4 = builder.build(
      selection: sel,
      destination:
          const PreviewDestination(name: 'جهاز آخر', trusted: true),
    );
    expect(p1.fingerprint, p2.fingerprint);
    expect(p1.fingerprint, isNot(p3.fingerprint));
    expect(p1.fingerprint, isNot(p4.fingerprint));
  });

  test('guest and vault destinations are announced in preview', () {
    final p = builder.build(
      selection: const [PreviewItem(name: 'a.pdf', bytes: 10)],
      destination: const PreviewDestination(
          name: 'ضيف', guest: true, vaultMode: true),
    );
    expect(p.notes.any((n) => n.textAr.contains('ضيف مؤقت')), isTrue);
    expect(p.notes.any((n) => n.textAr.contains('الخزنة')), isTrue);
    expect(p.canSend, isTrue);
  });
}