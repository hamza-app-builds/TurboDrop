import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

/// Point 13 — local Arabic search over an encrypted inverted index.
///
/// Extends the metadata-only local media search foundation: documents
/// carry OCR text and audio transcripts, terms are Arabic-normalized and
/// lightly stemmed, ranking is field-weighted TF-IDF with phrase, prefix
/// and one-edit typo tolerance, and the whole index persists only as an
/// AES-256-GCM sealed blob. The key is supplied by the caller (hardware
/// vault, point 19); this unit never stores or derives it, and the sealed
/// form contains no plaintext titles, names or OCR text. Nothing leaves
/// the device. Semantic embeddings are NOT claimed here: they arrive with
/// a real embedded model under point 40's claim gate.
class ArabicSearchDocument {
  const ArabicSearchDocument({
    required this.id,
    required this.title,
    this.fileName = '',
    this.people = const [],
    this.place = '',
    this.tags = const [],
    this.ocrText = '',
    this.transcript = '',
    this.createdAt,
  });

  final String id;
  final String title;
  final String fileName;
  final List<String> people;
  final String place;
  final List<String> tags;

  /// Text read from the image/document by the local OCR model.
  final String ocrText;

  /// Text transcribed from audio/video by the local speech model.
  final String transcript;
  final DateTime? createdAt;

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'fileName': fileName,
        'people': people,
        'place': place,
        'tags': tags,
        'ocrText': ocrText,
        'transcript': transcript,
        'createdAt': createdAt?.toIso8601String(),
      };

  factory ArabicSearchDocument.fromJson(Map<String, Object?> json) {
    List<String> strings(String key) {
      final value = json[key];
      if (value is! List || value.any((e) => e is! String)) {
        throw FormatException('Invalid $key in search document.');
      }
      return List<String>.from(value);
    }

    String text(String key) {
      final value = json[key];
      if (value is! String) {
        throw FormatException('Invalid $key in search document.');
      }
      return value;
    }

    final created = json['createdAt'];
    return ArabicSearchDocument(
      id: text('id'),
      title: text('title'),
      fileName: text('fileName'),
      people: strings('people'),
      place: text('place'),
      tags: strings('tags'),
      ocrText: text('ocrText'),
      transcript: text('transcript'),
      createdAt: created == null ? null : DateTime.parse(created as String),
    );
  }
}

class ArabicSearchHit {
  const ArabicSearchHit({
    required this.document,
    required this.score,
    required this.reason,
    required this.matchedTerms,
  });

  final ArabicSearchDocument document;
  final double score;

  /// Arabic explanation naming where the match came from.
  final String reason;
  final List<String> matchedTerms;
}

class ArabicSearchIndex {
  ArabicSearchIndex({this.maxDocuments = 50000}) {
    if (maxDocuments < 1) {
      throw ArgumentError.value(maxDocuments, 'maxDocuments');
    }
  }

  final int maxDocuments;
  final Map<String, ArabicSearchDocument> _documents = {};

  /// term -> documentId -> weighted term frequency.
  final Map<String, Map<String, double>> _postings = {};

  /// documentId -> terms it contributed, for clean removal.
  final Map<String, Set<String>> _docTerms = {};

  /// normalized query -> document the user confirmed for it.
  final Map<String, String> _corrections = {};

  int get documentCount => _documents.length;
  int get termCount => _postings.length;

  static const _fieldWeights = <String, double>{
    'title': 3,
    'people': 3,
    'tags': 2,
    'place': 2,
    'fileName': 1.5,
    'ocrText': 1,
    'transcript': 1,
  };

  void upsert(ArabicSearchDocument document) {
    if (document.id.trim().isEmpty) {
      throw ArgumentError.value(document.id, 'id');
    }
    if (!_documents.containsKey(document.id) &&
        _documents.length >= maxDocuments) {
      throw StateError('Search index is full ($maxDocuments documents).');
    }
    remove(document.id);
    _documents[document.id] = document;
    final terms = <String>{};
    void addField(String field, String text) {
      final weight = _fieldWeights[field]!;
      for (final term in tokenize(text)) {
        terms.add(term);
        final posting = _postings.putIfAbsent(term, () => {});
        posting[document.id] = (posting[document.id] ?? 0) + weight;
      }
    }

    addField('title', document.title);
    addField('fileName', document.fileName);
    addField('place', document.place);
    addField('ocrText', document.ocrText);
    addField('transcript', document.transcript);
    for (final person in document.people) {
      addField('people', person);
    }
    for (final tag in document.tags) {
      addField('tags', tag);
    }
    _docTerms[document.id] = terms;
  }

  void remove(String id) {
    _documents.remove(id);
    final terms = _docTerms.remove(id);
    if (terms == null) return;
    for (final term in terms) {
      final posting = _postings[term];
      if (posting == null) continue;
      posting.remove(id);
      if (posting.isEmpty) _postings.remove(term);
    }
    _corrections.removeWhere((_, docId) => docId == id);
  }

