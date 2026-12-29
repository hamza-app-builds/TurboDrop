import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/incoming_security_scan.dart';

Uint8List bytes(List<int> head, [int total = 600]) {
  final b = Uint8List(total);
  b.setAll(0, head);
  return b;
}

ScanReport scan(String name, List<int> head,
        {List<ArchiveEntryInfo>? entries, ApkInfo? apk, int size = 100000}) =>
    IncomingSecurityScanner.scan(IncomingFileScan(
      fileName: name,
      headerBytes: bytes(head),
      sizeBytes: size,
      archiveEntries: entries,
      apkInfo: apk,
    ));

void main() {
  test('disguised PE named as photo is blocked', () {
    final r = scan('photo.jpg', [0x4D, 0x5A, 0x90, 0x00]);
    expect(r.verdict, ScanVerdict.block);
    expect(r.detectedKind, 'pe');
    expect(r.findings.map((f) => f.code), contains('disguised_executable'));
  });

  test('script named as document and double extension are blocked', () {
    expect(scan('notes.txt', [0x23, 0x21, 0x2F]).verdict, ScanVerdict.block);
    final r = scan('invoice.pdf.exe', [0x4D, 0x5A]);
    expect(r.findings.map((f) => f.code), contains('double_extension'));
    expect(r.verdict, ScanVerdict.block);
  });

  test('real photo and pdf pass clean', () {
    expect(scan('a.jpg', [0xFF, 0xD8, 0xFF, 0xE0]).verdict,
        ScanVerdict.allow);
    expect(scan('a.pdf', [0x25, 0x50, 0x44, 0x46]).verdict,
        ScanVerdict.allow);
  });

  test('modified APK: signer mismatch, unsigned, incomplete blocked', () {
    const zip = [0x50, 0x4B, 0x03, 0x04];
    final mismatch = scan('app.apk', zip,
        apk: const ApkInfo(
            hasManifest: true,
            dexCount: 1,
            signerFingerprint: 'aa',
            expectedSignerFingerprint: 'bb'));
    expect(mismatch.verdict, ScanVerdict.block);
    expect(mismatch.findings.map((f) => f.code),
        contains('apk_signer_mismatch'));
    expect(
        scan('app.apk', zip,
                apk: const ApkInfo(hasManifest: true, dexCount: 1))
            .verdict,
        ScanVerdict.block);
    expect(
        scan('app.apk', zip,
                apk: const ApkInfo(
                    hasManifest: false,
                    dexCount: 0,
                    signerFingerprint: 'aa'))
            .verdict,
        ScanVerdict.block);
    expect(
        scan('app.apk', zip,
                apk: const ApkInfo(
                    hasManifest: true,
                    dexCount: 2,
                    signerFingerprint: 'AA',
                    expectedSignerFingerprint: 'aa'))
            .verdict,
        ScanVerdict.allow);
    expect(scan('app.apk', [0x4D, 0x5A]).verdict, ScanVerdict.block);
  });

  test('trapped archive: traversal, symlink, bomb blocked', () {
    const zip = [0x50, 0x4B, 0x03, 0x04];
    final traversal = scan('x.zip', zip, entries: const [
      ArchiveEntryInfo(
          path: '../evil.sh', uncompressedBytes: 10, compressedBytes: 10),
    ]);
    expect(traversal.verdict, ScanVerdict.block);
    final symlink = scan('x.zip', zip, entries: const [
      ArchiveEntryInfo(
          path: 'link',
          uncompressedBytes: 0,
          compressedBytes: 0,
          isSymlink: true),
    ]);
    expect(symlink.verdict, ScanVerdict.block);
    final bomb = scan('x.zip', zip, entries: const [
      ArchiveEntryInfo(
          path: 'big.bin',
          uncompressedBytes: 500 * 1024 * 1024,
          compressedBytes: 1024 * 1024),
    ]);
    expect(bomb.verdict, ScanVerdict.block);
    expect(bomb.findings.map((f) => f.code), contains('archive_bomb_ratio'));
  });

  test('archive with executable or nested archive warns, clean allows', () {
    const zip = [0x50, 0x4B, 0x03, 0x04];
    expect(
        scan('x.zip', zip, entries: const [
          ArchiveEntryInfo(
              path: 'setup.exe',
              uncompressedBytes: 1000,
              compressedBytes: 900),
        ]).verdict,
        ScanVerdict.warn);
    expect(
        scan('x.zip', zip, entries: const [
          ArchiveEntryInfo(
              path: 'inner.zip',
              uncompressedBytes: 1000,
              compressedBytes: 900),
        ]).verdict,
        ScanVerdict.warn);
    final clean = scan('x.zip', zip, entries: const [
      ArchiveEntryInfo(
          path: 'docs/a.txt', uncompressedBytes: 1000, compressedBytes: 500),
    ]);
    expect(clean.verdict, ScanVerdict.allow);
    expect(clean.reportLinesAr, isEmpty);
  });

  test('rtl override name and unlisted archive never allow', () {
    expect(scan('photo\u202egpj.exe', [0xFF, 0xD8, 0xFF]).verdict,
        ScanVerdict.block);
    expect(scan('x.rar', [0x52, 0x61, 0x72, 0x21]).verdict, ScanVerdict.warn);
  });
}