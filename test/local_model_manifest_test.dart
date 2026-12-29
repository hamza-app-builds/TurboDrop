import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('pinned Arabic Tesseract model is present in the packaged Flutter asset bundle', () async {
    final manifest = jsonDecode(
      await rootBundle.loadString('assets/tessdata_config.json'),
    ) as Map<String, dynamic>;
    final files = (manifest['files'] as List<dynamic>)
        .map((value) => value.toString())
        .toList(growable: false);

    expect(files, contains('ara.traineddata'));
    final model = await rootBundle.load('assets/tessdata/ara.traineddata');
    expect(model.lengthInBytes, 1432056);
    expect(model.lengthInBytes, greaterThan(1024 * 1024));
  });
}
