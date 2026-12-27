import 'package:flutter_test/flutter_test.dart';

import 'package:turbodrop/engine/ai_engine.dart';

void main() {
  group('APK Shield disclosure', () {
    test('does not claim that an APK is safe when no watched permissions exist', () {
      final report = TurboAiEngine.inspectApk(
        appName: 'Example Utility',
        packageName: 'com.example.utility',
        permissions: const [],
      );

      expect(report.verdictAr, contains('ليس فحص برمجيات خبيثة'));
      expect(report.verdictEn, contains('not a malware scan'));
    });

    test('describes flagged permissions as a review, not a malware verdict', () {
      final report = TurboAiEngine.inspectApk(
        appName: 'Example Utility',
        packageName: 'com.example.utility',
        permissions: const ['android.permission.READ_SMS'],
      );

      expect(report.flaggedPermissions, isNotEmpty);
      expect(report.verdictAr, contains('مراجعة الصلاحيات فقط'));
      expect(report.verdictEn, contains('not a malware verdict'));
    });
  });
}
