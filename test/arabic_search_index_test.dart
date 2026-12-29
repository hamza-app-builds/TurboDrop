import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/arabic_search_index.dart';

void main() {
  late ArabicSearchIndex index;
  setUp(() {
    index = ArabicSearchIndex()
      ..upsert(ArabicSearchDocument(
        id: 'coast',
        title: 'صور الساحل الشمالي',
        people: ['حمزة'],
        place: 'العلمين',
        tags: ['مصيف'],
        createdAt: DateTime(2026, 7, 1),
      ))
      ..upsert(ArabicSearchDocument(
        id: 'contract',
        title: 'عقد الشقة',
        ocrText: 'تم تحرير هذا العقد بين الطرفين في القاهرة سنة ٢٠٢٦',
        createdAt: DateTime(2026, 1, 5),
      ))
      ..upsert(ArabicSearchDocument(
        id: 'voice',
        title: 'تسجيل صوتي',
        transcript: 'اجتماع بكرة الساعة تسعة في المكتب',
        createdAt: DateTime(2026, 2, 2),
      ));
  });

  test('normalization unifies hamza, ta-marbuta and Arabic digits', () {
    expect(ArabicSearchIndex.normalize('الإسكندرية'), 'الاسكندريه');
    expect(ArabicSearchIndex.normalize('سنة ٢٠٢٦'), 'سنه 2026');
    expect(index.search('عقد 2026').first.document.id, 'contract');
  });

  test('definite article and clitics meet the bare word', () {
    expect(index.search('ساحل').first.document.id, 'coast');
    expect(index.search('بالساحل').first.document.id, 'coast');
    expect(index.search('حمزه').first.document.id, 'coast');
  });

  test('OCR and transcript text are searchable locally', () {
    expect(index.search('تحرير العقد').first.document.id, 'contract');
    expect(index.search('اجتماع المكتب').first.document.id, 'voice');
  });

  test('prefix typing and one-edit typo still find the document', () {
    expect(index.search('حمز').first.document.id, 'coast');
    expect(index.search('الساحك').first.document.id, 'coast');
  });

  test('title matches outrank OCR-only matches', () {
    index.upsert(const ArabicSearchDocument(
      id: 'mention',
      title: 'ملاحظات',
      ocrText: 'الساحل الساحل',
    ));
    expect(index.search('الساحل').first.document.id, 'coast');
  });

  test('correction learning wins and removal cleans postings', () {
    index.learnCorrection(query: 'المصيف', documentId: 'voice');
    expect(index.search('المصيف').first.document.id, 'voice');
    index.remove('coast');
    expect(index.search('ساحل'), isEmpty);
    expect(index.documentCount, 2);
  });

  test('empty query and empty index invent nothing', () {
    expect(index.search('   '), isEmpty);
    expect(ArabicSearchIndex().search('حمزة'), isEmpty);
  });

  test('sealed index round-trips and leaks no plaintext', () async {
    final key = SecretKey(List<int>.generate(32, (i) => i));
    final sealed = await index.seal(key);
    final encoded = jsonEncode(sealed);
    expect(encoded.contains('حمزة'), isFalse);
    expect(encoded.contains('الساحل'), isFalse);
    expect(encoded.contains('العقد'), isFalse);

    final opened = await ArabicSearchIndex.open(sealed, key);
    expect(opened.documentCount, 3);
    expect(opened.search('ساحل').first.document.id, 'coast');
    expect(opened.search('اجتماع').first.document.id, 'voice');
  });

  test('wrong key and tampering fail closed', () async {
    final key = SecretKey(List<int>.generate(32, (i) => i));
    final sealed = await index.seal(key);
    final wrong = SecretKey(List<int>.generate(32, (i) => 255 - i));
    await expectLater(
      ArabicSearchIndex.open(sealed, wrong),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
    final tampered = Map<String, Object?>.from(sealed);
    final cipher = base64Decode(tampered['cipherText']! as String);
    cipher[0] ^= 1;
    tampered['cipherText'] = base64Encode(cipher);
    await expectLater(
      ArabicSearchIndex.open(tampered, key),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
  });
}