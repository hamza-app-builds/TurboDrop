import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/themes.dart';
import '../engine/live_metrics.dart';

/// Point 29 — live measurement dashboard panel.
///
/// Renders only measured values. Thermal pressure, battery, RTT, loss and
/// cellular bytes have no platform source yet, so they are shown as
/// "not measured" — never as invented numbers and never as a false
/// "zero data usage" claim. Per-lane bars appear only when the engine
/// reports measured per-lane speeds.
class LiveMetricsPanel extends StatelessWidget {
  const LiveMetricsPanel({
    super.key,
    required this.snapshot,
    required this.theme,
    required this.isArabic,
  });

  final LiveMetricsSnapshot snapshot;
  final TurboThemeSpec theme;
  final bool isArabic;

  String _t(String ar, String en) => isArabic ? ar : en;

  String get _reasonLabel => switch (snapshot.reason) {
    SlowdownReason.none => _t('لا إبطاء ملحوظ', 'No slowdown detected'),
    SlowdownReason.stalled => _t(
      'النقل متوقف رغم وجود ملفات نشطة — تحقق من الاتصال',
      'Transfer stalled while files are active — check the connection',
    ),
    SlowdownReason.speedCollapse => _t(
      'السرعة انهارت عن ذروتها — غالبًا ازدحام شبكة أو ضعف إشارة',
      'Speed collapsed from its peak — likely congestion or weak signal',
    ),
    SlowdownReason.thermal => _t(
      'حرارة الجهاز مرتفعة فتم تخفيف السرعة',
      'Device is hot, so speed was reduced',
    ),
    SlowdownReason.lowBattery => _t(
      'البطارية منخفضة',
      'Battery is low',
    ),
    SlowdownReason.highLatency => _t(
      'زمن الاستجابة مرتفع',
      'Round-trip time is high',
    ),
    SlowdownReason.packetLoss => _t(
      'فقد حزم مرتفع على الشبكة',
      'High packet loss on the network',
    ),
    SlowdownReason.laneImbalance => _t(
      'مسار تطبيقي واحد تحمل النقل كله تقريبًا',
      'One lane carries almost the whole transfer',
    ),
  };

  @override
  Widget build(BuildContext context) {
    final notMeasured = _t('غير مقاس', 'Not measured');
    final cellular = snapshot.cellularBytesMeasured
        ? (snapshot.cellularBytes == 0
              ? _t('صفر باقة ✓', 'Zero mobile data ✓')
              : formatBytes(snapshot.cellularBytes!))
        : notMeasured;

    return Container(
      key: const ValueKey('live-metrics-panel'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: theme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.monitor_heart_rounded, color: theme.primary, size: 18),
              const SizedBox(width: 6),
              Text(
                _t('لوحة القياس الحية', 'Live measurements'),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w900,
                  color: theme.textPrimary,
                ),
              ),
              const Spacer(),
              Text(
                _t(
                  '${snapshot.activeLanes} مسار تطبيقي نشط',
                  '${snapshot.activeLanes} active lanes',
                ),
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w800,
                  color: theme.textSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 18,
            runSpacing: 8,
            children: [
              _stat(
                _t('السرعة الآن', 'Speed now'),
                '${snapshot.currentSpeedMBps.toStringAsFixed(1)} MB/s',
              ),
              _stat(
                _t('المتوسط', 'Average'),
                '${snapshot.averageSpeedMBps.toStringAsFixed(1)} MB/s',
              ),
              _stat(
                _t('الذروة', 'Peak'),
                '${snapshot.peakSpeedMBps.toStringAsFixed(1)} MB/s',
              ),
              _stat(_t('استهلاك الباقة', 'Mobile data'), cellular),
              _stat(
                _t('الحرارة', 'Heat'),
                snapshot.thermalPressure == null
                    ? notMeasured
                    : '${(snapshot.thermalPressure! * 100).round()}%',
              ),
              _stat(
                _t('البطارية', 'Battery'),
                snapshot.batteryPercent == null
                    ? notMeasured
                    : '${snapshot.batteryPercent}%',
              ),
            ],
          ),
          if (snapshot.speedHistoryMBps.length >= 2) ...[
            const SizedBox(height: 10),
            SizedBox(
              height: 36,
              width: double.infinity,
              child: CustomPaint(
                painter: _SparklinePainter(
                  values: snapshot.speedHistoryMBps,
                  color: theme.primary,
                ),
              ),
            ),
          ],
          if (snapshot.hasLaneBreakdown) ...[
            const SizedBox(height: 10),
            ...snapshot.laneSpeedsMBps.asMap().entries.map((entry) {
              final fastest = snapshot.laneSpeedsMBps.reduce(math.max);
              return Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  children: [
                    SizedBox(
                      width: 64,
                      child: Text(
                        _t('مسار تطبيقي ${entry.key + 1}', 'Lane ${entry.key + 1}'),
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.textSecondary,
                        ),
                      ),
                    ),
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(99),
                        child: LinearProgressIndicator(
                          value: fastest <= 0
                              ? 0
                              : (entry.value / fastest).clamp(0.0, 1.0),
                          minHeight: 6,
                          color: theme.primary,
                          backgroundColor: theme.surfaceElevated,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${entry.value.toStringAsFixed(1)} MB/s',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: theme.textPrimary,
                      ),
                    ),
                  ],
                ),
              );
            }),
          ],
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                snapshot.reason == SlowdownReason.none
                    ? Icons.check_circle_outline_rounded
                    : Icons.info_outline_rounded,
                size: 15,
                color: snapshot.reason == SlowdownReason.none
                    ? theme.success
                    : theme.danger,
              ),
              const SizedBox(width: 5),
              Expanded(
                child: Text(
                  _reasonLabel,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: theme.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _stat(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(fontSize: 10.5, color: theme.textSecondary),
        ),
        Text(
          value,
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w900,
            color: theme.textPrimary,
          ),
        ),
      ],
    );
  }
}

