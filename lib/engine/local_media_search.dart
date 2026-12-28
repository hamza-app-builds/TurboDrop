import 'dart:collection';

/// Offline metadata search foundation. It does not perform OCR, face
/// recognition, semantic embeddings, or persist an encrypted index.
enum LocalMediaSort { relevance, newest, oldest }
enum LocalMediaGroup { none, mediaType, person, album }

class LocalMediaSearchIndex {
  final Map<String, LocalMediaDocument> _documents = {};
  final Map<String, String> _corrections = {};

  void upsert(LocalMediaDocument document) {
    if (document.id.trim().isEmpty) throw ArgumentError.value(document.id, 'id');
    _documents[document.id] = document;
  }

  void remove(String id) => _documents.remove(id);

  void learnCorrection({required String query, required String documentId}) {
    final normalized = normalize(query);
    if (normalized.isEmpty || !_documents.containsKey(documentId)) {
      throw ArgumentError('A non-empty query and existing document are required.');
    }
    _corrections[normalized] = documentId;
  }

  int get correctionCount => _corrections.length;

  /// Undoes one learned correction; false when none existed.
  bool forgetCorrection(String query) =>
      _corrections.remove(normalize(query)) != null;

  int clearCorrections() {
    final removed = _corrections.length;
    _corrections.clear();
    return removed;
  }

  List<LocalMediaSearchResult> search(
    String query, {
    LocalMediaSort sort = LocalMediaSort.relevance,
    LocalMediaGroup group = LocalMediaGroup.none,
  }) {
    final normalized = normalize(query);
    if (normalized.isEmpty) return const [];
    final terms = normalized.split(' ').where((term) => term.isNotEmpty).toSet();
    final correctedId = _corrections[normalized];
    final results = <LocalMediaSearchResult>[];

    for (final document in _documents.values) {
      final joined = _searchableFields(document).map(normalize).join(' ');
      var matched = 0;
      for (final term in terms) {
        if (joined.contains(term)) matched++;
      }
      final corrected = document.id == correctedId;
      if (matched == 0 && !corrected) continue;
      var score = matched / terms.length;
      if (joined.contains(normalized)) score += 0.25;
      // Explicit user correction must outrank every automatic metadata match.
      if (corrected) score = 2.0;
      results.add(LocalMediaSearchResult(
        document: document,
        score: score,
        confidence: score >= 1 ? 1 : score.clamp(0, 1).toDouble(),
        reason: corrected
            ? 'اختيار سابق صححه المستخدم لهذا البحث'
            : 'تطابق بيانات الملف مع $matched من ${terms.length} كلمات',
        groupKey: _groupKey(document, group),
      ));
    }

    switch (sort) {
      case LocalMediaSort.relevance:
        results.sort((a, b) => b.score.compareTo(a.score));
        break;
      case LocalMediaSort.newest:
        results.sort((a, b) => b.document.createdAt.compareTo(a.document.createdAt));
        break;
      case LocalMediaSort.oldest:
        results.sort((a, b) => a.document.createdAt.compareTo(b.document.createdAt));
        break;
    }
    return List.unmodifiable(results);
  }

  Map<String, List<LocalMediaSearchResult>> groupResults(
    List<LocalMediaSearchResult> results,
  ) {
    final grouped = SplayTreeMap<String, List<LocalMediaSearchResult>>();
    for (final result in results) {
      grouped.putIfAbsent(result.groupKey, () => []).add(result);
    }
    return Map.unmodifiable({
      for (final entry in grouped.entries)
        entry.key: List<LocalMediaSearchResult>.unmodifiable(entry.value),
    });
  }

  static String normalize(String input) {
    var value = input.toLowerCase();
    value = value.replaceAll(RegExp(r'[\u064B-\u065F\u0670\u0640]'), '');
    value = value
        .replaceAll(RegExp('[إأآٱ]'), 'ا')
        .replaceAll('ى', 'ي')
        .replaceAll('ة', 'ه');
    value = value.replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ');
    return value.trim().replaceAll(RegExp(r'\s+'), ' ');
  }

  static List<String> _searchableFields(LocalMediaDocument d) => [
    d.title, d.fileName, d.mediaType, d.location, ...d.people, ...d.albums, ...d.tags,
  ];

  static String _groupKey(LocalMediaDocument d, LocalMediaGroup group) {
    switch (group) {
      case LocalMediaGroup.none: return 'الكل';
      case LocalMediaGroup.mediaType: return d.mediaType;
      case LocalMediaGroup.person: return d.people.isEmpty ? 'أشخاص غير محددين' : d.people.first;
      case LocalMediaGroup.album: return d.albums.isEmpty ? 'بدون ألبوم' : d.albums.first;
    }
  }
}

class LocalMediaDocument {
  const LocalMediaDocument({
    required this.id, required this.title, required this.fileName,
    required this.mediaType, required this.createdAt,
    this.location = '', this.people = const [], this.albums = const [], this.tags = const [],
  });
  final String id, title, fileName, mediaType, location;
  final DateTime createdAt;
  final List<String> people, albums, tags;
}

class LocalMediaSearchResult {
  const LocalMediaSearchResult({
    required this.document, required this.score, required this.confidence,
    required this.reason, required this.groupKey,
  });
  final LocalMediaDocument document;
  final double score, confidence;
  final String reason, groupKey;
}
