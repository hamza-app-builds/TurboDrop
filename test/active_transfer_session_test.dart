import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/state/app_controller.dart';

TransferItem makeItem({
  required String id,
  required int totalBytes,
  required int transferredBytes,
  required double speedMBps,
  TransferStatus status = TransferStatus.transferring,
}) {
  return TransferItem(
    id: id,
    fileName: '$id.bin',
    peerName: 'Peer',
    totalBytes: totalBytes,
    transferredBytes: transferredBytes,
    speedMBps: speedMBps,
    activeStreams: speedMBps > 0 ? 2 : 0,
    status: status,
    isOutgoing: true,
    destinationFolder: '/tmp/$id.bin',
    localFilePath: '/tmp/$id.bin',
    checksumShort: '',
    category: 'File',
  );
}

void main() {
  test('computes remaining bytes and ETA from active aggregate throughput', () {
    final session = ActiveTransferSession(
      sessionId: 'eta-test',
      peerName: 'Peer',
      isOutgoing: true,
      items: [
        makeItem(
          id: 'one',
          totalBytes: 10 * 1024 * 1024,
          transferredBytes: 2 * 1024 * 1024,
          speedMBps: 2,
        ),
        makeItem(
          id: 'two',
          totalBytes: 5 * 1024 * 1024,
          transferredBytes: 1 * 1024 * 1024,
          speedMBps: 1,
        ),
      ],
    );

    expect(session.remainingBytes, 12 * 1024 * 1024);
    expect(session.activeSpeedMBps, 3);
    expect(session.estimatedRemainingSeconds, 4);
  });

  test('hides ETA while connecting, paused, failed, or idle', () {
    final paused = makeItem(
      id: 'paused',
      totalBytes: 1000,
      transferredBytes: 100,
      speedMBps: 0,
      status: TransferStatus.paused,
    );
    final connecting = ActiveTransferSession(
      sessionId: 'connecting',
      peerName: 'Peer',
      isOutgoing: true,
      isConnecting: true,
      items: [makeItem(id: 'one', totalBytes: 1000, transferredBytes: 100, speedMBps: 1)],
    );
    final idle = ActiveTransferSession(
      sessionId: 'idle',
      peerName: 'Peer',
      isOutgoing: true,
      items: [paused],
    );

    expect(connecting.estimatedRemainingSeconds, isNull);
    expect(idle.estimatedRemainingSeconds, isNull);
  });

  test('hides ETA when any file has failed and needs retry', () {
    final session = ActiveTransferSession(
      sessionId: 'failed',
      peerName: 'Peer',
      isOutgoing: true,
      items: [
        makeItem(
          id: 'failed',
          totalBytes: 1000,
          transferredBytes: 400,
          speedMBps: 0,
          status: TransferStatus.failed,
        ),
        makeItem(
          id: 'active',
          totalBytes: 1000,
          transferredBytes: 200,
          speedMBps: 1,
        ),
      ],
    );
    expect(session.estimatedRemainingSeconds, isNull);
  });

}
