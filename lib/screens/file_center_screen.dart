import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../engine/archive_manager.dart';
import '../state/app_controller.dart';
import 'document_reader_screen.dart';
import 'image_preview_screen.dart';

class FileCenterScreen extends StatefulWidget {
  const FileCenterScreen({super.key, required this.controller});

  final AppController controller;

  @override
  State<FileCenterScreen> createState() => _FileCenterScreenState();
}

class _FileCenterScreenState extends State<FileCenterScreen> {
  bool _busy = false;
  String? _status;

  Future<void> _openFile() async {
    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: {
        ...supportedDocumentExtensions,
        ...supportedImageExtensions,
      }.toList(),
    );
    if (file == null || !mounted) return;
    final fileLength = file.lengthSync() ?? await file.length();
    if (fileLength != null && fileLength > 100 * 1024 * 1024) {
      _showMessage('الحد الأقصى لفتح الملف داخل المعاينة هو 100 ميجابايت.');
      return;
    }

    try {
      final path = file.path;
      final bytes = path == null || kIsWeb ? await file.readAsBytes() : null;
      if (!mounted) return;
      final isImage = canOpenImageInBuiltInViewer(file.name);
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => isImage
              ? ImagePreviewScreen(
                  fileName: file.name,
                  filePath: bytes == null ? path : null,
                  bytes: bytes,
                )
              : DocumentReaderScreen(
                  fileName: file.name,
                  filePath: bytes == null ? path : null,
                  bytes: bytes,
                ),
        ),
      );
    } catch (error) {
      _showMessage('تعذر فتح المستند: $error');
    }
  }

  Future<void> _smartLibrarySearch() async {
    final input = TextEditingController();
    final query = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('بحث ذكي محلي'),
        content: TextField(
          controller: input,
          decoration: const InputDecoration(
            hintText: 'صور الساحل / فرح محمد / عيد ميلاد مازن',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, input.text),
            child: const Text('ابحث'),
          ),
        ],
      ),
    );
    if (query == null || query.trim().isEmpty || !mounted) return;
    final hits = widget.controller.searchLibrary(query.trim());
    final cleanup = widget.controller.libraryCleanupPlan();
    setState(() {
      _status = hits.isEmpty
          ? 'لا نتائج لـ«$query» في المكتبة المفهرسة.'
          : 'وجدت ${hits.length} نتيجة: '
              '${hits.take(5).map((h) => h.item.displayTitle).join('، ')}'
              '\nخريطة التخزين: ${cleanup.storageMap.totalBytes} بايت مفهرسة.';
    });
  }

  Future<void> _createZip() async {
    if (kIsWeb) {
      _showMessage('إنشاء الأرشيفات من المتصفح قيد استكمال تكامل الحفظ.');
      return;
    }
    final files = await FilePicker.pickFiles(type: FileType.any);
    if (files.isEmpty || !mounted) return;
    final paths = files.map((file) => file.path).whereType<String>().toList();
    if (paths.isEmpty) {
      _showMessage('تعذر الحصول على مسارات الملفات المحددة.');
      return;
    }

    setState(() {
      _busy = true;
      _status = 'جاري إنشاء ملف ZIP...';
    });
    try {
      final output = await ArchiveManagerService.createZip(
        sourcePaths: paths,
        destinationDirectory: widget.controller.destinationFolder,
      );
      if (!mounted) return;
      setState(() => _status = 'تم إنشاء الأرشيف: $output');
      _showMessage('تم إنشاء ملف ZIP بنجاح.');
    } catch (error) {
      _showMessage('فشل إنشاء ZIP: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<String?> _askPassword() async {
    final input = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('كلمة مرور الأرشيف (اختياري)'),
        content: TextField(
          controller: input,
          obscureText: true,
          decoration: const InputDecoration(
            hintText: 'اتركه فارغاً إذا لم يكن الأرشيف محمياً',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, input.text),
            child: const Text('متابعة'),
          ),
        ],
      ),
    );
    input.dispose();
    if (result == null || result.isEmpty) return null;
    return result;
  }

  Future<void> _extractArchive() async {
    if (kIsWeb) {
      _showMessage('فك الأرشيفات من المتصفح قيد استكمال تكامل الحفظ.');
      return;
    }
    final file = await FilePicker.pickFile(
      type: FileType.custom,
      allowedExtensions: ['zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz', 'zst'],
    );
    if (file == null || !mounted) return;
    final path = file.path;
    if (path == null) {
      _showMessage('تعذر الوصول إلى مسار الأرشيف على هذا الجهاز.');
      return;
    }

    final password = await _askPassword();
    if (!mounted) return;

    setState(() {
      _busy = true;
      _status = 'جاري فحص محتويات الأرشيف...';
    });
    try {
      final entries = await ArchiveManagerService.listArchive(
        path,
        password: password,
      );
      if (!mounted) return;
      final proceed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text('محتويات ${file.name}'),
          content: SizedBox(
            width: double.maxFinite,
            height: 320,
            child: entries.isEmpty
                ? const Center(child: Text('الأرشيف فارغ.'))
                : ListView.builder(
                    itemCount: entries.length,
                    itemBuilder: (_, index) {
                      final entry = entries[index];
                      return ListTile(
                        dense: true,
                        leading: Icon(
                          entry.isDirectory
                              ? Icons.folder_outlined
                              : Icons.insert_drive_file_outlined,
                        ),
                        title: Text(
                          entry.path,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          entry.isDirectory
                              ? 'مجلد'
                              : formatBytes(entry.sizeBytes),
                        ),
                        trailing: entry.isEncrypted
                            ? const Icon(Icons.lock_outline_rounded)
                            : null,
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('فك الضغط'),
            ),
          ],
        ),
      );
      if (proceed != true || !mounted) return;

      final extracted = await ArchiveManagerService.extractArchive(
        archivePath: path,
        destinationDirectory: widget.controller.destinationFolder,
        password: password,
      );
      if (!mounted) return;
      setState(() => _status = 'تم استخراج $extracted ملف.');
      _showMessage('اكتمل فك الضغط. الملفات في مجلد التنزيلات الخاص بـ TurboDrop.');
    } catch (error) {
      _showMessage('تعذر فك الأرشيف: $error');
    } finally {
      if (mounted) setState(() => _busy = false);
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
    final theme = widget.controller.themeSpec;
    final s = widget.controller.s;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            gradient: theme.heroGradient,
            borderRadius: BorderRadius.circular(22),
          ),
          child: Row(
            children: [
              const Icon(Icons.folder_special_rounded, color: Colors.white, size: 34),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      s.t('مركز الملفات', 'File Center'),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    Text(
                      s.t('قارئ مستندات وأدوات ضغط وفك ضغط', 'Built-in reader and archive tools'),
                      style: const TextStyle(color: Colors.white70, fontSize: 11),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        _ToolCard(
          theme: theme,
          icon: Icons.menu_book_rounded,
          title: s.t('قارئ المستندات المدمج', 'Built-in document reader'),
          description: s.t(
            'PDF وWord وExcel وPowerPoint والصور وCSV والنصوص وMarkdown، مع البحث والتكبير والنسخ.',
            'PDF, Word, Excel, PowerPoint, images, CSV, text and Markdown with search, zoom and copy.',
          ),
          actionLabel: s.t('اختيار مستند وفتحه', 'Choose and open document'),
          onTap: _busy ? null : _openFile,
        ),
        const SizedBox(height: 10),
        _ToolCard(
          theme: theme,
          icon: Icons.archive_rounded,
          title: s.t('إنشاء ملف ZIP', 'Create ZIP archive'),
          description: s.t(
            'ضغط عدة ملفات في أرشيف واحد. الملفات تُقرأ بالتدفق لتقليل استهلاك الذاكرة.',
            'Combine multiple files into one archive using streamed file reads.',
          ),
          actionLabel: s.t('اختيار ملفات للضغط', 'Choose files to compress'),
          onTap: _busy ? null : _createZip,
        ),
        const SizedBox(height: 10),
        _ToolCard(
          theme: theme,
          icon: Icons.unarchive_rounded,
          title: s.t('فك ضغط ZIP وRAR و7z', 'Extract ZIP, RAR and 7z'),
          description: s.t(
            'عرض المحتويات أولاً، دعم كلمة المرور عند توفرها، ومنع المسارات الخطرة والكتابة فوق الملفات.',
            'Preview entries first, support passwords where available, block unsafe paths and avoid overwrites.',
          ),
          actionLabel: s.t('اختيار أرشيف وفك ضغطه', 'Choose archive and extract'),
          onTap: _busy ? null : _extractArchive,
        ),
        const SizedBox(height: 10),
        _ToolCard(
          theme: theme,
          icon: Icons.auto_awesome_rounded,
          title: s.t('مكتبة ذكية محلية', 'Local smart library'),
          description:
              '${widget.controller.libraryItems.length} '
              '${s.t('عنصر مفهرس', 'indexed item(s)')} • '
              '${widget.controller.libraryCapabilityReportAr}',
          actionLabel: s.t('بحث ذكي (مثال: صور الساحل)',
              'Smart search (e.g. beach photos)'),
          onTap: _busy ? null : _smartLibrarySearch,
        ),
        const SizedBox(height: 12),
        if (_busy) const LinearProgressIndicator(),
        if (_status != null) ...[
          const SizedBox(height: 8),
          Text(_status!, style: TextStyle(color: theme.textSecondary, fontSize: 11)),
        ],
        const SizedBox(height: 8),
        Text(
          s.t(
            'ملاحظة: إنشاء RAR غير مدعوم؛ يمكن فك RAR فقط. بعض صيغ المستندات القديمة أو التالفة قد تحتاج تطبيقاً خارجياً.',
            'Note: RAR creation is not supported; RAR extraction is supported. Some legacy or damaged documents may require an external app.',
          ),
          style: TextStyle(color: theme.textSecondary, fontSize: 10.5),
        ),
      ],
    );
  }
}

class _ToolCard extends StatelessWidget {
  const _ToolCard({
    required this.theme,
    required this.icon,
    required this.title,
    required this.description,
    required this.actionLabel,
    required this.onTap,
  });

  final dynamic theme;
  final IconData icon;
  final String title;
  final String description;
  final String actionLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.surface,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: theme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: theme.primary, size: 24),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: theme.textPrimary,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          Text(description, style: TextStyle(color: theme.textSecondary, fontSize: 11)),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: onTap,
              icon: const Icon(Icons.folder_open_rounded),
              label: Text(actionLabel),
            ),
          ),
        ],
      ),
    );
  }
}
