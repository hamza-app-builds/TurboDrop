import 'local_media_search.dart';

/// Point 36 — smart occasion search protocol.
///
/// Parses an Arabic request such as «صور الساحل», «صور فرح محمد» or
/// «صور عيد ميلاد مازن» into media type, occasion, person and place,
/// ranks local items by weighted evidence, groups them into a sendable
/// album, and learns from user corrections. Signals come from on-device
/// models/metadata supplied by the caller; this unit claims no model of
/// its own and never uploads anything.
enum OccasionKind { coast, wedding, birthday, trip, family, unknown }

class OccasionItem {
  const OccasionItem({
    required this.id,
    required this.mediaType,
    required this.createdAt,
    this.people = const [],
    this.place = '',
    this.tags = const [],
    this.sceneLabels = const {},
    this.ocrText = '',
    this.album = '',
  });
  final String id, mediaType, place, ocrText, album;
  final DateTime createdAt;
  final List<String> people, tags;

  /// Local scene-model labels with confidence 0..1 (e.g. beach: 0.9).
  final Map<String, double> sceneLabels;
}

class OccasionQuery {
  const OccasionQuery({
    required this.raw,
    required this.mediaType,
    required this.occasion,
    required this.person,
    required this.place,
  });
  final String raw, mediaType, person, place;
  final OccasionKind occasion;
  String get signature =>
      '${occasion.name}|${LocalMediaSearchIndex.normalize(person)}|'
      '${LocalMediaSearchIndex.normalize(place)}|$mediaType';
}

class OccasionHit {
  const OccasionHit(this.item, this.score, this.reasons);
  final OccasionItem item;
  final double score;
  final List<String> reasons;
  String get tier => score >= 0.75
      ? 'مؤكد'
      : score >= 0.45
          ? 'مرجح'
          : 'يحتاج تأكيد';
}

class OccasionAlbum {
  const OccasionAlbum(this.title, this.hits);
  final String title;
  final List<OccasionHit> hits;
}

class OccasionSearch {
  final Map<String, OccasionItem> _items = {};
  final Map<String, Set<String>> _confirmed = {};
  final Map<String, Set<String>> _rejected = {};

  static const _occasions = <OccasionKind, List<String>>{
    OccasionKind.coast: ['ساحل', 'بحر', 'شاطي', 'شاطئ', 'مصيف', 'beach', 'sea'],
    OccasionKind.wedding: ['فرح', 'زفاف', 'عرس', 'wedding'],
    OccasionKind.birthday: ['عيد ميلاد', 'ميلاد', 'birthday', 'كيك'],
    OccasionKind.trip: ['رحله', 'سفر', 'فسحه', 'trip'],
    OccasionKind.family: ['عائله', 'عيله', 'family'],
  };
  static const _sceneFor = <OccasionKind, List<String>>{
    OccasionKind.coast: ['beach', 'sea', 'coast', 'pool'],
    OccasionKind.wedding: ['wedding', 'bride', 'groom', 'hall'],
    OccasionKind.birthday: ['birthday', 'cake', 'candles', 'party'],
    OccasionKind.trip: ['travel', 'landmark', 'mountain', 'city'],
    OccasionKind.family: ['family', 'group', 'home'],
  };
  static const _fillers = {
    'صور', 'صوره', 'فيديو', 'فيديوهات', 'عاوز', 'هات', 'جيب', 'بتاعه',
    'بتاع', 'في', 'من', 'ال', 'لي', 'كل',
  };

  void upsert(OccasionItem item) {
    if (item.id.trim().isEmpty) throw ArgumentError.value(item.id, 'id');
    _items[item.id] = item;
  }

  void remove(String id) => _items.remove(id);

  OccasionQuery parse(String raw) {
    final text = LocalMediaSearchIndex.normalize(raw);
    var mediaType = '';
    if (text.contains('فيديو')) mediaType = 'فيديو';
    if (text.contains('صور') || text.contains('صوره')) mediaType = 'صور';

    var occasion = OccasionKind.unknown;
    var rest = text;
    for (final entry in _occasions.entries) {
      for (final word in entry.value) {
        final w = LocalMediaSearchIndex.normalize(word);
        if (rest.contains(w)) {
          occasion = entry.key;
          rest = rest.replaceAll(w, ' ');
          break;
        }
      }
      if (occasion != OccasionKind.unknown) break;
    }

    // Known people/places in the index win over leftover tokens.
    var person = '', place = '';
    for (final item in _items.values) {
      for (final p in item.people) {
        if (text.contains(LocalMediaSearchIndex.normalize(p))) person = p;
      }
      if (item.place.isNotEmpty &&
          text.contains(LocalMediaSearchIndex.normalize(item.place))) {
        place = item.place;
      }
    }
    if (person.isEmpty) {
      final tokens = rest
          .split(' ')
          .where((t) => t.isNotEmpty && !_fillers.contains(t))
          .toList();
      if (tokens.isNotEmpty) person = tokens.join(' ');
    }
    return OccasionQuery(
      raw: raw,
      mediaType: mediaType,
      occasion: occasion,
      person: person,
      place: place,
    );
  }

