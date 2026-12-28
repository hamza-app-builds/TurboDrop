import 'adaptive_face_learner.dart';
import 'arabic_search_index.dart';
import 'document_compatibility.dart';
import 'face_embedding_clusterer.dart';
import 'file_translator.dart';
import 'folder_sync.dart';
import 'local_model_registry.dart';
import 'local_arabic_ocr.dart';
import 'music_player.dart';
import 'occasion_search.dart';
import 'offline_transport.dart';
import 'pairing_capability_probe.dart';
import 'smart_file_manager.dart';
import 'swarm_scheduler.dart';
import 'video_player.dart';

/// Integration 4 — library/media coordinator.
///
/// One planning layer over the existing units: adaptive face learning,
/// occasion search, the Arabic search index, the smart file manager, the
/// local model registry, folder sync, the file translator, document
/// compatibility, the music/video players, offline transport, the swarm
/// scheduler and the pairing capability probe.
///
/// Honesty gates (fail closed, inherited from the units themselves):
/// - Face routing, scene labels, OCR text and transcripts are only used
///   when [LocalModelRegistry.canClaim] proves the matching on-device
///   model is bundled, verified and runtime-probed. Otherwise the signal
///   is dropped and the reason is reported, never silently trusted.
/// - Nothing here deletes, moves, converts, syncs or transfers a file.
///   Cleanup, conversion and sync outputs are plans that still require
///   user confirmation / the platform transfer engine, and the sync
///   change log is only written when the caller marks a plan applied.
/// - Offline/swarm plans use only measured capabilities handed in by the
///   caller; the pairing verdict caps swarm parallelism, and Bluetooth
///   bulk refusal from [negotiateOffline] blocks the whole share plan.

/// One library entry as supplied by the platform layer. [path] is a
/// relative POSIX path inside the library (sync-safe); [header] is the
/// first bytes of the file for magic-byte format detection.
class LibraryItem {
  const LibraryItem({
    required this.id,
    required this.path,
    required this.sizeBytes,
    required this.modifiedAt,
    this.title = '',
    this.people = const [],
    this.place = '',
    this.tags = const [],
    this.sceneLabels = const {},
    this.ocrText = '',
    this.transcript = '',
    this.album = '',
    this.header = const [],
    this.contentHash,
    this.perceptualHash,
    this.mimeType,
    this.duration,
    this.artist,
    this.trackNumber,
    this.face,
    this.subtitleSource,
  });

  final String id;
  final String path;
  final int sizeBytes;
  final DateTime modifiedAt;
  final String title;
  final List<String> people;
  final String place;
  final List<String> tags;

  /// Scene-model labels; trusted only if scene classification is claimable.
  final Map<String, double> sceneLabels;

  /// OCR text; indexed only if Arabic OCR is claimable.
  final String ocrText;

  /// Speech transcript; indexed only if speech-to-text is claimable.
  final String transcript;
  final String album;
  final List<int> header;
  final String? contentHash;
  final int? perceptualHash;
  final String? mimeType;
  final Duration? duration;
  final String? artist;
  final int? trackNumber;

  /// Face embedding; routed only if face embedding is claimable.
  final FaceEmbeddingRecord? face;
  final String? subtitleSource;

  LibraryItem withOcrText(String text) => LibraryItem(
        id: id,
        path: path,
        sizeBytes: sizeBytes,
        modifiedAt: modifiedAt,
        title: title,
        people: people,
        place: place,
        tags: tags,
        sceneLabels: sceneLabels,
        ocrText: text,
        transcript: transcript,
        album: album,
        header: header,
        contentHash: contentHash,
        perceptualHash: perceptualHash,
        mimeType: mimeType,
        duration: duration,
        artist: artist,
        trackNumber: trackNumber,
        face: face,
        subtitleSource: subtitleSource,
      );

  String get displayTitle => title.isEmpty ? path.split('/').last : title;

  ManagedFileEntry get managed => ManagedFileEntry(
        path: path,
        sizeBytes: sizeBytes,
        modifiedAt: modifiedAt,
        contentHash: contentHash,
        perceptualHash: perceptualHash,
        mimeType: mimeType,
      );

  ManagedCategory get category => classifyEntry(managed);

  FormatInspection get inspection =>
      inspectFile(path.split('/').last, header, sizeBytes);

