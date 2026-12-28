import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

/// Point 19: hardware-backed vault keys, biometric unlock, duress profile,
/// persistent attempt lockout, and PIN change with full re-encryption.
///
/// This is the cryptographic protocol unit. It does not pretend that Dart
/// code is a secure enclave: Android Keystore / iOS Keychain access must be
/// supplied through [HardwareVaultKeyPort], and enrollment is refused unless
/// that port reports a genuinely hardware-backed key. The platform layer
/// must also persist [VaultAttemptState] and [VaultKeyEnvelope] atomically,
/// and must persist a rotation bundle as a new generation before swapping
/// the active-generation pointer. Until that native wiring is device-tested,
/// point 19 is partial, however complete this protocol is.
enum VaultProfileKind { main, duress }

enum VaultUnlockMethod { pin, biometric }

enum VaultUnlockFailure { invalidCredentials, lockedOut, unavailable }

class HardwareVaultCapabilities {
  const HardwareVaultCapabilities({
    required this.hardwareBacked,
    required this.biometricBoundKey,
    required this.invalidatesOnBiometricEnrollmentChange,
    required this.attestationLevel,
  });

  final bool hardwareBacked;
  final bool biometricBoundKey;
  final bool invalidatesOnBiometricEnrollmentChange;

  /// Platform-reported level, for example `strongBox`, `tee`,
  /// `secureEnclave`, or `software`. Software is rejected by this unit.
  final String attestationLevel;

  bool get acceptableForVault =>
      hardwareBacked && attestationLevel.toLowerCase() != 'software';
}

/// Proof returned by the native biometric prompt for one fresh challenge.
///
/// A bare `true` from a prompt is not enough: the proof is bound to the
/// challenge the caller issued, expires quickly, and carries the biometric
/// enrollment epoch so adding a new fingerprint invalidates old wraps.
class BiometricProof {
  const BiometricProof({
    required this.challengeId,
    required this.authenticatedAt,
    required this.enrollmentEpoch,
    required this.authenticated,
  });

  final String challengeId;
  final DateTime authenticatedAt;
  final int enrollmentEpoch;
  final bool authenticated;
}

/// Native keystore boundary. Implementations must keep private key material
/// inside Android Keystore / iOS Keychain and must never return it to Dart.
///
/// [sealForDevice] binds a payload to this device. [sealForBiometric] must
/// use a key whose use requires biometric authentication and which is
/// invalidated when biometric enrollment changes.
abstract interface class HardwareVaultKeyPort {
  Future<HardwareVaultCapabilities> capabilities();

  Future<Uint8List> sealForDevice({
    required String slotId,
    required List<int> plaintext,
    required List<int> aad,
  });

  Future<Uint8List> openForDevice({
    required String slotId,
    required List<int> sealed,
    required List<int> aad,
  });

  Future<Uint8List> sealForBiometric({
    required String slotId,
    required List<int> plaintext,
    required List<int> aad,
    required int enrollmentEpoch,
  });

  Future<Uint8List> openForBiometric({
    required String slotId,
    required List<int> sealed,
    required List<int> aad,
    required BiometricProof proof,
  });
}

/// Persistent failed-attempt state. The caller must store this beside the
/// envelope (not in volatile memory) so restarting the app cannot reset it.
class VaultAttemptState {
  const VaultAttemptState({
    this.consecutiveFailures = 0,
    this.totalFailures = 0,
    this.lockedUntil,
  });

  final int consecutiveFailures;
  final int totalFailures;
  final DateTime? lockedUntil;

  bool isLockedAt(DateTime now) =>
      lockedUntil != null && now.isBefore(lockedUntil!);

  Duration retryAfter(DateTime now) =>
      isLockedAt(now) ? lockedUntil!.difference(now) : Duration.zero;

  VaultAttemptState recordFailure(DateTime now) {
    final failures = consecutiveFailures + 1;
    DateTime? until;
    if (failures >= HardwareVaultProtocol.failuresBeforeLockout) {
      final exponent = min(
        failures - HardwareVaultProtocol.failuresBeforeLockout,
        6,
      );
      final seconds = min(60 << exponent, 3600);
      until = now.add(Duration(seconds: seconds));
    }
    return VaultAttemptState(
      consecutiveFailures: failures,
      totalFailures: totalFailures + 1,
      lockedUntil: until,
    );
  }

  VaultAttemptState recordSuccess() =>
      VaultAttemptState(totalFailures: totalFailures);

  Map<String, Object?> toJson() => {
    'consecutiveFailures': consecutiveFailures,
    'totalFailures': totalFailures,
    'lockedUntil': lockedUntil?.toUtc().toIso8601String(),
  };

