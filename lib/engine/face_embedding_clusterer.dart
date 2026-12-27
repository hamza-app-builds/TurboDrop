import 'dart:math' as math;

/// One detected face embedding belonging to a local media item.
///
/// The embedding is produced by a separately audited on-device model. This
/// class never reads image bytes, contacts a network, or infers a real identity.
class FaceEmbeddingRecord {
  FaceEmbeddingRecord({
    required this.mediaId,
    required this.faceIndex,
    required List<double> embedding,
  }) : embedding = List<double>.unmodifiable(embedding) {
    if (mediaId.trim().isEmpty) {
      throw ArgumentError.value(mediaId, 'mediaId', 'must not be empty');
    }
    if (faceIndex < 0) {
      throw ArgumentError.value(faceIndex, 'faceIndex', 'must be >= 0');
    }
    if (embedding.isEmpty ||
        embedding.any((value) => !value.isFinite) ||
        _norm(embedding) <= 1e-12) {
      throw ArgumentError('Embedding must contain finite non-zero values.');
    }
  }

  final String mediaId;
  final int faceIndex;
  final List<double> embedding;
}

/// An unnamed local cluster. A photo may appear in multiple groups when it
/// contains multiple people; callers should deduplicate media before transfer.
class FacePersonGroup {
  FacePersonGroup({
    required this.id,
    required Iterable<FaceEmbeddingRecord> faces,
    this.displayName,
  }) : faces = List<FaceEmbeddingRecord>.unmodifiable(faces);

  final String id;
  final String? displayName;
  final List<FaceEmbeddingRecord> faces;

  Set<String> get mediaIds =>
      Set<String>.unmodifiable(faces.map((face) => face.mediaId));

  int get faceCount => faces.length;
}

/// Deterministic centroid-based grouping for embeddings generated on-device.
///
/// The similarity threshold must be calibrated against a representative test
/// set for the exact embedding model/version. This class intentionally does
/// not choose or claim a universally safe threshold.
class FaceEmbeddingClusterer {
  const FaceEmbeddingClusterer._();

  static List<FacePersonGroup> cluster(
    List<FaceEmbeddingRecord> records, {
    required double similarityThreshold,
    double minimumSeparation = 0.04,
  }) {
    if (!similarityThreshold.isFinite ||
        similarityThreshold < -1 ||
        similarityThreshold > 1) {
      throw ArgumentError.value(
        similarityThreshold,
        'similarityThreshold',
        'must be between -1 and 1',
      );
    }
    if (!minimumSeparation.isFinite || minimumSeparation < 0) {
      throw ArgumentError.value(
        minimumSeparation,
        'minimumSeparation',
        'must be finite and >= 0',
      );
    }
    if (records.isEmpty) return const [];

    final dimension = records.first.embedding.length;
    if (records.any((record) => record.embedding.length != dimension)) {
      throw ArgumentError('All face embeddings must have the same dimension.');
    }

    final ordered = [...records]
      ..sort((a, b) {
        final byMedia = a.mediaId.compareTo(b.mediaId);
        return byMedia != 0 ? byMedia : a.faceIndex.compareTo(b.faceIndex);
      });

    final clusters = <_MutableFaceCluster>[];
    for (final record in ordered) {
      var bestIndex = -1;
      var bestScore = -2.0;
      var secondBestScore = -2.0;

      for (var index = 0; index < clusters.length; index++) {
        final score = _cosineSimilarity(
          record.embedding,
          clusters[index].centroid,
        );
        if (score > bestScore) {
          secondBestScore = bestScore;
          bestScore = score;
          bestIndex = index;
        } else if (score > secondBestScore) {
          secondBestScore = score;
        }
      }

      final clearlyBest =
          bestIndex >= 0 &&
          bestScore >= similarityThreshold &&
          (secondBestScore < -1 ||
              bestScore - secondBestScore >= minimumSeparation);

      if (clearlyBest) {
        clusters[bestIndex].add(record);
      } else {
        clusters.add(_MutableFaceCluster(record));
      }
    }

    return List<FacePersonGroup>.unmodifiable([
      for (var i = 0; i < clusters.length; i++)
        FacePersonGroup(
          id: 'person_${i + 1}',
          faces: clusters[i].faces,
        ),
    ]);
  }

  static double _cosineSimilarity(List<double> a, List<double> b) {
    if (a.length != b.length) {
      throw ArgumentError('Embedding dimensions do not match.');
    }
    var dot = 0.0;
    var normA = 0.0;
    var normB = 0.0;
    for (var i = 0; i < a.length; i++) {
      dot += a[i] * b[i];
      normA += a[i] * a[i];
      normB += b[i] * b[i];
    }
    final denominator = math.sqrt(normA * normB);
    if (denominator <= 1e-12) return -1;
    return (dot / denominator).clamp(-1.0, 1.0);
  }
}

class _MutableFaceCluster {
  _MutableFaceCluster(FaceEmbeddingRecord first)
    : faces = [first],
      centroid = List<double>.of(first.embedding);

  final List<FaceEmbeddingRecord> faces;
  List<double> centroid;

  void add(FaceEmbeddingRecord record) {
    faces.add(record);
    final next = List<double>.generate(
      centroid.length,
      (index) => centroid[index] + record.embedding[index],
      growable: false,
    );
    final length = _norm(next);
    centroid = length <= 1e-12
        ? next
        : next.map((value) => value / length).toList(growable: false);
  }
}

double _norm(List<double> vector) {
  var sum = 0.0;
  for (final value in vector) {
    sum += value * value;
  }
  return math.sqrt(sum);
}
