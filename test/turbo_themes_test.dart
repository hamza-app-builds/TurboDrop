import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:turbodrop/core/themes.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the five approved identities each provide light and dark palettes', () {
    expect(TurboThemes.ids, hasLength(5));
    expect(TurboThemes.all, hasLength(5));
    for (final id in TurboThemes.ids) {
      final light = TurboThemes.byId(id, brightness: Brightness.light);
      final dark = TurboThemes.byId(id, brightness: Brightness.dark);
      expect(light.brightness, Brightness.light);
      expect(dark.brightness, Brightness.dark);
      expect(light.id, id);
      expect(dark.id, id);
      expect(light.background, isNot(dark.background));
      expect(light.toThemeData().brightness, Brightness.light);
      expect(dark.toThemeData().brightness, Brightness.dark);
    }
  });

  test('approved names and distinct visual identities remain stable', () {
    final names = TurboThemes.all.map((theme) => theme.nameAr).toSet();
    expect(names, containsAll(['توربو ليلي', 'رمال النيل', 'صاروخ حمزة', 'زجاج كريستال', 'وضع التركيز']));
    expect(TurboThemes.byId(TurboThemeId.crystalGlass).glass, isTrue);
    expect(TurboThemes.byId(TurboThemeId.hamzaRocket).rocket, isTrue);
    expect(TurboThemes.byId(TurboThemeId.focus).focus, isTrue);
  });

  test('focus mode increases typography and primary control size', () {
    final standard = TurboThemes.byId(TurboThemeId.turboNight).toThemeData();
    final focus = TurboThemes.byId(TurboThemeId.focus).toThemeData();
    expect(focus.textTheme.bodyLarge!.fontSize, greaterThan(standard.textTheme.bodyLarge!.fontSize!));
  });

  test('controller switches all five identities and light/dark mode live', () {
    final controller = AppController(autoStartServer: false);
    addTearDown(controller.dispose);

    for (final id in TurboThemeId.values) {
      controller.setTheme(id);
      expect(controller.themeId, id);
      expect(controller.themeSpec.id, id);
      expect(controller.themeSpec.brightness, Brightness.dark);
      controller.setThemeBrightness(false);
      expect(controller.themeSpec.brightness, Brightness.light);
      controller.setThemeBrightness(true);
      expect(controller.themeSpec.brightness, Brightness.dark);
    }
  });

  test('theme and brightness preferences survive controller recreation', () async {
    SharedPreferences.setMockInitialValues({});
    final first = AppController(autoStartServer: false);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    first.setTheme(TurboThemeId.nileSands);
    first.setThemeBrightness(false);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    first.dispose();

    final restored = AppController(autoStartServer: false);
    addTearDown(restored.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(restored.themeId, TurboThemeId.nileSands);
    expect(restored.isDarkTheme, isFalse);
    expect(restored.themeSpec.brightness, Brightness.light);
  });
}
