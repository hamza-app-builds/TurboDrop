import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/apk_package_verifier.dart';

PackagePart base({int version = 120, String signer = 'aa11'}) => PackagePart(
      fileName: 'base.apk',
      role: PartRole.base,
      sizeBytes: 90000000,
      packageName: 'com.game.big',
      versionCode: version,
      signerSha256: signer,
    );

PackagePart split(String name, {String signer = 'aa11', int version = 120}) =>
    PackagePart(
      fileName: '$name.apk',
      role: PartRole.split,
      sizeBytes: 40000000,
      packageName: 'com.game.big',
      versionCode: version,
      signerSha256: signer,
      splitName: name,
    );

void main() {
  test('coherent XAPK with OBB allowed in install order', () {
    final r = ApkPackageVerifier.verify(
      kind: PackageKind.xapk,
      parts: [
        base(),
        split('config.arm64_v8a'),
        const PackagePart(
          fileName: 'main.120.com.game.big.obb',
          role: PartRole.obbMain,
          sizeBytes: 2000000000,
          obbVersion: 120,
        ),
      ],
      declaredSplits: {'config.arm64_v8a'},
    );
    expect(r.verdict, PackageVerdict.allow);
    expect(r.installOrder.first, 'base.apk');
    expect(r.installOrder.last, 'main.120.com.game.big.obb');
  });

  test('split signed by another key blocks as modified', () {
    final r = ApkPackageVerifier.verify(
      kind: PackageKind.apks,
      parts: [base(), split('config.ar', signer: 'bb22')],
    );
    expect(r.verdict, PackageVerdict.block);
    expect(r.findings.map((f) => f.code), contains('signer_mismatch'));
    expect(r.installOrder, isEmpty);
  });

  test('missing declared split and duplicate split block', () {
    final r = ApkPackageVerifier.verify(
      kind: PackageKind.apks,
      parts: [base(), split('config.ar'), split('config.ar')],
      declaredSplits: {'config.ar', 'config.xxhdpi'},
    );
    expect(r.findings.map((f) => f.code),
        containsAll(['split_duplicate', 'split_missing']));
  });

  test('identity missing never trusts the file name', () {
    final r = ApkPackageVerifier.verify(
      kind: PackageKind.apk,
      parts: const [
        PackagePart(
            fileName: 'com.game.big.apk',
            role: PartRole.base,
            sizeBytes: 1000),
      ],
    );
    expect(r.verdict, PackageVerdict.block);
    expect(r.findings.map((f) => f.code), contains('identity_missing'));
  });

  test('OBB version must match the base APK version', () {
    final r = ApkPackageVerifier.verify(
      kind: PackageKind.xapk,
      parts: [
        base(version: 120),
        const PackagePart(
          fileName: 'main.119.com.game.big.obb',
          role: PartRole.obbMain,
          sizeBytes: 2000000,
          obbVersion: 119,
        ),
      ],
    );
    expect(r.verdict, PackageVerdict.block);
    expect(r.findings.map((f) => f.code),
        contains('obb_base_version_mismatch'));
    expect(r.installOrder, isEmpty);
  });

  test('OBB for another package blocks', () {
    final r = ApkPackageVerifier.verify(
      kind: PackageKind.xapk,
      parts: [
        base(),
        const PackagePart(
          fileName: 'main.120.com.other.game.obb',
          role: PartRole.obbMain,
          sizeBytes: 1000,
        ),
      ],
    );
    expect(r.findings.map((f) => f.code), contains('obb_package'));
  });

  test('signature change vs installed and downgrade block', () {
    final r = ApkPackageVerifier.verify(
      kind: PackageKind.apk,
      parts: [base(version: 100, signer: 'cc33')],
      installed: const InstalledApp(
          packageName: 'com.game.big',
          versionCode: 120,
          signerSha256: 'aa11'),
    );
    expect(r.findings.map((f) => f.code),
        containsAll(['modified_signature', 'downgrade']));
  });

  test('plain single APK upgrade allowed, debug signer warns', () {
    final ok = ApkPackageVerifier.verify(
      kind: PackageKind.apk,
      parts: [base(version: 121)],
      installed: const InstalledApp(
          packageName: 'com.game.big',
          versionCode: 120,
          signerSha256: 'aa11'),
    );
    expect(ok.verdict, PackageVerdict.allow);
    final dbg = ApkPackageVerifier.verify(
      kind: PackageKind.apk,
      parts: [base(signer: 'androiddebugkey')],
    );
    expect(dbg.verdict, PackageVerdict.warn);
  });
}