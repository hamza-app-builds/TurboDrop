import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/smart_compression_planner.dart';

const planner = SmartCompressionPlanner();
const bigText = CompressionItem(name: 'notes.txt', bytes: 10 * 1024 * 1024);

MeasuredCompressionCandidate candidate({
  String itemName = 'notes.txt',
  String codecId = 'gzip',
  int level = 6,
  int outputBytes = 2 * 1024 * 1024,
  double compressionMs = 1000,
  bool lossless = true,
  bool verified = true,
}) {
  return MeasuredCompressionCandidate(
    itemName: itemName,
    codecId: codecId,
    level: level,
    outputBytes: outputBytes,
    compressionMs: compressionMs,
    lossless: lossless,
    verifiedRoundTrip: verified,
  );
}

void main() {
  test('already-compressed and tiny items get no trials and skip', () {
    const request = CompressionRequest(items: [
      CompressionItem(name: 'movie.mp4', bytes: 500 * 1024 * 1024),
      CompressionItem(name: 'game.obb', bytes: 900 * 1024 * 1024),
      CompressionItem(name: 'tiny.txt', bytes: 1024),
    ]);
    expect(planner.recommendTrials(request), isEmpty);
    final plan = planner.evaluate(request, const []);
    expect(plan.fullyMeasured, isTrue);
    expect(plan.decisions.every((d) => d.action == CompressionAction.skip),
        isTrue);
    expect(plan.measuredSavedBytes, 0);
  });

  test('trial levels adapt to measured link and user preference', () {
    final slow = planner.recommendTrials(const CompressionRequest(
        items: [bigText], measuredLinkMbps: 5));
    expect(slow.map((t) => t.level), [6, 9]);

    final fast = planner.recommendTrials(const CompressionRequest(
        items: [bigText], measuredLinkMbps: 500));
    expect(fast.map((t) => t.level), [1, 3]);

    final custom = planner.recommendTrials(const CompressionRequest(
      items: [bigText],
      preference: CompressionLevelPreference.custom,
      customLevel: 7,
    ));
    expect(custom.single.level, 7);
  });

  test('heat and low battery cap the level', () {
    final trials = planner.recommendTrials(const CompressionRequest(
      items: [bigText],
      preference: CompressionLevelPreference.maximum,
      thermalLevel: 0.9,
    ));
    expect(trials.map((t) => t.level), [3]);

    final plan = planner.evaluate(
      const CompressionRequest(
          items: [bigText], batteryPercent: 10, charging: false),
      [candidate(level: 9), candidate(level: 3, outputBytes: 3 * 1024 * 1024)],
    );
    expect(plan.decisions.single.level, 3);
  });

  test('unmeasured item promises nothing and blocks the total', () {
    final plan = planner.evaluate(
        const CompressionRequest(items: [bigText]), const []);
    final decision = plan.decisions.single;
    expect(decision.action, CompressionAction.measureFirst);
    expect(decision.measuredOutputBytes, isNull);
    expect(decision.ratio, isNull);
    expect(plan.totalMeasuredOutputBytes, isNull);
    expect(plan.unmeasuredCount, 1);
  });

  test('unverified and unavailable-codec candidates are rejected', () {
    final plan = planner.evaluate(
      const CompressionRequest(items: [bigText]),
      [
        candidate(verified: false),
        candidate(codecId: 'zstd', outputBytes: 1024),
      ],
    );
    expect(plan.decisions.single.action, CompressionAction.measureFirst);
  });

  test('lossy candidate needs explicit consent', () {
    const raw = CompressionItem(name: 'clip.wav', bytes: 50 * 1024 * 1024);
    final lossy = candidate(
        itemName: 'clip.wav', lossless: false, outputBytes: 5 * 1024 * 1024);

    final refused = planner.evaluate(
        const CompressionRequest(items: [raw]), [lossy]);
    expect(refused.decisions.single.action, CompressionAction.measureFirst);

    final allowed = planner.evaluate(
        const CompressionRequest(items: [raw], allowLossy: true), [lossy]);
    expect(allowed.decisions.single.action, CompressionAction.compress);
    expect(allowed.decisions.single.reasonAr, contains('وافق'));
  });

  test('smallest objective picks the smallest measured output', () {
    final plan = planner.evaluate(
      const CompressionRequest(
          items: [bigText], objective: CompressionObjective.smallest),
      [
        candidate(level: 3, outputBytes: 3 * 1024 * 1024, compressionMs: 100),
        candidate(level: 9, outputBytes: 2 * 1024 * 1024, compressionMs: 9000),
      ],
    );
    expect(plan.decisions.single.level, 9);
    expect(plan.measuredSavedBytes, 8 * 1024 * 1024);
  });

  test('fastest-total counts compression time against transfer saving', () {
    // 10MB at 100Mbps transfers in ~800ms uncompressed. Level 9
    // saves more bytes but its 5s CPU time makes it slower overall.
    final plan = planner.evaluate(
      const CompressionRequest(
        items: [bigText],
        objective: CompressionObjective.fastestTotal,
        measuredLinkMbps: 100,
      ),
      [
        candidate(level: 1, outputBytes: 4 * 1024 * 1024, compressionMs: 100),
        candidate(level: 9, outputBytes: 2 * 1024 * 1024, compressionMs: 5000),
      ],
    );
    expect(plan.decisions.single.level, 1);
    expect(plan.decisions.single.estimatedTotalMs, isNotNull);
  });

  test('fastest-total without measured link stays honest', () {
    final plan = planner.evaluate(
      const CompressionRequest(
          items: [bigText], objective: CompressionObjective.fastestTotal),
      [candidate()],
    );
    expect(plan.decisions.single.estimatedTotalMs, isNull);
    expect(plan.notesAr.join(), contains('غير مقاسة'));
  });

  test('target ratio prefers meeting it and reports a miss', () {
    final met = planner.evaluate(
      const CompressionRequest(items: [bigText], targetMaxRatio: 0.3),
      [
        candidate(level: 3, outputBytes: 4 * 1024 * 1024, compressionMs: 10),
        candidate(level: 9, outputBytes: 2 * 1024 * 1024, compressionMs: 9000),
      ],
    );
    expect(met.decisions.single.level, 9);
    expect(met.decisions.single.ratio, lessThanOrEqualTo(0.3));

    final missed = planner.evaluate(
      const CompressionRequest(items: [bigText], targetMaxRatio: 0.1),
      [candidate()],
    );
    expect(missed.notesAr.join(), contains('لم يصل'));
  });

  test('measured saving below the floor skips honestly', () {
    final plan = planner.evaluate(
      const CompressionRequest(items: [bigText]),
      [candidate(outputBytes: (10 * 1024 * 1024 * 0.995).round())],
    );
    expect(plan.decisions.single.action, CompressionAction.skip);
    expect(plan.fullyMeasured, isTrue);
  });

  test('folder aggregate mixes skip and compress decisions', () {
    const request = CompressionRequest(items: [
      CompressionItem(name: 'folder/photo.jpg', bytes: 5 * 1024 * 1024),
      CompressionItem(name: 'folder/data.csv', bytes: 10 * 1024 * 1024),
    ]);
    final plan = planner.evaluate(request, [
      candidate(itemName: 'folder/data.csv', outputBytes: 1024 * 1024),
    ]);
    expect(plan.fullyMeasured, isTrue);
    expect(plan.totalOriginalBytes, 15 * 1024 * 1024);
    expect(plan.totalMeasuredOutputBytes, 6 * 1024 * 1024);
  });

  test('invalid request values are rejected', () {
    expect(
        () => planner.recommendTrials(const CompressionRequest(
            items: [bigText],
            preference: CompressionLevelPreference.custom,
            customLevel: 10)),
        throwsArgumentError);
    expect(
        () => planner.evaluate(
            const CompressionRequest(items: [bigText], targetMaxRatio: 2),
            const []),
        throwsArgumentError);
    expect(
        () => planner.evaluate(
            const CompressionRequest(items: [bigText], measuredLinkMbps: 0),
            const []),
        throwsArgumentError);
  });
}