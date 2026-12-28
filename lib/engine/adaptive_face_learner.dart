import 'dart:math' as math;

import 'face_embedding_clusterer.dart';

/// Adaptive on-device face learning from user naming (point 12).
///
/// The user names a photo's owner (e.g. «حمزة»); the learner stores that
/// face fingerprint in the person's file. New faces matching with high
/// confidence route automatically, medium confidence asks for one-tap
/// confirmation, low stays unknown. Every confirmation or correction
/// updates the person's model, so sorting improves over time — without
/// full retraining and without any data leaving the device.
///
/// Embeddings come from a separately audited on-device model; thresholds
/// must be calibrated for that exact model/version on a representative
/// set. This unit never reads image bytes or contacts a network.
enum FaceRoute { automatic, needsConfirmation, unknown }

class FaceDecision {
  const FaceDecision({
    required this.route,
    required this.personId,
    required this.personName,
    required this.confidence,
    required this.reason,
  });

  final FaceRoute route;
  final String? personId;
  final String? personName;

  /// Cosine similarity to the best person, in [-1, 1]; null when no
  /// person is enrolled yet.
  final double? confidence;
  final String reason;
}

class _Person {
  _Person(this.id, this.name, this.dimension)
    : sum = List<double>.filled(dimension, 0),
      examples = [],
      hardExamples = [],
      negatives = [];

  final String id;
  String name;
  final int dimension;
  List<double> sum;
  final List<List<double>> examples;
  final List<List<double>> hardExamples;
  final List<List<double>> negatives;
  int confirmations = 0;
  int corrections = 0;

  List<double> get centroid {
    final length = _norm(sum);
    return length <= 1e-12
        ? List<double>.of(sum)
        : sum.map((v) => v / length).toList(growable: false);
  }
}

class AdaptiveFaceLearner {
  AdaptiveFaceLearner({
    this.automaticThreshold = 0.72,
    this.confirmationThreshold = 0.55,
    this.minimumSeparation = 0.05,
    this.maxExamplesPerPerson = 64,
  }) {
    if (automaticThreshold <= confirmationThreshold ||
        confirmationThreshold < -1 ||
        automaticThreshold > 1) {
      throw ArgumentError('Thresholds must satisfy -1 <= confirm < auto <= 1.');
    }
  }

  final double automaticThreshold;
  final double confirmationThreshold;
  final double minimumSeparation;
  final int maxExamplesPerPerson;

  final Map<String, _Person> _people = {};
  int _nextId = 1;
  int? _dimension;

  List<({String id, String name, int examples})> get people =>
      List.unmodifiable([
        for (final p in _people.values)
          (id: p.id, name: p.name, examples: p.examples.length),
      ]);

