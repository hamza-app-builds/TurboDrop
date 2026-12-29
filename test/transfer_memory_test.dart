import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/transfer_memory.dart';

void main() {
  final now = DateTime(2026, 12, 28, 21);

  TransferEvent ev(String peer, TransferKind kind, int daysAgo,
          {int hour = 21, bool accepted = true}) =>
      TransferEvent(
        peerId: peer,
        kind: kind,
        bytes: 1024,
        at: DateTime(2026, 12, 28 - daysAgo, hour),
        accepted: accepted,
      );

  test('classifies kinds by extension and bundle uniformity', () {
    expect(kindForFileName('IMG_1.JPG'), TransferKind.photos);
    expect(kindForFileName('game.apk'), TransferKind.apps);
    expect(kindForFileName('noext'), TransferKind.other);
    expect(kindForBundle(['a.jpg', 'b.png']), TransferKind.photos);
    expect(kindForBundle(['a.jpg', 'b.mp4']), TransferKind.mixed);
    expect(kindForBundle(const []), TransferKind.other);
  });

  test('suggests the habitual peer for the same kind with reasons', () {
    final memory = TransferMemory()
      ..record(ev('mom', TransferKind.photos, 1))
      ..record(ev('mom', TransferKind.photos, 2))
      ..record(ev('mom', TransferKind.photos, 3))
      ..record(ev('work', TransferKind.documents, 1));
    final s = memory.suggestDestinations(kind: TransferKind.photos, now: now);
    expect(s.first.peerId, 'mom');
    expect(s.first.confidence, greaterThan(0.5));
    expect(s.first.reasons.join(), contains('نفس النوع'));
    expect(s.first.typicalKinds.first, TransferKind.photos);
  });

  test('disabled memory records nothing and suggests nothing', () {
    final memory = TransferMemory(enabled: false)
      ..record(ev('mom', TransferKind.photos, 0))
      ..record(ev('mom', TransferKind.photos, 0))
      ..record(ev('mom', TransferKind.photos, 0));
    expect(memory.eventCount, 0);
    expect(memory.suggestDestinations(kind: TransferKind.photos, now: now),
        isEmpty);
  });

  test('thin history and rejected transfers never suggest', () {
    final memory = TransferMemory()
      ..record(ev('mom', TransferKind.photos, 0))
      ..record(ev('mom', TransferKind.photos, 0, accepted: false));
    expect(memory.eventCount, 1);
    expect(memory.suggestDestinations(kind: TransferKind.photos, now: now),
        isEmpty);
  });

  test('recent habit beats an older stronger habit (decay)', () {
    final memory = TransferMemory();
    for (var i = 0; i < 6; i++) {
      memory.record(ev('old', TransferKind.videos, 60 + i));
    }
    for (var i = 0; i < 3; i++) {
      memory.record(ev('new', TransferKind.videos, i));
    }
    final s = memory.suggestDestinations(kind: TransferKind.videos, now: now);
    expect(s.first.peerId, 'new');
  });

  test('wipe erases learning; json round-trips without file names', () {
    final memory = TransferMemory()
      ..record(ev('mom', TransferKind.photos, 1))
      ..record(ev('mom', TransferKind.photos, 2))
      ..record(ev('mom', TransferKind.photos, 3));
    final restored = TransferMemory.fromJson(memory.toJson());
    expect(restored.eventCount, 3);
    expect(
        restored
            .suggestDestinations(kind: TransferKind.photos, now: now)
            .first
            .peerId,
        'mom');
    memory.wipe();
    expect(memory.eventCount, 0);
    expect(memory.suggestDestinations(kind: TransferKind.photos, now: now),
        isEmpty);
  });

  test('event cap keeps only the newest events', () {
    final memory =
        TransferMemory(policy: const TransferMemoryPolicy(maxEvents: 5));
    for (var i = 0; i < 8; i++) {
      memory.record(ev('p$i', TransferKind.other, 0));
    }
    expect(memory.eventCount, 5);
    expect(memory.events.first.peerId, 'p3');
  });
}