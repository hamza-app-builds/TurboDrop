import 'dart:convert';
import 'dart:math';

/// What a temporary guest may do during its single session.
///
/// Deliberately absent: browsing the host library, vault access, settings,
/// folder sync, and saving the peer as trusted. A guest grant can never be
/// upgraded into trust; a later visit needs a brand-new grant.
enum GuestPermission {
  /// Guest sends files to this device (host still approves each receive).
  sendToHost,

  /// Guest downloads only files the host explicitly offered in this session.
  receiveFromHost,
}

/// The one-time grant handed to a guest. [token] is a bearer secret for this
/// session only and must travel over the authenticated pairing channel.
class GuestSessionGrant {
  GuestSessionGrant({
    required this.token,
    required this.peerIdentity,
    required Set<GuestPermission> permissions,
    required this.expiresAt,
    required this.maxFiles,
    required this.maxBytes,
  }) : permissions = Set.unmodifiable(permissions);

  final String token;
  final String peerIdentity;
  final Set<GuestPermission> permissions;
  final DateTime expiresAt;
  final int maxFiles;
  final int maxBytes;
}

/// Read-only snapshot for UI countdown/quota display. Contains no token.
class GuestSessionStatus {
  const GuestSessionStatus({
    required this.peerIdentity,
    required this.permissions,
    required this.expiresAt,
    required this.remainingFiles,
    required this.remainingBytes,
  });

  final String peerIdentity;
  final Set<GuestPermission> permissions;
  final DateTime expiresAt;
  final int remainingFiles;
  final int remainingBytes;
}

/// Authority for point 27: one temporary guest session, limited permissions,
/// automatic expiry, and no saved trust.
///
/// In-memory only by design: nothing is written to disk, so restarting the
/// app (or ending/expiring the session) forgets the guest completely. Only
/// one guest session can exist at a time; issuing a new grant revokes the
/// previous one. Callers must still authenticate the peer identity (pairing
/// transcript) before calling [authorize], and must check [authorize] for
/// every file, not once per connection.
class GuestSessionAuthority {
  GuestSessionAuthority({
    DateTime Function()? clock,
    Duration lifetime = const Duration(minutes: 10),
    Random? random,
  }) : _clock = clock ?? DateTime.now,
       _lifetime = lifetime,
       _random = random ?? Random.secure() {
    if (lifetime <= Duration.zero ||
        lifetime > const Duration(minutes: 30)) {
      throw ArgumentError.value(
        lifetime,
        'lifetime',
        'Guest sessions must last 1 second to 30 minutes.',
      );
    }
  }

  static const int maxGuestFiles = 100;
  static const int maxGuestBytes = 8 * 1024 * 1024 * 1024; // 8 GiB

  final DateTime Function() _clock;
  final Duration _lifetime;
  final Random _random;
  _ActiveGuest? _active;

  /// Starts the single guest session, revoking any previous one.
  GuestSessionGrant issue({
    required String peerIdentity,
    Set<GuestPermission> permissions = const {GuestPermission.sendToHost},
    int maxFiles = 20,
    int maxBytes = 2 * 1024 * 1024 * 1024,
  }) {
    _validateIdentity(peerIdentity);
    if (permissions.isEmpty) {
      throw ArgumentError.value(
        permissions,
        'permissions',
        'Must not be empty.',
      );
    }
    if (maxFiles < 1 || maxFiles > maxGuestFiles) {
      throw ArgumentError.value(
        maxFiles,
        'maxFiles',
        'Must be 1..$maxGuestFiles.',
      );
    }
    if (maxBytes < 1 || maxBytes > maxGuestBytes) {
      throw ArgumentError.value(
        maxBytes,
        'maxBytes',
        'Must be 1..$maxGuestBytes.',
      );
    }
    final bytes = List<int>.generate(32, (_) => _random.nextInt(256));
    final token = base64Url.encode(bytes).replaceAll('=', '');
    final grant = GuestSessionGrant(
      token: token,
      peerIdentity: peerIdentity,
      permissions: permissions,
      expiresAt: _clock().add(_lifetime),
      maxFiles: maxFiles,
      maxBytes: maxBytes,
    );
    // One session only: replacing _active revokes the previous guest.
    _active = _ActiveGuest(grant: grant);
    return grant;
  }

  /// Authorizes one file action and consumes quota atomically.
  ///
  /// Returns false (consuming nothing) for an expired/ended session, wrong
  /// token or peer, a permission the grant does not hold, or quota overflow.
  bool authorize({
    required String token,
    required String authenticatedPeerIdentity,
    required GuestPermission permission,
    int fileCount = 1,
    int byteCount = 0,
  }) {
    final active = _live();
    if (active == null) return false;
    if (fileCount < 1 || byteCount < 0) return false;
    if (!_constantTimeEquals(token, active.grant.token)) return false;
    if (authenticatedPeerIdentity != active.grant.peerIdentity) return false;
    if (!active.grant.permissions.contains(permission)) return false;
    if (active.usedFiles + fileCount > active.grant.maxFiles) return false;
    if (active.usedBytes + byteCount > active.grant.maxBytes) return false;
    active.usedFiles += fileCount;
    active.usedBytes += byteCount;
    return true;
  }

  /// Current status, or null when no guest session is live.
  GuestSessionStatus? get status {
    final active = _live();
    if (active == null) return null;
    return GuestSessionStatus(
      peerIdentity: active.grant.peerIdentity,
      permissions: active.grant.permissions,
      expiresAt: active.grant.expiresAt,
      remainingFiles: active.grant.maxFiles - active.usedFiles,
      remainingBytes: active.grant.maxBytes - active.usedBytes,
    );
  }

  bool get hasActiveSession => _live() != null;

  /// Ends the session immediately (host action or transfer completion).
  /// Nothing about the guest is retained afterwards.
  void endSession() => _active = null;

  _ActiveGuest? _live() {
    final active = _active;
    if (active == null) return null;
    if (!_clock().isBefore(active.grant.expiresAt)) {
      _active = null; // automatic expiry; guest forgotten, no trust saved
      return null;
    }
    return active;
  }

  static void _validateIdentity(String identity) {
    if (identity.trim().isEmpty || identity.length > 256) {
      throw ArgumentError.value(identity, 'peerIdentity');
    }
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

class _ActiveGuest {
  _ActiveGuest({required this.grant});

  final GuestSessionGrant grant;
  int usedFiles = 0;
  int usedBytes = 0;
}