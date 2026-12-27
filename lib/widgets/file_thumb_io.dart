import 'dart:io';
import 'package:material_ui/material_ui.dart';

Widget buildFileThumbnailImpl(
  String path, {
  double size = 56,
  IconData fallbackIcon = Icons.image_rounded,
  Color? color,
}) {
  final f = File(path);
  if (path.isEmpty || !f.existsSync()) {
    return Icon(fallbackIcon, size: size * 0.52, color: color);
  }
  return ClipRRect(
    borderRadius: BorderRadius.circular(10),
    child: Image.file(
      f,
      width: size,
      height: size,
      cacheWidth: (size * 2).round(),
      fit: BoxFit.cover,
      errorBuilder: (_, _, _) =>
          Icon(fallbackIcon, size: size * 0.52, color: color),
    ),
  );
}
