import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/occasion_search.dart';

void main() {
  late OccasionSearch search;
  setUp(() {
    search = OccasionSearch()
      ..upsert(OccasionItem(
        id: 'coast1', mediaType: 'صور', createdAt: DateTime(2026, 7, 1),
        people: ['أحمد'], place: 'الساحل الشمالي', tags: ['بحر'],
        sceneLabels: {'beach': 0.92},
      ))
      ..upsert(OccasionItem(
        id: 'coast2', mediaType: 'صور', createdAt: DateTime(2026, 7, 2),
        people: ['أحمد'], place: 'الساحل الشمالي',
        sceneLabels: {'beach': 0.8},
      ))
      ..upsert(OccasionItem(
        id: 'wedding1', mediaType: 'صور', createdAt: DateTime(2025, 9, 2),
        people: ['محمد'], tags: ['فرح'], sceneLabels: {'wedding': 0.88},
      ))
      ..upsert(OccasionItem(
        id: 'weddingVideo', mediaType: 'فيديو',
        createdAt: DateTime(2025, 9, 2),
        people: ['محمد'], tags: ['فرح'],
      ))
      ..upsert(OccasionItem(
        id: 'birthday1', mediaType: 'صور', createdAt: DateTime(2026, 1, 5),
        people: ['مازن'], tags: ['عيد ميلاد'],
        sceneLabels: {'cake': 0.9}, ocrText: 'عيد ميلاد سعيد يا مازن',
      ))
      ..upsert(OccasionItem(
        id: 'random', mediaType: 'صور', createdAt: DateTime(2026, 2, 1),
        people: ['سارة'], tags: ['شغل'],
      ));
  });

  test('parses the three example requests', () {
    expect(search.parse('عاوز صور الساحل').occasion, OccasionKind.coast);
    final wedding = search.parse('صور فرح محمد');
    expect(wedding.occasion, OccasionKind.wedding);
    expect(wedding.person, 'محمد');
    expect(wedding.mediaType, 'صور');
    final birthday = search.parse('صور عيد ميلاد مازن');
    expect(birthday.occasion, OccasionKind.birthday);
    expect(birthday.person, 'مازن');
  });

  test('coast request sorts and groups coast photos only', () {
    final album = search.album('صور الساحل');
    expect(album.title, contains('الساحل'));
    expect(album.hits.map((h) => h.item.id), ['coast1', 'coast2']);
    expect(album.hits.first.tier, 'مؤكد');
    expect(album.hits.first.reasons.join(), contains('مشهد'));
  });

  test('wedding request respects media type and person', () {
    final hits = search.search('صور فرح محمد');
    expect(hits.map((h) => h.item.id), ['wedding1']);
    final videos = search.search('فيديو فرح محمد');
    expect(videos.map((h) => h.item.id), ['weddingVideo']);
  });

  test('birthday request uses tags, scene and OCR evidence', () {
    final hits = search.search('صور عيد ميلاد مازن');
    expect(hits.first.item.id, 'birthday1');
    expect(hits.first.score, greaterThan(0.9));
  });

  test('correction learning confirms, generalises and rejects', () {
    final query = search.parse('صور الساحل');
    search.learn(query, 'coast2', confirmed: true);
    var hits = search.search('صور الساحل');
    expect(hits.first.item.id, 'coast2');
    expect(hits.first.reasons.join(), contains('أكدتها'));
    // Similar coast1 is boosted by the shared person/place.
    expect(
      hits.firstWhere((h) => h.item.id == 'coast1').reasons.join(),
      contains('شبيهة'),
    );
    search.learn(query, 'coast2', confirmed: false);
    hits = search.search('صور الساحل');
    expect(hits.map((h) => h.item.id), isNot(contains('coast2')));
  });

  test('unknown occasion and empty index return nothing invented', () {
    expect(search.search('صور المريخ'), isEmpty);
    expect(OccasionSearch().search('صور الساحل'), isEmpty);
    expect(
      () => search.learn(search.parse('صور الساحل'), 'missing',
          confirmed: true),
      throwsArgumentError,
    );
  });
}