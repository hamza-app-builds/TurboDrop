/// Integration 2 — pre-send / transfer-state coordinator.
///
/// Wires the eight protocol units that previously stood alone into one
/// actual pre-send path, without changing any of them:
///
///  * [PreSendPreviewBuilder] — per-target preview + fingerprint; the
///    confirmation is bound to that fingerprint, so a selection that
///    changed after preview can never start.
///  * [TransferAssistant] — send order (pinned/urgent first, suspected
///    duplicates last), duplicate groups, interruption forecast.
///  * [SmartCompressionPlanner] — only verified measured compression
///    winners shrink the preview's effective bytes; unmeasured items
///    surface as recommended trials, never as promised savings.
///  * [LiveMetricsTracker] — measured throughput feeds the preview ETA
///    and the assistant forecast before sending, and measured samples
///    drive the live snapshot (and schedule pauses) during sending.
///  * [MultiDeviceDispatch] — one bound job per target; channel
///    allocation, per-device pause/resume/cancel/fail/retry and
///    session/payload-bound progress reporting.
///  * [GuestSessionAuthority] — a guest target is checked against the
///    live grant at preview time *without consuming quota*; quota is
///    consumed atomically, once, only when dispatch actually starts.
///  * [SmartScheduler] / [ScheduledJobQueue] — a policy that says
///    wait/pause defers the confirmed send and re-checks on [tick];
///    a pause decision during dispatch pauses every active job.
///  * [TransferMemory] — destination suggestions annotate the plan
///    before sending; a completed non-guest transfer is recorded
///    exactly once. Guests are never recorded (no saved trust).
///
/// This unit opens no sockets and touches no platform APIs: the state
/// layer supplies selections, targets, measured candidates and device
/// readings, renders [PreSendPlan]/[PreSendState], and feeds measured
/// progress back through [recordProgress]/[recordMetricsSample].
library;

import 'guest_session.dart';
import 'live_metrics.dart';
import 'multi_device_dispatch.dart';
import 'pre_send_preview.dart';
import 'smart_compression_planner.dart';
import 'smart_schedule.dart';
import 'transfer_assistant.dart';
import 'transfer_memory.dart';

/// One file in the user's selection, carrying every signal the eight
/// units need so the state layer builds it once.
class PreSendFile {
  const PreSendFile({
    required this.name,
    required this.bytes,
    this.thumbnailAvailable = false,
    this.contentHash,
    this.perceptualHash,
    this.receiverHasBytes,
    this.pinned = false,
    this.deadline,
    this.excluded = false,
    this.alreadyCompressed,
  });

  final String name;
  final int bytes;
  final bool thumbnailAvailable;
  final String? contentHash;
  final int? perceptualHash;

  /// Bytes the receiver already holds (delta), when announced.
  final int? receiverHasBytes;
  final bool pinned;
  final DateTime? deadline;

  /// Removed in the preview: visible to the user, sent to nobody and
  /// excluded from every unit's computation.
  final bool excluded;

  /// Magic-byte override for the compression planner; null classifies
  /// by extension.
  final bool? alreadyCompressed;
}

/// One destination device for this send.
class PreSendTarget {
  const PreSendTarget({
    required this.peerId,
    required this.sessionId,
    required this.name,
    this.freeBytes,
    this.trusted = false,
    this.vaultMode = false,
    this.weight = 1,
    this.guestToken,
    this.guestIdentity,
  });

  final String peerId;

  /// Authenticated session bound to this device; dispatch rejects
  /// progress reported under any other session.
  final String sessionId;
  final String name;

  /// Free space announced by the receiver; null = unknown.
  final int? freeBytes;
  final bool trusted;
  final bool vaultMode;

  /// Priority share of the channel budget (1 = normal).
  final int weight;

  /// Non-null marks a temporary guest target. [guestToken] is the
  /// grant token presented by the guest and [guestIdentity] the
  /// authenticated peer identity; both are checked against the live
  /// [GuestSessionAuthority] grant. The token is never copied into
  /// any plan/state snapshot.
  final String? guestToken;
  final String? guestIdentity;

  bool get isGuest => guestToken != null || guestIdentity != null;
}

enum PreSendPhase {
  /// No plan prepared yet.
  draft,

  /// Plan is sendable and waiting for the user's confirmation.
  ready,

  /// Something must be fixed first; see blockers.
  blocked,

  /// Confirmed (or confirmable) but the schedule policy says wait.
  deferred,

