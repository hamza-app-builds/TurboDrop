import 'dart:async';
import 'dart:collection';

/// Fair application-level scheduler for recipient-specific transfer chunks.
///
/// This class only schedules already-authorized work. It does not create
/// sessions, encrypt payloads, or authorize recipients; callers must provide a
/// distinct authenticated sessionId for each peer and encrypt each chunk
/// inside that peer's session before sending it.
class MultiRecipientFairScheduler {
  MultiRecipientFairScheduler({this.maxConcurrentChunks = 20}) {
    if (maxConcurrentChunks < 1 || maxConcurrentChunks > 20) {
      throw ArgumentError.value(maxConcurrentChunks, 'maxConcurrentChunks');
    }
  }

  final int maxConcurrentChunks;
  final Map<String, Queue<RecipientChunkTask>> _queues = {};
  final Map<String, String> _sessionByPeer = {};
  final Map<String, String> _peerBySession = {};
  final List<String> _rotation = [];
  int _cursor = 0;

  void enqueue(RecipientChunkTask task) {
    _validate(task);
    final existingSession = _sessionByPeer[task.peerId];
    if (existingSession != null && existingSession != task.sessionId) {
      throw StateError('A peer cannot change session during an active queue.');
    }
    final owner = _peerBySession[task.sessionId];
    if (owner != null && owner != task.peerId) {
      throw StateError('A session must not be shared across recipients.');
    }
    _sessionByPeer[task.peerId] = task.sessionId;
    _peerBySession[task.sessionId] = task.peerId;
    final queue = _queues.putIfAbsent(task.peerId, () {
      _rotation.add(task.peerId);
      return Queue<RecipientChunkTask>();
    });
    queue.add(task);
  }

  /// Returns at most [maxConcurrentChunks] tasks in round-robin peer order.
  /// Each call rotates the starting peer so one large recipient cannot starve
  /// smaller queues. Network completion/backpressure is owned by the caller.
  List<RecipientChunkTask> takeBatch() {
    if (_rotation.isEmpty) return const [];
    final result = <RecipientChunkTask>[];
    var idleVisits = 0;
    while (result.length < maxConcurrentChunks &&
        idleVisits < _rotation.length) {
      if (_cursor >= _rotation.length) _cursor = 0;
      final peerId = _rotation[_cursor];
      _cursor = (_cursor + 1) % _rotation.length;
      final queue = _queues[peerId];
      if (queue == null || queue.isEmpty) {
        idleVisits++;
        continue;
      }
      result.add(queue.removeFirst());
      idleVisits = 0;
    }
    _removeEmptyPeers();
    return List.unmodifiable(result);
  }

  void cancelPeer(String peerId) {
    _queues.remove(peerId);
    _rotation.remove(peerId);
    final session = _sessionByPeer.remove(peerId);
    if (session != null) _peerBySession.remove(session);
    if (_rotation.isEmpty) {
      _cursor = 0;
    } else {
      _cursor %= _rotation.length;
    }
  }

  int get pendingCount =>
      _queues.values.fold(0, (sum, queue) => sum + queue.length);

  Set<String> get activePeers => Set.unmodifiable(_queues.keys);

  void _removeEmptyPeers() {
    // Keep empty peer queues registered while a batch is in flight so later
    // enqueue calls retain the peer's session binding and round-robin slot.
  }

  static void _validate(RecipientChunkTask task) {
    if (task.peerId.trim().isEmpty ||
        task.sessionId.trim().isEmpty ||
        task.payloadId.trim().isEmpty ||
        task.chunkIndex < 0) {
      throw ArgumentError('Invalid recipient chunk task.');
    }
  }
}


typedef MultiRecipientChunkDispatcher = Future<void> Function(
  RecipientChunkTask task,
  Future<void> Function() execute,
);

