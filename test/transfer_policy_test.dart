import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/engine/transfer_policy.dart';

void main() {
  const healthy = TransferNetworkSnapshot(
    peerMaxStreams: 20,
    estimatedMbps: 900,
  );

  test('manual 20 lanes is honored when both peers and policy allow it', () {
    final result = TransferPolicy.decide(
      priority: TransferPriority.transferFirst,
      selection: TransferLaneSelection.lanes20,
      network: healthy,
      profileMaxStreams: 24,
    );
    expect(result.applicationLanes, 20);
  });

  test('internet-first limits lanes and backs off further when internet is busy', () {
    final result = TransferPolicy.decide(
      priority: TransferPriority.internetFirst,
      selection: TransferLaneSelection.lanes20,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 900,
        internetBusy: true,
      ),
      profileMaxStreams: 24,
    );
    expect(result.applicationLanes, 2);
  });

  test('automatic mode respects the weaker peer capability', () {
    final result = TransferPolicy.decide(
      priority: TransferPriority.transferFirst,
      selection: TransferLaneSelection.automatic,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 6,
        estimatedMbps: 900,
      ),
      profileMaxStreams: 24,
    );
    expect(result.applicationLanes, 6);
    expect(result.isAutomatic, isTrue);
  });

  test('high packet loss forces conservative backoff', () {
    final result = TransferPolicy.decide(
      priority: TransferPriority.transferFirst,
      selection: TransferLaneSelection.lanes20,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 900,
        packetLossPercent: 6,
      ),
      profileMaxStreams: 24,
    );
    expect(result.applicationLanes, 2);
  });


  test('reports missing live telemetry instead of implying congestion was measured', () {
    final result = TransferPolicy.decide(
      priority: TransferPriority.balanced,
      selection: TransferLaneSelection.automatic,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 0,
      ),
      profileMaxStreams: 24,
    );

    expect(result.reason, contains('live RTT, packet-loss, thermal'));
    expect(result.reason, contains('no telemetry-based backoff was applied'));
  });

  test('balanced mode caps a healthy manual request at eight', () {
    final result = TransferPolicy.decide(
      priority: TransferPriority.balanced,
      selection: TransferLaneSelection.lanes20,
      network: healthy,
      profileMaxStreams: 24,
    );
    expect(result.applicationLanes, 8);
  });
  test('measured low battery reduces automatic concurrent lane pressure', () {
    final result = TransferPolicy.decide(
      priority: TransferPriority.transferFirst,
      selection: TransferLaneSelection.lanes20,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 900,
        batteryPercent: 8,
      ),
      profileMaxStreams: 24,
    );
    expect(result.applicationLanes, 2);
  });

  test('battery telemetry is included in the policy explanation', () {
    final result = TransferPolicy.decide(
      priority: TransferPriority.transferFirst,
      selection: TransferLaneSelection.automatic,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 900,
        batteryPercent: 18,
      ),
      profileMaxStreams: 24,
    );
    expect(result.applicationLanes, lessThanOrEqualTo(4));
    expect(result.reason, contains('live'));
  });
}