  /// Dispatch jobs are active.
  dispatching,

  /// Dispatch started but every job is paused (user or schedule).
  paused,

  /// Every target finished (or needed no bytes).
  completed,

  /// Every remaining job failed or was cancelled.
  failed,
}

/// Per-target slice of a prepared plan.
class PreSendTargetPlan {
  const PreSendTargetPlan({
    required this.target,
    required this.preview,
    required this.payloadId,
    required this.memorySuggestion,
    required this.blockersAr,
  });

  final PreSendTarget target;
  final PreSendPreview preview;

  /// Dispatch payload binding: preview fingerprint + peer, so content
  /// previewed for one device cannot be dispatched to another.
  final String payloadId;

  /// Transfer-memory suggestion for this peer, when history supports
  /// one; null otherwise (never invented).
  final DestinationSuggestion? memorySuggestion;

  /// Coordinator-level blockers for this target (guest grant, binding
  /// conflicts). Preview blockers live in [PreSendPreview.notes].
  final List<String> blockersAr;

  bool get canSend => preview.canSend && blockersAr.isEmpty;
}

/// The immutable result of [PreSendCoordinator.prepare]: everything
/// the confirmation screen renders and [PreSendCoordinator.start]
/// later validates against.
class PreSendPlan {
  const PreSendPlan({
    required this.fingerprint,
    required this.targets,
    required this.assistant,
    required this.compression,
    required this.compressionTrials,
    required this.suggestions,
    required this.scheduleDecision,
    required this.blockersAr,
    required this.notesAr,
    required this.orderedFileNames,
  });

  /// Combined fingerprint over every target preview. [start] requires
  /// the exact fingerprint the user confirmed.
  final String fingerprint;
  final List<PreSendTargetPlan> targets;
  final AssistantPlan assistant;
  final CompressionPlan compression;

  /// Codec trials worth measuring before promising any saving.
  final List<CompressionTrial> compressionTrials;

  /// Ranked destination suggestions from transfer memory.
  final List<DestinationSuggestion> suggestions;

  /// Null when no schedule policy is configured.
  final ScheduleDecision? scheduleDecision;

  /// Plan-level blockers (no targets, duplicate bindings, schedule
  /// readings missing, ...). Any blocker stops the whole send:
  /// partial dispatch to a subset is never silent.
  final List<String> blockersAr;
  final List<String> notesAr;

  /// Assistant send order over included files.
  final List<String> orderedFileNames;

  bool get canSend =>
      blockersAr.isEmpty &&
      targets.isNotEmpty &&
      targets.every((t) => t.canSend);

  /// True when the plan is sendable but the schedule policy defers it.
  bool get isDeferred =>
      canSend && scheduleDecision != null && !scheduleDecision!.mayRun;

  int get totalEffectiveBytes =>
      targets.fold(0, (sum, t) => sum + t.preview.effectiveBytes);
}

/// Outcome of a [PreSendCoordinator.start]/[PreSendCoordinator.tick].
class PreSendStartResult {
  const PreSendStartResult({
    required this.started,
    required this.phase,
    required this.reasonsAr,
    required this.channelAllocation,
  });

  final bool started;
  final PreSendPhase phase;
  final List<String> reasonsAr;

  /// peerId -> allocated channels; empty unless [started].
  final Map<String, int> channelAllocation;
}

/// Live state snapshot for the transfer screen.
class PreSendState {
  const PreSendState({
    required this.phase,
    required this.plan,
    required this.dispatchStatuses,
    required this.metrics,
    required this.scheduleDecision,
    required this.queuedJobIds,
  });

  final PreSendPhase phase;
  final PreSendPlan? plan;
  final List<DispatchJobStatus> dispatchStatuses;
  final LiveMetricsSnapshot metrics;
  final ScheduleDecision? scheduleDecision;

  /// Deferred sends waiting in the smart-schedule queue.
  final List<String> queuedJobIds;
}

class PreSendCoordinator {
  PreSendCoordinator({
    TransferMemory? memory,
    GuestSessionAuthority? guestAuthority,
    this.schedulePolicy,
    int channelBudget = 20,
    DateTime Function()? clock,
  })  : _memory = memory ?? TransferMemory(),
        _guestAuthority = guestAuthority,
        _dispatch = MultiDeviceDispatch(channelBudget: channelBudget),
        _clock = clock ?? DateTime.now;

