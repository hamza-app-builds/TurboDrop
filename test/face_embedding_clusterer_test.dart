import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/face_embedding_clusterer.dart';

void main() {
  FaceEmbeddingRecord face(String media, int index, List<double> vector) =>
      FaceEmbeddingRecord(
        mediaId: media,
        faceIndex: index,
        embedding: vector,
      );

  test('groups similar embeddings while keeping different people apart', () {
    final groups = FaceEmbeddingClusterer.cluster(
      [
        face('photo-a', 0, [1, 0, 0]),
        face('photo-b', 0, [0.99, 0.01, 0]),
        face('photo-c', 0, [0, 1, 0]),
      ],
      similarityThreshold: 0.95,
    );

    expect(groups, hasLength(2));
    expect(groups.first.mediaIds, containsAll(['photo-a', 'photo-b']));
    expect(groups.last.mediaIds, contains('photo-c'));
  });

  test('a group photo can belong to multiple people groups', () {
    final groups = FaceEmbeddingClusterer.cluster(
      [
        face('group-photo', 0, [1, 0]),
        face('group-photo', 1, [0, 1]),
        face('person-a-later', 0, [0.99, 0.01]),
        face('person-b-later', 0, [0.01, 0.99]),
      ],
      similarityThreshold: 0.95,
    );

    expect(groups, hasLength(2));
    expect(groups.every((group) => group.mediaIds.contains('group-photo')), isTrue);
    // The consumer transfers unique media IDs, not one copy per detected face.
    expect(groups.expand((group) => group.mediaIds).toSet(), hasLength(3));
  });

  test('does not guess when the nearest two groups are equally likely', () {
    final groups = FaceEmbeddingClusterer.cluster(
      [
        face('a', 0, [1, 0]),
        face('b', 0, [0, 1]),
        face('z-ambiguous', 0, [1, 1]),
      ],
      similarityThreshold: 0.6,
      minimumSeparation: 0.05,
    );

    expect(groups, hasLength(3));
  });

  test('rejects mismatched dimensions and invalid thresholds', () {
    expect(
      () => FaceEmbeddingClusterer.cluster(
        [face('a', 0, [1, 0]), face('b', 0, [1, 0, 0])],
        similarityThreshold: 0.8,
      ),
      throwsArgumentError,
    );
    expect(
      () => FaceEmbeddingClusterer.cluster(
        [face('a', 0, [1, 0])],
        similarityThreshold: 2,
      ),
      throwsArgumentError,
    );
  });

  test('rejects empty and zero-vector embeddings', () {
    expect(
      () => face('a', 0, []),
      throwsArgumentError,
    );
    expect(
      () => face('a', 0, [0, 0]),
      throwsArgumentError,
    );
  });
}
