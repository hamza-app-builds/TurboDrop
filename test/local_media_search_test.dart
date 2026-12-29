import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/local_media_search.dart';

void main() {
  late LocalMediaSearchIndex index;
  setUp(() {
    index = LocalMediaSearchIndex()
      ..upsert(LocalMediaDocument(
        id: 'coast-1', title: 'رحلة الساحل', fileName: 'IMG_1001.jpg',
        mediaType: 'صور', createdAt: DateTime(2026, 7, 1),
        location: 'الساحل الشمالي', tags: ['بحر', 'مصيف'],
        albums: ['الصيف'], people: ['أحمد'],
      ))
      ..upsert(LocalMediaDocument(
        id: 'wedding-1', title: 'فرح محمد', fileName: 'wedding.jpg',
        mediaType: 'صور', createdAt: DateTime(2025, 9, 2),
        people: ['محمد'], tags: ['فرح', 'زفاف'], albums: ['مناسبات'],
      ))
      ..upsert(LocalMediaDocument(
        id: 'birthday-1', title: 'عيد ميلاد مازن', fileName: 'party.mp4',
        mediaType: 'فيديو', createdAt: DateTime(2026, 1, 5),
        people: ['مازن'], tags: ['عيد ميلاد', 'كيك'],
      ));
  });

  test('Arabic natural-language terms find metadata matches offline', () {
    expect(index.search('صور الساحل').first.document.id, 'coast-1');
    expect(index.search('فرح محمد').first.document.id, 'wedding-1');
    expect(index.search('عيد ميلاد مازن').first.document.id, 'birthday-1');
  });

  test('Arabic normalization handles alef forms, diacritics and ta marbuta', () {
    expect(LocalMediaSearchIndex.normalize('إِجازةٌ'), 'اجازه');
    expect(LocalMediaSearchIndex.normalize('الصور'), 'الصور');
  });

  test('explicit correction boosts the chosen result for the same query', () {
    index.learnCorrection(query: 'صور الساحل', documentId: 'wedding-1');
    final results = index.search('صور الساحل');
    expect(results.first.document.id, 'wedding-1');
    expect(results.first.reason, contains('صححه المستخدم'));
  });

  test('sorting and grouping are deterministic', () {
    final newest = index.search('صور', sort: LocalMediaSort.newest);
    expect(newest.first.document.id, 'coast-1');
    final grouped = index.groupResults(index.search(
      'صور', group: LocalMediaGroup.mediaType,
    ));
    expect(grouped.keys, contains('صور'));
  });

  test('rejects correction to unknown documents and empty searches', () {
    expect(() => index.learnCorrection(query: 'query', documentId: 'missing'),
        throwsArgumentError);
    expect(index.search('   '), isEmpty);
  });
}