  final TransferMemory _memory;
  final GuestSessionAuthority? _guestAuthority;
  final SmartSchedulePolicy? schedulePolicy;
  final MultiDeviceDispatch _dispatch;
  final LiveMetricsTracker _metrics = LiveMetricsTracker();
  final ScheduledJobQueue _queue = ScheduledJobQueue();
  final DateTime Function() _clock;

  static const _previewBuilder = PreSendPreviewBuilder();
  static const _assistant = TransferAssistant();
  static const _planner = SmartCompressionPlanner();

  PreSendPlan? _plan;
  ScheduleDecision? _scheduleDecision;
  bool _started = false;
  bool _memoryRecorded = false;
  String? _pendingConfirmedFingerprint;
  int _queueSequence = 0;

  /// Peers whose effective payload is zero bytes (everything already
  /// on the receiver): no dispatch job is created for them.
  final Set<String> _noBytesPeers = {};

  PreSendPlan? get plan => _plan;
  TransferMemory get memory => _memory;
  GuestSessionStatus? get guestStatus => _guestAuthority?.status;

  PreSendPhase get phase {
    final plan = _plan;
    if (plan == null) return PreSendPhase.draft;
    if (!_started) {
      if (!plan.canSend) return PreSendPhase.blocked;
      if (_scheduleDecision != null && !_scheduleDecision!.mayRun) {
        return PreSendPhase.deferred;
      }
      return PreSendPhase.ready;
    }
    final statuses = _dispatch.statuses;
    if (statuses.isEmpty) return PreSendPhase.completed;
    final unfinished = statuses.where((s) =>
        s.state != DispatchJobState.done &&
        s.state != DispatchJobState.cancelled);
    if (unfinished.isEmpty) {
      final anyDone =
          statuses.any((s) => s.state == DispatchJobState.done);
      return anyDone ? PreSendPhase.completed : PreSendPhase.failed;
    }
    if (unfinished.every((s) =>
        s.state == DispatchJobState.failed ||
        s.state == DispatchJobState.cancelled)) {
      return PreSendPhase.failed;
    }
    if (unfinished.any((s) => s.state == DispatchJobState.active)) {
      return PreSendPhase.dispatching;
    }
    return PreSendPhase.paused;
  }

  PreSendState get state => PreSendState(
        phase: phase,
        plan: _plan,
        dispatchStatuses:
            _started ? _dispatch.statuses : const <DispatchJobStatus>[],
        metrics: _metrics.snapshot,
        scheduleDecision: _scheduleDecision,
        queuedJobIds: _queue.runnable(
          // Listing must not depend on runnability: ask with a run
          // decision purely to read the queue contents in order.
          const ScheduleDecision(ScheduleAction.run, ScheduleReason.ready),
        ).map((j) => j.id).toList(growable: false),
      );

