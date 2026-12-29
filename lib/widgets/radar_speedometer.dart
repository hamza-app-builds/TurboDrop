import 'dart:math';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../core/themes.dart';

/// Animated 5GHz Radar showing nearby TurboDrop, iOS, PC, and LocalSend peers.
class TurboRadarWidget extends StatefulWidget {
  const TurboRadarWidget({
    super.key,
    required this.theme,
    required this.peers,
    required this.selectedPeerId,
    required this.onSelectPeer,
    required this.isHyperTurbo,
  });

  final TurboThemeSpec theme;
  final List<PeerDevice> peers;
  final String? selectedPeerId;
  final ValueChanged<String> onSelectPeer;
  final bool isHyperTurbo;

  @override
  State<TurboRadarWidget> createState() => _TurboRadarWidgetState();
}

class _TurboRadarWidgetState extends State<TurboRadarWidget>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;

  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2600),
    )..repeat();
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  IconData _platformIcon(DevicePlatformKind kind) => switch (kind) {
    DevicePlatformKind.android => Icons.phone_android_rounded,
    DevicePlatformKind.ios => Icons.phone_iphone_rounded,
    DevicePlatformKind.windows => Icons.desktop_windows_rounded,
    DevicePlatformKind.macos => Icons.laptop_mac_rounded,
    DevicePlatformKind.linux => Icons.computer_rounded,
    DevicePlatformKind.web => Icons.language_rounded,
  };

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 230,
      width: double.infinity,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final center = Offset(
            constraints.maxWidth / 2,
            constraints.maxHeight / 2,
          );
          final radius = min(constraints.maxWidth, constraints.maxHeight) * 0.42;

          return Stack(
            children: [
              Positioned.fill(
                child: AnimatedBuilder(
                  animation: _pulse,
                  builder: (_, _) => CustomPaint(
                    painter: _RadarPainter(
                      progress: _pulse.value,
                      primary: widget.theme.primary,
                      secondary: widget.theme.secondary,
                      isHyperTurbo: widget.isHyperTurbo,
                    ),
                  ),
                ),
              ),
              // Center device hub
              Positioned(
                left: center.dx - 32,
                top: center.dy - 32,
                child: Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: widget.theme.heroGradient,
                    boxShadow: [
                      BoxShadow(
                        color: widget.theme.primary.withValues(alpha: 0.45),
                        blurRadius: 20,
                        spreadRadius: 2,
                      ),
                    ],
                  ),
                  child: const Icon(
                    Icons.bolt_rounded,
                    color: Colors.white,
                    size: 32,
                  ),
                ),
              ),
              // Orbiting peers
              for (var i = 0; i < widget.peers.length && i < 6; i++)
                _buildPeerNode(widget.peers[i], i, center, radius),
            ],
          );
        },
      ),
    );
  }

  Widget _buildPeerNode(
    PeerDevice peer,
    int index,
    Offset center,
    double radius,
  ) {
    final angle = (index * (2 * pi / max(widget.peers.length, 1))) - pi / 3;
    final dx = center.dx + cos(angle) * radius * 0.92;
    final dy = center.dy + sin(angle) * radius * 0.78;
    final isSelected = peer.id == widget.selectedPeerId;

    return Positioned(
      left: dx - 44,
      top: dy - 26,
      child: GestureDetector(
        onTap: () => widget.onSelectPeer(peer.id),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          width: 88,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          decoration: BoxDecoration(
            color: isSelected
                ? widget.theme.primary.withValues(alpha: 0.22)
                : widget.theme.surfaceElevated.withValues(alpha: 0.95),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: isSelected ? widget.theme.primary : widget.theme.border,
              width: isSelected ? 1.8 : 1,
            ),
            boxShadow: isSelected
                ? [
                    BoxShadow(
                      color: widget.theme.primary.withValues(alpha: 0.35),
                      blurRadius: 12,
                    ),
                  ]
                : null,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    _platformIcon(peer.platform),
                    size: 16,
                    color: isSelected
                        ? widget.theme.primary
                        : widget.theme.textPrimary,
                  ),
                  if (peer.isTrusted) ...[
                    const SizedBox(width: 3),
                    Icon(
                      Icons.verified_rounded,
                      size: 12,
                      color: widget.theme.success,
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 2),
              Text(
                peer.name.split(' ').first,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: widget.theme.textPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RadarPainter extends CustomPainter {
  _RadarPainter({
    required this.progress,
    required this.primary,
    required this.secondary,
    required this.isHyperTurbo,
  });

  final double progress;
  final Color primary;
  final Color secondary;
  final bool isHyperTurbo;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final maxR = min(size.width, size.height) * 0.46;

    // Static concentric rings
    for (var i = 1; i <= 3; i++) {
      final r = maxR * (i / 3);
      canvas.drawCircle(
        center,
        r,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1
          ..color = primary.withValues(alpha: 0.16),
      );
    }

    // Expanding pulse waves
    for (var w = 0; w < 2; w++) {
      final p = (progress + w * 0.5) % 1.0;
      canvas.drawCircle(
        center,
        maxR * p,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = isHyperTurbo ? 2.4 : 1.5
          ..color = Color.lerp(primary, secondary, p)!
              .withValues(alpha: (1.0 - p) * 0.55),
      );
    }

    // Sweep arc
    final sweepAngle = progress * 2 * pi;
    final sweepPaint = Paint()
      ..shader = SweepGradient(
        startAngle: sweepAngle,
        endAngle: sweepAngle + pi / 2.2,
        colors: [primary.withValues(alpha: 0.22), primary.withValues(alpha: 0)],
      ).createShader(Rect.fromCircle(center: center, radius: maxR));
    canvas.drawCircle(center, maxR, sweepPaint);
  }

  @override
  bool shouldRepaint(covariant _RadarPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.primary != primary ||
      oldDelegate.isHyperTurbo != isHyperTurbo;
}

/// Hyper-Turbo Live Speedometer & Sparkline Telemetry Card.
class HyperTurboSpeedometer extends StatelessWidget {
  const HyperTurboSpeedometer({
    super.key,
    required this.theme,
    required this.speedMBps,
    required this.peakPredictedMBps,
    required this.activeStreams,
    required this.maxStreams,
    required this.history,
    required this.bandLabel,
    required this.isAr,
  });

  final TurboThemeSpec theme;
  final double speedMBps;
  final double peakPredictedMBps;
  final int activeStreams;
  final int maxStreams;
  final List<double> history;
  final String bandLabel;
  final bool isAr;

  @override
  Widget build(BuildContext context) {
    final displaySpeed = speedMBps > 0 ? speedMBps : peakPredictedMBps;
    final isLive = speedMBps > 0;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.surface,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: isLive ? theme.primary : theme.border,
          width: isLive ? 1.5 : 1,
        ),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 96,
            height: 96,
            child: CustomPaint(
              painter: _GaugePainter(
                ratio: (displaySpeed / 220.0).clamp(0.05, 1.0),
                primary: theme.primary,
                secondary: theme.secondary,
                track: theme.border,
              ),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      displaySpeed.toStringAsFixed(0),
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w900,
                        color: theme.textPrimary,
                      ),
                    ),
                    Text(
                      'MB/s',
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: theme.primary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: (isLive ? theme.success : theme.primary)
                            .withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Text(
                        isLive
                            ? (isAr ? 'بث حي نشط ⚡' : 'LIVE TRANSFER ⚡')
                            : (isAr ? 'السرعة المقدّرة' : 'EST. PEAK SPEED'),
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: isLive ? theme.success : theme.primary,
                        ),
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '${isLive ? activeStreams : maxStreams}/$maxStreams ${isAr ? "مسار تطبيقي" : "Streams"}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  bandLabel,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  height: 28,
                  width: double.infinity,
                  child: CustomPaint(
                    painter: _SparklinePainter(
                      points: history,
                      color: theme.primary,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _GaugePainter extends CustomPainter {
  _GaugePainter({
    required this.ratio,
    required this.primary,
    required this.secondary,
    required this.track,
  });

  final double ratio;
  final Color primary;
  final Color secondary;
  final Color track;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final deflated = rect.deflate(6);
    const start = pi * 0.75;
    const sweep = pi * 1.5;

    canvas.drawArc(
      deflated,
      start,
      sweep,
      false,
      Paint()
        ..color = track
        ..style = PaintingStyle.stroke
        ..strokeWidth = 8
        ..strokeCap = StrokeCap.round,
    );

    canvas.drawArc(
      deflated,
      start,
      sweep * ratio,
      false,
      Paint()
        ..shader = LinearGradient(
          colors: [primary, secondary],
        ).createShader(deflated)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 8
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _GaugePainter oldDelegate) =>
      oldDelegate.ratio != ratio || oldDelegate.primary != primary;
}

class _SparklinePainter extends CustomPainter {
  _SparklinePainter({required this.points, required this.color});

  final List<double> points;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2) return;
    final maxVal = max(points.reduce(max), 50.0);
    final path = Path();
    for (var i = 0; i < points.length; i++) {
      final x = (i / (points.length - 1)) * size.width;
      final y = size.height - ((points[i] / maxVal) * size.height);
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
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round,
    );
  }

  @override
  bool shouldRepaint(covariant _SparklinePainter oldDelegate) => true;
}
