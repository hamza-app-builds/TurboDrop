import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

class ImagePreviewScreen extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final image = filePath != null
        ? Image.file(
            File(filePath!),
            fit: BoxFit.contain,
            cacheWidth: 2400,
            cacheHeight: 2400,
            errorBuilder: (_, _, _) => const Center(
              child: Text('تعذر عرض الصورة. جرّب فتحها بتطبيق خارجي.'),
            ),
          )
        : Image.memory(
            bytes!,
            fit: BoxFit.contain,
            cacheWidth: 2400,
            cacheHeight: 2400,
            errorBuilder: (_, _, _) => const Center(
              child: Text('تعذر فك ترميز الصورة أو أن صيغتها غير مدعومة.'),
            ),
          );

    return Scaffold(
      appBar: AppBar(
        title: Text(fileName, maxLines: 1, overflow: TextOverflow.ellipsis),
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
