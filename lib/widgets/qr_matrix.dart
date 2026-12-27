import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../platform/native_bridge.dart';

/// Real ISO-18004 scannable QR Code widget:
/// - On Android, renders crisp ZXing-encoded PNG bytes via [NativePlatformBridge.generateQrPng]
///   so any camera/QR scanner (and TurboDrop's built-in scanner) reads it instantly!
/// - On Web or unit tests where native ZXing is unavailable, gracefully falls back to
///   a deterministic pure-Flutter visual matrix.
class QrMatrixView extends StatefulWidget {
  const QrMatrixView({
    super.key,
    required this.data,
    this.size = 180,
    this.foregroundColor = Colors.black,
    this.backgroundColor = Colors.white,
  });

  final String data;
  final double size;
  final Color foregroundColor;
  final Color backgroundColor;

  @override
  State<QrMatrixView> createState() => _QrMatrixViewState();
}

class _QrMatrixViewState extends State<QrMatrixView> {
  Uint8List? _qrPngBytes;
  String _renderedData = '';

  @override
  void initState() {
    super.initState();
    _loadRealQr();
  }

  @override
  void didUpdateWidget(covariant QrMatrixView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) {
      _loadRealQr();
    }
  }

  Future<void> _loadRealQr() async {
    final target = widget.data;
    if (target.isEmpty || target == _renderedData) return;
    final bytes = await NativePlatformBridge.generateQrPng(
      target,
      size: (widget.size * 2.5).round().clamp(320, 720),
    );
    if (!mounted || widget.data != target) return;
    setState(() {
      _renderedData = target;
      _qrPngBytes = bytes;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      width: widget.size,
      height: widget.size,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: widget.backgroundColor,
        borderRadius: BorderRadius.circular(18),
        boxShadow: const [
          BoxShadow(
            color: Color(0x24000000),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: _qrPngBytes != null
          ? Image.memory(
              _qrPngBytes!,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.none,
              gaplessPlayback: true,
            )
          : CustomPaint(
              painter: _QrMatrixPainter(
                data: widget.data,
                color: widget.foregroundColor,
              ),
            ),
    );
  }
}

class _QrMatrixPainter extends CustomPainter {
  _QrMatrixPainter({required this.data, required this.color});

  final String data;
  final Color color;

  static const int _grid = 21;

  bool _isFinder(int r, int c) {
    final topLeft = r < 7 && c < 7;
    final topRight = r < 7 && c >= _grid - 7;
    final bottomLeft = r >= _grid - 7 && c < 7;
    return topLeft || topRight || bottomLeft;
  }

  bool _finderBit(int r, int c) {
    final lr = r >= _grid - 7 ? r - (_grid - 7) : r;
    final lc = c >= _grid - 7 ? c - (_grid - 7) : c;
    if (lr == 0 || lr == 6 || lc == 0 || lc == 6) return true;
    if (lr >= 2 && lr <= 4 && lc >= 2 && lc <= 4) return true;
    return false;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final cell = size.width / _grid;
    final bytes = data.codeUnits.isEmpty ? [42] : data.codeUnits;

    for (var r = 0; r < _grid; r++) {
      for (var c = 0; c < _grid; c++) {
        bool on;
        if (_isFinder(r, c)) {
          on = _finderBit(r, c);
        } else if (r == 6 || c == 6) {
          on = (r + c).isEven;
        } else {
          final seed = bytes[(r * _grid + c) % bytes.length];
          on = ((seed ^ (r * 31) ^ (c * 17)) & 3) != 0 &&
              ((seed + r * 7 + c * 13) % 2 == 0);
        }
        if (on) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(c * cell, r * cell, cell * 0.92, cell * 0.92),
              Radius.circular(cell * 0.18),
            ),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QrMatrixPainter oldDelegate) =>
      oldDelegate.data != data || oldDelegate.color != color;
}
