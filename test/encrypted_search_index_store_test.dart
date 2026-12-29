import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/arabic_search_index.dart';
import 'package:turbodrop/engine/encrypted_search_index_store.dart';
import 'package:turbodrop/engine/local_media_search.dart';

void main() {
  late Directory dir;
  late EncryptedSearchIndexStore store;
  final key = SecretKey(List<int>.generate(32, (i) => i + 3));
  final wrongKey = SecretKey(List<int>.generate(32, (i) => 200 - i));

  ArabicSearchIndex buildIndex() => ArabicSearchIndex()
    ..upsert(const ArabicSearchDocument(
      id: 'coast',
      title: 'صور الساحل الشمالي',
      people: ['حمزة'],
      place: 'العلمين',
      tags: ['مصيف'],
    ))
    ..upsert(const ArabicSearchDocument(
      id: 'wedding',
      title: 'فرح محمد',
      people: ['محمد'],
    ));

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('td_search_store_');
    store = EncryptedSearchIndexStore('${dir.path}/search-index.sealed.json');
  });
  tearDown(() async {
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('sealed index persists across store instances with no plaintext',
      () async {
    final index = buildIndex()
      ..learnCorrection(query: 'المصيف', documentId: 'wedding');
    await store.save(index, key);

    final onDisk = await File(store.filePath).readAsString();
    expect(onDisk.contains('الساحل'), isFalse);
    expect(onDisk.contains('حمزة'), isFalse);
    expect(onDisk.contains('فرح'), isFalse);
    expect(await File('${store.filePath}.tmp').exists(), isFalse);

    final reopenedStore =
        EncryptedSearchIndexStore(store.filePath);
    final loaded = await reopenedStore.load(key);
    expect(loaded, isNotNull);
    expect(loaded!.documentCount, 2);
    expect(loaded.search('ساحل').first.document.id, 'coast');
    // The learned correction survived persistence too.
    expect(loaded.correctionCount, 1);
    expect(loaded.search('المصيف').first.document.id, 'wedding');
  });

  test('missing sealed index loads as null, not an invented empty index',
      () async {
    expect(await store.load(key), isNull);
    expect(await store.exists(), isFalse);
  });

  test('wrong key and corruption fail closed and preserve the file',
      () async {
    await store.save(buildIndex(), key);
    final before = await File(store.filePath).readAsBytes();

    await expectLater(
      store.load(wrongKey),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
    expect(await File(store.filePath).readAsBytes(), before);

    await File(store.filePath).writeAsString('{"version":1,"nonce":');
    await expectLater(store.load(key), throwsFormatException);
    // Still there for recovery; never silently reset to empty.
    expect(await store.exists(), isTrue);
  });

  test('correction undo, clear and wipe are real and durable', () async {
    final index = buildIndex()
      ..learnCorrection(query: 'المصيف', documentId: 'wedding')
      ..learnCorrection(query: 'الفرح', documentId: 'coast');
    expect(index.correctionCount, 2);
    expect(index.search('المصيف').first.document.id, 'wedding');

    expect(index.forgetCorrection('المصيف'), isTrue);
    expect(index.forgetCorrection('المصيف'), isFalse);
    expect(index.search('المصيف').first.document.id, 'coast');

    expect(index.clearCorrections(), 1);
    expect(index.correctionCount, 0);

    await store.save(index, key);
    final loaded = await store.load(key);
    expect(loaded!.correctionCount, 0);
    expect(loaded.documentCount, 2);

    loaded.wipe();
    expect(loaded.documentCount, 0);
    expect(loaded.search('ساحل'), isEmpty);
    await store.save(loaded, key);
    final wiped = await store.load(key);
    expect(wiped!.documentCount, 0);
  });

  test('delete removes the sealed index and reports honestly', () async {
    expect(await store.delete(), isFalse);
    await store.save(buildIndex(), key);
    expect(await store.delete(), isTrue);
    expect(await store.exists(), isFalse);
    expect(await store.load(key), isNull);
  });

  test('oversize sealed index is refused on save and load', () async {
    final tiny = EncryptedSearchIndexStore(
      '${dir.path}/tiny.sealed.json',
      maxSealedBytes: 1024,
    );
    final big = ArabicSearchIndex()
      ..upsert(ArabicSearchDocument(
        id: 'big',
        title: 'عنوان',
        ocrText: 'نص طويل ' * 500,
      ));
    await expectLater(tiny.save(big, key), throwsStateError);
    expect(await tiny.exists(), isFalse);

    await File(tiny.filePath).writeAsString('x' * 2048);
    await expectLater(tiny.load(key), throwsStateError);
  });

  test('local media index correction undo mirrors the encrypted index', () {
    final index = LocalMediaSearchIndex()
      ..upsert(LocalMediaDocument(
        id: 'a',
        title: 'صور الساحل',
        fileName: 'a.jpg',
        mediaType: 'صور',
        createdAt: DateTime(2026),
      ))
      ..upsert(LocalMediaDocument(
        id: 'b',
        title: 'فرح محمد',
        fileName: 'b.jpg',
        mediaType: 'صور',
        createdAt: DateTime(2026),
      ))
      ..learnCorrection(query: 'صور الساحل', documentId: 'b');
    expect(index.search('صور الساحل').first.document.id, 'b');
    expect(index.forgetCorrection('صور الساحل'), isTrue);
    expect(index.search('صور الساحل').first.document.id, 'a');
    expect(index.clearCorrections(), 0);
  });
}