  factory VaultAttemptState.fromJson(Map<String, Object?> json) {
    final consecutive = json['consecutiveFailures'];
    final total = json['totalFailures'];
    final locked = json['lockedUntil'];
    if (consecutive is! int ||
        total is! int ||
        consecutive < 0 ||
        total < consecutive ||
        (locked != null && locked is! String)) {
      throw const FormatException('Invalid vault attempt state.');
    }
    return VaultAttemptState(
      consecutiveFailures: consecutive,
      totalFailures: total,
      lockedUntil: locked == null ? null : DateTime.parse(locked as String),
    );
  }
}

class VaultWrappedBytes {
  const VaultWrappedBytes({
    required this.nonce,
    required this.cipherText,
    required this.mac,
  });

  final Uint8List nonce;
  final Uint8List cipherText;
  final Uint8List mac;

  Map<String, Object?> toJson() => {
    'nonce': base64Encode(nonce),
    'cipherText': base64Encode(cipherText),
    'mac': base64Encode(mac),
  };

  factory VaultWrappedBytes.fromJson(Object? value) {
    if (value is! Map) {
      throw const FormatException('Invalid wrapped vault key.');
    }
    final json = value.cast<String, Object?>();
    Uint8List field(String name, int? length) {
      final raw = json[name];
      if (raw is! String) {
        throw const FormatException('Invalid wrapped vault key.');
      }
      final bytes = base64Decode(raw);
      if (length != null && bytes.length != length) {
        throw const FormatException('Invalid wrapped vault key length.');
      }
      return Uint8List.fromList(bytes);
    }

    return VaultWrappedBytes(
      nonce: field('nonce', 12),
      cipherText: field('cipherText', null),
      mac: field('mac', 16),
    );
  }
}

/// One indistinguishable key slot. Nothing in the stored form says whether
/// it is the main or duress profile; that fact lives inside the sealed
/// payload and is revealed only after a successful unlock.
class VaultKeySlot {
  const VaultKeySlot({
    required this.slotId,
    required this.generation,
    required this.salt,
    required this.kdfIterations,
    required this.pinWrappedPayload,
    this.biometricSealedPayload,
    this.biometricEnrollmentEpoch,
  });

  final String slotId;

  /// Per-profile key generation. Rotating one profile must not invalidate
  /// the other profile's blobs, so this is not the envelope generation.
  final int generation;
  final Uint8List salt;
  final int kdfIterations;
  final VaultWrappedBytes pinWrappedPayload;
  final Uint8List? biometricSealedPayload;
  final int? biometricEnrollmentEpoch;

  bool get hasBiometric => biometricSealedPayload != null;

  VaultKeySlot withoutBiometric() => VaultKeySlot(
    slotId: slotId,
    generation: generation,
    salt: salt,
    kdfIterations: kdfIterations,
    pinWrappedPayload: pinWrappedPayload,
  );

  Map<String, Object?> toJson() => {
    'slotId': slotId,
    'generation': generation,
    'salt': base64Encode(salt),
    'kdfIterations': kdfIterations,
    'pinWrappedPayload': pinWrappedPayload.toJson(),
    'biometricSealedPayload': biometricSealedPayload == null
        ? null
        : base64Encode(biometricSealedPayload!),
    'biometricEnrollmentEpoch': biometricEnrollmentEpoch,
  };

  factory VaultKeySlot.fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid vault slot.');
    final json = value.cast<String, Object?>();
    final slotId = json['slotId'];
    final generation = json['generation'];
    final saltRaw = json['salt'];
    final iterations = json['kdfIterations'];
    final biometricRaw = json['biometricSealedPayload'];
    final epoch = json['biometricEnrollmentEpoch'];
    if (slotId is! String ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(slotId) ||
        generation is! int ||
        generation < 1 ||
        saltRaw is! String ||
        iterations is! int ||
        iterations < 1000 ||
        (biometricRaw != null && biometricRaw is! String) ||
        (epoch != null && epoch is! int) ||
        ((biometricRaw == null) != (epoch == null))) {
      throw const FormatException('Invalid vault slot.');
    }
    final salt = base64Decode(saltRaw);
    if (salt.length != 16) {
      throw const FormatException('Invalid vault slot salt.');
    }
    return VaultKeySlot(
      slotId: slotId,
      generation: generation,
      salt: Uint8List.fromList(salt),
      kdfIterations: iterations,
      pinWrappedPayload: VaultWrappedBytes.fromJson(json['pinWrappedPayload']),
      biometricSealedPayload: biometricRaw == null
          ? null
          : Uint8List.fromList(base64Decode(biometricRaw as String)),
      biometricEnrollmentEpoch: epoch as int?,
    );
  }
}

/// Stored key envelope: exactly two indistinguishable slots (main + duress).
class VaultKeyEnvelope {
  const VaultKeyEnvelope({
    required this.vaultId,
    required this.generation,
    required this.createdAt,
    required this.slots,
  });

  static const int wireVersion = 1;