  /// Arabic media-type word the occasion search understands, or ''.
  String get occasionMediaType => switch (category) {
        ManagedCategory.image => 'صور',
        ManagedCategory.video => 'فيديو',
        _ => '',
      };

  MusicTrack get musicTrack => MusicTrack(
        id: id,
        title: displayTitle,
        duration: duration ?? Duration.zero,
        artist: artist,
        album: album.isEmpty ? null : album,
        trackNumber: trackNumber,
        format: inspection.detected.name,
      );
}

class LibraryIngestResult {
  const LibraryIngestResult({
    required this.item,
    required this.category,
    required this.inspection,
    required this.faceDecision,
    required this.faceBlockedReasonAr,
    required this.indexedOcr,
    required this.indexedTranscript,
    required this.trustedSceneLabels,
    required this.documentDecision,
  });

  final LibraryItem item;
  final ManagedCategory category;
  final FormatInspection inspection;

  /// Null when the item carries no face or face routing was blocked.
  final FaceDecision? faceDecision;

  /// Why a supplied face was not routed (model not claimable).
  final String? faceBlockedReasonAr;
  final bool indexedOcr;
  final bool indexedTranscript;
  final bool trustedSceneLabels;

  /// Reader decision for documents; null for other categories.
  final ReaderDecision? documentDecision;
}

class LibrarySearchHit {
  const LibrarySearchHit({
    required this.item,
    required this.combinedScore,
    required this.arabicHit,
    required this.occasionHit,
    required this.reasonsAr,
  });

  final LibraryItem item;

  /// Occasion score (0..1, weighted double) plus a squashed Arabic
  /// TF-IDF score (0..1), so neither index can drown the other.
  final double combinedScore;
  final ArabicSearchHit? arabicHit;
  final OccasionHit? occasionHit;
  final List<String> reasonsAr;
}

enum LibraryOpenKind { music, video, document, image, conversion, unsupported }

class LibraryOpenPlan {
  const LibraryOpenPlan({
    required this.item,
    required this.kind,
    required this.reasonAr,
    this.readerDecision,
    this.conversionPlan,
    this.warningsAr = const [],
  });

  final LibraryItem item;
  final LibraryOpenKind kind;
  final String reasonAr;
  final ReaderDecision? readerDecision;
  final ConversionPlan? conversionPlan;
  final List<String> warningsAr;
}

class LibraryCleanupPlan {
  const LibraryCleanupPlan({required this.storageMap, required this.plan});

  final StorageMap storageMap;

  /// Suggestions validated as a reversible plan; [OperationPlan] always
  /// requires confirmation and carries its undo journal.
  final OperationPlan plan;
}

class LibrarySharePlan {
  const LibrarySharePlan({
    required this.syncPlan,
    required this.offlinePlan,
    required this.assignments,
    required this.totalTransferBytes,
    required this.blockedReasonAr,
  });

  final SyncPlan syncPlan;

  /// Null when no common offline path can carry this transfer.
  final OfflinePlan? offlinePlan;

  /// Rarest-first swarm assignments, capped by the pairing verdict.
  /// Empty when blocked: a blocked share never half-starts.
  final List<BlockAssignment> assignments;

  /// Upload + download bytes only; conflicts are excluded until resolved.
  final int totalTransferBytes;
  final String? blockedReasonAr;

  bool get ready => offlinePlan != null && blockedReasonAr == null;
}

class LibraryMediaCoordinator {
  LibraryMediaCoordinator({
    AdaptiveFaceLearner? faceLearner,
    OccasionSearch? occasionSearch,
    ArabicSearchIndex? arabicIndex,
    LocalModelRegistry? modelRegistry,
    LocalArabicOcrService? arabicOcrService,
    DocumentCompatibility? documentCompatibility,
    MusicPlayer? musicPlayer,
    FolderSyncPlanner? syncPlanner,
    SyncChangeLog? syncChangeLog,
    this._converterCapabilities,
  })  : faceLearner = faceLearner ?? AdaptiveFaceLearner(),
        occasionSearch = occasionSearch ?? OccasionSearch(),
        arabicIndex = arabicIndex ?? ArabicSearchIndex(),
        modelRegistry = modelRegistry ?? LocalModelRegistry(),
        arabicOcrService = arabicOcrService ?? LocalArabicOcrService(),
        documentCompatibility =
            documentCompatibility ?? DocumentCompatibility(const []),
        musicPlayer = musicPlayer ?? MusicPlayer(),
        syncPlanner = syncPlanner ?? const FolderSyncPlanner(),
        syncChangeLog = syncChangeLog ?? SyncChangeLog();