  /// Builds the full pre-send plan. Pure with respect to quota and
  /// dispatch: preparing (repeatedly) consumes no guest quota, starts
  /// no job and records no memory.
  ///
  /// [measuredCandidates] are verified compression measurements; only
  /// planner-chosen winners shrink effective bytes. [link] carries
  /// measured link conditions; throughput/battery/thermal/RTT/loss
  /// fall back to the live-metrics tracker when [link] leaves them
  /// unmeasured. [device] is required when a schedule policy is set —
  /// without readings the plan fails closed instead of guessing.
  PreSendPlan prepare({
    required List<PreSendFile> selection,
    required List<PreSendTarget> targets,
    List<MeasuredCompressionCandidate> measuredCandidates = const [],
    List<CodecCapability> codecCapabilities = const [gzipCapability],
    CompressionObjective compressionObjective =
        CompressionObjective.balanced,
    CompressionLevelPreference compressionPreference =
        CompressionLevelPreference.balanced,
    bool allowLossyCompression = false,
    LinkConditions link = const LinkConditions(),
    DeviceSnapshot? device,
  }) {
    if (_started) {
      throw StateError('Cannot re-prepare after dispatch started.');
    }
    final blockers = <String>[];
    final notes = <String>[];
    final included =
        selection.where((f) => !f.excluded).toList(growable: false);
    final valid = included.where((f) => f.bytes >= 0).toList(growable: false);

    // --- bindings: one peer, one session, exactly once --------------
    if (targets.isEmpty) {
      blockers.add('مفيش جهاز وجهة مختار للإرسال');
    }
    final seenPeers = <String>{};
    final seenSessions = <String>{};
    for (final t in targets) {
      if (t.peerId.trim().isEmpty || t.sessionId.trim().isEmpty) {
        blockers.add('وجهة بدون معرّف جهاز أو جلسة صالحة');
      }
      if (!seenPeers.add(t.peerId)) {
        blockers.add('الجهاز «${t.name}» مكرر في قائمة الوجهات');
      }
      if (!seenSessions.add(t.sessionId)) {
        blockers.add('جلسة واحدة لا يمكن مشاركتها بين جهازين');
      }
      if (t.weight < 1) {
        blockers.add('وزن أولوية غير صالح للجهاز «${t.name}»');
      }
    }

    // --- measured throughput: live metrics first, caller second -----
    final metrics = _metrics.snapshot;
    final throughputMbps = link.throughputSamplesMbps.isNotEmpty
        ? link.throughputSamplesMbps
        : metrics.speedHistoryMBps
            .where((s) => s > 0)
            .map((s) => s * 8) // MB/s -> Mbit/s
            .toList(growable: false);
    final conditions = LinkConditions(
      rssiDbm: link.rssiDbm,
      rttMs: link.rttMs ?? metrics.roundTripMs,
      lossRate: link.lossRate ??
          (metrics.packetLossPercent == null
              ? null
              : metrics.packetLossPercent! / 100),
      throughputSamplesMbps: throughputMbps,
      batteryPercent: link.batteryPercent ?? metrics.batteryPercent,
      charging: link.charging,
      thermalLevel: link.thermalLevel ?? metrics.thermalPressure,
      remainingBytes: link.remainingBytes ??
          valid.fold<int>(0, (sum, f) => sum + f.bytes),
    );

    // --- assistant: order, duplicates, forecast ----------------------
    final assistant = _assistant.plan(
      [
        for (final f in valid)
          AssistantFile(
            name: f.name,
            bytes: f.bytes,
            contentHash: f.contentHash,
            perceptualHash: f.perceptualHash,
            pinned: f.pinned,
            deadline: f.deadline,
          ),
      ],
      conditions,
      now: _clock(),
    );
    notes.addAll(assistant.notesAr);

    // --- compression: measured winners only --------------------------
    final compressionRequest = CompressionRequest(
      items: [
        for (final f in valid)
          CompressionItem(
            name: f.name,
            bytes: f.bytes,
            alreadyCompressed: f.alreadyCompressed,
          ),
      ],
      capabilities: codecCapabilities,
      objective: compressionObjective,
      preference: compressionPreference,
      measuredLinkMbps: throughputMbps.isEmpty
          ? null
          : (List.of(throughputMbps)..sort())[throughputMbps.length ~/ 2],
      batteryPercent: conditions.batteryPercent,
      charging: conditions.charging,
      thermalLevel: conditions.thermalLevel,
      allowLossy: allowLossyCompression,
    );
    final compression =
        _planner.evaluate(compressionRequest, measuredCandidates);
    final trials = _planner.recommendTrials(compressionRequest);
    notes.addAll(compression.notesAr);
    // Candidates are keyed by file name, so a measured winner is only
    // applied when the name is unambiguous in the selection; applying
    // one file's measurement to a same-named file would invent bytes.
    final nameCounts = <String, int>{};
    for (final f in valid) {
      nameCounts[f.name] = (nameCounts[f.name] ?? 0) + 1;
    }
    final measuredOutputByName = <String, int>{
      for (final d in compression.decisions)
        if (d.action == CompressionAction.compress &&
            d.measuredOutputBytes != null &&
            nameCounts[d.item.name] == 1)
          d.item.name: d.measuredOutputBytes!,
    };
    if (compression.unmeasuredCount > 0) {
      notes.add(
          'فيه ${compression.unmeasuredCount} ملف لسه محتاج قياس ضغط فعلي؛ '
          'لن يُعلن أي توفير قبل القياس');
    }

    // --- transfer memory: suggestions annotate, never decide ---------
    final kind = kindForBundle(valid.map((f) => f.name));
    final suggestions =
        _memory.suggestDestinations(kind: kind, now: _clock());
    final suggestionByPeer = {for (final s in suggestions) s.peerId: s};

    // --- schedule -----------------------------------------------------
    ScheduleDecision? decision;
    if (schedulePolicy != null) {
      if (device == null) {
        blockers.add('سياسة الجدولة مفعّلة لكن حالة الجهاز غير مقاسة');
      } else {
        decision = SmartScheduler.decide(
          policy: schedulePolicy!,
          device: device,
          wasRunning: false,
        );
        if (!decision.mayRun) {
          notes.add('الجدولة الذكية تؤجل الإرسال (${decision.reason.name})'
              '${decision.retryAt == null ? '' : ' حتى ${decision.retryAt}'}');
        }
      }
    }
    _scheduleDecision = decision;

    // --- per-target preview + guest pre-check (no quota consumed) ----
    final targetPlans = <PreSendTargetPlan>[];
    for (final target in targets) {
      final preview = _previewBuilder.build(
        selection: [
          for (final f in included)
            PreviewItem(
              name: f.name,
              bytes: f.bytes,
              thumbnailAvailable: f.thumbnailAvailable,
              contentHash: f.contentHash,
              receiverHasBytes: f.receiverHasBytes,
              measuredCompressedBytes: measuredOutputByName[f.name],
            ),
        ],
        destination: PreviewDestination(
          name: target.name,
          freeBytes: target.freeBytes,
          trusted: target.trusted,
          guest: target.isGuest,
          vaultMode: target.vaultMode,
        ),
        measuredThroughputMbps: throughputMbps,
      );
      final targetBlockers = <String>[
        ..._guestPreCheck(target, preview),
      ];
      targetPlans.add(PreSendTargetPlan(
        target: target,
        preview: preview,
        payloadId: '${preview.fingerprint}:${target.peerId}',
        memorySuggestion: suggestionByPeer[target.peerId],
        blockersAr: List.unmodifiable(targetBlockers),
      ));
    }

    // One guest session exists at a time, so guest targets share one
    // quota: check the aggregate, not just each target alone.
    blockers.addAll(_guestAggregateBlockers(targetPlans));

    final fingerprint = _combinedFingerprint(targetPlans);
    final plan = PreSendPlan(
      fingerprint: fingerprint,
      targets: List.unmodifiable(targetPlans),
      assistant: assistant,
      compression: compression,
      compressionTrials: List.unmodifiable(trials),
      suggestions: List.unmodifiable(suggestions),
      scheduleDecision: decision,
      blockersAr: List.unmodifiable(blockers),
      notesAr: List.unmodifiable(notes),
      orderedFileNames: List.unmodifiable(
          assistant.orderedFiles.map((f) => f.name)),
    );
    _plan = plan;
    // A new plan invalidates any earlier deferred confirmation.
    _pendingConfirmedFingerprint = null;
    _queue.remove(_queueJobId);
    return plan;
  }

