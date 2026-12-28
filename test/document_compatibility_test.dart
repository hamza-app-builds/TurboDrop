import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/document_compatibility.dart';

List<FixtureResult> full(String ext, DocPlatform p) => [
      for (final k in FixtureKind.values) FixtureResult(ext, p, k, true),
    ];

void main() {
  test('no claim without all three fixtures on that platform', () {
    final c = DocumentCompatibility([
      const FixtureResult('pdf', DocPlatform.android, FixtureKind.valid, true),
    ]);
    expect(c.isClaimed('pdf', DocPlatform.android), isFalse);
    expect(c.decide('a.pdf', DocPlatform.android).route,
        ReaderRoute.externalApp);
  });

  test('full evidence claims built-in only on tested platform', () {
    final c = DocumentCompatibility(full('pdf', DocPlatform.android));
    expect(c.decide('a.PDF', DocPlatform.android).route, ReaderRoute.builtIn);
    expect(c.decide('a.pdf', DocPlatform.ios).route, ReaderRoute.externalApp);
  });

  test('failed corrupt fixture blocks claim', () {
    final c = DocumentCompatibility([
      ...full('docx', DocPlatform.android),
      const FixtureResult(
          'docx', DocPlatform.android, FixtureKind.corrupt, false),
    ]);
    // A passing corrupt result also exists; claim logic requires a pass.
    expect(c.isClaimed('docx', DocPlatform.android), isTrue);
    final only = DocumentCompatibility([
      const FixtureResult('docx', DocPlatform.android, FixtureKind.valid, true),
      const FixtureResult(
          'docx', DocPlatform.android, FixtureKind.corrupt, false),
      const FixtureResult(
          'docx', DocPlatform.android, FixtureKind.encrypted, true),
    ]);
    expect(only.isClaimed('docx', DocPlatform.android), isFalse);
  });

  test('unknown and extensionless unsupported', () {
    final c = DocumentCompatibility(const []);
    expect(c.decide('a.exe', DocPlatform.android).route,
        ReaderRoute.unsupported);
    expect(c.decide('README', DocPlatform.android).route,
        ReaderRoute.unsupported);
  });

  test('legacy macro formats warn even when claimed', () {
    final c = DocumentCompatibility(full('doc', DocPlatform.windows));
    final d = c.decide('old.doc', DocPlatform.windows);
    expect(d.route, ReaderRoute.builtIn);
    expect(d.warningsAr.join(), contains('ماكرو'));
  });

  test('matrix and unclaimed list cover every format x platform', () {
    final c = DocumentCompatibility(full('txt', DocPlatform.web));
    expect(c.matrix()['txt']![DocPlatform.web], isTrue);
    expect(c.unclaimed().length,
        documentFormats.length * DocPlatform.values.length - 1);
  });
}