  final AdaptiveFaceLearner faceLearner;
  final OccasionSearch occasionSearch;
  final ArabicSearchIndex arabicIndex;
  final LocalModelRegistry modelRegistry;
  final LocalArabicOcrService arabicOcrService;
  final DocumentCompatibility documentCompatibility;
  final MusicPlayer musicPlayer;
  final FolderSyncPlanner syncPlanner;
  final SyncChangeLog syncChangeLog;
  final List<ConverterCapability>? _converterCapabilities;

  final Map<String, LibraryItem> _items = {};
  VideoPlayerController? _currentVideo;
  SwarmScheduler? _swarm;
  PathSwitcher? _pathSwitcher;

  List<LibraryItem> get items => List.unmodifiable(_items.values);
  LibraryItem? item(String id) => _items[id];
  VideoPlayerController? get currentVideo => _currentVideo;
  OfflinePath? get currentPath => _pathSwitcher?.current;

  /// Which model-backed signals may honestly be used right now.
  Map<ModelCapability, bool> get claimableCapabilities => {
        for (final c in ModelCapability.values) c: modelRegistry.canClaim(c),
      };

  String capabilityReportAr() => modelRegistry.honestReportAr();

  // --- Ingest: classify, gate model signals, index -------------------------


  /// Runs the bundled Arabic OCR engine on an image, records real inference
  /// evidence for this platform, then indexes the extracted text.
  /// Empty/non-Arabic output never upgrades the model to runtime-ready.
  Future<LibraryIngestResult> ingestImageWithArabicOcr(
    LibraryItem item, {
    required String imageFilePath,
    required DocPlatform platform,
  }) async {
    if (item.category != ManagedCategory.image) {
      throw ArgumentError.value(
        item.category,
        'item.category',
        'Arabic OCR requires an image entry.',
      );
    }
    const modelId = 'tesseract_ara_ocr';
    final assetEvidence = await modelRegistry.verifyBundledAsset(
      modelId,
      platform: platform.name,
    );
    if (modelRegistry.statusOf(modelId) != ModelStatus.verified) {
      throw StateError('The bundled Arabic OCR model failed integrity checks.');
    }

    final extractedText =
        await arabicOcrService.extractTextFromFile(imageFilePath);
    final recognizedArabic =
        RegExp(r'[\\u0600-\\u06FF]').hasMatch(extractedText);
    modelRegistry.recordEvidence(
      modelId,
      ModelEvidence(
        assetPresent: assetEvidence.assetPresent,
        assetBytes: assetEvidence.assetBytes,
        assetSha256: assetEvidence.assetSha256,
        runtimeProbePassed: recognizedArabic,
        platform: platform.name,
      ),
    );
    return ingest(
      item.withOcrText(recognizedArabic ? extractedText : ''),
      platform: platform,
    );
  }