  static const _queueJobId = 'pre-send';

  /// Non-consuming guest check for the preview. Quota is only read
  /// here; [start] consumes it through `authorize`.
  List<String> _guestPreCheck(PreSendTarget target, PreSendPreview preview) {
    if (!target.isGuest) return const [];
    final authority = _guestAuthority;
    if (authority == null) {
      return ['وجهة ضيف بدون سلطة جلسات ضيف مفعّلة'];
    }
    final status = authority.status;
    if (status == null) {
      return ['جلسة الضيف غير نشطة أو انتهت'];
    }
    if (target.guestIdentity == null ||
        target.guestIdentity != status.peerIdentity) {
      return ['هوية الضيف لا تطابق الجلسة النشطة'];
    }
    if (target.guestToken == null || target.guestToken!.isEmpty) {
      return ['رمز جلسة الضيف مفقود'];
    }
    // Outgoing to the guest: the guest receives from the host.
    if (!status.permissions.contains(GuestPermission.receiveFromHost)) {
      return ['جلسة الضيف لا تسمح بالاستلام من المضيف'];
    }
    // Nothing will cross the wire (already on the receiver), so no
    // quota is needed or consumed for this target.
    if (preview.effectiveBytes <= 0) return const [];
    if (preview.fileCount > status.remainingFiles) {
      return [
        'عدد الملفات (${preview.fileCount}) يتجاوز حصة الضيف '
            'المتبقية (${status.remainingFiles})'
      ];
    }
    if (preview.effectiveBytes > status.remainingBytes) {
      return ['حجم الإرسال يتجاوز حصة الضيف المتبقية'];
    }
    return const [];
  }