/// Runs real per-recipient chunk actions through [MultiRecipientFairScheduler].
/// A short admission window lets all selected peers enqueue their first chunk
/// before dispatch begins, then every bounded batch is awaited end-to-end.
class MultiRecipientChunkCoordinator {
  MultiRecipientChunkCoordinator({
    required Set<String> expectedPeerIds,
    int maxConcurrentChunks = 20,
    this.maxOutstandingChunks = 256,
  })  : _expectedPeerIds = Set<String>.from(expectedPeerIds),
        scheduler = MultiRecipientFairScheduler(
          maxConcurrentChunks: maxConcurrentChunks,
        ) {
    if (maxOutstandingChunks < maxConcurrentChunks ||
        maxOutstandingChunks > 10000) {
      throw ArgumentError.value(
        maxOutstandingChunks,
        'maxOutstandingChunks',
        'must be at least maxConcurrentChunks and at most 10000',
      );
    }
    if (_expectedPeerIds.isEmpty ||
        _expectedPeerIds.any((id) => id.trim().isEmpty)) {
      throw ArgumentError('At least one valid recipient is required.');
    }
  }

  final MultiRecipientFairScheduler scheduler;
  final int maxOutstandingChunks;
  final Set<String> _expectedPeerIds;
  final Set<String> _failedPeers = <String>{};
  final Set<String> _completedPeers = <String>{};

  /// Session ownership tombstones for the coordinator's whole lifetime.
  /// Cancelling or failing a peer frees its queue, but its sessionId
  /// must never be adopted by another recipient (or swapped by the same
  /// peer): session reuse across recipients is exactly the substitution
  /// TD-035 forbids, including after a disconnect.
  final Map<String, String> _sessionOwner = {};
  final Map<String, String> _sessionByPeer = {};
  final Map<String, Future<void> Function()> _actions = {};
  final Map<String, Completer<void>> _completions = {};
  final Set<String> _scheduledKeys = <String>{};
  Completer<void>? _capacityChanged;
  int _outstandingCount = 0;
  bool _started = false;
  bool _pumpScheduled = false;
  bool _pumping = false;

  int get pendingCount => scheduler.pendingCount;
  int get outstandingCount => _outstandingCount;
  Set<String> get activePeers => scheduler.activePeers;

  Future<void> schedule(
    RecipientChunkTask task,
    Future<void> Function() execute,
  ) async {
    if (!_expectedPeerIds.contains(task.peerId)) {
      throw StateError('Chunk task belongs to an unregistered recipient.');
    }
    final sessionOwner = _sessionOwner[task.sessionId];
    if (sessionOwner != null && sessionOwner != task.peerId) {
      throw StateError(
        'Session ${task.sessionId} already belongs to another recipient; '
        'sessions are never reused across recipients.',
      );
    }
    final peerSession = _sessionByPeer[task.peerId];
    if (peerSession != null && peerSession != task.sessionId) {
      throw StateError('A recipient cannot change session mid-transfer.');
    }
    _sessionOwner[task.sessionId] = task.peerId;
    _sessionByPeer[task.peerId] = task.sessionId;
    final key = _key(task);
    if (!_scheduledKeys.add(key)) {
      throw StateError('Duplicate recipient chunk task: $key');
    }
    while (_outstandingCount >= maxOutstandingChunks) {
      if (_failedPeers.contains(task.peerId) ||
          _completedPeers.contains(task.peerId)) {
        _scheduledKeys.remove(key);
        throw StateError('Recipient is no longer accepting chunk work.');
      }
      final signal = _capacityChanged ??= Completer<void>();
      await signal.future;
    }
    if (_failedPeers.contains(task.peerId) ||
        _completedPeers.contains(task.peerId)) {
      _scheduledKeys.remove(key);
      throw StateError('Recipient is no longer accepting chunk work.');
    }

    final completion = Completer<void>();
    try {
      scheduler.enqueue(task);
      _actions[key] = execute;
      _completions[key] = completion;
      _outstandingCount++;
    } catch (_) {
      _scheduledKeys.remove(key);
      _signalCapacity();
      rethrow;
    }
    _schedulePump();
    await completion.future;
  }

