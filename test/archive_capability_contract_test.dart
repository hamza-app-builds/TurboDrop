import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('RAR capability is extraction-only and ZIP creation is explicit', () {
    final archive = File('lib/engine/archive_manager_io.dart').readAsStringSync();
    final screen = File('lib/screens/file_center_screen.dart').readAsStringSync();

    expect(archive, contains('RAR is read/extract-only'));
    expect(archive, contains('static Future<String> createZip'));
    expect(archive, isNot(contains('createRar')));
    expect(screen, contains('إنشاء RAR غير مدعوم'));
    expect(screen, contains('RAR creation is not supported'));
  });
}