  final String vaultId;
  final int generation;
  final DateTime createdAt;
  final List<VaultKeySlot> slots;

  Map<String, Object?> toJson() => {
    'version': wireVersion,
    'vaultId': vaultId,
    'generation': generation,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'slots': [for (final slot in slots) slot.toJson()],
  };

  factory VaultKeyEnvelope.fromJson(Map<String, Object?> json) {
    final vaultId = json['vaultId'];
    final generation = json['generation'];
    final createdAt = json['createdAt'];
    final slotsRaw = json['slots'];
    if (json['version'] != wireVersion ||
        vaultId is! String ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(vaultId) ||
        generation is! int ||
        generation < 1 ||
        createdAt is! String ||
        slotsRaw is! List ||
        slotsRaw.length != 2) {
      throw const FormatException('Invalid vault key envelope.');
    }
    final slots = [for (final slot in slotsRaw) VaultKeySlot.fromJson(slot)];
    if (slots[0].slotId == slots[1].slotId) {
      throw const FormatException('Duplicate vault slot.');
    }
    if (slots.where((slot) => slot.hasBiometric).length > 1) {
      throw const FormatException('Ambiguous biometric vault slot.');
    }
    return VaultKeyEnvelope(
      vaultId: vaultId,
      generation: generation,
      createdAt: DateTime.parse(createdAt),
      slots: List<VaultKeySlot>.unmodifiable(slots),
    );
  }
}

/// An unlocked profile. A duress session has the same outward shape as a
/// main session but cannot manage security settings or reach main content:
/// it holds a different data-encryption key, so main blobs simply do not
/// authenticate under it.
class VaultSession {
  VaultSession._({
    required this.kind,
    required this.slotId,
    required this.vaultId,
    required this.generation,
    required this.method,
    required Uint8List dataKey,
  }) : _dataKey = dataKey;

  final VaultProfileKind kind;
  final String slotId;
  final String vaultId;
  final int generation;
  final VaultUnlockMethod method;
  final Uint8List _dataKey;
  bool _closed = false;

  bool get closed => _closed;
  bool get canManageSecurity => kind == VaultProfileKind.main && !_closed;

  void _ensureOpen() {
    if (_closed) throw StateError('Vault session is closed.');
  }

  SecretKey get _secretKey {
    _ensureOpen();
    return SecretKey(_dataKey);
  }

  /// Best-effort zeroization of the in-memory key copy.
  void close() {
    _dataKey.fillRange(0, _dataKey.length, 0);
    _closed = true;
  }
}

class VaultUnlockOutcome {
  const VaultUnlockOutcome({
    required this.attemptState,
    this.session,
    this.failure,
    this.retryAfter = Duration.zero,
  });

  final VaultSession? session;
  final VaultUnlockFailure? failure;
  final VaultAttemptState attemptState;
  final Duration retryAfter;

  bool get unlocked => session != null;
}

/// All-or-nothing result of a PIN change: a new envelope generation plus
/// every blob re-encrypted under a fresh data key and verified. The caller
/// persists this as a new generation and only then swaps the pointer; the
/// old generation stays intact if anything fails before the swap.
class VaultRotationBundle {
  const VaultRotationBundle({
    required this.envelope,
    required this.blobs,
    required this.rotatedKind,
    required this.verifiedBlobCount,
    required this.verifiedPlaintextBytes,
  });

  final VaultKeyEnvelope envelope;
  final Map<String, Uint8List> blobs;
  final VaultProfileKind rotatedKind;
  final int verifiedBlobCount;
  final int verifiedPlaintextBytes;
}

class HardwareVaultProtocol {
  HardwareVaultProtocol({
    DateTime Function()? clock,
    Random? random,
    int pinKdfIterations = productionPinKdfIterations,
  }) : _clock = clock ?? DateTime.now,
       _random = random ?? Random.secure(),
       _pinKdfIterations = pinKdfIterations,
       _allowWeakKdf = false {
    if (pinKdfIterations < productionPinKdfIterations) {
      throw ArgumentError.value(pinKdfIterations, 'pinKdfIterations');
    }
  }

  /// Test-only fast KDF. Production code must use the default constructor.
  HardwareVaultProtocol.forTest({
    DateTime Function()? clock,
    Random? random,
    int pinKdfIterations = 1000,
  }) : _clock = clock ?? DateTime.now,
       _random = random ?? Random.secure(),
       _pinKdfIterations = pinKdfIterations,
       _allowWeakKdf = true;

  static const int productionPinKdfIterations = 100000;
  static const int failuresBeforeLockout = 5;
  static const int minPinLength = 6;
  static const int maxPinLength = 12;
  static const int maxRotationBlobs = 10000;
  static const int maxRotationBytes = 512 * 1024 * 1024;
  static const Duration biometricProofLifetime = Duration(seconds: 30);

