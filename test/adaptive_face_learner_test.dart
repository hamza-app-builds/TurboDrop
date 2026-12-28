import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/adaptive_face_learner.dart';
import 'package:turbodrop/engine/face_embedding_clusterer.dart';

void main() {
  FaceEmbeddingRecord face(String media, List<double> v) =>
      FaceEmbeddingRecord(mediaId: media, faceIndex: 0, embedding: v);

  test('naming Hamza teaches routing of matching faces automatically', () {
    final learner = AdaptiveFaceLearner();
    learner.enroll('حمزة', [face('a', [1, 0, 0])]);
    final decision = learner.classify(face('b', [0.99, 0.05, 0]));
    expect(decision.route, FaceRoute.automatic);
    expect(decision.personName, 'حمزة');
    expect(decision.confidence, greaterThan(0.9));
  });

  test('medium confidence asks confirmation, low stays unknown', () {
    final learner = AdaptiveFaceLearner();
    learner.enroll('حمزة', [face('a', [1, 0])]);
    expect(
      learner.classify(face('b', [0.65, 0.76])).route,
      FaceRoute.needsConfirmation,
    );
    expect(learner.classify(face('c', [0, 1])).route, FaceRoute.unknown);
  });

  test('confirmation teaches hard poses so next time is automatic', () {
    final learner = AdaptiveFaceLearner();
    final id = learner.enroll('حمزة', [face('a', [1, 0])]);
    final pose = face('b', [0.65, 0.76]);
    expect(learner.classify(pose).route, FaceRoute.needsConfirmation);
    learner.confirm(id, pose);
    expect(learner.classify(face('c', [0.66, 0.75])).route,
        FaceRoute.automatic);
  });

  test('correction vetoes wrong person and teaches the right one', () {
    final learner = AdaptiveFaceLearner();
    final hamza = learner.enroll('حمزة', [face('a', [1, 0])]);
    final mazen = learner.enroll('مازن', [face('b', [0.9, 0.2])]);
    final disputed = face('c', [0.98, 0.1]);
    learner.correct(
      wrongPersonId: hamza,
      rightPersonId: mazen,
      face: disputed,
    );
    final decision = learner.classify(face('d', [0.98, 0.1]));
    expect(decision.personId, isNot(hamza));
  });

  test('rename, merge, delete and wipe manage learned people', () {
    final learner = AdaptiveFaceLearner();
    final a = learner.enroll('حمزة', [face('a', [1, 0])]);
    final b = learner.enroll('حمزه', [face('b', [0.99, 0.05])]);
    learner.merge(b, a);
    expect(learner.people, hasLength(1));
    learner.rename(a, 'حمزة أحمد');
    expect(learner.people.single.name, 'حمزة أحمد');
    learner.deletePerson(a);
    expect(learner.classify(face('c', [1, 0])).route, FaceRoute.unknown);
    learner.enroll('مازن', [face('d', [0, 1])]);
    learner.wipeAll();
    expect(learner.people, isEmpty);
  });

  test('JSON round trip preserves learning', () {
    final learner = AdaptiveFaceLearner();
    learner.enroll('حمزة', [face('a', [1, 0])]);
    final restored = AdaptiveFaceLearner.fromJson(learner.toJson());
    expect(
      restored.classify(face('b', [0.99, 0.05])).route,
      FaceRoute.automatic,
    );
  });

  test('rejects empty names and dimension mismatch', () {
    final learner = AdaptiveFaceLearner();
    expect(() => learner.enroll(' ', [face('a', [1, 0])]),
        throwsArgumentError);
    learner.enroll('حمزة', [face('a', [1, 0])]);
    expect(() => learner.classify(face('b', [1, 0, 0])),
        throwsArgumentError);
  });
}