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

  test('QR bootstrap ticket is one-use, 180 seconds, and not peer identity authentication', () {
    var now = DateTime.utc(2026, 12, 28, 9);
    final authority = PairingTicketAuthority(clock: () => now);
    final ticket = authority.issueBootstrap();

    expect(authority.pendingCount, 1);
    expect(authority.consume(ticket: ticket, authenticatedPeerIdentity: 'peer-A'), isFalse);
    expect(authority.pendingCount, 1);
    expect(authority.consumeBootstrap(ticket), isTrue);
    expect(authority.consumeBootstrap(ticket), isFalse);

    final expiring = authority.issueBootstrap();
    now = now.add(const Duration(seconds: 179));
    expect(authority.pendingCount, 1);
    now = now.add(const Duration(seconds: 1));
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

  test('ticket is still valid just before its 180-second deadline', () {
    var now = DateTime.utc(2026, 12, 28, 9);
    final authority = PairingTicketAuthority(clock: () => now);
    final ticket = authority.issue(expectedPeerIdentity: 'peer-A');

    now = now.add(const Duration(seconds: 179));
    expect(
      authority.consume(ticket: ticket, authenticatedPeerIdentity: 'peer-A'),
      isTrue,
    );
  });

  test('expired ticket cannot be replayed', () {
    var now = DateTime.utc(2026, 12, 28, 9);
    final authority = PairingTicketAuthority(clock: () => now);
    final ticket = authority.issue(expectedPeerIdentity: 'peer-A');

    now = now.add(const Duration(seconds: 180));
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
    expect(
      () => PairingTicketAuthority(lifetime: const Duration(minutes: 6)),
      throwsArgumentError,
    );
    final authority = PairingTicketAuthority();
    expect(
      () => authority.issue(expectedPeerIdentity: ''),
      throwsArgumentError,
    );
  });

  group('two-phase claim (transient failure must not kill the ticket)', () {
    test('same claim retries idempotently, other claim is rejected', () {
      final authority = PairingTicketAuthority();
      final ticket = authority.issueBootstrap();
      const claim = 'claim-0123456789abcdef';
      const other = 'claim-fedcba9876543210';

      expect(authority.claimBootstrap(ticket, claim), isTrue);
      // Lost redeem response / hotspot hiccup: retry with same claim.
      expect(authority.claimBootstrap(ticket, claim), isTrue);
      // A second device scanning the same QR cannot take the ticket.
      expect(authority.claimBootstrap(ticket, other), isFalse);
      // Nor can the portal one-shot path redeem a claimed ticket.
      expect(authority.consumeBootstrap(ticket), isFalse);
      expect(authority.pendingCount, 1);
    });

    test('confirm after handshake consumes finally; replay is rejected', () {
      final authority = PairingTicketAuthority();
      final ticket = authority.issueBootstrap();
      const claim = 'claim-0123456789abcdef';

      expect(authority.confirmBootstrap(ticket, claim), isFalse);
      expect(authority.claimBootstrap(ticket, claim), isTrue);
      expect(
        authority.confirmBootstrap(ticket, 'claim-fedcba9876543210'),
        isFalse,
      );
      expect(authority.confirmBootstrap(ticket, claim), isTrue);
      expect(authority.claimBootstrap(ticket, claim), isFalse);
      expect(authority.consumeBootstrap(ticket), isFalse);
      expect(authority.pendingCount, 0);
    });

    test('unconfirmed claim expires and never returns to the pool', () {
      var now = DateTime.utc(2026, 12, 29, 15);
      final authority = PairingTicketAuthority(clock: () => now);
      final ticket = authority.issueBootstrap();
      const claim = 'claim-0123456789abcdef';

      now = now.add(const Duration(seconds: 170));
      expect(authority.claimBootstrap(ticket, claim), isTrue);
      // Claim grace (120s) outlives the ticket deadline for retries.
      now = now.add(const Duration(seconds: 119));
      expect(authority.claimBootstrap(ticket, claim), isTrue);
      now = now.add(const Duration(seconds: 1));
      expect(authority.claimBootstrap(ticket, claim), isFalse);
      expect(
        authority.claimBootstrap(ticket, 'claim-fedcba9876543210'),
        isFalse,
      );
      expect(authority.pendingCount, 0);
    });

    test('expired unclaimed ticket cannot be claimed; bad claim rejected', () {
      var now = DateTime.utc(2026, 12, 29, 15);
      final authority = PairingTicketAuthority(clock: () => now);
      final ticket = authority.issueBootstrap();

      expect(authority.claimBootstrap(ticket, 'short'), isFalse);
      expect(authority.pendingCount, 1);
      now = now.add(const Duration(seconds: 180));
      expect(
        authority.claimBootstrap(ticket, 'claim-0123456789abcdef'),
        isFalse,
      );
      expect(authority.pendingCount, 0);
    });
  });
}