  LibraryIngestResult ingest(
    LibraryItem item, {
    DocPlatform platform = DocPlatform.android,
    bool encrypted = false,
    bool hasMacros = false,
  }) {
    if (item.id.trim().isEmpty) throw ArgumentError.value(item.id, 'id');
    if (item.path.trim().isEmpty) throw ArgumentError.value(item.path, 'path');
    if (item.sizeBytes < 0) {
      throw ArgumentError.value(item.sizeBytes, 'sizeBytes');
    }
    _items[item.id] = item;

    final faceClaimable =
        modelRegistry.canClaim(ModelCapability.faceEmbedding);
    FaceDecision? faceDecision;
    String? faceBlockedReasonAr;
    var people = item.people;
    if (item.face != null) {
      if (faceClaimable) {
        faceDecision = faceLearner.classify(item.face!);
        // Only an automatic, high-confidence route joins the index as a
        // known person; needsConfirmation stays a question for the user.
        final name = faceDecision.personName;
        if (faceDecision.route == FaceRoute.automatic &&
            name != null &&
            !people.contains(name)) {
          people = [...people, name];
        }
      } else {
        faceBlockedReasonAr =
            'نموذج بصمة الوجه غير مثبت على هذا الجهاز؛ لم تُفرز الصورة بالوجه.';
      }
    }

    final ocrClaimable = modelRegistry.canClaim(ModelCapability.arabicOcr);
    final speechClaimable =
        modelRegistry.canClaim(ModelCapability.speechToText);
    final sceneClaimable =
        modelRegistry.canClaim(ModelCapability.sceneClassification);
    final indexedOcr = ocrClaimable && item.ocrText.isNotEmpty;
    final indexedTranscript = speechClaimable && item.transcript.isNotEmpty;
    final trustedScene = sceneClaimable && item.sceneLabels.isNotEmpty;

    arabicIndex.upsert(ArabicSearchDocument(
      id: item.id,
      title: item.displayTitle,
      fileName: item.path.split('/').last,
      people: people,
      place: item.place,
      tags: item.tags,
      ocrText: indexedOcr ? item.ocrText : '',
      transcript: indexedTranscript ? item.transcript : '',
      createdAt: item.modifiedAt,
    ));
    occasionSearch.upsert(OccasionItem(
      id: item.id,
      mediaType: item.occasionMediaType,
      createdAt: item.modifiedAt,
      people: people,
      place: item.place,
      tags: item.tags,
      sceneLabels: trustedScene ? item.sceneLabels : const {},
      ocrText: indexedOcr ? item.ocrText : '',
      album: item.album,
    ));

    return LibraryIngestResult(
      item: item,
      category: item.category,
      inspection: item.inspection,
      faceDecision: faceDecision,
      faceBlockedReasonAr: faceBlockedReasonAr,
      indexedOcr: indexedOcr,
      indexedTranscript: indexedTranscript,
      trustedSceneLabels: trustedScene,
      documentDecision: item.category == ManagedCategory.document
          ? documentCompatibility.decide(
              item.path,
              platform,
              encrypted: encrypted,
              hasMacros: hasMacros,
              sizeBytes: item.sizeBytes,
            )
          : null,
    );
  }

  void remove(String id) {
    _items.remove(id);
    arabicIndex.remove(id);
    occasionSearch.remove(id);
  }

  // --- Face learning (gated) ------------------------------------------------

  void _requireFaceClaim() {
    if (!modelRegistry.canClaim(ModelCapability.faceEmbedding)) {
      throw StateError(
        'Face embedding model is not claimable in this build; '
        'refusing to learn from unproven embeddings.',
      );
    }
  }

  String enrollFace(String name, List<FaceEmbeddingRecord> faces) {
    _requireFaceClaim();
    return faceLearner.enroll(name, faces);
  }

  void confirmFace(String personId, FaceEmbeddingRecord face) {
    _requireFaceClaim();
    faceLearner.confirm(personId, face);
  }

  void correctFace({
    required String wrongPersonId,
    required String rightPersonId,
    required FaceEmbeddingRecord face,
  }) {
    _requireFaceClaim();
    faceLearner.correct(
      wrongPersonId: wrongPersonId,
      rightPersonId: rightPersonId,
      face: face,
    );
  }

  // --- Search: Arabic index + occasion album, merged ------------------------

  List<LibrarySearchHit> search(String query, {int limit = 50}) {
    if (limit < 1) throw ArgumentError.value(limit, 'limit');
    final arabicHits = arabicIndex.search(query, limit: limit);
    final occasionHits = occasionSearch.album(query).hits;

    final arabicById = {for (final h in arabicHits) h.document.id: h};
    final occasionById = {for (final h in occasionHits) h.item.id: h};
    final ids = {...arabicById.keys, ...occasionById.keys};

    final hits = <LibrarySearchHit>[];
    for (final id in ids) {
      final item = _items[id];
      if (item == null) continue;
      final arabic = arabicById[id];
      final occasion = occasionById[id];
      final arabicPart =
          arabic == null ? 0.0 : arabic.score / (arabic.score + 10);
      hits.add(LibrarySearchHit(
        item: item,
        combinedScore: (occasion?.score ?? 0) * 2 + arabicPart,
        arabicHit: arabic,
        occasionHit: occasion,
        reasonsAr: [
          if (occasion != null) ...occasion.reasons,
          if (arabic != null) arabic.reason,
        ],
      ));
    }
    hits.sort((a, b) {
      final byScore = b.combinedScore.compareTo(a.combinedScore);
      return byScore != 0
          ? byScore
          : b.item.modifiedAt.compareTo(a.item.modifiedAt);
    });
    return List.unmodifiable(hits.take(limit));
  }

