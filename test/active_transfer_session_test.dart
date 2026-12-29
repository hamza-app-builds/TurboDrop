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

  test('sender panel counts and measured speed stats', () {
    final session = ActiveTransferSession(
      sessionId: 'panel',
      peerName: 'Peer',
      isOutgoing: true,
      items: [
        makeItem(
          id: 'done',
          totalBytes: 1000,
          transferredBytes: 1000,
          speedMBps: 0,
          status: TransferStatus.completed,
        ),
        makeItem(
          id: 'active',
          totalBytes: 2000,
          transferredBytes: 500,
          speedMBps: 4,
        ),
        makeItem(
          id: 'wait',
          totalBytes: 3000,
          transferredBytes: 0,
          speedMBps: 0,
          status: TransferStatus.queued,
        ),
        makeItem(
          id: 'bad',
          totalBytes: 4000,
          transferredBytes: 10,
          speedMBps: 0,
          status: TransferStatus.failed,
        ),
      ],
    );
    expect(session.totalCount, 4);
    expect(session.completedCount, 1);
    expect(session.activeCount, 1);
    expect(session.queuedCount, 1);
    expect(session.failedCount, 1);
    session.recordProgressSample(4);
    session.recordProgressSample(7.5);
    session.recordProgressSample(3);
    expect(session.peakSpeedMBps, 7.5);
    expect(session.activeSpeedMBps, 4);
    expect(session.averageSpeedMBps, greaterThanOrEqualTo(0));
  });
}
