import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../platform/native_bridge.dart';

/// Real ISO-18004 QR code widget.
///
/// Only ZXing-rendered PNG bytes are ever displayed. There is deliberately
/// no decorative fallback matrix: a fake QR that no camera can read is
/// worse than an honest loading/retry state.
class QrMatrixView extends StatefulWidget {
  const QrMatrixView({
    super.key,
    required this.data,
    this.size = 240,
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
  bool _loading = false;
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    _loadRealQr();
  }

  @override
  void didUpdateWidget(covariant QrMatrixView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) {
      _retryTimer?.cancel();
      _loadRealQr();
    }
  }

  @override
  void dispose() {
    _retryTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadRealQr() async {
    final target = widget.data;
    if (target.isEmpty || target == _renderedData || _loading) return;
    _loading = true;
    final bytes = await NativePlatformBridge.generateQrPng(
      target,
      size: (widget.size * 3).round().clamp(640, 1024),
    );
    _loading = false;
    if (!mounted || widget.data != target) return;
    if (bytes == null) {
      // Do not mark this payload rendered and do not show a fake matrix;
      // retry shortly in case the native channel was not ready yet.
      _retryTimer?.cancel();
      _retryTimer = Timer(const Duration(seconds: 1), _loadRealQr);
      setState(() {});
      return;
    }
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
      padding: const EdgeInsets.all(12),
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
      child: _qrPngBytes != null && _renderedData == widget.data
          ? Image.memory(
              _qrPngBytes!,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.none,
              gaplessPlayback: true,
            )
          : Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(color: Colors.black),
                  const SizedBox(height: 12),
                  Text(
                    'جاري تجهيز باركود حقيقي...',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: widget.foregroundColor,
                      fontWeight: FontWeight.w800,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}