  /// One user correction teaches both indexes.
  void learnSearchCorrection(
    String query,
    String itemId, {
    required bool confirmed,
  }) {
    if (!_items.containsKey(itemId)) {
      throw ArgumentError.value(itemId, 'itemId', 'unknown item');
    }
    if (confirmed) {
      arabicIndex.learnCorrection(query: query, documentId: itemId);
    }
    occasionSearch.learn(occasionSearch.parse(query), itemId,
        confirmed: confirmed);
  }

  // --- Open / play / convert --------------------------------------------------

  /// Conversion capabilities with the speech step forced unavailable
  /// unless speech-to-text is claimable, whatever the caller injected.
  List<ConverterCapability> get _capabilities {
    final speech = modelRegistry.canClaim(ModelCapability.speechToText);
    final base = _converterCapabilities ??
        defaultCapabilities(speechModel: speech);
    return [
      for (final cap in base)
        if (cap.id == 'audio-to-arabic-text' && cap.available && !speech)
          ConverterCapability(
            id: cap.id,
            from: cap.from,
            to: cap.to,
            available: false,
            lossy: cap.lossy,
            estimatedRatio: cap.estimatedRatio,
          )
        else
          cap,
    ];
  }

  ConversionPlan conversionPlanFor(
    String itemId,
    FileFormat target, {
    bool allowLossy = false,
  }) {
    final item = _requireItem(itemId);
    return planConversion(
      inspection: item.inspection,
      target: target,
      capabilities: _capabilities,
      allowLossy: allowLossy,
    );
  }

  LibraryOpenPlan openPlan(
    String itemId, {
    DocPlatform platform = DocPlatform.android,
    FileFormat? targetFormat,
    bool allowLossy = false,
    bool encrypted = false,
    bool hasMacros = false,
  }) {
    final item = _requireItem(itemId);
    final inspection = item.inspection;

    // A magic-byte/extension mismatch is never opened or converted by
    // guessing, even when the detected bytes already equal the target.
    if (inspection.mismatch) {
      final blocked = planConversion(
        inspection: inspection,
        target: targetFormat ?? FileFormat.pdf,
        capabilities: _capabilities,
        allowLossy: allowLossy,
      );
      return LibraryOpenPlan(
        item: item,
        kind: LibraryOpenKind.conversion,
        reasonAr: 'امتداد الملف لا يطابق محتواه؛ تم إيقاف الفتح والتحويل.',
        conversionPlan: blocked,
        warningsAr: blocked.warnings,
      );
    }

    if (targetFormat != null && targetFormat != inspection.detected) {
      final plan = conversionPlanFor(itemId, targetFormat,
          allowLossy: allowLossy);
      return LibraryOpenPlan(
        item: item,
        kind: LibraryOpenKind.conversion,
        reasonAr: plan.ready
            ? 'تحويل محلي مخطط إلى ${targetFormat.name}'
            : 'التحويل إلى ${targetFormat.name} غير جاهز',
        conversionPlan: plan,
        warningsAr: plan.warnings,
      );
    }

    switch (item.category) {
      case ManagedCategory.audio:
        return LibraryOpenPlan(
          item: item,
          kind: LibraryOpenKind.music,
          reasonAr: 'يُفتح في مشغل الصوت',
        );
      case ManagedCategory.video:
        return LibraryOpenPlan(
          item: item,
          kind: LibraryOpenKind.video,
          reasonAr: 'يُفتح في مشغل الفيديو',
        );
      case ManagedCategory.image:
        return LibraryOpenPlan(
          item: item,
          kind: LibraryOpenKind.image,
          reasonAr: inspection.trusted
              ? 'صورة بصيغة موثقة من محتواها'
              : 'صورة لم تُوثق صيغتها من محتواها بعد',
          warningsAr: inspection.mismatch
              ? const ['امتداد الصورة لا يطابق محتواها الفعلي.']
              : const [],
        );
      case ManagedCategory.document:
        final decision = documentCompatibility.decide(
          item.path,
          platform,
          encrypted: encrypted,
          hasMacros: hasMacros,
          sizeBytes: item.sizeBytes,
        );
        // Unclaimed in the built-in reader: offer a local PDF conversion
        // plan as the fallback, blocked honestly when no engine exists.
        final conversion = decision.route == ReaderRoute.builtIn
            ? null
            : conversionPlanFor(itemId, FileFormat.pdf,
                allowLossy: allowLossy);
        return LibraryOpenPlan(
          item: item,
          kind: LibraryOpenKind.document,
          reasonAr: decision.reasonAr,
          readerDecision: decision,
          conversionPlan: conversion,
          warningsAr: [
            ...decision.warningsAr,
            if (conversion != null) ...conversion.warnings,
          ],
        );
      case ManagedCategory.archive:
      case ManagedCategory.app:
      case ManagedCategory.code:
      case ManagedCategory.other:
        return LibraryOpenPlan(
          item: item,
          kind: LibraryOpenKind.unsupported,
          reasonAr: 'لا مشغل مدمج لهذه الفئة؛ اختر صيغة تحويل أو تطبيقًا خارجيًا',
        );
    }
  }

