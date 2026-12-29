import 'dart:convert';
import 'dart:math';

/// Short-lived, one-use pairing tickets.
///
/// This in-memory authority is a protocol primitive, not a complete pairing
/// implementation. Call [consume] only after the peer's cryptographic
/// transcript has been authenticated. The server must still protect the
/// bootstrap endpoint with the transport security layer.
///
/// QR bootstrap tickets use a two-phase claim so a transient network
/// failure cannot kill a ticket before the handshake completes:
///
/// 1. [claimBootstrap] locks the ticket to one caller-chosen claim id and
///    starts a short claim grace window. The same claim id may redeem
///    again inside that window (idempotent retry after a lost response);
///    any other claim id is rejected immediately.
/// 2. [confirmBootstrap] with the same claim id finalizes consumption
///    once the caller has proven the handshake works. If confirmation
///    never arrives, the claim grace expires and the ticket is dead for
///    everyone — it is never returned to the unclaimed pool.
class PairingTicketAuthority {
  PairingTicketAuthority({
    DateTime Function()? clock,
    // 180s: the native hotspot join prompt alone may wait up to 45s for
    // the user, on top of scanning and DHCP settling. 60s expired during
    // that join on real devices. The displayed QR rotates well before
    // this deadline (see AppController ticket refresh), so a scanned QR
    // still has ample validity left.
    Duration lifetime = const Duration(seconds: 180),
    Duration claimGrace = const Duration(seconds: 120),
    Random? random,
  }) : _clock = clock ?? DateTime.now,
       _lifetime = lifetime,
       _claimGrace = claimGrace,
       _random = random ?? Random.secure() {
    if (lifetime <= Duration.zero || lifetime > const Duration(minutes: 5)) {
      throw ArgumentError.value(
        lifetime,
        'lifetime',
        'Must be 1..300 seconds.',
      );
    }
    if (claimGrace <= Duration.zero ||
        claimGrace > const Duration(minutes: 5)) {
      throw ArgumentError.value(
        claimGrace,
        'claimGrace',
        'Must be 1..300 seconds.',
      );
    }
  }

  final DateTime Function() _clock;
  final Duration _lifetime;
  final Duration _claimGrace;
  final Random _random;
  final Map<String, _IssuedTicket> _issued = {};

  /// Issues a ticket bound to an already-authenticated peer identity.
  String issue({required String expectedPeerIdentity}) {
    _validateIdentity(expectedPeerIdentity);
    return _issue(expectedPeerIdentity);
  }

  /// Issues a one-use bootstrap ticket for QR exchange.
  ///
  /// This is a short-lived bearer credential, not peer authentication. The
  /// caller must authenticate the peer separately before granting trust.
  String issueBootstrap() => _issue(null);

  String _issue(String? expectedPeerIdentity) {
    _purgeExpired();
    final bytes = List<int>.generate(32, (_) => _random.nextInt(256));
    final ticket = base64Url.encode(bytes).replaceAll('=', '');
    _issued[ticket] = _IssuedTicket(
      expectedPeerIdentity: expectedPeerIdentity,
      expiresAt: _clock().add(_lifetime),
    );
    return ticket;
  }

  /// Consumes a ticket once for an already-authenticated peer.
  bool consume({
    required String ticket,
    required String authenticatedPeerIdentity,
  }) {
    _validateIdentity(authenticatedPeerIdentity);
    return _consume(ticket, authenticatedPeerIdentity);
  }

  /// Consumes a QR bootstrap ticket exactly once, immediately and
  /// finally. It does not authenticate the remote identity and must only
  /// be used where the credential is delivered in the same response
  /// (the Safari portal cookie). Native QR pairing must use
  /// [claimBootstrap]/[confirmBootstrap] so a lost response does not
  /// strand the user with a dead ticket.
  bool consumeBootstrap(String ticket) => _consume(ticket, null);

  bool _consume(String ticket, String? authenticatedPeerIdentity) {
    if (ticket.isEmpty || ticket.length > 128) return false;
    final issued = _issued[ticket];
    if (issued == null) return false;
    if (issued.claimedBy != null) {
      // Already claimed by a native pairing attempt; a second channel
      // must not redeem the same ticket out from under it.
      return false;
    }
    if (!_clock().isBefore(issued.expiresAt)) {
      _issued.remove(ticket);
      return false;
    }
    if (issued.expectedPeerIdentity != authenticatedPeerIdentity) {
      return false;
    }
    _issued.remove(ticket);
    return true;
  }

  static final RegExp _claimIdPattern = RegExp(r'^[A-Za-z0-9_-]{16,128}$');

  /// Phase 1 of native QR redemption: claim [ticket] for [claimId].
  ///
  /// Returns true for the first claim of a live unclaimed ticket and for
  /// idempotent retries by the same [claimId] inside the claim grace
  /// window (for example when the redeem response was lost to a hotspot
  /// routing hiccup). A different claim id, an expired ticket, or an
  /// expired claim all return false, and an expired claim removes the
  /// ticket permanently.
  bool claimBootstrap(String ticket, String claimId) {
    if (ticket.isEmpty || ticket.length > 128) return false;
    if (!_claimIdPattern.hasMatch(claimId)) return false;
    final issued = _issued[ticket];
    if (issued == null || issued.expectedPeerIdentity != null) return false;
    final now = _clock();
    final claimedBy = issued.claimedBy;
    if (claimedBy != null) {
      if (!_isClaimLive(issued, now)) {
        _issued.remove(ticket);
        return false;
      }
      return claimedBy == claimId;
    }
    if (!now.isBefore(issued.expiresAt)) {
      _issued.remove(ticket);
      return false;
    }
    issued.claimedBy = claimId;
    issued.claimExpiresAt = now.add(_claimGrace);
    return true;
  }

  /// Phase 2 of native QR redemption: the claiming peer proved the
  /// handshake works, so consume the ticket finally. Only the original
  /// [claimId] inside its grace window can confirm.
  bool confirmBootstrap(String ticket, String claimId) {
    if (ticket.isEmpty || ticket.length > 128) return false;
    if (!_claimIdPattern.hasMatch(claimId)) return false;
    final issued = _issued[ticket];
    if (issued == null || issued.claimedBy != claimId) return false;
    if (!_isClaimLive(issued, _clock())) {
      _issued.remove(ticket);
      return false;
    }
    _issued.remove(ticket);
    return true;
  }

  bool _isClaimLive(_IssuedTicket issued, DateTime now) {
    final claimExpiresAt = issued.claimExpiresAt;
    return claimExpiresAt != null && now.isBefore(claimExpiresAt);
  }

  /// Invalidates all pending tickets, for example when a newer QR is issued.
  void clear() => _issued.clear();

  int get pendingCount {
    _purgeExpired();
    return _issued.length;
  }

  void _purgeExpired() {
    final now = _clock();
    _issued.removeWhere((_, value) {
      if (value.claimedBy != null) return !_isClaimLive(value, now);
      return !now.isBefore(value.expiresAt);
    });
  }

  static void _validateIdentity(String identity) {
    if (identity.trim().isEmpty || identity.length > 256) {
      throw ArgumentError.value(identity, 'identity');
    }
  }
}

class _IssuedTicket {
  _IssuedTicket({required this.expectedPeerIdentity, required this.expiresAt});

  final String? expectedPeerIdentity;
  final DateTime expiresAt;
  String? claimedBy;
  DateTime? claimExpiresAt;
}
