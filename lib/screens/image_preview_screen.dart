import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/arabic_ocr_service.dart';

class ImagePreviewScreen extends StatefulWidget {
  const ImagePreviewScreen({
    super.key,
    required this.fileName,
    this.filePath,
    this.bytes,
  }) : assert(filePath != null || bytes != null);

  final String fileName;
  final String? filePath;
  final Uint8List? bytes;

  @override
  State<ImagePreviewScreen> createState() => _ImagePreviewScreenState();
}

class _ImagePreviewScreenState extends State<ImagePreviewScreen> {
  bool _recognizing = false;

  Future<void> _extractArabicText() async {
    if (_recognizing) return;
    setState(() => _recognizing = true);
    try {
      final Uint8List bytes;
      if (widget.bytes != null) {
        bytes = widget.bytes!;
      } else {
        final file = File(widget.filePath!);
        final fileSize = await file.length();
        if (fileSize > ArabicOcrService.maxImageBytes) {
          throw ArgumentError('حجم الصورة يتجاوز حد OCR البالغ 20 ميجابايت');
        }
        bytes = await file.readAsBytes();
      }
      final text = await ArabicOcrService.extractArabicText(bytes);
      if (!mounted) return;
      final result = text.trim();
      if (result.isEmpty) {
        _showMessage('لم يتم العثور على نص واضح في الصورة.');
        return;
      }
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('النص المستخرج'),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: SelectableText(
                result,
                textDirection: TextDirection.rtl,
                textAlign: TextAlign.right,
              ),
            ),
          ),
          actions: [
            TextButton.icon(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: result));
                if (dialogContext.mounted) {
                  Navigator.of(dialogContext).pop();
                }
                _showMessage('تم نسخ النص.');
              },
              icon: const Icon(Icons.copy_rounded),
              label: const Text('نسخ النص'),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('إغلاق'),
            ),
          ],
        ),
      );
    } catch (error) {
      _showMessage('تعذر استخراج النص العربي: $error');
    } finally {
      if (mounted) setState(() => _recognizing = false);
    }
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), behavior: SnackBarBehavior.floating),
    );
  }

  @override
  Widget build(BuildContext context) {
    final image = widget.filePath != null
        ? Image.file(
            File(widget.filePath!),
            fit: BoxFit.contain,
            cacheWidth: 2400,
            cacheHeight: 2400,
            errorBuilder: (_, _, _) => const Center(
              child: Text('تعذر عرض الصورة. جرّب فتحها بتطبيق خارجي.'),
            ),
          )
        : Image.memory(
            widget.bytes!,
            fit: BoxFit.contain,
            cacheWidth: 2400,
            cacheHeight: 2400,
            errorBuilder: (_, _, _) => const Center(
              child: Text('تعذر فك ترميز الصورة أو أن صيغتها غير مدعومة.'),
            ),
          );

    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.fileName,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (!kIsWeb &&
              (defaultTargetPlatform == TargetPlatform.android ||
                  defaultTargetPlatform == TargetPlatform.iOS))
            IconButton(
              tooltip: 'استخراج النص العربي',
              onPressed: _recognizing ? null : _extractArabicText,
              icon: _recognizing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.text_snippet_outlined),
            ),
        ],
      ),
      body: ColoredBox(
        color: Colors.black,
        child: Center(
          child: InteractiveViewer(
            minScale: 0.5,
            maxScale: 6,
            child: image,
          ),
        ),
      ),
    );
  }
}

const supportedImageExtensions = <String>{
  'jpg',
  'jpeg',
  'png',
  'webp',
  'gif',
  'bmp',
};

bool canOpenImageInBuiltInViewer(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot < 0 || dot == fileName.length - 1) return false;
  return supportedImageExtensions.contains(
    fileName.substring(dot + 1).toLowerCase(),
  );
}