  /// Starts dispatch for the exact plan the user confirmed.
  ///
  /// Fails closed (nothing dispatched, no guest quota consumed) on a
  /// fingerprint mismatch or any blocker. When the schedule policy
  /// defers, the confirmed send is queued and [tick] starts it once
  /// the policy allows — the user is not asked to confirm twice.
  PreSendStartResult start({required String confirmedFingerprint}) {
    final plan = _plan;
    if (plan == null) {
      return const PreSendStartResult(
        started: false,
        phase: PreSendPhase.draft,
        reasonsAr: ['لا توجد خطة ما قبل إرسال جاهزة'],
        channelAllocation: {},
      );
    }
    if (_started) {
      return PreSendStartResult(
        started: false,
        phase: phase,
        reasonsAr: const ['الإرسال بدأ بالفعل'],
        channelAllocation: _dispatch.channelAllocation(),
      );
    }
    if (confirmedFingerprint != plan.fingerprint) {
      return PreSendStartResult(
        started: false,
        phase: phase,
        reasonsAr: const [
          'الاختيار تغيّر بعد المعاينة؛ راجع المعاينة وأكّد من جديد'
        ],
        channelAllocation: const {},
      );
    }
    if (!plan.canSend) {
      return PreSendStartResult(
        started: false,
        phase: PreSendPhase.blocked,
        reasonsAr: [
          ...plan.blockersAr,
          for (final t in plan.targets) ...t.blockersAr,
          for (final t in plan.targets)
            for (final n in t.preview.notes)
              if (n.severity == PreviewSeverity.blocker) n.textAr,
        ],
        channelAllocation: const {},
      );
    }
    if (_scheduleDecision != null && !_scheduleDecision!.mayRun) {
      _pendingConfirmedFingerprint = confirmedFingerprint;
      _queue.remove(_queueJobId);
      _queue.add(ScheduledJob(
        id: _queueJobId,
        sequence: _queueSequence++,
        deadline: _scheduleDecision!.retryAt,
      ));
      return PreSendStartResult(
        started: false,
        phase: PreSendPhase.deferred,
        reasonsAr: [
          'الجدولة الذكية تؤجل الإرسال (${_scheduleDecision!.reason.name})'
        ],
        channelAllocation: const {},
      );
    }
    return _dispatchNow(plan);
  }

  /// Re-checks the schedule policy with fresh device readings.
  ///
  /// Before dispatch: starts a previously confirmed deferred send as
  /// soon as the policy allows. During dispatch: a pause decision
  /// pauses every active job; a run decision resumes schedule-paused
  /// jobs only when [resumeWhenAllowed] is set by the caller.
  PreSendStartResult tick(
    DeviceSnapshot device, {
    bool resumeWhenAllowed = false,
  }) {
    final policy = schedulePolicy;
    if (policy == null) {
      return PreSendStartResult(
        started: false,
        phase: phase,
        reasonsAr: const ['لا توجد سياسة جدولة مفعّلة'],
        channelAllocation: const {},
      );
    }
    final decision = SmartScheduler.decide(
      policy: policy,
      device: device,
      wasRunning: _started && phase == PreSendPhase.dispatching,
    );
    _scheduleDecision = decision;

    if (!_started) {
      final pending = _pendingConfirmedFingerprint;
      if (pending != null && decision.mayRun) {
        final runnable = _queue.runnable(decision);
        if (runnable.any((j) => j.id == _queueJobId)) {
          _queue.remove(_queueJobId);
          _pendingConfirmedFingerprint = null;
          return start(confirmedFingerprint: pending);
        }
      }
      return PreSendStartResult(
        started: false,
        phase: phase,
        reasonsAr: [
          if (!decision.mayRun)
            'الجدولة الذكية ما زالت تؤجل الإرسال (${decision.reason.name})'
        ],
        channelAllocation: const {},
      );
    }

    if (!decision.mayRun) {
      for (final s in _dispatch.statuses) {
        if (s.state == DispatchJobState.active) _dispatch.pause(s.peerId);
      }
      return PreSendStartResult(
        started: false,
        phase: phase,
        reasonsAr: [
          'أوقفت الجدولة الذكية الإرسال مؤقتًا (${decision.reason.name})'
        ],
        channelAllocation: _dispatch.channelAllocation(),
      );
    }
    if (resumeWhenAllowed) {
      for (final s in _dispatch.statuses) {
        if (s.state == DispatchJobState.paused) _dispatch.resume(s.peerId);
      }
    }
    return PreSendStartResult(
      started: false,
      phase: phase,
      reasonsAr: const [],
      channelAllocation: _dispatch.channelAllocation(),
    );
  }

