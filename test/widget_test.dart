import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/edition.dart';
import 'package:turbodrop/core/l10n.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/core/themes.dart';
import 'package:turbodrop/engine/ai_engine.dart';
import 'package:turbodrop/engine/turbo_engine.dart';
import 'package:turbodrop/main.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('TurboThemes includes exactly 5 built-in themes', () {
    expect(TurboThemes.all.length, 5);
    expect(
      TurboThemes.all.map((t) => t.id).toSet().length,
      5,
    );
  });

  test('Ultra edition pre-bundles all AI packs; Lite keeps only core installed', () {
    final ultraPacks = buildInitialAiPacks(TurboDropEdition.ultra);
    final litePacks = buildInitialAiPacks(TurboDropEdition.lite);

    expect(ultraPacks.every((p) => p.isInstalled), isTrue);
    expect(litePacks.where((p) => p.isInstalled).length, 1);
    expect(litePacks.first.isCoreBuiltIn, isTrue);
  });

  test('Remote internet drop is OFF by default (0 MB mobile data guarantee)', () {
    final controller = AppController();
    addTearDown(controller.dispose);
    expect(controller.remoteInternetEnabled, isFalse);
    expect(controller.lang, AppLang.ar);
    expect(controller.speedProfile, SpeedProfile.hyperTurbo);
  });

  test('TurboAiEngine flags suspicious utility APK permissions & parses AR commands', () {
    final report = TurboAiEngine.inspectApk(
      appName: 'Flashlight Calc Free',
      packageName: 'com.unknown.calc',
      permissions: ['INTERNET', 'READ_SMS', 'READ_CALL_LOG'],
    );
    expect(report.trustScore, lessThan(60));
    expect(report.flaggedPermissions, contains('READ_SMS'));

    final cmd = TurboAiEngine.parseSmartCommand('انقل الفيديوهات للخزنة السرية');
    expect(cmd.routeToVault, isTrue);
    expect(cmd.enableHyperTurbo, isTrue);
  });

  test('TurboEngine integrity hash and adaptive compression rules work', () {
    final h1 = TurboEngine.computeIntegrityHash('TurboDrop'.codeUnits);
    final h2 = TurboEngine.computeIntegrityHash('TurboDrop'.codeUnits);
    expect(h1, h2);
    expect(TurboEngine.shouldAdaptiveCompress('movie.mp4'), isFalse);
    expect(TurboEngine.shouldAdaptiveCompress('report.pdf'), isTrue);
  });

  testWidgets('TurboDropApp renders Arabic shell and switches language to English', (
    tester,
  ) async {
    await tester.pumpWidget(const TurboDropApp());
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('تربو دروب'), findsOneWidget);

    await tester.tap(find.text('EN'));
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('TurboDrop'), findsOneWidget);
  });
}
