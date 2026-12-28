import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/pairing_ticket.dart';

void main() {
  test('ticket is bound to the authenticated peer and consumed once', () {
    final authority = PairingTicketAuthority();
    final ticket = authority.issue(expectedPeerIdentity: 'peer-ed25519-A');

    expect(
      authority.consume(
        ticket: ticket,
        authenticatedPeerIdentity: 'peer-ed25519-B',
      ),
      isFalse,
    );
    expect(authority.pendingCount, 1);
    expect(
      authority.consume(
        ticket: ticket,
        authenticatedPeerIdentity: 'peer-ed25519-A',
      ),
      isTrue,
    );
    expect(
      authority.consume(
        ticket: ticket,
        authenticatedPeerIdentity: 'peer-ed25519-A',
      ),
      isFalse,
    );
    expect(authority.pendingCount, 0);
  });

  test('QR bootstrap ticket is one-use, 60 seconds, and not peer identity authentication', () {
    var now = DateTime.utc(2026, 12, 28, 9);
    final authority = PairingTicketAuthority(clock: () => now);
    final ticket = authority.issueBootstrap();

    expect(authority.pendingCount, 1);
    expect(authority.consume(ticket: ticket, authenticatedPeerIdentity: 'peer-A'), isFalse);
    expect(authority.pendingCount, 1);
    expect(authority.consumeBootstrap(ticket), isTrue);
    expect(authority.consumeBootstrap(ticket), isFalse);

    final expiring = authority.issueBootstrap();
    now = now.add(const Duration(seconds: 60));
    expect(authority.consumeBootstrap(expiring), isFalse);
  });

  test('issuing a replacement QR can invalidate previous pending tickets', () {
    final authority = PairingTicketAuthority();
    final stale = authority.issueBootstrap();
    authority.clear();
    final current = authority.issueBootstrap();

    expect(authority.consumeBootstrap(stale), isFalse);
    expect(authority.consumeBootstrap(current), isTrue);
  });

  test('ticket expires at its 60-second deadline', () {
    var now = DateTime.utc(2026, 12, 28, 9);
    final authority = PairingTicketAuthority(clock: () => now);
    final ticket = authority.issue(expectedPeerIdentity: 'peer-A');

    now = now.add(const Duration(seconds: 59));
    expect(
      authority.consume(ticket: ticket, authenticatedPeerIdentity: 'peer-A'),
      isTrue,
    );
  });

  test('expired ticket cannot be replayed', () {
    var now = DateTime.utc(2026, 12, 28, 9);
    final authority = PairingTicketAuthority(clock: () => now);
    final ticket = authority.issue(expectedPeerIdentity: 'peer-A');

    now = now.add(const Duration(seconds: 60));
    expect(
      authority.consume(ticket: ticket, authenticatedPeerIdentity: 'peer-A'),
      isFalse,
    );
    expect(authority.pendingCount, 0);
  });

  test('tickets are unique and malformed input is rejected', () {
    final authority = PairingTicketAuthority();
    final first = authority.issue(expectedPeerIdentity: 'peer-A');
    final second = authority.issue(expectedPeerIdentity: 'peer-A');

    expect(first, isNot(second));
    expect(
      authority.consume(ticket: '', authenticatedPeerIdentity: 'peer-A'),
      isFalse,
    );
  });

  test('invalid ticket lifetime and peer identity are rejected', () {
    expect(
      () => PairingTicketAuthority(lifetime: Duration.zero),
      throwsArgumentError,
    );
    final authority = PairingTicketAuthority();
    expect(
      () => authority.issue(expectedPeerIdentity: ''),
      throwsArgumentError,
    );
  });
}
