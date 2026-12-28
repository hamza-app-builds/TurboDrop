import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/engine/ai_engine.dart';
import 'package:turbodrop/state/app_controller.dart';

void main() {
  group('Unavailable media conversion controls', () {
    test('HEIC/MOV conversion remains disabled until implemented', () {
      final controller = AppController(autoStartServer: false);
      addTearDown(controller.dispose);

      expect(controller.aiSmartTranscodeEnabled, isFalse);
      controller.setAiSmartTranscode(true);
      expect(controller.aiSmartTranscodeEnabled, isFalse);
    });

    test('perceptual video shrink remains disabled until implemented', () {
      final controller = AppController(autoStartServer: false);
      addTearDown(controller.dispose);

      expect(controller.aiSmartShrinkOptional, isFalse);
      controller.setAiSmartShrinkOptional(true);
      expect(controller.aiSmartShrinkOptional, isFalse);
    });
  });

  test('link tuner does not invent a measured speed when no peer is available', () {
    final result = TurboAiEngine.tuneForLink(
      profile: SpeedProfile.hyperTurbo,
      peer: null,
      isManySmallFiles: false,
    );
    expect(result.predictedSpeedMBps, 0);
    expect(result.optimalStreams, 20);
    expect(result.diagnosisAr, contains('لم تُقَس سرعة'));
  });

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

  test('AI pack manifest declares only implemented heuristics and bundled Arabic OCR', () {
    final manifestFile = File('assets/ai_packs/manifest.json');
    expect(manifestFile.existsSync(), isTrue);
    final manifest = jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
    expect(manifest['engine'], 'TurboDrop On-Device Tools');

    final packs = (manifest['packs'] as List<dynamic>)
        .cast<Map<String, dynamic>>();
    final modules = packs
        .expand((pack) => (pack['modules'] as List<dynamic>).cast<String>())
        .toSet();

    expect(modules, containsAll([
      'auto_tuner',
      'link_medic',
      'apk_permission_review',
      'command_routing',
      'ocr_ar',
    ]));
    expect(modules, isNot(contains('face_pick')));
    expect(modules, isNot(contains('doc_summarizer')));
    expect(modules, isNot(contains('local_stt')));
    expect(modules, isNot(contains('offline_translate')));

    final ocrPack = packs.singleWhere((pack) => pack['id'] == 'vision_pack');
    expect(ocrPack['modelBacked'], isTrue);
    expect(ocrPack['languages'], ['ara']);
    expect(File(ocrPack['modelFile'] as String).existsSync(), isTrue);
    expect(ocrPack['maxImageBytes'], 20 * 1024 * 1024);
  });
}
