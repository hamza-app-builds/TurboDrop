import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/vault_transfer_mode.dart';

void main() {
  var now = DateTime(2026, 12, 28, 12);
  VaultTransferModeController controller() =>
      VaultTransferModeController(clock: () => now);

  setUp(() => now = DateTime(2026, 12, 28, 12));

  VaultTransferModeController enabled() {
    final c = controller();
    expect(c.enable(vaultInitialized: true, pinSet: true), isTrue);
    return c;
  }

  test('mode cannot enable without an initialized PIN vault', () {
    final c = controller();
    expect(c.enable(vaultInitialized: false, pinSet: true), isFalse);
    expect(c.enable(vaultInitialized: true, pinSet: false), isFalse);
    expect(c.enabled, isFalse);
  });

  test('receive while locked encrypts into a fully hidden vault', () {
    final c = enabled();
    final d = c.route(direction: VaultTransferDirection.receive);
    expect(d.route, VaultRoute.encryptedVault);
    expect(d.fullyHidden, isTrue);
    expect(d.plaintextTempFileAllowed, isFalse);
    expect(d.mediaScanAllowed, isFalse);
    expect(d.requiresNomedia, isTrue);
    expect(c.unlocked, isFalse); // receiving never unlocks
    expect(c.notificationTextAr(), isNot(contains('.mp4')));
  });

  test('sending from the vault requires a fresh unlock', () {
    final c = enabled();
    final denied = c.route(
      direction: VaultTransferDirection.send,
      fromVault: true,
    );
    expect(denied.route, VaultRoute.denied);
    expect(
      c.unlock(method: VaultAuthMethod.biometric, verified: true),
      isTrue,
    );
    final allowed = c.route(
      direction: VaultTransferDirection.send,
      fromVault: true,
    );
    expect(allowed.route, VaultRoute.encryptedVault);
    expect(allowed.streamFromMemoryOnly, isTrue);
    expect(allowed.plaintextTempFileAllowed, isFalse);
    expect(allowed.fullyHidden, isTrue);
  });

  test('ordinary sends stay ordinary; vault source with mode off denied', () {
    final c = enabled();
    final normal = c.route(direction: VaultTransferDirection.send);
    expect(normal.route, VaultRoute.normalStorage);
    final off = controller();
    expect(
      off
          .route(direction: VaultTransferDirection.send, fromVault: true)
          .route,
      VaultRoute.denied,
    );
    expect(
      off.route(direction: VaultTransferDirection.receive).route,
      VaultRoute.normalStorage,
    );
  });

  test('auto-lock on inactivity, activity postpones only idle lock', () {
    final c = enabled();
    c.unlock(method: VaultAuthMethod.pin, verified: true);
    now = now.add(const Duration(minutes: 1, seconds: 50));
    c.recordActivity();
    now = now.add(const Duration(minutes: 1, seconds: 50));
    expect(c.unlocked, isTrue);
    now = now.add(const Duration(seconds: 11));
    expect(c.unlocked, isFalse);
  });

  test('hard session cap locks despite activity', () {
    final c = enabled();
    c.unlock(method: VaultAuthMethod.pinAndBiometric, verified: true);
    for (var i = 0; i < 14; i++) {
      now = now.add(const Duration(minutes: 1));
      c.recordActivity();
    }
    expect(c.unlocked, isTrue);
    now = now.add(const Duration(minutes: 1));
    expect(c.unlocked, isFalse);
  });

  test('backgrounding locks immediately', () {
    final c = enabled();
    c.unlock(method: VaultAuthMethod.biometric, verified: true);
    expect(c.unlocked, isTrue);
    c.onAppBackgrounded();
    expect(c.unlocked, isFalse);
    expect(
      c
          .route(direction: VaultTransferDirection.send, fromVault: true)
          .route,
      VaultRoute.denied,
    );
  });

  test('disabling requires unlock so receives cannot be rerouted', () {
    final c = enabled();
    expect(c.disable(), isFalse);
    expect(c.enabled, isTrue);
    c.unlock(method: VaultAuthMethod.pin, verified: true);
    expect(c.disable(), isTrue);
    expect(c.enabled, isFalse);
    expect(c.unlocked, isFalse);
  });

  test('repeated failed unlocks trigger a cooldown', () {
    final c = enabled();
    for (var i = 0; i < VaultTransferModeController.maxFailedUnlocks; i++) {
      expect(
        c.unlock(method: VaultAuthMethod.pin, verified: false),
        isFalse,
      );
    }
    // Even a verified unlock is refused during cooldown.
    expect(
      c.unlock(method: VaultAuthMethod.pin, verified: true),
      isFalse,
    );
    now = now.add(VaultTransferModeController.failedUnlockCooldown);
    expect(c.unlock(method: VaultAuthMethod.pin, verified: true), isTrue);
  });

  test('invalid lock timings are rejected', () {
    expect(
      () => VaultTransferModeController(autoLockAfter: Duration.zero),
      throwsArgumentError,
    );
    expect(
      () => VaultTransferModeController(
        autoLockAfter: const Duration(minutes: 5),
        maxUnlockedSession: const Duration(minutes: 2),
      ),
      throwsArgumentError,
    );
  });
}