  /// The user picked [documentId] for [query]; it wins next time.
  void learnCorrection({required String query, required String documentId}) {
    final normalized = normalize(query);
    if (normalized.isEmpty || !_documents.containsKey(documentId)) {
      throw ArgumentError('A non-empty query and existing document '
          'are required.');
    }
    _corrections[normalized] = documentId;
  }

  int get correctionCount => _corrections.length;

  /// Undoes one learned correction. Returns false when none existed, so
  /// callers can tell the user honestly instead of claiming an undo.
  bool forgetCorrection(String query) =>
      _corrections.remove(normalize(query)) != null;

  /// Drops every learned correction; documents and postings stay.
  int clearCorrections() {
    final removed = _corrections.length;
    _corrections.clear();
    return removed;
  }

  /// Privacy wipe: documents, postings and corrections all go. Sealing
  /// after a wipe persists an empty index, so deletion is durable once
  /// the caller saves (or deletes the sealed file outright).
  void wipe() {
    _documents.clear();
    _postings.clear();
    _docTerms.clear();
    _corrections.clear();
  }

  List<ArabicSearchHit> search(String query, {int limit = 50}) {
    if (limit < 1) throw ArgumentError.value(limit, 'limit');
    final queryTerms = tokenize(query).toSet();
    if (queryTerms.isEmpty || _documents.isEmpty) return const [];

    final scores = <String, double>{};
    final matched = <String, Set<String>>{};
    final total = _documents.length;

    void addScore(String docId, double value, String term) {
      scores[docId] = (scores[docId] ?? 0) + value;
      matched.putIfAbsent(docId, () => {}).add(term);
    }

    for (final term in queryTerms) {
      // Exact and stemmed terms share postings because tokenize stems.
      final exact = _postings[term];
      if (exact != null) {
        final idf = log(1 + total / exact.length);
        exact.forEach((docId, tf) => addScore(docId, tf * idf, term));
      }
      // Prefix matches (typing «حمز» finds «حمزة») at reduced weight.
      if (term.length >= 3) {
        for (final indexed in _postings.keys) {
          if (indexed == term || !indexed.startsWith(term)) continue;
          final posting = _postings[indexed]!;
          final idf = log(1 + total / posting.length);
          posting.forEach(
              (docId, tf) => addScore(docId, tf * idf * 0.5, term));
        }
      }
      // One-edit typo tolerance for longer terms only, lowest weight.
      if (term.length >= 4 && exact == null) {
        for (final indexed in _postings.keys) {
          if ((indexed.length - term.length).abs() > 1) continue;
          if (!_withinOneEdit(term, indexed)) continue;
          final posting = _postings[indexed]!;
          final idf = log(1 + total / posting.length);
          posting.forEach(
              (docId, tf) => addScore(docId, tf * idf * 0.35, term));
        }
      }
    }

    final normalizedQuery = normalize(query);
    final correctedId = _corrections[normalizedQuery];
    final hits = <ArabicSearchHit>[];
    scores.forEach((docId, score) {
      final document = _documents[docId]!;
      var value = score;
      // Phrase bonus when the whole query appears in title or OCR text.
      final haystack =
          '${normalize(document.title)} ${normalize(document.ocrText)}';
      if (normalizedQuery.length > 2 && haystack.contains(normalizedQuery)) {
        value *= 1.5;
      }
      if (docId == correctedId) value += 1000;
      final terms = matched[docId]!.toList()..sort();
      hits.add(ArabicSearchHit(
        document: document,
        score: value,
        matchedTerms: List.unmodifiable(terms),
        reason: docId == correctedId
            ? 'اختيار أكدته بنفسك لهذا البحث'
            : 'طابق ${terms.length} من ${queryTerms.length} كلمات '
                'في الاسم أو الأشخاص أو النص المقروء محليًا',
      ));
    });
    // A corrected document with no term overlap still surfaces first.
    if (correctedId != null && !scores.containsKey(correctedId)) {
      final document = _documents[correctedId];
      if (document != null) {
        hits.add(ArabicSearchHit(
          document: document,
          score: 1000,
          matchedTerms: const [],
          reason: 'اختيار أكدته بنفسك لهذا البحث',
        ));
      }
    }
    hits.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      final aDate = a.document.createdAt;
      final bDate = b.document.createdAt;
      if (aDate != null && bDate != null) return bDate.compareTo(aDate);
      return a.document.id.compareTo(b.document.id);
    });
    return List.unmodifiable(hits.take(limit));
  }

  // --- Arabic text handling -------------------------------------------------

  /// Normalizes Arabic for search: strips diacritics/tatweel, unifies
  /// alef/hamza/ya/ta-marbuta forms, and maps Arabic-Indic digits.
  static String normalize(String input) {
    var value = input.toLowerCase();
    value = value.replaceAll(RegExp(r'[\u064B-\u065F\u0670\u0640]'), '');
    value = value
        .replaceAll(RegExp('[إأآٱ]'), 'ا')
        .replaceAll('ؤ', 'و')
        .replaceAll('ئ', 'ي')
        .replaceAll('ى', 'ي')
        .replaceAll('ة', 'ه');
    value = value.replaceAllMapped(RegExp(r'[\u0660-\u0669\u06F0-\u06F9]'),
        (m) {
      final code = m[0]!.codeUnitAt(0);
      final digit = code >= 0x06F0 ? code - 0x06F0 : code - 0x0660;
      return '$digit';
    });
    value = value.replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ');
    return value.trim().replaceAll(RegExp(r'\s+'), ' ');
  }

  /// Light stemming: drops the definite article and common clitics so
  /// «الساحل» and «ساحل» and «بالساحل» meet, without a full morphology
  /// engine. Short words are left untouched to avoid false merges.
  static String stem(String term) {
    var value = term;
    if (value.length >= 5) {
      for (final prefix in const ['وال', 'بال', 'كال', 'فال', 'ال']) {
        if (value.startsWith(prefix) && value.length - prefix.length >= 3) {
          value = value.substring(prefix.length);
          break;
        }
      }
    }
    if (value.length >= 5) {
      for (final suffix in const ['هما', 'هم', 'ها', 'نا', 'كم', 'ين', 'ون']) {
        if (value.endsWith(suffix) && value.length - suffix.length >= 3) {
          value = value.substring(0, value.length - suffix.length);
          break;
        }
      }
    }
    return value;
  }

  static List<String> tokenize(String text) => normalize(text)
      .split(' ')
      .where((term) => term.isNotEmpty)
      .map(stem)
      .toList();

  static bool _withinOneEdit(String a, String b) {
    if (a == b) return true;
    final la = a.length;
    final lb = b.length;
    if ((la - lb).abs() > 1) return false;
    var i = 0;
    var j = 0;
    var edits = 0;
    while (i < la && j < lb) {
      if (a[i] == b[j]) {
        i++;
        j++;
        continue;
      }
      if (++edits > 1) return false;
      if (la > lb) {
        i++;
      } else if (lb > la) {
        j++;
      } else {
        i++;
        j++;
      }
    }
    return edits + (la - i) + (lb - j) <= 1;
  }

  // --- Encrypted persistence ------------------------------------------------

  static final AesGcm _aead = AesGcm.with256bits();
  static final Random _random = Random.secure();
  static const _aad = 'TurboDrop/v1/arabic-search-index';

  /// Seals the index with [key] (from the hardware vault). The result is
  /// safe to write to disk: no title, name or OCR text appears in it.
  Future<Map<String, Object?>> seal(SecretKey key) async {
    final payload = jsonEncode({
      'version': 1,
      'documents': _documents.values.map((d) => d.toJson()).toList(),
      'corrections': _corrections,
    });
    final nonce = List<int>.generate(12, (_) => _random.nextInt(256));
    final box = await _aead.encrypt(
      utf8.encode(payload),
      secretKey: key,
      nonce: nonce,
      aad: utf8.encode(_aad),
    );
    return {
      'version': 1,
      'nonce': base64Encode(box.nonce),
      'cipherText': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    };
  }

  /// Opens a sealed index. Wrong key or any tampering fails closed with
  /// [SecretBoxAuthenticationError]; nothing is partially loaded.
  static Future<ArabicSearchIndex> open(
    Map<String, Object?> sealed,
    SecretKey key, {
    int maxDocuments = 50000,
  }) async {
    if (sealed['version'] != 1) {
      throw const FormatException('Unsupported search index version.');
    }
    List<int> bytes(String field) {
      final value = sealed[field];
      if (value is! String) {
        throw FormatException('Invalid $field in sealed search index.');
      }
      return base64Decode(value);
    }

    final nonce = bytes('nonce');
    final mac = bytes('mac');
    if (nonce.length != 12 || mac.length != 16) {
      throw const FormatException('Invalid sealed search index lengths.');
    }
    final clear = await _aead.decrypt(
      SecretBox(bytes('cipherText'), nonce: nonce, mac: Mac(mac)),
      secretKey: key,
      aad: utf8.encode(_aad),
    );
    final decoded = jsonDecode(utf8.decode(clear));
    if (decoded is! Map<String, Object?> || decoded['version'] != 1) {
      throw const FormatException('Invalid search index payload.');
    }
    final documents = decoded['documents'];
    final corrections = decoded['corrections'];
    if (documents is! List || corrections is! Map) {
      throw const FormatException('Invalid search index payload.');
    }
    final index = ArabicSearchIndex(maxDocuments: maxDocuments);
    for (final entry in documents) {
      if (entry is! Map<String, Object?>) {
        throw const FormatException('Invalid search document entry.');
      }
      index.upsert(ArabicSearchDocument.fromJson(entry));
    }
    corrections.forEach((query, docId) {
      if (query is String && docId is String &&
          index._documents.containsKey(docId)) {
        index._corrections[query] = docId;
      }
    });
    return index;
  }
}