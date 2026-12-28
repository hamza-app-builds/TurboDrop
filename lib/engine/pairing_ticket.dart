import 'dart:convert';
import 'dart:math';

/// Short-lived, one-use pairing tickets.
///
/// This in-memory authority is a protocol primitive, not a complete pairing
/// implementation. Call [consume] only after the peer's cryptographic
/// transcript has been authenticated. The server must still protect the
/// bootstrap endpoint with the transport security layer.
class PairingTicketAuthority {
  PairingTicketAuthority({
    DateTime Function()? clock,
    Duration lifetime = const Duration(seconds: 60),
    Random? random,
  }) : _clock = clock ?? DateTime.now,
       _lifetime = lifetime,
       _random = random ?? Random.secure() {
    if (lifetime <= Duration.zero || lifetime > const Duration(minutes: 2)) {
      throw ArgumentError.value(lifetime, 'lifetime', 'Must be 1..120 seconds.');
    }
  }

  final DateTime Function() _clock;
  final Duration _lifetime;
  final Random _random;
  final Map<String, _IssuedTicket> _issued = {};

  /// Issues a ticket bound to an already-authenticated peer identity.
  String issue({required String expectedPeerIdentity}) {
    _validateIdentity(expectedPeerIdentity);
    return _issue(expectedPeerIdentity);
  }

  /// Issues a one-use 60-second bootstrap ticket for QR exchange.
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

  /// Consumes a QR bootstrap ticket exactly once. It does not authenticate
  /// the remote identity and must only be used to exchange a short-lived
  /// bootstrap secret; never treat this as a trusted-peer decision.
  bool consumeBootstrap(String ticket) => _consume(ticket, null);

  bool _consume(String ticket, String? authenticatedPeerIdentity) {
    if (ticket.isEmpty || ticket.length > 128) return false;
    final issued = _issued[ticket];
    if (issued == null) return false;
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

  /// Invalidates all pending tickets, for example when a newer QR is issued.
  void clear() => _issued.clear();

  int get pendingCount {
    _purgeExpired();
    return _issued.length;
  }

  void _purgeExpired() {
    final now = _clock();
    _issued.removeWhere((_, value) => !now.isBefore(value.expiresAt));
  }

  static void _validateIdentity(String identity) {
    if (identity.trim().isEmpty || identity.length > 256) {
      throw ArgumentError.value(identity, 'identity');
    }
  }
}

class _IssuedTicket {
  const _IssuedTicket({
    required this.expectedPeerIdentity,
    required this.expiresAt,
  });

  final String? expectedPeerIdentity;
  final DateTime expiresAt;
}
