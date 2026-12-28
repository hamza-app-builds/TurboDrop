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
