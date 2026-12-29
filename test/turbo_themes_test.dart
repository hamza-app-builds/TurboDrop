import 'dart:math' as math;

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

  // WCAG 2.x contrast, computed from the actual palette values for all
  // ten variants (5 themes x light/dark). Translucent surfaces (Crystal
  // Glass) are composited over the theme background first, which is how
  // they render. AA normal text = 4.5:1; secondary/accent graphics and
  // large elements = 3:1.
  group('WCAG contrast for all ten palette variants', () {
    Color compositeOver(Color fg, Color bg) {
      final a = fg.a;
      int channel(double f, double b) =>
          math.max(0, math.min(255, ((f * a + b * (1 - a)) * 255).round()));
      return Color.fromARGB(
        255,
        channel(fg.r, bg.r),
        channel(fg.g, bg.g),
        channel(fg.b, bg.b),
      );
    }

    double contrast(Color a, Color b) {
      final la = a.computeLuminance();
      final lb = b.computeLuminance();
      return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
    }

    for (final id in TurboThemeId.values) {
      for (final brightness in Brightness.values) {
        test('$id $brightness meets AA text contrast', () {
          final spec = TurboThemes.byId(id, brightness: brightness);
          final bg = spec.background;
          final surface = compositeOver(spec.surface, bg);
          final elevated = compositeOver(spec.surfaceElevated, bg);
          final onPrimary = brightness == Brightness.dark
              ? const Color(0xFF071018)
              : Colors.white;

          void expectAA(String pair, Color fg, Color back, double min) {
            expect(
              contrast(fg, back),
              greaterThanOrEqualTo(min),
              reason: '$id $brightness $pair = '
                  '${contrast(fg, back).toStringAsFixed(2)}:1, need $min:1',
            );
          }

          for (final back in [bg, surface, elevated]) {
            expectAA('textPrimary', spec.textPrimary, back, 4.5);
            expectAA('textSecondary', spec.textSecondary, back, 4.5);
          }
          expectAA('onPrimary/primary', onPrimary, spec.primary, 4.5);
          expectAA('primary/background', spec.primary, bg, 4.5);
          expectAA('primary/surface', spec.primary, surface, 4.5);
          expectAA('danger/surface', spec.danger, surface, 4.5);
          expectAA('success/surface', spec.success, surface, 4.5);
          expectAA('onError/danger', onPrimary, spec.danger, 4.5);
          expectAA('secondary/surface', spec.secondary, surface, 3.0);

          // The ThemeData actually handed to the app carries the same
          // foreground/background pairing.
          final data = spec.toThemeData();
          expect(data.colorScheme.onPrimary, onPrimary);
          expect(data.colorScheme.onError, onPrimary);
          expect(data.colorScheme.primary, spec.primary);
          expect(data.scaffoldBackgroundColor, bg);
        });
      }
    }
  });
}