  /// Loads every audio item as the queue (title order) and plays [itemId].
  MusicTrack startMusic(String itemId) {
    final item = _requireItem(itemId);
    if (item.category != ManagedCategory.audio) {
      throw ArgumentError.value(itemId, 'itemId', 'not an audio item');
    }
    final audio = _items.values
        .where((i) => i.category == ManagedCategory.audio)
        .toList()
      ..sort((a, b) {
        final byTitle = a.displayTitle.compareTo(b.displayTitle);
        return byTitle != 0 ? byTitle : a.id.compareTo(b.id);
      });
    final library = MusicLibrary([for (final i in audio) i.musicTrack]);
    musicPlayer.loadQueue(
      library.tracks,
      startIndex: audio.indexWhere((i) => i.id == itemId),
    );
    musicPlayer.play();
    return musicPlayer.current!;
  }

  /// Creates the video controller for [itemId], loads its external
  /// subtitles when present, and plays. PiP stays platform-gated.
  VideoPlayerController startVideo(
    String itemId, {
    bool platformSupportsPip = false,
    List<MediaTrack> audioTracks = const [],
    List<MediaTrack> subtitleTracks = const [],
    List<Chapter> chapters = const [],
  }) {
    final item = _requireItem(itemId);
    if (item.category != ManagedCategory.video) {
      throw ArgumentError.value(itemId, 'itemId', 'not a video item');
    }
    final duration = item.duration;
    if (duration == null || duration <= Duration.zero) {
      throw StateError('Video duration unknown for $itemId; not guessing.');
    }
    final controller = VideoPlayerController(
      videoId: item.id,
      duration: duration,
      audioTracks: audioTracks,
      subtitleTracks: subtitleTracks,
      chapters: chapters,
      platformSupportsPip: platformSupportsPip,
    );
    final subtitles = item.subtitleSource;
    if (subtitles != null && subtitles.isNotEmpty) {
      controller.loadExternalSubtitles(subtitles);
    }
    controller.play();
    _currentVideo = controller;
    return controller;
  }

  // --- Cleanup: storage map + reversible suggestions -------------------------

  LibraryCleanupPlan cleanupPlan({required DateTime now}) {
    final entries = [for (final item in _items.values) item.managed];
    return LibraryCleanupPlan(
      storageMap: buildStorageMap(entries, now: now),
      plan: planOperations(
        suggestCleanup(entries, now: now),
        existingPaths: {for (final e in entries) e.path},
      ),
    );
  }

  // --- Sync + offline transport + swarm, capped by pairing -------------------

  SyncManifest get localManifest => SyncManifest([
        for (final item in _items.values)
          SyncFileState(
            path: item.path,
            hash: item.contentHash ?? '',
            size: item.sizeBytes,
            modifiedMs: item.modifiedAt.millisecondsSinceEpoch,
          ),
      ]);