  static final AesGcm _aead = AesGcm.with256bits();
  static final Sha256 _sha256 = Sha256();
  static const List<int> _blobMagic = [0x54, 0x44, 0x56, 0x4b, 0x31]; // TDVK1
  static const int _blobChunkSize = 256 * 1024;

  final DateTime Function() _clock;
  final Random _random;
  final int _pinKdfIterations;
  final bool _allowWeakKdf;

  /// Creates main + duress profiles with independent random data keys.
  ///
  /// [biometricTarget] chooses which profile a fingerprint opens. Choosing
  /// [VaultProfileKind.duress] means a coerced fingerprint reveals only the
  /// duress profile and the main profile stays PIN-only.
  Future<VaultKeyEnvelope> create({
    required String mainPin,
    required String duressPin,
    required HardwareVaultKeyPort hardware,
    VaultProfileKind? biometricTarget,
    int? biometricEnrollmentEpoch,
  }) async {
    _validatePin(mainPin, 'mainPin');
    _validatePin(duressPin, 'duressPin');
    if (mainPin == duressPin) {
      throw ArgumentError('Main and duress PINs must differ.');
    }
    await _requireHardware(hardware, biometric: biometricTarget != null);
    if (biometricTarget != null && biometricEnrollmentEpoch == null) {
      throw ArgumentError('Biometric enrollment epoch is required.');
    }

    final vaultId = _hex(_randomBytes(16));
    final slots = <VaultKeySlot>[];
    for (final entry in [
      (VaultProfileKind.main, mainPin),
      (VaultProfileKind.duress, duressPin),
    ]) {
      slots.add(
        await _buildSlot(
          vaultId: vaultId,
          generation: 1,
          kind: entry.$1,
          pin: entry.$2,
          dataKey: _randomBytes(32),
          hardware: hardware,
          biometricEpoch: biometricTarget == entry.$1
              ? biometricEnrollmentEpoch
              : null,
        ),
      );
    }
    slots.shuffle(_random);
    return VaultKeyEnvelope(
      vaultId: vaultId,
      generation: 1,
      createdAt: _clock().toUtc(),
      slots: List<VaultKeySlot>.unmodifiable(slots),
    );
  }

  /// Tries the PIN against both slots (always both, to avoid revealing
  /// which profile matched by timing) and applies persistent lockout.
  Future<VaultUnlockOutcome> unlockWithPin({
    required VaultKeyEnvelope envelope,
    required String pin,
    required VaultAttemptState attemptState,
    required HardwareVaultKeyPort hardware,
  }) async {
    final now = _clock();
    if (attemptState.isLockedAt(now)) {
      return VaultUnlockOutcome(
        attemptState: attemptState,
        failure: VaultUnlockFailure.lockedOut,
        retryAfter: attemptState.retryAfter(now),
      );
    }
    if (!_isPinShape(pin)) {
      return _failed(attemptState, now);
    }
    try {
      await _requireHardware(hardware, biometric: false);
    } on StateError {
      return VaultUnlockOutcome(
        attemptState: attemptState,
        failure: VaultUnlockFailure.unavailable,
      );
    }

    VaultSession? matched;
    for (final slot in envelope.slots) {
      final session = await _tryPinSlot(envelope, slot, pin, hardware);
      if (session != null) {
        matched?.close();
        matched = session;
      }
    }
    if (matched == null) return _failed(attemptState, now);
    return VaultUnlockOutcome(
      session: matched,
      attemptState: attemptState.recordSuccess(),
    );
  }

  /// Opens the single biometric-enrolled profile, if any. A stale proof, a
  /// proof for another challenge, or a changed enrollment epoch all fail
  /// closed and count toward lockout.
  Future<VaultUnlockOutcome> unlockWithBiometric({
    required VaultKeyEnvelope envelope,
    required String expectedChallengeId,
    required BiometricProof proof,
    required VaultAttemptState attemptState,
    required HardwareVaultKeyPort hardware,
  }) async {
    final now = _clock();
    if (attemptState.isLockedAt(now)) {
      return VaultUnlockOutcome(
        attemptState: attemptState,
        failure: VaultUnlockFailure.lockedOut,
        retryAfter: attemptState.retryAfter(now),
      );
    }
    final slot = envelope.slots.where((s) => s.hasBiometric).firstOrNull;
    if (slot == null) {
      return VaultUnlockOutcome(
        attemptState: attemptState,
        failure: VaultUnlockFailure.unavailable,
      );
    }
    final proofAge = now.difference(proof.authenticatedAt);
    if (!proof.authenticated ||
        proof.challengeId != expectedChallengeId ||
        proof.enrollmentEpoch != slot.biometricEnrollmentEpoch ||
        proofAge.isNegative ||
        proofAge > biometricProofLifetime) {
      return _failed(attemptState, now);
    }
    try {
      await _requireHardware(hardware, biometric: true);
      final payloadBytes = await hardware.openForBiometric(
        slotId: slot.slotId,
        sealed: slot.biometricSealedPayload!,
        aad: _slotAad(envelope, slot),
        proof: proof,
      );
      final session = _sessionFromPayload(
        envelope: envelope,
        slot: slot,
        payloadBytes: payloadBytes,
        method: VaultUnlockMethod.biometric,
      );
      if (session == null) return _failed(attemptState, now);
      return VaultUnlockOutcome(
        session: session,
        attemptState: attemptState.recordSuccess(),
      );
    } on StateError {
      return VaultUnlockOutcome(
        attemptState: attemptState,
        failure: VaultUnlockFailure.unavailable,
      );
    } catch (_) {
      return _failed(attemptState, now);
    }
  }

