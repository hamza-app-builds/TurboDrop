import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/vault_media_isolation.dart';

void main() {
  late Directory root;
  late Directory vault;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('td_vault_isolation_');
    vault = Directory('${root.path}/.vault-blobs');
  });
  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('ensure creates .nomedia in root and every subdirectory', () async {
    await Directory('${vault.path}/nested/deeper').create(recursive: true);
    await File('${vault.path}/nested/blob1.blob').writeAsBytes([1, 2, 3]);

    final verified = await ensureVaultMediaIsolation(vault);
    expect(verified, 3);
    for (final path in [
      '${vault.path}/.nomedia',
      '${vault.path}/nested/.nomedia',
      '${vault.path}/nested/deeper/.nomedia',
    ]) {
      expect(await File(path).exists(), isTrue, reason: path);
    }
    final audit = await auditVaultMediaIsolation(vault);
    expect(audit.isolated, isTrue);
    expect(audit.markerPresent, isTrue);
    expect(audit.plaintextMediaPaths, isEmpty);
  });

  test('audit exposes plaintext media and missing markers', () async {
    await Directory('${vault.path}/sub').create(recursive: true);
    await File('${vault.path}/photo.jpg').writeAsBytes([0xff, 0xd8]);
    await File('${vault.path}/sub/clip.MP4').writeAsBytes([0, 0, 0]);
    await File('${vault.path}/entry.tdv').writeAsBytes([9, 9]);

    final audit = await auditVaultMediaIsolation(vault);
    expect(audit.isolated, isFalse);
    expect(audit.markerPresent, isFalse);
    expect(audit.markerMissingDirectories, hasLength(2));
    expect(audit.plaintextMediaPaths, hasLength(2));
    expect(
      audit.plaintextMediaPaths.any((p) => p.endsWith('photo.jpg')),
      isTrue,
    );
    expect(
      audit.plaintextMediaPaths.any((p) => p.endsWith('clip.MP4')),
      isTrue,
    );

    // Even after markers are ensured, plaintext media keeps it un-isolated
    // and the assert path fails closed.
    await expectLater(assertVaultMediaIsolated(vault), throwsStateError);
    final after = await auditVaultMediaIsolation(vault);
    expect(after.markerPresent, isTrue);
    expect(after.isolated, isFalse);
  });

  test('blocked marker path fails closed instead of writing vault data',
      () async {
    await Directory('${vault.path}/.nomedia').create(recursive: true);
    await expectLater(
      ensureVaultMediaIsolation(vault),
      throwsStateError,
    );
  });

  test('vault paths never surface in listing candidates', () async {
    await ensureVaultMediaIsolation(vault);
    final candidates = [
      '${root.path}/photo.jpg',
      '${vault.path}/secret.blob',
      '${vault.path}/nested/inner.tdv',
      '${root.path}/.vault-blobs-lookalike/file.jpg',
      '${root.path}/video.mp4',
    ];
    final visible = excludeVaultPaths(candidates, vault.path);
    expect(visible, [
      '${root.path}/photo.jpg',
      '${root.path}/.vault-blobs-lookalike/file.jpg',
      '${root.path}/video.mp4',
    ]);
    expect(isPathInsideVault(vault.path, vault.path), isTrue);
    expect(isPathInsideVault('${vault.path}/x.blob', vault.path), isTrue);
    expect(isPathInsideVault('${root.path}/x.jpg', vault.path), isFalse);
  });

  test('missing vault directory audits as not isolated, creates nothing',
      () async {
    final audit = await auditVaultMediaIsolation(vault);
    expect(audit.isolated, isFalse);
    expect(audit.markerPresent, isFalse);
    expect(await vault.exists(), isFalse);
  });
}