  /// Plans folder sync against [remote], negotiates the offline path for
  /// the resulting transfer bytes, and pre-assigns rarest swarm blocks.
  /// Conflicts are surfaced in the sync plan and excluded from the byte
  /// total; a blocked negotiation yields no assignments at all.
  LibrarySharePlan sharePlan({
    required SyncManifest base,
    required SyncManifest remote,
    required DateTime now,
    required String localFingerprint,
    required String remoteFingerprint,
    required List<PathCapability> localCapabilities,
    required List<PathCapability> remoteCapabilities,
    required List<SwarmPeer> peers,
    required String downloaderId,
    required int blockCount,
    PairingCapabilityVerdict? pairingVerdict,
  }) {
    final syncPlan =
        syncPlanner.plan(base: base, local: localManifest, remote: remote, now: now);

    final localBySyncPath = <String, LibraryItem>{
      for (final item in _items.values)
        if (normalizeSyncPath(item.path) != null)
          normalizeSyncPath(item.path)!: item,
    };
    var totalBytes = 0;
    for (final action in syncPlan.actions) {
      switch (action.kind) {
        case SyncActionKind.upload:
          totalBytes += localBySyncPath[action.path]?.sizeBytes ?? 0;
        case SyncActionKind.download:
          totalBytes += remote[action.path]?.size ?? 0;
        case SyncActionKind.deleteRemote:
        case SyncActionKind.deleteLocal:
        case SyncActionKind.conflictKeepBoth:
        case SyncActionKind.conflictLocalWins:
        case SyncActionKind.conflictRemoteWins:
          break;
      }
    }

    final offline = negotiateOffline(
      localFingerprint: localFingerprint,
      remoteFingerprint: remoteFingerprint,
      local: localCapabilities,
      remote: remoteCapabilities,
      totalBytes: totalBytes,
    );
    if (offline == null) {
      _swarm = null;
      _pathSwitcher = null;
      return LibrarySharePlan(
        syncPlan: syncPlan,
        offlinePlan: null,
        assignments: const [],
        totalTransferBytes: totalBytes,
        blockedReasonAr:
            'لا مسار نقل بلا شبكة مشترك يقدر يحمل هذا الحجم؛ لم يبدأ شيء.',
      );
    }
    if (!peers.any((p) => p.id == downloaderId)) {
      throw ArgumentError.value(
          downloaderId, 'downloaderId', 'not among swarm peers');
    }

    final swarm = SwarmScheduler(blockCount: blockCount);
    for (final peer in peers) {
      swarm.addPeer(peer);
    }
    // Pairing verdict caps parallelism; without one, stay conservative.
    final cap = (pairingVerdict?.startingChannels ?? 4).clamp(1, 20);
    final assignments = <BlockAssignment>[];
    while (true) {
      final next = swarm.nextAssignment(downloaderId, maxInFlight: cap);
      if (next == null) break;
      assignments.add(next);
    }
    _swarm = swarm;
    _pathSwitcher = PathSwitcher(initial: offline.path);

    return LibrarySharePlan(
      syncPlan: syncPlan,
      offlinePlan: offline,
      assignments: List.unmodifiable(assignments),
      totalTransferBytes: totalBytes,
      blockedReasonAr: null,
    );
  }

  /// Marks a swarm block received; unverified bytes are rejected by the
  /// scheduler and the block returns to the pool.
  bool completeSwarmBlock(
    String downloaderId,
    int block, {
    required bool hashVerified,
  }) =>
      _swarm?.completeBlock(downloaderId, block,
          hashVerified: hashVerified) ??
      false;

  double swarmProgress(String peerId) => _swarm?.progressOf(peerId) ?? 0;

  /// Feeds measured path throughput into the switcher from the last
  /// share plan. Returns the path to use now, or null with no plan.
  OfflinePath? observePathMeasurements(
    Map<OfflinePath, double> measuredBps, {
    Set<OfflinePath> failed = const {},
  }) =>
      _pathSwitcher?.observe(measuredBps, failed: failed);

  /// Records a sync plan in the change log — only once the platform
  /// engine has actually applied it.
  void markSyncApplied(SyncPlan plan, DateTime at) =>
      syncChangeLog.recordPlan(plan, at);

  LibraryItem _requireItem(String id) {
    final item = _items[id];
    if (item == null) throw ArgumentError.value(id, 'id', 'unknown item');
    return item;
  }
}