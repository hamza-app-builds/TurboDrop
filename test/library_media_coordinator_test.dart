import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/adaptive_face_learner.dart';
import 'package:turbodrop/engine/document_compatibility.dart';
import 'package:turbodrop/engine/face_embedding_clusterer.dart';
import 'package:turbodrop/engine/file_translator.dart';
import 'package:turbodrop/engine/folder_sync.dart';
import 'package:turbodrop/engine/library_media_coordinator.dart';
import 'package:turbodrop/engine/local_model_registry.dart';
import 'package:turbodrop/engine/music_player.dart';
import 'package:turbodrop/engine/offline_transport.dart';
import 'package:turbodrop/engine/pairing_capability_probe.dart';
import 'package:turbodrop/engine/smart_file_manager.dart';
import 'package:turbodrop/engine/swarm_scheduler.dart';
import 'package:turbodrop/engine/video_player.dart';

/// Registry where every capability is backed by a present, hashed,
/// runtime-probed model — the only state in which model signals may flow.
LocalModelRegistry claimableRegistry() {
  return LocalModelRegistry(
    catalog: [
      for (final capability in ModelCapability.values)
        LocalModelSpec(
          id: capability.name,
          displayName: capability.name,
          capability: capability,
          sourceUrl: '',
          license: 'test fixture',
          licenseNoteAr: '',
          assetPath: null,
          expectedBytes: null,
          expectedSha256: null,
          platforms: const {'android'},
          prerequisites: const [],
        ),
    ],
    evidence: {
      for (final capability in ModelCapability.values)
        capability.name: const ModelEvidence(
          assetPresent: true,
          assetSha256: 'fixture-hash',
          runtimeProbePassed: true,
        ),
    },
  );
}

LibraryItem item(
  String id,
  String path, {
  int sizeBytes = 1000,
  String title = '',
  List<String> people = const [],
  String place = '',
  List<String> tags = const [],
  Map<String, double> sceneLabels = const {},
  String ocrText = '',
  String transcript = '',
  List<int> header = const [],
  String? contentHash,
  Duration? duration,
  FaceEmbeddingRecord? face,
  String? subtitleSource,
}) {
  return LibraryItem(
    id: id,
    path: path,
    sizeBytes: sizeBytes,
    modifiedAt: DateTime(2026, 7, 1),
    title: title,
    people: people,
    place: place,
    tags: tags,
    sceneLabels: sceneLabels,
    ocrText: ocrText,
    transcript: transcript,
    header: header,
    contentHash: contentHash,
    duration: duration,
    face: face,
    subtitleSource: subtitleSource,
  );
}

const jpegHeader = [0xFF, 0xD8, 0xFF, 0xE0];
const mp3Header = [0x49, 0x44, 0x33, 0x03]; // ID3
const mp4Header = [
  0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D, // ftypisom
];
const pdfHeader = [0x25, 0x50, 0x44, 0x46, 0x2D]; // %PDF-
const zipHeader = [0x50, 0x4B, 0x03, 0x04]; // PK..

