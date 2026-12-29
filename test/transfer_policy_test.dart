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

  test('unknown link estimate starts at six lanes, not two', () {
    // QR peers carry estimatedMbps=0 meaning unknown. Treating that as
    // a measured slow link pinned device transfers to 2 lanes.
    final result = TransferPolicy.decide(
      priority: TransferPriority.transferFirst,
      selection: TransferLaneSelection.automatic,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 0,
      ),
      profileMaxStreams: 20,
    );
    expect(result.applicationLanes, 6);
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
  test('measured low battery caps manual concurrent lane pressure', () {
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

  // TD-010: measured retry/throughput signals.
  TransferPolicyDecision decideWith(TransferNetworkSnapshot network) =>
      TransferPolicy.decide(
        priority: TransferPriority.transferFirst,
        selection: TransferLaneSelection.lanes20,
        network: network,
        profileMaxStreams: 24,
      );

  test('measured chunk retry rate backs lanes off in steps', () {
    TransferNetworkSnapshot withRetry(double retry) =>
        TransferNetworkSnapshot(
          peerMaxStreams: 20,
          estimatedMbps: 900,
          retryRatePercent: retry,
        );
    expect(decideWith(withRetry(25)).applicationLanes, 2);
    expect(decideWith(withRetry(20)).applicationLanes, 2);
    expect(decideWith(withRetry(10)).applicationLanes, 4);
    expect(decideWith(withRetry(5)).applicationLanes, 6);
    expect(decideWith(withRetry(1)).applicationLanes, 20);
    expect(decideWith(withRetry(25)).reason, contains('chunk retry rate'));
  });

  test('measured throughput bounds automatic lanes below the estimate', () {
    final slow = TransferPolicy.decide(
      priority: TransferPriority.transferFirst,
      selection: TransferLaneSelection.automatic,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 900,
        measuredThroughputMbps: 40,
      ),
      profileMaxStreams: 24,
    );
    expect(slow.applicationLanes, 4);
    expect(slow.reason, contains('measured throughput'));

    // A fast measurement never raises lanes above the estimate choice.
    final fast = TransferPolicy.decide(
      priority: TransferPriority.transferFirst,
      selection: TransferLaneSelection.automatic,
      network: const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 40,
        measuredThroughputMbps: 900,
      ),
      profileMaxStreams: 24,
    );
    expect(fast.applicationLanes, 4);
  });

  test('invalid retry/throughput readings are unavailable, not zero', () {
    for (final network in [
      const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 900,
        retryRatePercent: double.nan,
        measuredThroughputMbps: double.infinity,
      ),
      const TransferNetworkSnapshot(
        peerMaxStreams: 20,
        estimatedMbps: 900,
        retryRatePercent: -5,
        measuredThroughputMbps: 0,
      ),
    ]) {
      final result = decideWith(network);
      expect(result.applicationLanes, 20);
      expect(result.reason, contains('no telemetry-based backoff'));
    }
  });
}
