import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:turbodrop/widgets/app_icon_image.dart';

void main() {
  setUp(AppIconImage.clearCacheForTest);

  testWidgets('shows the real app icon bytes when Android returns them', (
    tester,
  ) async {
    // 1x1 transparent PNG.
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=',
    );
    var loads = 0;
    Future<Uint8List?> loader() async {
      loads++;
      return png;
    }

    Widget app() => MaterialApp(
      home: Scaffold(
        body: AppIconImage(
          packageName: 'com.example.real',
          fallbackColor: Colors.blue,
          iconLoader: loader,
        ),
      ),
    );

    await tester.pumpWidget(app());
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(find.byIcon(Icons.android_rounded), findsNothing);

    // Rebuilding the same row reuses the cached future instead of asking
    // Android for the same icon again.
    await tester.pumpWidget(app());
    await tester.pump();
    expect(loads, 1);
  });

  testWidgets('falls back to generic Android glyph when icon is unavailable', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AppIconImage(
            packageName: 'com.example.missing',
            fallbackColor: Colors.blue,
            iconLoader: () async => null,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(Image), findsNothing);
    expect(find.byIcon(Icons.android_rounded), findsOneWidget);
  });
}