  /// Removes biometric unlock. Main-profile authority only; a duress
  /// session cannot alter security settings.
  VaultKeyEnvelope disableBiometric({
    required VaultKeyEnvelope envelope,
    required VaultSession session,
  }) {
    _requireMainSession(envelope, session);
    return VaultKeyEnvelope(
      vaultId: envelope.vaultId,
      generation: envelope.generation,
      createdAt: envelope.createdAt,
      slots: List<VaultKeySlot>.unmodifiable([
        for (final slot in envelope.slots) slot.withoutBiometric(),
      ]),
    );
  }

  /// Encrypts one vault blob (index or file) under the session data key.
  /// Chunked AEAD with the blob id, generation, and chunk index in the AAD,
  /// so chunks cannot be reordered, truncated, or moved between profiles.
  Future<Uint8List> encryptBlob({
    required VaultSession session,
    required String blobId,
    required List<int> plaintext,
  }) async {
    session._ensureOpen();
    _validateBlobId(blobId);
    final baseNonce = _randomBytes(8);
    final out = BytesBuilder(copy: false)
      ..add(_blobMagic)
      ..add(_u32(session.generation))
      ..add(baseNonce)
      ..add(_u64(plaintext.length));
    final chunkCount = max(
      1,
      (plaintext.length + _blobChunkSize - 1) ~/ _blobChunkSize,
    );
    for (var index = 0; index < chunkCount; index++) {
      final start = index * _blobChunkSize;
      final end = min(start + _blobChunkSize, plaintext.length);
      final slice = plaintext.sublist(start, end);
      final box = await _aead.encrypt(
        slice,
        secretKey: session._secretKey,
        nonce: _chunkNonce(baseNonce, index),
        aad: _blobAad(session, blobId, index, index == chunkCount - 1),
      );
      out
        ..add(box.cipherText)
        ..add(box.mac.bytes);
    }
    return out.takeBytes();
  }

  Future<Uint8List> decryptBlob({
    required VaultSession session,
    required String blobId,
    required List<int> container,
  }) async {
    session._ensureOpen();
    _validateBlobId(blobId);
    const headerLength = 5 + 4 + 8 + 8;
    if (container.length < headerLength + 16) {
      throw const FormatException('Truncated vault blob.');
    }
    for (var i = 0; i < _blobMagic.length; i++) {
      if (container[i] != _blobMagic[i]) {
        throw const FormatException('Invalid vault blob magic.');
      }
    }
    final generation = _readU32(container, 5);
    if (generation != session.generation) {
      throw const FormatException('Vault blob generation mismatch.');
    }
    final baseNonce = Uint8List.fromList(container.sublist(9, 17));
    final plainLength = _readU64(container, 17);
    if (plainLength > maxRotationBytes) {
      throw const FormatException('Vault blob too large.');
    }
    final chunkCount = max(
      1,
      (plainLength + _blobChunkSize - 1) ~/ _blobChunkSize,
    );
    final expectedLength =
        headerLength + plainLength + chunkCount * 16;
    if (container.length != expectedLength) {
      throw const FormatException('Vault blob length mismatch.');
    }
    final out = BytesBuilder(copy: false);
    var offset = headerLength;
    var remaining = plainLength;
    for (var index = 0; index < chunkCount; index++) {
      final plainChunk = min(_blobChunkSize, remaining);
      final cipherText = container.sublist(offset, offset + plainChunk);
      final mac = container.sublist(
        offset + plainChunk,
        offset + plainChunk + 16,
      );
      final plain = await _aead.decrypt(
        SecretBox(
          cipherText,
          nonce: _chunkNonce(baseNonce, index),
          mac: Mac(mac),
        ),
        secretKey: session._secretKey,
        aad: _blobAad(session, blobId, index, index == chunkCount - 1),
      );
      out.add(plain);
      offset += plainChunk + 16;
      remaining -= plainChunk;
    }
    return out.takeBytes();
  }

