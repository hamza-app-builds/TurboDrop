import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/emergency_pack.dart';
import 'package:turbodrop/engine/pairing_crypto.dart';

void main() {
  final sessionKey = SecretKey(List<int>.generate(32, (i) => i + 1));
  final otherKey = SecretKey(List<int>.generate(32, (i) => 200 - i));
  var now = DateTime.utc(2026, 12, 28, 9);
  EmergencyPackProtocol protocol() =>
      EmergencyPackProtocol(clock: () => now);

  List<EmergencyDocument> documents() => [
    EmergencyDocument(
      name: 'passport.pdf',
      bytes: utf8.encode('passport-bytes'),
      mimeType: 'application/pdf',
    ),
    EmergencyDocument(name: 'id.jpg', bytes: [1, 2, 3, 4, 5]),
  ];

  Future<SealedEmergencyPack> seal() => protocol().seal(
    documents: documents(),
    senderIdentity: 'ahmed-phone',
    recipientIdentity: 'family-phone',
    sessionKey: sessionKey,
  );

  test('seal then open returns every document intact', () async {
    final pack = await seal();
    final opened = await protocol().open(
      pack: pack,
      ownIdentity: 'family-phone',
      sessionKey: sessionKey,
    );

    expect(opened.senderIdentity, 'ahmed-phone');
    expect(opened.documents.map((d) => d.name), ['passport.pdf', 'id.jpg']);
    expect(utf8.decode(opened.documents.first.bytes), 'passport-bytes');
    expect(opened.documents.last.bytes, [1, 2, 3, 4, 5]);
    expect(opened.receipt.documentCount, 2);
    expect(opened.receipt.totalBytes, 14 + 5);
  });

  test('wire JSON round-trips and hides document names', () async {
    final pack = await seal();
    final wire = jsonEncode(pack.toJson());
    expect(wire, isNot(contains('passport.pdf')));

    final restored = SealedEmergencyPack.fromJson(
      (jsonDecode(wire) as Map).cast<String, Object?>(),
    );
    final opened = await protocol().open(
      pack: restored,
      ownIdentity: 'family-phone',
      sessionKey: sessionKey,
    );
    expect(opened.documents, hasLength(2));
  });

  test('pack addressed to another device is rejected', () async {
    final pack = await seal();
    expect(
      () => protocol().open(
        pack: pack,
        ownIdentity: 'stranger-phone',
        sessionKey: sessionKey,
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('expired pack is rejected', () async {
    final pack = await seal();
    now = now.add(const Duration(hours: 25));
    addTearDown(() => now = DateTime.utc(2026, 12, 28, 9));
    expect(
      () => protocol().open(
        pack: pack,
        ownIdentity: 'family-phone',
        sessionKey: sessionKey,
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('wrong session key cannot open the pack', () async {
    final pack = await seal();
    expect(
      () => protocol().open(
        pack: pack,
        ownIdentity: 'family-phone',
        sessionKey: otherKey,
      ),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
  });

  test('one tampered document rejects the whole pack', () async {
    final pack = await seal();
    final tamperedChunk = EncryptedTransferChunk(
      nonce: pack.documentChunks.first.nonce,
      cipherText: [
        pack.documentChunks.first.cipherText.first ^ 0xff,
        ...pack.documentChunks.first.cipherText.skip(1),
      ],
      mac: pack.documentChunks.first.mac,
    );
    final tampered = SealedEmergencyPack(
      packId: pack.packId,
      senderIdentity: pack.senderIdentity,
      recipientIdentity: pack.recipientIdentity,
      createdAt: pack.createdAt,
      expiresAt: pack.expiresAt,
      manifestChunk: pack.manifestChunk,
      documentChunks: [tamperedChunk, pack.documentChunks.last],
    );
    expect(
      () => protocol().open(
        pack: tampered,
        ownIdentity: 'family-phone',
        sessionKey: sessionKey,
      ),
      throwsA(isA<SecretBoxAuthenticationError>()),
    );
  });

  test('receipt verifies for the sender and only for that pack', () async {
    final pack = await seal();
    final opened = await protocol().open(
      pack: pack,
      ownIdentity: 'family-phone',
      sessionKey: sessionKey,
    );

    expect(
      await protocol().verifyReceipt(
        receipt: opened.receipt,
        expectedPackId: pack.packId,
        expectedRecipientIdentity: 'family-phone',
        sessionKey: sessionKey,
      ),
      isTrue,
    );
    expect(
      await protocol().verifyReceipt(
        receipt: opened.receipt,
        expectedPackId: 'emg-other',
        expectedRecipientIdentity: 'family-phone',
        sessionKey: sessionKey,
      ),
      isFalse,
    );
    expect(
      await protocol().verifyReceipt(
        receipt: opened.receipt,
        expectedPackId: pack.packId,
        expectedRecipientIdentity: 'family-phone',
        sessionKey: otherKey,
      ),
      isFalse,
    );
  });

  test('forged receipt fields fail verification', () async {
    final pack = await seal();
    final opened = await protocol().open(
      pack: pack,
      ownIdentity: 'family-phone',
      sessionKey: sessionKey,
    );
    final forged = EmergencyReceipt(
      packId: opened.receipt.packId,
      recipientIdentity: opened.receipt.recipientIdentity,
      receivedAt: opened.receipt.receivedAt,
      manifestSha256Hex: opened.receipt.manifestSha256Hex,
      documentCount: opened.receipt.documentCount,
      totalBytes: opened.receipt.totalBytes + 1,
      macBase64: opened.receipt.macBase64,
    );
    expect(
      await protocol().verifyReceipt(
        receipt: forged,
        expectedPackId: pack.packId,
        expectedRecipientIdentity: 'family-phone',
        sessionKey: sessionKey,
      ),
      isFalse,
    );
  });

  test('unsafe or duplicate document names are rejected at seal', () async {
    for (final bad in ['../secret.pdf', 'a/b.pdf', r'a\b.pdf', '..']) {
      expect(
        () => protocol().seal(
          documents: [EmergencyDocument(name: bad, bytes: [1])],
          senderIdentity: 'ahmed-phone',
          recipientIdentity: 'family-phone',
          sessionKey: sessionKey,
        ),
        throwsA(isA<ArgumentError>()),
        reason: bad,
      );
    }
    expect(
      () => protocol().seal(
        documents: [
          EmergencyDocument(name: 'id.jpg', bytes: [1]),
          EmergencyDocument(name: 'id.jpg', bytes: [2]),
        ],
        senderIdentity: 'ahmed-phone',
        recipientIdentity: 'family-phone',
        sessionKey: sessionKey,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });

  test('empty pack and empty document are rejected at seal', () async {
    expect(
      () => protocol().seal(
        documents: const [],
        senderIdentity: 'ahmed-phone',
        recipientIdentity: 'family-phone',
        sessionKey: sessionKey,
      ),
      throwsA(isA<ArgumentError>()),
    );
    expect(
      () => protocol().seal(
        documents: [EmergencyDocument(name: 'id.jpg', bytes: const [])],
        senderIdentity: 'ahmed-phone',
        recipientIdentity: 'family-phone',
        sessionKey: sessionKey,
      ),
      throwsA(isA<ArgumentError>()),
    );
  });
}