  /// User correction: confirm or reject an item for this query. Learning
  /// generalises to items sharing occasion/person/place signals.
  void learn(OccasionQuery query, String itemId, {required bool confirmed}) {
    if (!_items.containsKey(itemId)) {
      throw ArgumentError.value(itemId, 'itemId', 'unknown item');
    }
    final target = confirmed ? _confirmed : _rejected;
    final other = confirmed ? _rejected : _confirmed;
    target.putIfAbsent(query.signature, () => {}).add(itemId);
    other[query.signature]?.remove(itemId);
  }

  List<OccasionHit> search(String raw, {double minScore = 0.2}) {
    final query = parse(raw);
    final hits = <OccasionHit>[];
    for (final item in _items.values) {
      final hit = _score(query, item);
      if (hit != null && hit.score >= minScore) hits.add(hit);
    }
    final confirmedForQuery = _confirmed[query.signature] ?? const <String>{};
    hits.sort((a, b) {
      final aConfirmed = confirmedForQuery.contains(a.item.id);
      final bConfirmed = confirmedForQuery.contains(b.item.id);
      if (aConfirmed != bConfirmed) return aConfirmed ? -1 : 1;
      final byScore = b.score.compareTo(a.score);
      return byScore != 0
          ? byScore
          : b.item.createdAt.compareTo(a.item.createdAt);
    });
    return List.unmodifiable(hits);
  }

  /// Group hits into one sendable album titled from the understood query.
  OccasionAlbum album(String raw) {
    final query = parse(raw);
    final label = switch (query.occasion) {
      OccasionKind.coast => 'الساحل',
      OccasionKind.wedding => 'فرح',
      OccasionKind.birthday => 'عيد ميلاد',
      OccasionKind.trip => 'رحلة',
      OccasionKind.family => 'العائلة',
      OccasionKind.unknown => 'تجميعة',
    };
    final who = query.person.isEmpty ? '' : ' ${query.person}';
    return OccasionAlbum('$label$who', search(raw));
  }

  OccasionHit? _score(OccasionQuery q, OccasionItem item) {
    if (q.mediaType.isNotEmpty && item.mediaType != q.mediaType) return null;
    var score = 0.0;
    final reasons = <String>[];
    final norm = LocalMediaSearchIndex.normalize;
    final tags = item.tags.map(norm).toSet();

    if (q.occasion != OccasionKind.unknown) {
      final words = _occasions[q.occasion]!.map(norm);
      if (words.any(tags.contains) ||
          words.any((w) => norm(item.album).contains(w))) {
        score += 0.45;
        reasons.add('موسومة بنفس المناسبة');
      }
      var scene = 0.0;
      for (final label in _sceneFor[q.occasion]!) {
        scene = scene > (item.sceneLabels[label] ?? 0)
            ? scene
            : (item.sceneLabels[label] ?? 0);
      }
      if (scene > 0) {
        score += 0.35 * scene;
        reasons.add('مشهد محلي مطابق بثقة ${(scene * 100).round()}٪');
      }
      if (words.any((w) => norm(item.ocrText).contains(w))) {
        score += 0.15;
        reasons.add('نص داخل الصورة يذكر المناسبة');
      }
    }
    if (q.person.isNotEmpty) {
      if (item.people.map(norm).contains(norm(q.person))) {
        score += 0.4;
        reasons.add('${q.person} معروف في الصورة');
      } else if (q.occasion != OccasionKind.unknown) {
        score -= 0.1;
      }
    }
    if (q.place.isNotEmpty && norm(item.place) == norm(q.place)) {
      score += 0.3;
      reasons.add('نفس المكان: ${q.place}');
    }

    // Correction learning, generalised by shared signals.
    final confirmed = _confirmed[q.signature] ?? const <String>{};
    final rejected = _rejected[q.signature] ?? const <String>{};
    if (rejected.contains(item.id)) return null;
    if (confirmed.contains(item.id)) {
      score += 0.5;
      reasons.add('أكدتها بنفسك قبل كده');
    } else if (confirmed.isNotEmpty) {
      final similar = confirmed.any((id) {
        final other = _items[id];
        if (other == null) return false;
        final sharedPerson =
            other.people.toSet().intersection(item.people.toSet()).isNotEmpty;
        final sharedPlace =
            other.place.isNotEmpty && other.place == item.place;
        final sharedTags =
            other.tags.toSet().intersection(item.tags.toSet()).isNotEmpty;
        return sharedPerson || sharedPlace || sharedTags;
      });
      if (similar) {
        score += 0.15;
        reasons.add('شبيهة بما أكدته قبل كده');
      }
    }
    if (score <= 0) return null;
    return OccasionHit(item, score.clamp(0, 1).toDouble(), reasons);
  }
}