import 'package:material_ui/material_ui.dart';

/// Deterministic, crisp QR-style matrix widget rendered in pure Flutter
/// with zero third-party native dependencies.
class QrMatrixView extends StatelessWidget {
  const QrMatrixView({
    super.key,
    required this.data,
    this.size = 160,
    this.foregroundColor = Colors.black,
    this.backgroundColor = Colors.white,
  });

  final String data;
  final double size;
  final Color foregroundColor;
  final Color backgroundColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(16),
      ),
      child: CustomPaint(
        painter: _QrMatrixPainter(data: data, color: foregroundColor),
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