  /// Aggregate guest-quota check across all guest targets (they share
  /// the single live session). Non-consuming.
  List<String> _guestAggregateBlockers(List<PreSendTargetPlan> targets) {
    final guests = targets.where((t) => t.target.isGuest).toList();
    if (guests.length < 2) return const [];
    final status = _guestAuthority?.status;
    if (status == null) return const []; // per-target check reports it
    final files = guests
        .where((t) => t.preview.effectiveBytes > 0)
        .fold(0, (sum, t) => sum + t.preview.fileCount);
    final bytes =
        guests.fold(0, (sum, t) => sum + t.preview.effectiveBytes);
    if (files > status.remainingFiles || bytes > status.remainingBytes) {
      return ['مجموع الإرسال لوجهات الضيف يتجاوز حصة الجلسة المتبقية'];
    }
    return const [];
  }

  PreSendStartResult _dispatchNow(PreSendPlan plan) {
    // Guest quota: pre-validate every guest target first, then consume
    // atomically per target, so a failing guest cannot leave another
    // guest's quota spent with nothing dispatched.
    final aggregate = _guestAggregateBlockers(plan.targets);
    if (aggregate.isNotEmpty) {
      return PreSendStartResult(
        started: false,
        phase: PreSendPhase.blocked,
        reasonsAr: aggregate,
        channelAllocation: const {},
      );
    }
    for (final t in plan.targets) {
      final blockers = _guestPreCheck(t.target, t.preview);
      if (blockers.isNotEmpty) {
        return PreSendStartResult(
          started: false,
          phase: PreSendPhase.blocked,
          reasonsAr: blockers,
          channelAllocation: const {},
        );
      }
    }
    for (final t in plan.targets.where(
        (t) => t.target.isGuest && t.preview.effectiveBytes > 0)) {
      final ok = _guestAuthority!.authorize(
        token: t.target.guestToken!,
        authenticatedPeerIdentity: t.target.guestIdentity!,
        permission: GuestPermission.receiveFromHost,
        fileCount: t.preview.fileCount,
        byteCount: t.preview.effectiveBytes,
      );
      if (!ok) {
        return const PreSendStartResult(
          started: false,
          phase: PreSendPhase.blocked,
          reasonsAr: ['رفضت جلسة الضيف الإرسال (انتهت أو تجاوزت الحصة)'],
          channelAllocation: {},
        );
      }
    }

    for (final t in plan.targets) {
      if (t.preview.effectiveBytes <= 0) {
        // Everything is already on the receiver; no job, no bytes.
        _noBytesPeers.add(t.target.peerId);
        continue;
      }
      _dispatch.addDevice(
        peerId: t.target.peerId,
        sessionId: t.target.sessionId,
        payload: DevicePayload(
          payloadId: t.payloadId,
          fileCount: t.preview.fileCount,
          totalBytes: t.preview.effectiveBytes,
        ),
        weight: t.target.weight,
      );
    }
    _started = true;
    final allocation = _dispatch.startAll();
    _maybeRecordMemory();
    return PreSendStartResult(
      started: true,
      phase: phase,
      reasonsAr: [
        if (_noBytesPeers.isNotEmpty)
          'بعض الوجهات لديها المحتوى كاملًا؛ لن يُرسل لها شيء',
      ],
      channelAllocation: allocation,
    );
  }

  /// Reports measured progress for one device. Session/payload
  /// binding is enforced by dispatch: content previewed for another
  /// device is rejected, and other devices are unaffected.
  DispatchJobStatus recordProgress(
    String peerId, {
    required int sentBytes,
  }) {
    final targetPlan = _targetPlan(peerId);
    _dispatch.recordProgress(
      peerId,
      sessionId: targetPlan.target.sessionId,
      payloadId: targetPlan.payloadId,
      sentBytes: sentBytes,
    );
    _maybeRecordMemory();
    return _dispatch.statusOf(peerId);
  }

