import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/guest_session.dart';

void main() {
  test('guest can use only the granted permission', () {
    final authority = GuestSessionAuthority();
    final grant = authority.issue(peerIdentity: 'guest-A');

    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
        byteCount: 1024,
      ),
      isTrue,
    );
    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.receiveFromHost,
      ),
      isFalse,
    );
  });

  test('only one guest session exists; a new grant revokes the old', () {
    final authority = GuestSessionAuthority();
    final first = authority.issue(peerIdentity: 'guest-A');
    final second = authority.issue(peerIdentity: 'guest-B');

    expect(
      authority.authorize(
        token: first.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
      ),
      isFalse,
    );
    expect(
      authority.authorize(
        token: second.token,
        authenticatedPeerIdentity: 'guest-B',
        permission: GuestPermission.sendToHost,
      ),
      isTrue,
    );
    expect(authority.status?.peerIdentity, 'guest-B');
  });

  test('session expires automatically and the guest is forgotten', () {
    var now = DateTime.utc(2026, 12, 28, 9);
    final authority = GuestSessionAuthority(
      clock: () => now,
      lifetime: const Duration(minutes: 10),
    );
    final grant = authority.issue(peerIdentity: 'guest-A');

    now = now.add(const Duration(minutes: 9, seconds: 59));
    expect(authority.hasActiveSession, isTrue);

    now = now.add(const Duration(seconds: 1));
    expect(authority.hasActiveSession, isFalse);
    expect(authority.status, isNull);
    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
      ),
      isFalse,
    );
  });

  test('wrong token or peer is rejected without consuming quota', () {
    final authority = GuestSessionAuthority();
    final grant = authority.issue(
      peerIdentity: 'guest-A',
      maxFiles: 1,
      maxBytes: 100,
    );

    expect(
      authority.authorize(
        token: 'wrong-token',
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
        byteCount: 100,
      ),
      isFalse,
    );
    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-B',
        permission: GuestPermission.sendToHost,
        byteCount: 100,
      ),
      isFalse,
    );
    expect(authority.status?.remainingFiles, 1);
    expect(authority.status?.remainingBytes, 100);
  });

  test('file and byte quotas are hard caps', () {
    final authority = GuestSessionAuthority();
    final grant = authority.issue(
      peerIdentity: 'guest-A',
      maxFiles: 2,
      maxBytes: 1000,
    );

    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
        byteCount: 1001,
      ),
      isFalse,
    );
    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
        fileCount: 2,
        byteCount: 1000,
      ),
      isTrue,
    );
    expect(authority.status?.remainingFiles, 0);
    expect(authority.status?.remainingBytes, 0);
    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
      ),
      isFalse,
    );
  });

  test('ending the session revokes access immediately', () {
    final authority = GuestSessionAuthority();
    final grant = authority.issue(peerIdentity: 'guest-A');
    authority.endSession();

    expect(authority.hasActiveSession, isFalse);
    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
      ),
      isFalse,
    );
  });

  test('receive-only guest cannot send', () {
    final authority = GuestSessionAuthority();
    final grant = authority.issue(
      peerIdentity: 'guest-A',
      permissions: const {GuestPermission.receiveFromHost},
    );

    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.receiveFromHost,
      ),
      isTrue,
    );
    expect(
      authority.authorize(
        token: grant.token,
        authenticatedPeerIdentity: 'guest-A',
        permission: GuestPermission.sendToHost,
      ),
      isFalse,
    );
  });

  test('invalid lifetime, identity, permissions and quotas are rejected', () {
    expect(
      () => GuestSessionAuthority(lifetime: Duration.zero),
      throwsArgumentError,
    );
    expect(
      () => GuestSessionAuthority(lifetime: const Duration(minutes: 31)),
      throwsArgumentError,
    );
    final authority = GuestSessionAuthority();
    expect(() => authority.issue(peerIdentity: ''), throwsArgumentError);
    expect(
      () => authority.issue(peerIdentity: 'guest-A', permissions: const {}),
      throwsArgumentError,
    );
    expect(
      () => authority.issue(peerIdentity: 'guest-A', maxFiles: 0),
      throwsArgumentError,
    );
    expect(
      () => authority.issue(
        peerIdentity: 'guest-A',
        maxBytes: GuestSessionAuthority.maxGuestBytes + 1,
      ),
      throwsArgumentError,
    );
  });
}