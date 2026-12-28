import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../platform/native_bridge.dart';
import 'transfer_policy.dart';

class UdpQosMeasurement {
  UdpQosMeasurement({
    required this.attempts,
    required List<double> roundTripSamplesMs,
    required this.measuredAt,
  }) : roundTripSamplesMs = List<double>.unmodifiable(roundTripSamplesMs);

  final int attempts;
  final List<double> roundTripSamplesMs;
  final DateTime measuredAt;

  int get responses => roundTripSamplesMs.length;
  int get lostProbes => attempts - responses;
  double get probeLossPercent =>
      attempts == 0 ? 0 : (lostProbes * 100) / attempts;
  double? get averageRoundTripMs => roundTripSamplesMs.isEmpty
      ? null
      : roundTripSamplesMs.reduce((a, b) => a + b) /
          roundTripSamplesMs.length;
  double? get minRoundTripMs => roundTripSamplesMs.isEmpty
      ? null
      : roundTripSamplesMs.reduce(min);
  double? get maxRoundTripMs => roundTripSamplesMs.isEmpty
      ? null
      : roundTripSamplesMs.reduce(max);
}

/// Measures actual UDP request/reply latency and probe loss against the peer's
/// TurboDrop discovery socket. It does not mislabel TCP connect failures or
/// synthetic link-rate estimates as packet loss or throughput.
class UdpQosProbe {
  UdpQosProbe._();

  static Future<UdpQosMeasurement> measure({
    required String host,
    int port = 53317,
    int attempts = 8,
    Duration timeout = const Duration(milliseconds: 350),
  }) async {
    final normalizedHost = host.trim();
    if (normalizedHost.isEmpty ||
        port < 1 ||
        port > 65535 ||
        attempts < 1 ||
        attempts > 20 ||
        timeout <= Duration.zero ||
        timeout > const Duration(seconds: 5)) {
      throw ArgumentError('Invalid UDP QoS probe parameters.');
    }
    final addresses = await InternetAddress.lookup(
      normalizedHost,
      type: InternetAddressType.IPv4,
    );
    if (addresses.isEmpty) {
      throw SocketException('No IPv4 address found for $normalizedHost');
    }

    final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    final pending = <String, Completer<double?>>{};
    final watches = <String, Stopwatch>{};
    final random = Random.secure();
    final subscription = socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      final datagram = socket.receive();
      if (datagram == null) return;
      try {
        final decoded = jsonDecode(utf8.decode(datagram.data));
        if (decoded is! Map<String, dynamic>) return;
        final nonce = decoded['qosProbeReply'];
        if (nonce is! String) return;
        final completer = pending[nonce];
        final watch = watches[nonce];
        if (completer == null || watch == null || completer.isCompleted) {
          return;
        }
        completer.complete(watch.elapsedMicroseconds / 1000.0);
      } catch (_) {
        // Ignore unrelated LAN discovery datagrams.
      }
    });

    final samples = <double>[];
    try {
      for (var i = 0; i < attempts; i++) {
        final nonce =
            '${DateTime.now().microsecondsSinceEpoch}-$i-${random.nextInt(1 << 30)}';
        final completer = Completer<double?>();
        final watch = Stopwatch()..start();
        pending[nonce] = completer;
        watches[nonce] = watch;
        socket.send(
          utf8.encode(jsonEncode({'qosProbe': nonce})),
          addresses.first,
          port,
        );
        final result = await completer.future.timeout(
          timeout,
          onTimeout: () => null,
        );
        pending.remove(nonce);
        watches.remove(nonce);
        if (result != null) samples.add(result);
        if (i + 1 < attempts) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
    } finally {
      await subscription.cancel();
      socket.close();
    }
    return UdpQosMeasurement(
      attempts: attempts,
      roundTripSamplesMs: samples,
      measuredAt: DateTime.now().toUtc(),
    );
  }
}

class TransferQosSnapshot {
  const TransferQosSnapshot({
    required this.network,
    required this.device,
  });

  final UdpQosMeasurement network;
  final DeviceTelemetrySnapshot? device;

  TransferNetworkSnapshot toPolicySnapshot({
    required int peerMaxStreams,
    required int estimatedMbps,
    bool internetBusy = false,
    double? retryRatePercent,
    double? measuredThroughputMbps,
  }) =>
      TransferNetworkSnapshot(
        peerMaxStreams: peerMaxStreams,
        estimatedMbps: estimatedMbps,
        roundTripMs: network.averageRoundTripMs,
        packetLossPercent: network.responses == 0 ? null : network.probeLossPercent,
        thermalPressure: device?.thermalPressure ?? 0,
        batteryPercent: device?.batteryPercent,
        internetBusy: internetBusy,
        // TD-010: forwarded only when the caller actually measured
        // them; the UDP probe itself measures neither retries nor
        // throughput and must not invent either.
        retryRatePercent: retryRatePercent,
        measuredThroughputMbps: measuredThroughputMbps,
      );
}

class TransferQosMonitor {
  TransferQosMonitor._();

  static Future<TransferQosSnapshot> measure({
    required String host,
    int port = 53317,
    int attempts = 8,
    Duration timeout = const Duration(milliseconds: 350),
  }) async {
    final results = await Future.wait<Object?>([
      UdpQosProbe.measure(
        host: host,
        port: port,
        attempts: attempts,
        timeout: timeout,
      ),
      NativePlatformBridge.loadDeviceTelemetry(),
    ]);
    return TransferQosSnapshot(
      network: results[0] as UdpQosMeasurement,
      device: results[1] as DeviceTelemetrySnapshot?,
    );
  }
}
