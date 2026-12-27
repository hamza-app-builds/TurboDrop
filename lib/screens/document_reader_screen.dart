import 'dart:typed_data';

import 'package:document_viewer_plus/document_viewer_plus.dart';
import 'package:material_ui/material_ui.dart';

class DocumentReaderScreen extends StatelessWidget {
  const DocumentReaderScreen({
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
    final toolbar = DocumentToolbarOptions(
      title: fileName,
      showZoom: true,
      showSearch: true,
      showSummary: false,
      showOutline: true,
      showShare: true,
      showPrint: true,
    );

    return Scaffold(
      appBar: AppBar(title: Text(fileName, maxLines: 1, overflow: TextOverflow.ellipsis)),
      body: filePath != null
          ? DocumentViewer.file(path: filePath!, toolbar: toolbar)
          : DocumentViewer.bytes(bytes: bytes!, name: fileName, toolbar: toolbar),
    );
  }
}

const supportedDocumentExtensions = <String>{
  'pdf',
  'doc',
  'docx',
  'ppt',
  'pptx',
  'xls',
  'xlsx',
  'csv',
  'txt',
  'md',
  'tsv',
  'log',
};

bool canOpenInBuiltInDocumentReader(String fileName) {
  final dot = fileName.lastIndexOf('.');
  if (dot < 0 || dot == fileName.length - 1) return false;
  return supportedDocumentExtensions.contains(
    fileName.substring(dot + 1).toLowerCase(),
  );
}