  /// Changes the main PIN and re-encrypts every supplied blob (index
  /// included) under a fresh data key. The old PIN cannot open the new
  /// generation, and nothing is returned unless every blob verifies.
  Future<VaultRotationBundle> changeMainPinAndReencrypt({
    required VaultKeyEnvelope envelope,
    required VaultSession session,
    required String currentPin,
    required String newPin,
    required Map<String, Uint8List> blobs,
    required HardwareVaultKeyPort hardware,
  }) => _rotate(
    envelope: envelope,
    session: session,
    kind: VaultProfileKind.main,
    currentPin: currentPin,
    newPin: newPin,
    blobs: blobs,
    hardware: hardware,
  );

  /// Changes the duress PIN under main-profile authority. A duress session
  /// itself can never rotate keys or alter security settings.
  Future<VaultRotationBundle> changeDuressPinAndReencrypt({
    required VaultKeyEnvelope envelope,
    required VaultSession session,
    required String currentDuressPin,
    required String newDuressPin,
    required Map<String, Uint8List> blobs,
    required HardwareVaultKeyPort hardware,
  }) => _rotate(
    envelope: envelope,
    session: session,
    kind: VaultProfileKind.duress,
    currentPin: currentDuressPin,
    newPin: newDuressPin,
    blobs: blobs,
    hardware: hardware,
  );

  Future<VaultRotationBundle> _rotate({
    required VaultKeyEnvelope envelope,
    required VaultSession session,
    required VaultProfileKind kind,
    required String currentPin,
    required String newPin,
    required Map<String, Uint8List> blobs,
    required HardwareVaultKeyPort hardware,
  }) async {
    _requireMainSession(envelope, session);
    _validatePin(newPin, 'newPin');
    if (newPin == currentPin) {
      throw ArgumentError('New PIN must differ from the current PIN.');
    }
    if (blobs.length > maxRotationBlobs) {
      throw ArgumentError.value(blobs.length, 'blobs.length');
    }
    var totalBytes = 0;
    for (final blob in blobs.values) {
      totalBytes += blob.length;
      if (totalBytes > maxRotationBytes) {
        throw ArgumentError('Rotation set too large for in-memory bundle.');
      }
    }
    await _requireHardware(hardware, biometric: false);

    // Re-authenticate the profile being rotated and make sure the new PIN
    // does not collide with the other profile's PIN.
    VaultSession? current;
    VaultSession? collision;
    for (final slot in envelope.slots) {
      final byCurrent = await _tryPinSlot(envelope, slot, currentPin, hardware);
      if (byCurrent != null && byCurrent.kind == kind) {
        current?.close();
        current = byCurrent;
      } else {
        byCurrent?.close();
      }
      final byNew = await _tryPinSlot(envelope, slot, newPin, hardware);
      if (byNew != null) {
        collision?.close();
        collision = byNew;
      }
    }
    if (current == null) {
      collision?.close();
      throw StateError('Current PIN does not open the requested profile.');
    }
    if (collision != null) {
      current.close();
      collision.close();
      throw ArgumentError('New PIN collides with an existing vault PIN.');
    }

    final oldSlotForGeneration = envelope.slots.firstWhere(
      (slot) => slot.slotId == current!.slotId,
    );
    if (oldSlotForGeneration.hasBiometric) {
      try {
        await _requireHardware(hardware, biometric: true);
      } catch (_) {
        current.close();
        rethrow;
      }
    }
    final newGeneration = oldSlotForGeneration.generation + 1;
    final newDataKey = _randomBytes(32);
    final newSession = VaultSession._(
      kind: kind,
      slotId: current.slotId,
      vaultId: envelope.vaultId,
      generation: newGeneration,
      method: VaultUnlockMethod.pin,
      dataKey: Uint8List.fromList(newDataKey),
    );
    try {
      final rotated = <String, Uint8List>{};
      var verifiedBytes = 0;
      for (final entry in blobs.entries) {
        final plain = await decryptBlob(
          session: current,
          blobId: entry.key,
          container: entry.value,
        );
        final before = await _sha256.hash(plain);
        final reencrypted = await encryptBlob(
          session: newSession,
          blobId: entry.key,
          plaintext: plain,
        );
        final roundTrip = await decryptBlob(
          session: newSession,
          blobId: entry.key,
          container: reencrypted,
        );
        final after = await _sha256.hash(roundTrip);
        if (!_constantTimeEquals(before.bytes, after.bytes)) {
          throw StateError('Re-encryption verification failed.');
        }
        rotated[entry.key] = reencrypted;
        verifiedBytes += plain.length;
      }

      final oldSlot = oldSlotForGeneration;
      final newSlot = await _buildSlot(
        vaultId: envelope.vaultId,
        generation: newGeneration,
        kind: kind,
        pin: newPin,
        dataKey: newDataKey,
        hardware: hardware,
        slotId: oldSlot.slotId,
        biometricEpoch: oldSlot.biometricEnrollmentEpoch,
      );
      final slots = [
        for (final slot in envelope.slots)
          slot.slotId == oldSlot.slotId ? newSlot : slot,
      ];
      return VaultRotationBundle(
        envelope: VaultKeyEnvelope(
          vaultId: envelope.vaultId,
          generation: envelope.generation + 1,
          createdAt: envelope.createdAt,
          slots: List<VaultKeySlot>.unmodifiable(slots),
        ),
        blobs: Map<String, Uint8List>.unmodifiable(rotated),
        rotatedKind: kind,
        verifiedBlobCount: rotated.length,
        verifiedPlaintextBytes: verifiedBytes,
      );
    } finally {
      current.close();
      newSession.close();
      newDataKey.fillRange(0, newDataKey.length, 0);
    }
  }

