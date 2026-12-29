import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// TD-030/TD-029: the quality gate is machine-checkable, not prose.
/// This test runs in the CI `verify` job, so a register edit that
/// drops a defect, duplicates an ID, closes an item without closure
/// evidence, un-names a workflow step, or removes a platform checksum
/// fails the build instead of being rediscovered by audit.
void main() {
  final register = File('docs/DEFECT_REGISTER.md').readAsStringSync();
  final qualityGate = File('docs/QUALITY_GATE.md').readAsStringSync();
  final workflow =
      File('.github/workflows/build-all-platforms.yml').readAsStringSync();
  final prTemplate =
      File('.github/pull_request_template.md').readAsStringSync();

  test('defect register IDs are complete, unique, and statused', () {
    final sectionPattern = RegExp(r'^### (TD-\d+) —', multiLine: true);
    final matches = sectionPattern.allMatches(register).toList();
    final ids = matches.map((m) => m.group(1)!).toList();

    final expected = <String>{
      for (var i = 1; i <= 30; i++) 'TD-${i.toString().padLeft(3, '0')}',
      for (var i = 35; i <= 40; i++) 'TD-${i.toString().padLeft(3, '0')}',
    };
    expect(ids.toSet(), expected,
        reason: 'register must keep TD-001..TD-030 and TD-035..TD-040; '
            'TD-031..TD-034 must not be invented');
    expect(ids.toSet(), hasLength(ids.length), reason: 'duplicate TD IDs');

    var open = 0;
    var partial = 0;
    var closed = 0;
    for (var i = 0; i < matches.length; i++) {
      final start = matches[i].start;
      final end =
          i + 1 < matches.length ? matches[i + 1].start : register.length;
      final section = register.substring(start, end);
      final status = RegExp(
        r'^- Status: \[[ x~]\] (OPEN|PARTIAL|CLOSED)',
        multiLine: true,
      ).firstMatch(section);
      expect(status, isNotNull, reason: '${ids[i]} has no parseable status');
      switch (status!.group(1)) {
        case 'OPEN':
          open++;
        case 'PARTIAL':
          partial++;
        case 'CLOSED':
          closed++;
          // Closure requires a row in the closure record table with
          // fix commit, regression test, CI run, and device evidence.
          expect(
            register,
            contains('| ${ids[i]} |'),
            reason: '${ids[i]} is CLOSED without a closure-record row',
          );
      }
    }
    expect(open + partial + closed, expected.length);
  });

  test('quality gate document keeps its non-negotiable conditions', () {
    for (final condition in [
      'No open Critical defects',
      'branch protection',
      'regression test and linked fix commit',
      'Flutter analyze and full automated test suite pass',
      'signer certificate SHA-256',
      'physical-device',
      'No public release',
      'machine-checkable',
      'quality_gate_contract_test.dart',
    ]) {
      expect(qualityGate, contains(condition), reason: condition);
    }
    // Evidence rules: a green badge or a compile is not acceptance.
    expect(qualityGate, contains('proves only the jobs that actually ran'));
    expect(qualityGate, contains('not feature acceptance'));
  });

  test('workflow steps are all named and checksums cover every platform',
      () {
    final lines = workflow.split('\n');
    final unnamedSteps =
        lines.where((line) => line.trim().startsWith('- uses:')).toList();
    expect(unnamedSteps, isEmpty,
        reason: 'every workflow step needs a descriptive name (TD-029)');
    final namedSteps =
        lines.where((line) => line.trim().startsWith('- name:')).length;
    expect(namedSteps, greaterThanOrEqualTo(40));

    for (final checksum in [
      'TurboDrop-Android-SHA256SUMS.txt',
      'TurboDrop-Windows-SHA256SUMS.txt',
      'TurboDrop-Linux-SHA256SUMS.txt',
      'TurboDrop-Web-SHA256SUMS.txt',
      'Verify SHA-256 checksums for every platform artifact',
    ]) {
      expect(workflow, contains(checksum), reason: checksum);
    }

    // The gate itself: analyze + full tests run before platform builds,
    // and publishing stays manual-approval-only.
    expect(workflow, contains('flutter analyze'));
    expect(workflow, contains('flutter test'));
    expect(workflow, contains('needs: verify'));
    expect(workflow, contains("github.event_name == 'workflow_dispatch'"));
    expect(workflow, contains('inputs.publish_release == true'));
    expect(workflow, contains('permissions:\n  contents: read'));
  });

  test('PR template requires register evidence for every change', () {
    for (final item in [
      'existing TD-001',
      'DEFECT_REGISTER.md',
      'No defect marked CLOSED based on code edits alone',
      'Regression test',
      'flutter analyze',
      'flutter test',
      'Physical-device',
      'No signing keys',
      'Remaining limitations are explicitly listed',
    ]) {
      expect(prTemplate, contains(item), reason: item);
    }
  });
}
