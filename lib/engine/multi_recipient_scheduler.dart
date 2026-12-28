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
  })  : _expectedPeerIds = Set<String>.from(expectedPeerIds),
        scheduler = MultiRecipientFairScheduler(
          maxConcurrentChunks: maxConcurrentChunks,
        ) {
    if (_expectedPeerIds.isEmpty ||
        _expectedPeerIds.any((id) => id.trim().isEmpty)) {
      throw ArgumentError('At least one valid recipient is required.');
    }
  }

  final MultiRecipientFairScheduler scheduler;
  final Set<String> _expectedPeerIds;
  final Set<String> _failedPeers = <String>{};
  final Set<String> _completedPeers = <String>{};
  final Map<String, Future<void> Function()> _actions = {};
  final Map<String, Completer<void>> _completions = {};
  bool _started = false;
  bool _pumpScheduled = false;
  bool _pumping = false;

  int get pendingCount => scheduler.pendingCount;
  Set<String> get activePeers => scheduler.activePeers;

  Future<void> schedule(
    RecipientChunkTask task,
    Future<void> Function() execute,
  ) {
    if (!_expectedPeerIds.contains(task.peerId)) {
      throw StateError('Chunk task belongs to an unregistered recipient.');
    }
    if (_failedPeers.contains(task.peerId) || _completedPeers.contains(task.peerId)) {
      throw StateError('Recipient is no longer accepting chunk work.');
    }
    final key = _key(task);
    if (_actions.containsKey(key)) {
      throw StateError('Duplicate recipient chunk task: $key');
    }
    final completion = Completer<void>();
    scheduler.enqueue(task);
    _actions[key] = execute;
    _completions[key] = completion;
    _schedulePump();
    return completion.future;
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
    _schedulePump();
  }

  void cancelPeer(String peerId) {
    scheduler.cancelPeer(peerId);
    _failedPeers.add(peerId);
    final keys = _actions.keys
        .where((key) => key.startsWith('$peerId|'))
        .toList(growable: false);
    for (final key in keys) {
      _actions.remove(key);
      final completion = _completions.remove(key);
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
      if (!_started && !admitted) return;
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
            if (!completion.isCompleted) completion.complete();
          } catch (error, stackTrace) {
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