class _SparklinePainter extends CustomPainter {
  const _SparklinePainter({required this.values, required this.color});

  final List<double> values;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.length < 2) return;
    final peak = values.reduce(math.max);
    if (peak <= 0) return;
    final path = Path();
    for (var i = 0; i < values.length; i++) {
      final x = size.width * i / (values.length - 1);
      final y = size.height - (values[i] / peak) * (size.height - 2) - 1;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
  }

  @override
  bool shouldRepaint(_SparklinePainter oldDelegate) =>
      oldDelegate.values != values || oldDelegate.color != color;
}

/// Feeds a [LiveMetricsTracker] from live session values on every rebuild
/// (the controller notifies on each progress update) and renders the panel.
/// Only measured session data is sampled; platform telemetry stays null
/// until a native source exists, so the panel shows "not measured".
class SessionLiveMetricsPanel extends StatefulWidget {
  const SessionLiveMetricsPanel({
    super.key,
    required this.transferredBytes,
    required this.totalBytes,
    required this.speedMBps,
    required this.activeLanes,
    required this.theme,
    required this.isArabic,
  });

  final int transferredBytes;
  final int totalBytes;
  final double speedMBps;
  final int activeLanes;
  final TurboThemeSpec theme;
  final bool isArabic;

  @override
  State<SessionLiveMetricsPanel> createState() =>
      _SessionLiveMetricsPanelState();
}

class _SessionLiveMetricsPanelState extends State<SessionLiveMetricsPanel> {
  final LiveMetricsTracker _tracker = LiveMetricsTracker();
  LiveMetricsSample? _lastSample;

  @override
  void initState() {
    super.initState();
    _record();
  }

  @override
  void didUpdateWidget(SessionLiveMetricsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _record();
  }

  void _record() {
    final now = DateTime.now();
    final last = _lastSample;
    final changed = last == null ||
        last.transferredBytes != widget.transferredBytes ||
        last.speedMBps != widget.speedMBps ||
        last.activeLanes != widget.activeLanes;
    final stale =
        last != null && now.difference(last.at).inMilliseconds >= 1000;
    if (!changed && !stale) return;
    // Guard against a backwards byte count when a new session reuses the
    // screen: start a fresh measurement instead of corrupting averages.
    if (last != null && widget.transferredBytes < last.transferredBytes) {
      _tracker.reset();
    }
    final sample = LiveMetricsSample(
      at: now,
      transferredBytes: widget.transferredBytes,
      totalBytes: widget.totalBytes,
      speedMBps: widget.speedMBps.isFinite && widget.speedMBps > 0
          ? widget.speedMBps
          : 0,
      activeLanes: widget.activeLanes,
    );
    _lastSample = sample;
    _tracker.add(sample);
  }

  @override
  Widget build(BuildContext context) {
    return LiveMetricsPanel(
      snapshot: _tracker.snapshot,
      theme: widget.theme,
      isArabic: widget.isArabic,
    );
  }
}