  /// Feeds one measured live sample into the metrics tracker and, when
  /// a schedule policy is set, applies its pause decision to dispatch.
  /// Totals default to the aggregate dispatch progress so the sample
  /// cannot disagree with the jobs it describes.
  LiveMetricsSnapshot recordMetricsSample({
    required double speedMBps,
    int? transferredBytes,
    int? totalBytes,
    int? activeLanes,
    List<double> laneSpeedsMBps = const [],
    double? thermalPressure,
    int? batteryPercent,
    bool? isCharging,
    double? roundTripMs,
    double? packetLossPercent,
    int? cellularBytes,
    DateTime? at,
  }) {
    final statuses =
        _started ? _dispatch.statuses : const <DispatchJobStatus>[];
    final snapshot = _metrics.add(LiveMetricsSample(
      at: at ?? _clock(),
      transferredBytes: transferredBytes ??
          statuses.fold(0, (sum, s) => sum + s.sentBytes),
      totalBytes:
          totalBytes ?? statuses.fold(0, (sum, s) => sum + s.totalBytes),
      speedMBps: speedMBps,
      activeLanes: activeLanes ??
          statuses
              .where((s) => s.state == DispatchJobState.active)
              .fold(0, (sum, s) => sum + s.allocatedChannels),
      laneSpeedsMBps: laneSpeedsMBps,
      thermalPressure: thermalPressure,
      batteryPercent: batteryPercent,
      roundTripMs: roundTripMs,
      packetLossPercent: packetLossPercent,
      cellularBytes: cellularBytes,
    ));

    // Measured device pressure pauses dispatch through the same
    // policy that gated the start; unmeasured fields never pause.
    if (_started &&
        schedulePolicy != null &&
        batteryPercent != null &&
        isCharging != null) {
      tick(DeviceSnapshot(
        now: at ?? _clock(),
        isCharging: isCharging,
        batteryPercent: batteryPercent,
        thermalPressure: thermalPressure ?? 0,
      ));
    }
    return snapshot;
  }

  void pausePeer(String peerId) => _dispatch.pause(peerId);

  /// Resumes one peer unless the current schedule decision forbids it.
  bool resumePeer(String peerId) {
    if (_scheduleDecision != null && !_scheduleDecision!.mayRun) {
      return false;
    }
    _dispatch.resume(peerId);
    return _dispatch.statusOf(peerId).state == DispatchJobState.active;
  }

  void cancelPeer(String peerId) {
    _dispatch.cancel(peerId);
    _maybeRecordMemory();
  }

  void failPeer(String peerId, String reason) =>
      _dispatch.fail(peerId, reason);

  void retryPeer(String peerId) {
    if (_scheduleDecision != null && !_scheduleDecision!.mayRun) return;
    _dispatch.retry(peerId);
  }

  DispatchJobStatus statusOf(String peerId) => _dispatch.statusOf(peerId);

  /// Records completed non-guest transfers in transfer memory, once.
  /// Guests are excluded by design: no habit, no saved trust.
  void _maybeRecordMemory() {
    if (!_started || _memoryRecorded) return;
    final plan = _plan;
    if (plan == null) return;
    final statuses = {for (final s in _dispatch.statuses) s.peerId: s};
    final allSettled = plan.targets.every((t) {
      if (_noBytesPeers.contains(t.target.peerId)) return true;
      final s = statuses[t.target.peerId];
      return s != null &&
          (s.state == DispatchJobState.done ||
              s.state == DispatchJobState.cancelled ||
              s.state == DispatchJobState.failed);
    });
    if (!allSettled) return;
    _memoryRecorded = true;
    for (final t in plan.targets) {
      if (t.target.isGuest) continue;
      if (_noBytesPeers.contains(t.target.peerId)) continue;
      final s = statuses[t.target.peerId];
      if (s == null || s.state != DispatchJobState.done) continue;
      _memory.record(TransferEvent(
        peerId: t.target.peerId,
        kind: kindForBundle(t.preview.items.map((i) => i.name)),
        bytes: t.preview.totalBytes,
        at: _clock(),
        accepted: true,
      ));
    }
  }

  PreSendTargetPlan _targetPlan(String peerId) {
    final plan = _plan;
    if (plan == null) throw StateError('No plan prepared.');
    for (final t in plan.targets) {
      if (t.target.peerId == peerId) return t;
    }
    throw ArgumentError.value(peerId, 'peerId');
  }

  static String _combinedFingerprint(List<PreSendTargetPlan> targets) {
    final buffer = StringBuffer();
    for (final t in targets) {
      buffer
        ..write(t.target.peerId)
        ..write(':')
        ..write(t.preview.fingerprint)
        ..write('|');
    }
    var hash = 0x811c9dc5;
    for (final unit in buffer.toString().codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return hash.toRadixString(16).padLeft(8, '0');
  }
}