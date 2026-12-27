import 'package:material_ui/material_ui.dart';

import 'file_thumb_web.dart'
    if (dart.library.io) 'file_thumb_io.dart'
    as impl;

Widget buildFileThumbnail(String path, {double size = 56, IconData fallbackIcon = Icons.image_rounded, Color? color}) =>
    impl.buildFileThumbnailImpl(path, size: size, fallbackIcon: fallbackIcon, color: color);