  void markPeerFailed(String peerId) {
    if (!_expectedPeerIds.contains(peerId)) return;
    cancelPeer(peerId);
  }

  /// A recipient may already own every chunk (resume) and enqueue no work.
  /// Marking it complete releases the initial admission barrier for other peers.
  void markPeerComplete(String peerId) {
    if (!_expectedPeerIds.contains(peerId)) return;
    _completedPeers.add(peerId);
    _signalCapacity();
    _schedulePump();
  }

  /// Cancels one recipient in isolation: its queued chunks error out,
  /// capacity waiters for it are released with an error, and other
  /// recipients keep flowing. Chunks already executing cannot be
  /// un-sent; they finish (or fail) on their own and their futures
  /// settle normally, but no further chunk for this peer is dispatched.
  void cancelPeer(String peerId) {
    scheduler.cancelPeer(peerId);
    _failedPeers.add(peerId);
    _signalCapacity();
    final keys = _actions.keys
        .where((key) => key.startsWith('$peerId|'))
        .toList(growable: false);
    for (final key in keys) {
      _actions.remove(key);
      final completion = _completions.remove(key);
      _finishOutstanding(key);
      if (completion != null && !completion.isCompleted) {
        completion.completeError(StateError('Recipient transfer cancelled.'));
      }
    }
    _schedulePump();
  }

  void _schedulePump() {
    if (_pumpScheduled || _pumping) return;
    _pumpScheduled = true;
    Future<void>.delayed(const Duration(milliseconds: 25), () {
      _pumpScheduled = false;
      final admitted = _expectedPeerIds.every(
        (id) => scheduler.activePeers.contains(id) ||
            _failedPeers.contains(id) || _completedPeers.contains(id),
      );
      // If one recipient fills the bounded admission window before another
      // peer is scheduled, start draining rather than deadlocking the peer
      // that is waiting for a capacity slot.
      if (!_started &&
          !admitted &&
          scheduler.pendingCount < maxOutstandingChunks) {
        return;
      }
      _started = true;
      _pump();
    });
  }

  Future<void> _pump() async {
    if (_pumping) return;
    _pumping = true;
    try {
      while (scheduler.pendingCount > 0) {
        final batch = scheduler.takeBatch();
        if (batch.isEmpty) break;
        await Future.wait(batch.map((task) async {
          final key = _key(task);
          final action = _actions.remove(key);
          final completion = _completions.remove(key);
          if (action == null || completion == null) return;
          try {
            await action();
            _finishOutstanding(key);
            if (!completion.isCompleted) completion.complete();
          } catch (error, stackTrace) {
            _finishOutstanding(key);
            if (!completion.isCompleted) {
              completion.completeError(error, stackTrace);
            }
            markPeerFailed(task.peerId);
          }
        }));
      }
    } finally {
      _pumping = false;
      if (scheduler.pendingCount > 0) _schedulePump();
    }
  }

  void _finishOutstanding(String key) {
    if (!_scheduledKeys.remove(key)) return;
    if (_outstandingCount > 0) _outstandingCount--;
    _signalCapacity();
  }

  void _signalCapacity() {
    final signal = _capacityChanged;
    if (signal == null) return;
    _capacityChanged = null;
    if (!signal.isCompleted) signal.complete();
  }

  static String _key(RecipientChunkTask task) =>
      '${task.peerId}|${task.sessionId}|${task.payloadId}|${task.chunkIndex}';
}

class RecipientChunkTask {
  const RecipientChunkTask({
    required this.peerId,
    required this.sessionId,
    required this.payloadId,
    required this.chunkIndex,
  });

  final String peerId;
  final String sessionId;
  final String payloadId;
  final int chunkIndex;
}
