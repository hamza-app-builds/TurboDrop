/// Point 10 — swarm transfer: 3+ devices, rarest-block-first.
///
/// Pure protocol unit. Every peer advertises the blocks it holds
/// (bitfield as a set); a downloader is assigned the *rarest* block it
/// still lacks — the one fewest peers can serve — so scarce blocks spread
/// before their only holder leaves. A peer that completes a block
/// immediately becomes a source for it. In-flight blocks are not
/// re-assigned (except endgame duplicates), a departing peer's
/// in-flight blocks return to the pool, and a block is only marked
/// held after the caller's hash check passes (point 9/31 verify).
///
/// Honesty limits: this is the scheduling brain, not the radio. Real
/// sockets, per-peer encryption (points 1-4) and device measurements
/// are integration steps; nothing here claims a speed.
class SwarmPeer {
  SwarmPeer({
    required this.id,
    Set<int>? have,
    this.measuredBytesPerSecond,
  }) : have = {...?have};

  final String id;

  /// Block indexes this peer verifiably holds.
  final Set<int> have;

  /// Measured throughput only; null = unmeasured, never invented.
  double? measuredBytesPerSecond;
}

class BlockAssignment {
  const BlockAssignment({
    required this.block,
    required this.fromPeerId,
    required this.availability,
    this.endgameDuplicate = false,
  });

  final int block;
  final String fromPeerId;

  /// How many peers held this block when assigned (rarity evidence).
  final int availability;
  final bool endgameDuplicate;
}

class SwarmScheduler {
  SwarmScheduler({required this.blockCount}) {
    if (blockCount <= 0) {
      throw ArgumentError('blockCount must be positive');
    }
  }

  final int blockCount;
  final Map<String, SwarmPeer> _peers = {};

  /// downloaderId -> block -> sourcePeerId
  final Map<String, Map<int, String>> _inFlight = {};

  void addPeer(SwarmPeer peer) {
    if (peer.id.isEmpty) throw ArgumentError('peer id required');
    for (final b in peer.have) {
      _checkBlock(b);
    }
    _peers[peer.id] = peer;
  }

  /// A departing peer's in-flight downloads return to the pool.
  void removePeer(String peerId) {
    _peers.remove(peerId);
    _inFlight.remove(peerId);
    for (final downloads in _inFlight.values) {
      downloads.removeWhere((_, source) => source == peerId);
    }
  }

  SwarmPeer? peer(String id) => _peers[id];
  int get peerCount => _peers.length;

  /// How many peers hold [block] right now.
  int availability(int block) {
    _checkBlock(block);
    return _peers.values.where((p) => p.have.contains(block)).length;
  }

  bool isComplete(String peerId) =>
      _peers[peerId]?.have.length == blockCount;

  double progressOf(String peerId) =>
      (_peers[peerId]?.have.length ?? 0) / blockCount;

  /// Blocks nobody holds — the swarm cannot finish until a holder joins.
  List<int> unavailableBlocks() => [
    for (var b = 0; b < blockCount; b++)
      if (availability(b) == 0) b,
  ];

  /// Assign the next block for [downloaderId], rarest first.
  ///
  /// Returns null when the downloader is complete, when
  /// [maxInFlight] assignments are already outstanding, or when no
  /// reachable peer holds a needed block. Source choice among holders
  /// prefers the fastest *measured* peer; unmeasured peers rank last
  /// but remain usable. In endgame (every missing block already in
  /// flight) a duplicate assignment is allowed so one slow peer cannot
  /// stall completion; the first verified copy wins.
  BlockAssignment? nextAssignment(
    String downloaderId, {
    int maxInFlight = 4,
  }) {
    final downloader = _peers[downloaderId];
    if (downloader == null) throw ArgumentError('unknown peer');
    if (maxInFlight <= 0) throw ArgumentError('maxInFlight positive');
    final flight = _inFlight.putIfAbsent(downloaderId, () => {});
    if (flight.length >= maxInFlight) return null;

    final missing = [
      for (var b = 0; b < blockCount; b++)
        if (!downloader.have.contains(b)) b,
    ];
    if (missing.isEmpty) return null;

    var candidates = missing.where((b) => !flight.containsKey(b)).toList();
    var endgame = false;
    if (candidates.isEmpty) {
      candidates = missing;
      endgame = true;
    }

    // Rarest first; deterministic tie-break by block index.
    candidates.sort((a, b) {
      final byRarity = availability(a).compareTo(availability(b));
      return byRarity != 0 ? byRarity : a.compareTo(b);
    });

    for (final block in candidates) {
      final holders = _peers.values
          .where((p) => p.id != downloaderId && p.have.contains(block))
          .toList();
      if (holders.isEmpty) continue;
      holders.sort((a, b) {
        final sa = a.measuredBytesPerSecond;
        final sb = b.measuredBytesPerSecond;
        if (sa == null && sb == null) return a.id.compareTo(b.id);
        if (sa == null) return 1;
        if (sb == null) return -1;
        final bySpeed = sb.compareTo(sa);
        return bySpeed != 0 ? bySpeed : a.id.compareTo(b.id);
      });
      final source = holders.first;
      flight[block] = source.id;
      return BlockAssignment(
        block: block,
        fromPeerId: source.id,
        availability: availability(block),
        endgameDuplicate: endgame,
      );
    }
    return null;
  }

  /// Mark an in-flight block received. [hashVerified] must come from
  /// the point-9/31 hash check; unverified bytes are rejected and the
  /// block returns to the pool. On success the downloader instantly
  /// becomes a source for the block.
  bool completeBlock(
    String downloaderId,
    int block, {
    required bool hashVerified,
  }) {
    _checkBlock(block);
    final flight = _inFlight[downloaderId];
    if (flight == null || !flight.containsKey(block)) return false;
    flight.remove(block);
    if (!hashVerified) return false;
    _peers[downloaderId]?.have.add(block);
    return true;
  }

  /// Release an in-flight block (timeout, slow peer) back to the pool.
  void releaseBlock(String downloaderId, int block) {
    _inFlight[downloaderId]?.remove(block);
  }

  int inFlightCount(String peerId) => _inFlight[peerId]?.length ?? 0;

  void _checkBlock(int block) {
    if (block < 0 || block >= blockCount) {
      throw ArgumentError('block out of range');
    }
  }
}