import 'package:material_ui/material_ui.dart';

Widget buildFileThumbnailImpl(
  String path, {
  double size = 56,
  IconData fallbackIcon = Icons.image_rounded,
  Color? color,
}) {
  return Icon(fallbackIcon, size: size * 0.52, color: color);
}
