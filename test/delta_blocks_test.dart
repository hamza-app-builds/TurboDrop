import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/delta_blocks.dart';

void main() {
  const delta = DeltaBlocks();
  const blockSize = 4;

  List<int> file(String s) => s.codeUnits;

  test(
    'file-backed manifest matches in-memory manifest without whole-file read',
    () async {
    final bytes = file('aaaabbbbccccddddeeee');
    final source = await Directory.systemTemp.createTemp('td-stream-manifest-');
    final input = File('${source.path}/source.bin');
    await input.writeAsBytes(bytes, flush: true);
    addTearDown(() => source.delete(recursive: true));

    final memory = await delta.buildManifest(
      fileName: 'source.bin',
      bytes: bytes,
      blockSize: blockSize,
    );
    final streamed = await delta.buildManifestFromFile(
      file: input,
      fileName: 'source.bin',
      blockSize: blockSize,
    );
    expect(streamed.archive.toJson(), memory.archive.toJson());
      expect(streamed.contentHashesHex, memory.contentHashesHex);
    },
  );

  test('identical file sends zero bytes', () async {
    final bytes = file('aaaabbbbcccc');
    final manifest = await delta.buildManifest(
      fileName: 'a.bin',
      bytes: bytes,
      blockSize: blockSize,
    );
    final inventory = await delta.inventoryOf([bytes], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    expect(plan.isCompleteAlready, isTrue);
    expect(plan.bytesToSend, 0);
    expect(plan.bytesSaved, bytes.length);
    expect(plan.savedRatio, 1);
  });

  test('only changed blocks are requested', () async {
    final before = file('aaaabbbbccccdddd');
    final after = file('aaaabbbbXXXXdddd');
    final manifest = await delta.buildManifest(
      fileName: 'a.bin',
      bytes: after,
      blockSize: blockSize,
    );
    final inventory = await delta.inventoryOf([before], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    expect(plan.missingBlocks, [2]);
    expect(plan.reusedBlocks, [0, 1, 3]);
    expect(plan.bytesToSend, 4);
    expect(plan.bytesSaved, 12);
  });

  test('block held from another file or offset still counts', () async {
    final manifest = await delta.buildManifest(
      fileName: 'a.bin',
      bytes: file('aaaabbbb'),
      blockSize: blockSize,
    );
    // Receiver holds bbbb at offset 0 of a different file.
    final inventory = await delta.inventoryOf([
      file('bbbbzzzz'),
    ], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    expect(plan.reusedBlocks, [1]);
    expect(plan.missingBlocks, [0]);
  });

  test('different block size inventory matches nothing', () async {
    final bytes = file('aaaabbbb');
    final manifest = await delta.buildManifest(
      fileName: 'a.bin',
      bytes: bytes,
      blockSize: blockSize,
    );
    final inventory = await delta.inventoryOf([bytes], blockSize: 8);
    final plan = delta.plan(manifest, inventory);
    expect(plan.missingBlocks, [0, 1]);
    expect(plan.bytesSaved, 0);
  });

  test('empty file needs no blocks and assembles empty', () async {
    final manifest = await delta.buildManifest(
      fileName: 'empty.bin',
      bytes: const [],
      blockSize: blockSize,
    );
    final inventory = await delta.inventoryOf([], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    expect(plan.isCompleteAlready, isTrue);
    final assembly = DeltaAssembly(
      manifest: manifest,
      plan: plan,
      reusedBlockBytes: const {},
    );
    expect(await assembly.assembleVerified(), isEmpty);
  });

  test('assembly verifies, rejects corrupt and unrequested blocks', () async {
    final before = file('aaaabbbbcccc');
    final after = file('aaaabbbbXXXX');
    final manifest = await delta.buildManifest(
      fileName: 'a.bin',
      bytes: after,
      blockSize: blockSize,
    );
    final inventory = await delta.inventoryOf([before], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    final assembly = DeltaAssembly(
      manifest: manifest,
      plan: plan,
      reusedBlockBytes: {0: file('aaaa'), 1: file('bbbb')},
    );
    expect(await assembly.assembleVerified(), isNull);
    expect(await assembly.acceptBlock(0, file('aaaa')), isFalse);
    expect(await assembly.acceptBlock(2, file('XXXX'.replaceAll('X', 'Y'))),
        isFalse);
    expect(assembly.stillMissing, [2]);
    expect(await assembly.acceptBlock(2, file('XXX')), isFalse);
    expect(await assembly.acceptBlock(2, file('XXXX')), isTrue);
    expect(await assembly.acceptBlock(2, file('XXXX')), isTrue);
    expect(await assembly.assembleVerified(), after);
  });

  test('reused block with wrong length is refused up front', () async {
    final manifest = await delta.buildManifest(
      fileName: 'a.bin',
      bytes: file('aaaabbbb'),
      blockSize: blockSize,
    );
    final inventory = await delta.inventoryOf([
      file('aaaabbbb'),
    ], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    expect(
      () => DeltaAssembly(
        manifest: manifest,
        plan: plan,
        reusedBlockBytes: {0: file('aaa'), 1: file('bbbb')},
      ),
      throwsArgumentError,
    );
  });

  test('file-backed receiver verifies and assembles without retaining blocks', () async {
    final sourceBytes = file('aaaabbbbXXXXdddd');
    final sourceDir = await Directory.systemTemp.createTemp('td-file-assembly-');
    final source = File('${sourceDir.path}/source.bin');
    final output = File('${sourceDir.path}/received.bin');
    await source.writeAsBytes(sourceBytes, flush: true);
    addTearDown(() => sourceDir.delete(recursive: true));

    final manifest = await delta.buildManifestFromFile(
      file: source,
      fileName: 'received.bin',
      blockSize: blockSize,
    );
    final oldBytes = file('aaaabbbbccccdddd');
    final inventory = await delta.inventoryOf([oldBytes], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    final assembly = await FileDeltaAssembly.create(
      manifest: manifest,
      plan: plan,
      outputFile: output,
      readReusedBlock: (index) async =>
          oldBytes.sublist(index * blockSize, (index + 1) * blockSize),
    );

    expect(assembly.stillMissing, [2]);
    expect(await assembly.finalizeVerified(), isNull);
    expect(await assembly.acceptBlock(2, file('YYYY')), isFalse);
    expect(await assembly.acceptBlock(2, file('XXXX')), isTrue);
    expect(await assembly.acceptBlock(2, file('XXXX')), isTrue);
    expect(assembly.stillMissing, isEmpty);
    expect(await assembly.finalizeVerified(), output);
    expect(await output.readAsBytes(), sourceBytes);
  });

  test('file-backed receiver safely writes concurrent out-of-order blocks', () async {
    final bytes = file('aaaabbbbccccdddd');
    final manifest = await delta.buildManifest(
      fileName: 'received.bin',
      bytes: bytes,
      blockSize: blockSize,
    );
    final inventory = await delta.inventoryOf([], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    final dir = await Directory.systemTemp.createTemp('td-file-assembly-order-');
    final output = File('${dir.path}/received.bin');
    addTearDown(() => dir.delete(recursive: true));
    final assembly = await FileDeltaAssembly.create(
      manifest: manifest,
      plan: plan,
      outputFile: output,
      readReusedBlock: (_) async => null,
    );

    final accepted = await Future.wait([
      assembly.acceptBlock(3, file('dddd')),
      assembly.acceptBlock(0, file('aaaa')),
      assembly.acceptBlock(2, file('cccc')),
      assembly.acceptBlock(1, file('bbbb')),
    ]);
    expect(accepted, everyElement(isTrue));
    expect(await assembly.finalizeVerified(), output);
    expect(await output.readAsBytes(), bytes);
  });

  test('file-backed receiver can close an abandoned staging handle', () async {
    final bytes = file('aaaabbbb');
    final manifest = await delta.buildManifest(
      fileName: 'received.bin',
      bytes: bytes,
      blockSize: blockSize,
    );
    final plan = delta.plan(
      manifest,
      await delta.inventoryOf([], blockSize: blockSize),
    );
    final dir = await Directory.systemTemp.createTemp('td-file-assembly-close-');
    final output = File('${dir.path}/received.bin');
    addTearDown(() => dir.delete(recursive: true));
    final assembly = await FileDeltaAssembly.create(
      manifest: manifest,
      plan: plan,
      outputFile: output,
      readReusedBlock: (_) async => null,
    );
    await assembly.close();
    expect(await assembly.acceptBlock(0, file('aaaa')), isFalse);
    expect(await assembly.finalizeVerified(), isNull);
  });

  test('file-backed receiver rejects corrupt reused blocks and removes temp', () async {
    final bytes = file('aaaabbbb');
    final manifest = await delta.buildManifest(
      fileName: 'received.bin',
      bytes: bytes,
      blockSize: blockSize,
    );
    final inventory = await delta.inventoryOf([bytes], blockSize: blockSize);
    final plan = delta.plan(manifest, inventory);
    final dir = await Directory.systemTemp.createTemp('td-file-assembly-bad-');
    final output = File('${dir.path}/received.bin');
    addTearDown(() => dir.delete(recursive: true));

    await expectLater(
      FileDeltaAssembly.create(
        manifest: manifest,
        plan: plan,
        outputFile: output,
        readReusedBlock: (_) async => file('xxxx'),
      ),
      throwsStateError,
    );
    expect(await output.exists(), isFalse);
  });

  test('wire round trips and strict validation', () async {
    final manifest = await delta.buildManifest(
      fileName: 'a.bin',
      bytes: file('aaaabbbbcccc'),
      blockSize: blockSize,
    );
    final restored = DeltaManifest.fromJson(manifest.toJson());
    expect(restored.contentHashesHex, manifest.contentHashesHex);
    expect(restored.archive.merkleRootHex, manifest.archive.merkleRootHex);

    final inventory = await delta.inventoryOf([
      file('aaaa'),
    ], blockSize: blockSize);
    final decoded = decodeInventory(encodeInventory(inventory));
    expect(decoded.holds(manifest.contentHashesHex[0]), isTrue);

    final plan = delta.plan(manifest, inventory);
    expect(
      decodeMissingRequest(encodeMissingRequest(plan), blockCount: 3),
      [1, 2],
    );
    expect(
      () => decodeMissingRequest(
        '{"version":1,"missingBlocks":[9]}',
        blockCount: 3,
      ),
      throwsFormatException,
    );
    expect(
      () => decodeInventory('{"version":1,"blockSize":4,"hashes":["zz"]}'),
      throwsFormatException,
    );
  });
}