  Future<VaultKeySlot> _buildSlot({
    required String vaultId,
    required int generation,
    required VaultProfileKind kind,
    required String pin,
    required Uint8List dataKey,
    required HardwareVaultKeyPort hardware,
    String? slotId,
    int? biometricEpoch,
  }) async {
    final id = slotId ?? _hex(_randomBytes(16));
    final payload = utf8.encode(
      jsonEncode({
        'vaultId': vaultId,
        'generation': generation,
        'kind': kind.name,
        'dataKey': base64Encode(dataKey),
      }),
    );
    final aad = utf8.encode('TurboDrop/vault-slot/v1/$vaultId/$id');
    final deviceSealed = await hardware.sealForDevice(
      slotId: id,
      plaintext: payload,
      aad: aad,
    );
    final salt = _randomBytes(16);
    final kek = await _derivePinKey(pin, salt, _pinKdfIterations);
    final box = await _aead.encrypt(
      deviceSealed,
      secretKey: kek,
      nonce: _randomBytes(12),
      aad: aad,
    );
    Uint8List? biometricSealed;
    if (biometricEpoch != null) {
      biometricSealed = await hardware.sealForBiometric(
        slotId: id,
        plaintext: payload,
        aad: aad,
        enrollmentEpoch: biometricEpoch,
      );
    }
    return VaultKeySlot(
      slotId: id,
      generation: generation,
      salt: salt,
      kdfIterations: _pinKdfIterations,
      pinWrappedPayload: VaultWrappedBytes(
        nonce: Uint8List.fromList(box.nonce),
        cipherText: Uint8List.fromList(box.cipherText),
        mac: Uint8List.fromList(box.mac.bytes),
      ),
      biometricSealedPayload: biometricSealed,
      biometricEnrollmentEpoch: biometricEpoch,
    );
  }

  Future<VaultSession?> _tryPinSlot(
    VaultKeyEnvelope envelope,
    VaultKeySlot slot,
    String pin,
    HardwareVaultKeyPort hardware,
  ) async {
    if (!_allowWeakKdf && slot.kdfIterations < productionPinKdfIterations) {
      return null;
    }
    try {
      final kek = await _derivePinKey(pin, slot.salt, slot.kdfIterations);
      final deviceSealed = await _aead.decrypt(
        SecretBox(
          slot.pinWrappedPayload.cipherText,
          nonce: slot.pinWrappedPayload.nonce,
          mac: Mac(slot.pinWrappedPayload.mac),
        ),
        secretKey: kek,
        aad: _slotAad(envelope, slot),
      );
      final payloadBytes = await hardware.openForDevice(
        slotId: slot.slotId,
        sealed: deviceSealed,
        aad: _slotAad(envelope, slot),
      );
      return _sessionFromPayload(
        envelope: envelope,
        slot: slot,
        payloadBytes: payloadBytes,
        method: VaultUnlockMethod.pin,
      );
    } catch (_) {
      return null;
    }
  }