  /// Enroll or extend a named person from user-labeled faces.
  String enroll(String name, List<FaceEmbeddingRecord> faces) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw ArgumentError('Name must not be empty.');
    if (faces.isEmpty) throw ArgumentError('At least one face is required.');
    _checkDimension(faces.first.embedding.length);
    final existing = _people.values.where((p) => p.name == trimmed);
    final person = existing.isNotEmpty
        ? existing.first
        : _Person('person_${_nextId++}', trimmed, _dimension!);
    _people[person.id] = person;
    for (final face in faces) {
      _checkDimension(face.embedding.length);
      _addExample(person, _unit(face.embedding), hard: false);
    }
    return person.id;
  }

  FaceDecision classify(FaceEmbeddingRecord face) {
    if (_people.isEmpty) {
      return const FaceDecision(
        route: FaceRoute.unknown,
        personId: null,
        personName: null,
        confidence: null,
        reason: 'لا أشخاص مسجلون بعد — سمِّ صورة ليتعلم.',
      );
    }
    _checkDimension(face.embedding.length);
    final unit = _unit(face.embedding);
    _Person? best;
    var bestScore = -2.0;
    var secondScore = -2.0;
    for (final person in _people.values) {
      var score = _cosine(unit, person.centroid);
      // Hard examples can only raise the score: they capture poses the
      // centroid smooths away.
      for (final hard in person.hardExamples) {
        score = math.max(score, _cosine(unit, hard));
      }
      // A corrected-away face vetoes automatic routing to this person.
      for (final negative in person.negatives) {
        if (_cosine(unit, negative) >= automaticThreshold) {
          score = math.min(score, confirmationThreshold - 0.01);
        }
      }
      if (score > bestScore) {
        secondScore = bestScore;
        bestScore = score;
        best = person;
      } else if (score > secondScore) {
        secondScore = score;
      }
    }
    final person = best!;
    final separated =
        secondScore < -1 || bestScore - secondScore >= minimumSeparation;
    if (bestScore >= automaticThreshold && separated) {
      return FaceDecision(
        route: FaceRoute.automatic,
        personId: person.id,
        personName: person.name,
        confidence: bestScore,
        reason: 'مطابقة قوية لبصمة ${person.name} — تُفرز تلقائيًا.',
      );
    }
    if (bestScore >= confirmationThreshold) {
      return FaceDecision(
        route: FaceRoute.needsConfirmation,
        personId: person.id,
        personName: person.name,
        confidence: bestScore,
        reason: separated
            ? 'تشبه ${person.name} — أكّد بنقرة ليتعلم أكثر.'
            : 'تشبه أكثر من شخص — أكّد صاحبها بنقرة.',
      );
    }
    return FaceDecision(
      route: FaceRoute.unknown,
      personId: null,
      personName: null,
      confidence: bestScore,
      reason: 'غير معروف — سمِّ صاحبها ليتعلم.',
    );
  }

  /// User confirmed the suggested person: learn from this face.
  void confirm(String personId, FaceEmbeddingRecord face) {
    final person = _require(personId);
    _checkDimension(face.embedding.length);
    final unit = _unit(face.embedding);
    final hard = _cosine(unit, person.centroid) < automaticThreshold;
    _addExample(person, unit, hard: hard);
    person.confirmations++;
  }

  /// User corrected a wrong suggestion: remove influence from the wrong
  /// person (negative example) and teach the right one.
  void correct({
    required String wrongPersonId,
    required String rightPersonId,
    required FaceEmbeddingRecord face,
  }) {
    if (wrongPersonId == rightPersonId) {
      throw ArgumentError('Wrong and right person must differ.');
    }
    final wrong = _require(wrongPersonId);
    final right = _require(rightPersonId);
    _checkDimension(face.embedding.length);
    final unit = _unit(face.embedding);
    wrong.negatives.add(unit);
    if (wrong.negatives.length > maxExamplesPerPerson) {
      wrong.negatives.removeAt(0);
    }
    wrong.corrections++;
    _addExample(right, unit, hard: true);
    right.corrections++;
  }

  void rename(String personId, String newName) {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) throw ArgumentError('Name must not be empty.');
    _require(personId).name = trimmed;
  }

  /// Merge [fromId] into [intoId] (same person enrolled twice).
  void merge(String fromId, String intoId) {
    if (fromId == intoId) throw ArgumentError('Cannot merge into itself.');
    final from = _require(fromId);
    final into = _require(intoId);
    for (final example in from.examples) {
      _addExample(into, example, hard: false);
    }
    into.hardExamples.addAll(from.hardExamples);
    into.negatives.addAll(from.negatives);
    _people.remove(fromId);
  }

  void deletePerson(String personId) => _people.remove(personId);

  void wipeAll() {
    _people.clear();
    _dimension = null;
  }

  Map<String, Object?> toJson() => {
    'version': 1,
    'dimension': _dimension,
    'nextId': _nextId,
    'people': [
      for (final p in _people.values)
        {
          'id': p.id,
          'name': p.name,
          'examples': p.examples,
          'hardExamples': p.hardExamples,
          'negatives': p.negatives,
          'confirmations': p.confirmations,
          'corrections': p.corrections,
        },
    ],
  };

  static AdaptiveFaceLearner fromJson(
    Map<String, Object?> json, {
    double automaticThreshold = 0.72,
    double confirmationThreshold = 0.55,
  }) {
    if (json['version'] != 1) throw ArgumentError('Unsupported version.');
    final learner = AdaptiveFaceLearner(
      automaticThreshold: automaticThreshold,
      confirmationThreshold: confirmationThreshold,
    );
    learner._dimension = json['dimension'] as int?;
    learner._nextId = (json['nextId'] as int?) ?? 1;
    for (final raw in (json['people'] as List? ?? const [])) {
      final map = (raw as Map).cast<String, Object?>();
      List<List<double>> vectors(String key) => [
        for (final v in (map[key] as List? ?? const []))
          [for (final n in (v as List)) (n as num).toDouble()],
      ];
      final examples = vectors('examples');
      if (examples.isEmpty) continue;
      final person = _Person(
        map['id'] as String,
        map['name'] as String,
        examples.first.length,
      );
      for (final e in examples) {
        learner._addExample(person, e, hard: false);
      }
      person.hardExamples.addAll(vectors('hardExamples'));
      person.negatives.addAll(vectors('negatives'));
      person.confirmations = (map['confirmations'] as int?) ?? 0;
      person.corrections = (map['corrections'] as int?) ?? 0;
      learner._people[person.id] = person;
    }
    return learner;
  }

  void _addExample(_Person person, List<double> unit, {required bool hard}) {
    person.examples.add(unit);
    for (var i = 0; i < person.dimension; i++) {
      person.sum[i] += unit[i];
    }
    if (hard) {
      person.hardExamples.add(unit);
      if (person.hardExamples.length > 16) person.hardExamples.removeAt(0);
    }
    while (person.examples.length > maxExamplesPerPerson) {
      final removed = person.examples.removeAt(0);
      for (var i = 0; i < person.dimension; i++) {
        person.sum[i] -= removed[i];
      }
    }
  }

  _Person _require(String id) {
    final person = _people[id];
    if (person == null) throw ArgumentError('Unknown person: $id');
    return person;
  }

  void _checkDimension(int dimension) {
    _dimension ??= dimension;
    if (_dimension != dimension) {
      throw ArgumentError('Embedding dimension mismatch.');
    }
  }
}

List<double> _unit(List<double> v) {
  final n = _norm(v);
  return v.map((x) => x / n).toList(growable: false);
}

double _norm(List<double> v) =>
    math.sqrt(v.fold(0.0, (sum, x) => sum + x * x));

double _cosine(List<double> a, List<double> b) {
  var dot = 0.0;
  for (var i = 0; i < a.length; i++) {
    dot += a[i] * b[i];
  }
  return dot.clamp(-1.0, 1.0);
}