import '../core/models.dart';
import '../platform/native_bridge.dart';
import 'library_media_coordinator.dart';
import 'pre_send_coordinator.dart';
import 'receive_open_coordinator.dart';
import 'turbo_engine.dart';

/// Live feed adapters: the real pairing / send / receive / device-file
/// paths hand their actual objects to the coordinators through here,
/// instead of the coordinators only ever seeing test fixtures.
///
/// Honesty rules:
/// - A peer's session token is a secret: it never enters a plan, a
///   target, or an index entry. Dispatch binds to a local session id.
/// - Nothing is invented: free space, hashes, headers and model
///   signals are passed only when the live path actually measured or
///   supplied them; otherwise they stay null/empty.
/// - Vault receives are never indexed into the library, and a file the
///   receive coordinator blocked is reported as blocked so the caller
///   can quarantine the plaintext the engine already wrote.

/// Maps one real selected device file into the pre-send selection.
PreSendFile preSendFileFromDevice(DeviceFileEntry entry) => PreSendFile(
      name: entry.name,
      bytes: entry.sizeBytes,
      thumbnailAvailable: entry.isImage || entry.isVideo,
    );

/// Maps a paired/discovered peer into a dispatch target. [sessionId]
/// is a local binding id minted by the caller, never the peer token.
PreSendTarget preSendTargetFromPeer(
  PeerDevice peer, {
  required String sessionId,
  bool vaultMode = false,
  int? freeBytes,
}) =>
    PreSendTarget(
      peerId: peer.id,
      sessionId: sessionId,
      name: peer.name,
      freeBytes: freeBytes,
      trusted: peer.isTrusted,
      vaultMode: vaultMode,
    );

/// Library id for a device file: its real path, so re-indexing the
/// same file replaces the entry instead of duplicating it.
String libraryIdForPath(String path) => 'device:$path';

/// Maps one indexed device file into the library. Folder becomes a
/// tag/album signal; no people/scene/OCR is claimed without a model.
LibraryItem libraryItemFromDevice(
  DeviceFileEntry entry, {
  List<int> header = const [],
}) =>
    LibraryItem(
      id: libraryIdForPath(entry.path),
      path: entry.path,
      sizeBytes: entry.sizeBytes,
      modifiedAt: entry.dateModifiedSec > 0
          ? DateTime.fromMillisecondsSinceEpoch(entry.dateModifiedSec * 1000)
          : DateTime.fromMillisecondsSinceEpoch(0),
      title: entry.name,
      tags: entry.folder.isEmpty ? const [] : [entry.folder],
      album: entry.folder,
      header: header,
      mimeType: entry.mimeType.isEmpty ? null : entry.mimeType,
    );

/// Maps a completed normal (non-vault) receive into the library so it
/// is searchable immediately. Callers must not call this for vault
/// receives: hidden content stays out of every index.
LibraryItem libraryItemFromReceived(
  IncomingWebFile incoming, {
  List<int> header = const [],
  DateTime? at,
}) =>
    LibraryItem(
      id: libraryIdForPath(incoming.savedPath),
      path: incoming.savedPath,
      sizeBytes: incoming.sizeBytes,
      modifiedAt: at ?? DateTime.now(),
      title: incoming.fileName,
      tags: const ['مستلم'],
      header: header,
      contentHash: incoming.checksumHex.isEmpty ? null : incoming.checksumHex,
    );

/// Builds the receive-coordinator request for a completed live
/// receive. [bytes] are the real file bytes the caller read back;
/// large files the caller chooses not to load simply do not enter
/// this path (see [LiveFeedTracker.maxCoordinatedReceiveBytes]).
ReceiveOpenRequest receiveRequestFromIncoming(
  IncomingWebFile incoming, {
  required List<int> bytes,
  int? freeSpaceBytes,
  bool userConfirmedWarnings = false,
}) =>
    ReceiveOpenRequest(
      fileName: incoming.fileName,
      bytes: bytes,
      freeSpaceBytes: freeSpaceBytes,
      userConfirmedWarnings: userConfirmedWarnings,
    );

