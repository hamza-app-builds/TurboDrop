import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/transfer_assistant.dart';

void main() {
  const assistant = TransferAssistant();

  test('no measurements means unknown risk, never invented calm', () {
    final f = assistant.forecast(const LinkConditions());
    expect(f.level, RiskLevel.unknown);
    expect(f.risk, isNull);
    expect(f.confidence, 0);
  });

  test('healthy measured link is low risk with reasons', () {
    final f = assistant.forecast(const LinkConditions(
      rssiDbm: -45,
      rttMs: 12,
      lossRate: 0.001,
      batteryPercent: 90,
      charging: true,
      thermalLevel: 0.2,
    ));
    expect(f.level, RiskLevel.low);
    expect(f.risk, lessThan(0.25));
    expect(f.confidence, greaterThan(0.8));
  });

  test('weak signal, loss and collapsing speed forecast high risk', () {
    final f = assistant.forecast(const LinkConditions(
      rssiDbm: -85,
      lossRate: 0.12,
      throughputSamplesMbps: [80, 60, 30],
      batteryPercent: 10,
      charging: false,
    ));
    expect(f.level, RiskLevel.high);
    expect(f.reasonsAr.length, greaterThanOrEqualTo(3));
    expect(f.adviceAr, isNotEmpty);
  });

  test('exact duplicates by content hash, wasted bytes counted', () {
    final groups = assistant.findDuplicates(const [
      AssistantFile(name: 'a.mp4', bytes: 1000, contentHash: 'h1'),
      AssistantFile(name: 'b.mp4', bytes: 1000, contentHash: 'h1'),
      AssistantFile(name: 'c.mp4', bytes: 500, contentHash: 'h2'),
    ]);
    expect(groups, hasLength(1));
    expect(groups.single.kind, DuplicateKind.exact);
    expect(groups.single.wastedBytes, 1000);
  });

  test('near-identical media by perceptual hash distance', () {
    final groups = assistant.findDuplicates(const [
      AssistantFile(name: 'p1.jpg', bytes: 900, perceptualHash: 0x0),
      AssistantFile(name: 'p2.jpg', bytes: 910, perceptualHash: 0x7),
      AssistantFile(
        name: 'p3.jpg',
        bytes: 920,
        perceptualHash: 0xFFFF0000FFFF0000,
      ),
    ]);
    expect(groups, hasLength(1));
    expect(groups.single.kind, DuplicateKind.nearIdentical);
    expect(groups.single.files, hasLength(2));
  });

  test('same name and size without hash is only a weak signal', () {
    final groups = assistant.findDuplicates(const [
      AssistantFile(name: 'doc.pdf', bytes: 2048),
      AssistantFile(name: 'DOC.pdf', bytes: 2048),
      AssistantFile(name: 'doc.pdf', bytes: 4096),
    ]);
    expect(groups, hasLength(1));
    expect(groups.single.kind, DuplicateKind.sameNameAndSize);
  });

  test('compression suggested for text, not for compressed media', () {
    final text = assistant.compressionFor(
      const AssistantFile(name: 'notes.txt', bytes: 5 * 1024 * 1024),
    );
    expect(text.suggested, isTrue);
    expect(text.estimatedSavingFraction, greaterThan(0.5));

    final video = assistant.compressionFor(
      const AssistantFile(name: 'clip.mp4', bytes: 500 * 1024 * 1024),
    );
    expect(video.suggested, isFalse);
    expect(video.estimatedSavingFraction, 0);

    final tiny = assistant.compressionFor(
      const AssistantFile(name: 'a.txt', bytes: 1024),
    );
    expect(tiny.suggested, isFalse);
  });

  test('pinned and urgent files go first, duplicates last', () {
    final now = DateTime(2026, 12, 28, 12);
    final plan = assistant.plan(
      [
        const AssistantFile(name: 'big.mp4', bytes: 900 * 1024 * 1024),
        const AssistantFile(
          name: 'important.pdf',
          bytes: 300 * 1024,
          pinned: true,
        ),
        AssistantFile(
          name: 'urgent.docx',
          bytes: 2 * 1024 * 1024,
          deadline: now.add(const Duration(hours: 1)),
        ),
        const AssistantFile(
          name: 'copy.mp4',
          bytes: 900 * 1024 * 1024,
          contentHash: 'same',
        ),
        const AssistantFile(
          name: 'orig.mp4',
          bytes: 900 * 1024 * 1024,
          contentHash: 'same',
        ),
      ],
      const LinkConditions(rssiDbm: -50),
      now: now,
    );
    expect(plan.orderedFiles.first.name, 'important.pdf');
    expect(plan.orderedFiles[1].name, 'urgent.docx');
    // Nothing removed: all five files remain in the plan.
    expect(plan.orderedFiles, hasLength(5));
    expect(plan.duplicates, hasLength(1));
    expect(plan.notesAr.join(), contains('دون تأكيدك'));
  });

  test('estimated time only from measured throughput', () {
    final noMeasure = assistant.plan(
      const [AssistantFile(name: 'a.bin', bytes: 1000000)],
      const LinkConditions(),
    );
    expect(noMeasure.estimatedSeconds, isNull);

    final measured = assistant.plan(
      const [AssistantFile(name: 'a.bin', bytes: 12500000)],
      const LinkConditions(throughputSamplesMbps: [90, 100, 110]),
    );
    // 100 Mbit at a 100 Mbps median is about one second.
    expect(measured.estimatedSeconds, closeTo(1, 0.01));
  });

  test('high risk plan notes the reordering honestly', () {
    final plan = assistant.plan(
      const [AssistantFile(name: 'a.mp4', bytes: 1000)],
      const LinkConditions(rssiDbm: -88, lossRate: 0.2),
    );
    expect(plan.forecast.level, RiskLevel.high);
    expect(plan.notesAr.join(), contains('خطر الانقطاع عالٍ'));
  });
}