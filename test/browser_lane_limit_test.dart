import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:turbodrop/core/models.dart';
import 'package:turbodrop/engine/turbo_engine.dart';

/// TD-011: Safari/Web Drop concurrency follows the same speed-profile
/// lane budget as native transfers (eco 2 / standard 16 / hyper 20),
/// updates live, and is clamped to 1..20 at every boundary.
void main() {
  test('browser lane limit follows profile 2/16/20 and clamps', () async {
    final tempRoot = await Directory.systemTemp.createTemp('td_web_lanes');
    addTearDown(() async {
      if (await tempRoot.exists()) await tempRoot.delete(recursive: true);
    });
    final engine = TurboEngine();
    addTearDown(engine.dispose);
    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    Future<int> advertisedLanes(int port) async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:$port/api/turbodrop/info'),
      );
      final response = await request.close();
      expect(response.statusCode, HttpStatus.ok);
      final body = jsonDecode(await utf8.decodeStream(response))
          as Map<String, dynamic>;
      return body['maxParallelStreams'] as int;
    }

    // Eco profile: browser is limited to 2 streams, not a hardcoded 20.
    var status = await engine.startLocalServer(
      deviceName: 'Lane Test',
      destinationFolder: tempRoot.path,
      speedProfile: SpeedProfile.ecoBackground,
      preferredPort: 0,
    );
    expect(await advertisedLanes(status.port), 2);

    // Live profile changes are reflected without restarting the server.
    engine.setWebLaneLimit(SpeedProfile.turboStandard.maxStreams);
    expect(await advertisedLanes(status.port), 16);
    engine.setWebLaneLimit(SpeedProfile.hyperTurbo.maxStreams);
    expect(await advertisedLanes(status.port), 20);

    // Out-of-range requests clamp instead of exceeding the 20-lane cap
    // or dropping to a dead zero-lane portal.
    engine.setWebLaneLimit(999);
    expect(await advertisedLanes(status.port), 20);
    engine.setWebLaneLimit(0);
    expect(await advertisedLanes(status.port), 1);
    engine.setWebLaneLimit(-5);
    expect(await advertisedLanes(status.port), 1);

    // Restarting with a profile re-applies that profile's budget.
    status = await engine.startLocalServer(
      deviceName: 'Lane Test',
      destinationFolder: tempRoot.path,
      speedProfile: SpeedProfile.turboStandard,
      preferredPort: status.port,
    );
    expect(await advertisedLanes(status.port), 16);
    status = await engine.startLocalServer(
      deviceName: 'Lane Test',
      destinationFolder: tempRoot.path,
      speedProfile: SpeedProfile.ecoBackground,
      preferredPort: status.port,
    );
    expect(await advertisedLanes(status.port), 2);
  });

  test('portal script reads and clamps the negotiated lane limit', () {
    final source = File('lib/engine/turbo_engine_io.dart').readAsStringSync();
    // The portal must fetch the negotiated limit and clamp it to 1..20;
    // it must not hardcode a 20-stream browser budget.
    expect(source, contains("fetch('/api/turbodrop/info')"));
    expect(
      source,
      contains('MAX_STREAMS=Math.max(1,Math.min(20,Math.floor(n)))'),
    );
    expect(source, isNot(contains('let MAX_STREAMS = 20')));
    expect(source, contains('await loadLaneLimit();'));
    // Discovery announcements advertise the same negotiated limit in
    // both lane fields.
    expect(source, contains("'maxStreams': _webLaneLimit"));
    expect(source, isNot(contains("'maxStreams': 20")));
  });
}