/// Tracks live sessions so per-file engine progress becomes the
/// per-device aggregate the pre-send coordinator expects, and an
/// incoming manifest becomes an expectation the receive path can
/// reconcile completions against.
class LiveFeedTracker {
  LiveFeedTracker({this.maxCoordinatedReceiveBytes = 64 * 1024 * 1024});

  /// Completed receives larger than this are not loaded into memory
  /// for the coordinator; they stay on the engine's saved path and
  /// are indexed by metadata only. The limit is explicit, not silent.
  final int maxCoordinatedReceiveBytes;

  final Map<String, _OutgoingFeed> _outgoing = {};
  final Map<String, _IncomingFeed> _incoming = {};

  bool shouldCoordinateReceive(int sizeBytes) =>
      sizeBytes >= 0 && sizeBytes <= maxCoordinatedReceiveBytes;

  // --- Outgoing (pairing -> pre-send -> dispatch) -------------------

  void beginOutgoing(String peerId, List<DeviceFileEntry> files) {
    _outgoing[peerId] = _OutgoingFeed(
      totalBytes: files.fold(0, (sum, f) => sum + f.sizeBytes),
      fileTotals: {for (final f in files) f.name: f.sizeBytes},
    );
  }

  /// Aggregate sent bytes for [peerId] after one per-file progress
  /// event, or null when no live send is tracked for that peer.
  /// Progress never moves backwards and never exceeds the total.
  int? outgoingAggregate(String peerId, RealTransferProgress prog) {
    final feed = _outgoing[peerId];
    if (feed == null || !prog.isOutgoing) return null;
    final previous = feed.perFile[prog.fileName] ?? 0;
    final clamped = prog.transferredBytes.clamp(0, prog.totalBytes);
    if (clamped > previous) feed.perFile[prog.fileName] = clamped;
    final aggregate =
        feed.perFile.values.fold(0, (sum, v) => sum + v);
    return aggregate.clamp(0, feed.totalBytes);
  }

  int? outgoingTotal(String peerId) => _outgoing[peerId]?.totalBytes;

  void endOutgoing(String peerId) => _outgoing.remove(peerId);

  bool isTrackingOutgoing(String peerId) => _outgoing.containsKey(peerId);

  // --- Incoming (manifest -> progress -> completion) ----------------

  void beginIncoming(IncomingTransferSession session) {
    _incoming[session.sessionId] = _IncomingFeed(
      peerName: session.peerName,
      expected: {for (final f in session.files) f.fileName: f.sizeBytes},
    );
  }

  /// Records one completed incoming file against its manifest.
  /// Returns false when the file was not announced (still accepted
  /// by the caller, but flagged as unannounced), true when matched.
  bool completeIncoming(String sessionId, IncomingWebFile incoming) {
    final feed = _incoming[sessionId];
    if (feed == null) return false;
    feed.completed.add(incoming.fileName);
    return feed.expected.containsKey(incoming.fileName);
  }

  /// Finds the tracked incoming session expecting [fileName], if any.
  String? incomingSessionFor(String fileName) {
    for (final entry in _incoming.entries) {
      if (entry.value.expected.containsKey(fileName) &&
          !entry.value.completed.contains(fileName)) {
        return entry.key;
      }
    }
    return null;
  }

  bool incomingComplete(String sessionId) {
    final feed = _incoming[sessionId];
    if (feed == null) return false;
    return feed.expected.keys.every(feed.completed.contains);
  }

  void endIncoming(String sessionId) => _incoming.remove(sessionId);
}

class _OutgoingFeed {
  _OutgoingFeed({required this.totalBytes, required this.fileTotals});

  final int totalBytes;
  final Map<String, int> fileTotals;
  final Map<String, int> perFile = {};
}

class _IncomingFeed {
  _IncomingFeed({required this.peerName, required this.expected});

  final String peerName;
  final Map<String, int> expected;
  final Set<String> completed = {};
}