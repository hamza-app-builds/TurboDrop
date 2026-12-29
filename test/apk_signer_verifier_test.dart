import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// TD-027: CI signer verification must fail on a wrong, missing, or
/// multiple signer — proven against the exact script the workflow runs.
void main() {
  final expected = 'a' * 64;
  final wrong = 'b' * 64;

  Future<ProcessResult> verify(
    Directory dir,
    String apksignerOutput, {
    String? expectedFingerprint,
    String? pinned,
  }) async {
    final outputFile = File('${dir.path}/apksigner.txt');
    await outputFile.writeAsString(apksignerOutput, flush: true);
    return Process.run('python3', [
      'tool/ci/verify_apk_signer.py',
      '--expected',
      expectedFingerprint ?? expected,
      '--apksigner-output',
      outputFile.path,
      if (pinned != null) ...['--pinned', pinned],
    ]);
  }

  test('signer verifier accepts only the single expected signer', () async {
    final dir = await Directory.systemTemp.createTemp('td_signer');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    // Both apksigner output shapes seen in CI, plus duplicate lines for
    // the same signer, normalize to one unique fingerprint.
    var result = await verify(
      dir,
      'V3.0 Signer: certificate SHA-256 digest: $expected\n'
      'Signer #1 certificate SHA-256 digest: ${expected.toUpperCase()}\n',
    );
    if (result.exitCode != 0 &&
        '${result.stderr}'.contains('No such file')) {
      markTestSkipped('python3 is not available on this host');
      return;
    }
    expect(result.exitCode, 0, reason: '${result.stderr}');

    // Colon-separated expected fingerprint (keytool style) is accepted.
    final colonized = [
      for (var i = 0; i < expected.length; i += 2)
        expected.substring(i, i + 2),
    ].join(':').toUpperCase();
    result = await verify(
      dir,
      'V2 Signer: certificate SHA-256 digest: $expected\n',
      expectedFingerprint: colonized,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');

    // Wrong signer (e.g. a debug key) fails.
    result = await verify(
      dir,
      'V3.0 Signer: certificate SHA-256 digest: $wrong\n',
    );
    expect(result.exitCode, isNot(0));

    // Multiple distinct signers fail even if one of them matches.
    result = await verify(
      dir,
      'Signer #1 certificate SHA-256 digest: $expected\n'
      'Signer #2 certificate SHA-256 digest: $wrong\n',
    );
    expect(result.exitCode, isNot(0));

    // No signer digest at all fails closed.
    result = await verify(dir, 'Verifies\n');
    expect(result.exitCode, isNot(0));

    // A pinned approved fingerprint that differs from the CI keystore
    // signer fails: signing identity changed without approval.
    result = await verify(
      dir,
      'V3.0 Signer: certificate SHA-256 digest: $expected\n',
      pinned: wrong,
    );
    expect(result.exitCode, isNot(0));

    // Matching pin passes; malformed fingerprints fail.
    result = await verify(
      dir,
      'V3.0 Signer: certificate SHA-256 digest: $expected\n',
      pinned: expected,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    result = await verify(
      dir,
      'V3.0 Signer: certificate SHA-256 digest: $expected\n',
      expectedFingerprint: 'not-a-fingerprint',
    );
    expect(result.exitCode, isNot(0));
  });

  test('workflow runs the tested signer verifier for every APK', () {
    final workflow =
        File('.github/workflows/build-all-platforms.yml').readAsStringSync();
    expect(workflow, contains('tool/ci/verify_apk_signer.py'));
    expect(workflow, contains('TURBODROP_EXPECTED_SIGNER_SHA256'));
    expect(workflow, contains('apksigner'));
  });
}