  VaultSession? _sessionFromPayload({
    required VaultKeyEnvelope envelope,
    required VaultKeySlot slot,
    required List<int> payloadBytes,
    required VaultUnlockMethod method,
  }) {
    try {
      final decoded = jsonDecode(utf8.decode(payloadBytes));
      if (decoded is! Map) return null;
      final json = decoded.cast<String, Object?>();
      final kind = VaultProfileKind.values
          .where((value) => value.name == json['kind'])
          .firstOrNull;
      final dataKeyRaw = json['dataKey'];
      if (json['vaultId'] != envelope.vaultId ||
          json['generation'] != slot.generation ||
          kind == null ||
          dataKeyRaw is! String) {
        return null;
      }
      final dataKey = base64Decode(dataKeyRaw);
      if (dataKey.length != 32) return null;
      return VaultSession._(
        kind: kind,
        slotId: slot.slotId,
        vaultId: envelope.vaultId,
        generation: slot.generation,
        method: method,
        dataKey: Uint8List.fromList(dataKey),
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _requireHardware(
    HardwareVaultKeyPort hardware, {
    required bool biometric,
  }) async {
    final capabilities = await hardware.capabilities();
    if (!capabilities.acceptableForVault) {
      throw StateError('Hardware-backed vault key is unavailable.');
    }
    if (biometric &&
        (!capabilities.biometricBoundKey ||
            !capabilities.invalidatesOnBiometricEnrollmentChange)) {
      throw StateError('Biometric-bound hardware key is unavailable.');
    }
  }

  void _requireMainSession(VaultKeyEnvelope envelope, VaultSession session) {
    session._ensureOpen();
    final slot = envelope.slots
        .where((candidate) => candidate.slotId == session.slotId)
        .firstOrNull;
    if (session.kind != VaultProfileKind.main ||
        session.vaultId != envelope.vaultId ||
        slot == null ||
        session.generation != slot.generation) {
      throw StateError('Main vault session required.');
    }
  }

  VaultUnlockOutcome _failed(VaultAttemptState state, DateTime now) {
    final updated = state.recordFailure(now);
    return VaultUnlockOutcome(
      attemptState: updated,
      failure: updated.isLockedAt(now)
          ? VaultUnlockFailure.lockedOut
          : VaultUnlockFailure.invalidCredentials,
      retryAfter: updated.retryAfter(now),
    );
  }

  Future<SecretKey> _derivePinKey(
    String pin,
    List<int> salt,
    int iterations,
  ) {
    final pbkdf2 = Pbkdf2(
      macAlgorithm: Hmac.sha256(),
      iterations: iterations,
      bits: 256,
    );
    return pbkdf2.deriveKeyFromPassword(password: pin, nonce: salt);
  }

  static bool _isPinShape(String pin) =>
      pin.length >= minPinLength &&
      pin.length <= maxPinLength &&
      RegExp(r'^\d+$').hasMatch(pin);

  static void _validatePin(String pin, String name) {
    if (!_isPinShape(pin)) {
      throw ArgumentError.value(pin.length, name, 'PIN must be 6-12 digits.');
    }
    final digits = pin.codeUnits.map((unit) => unit - 0x30).toList();
    final allSame = digits.every((digit) => digit == digits.first);
    var ascending = true;
    var descending = true;
    for (var i = 1; i < digits.length; i++) {
      if (digits[i] != (digits[i - 1] + 1) % 10) ascending = false;
      if (digits[i] != (digits[i - 1] + 9) % 10) descending = false;
    }
    const common = {'123456', '654321', '111111', '000000', '121212', '123123'};
    if (allSame || ascending || descending || common.contains(pin)) {
      throw ArgumentError.value('weak', name, 'PIN is too predictable.');
    }
  }

  static void _validateBlobId(String blobId) {
    if (blobId.isEmpty ||
        blobId.length > 128 ||
        !RegExp(r'^[a-zA-Z0-9_.-]+$').hasMatch(blobId) ||
        blobId.contains('..')) {
      throw ArgumentError.value(blobId, 'blobId');
    }
  }

  List<int> _slotAad(VaultKeyEnvelope envelope, VaultKeySlot slot) =>
      utf8.encode(
        'TurboDrop/vault-slot/v1/${envelope.vaultId}/${slot.slotId}',
      );

  List<int> _blobAad(
    VaultSession session,
    String blobId,
    int chunkIndex,
    bool isFinal,
  ) => utf8.encode(
    'TurboDrop/vault-blob/v1/${session.vaultId}/${session.slotId}/'
    '${session.generation}/$blobId/$chunkIndex/${isFinal ? 1 : 0}',
  );

  Uint8List _chunkNonce(Uint8List baseNonce, int chunkIndex) {
    final nonce = Uint8List(12)..setRange(0, 8, baseNonce);
    ByteData.sublistView(nonce, 8, 12).setUint32(0, chunkIndex, Endian.big);
    return nonce;
  }

  Uint8List _randomBytes(int length) =>
      Uint8List.fromList(
        List<int>.generate(length, (_) => _random.nextInt(256)),
      );

  static String _hex(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List _u32(int value) {
    final bytes = Uint8List(4);
    ByteData.sublistView(bytes).setUint32(0, value, Endian.big);
    return bytes;
  }

  static Uint8List _u64(int value) {
    final bytes = Uint8List(8);
    ByteData.sublistView(bytes).setUint64(0, value, Endian.big);
    return bytes;
  }

  static int _readU32(List<int> bytes, int offset) =>
      ByteData.sublistView(
        Uint8List.fromList(bytes.sublist(offset, offset + 4)),
      ).getUint32(0, Endian.big);

  static int _readU64(List<int> bytes, int offset) =>
      ByteData.sublistView(
        Uint8List.fromList(bytes.sublist(offset, offset + 8)),
      ).getUint64(0, Endian.big);

  static bool _constantTimeEquals(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a[i] ^ b[i];
    }
    return diff == 0;
  }
}