void main() {
  group('ingest + search with proven models', () {
    test('face auto-route, scene and OCR feed both search indexes', () {
      final coordinator =
          LibraryMediaCoordinator(modelRegistry: claimableRegistry());
      coordinator.enrollFace('حمزة', [
        FaceEmbeddingRecord(mediaId: 'seed', faceIndex: 0, embedding: [1, 0]),
      ]);

      final result = coordinator.ingest(item(
        'coast1',
        'صور/ساحل.jpg',
        title: 'يوم على البحر',
        place: 'الساحل الشمالي',
        tags: ['ساحل'],
        sceneLabels: {'beach': 0.9},
        ocrText: 'بطيخ على الشاطئ',
        header: jpegHeader,
        face: FaceEmbeddingRecord(
            mediaId: 'coast1', faceIndex: 0, embedding: [0.99, 0.1]),
      ));

      expect(result.category, ManagedCategory.image);
      expect(result.faceDecision?.route, FaceRoute.automatic);
      expect(result.faceDecision?.personName, 'حمزة');
      expect(result.indexedOcr, isTrue);
      expect(result.trustedSceneLabels, isTrue);

      // Person learned from the face is searchable in both indexes.
      final byPerson = coordinator.search('صور الساحل حمزة');
      expect(byPerson.first.item.id, 'coast1');
      expect(byPerson.first.occasionHit, isNotNull);
      expect(byPerson.first.arabicHit, isNotNull);
      expect(byPerson.first.reasonsAr, isNotEmpty);

      // OCR-only term finds it through the Arabic index.
      expect(coordinator.search('بطيخ').first.item.id, 'coast1');
    });

    test('one correction teaches Arabic index and occasion search', () {
      final coordinator =
          LibraryMediaCoordinator(modelRegistry: claimableRegistry());
      coordinator.ingest(item('wedding1', 'صور/فرح1.jpg',
          title: 'فرح', tags: ['فرح'], header: jpegHeader));
      coordinator.ingest(item('wedding2', 'صور/فرح2.jpg',
          title: 'فرح', tags: ['فرح'], header: jpegHeader));

      coordinator.learnSearchCorrection('صور فرح', 'wedding2',
          confirmed: true);
      expect(coordinator.search('صور فرح').first.item.id, 'wedding2');
      expect(
        () => coordinator.learnSearchCorrection('صور فرح', 'nope',
            confirmed: true),
        throwsArgumentError,
      );
    });
  });

  group('fail-closed model gates (default registry)', () {
    test('face, scene, OCR and transcript are dropped, not trusted', () {
      final coordinator = LibraryMediaCoordinator();
      final result = coordinator.ingest(item(
        'coast1',
        'صور/ساحل.jpg',
        title: 'يوم على البحر',
        tags: ['ساحل'],
        sceneLabels: {'beach': 0.9},
        ocrText: 'بطيخ على الشاطئ',
        transcript: 'كلام مسجل',
        header: jpegHeader,
        face: FaceEmbeddingRecord(
            mediaId: 'coast1', faceIndex: 0, embedding: [1, 0]),
      ));

      expect(result.faceDecision, isNull);
      expect(result.faceBlockedReasonAr, isNotNull);
      expect(result.indexedOcr, isFalse);
      expect(result.indexedTranscript, isFalse);
      expect(result.trustedSceneLabels, isFalse);
      // OCR term was never indexed.
      expect(coordinator.search('بطيخ'), isEmpty);
      // Title/tags still search honestly.
      expect(coordinator.search('صور الساحل').first.item.id, 'coast1');
      // Learning from unproven embeddings is refused.
      expect(
        () => coordinator.enrollFace('حمزة', [
          FaceEmbeddingRecord(mediaId: 'x', faceIndex: 0, embedding: [1, 0]),
        ]),
        throwsStateError,
      );
    });

    test('speech conversion needs a claimable model and lossy consent', () {
      final song = item('song1', 'صوت/أغنية.mp3',
          title: 'أغنية', header: mp3Header,
          duration: const Duration(minutes: 3));

      final unproven = LibraryMediaCoordinator()..ingest(song);
      expect(
        unproven
            .conversionPlanFor('song1', FileFormat.transcript,
                allowLossy: true)
            .block,
        PlanBlock.noRoute,
      );

      final proven = LibraryMediaCoordinator(
          modelRegistry: claimableRegistry())
        ..ingest(song);
      expect(
        proven.conversionPlanFor('song1', FileFormat.transcript).block,
        PlanBlock.lossyNeedsConsent,
      );
      final ready = proven.conversionPlanFor('song1', FileFormat.transcript,
          allowLossy: true);
      expect(ready.ready, isTrue);
      expect(ready.steps.single.capabilityId, 'audio-to-arabic-text');
    });
  });

  group('open / play / convert', () {
    test('music queue and video subtitles start from library items', () {
      final coordinator = LibraryMediaCoordinator();
      coordinator.ingest(item('songB', 'صوت/b.mp3',
          title: 'ب', header: mp3Header,
          duration: const Duration(minutes: 2)));
      coordinator.ingest(item('songA', 'صوت/a.mp3',
          title: 'أ', header: mp3Header,
          duration: const Duration(minutes: 3)));
      coordinator.ingest(item('clip1', 'فيديو/clip.mp4',
          title: 'مقطع',
          header: mp4Header,
          duration: const Duration(minutes: 1),
          subtitleSource:
              '1\n00:00:00,000 --> 00:00:02,000\nأهلًا بالعالم\n'));

      expect(coordinator.openPlan('songA').kind, LibraryOpenKind.music);
      final track = coordinator.startMusic('songB');
      expect(track.id, 'songB');
      expect(coordinator.musicPlayer.state, PlaybackState.playing);
      expect(coordinator.musicPlayer.queue.length, 2);

      expect(coordinator.openPlan('clip1').kind, LibraryOpenKind.video);
      final video = coordinator.startVideo('clip1');
      expect(video.state, VideoState.playing);
      video.seekTo(const Duration(seconds: 1));
      expect(video.activeCue()?.text, 'أهلًا بالعالم');
      // PiP is never claimed without platform evidence.
      expect(video.pipEligible, isFalse);
    });

    test('document claim, external fallback and image conversion', () {
      final claimedPdf = DocumentCompatibility([
        for (final kind in FixtureKind.values)
          FixtureResult('pdf', DocPlatform.android, kind, true),
      ]);
      final coordinator =
          LibraryMediaCoordinator(documentCompatibility: claimedPdf);
      coordinator.ingest(item('doc1', 'مستندات/عقد.pdf',
          title: 'عقد', header: pdfHeader));
      coordinator.ingest(item('doc2', 'مستندات/تقرير.docx',
          title: 'تقرير', header: zipHeader));
      coordinator.ingest(item('img1', 'صور/صورة.jpg',
          title: 'صورة', header: jpegHeader));
      // Extension lies about the content: conversion must block.
      coordinator.ingest(item('fake1', 'صور/مزيفة.jpg',
          title: 'مزيفة', header: pdfHeader));

      final pdfPlan = coordinator.openPlan('doc1');
      expect(pdfPlan.kind, LibraryOpenKind.document);
      expect(pdfPlan.readerDecision?.route, ReaderRoute.builtIn);
      expect(pdfPlan.conversionPlan, isNull);

      final docxPlan = coordinator.openPlan('doc2');
      expect(docxPlan.readerDecision?.route, ReaderRoute.externalApp);
      // No office engine bundled: the PDF fallback blocks honestly.
      expect(docxPlan.conversionPlan?.block, PlanBlock.noRoute);

      final imagePlan =
          coordinator.openPlan('img1', targetFormat: FileFormat.pdf);
      expect(imagePlan.kind, LibraryOpenKind.conversion);
      expect(imagePlan.conversionPlan?.ready, isTrue);
      expect(
          imagePlan.conversionPlan?.steps.single.capabilityId, 'image-to-pdf');

      final fakePlan =
          coordinator.openPlan('fake1', targetFormat: FileFormat.pdf);
      expect(fakePlan.conversionPlan?.block, PlanBlock.untrustedFormat);
    });
  });

  group('cleanup plan', () {
    test('duplicates become a confirm-first reversible plan', () {
      final coordinator = LibraryMediaCoordinator();
      coordinator.ingest(item('a', 'صور/a.jpg',
          sizeBytes: 500, header: jpegHeader, contentHash: 'same'));
      coordinator.ingest(item('b', 'نسخ/b.jpg',
          sizeBytes: 500, header: jpegHeader, contentHash: 'same'));

      final cleanup = coordinator.cleanupPlan(now: DateTime(2026, 7, 2));
      expect(cleanup.storageMap.duplicateWastedBytes, 500);
      expect(cleanup.plan.isExecutable, isTrue);
      expect(cleanup.plan.requiresConfirmation, isTrue);
      final op = cleanup.plan.operations.single;
      expect(op.kind, PlannedOpKind.trash);
      expect(cleanup.plan.undoJournal.single.sourcePath, op.destinationPath);
      expect(cleanup.plan.undoJournal.single.destinationPath, op.sourcePath);
    });
  });

  group('sync + offline + swarm + pairing', () {
    LibraryMediaCoordinator seeded() {
      final coordinator = LibraryMediaCoordinator();
      coordinator.ingest(item('a', 'a.jpg',
          sizeBytes: 100, header: jpegHeader, contentHash: 'new-a'));
      coordinator.ingest(item('c', 'c.jpg',
          sizeBytes: 300, header: jpegHeader, contentHash: 'local-c'));
      return coordinator;
    }

    SyncManifest manifest(Map<String, (String, int)> entries) => SyncManifest([
          for (final e in entries.entries)
            SyncFileState(
                path: e.key, hash: e.value.$1, size: e.value.$2,
                modifiedMs: 1000),
        ]);

    test('conflicts excluded, pairing verdict caps swarm assignments', () {
      final coordinator = seeded();
      final plan = coordinator.sharePlan(
        base: manifest({'a.jpg': ('old-a', 100), 'c.jpg': ('base-c', 300)}),
        remote: manifest({
          'a.jpg': ('old-a', 100),
          'b.jpg': ('remote-b', 200),
          'c.jpg': ('remote-c', 300),
        }),
        now: DateTime(2026, 7, 2),
        localFingerprint: 'aaa',
        remoteFingerprint: 'bbb',
        localCapabilities: const [
          PathCapability(
              path: OfflinePath.wifiDirect,
              available: true,
              measuredBytesPerSecond: 10000000),
          PathCapability(
              path: OfflinePath.wifiLan,
              available: true,
              measuredBytesPerSecond: 1000000),
        ],
        remoteCapabilities: const [
          PathCapability(path: OfflinePath.wifiDirect, available: true),
          PathCapability(path: OfflinePath.wifiLan, available: true),
        ],
        peers: [
          SwarmPeer(id: 'me'),
          SwarmPeer(id: 'peer1', have: {0, 1, 2}),
          SwarmPeer(id: 'peer2', have: {0}),
        ],
        downloaderId: 'me',
        blockCount: 3,
        pairingVerdict: const PairingCapabilityVerdict(
          startingChannels: 1,
          channelCeiling: 4,
          bottleneckBytesPerSecond: null,
          warningsAr: [],
        ),
      );

      expect(plan.ready, isTrue);
      expect(plan.offlinePlan?.path, OfflinePath.wifiDirect);
      expect(plan.syncPlan.conflicts.single.path, 'c.jpg');
      // Upload a (100) + download b (200); conflict c excluded.
      expect(plan.totalTransferBytes, 300);
      // Capped at one channel by the pairing verdict; rarest block first.
      expect(plan.assignments.length, 1);
      expect(plan.assignments.single.block, 1);
      expect(plan.assignments.single.fromPeerId, 'peer1');

      // Unverified bytes never mark progress; verified bytes do.
      expect(coordinator.completeSwarmBlock('me', 1, hashVerified: false),
          isFalse);
      expect(coordinator.swarmProgress('me'), 0);

      // Change log stays empty until the plan is actually applied.
      expect(coordinator.syncChangeLog.entries, isEmpty);
      coordinator.markSyncApplied(plan.syncPlan, DateTime(2026, 7, 2));
      expect(coordinator.syncChangeLog.entries.length,
          plan.syncPlan.actions.length);

      // A failed current path switches to the measured alternative.
      expect(
        coordinator.observePathMeasurements(
          {OfflinePath.wifiLan: 5000000},
          failed: {OfflinePath.wifiDirect},
        ),
        OfflinePath.wifiLan,
      );
    });

    test('Bluetooth-only bulk share blocks with no assignments', () {
      final coordinator = LibraryMediaCoordinator();
      coordinator.ingest(item('big', 'big.mp4',
          sizeBytes: 6 * 1024 * 1024,
          header: mp4Header,
          duration: const Duration(minutes: 5)));
      final plan = coordinator.sharePlan(
        base: manifest({}),
        remote: manifest({}),
        now: DateTime(2026, 7, 2),
        localFingerprint: 'aaa',
        remoteFingerprint: 'bbb',
        localCapabilities: const [
          PathCapability(path: OfflinePath.bluetooth, available: true),
        ],
        remoteCapabilities: const [
          PathCapability(path: OfflinePath.bluetooth, available: true),
        ],
        peers: [
          SwarmPeer(id: 'me'),
          SwarmPeer(id: 'peer1', have: {0}),
        ],
        downloaderId: 'me',
        blockCount: 1,
      );
      expect(plan.ready, isFalse);
      expect(plan.offlinePlan, isNull);
      expect(plan.assignments, isEmpty);
      expect(plan.blockedReasonAr, isNotNull);
      expect(coordinator.currentPath, isNull);
    });
  });

  test('remove drops the item from both indexes', () {
    final coordinator =
        LibraryMediaCoordinator(modelRegistry: claimableRegistry());
    coordinator.ingest(item('coast1', 'صور/ساحل.jpg',
        title: 'ساحل', tags: ['ساحل'], header: jpegHeader));
    expect(coordinator.search('صور الساحل'), isNotEmpty);
    coordinator.remove('coast1');
    expect(coordinator.search('صور الساحل'), isEmpty);
    expect(coordinator.item('coast1'), isNull);
  });
}