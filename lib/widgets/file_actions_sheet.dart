import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../platform/native_bridge.dart';
import '../screens/file_browser_screen.dart';
import '../screens/document_reader_screen.dart';
import '../screens/image_preview_screen.dart';
import '../state/app_controller.dart';
import 'app_icon_image.dart';
import 'file_thumb.dart';

/// Opens a rich, contextual Action Sheet for any transferred file or folder:
/// - Video -> Play in Built-in TurboDrop Video Player + Open in external app
/// - Audio -> Play in Built-in TurboDrop Audio Player + Open in external app
/// - APK   -> Install APK directly (handles unknown-sources permission!)
/// - Image / Doc / Archive -> Preview / Open with Android FileProvider
/// - Every item -> Open containing folder in File Manager, Share, or Move to Stealth Vault!
Future<void> showTransferredFileActionsSheet({
  required BuildContext context,
  required AppController controller,
  required TransferItem tx,
}) async {
  final s = controller.s;
  final theme = controller.themeSpec;
  final filePath = tx.resolvedFilePath;
  final parentFolder = tx.parentFolderPath;

  void showSnack(String msg) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), behavior: SnackBarBehavior.floating),
    );
  }

  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: theme.surface,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
    ),
    builder: (ctx) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 22),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(
                  child: Container(
                    width: 42,
                    height: 4,
                    decoration: BoxDecoration(
                      color: theme.border,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                ),
                const SizedBox(height: 14),

                // File header + inline image preview when applicable
                Row(
                  children: [
                    Container(
                      width: 52,
                      height: 52,
                      decoration: BoxDecoration(
                        color: theme.primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: tx.isImage && filePath.isNotEmpty && !tx.isVaulted
                          ? buildFileThumbnail(
                              filePath,
                              size: 52,
                              fallbackIcon: Icons.image_rounded,
                              color: theme.primary,
                            )
                          : tx.isApk && filePath.isNotEmpty && !tx.isVaulted
                              ? AppIconImage(
                                  apkPath: filePath,
                                  size: 52,
                                  fallbackColor: theme.primary,
                                  borderRadius: 14,
                                )
                              : Icon(
                              tx.isVaulted
                                  ? Icons.lock_rounded
                                  : tx.isVideo
                                  ? Icons.movie_rounded
                                  : tx.isAudio
                                  ? Icons.music_note_rounded
                                  : tx.isApk
                                  ? Icons.android_rounded
                                  : Icons.insert_drive_file_rounded,
                              color: tx.isVaulted
                                  ? theme.accent
                                  : theme.primary,
                              size: 28,
                            ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tx.fileName,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w900,
                              fontSize: 14,
                              color: theme.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '${formatBytes(tx.totalBytes)} • ${tx.peerName}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: theme.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                if (filePath.isNotEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: theme.surfaceElevated,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      filePath,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.textSecondary,
                      ),
                    ),
                  ),
                const SizedBox(height: 14),

                if (tx.isVaulted) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: theme.accent.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: theme.accent.withValues(alpha: 0.5),
                      ),
                    ),
                    child: Text(
                      s.t(
                        '🔒 هذا الملف محفوظ ومشفّر داخل الخزنة الآمنة — افتح تبويب «الخزنة 🔒» لتشغيله بأمان تام.',
                        '🔒 This file is encrypted inside TurboVault — open the Vault 🔒 tab to play it privately.',
                      ),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: theme.textPrimary,
                      ),
                    ),
                  ),
                ] else ...[
                  // PRIMARY ACTION: VIDEO BUILT-IN PLAYER
                  if (tx.isVideo) ...[
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: FilledButton.icon(
                        onPressed: () async {
                          Navigator.pop(ctx);
                          final ok = await NativePlatformBridge.playBuiltInMedia(
                            filePath: filePath,
                            title: tx.fileName,
                            isAudio: false,
                          );
                          if (!ok) {
                            final extOk =
                                await NativePlatformBridge.openFileExternal(
                                  filePath,
                                );
                            if (!extOk) {
                              showSnack(
                                s.t(
                                  '⚠️ لم يتم العثور على ملف الفيديو في المسار: $filePath',
                                  '⚠️ Video file not found at: $filePath',
                                ),
                              );
                            }
                          }
                        },
                        icon: const Icon(Icons.play_circle_filled_rounded),
                        label: Text(
                          s.t(
                            '🎬 تشغيل الفيديو في المشغّل المدمج',
                            '🎬 Play in Built-in Video Player',
                          ),
                          style: const TextStyle(fontWeight: FontWeight.w900),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],

                  // PRIMARY ACTION: AUDIO BUILT-IN PLAYER
                  if (tx.isAudio) ...[
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: FilledButton.icon(
                        onPressed: () async {
                          Navigator.pop(ctx);
                          final ok = await NativePlatformBridge.playBuiltInMedia(
                            filePath: filePath,
                            title: tx.fileName,
                            isAudio: true,
                          );
                          if (!ok) {
                            await NativePlatformBridge.openFileExternal(
                              filePath,
                            );
                          }
                        },
                        icon: const Icon(Icons.music_note_rounded),
                        label: Text(
                          s.t(
                            '🎵 تشغيل الصوت في المشغّل المدمج',
                            '🎵 Play in Built-in Audio Player',
                          ),
                          style: const TextStyle(fontWeight: FontWeight.w900),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],

                  // PRIMARY ACTION: INSTALL APK
                  if (tx.isApk) ...[
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: FilledButton.icon(
                        onPressed: () async {
                          Navigator.pop(ctx);
                          final res = await NativePlatformBridge.installApk(
                            filePath,
                          );
                          if (res == 'permission_requested') {
                            showSnack(
                              s.t(
                                '⚙️ أندرويد يطلب إذن «تثبيت تطبيقات غير معروفة» لـTurboDrop لهذا الـAPK فقط، وسيؤكد التثبيت بنفسه. فعّله من الإعدادات ثم اضغط على الملف مجدداً — لا تعطّل Play Protect أو حماية الهاتف.',
                                '⚙️ Android needs the per-app install permission for this APK only and confirms the install itself. Allow it in Settings, then tap the APK again — do not turn off Play Protect or phone protection.',
                              ),
                            );
                          } else if (res != 'launched') {
                            showSnack(
                              s.t(
                                '⚠️ تعذّر فتح مثبّت التطبيقات — تأكد من وجود الملف.',
                                '⚠️ Could not launch APK installer — verify file exists.',
                              ),
                            );
                          }
                        },
                        icon: const Icon(Icons.install_mobile_rounded),
                        label: Text(
                          s.t('📦 تثبيت التطبيق الآن (Install)', '📦 Install App Now'),
                          style: const TextStyle(fontWeight: FontWeight.w900),
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],

                  // BUILT-IN IMAGE VIEWER
                  if (filePath.isNotEmpty &&
                      canOpenImageInBuiltInViewer(tx.fileName) &&
                      !tx.isVaulted)
                    _ActionTile(
                      icon: Icons.image_search_rounded,
                      color: theme.accent,
                      title: s.t(
                        '🖼️ عرض الصورة داخل TurboDrop',
                        '🖼️ View image in TurboDrop',
                      ),
                      subtitle: s.t(
                        'تكبير وتصغير وفحص الصورة محليًا',
                        'Zoom and inspect the image locally',
                      ),
                      onTap: () async {
                        Navigator.pop(ctx);
                        await Navigator.of(context).push<void>(
                          MaterialPageRoute<void>(
                            builder: (_) => ImagePreviewScreen(
                              fileName: tx.fileName,
                              filePath: filePath,
                            ),
                          ),
                        );
                      },
                    ),

                  // BUILT-IN OFFICE / PDF DOCUMENT READER
                  if (filePath.isNotEmpty &&
                      canOpenInBuiltInDocumentReader(tx.fileName))
                    _ActionTile(
                      icon: Icons.menu_book_rounded,
                      color: theme.accent,
                      title: s.t(
                        '📖 فتح في قارئ TurboDrop المدمج',
                        '📖 Open in TurboDrop Document Reader',
                      ),
                      subtitle: s.t(
                        'قراءة وبحث وتكبير ونسخ دون رفع المستند للخارج',
                        'Read, search, zoom and copy locally',
                      ),
                      onTap: () async {
                        Navigator.pop(ctx);
                        await Navigator.of(context).push<void>(
                          MaterialPageRoute<void>(
                            builder: (_) => DocumentReaderScreen(
                              fileName: tx.fileName,
                              filePath: filePath,
                            ),
                          ),
                        );
                      },
                    ),

                  // OPEN FILE WITH SYSTEM / EXTERNAL APP
                  _ActionTile(
                    icon: Icons.open_in_new_rounded,
                    color: theme.primary,
                    title: tx.isVideo || tx.isAudio
                        ? s.t(
                            '📱 فتح بتطبيق خارجي (المعرض / VLC)',
                            '📱 Open in External App (Gallery / VLC)',
                          )
                        : s.t('👁️ فتح الملف الآن', '👁️ Open File'),
                    subtitle: s.t(
                      'فتح الملف مباشرة بالتطبيق المناسب على هاتفك',
                      'Open directly with an app installed on your phone',
                    ),
                    onTap: () async {
                      Navigator.pop(ctx);
                      final ok = await NativePlatformBridge.openFileExternal(
                        filePath,
                      );
                      if (!ok) {
                        showSnack(
                          s.t(
                            '⚠️ لا يوجد تطبيق لفتح هذا النوع أو الملف غير موجود.',
                            '⚠️ No app available for this file type or file missing.',
                          ),
                        );
                      }
                    },
                  ),

                  // OPEN CONTAINING FOLDER IN IN-APP FILE MANAGER
                  if (parentFolder.isNotEmpty)
                    _ActionTile(
                      icon: Icons.folder_open_rounded,
                      color: theme.accent,
                      title: s.t(
                        '📂 فتح المجلد الحافظ للملف',
                        '📂 Open Containing Folder',
                      ),
                      subtitle: parentFolder,
                      onTap: () async {
                        Navigator.pop(ctx);
                        if (!context.mounted) return;
                        await Navigator.of(context).push<Object?>(
                          MaterialPageRoute<Object?>(
                            builder: (_) => DeviceFileBrowserScreen(
                              controller: controller,
                              mode: FileBrowserMode.sendFiles,
                              initialTabIndex: 5,
                              initialDirectory: parentFolder,
                            ),
                          ),
                        );
                      },
                    ),

                  // SHARE FILE
                  _ActionTile(
                    icon: Icons.share_rounded,
                    color: theme.success,
                    title: s.t('📤 مشاركة الملف', '📤 Share File'),
                    subtitle: s.t(
                      'إرسال عبر واتساب أو تيليجرام أو أي تطبيق آخر',
                      'Share via WhatsApp, Telegram, or any installed app',
                    ),
                    onTap: () async {
                      Navigator.pop(ctx);
                      await NativePlatformBridge.shareFileExternal(filePath);
                    },
                  ),

                  // MOVE INTO STEALTH VAULT
                  if (filePath.isNotEmpty)
                    _ActionTile(
                      icon: Icons.enhanced_encryption_rounded,
                      color: theme.secondary,
                      title: s.t(
                        '🔒 نقل وإخفاء داخل الخزنة الآمنة',
                        '🔒 Move & Hide in Stealth Vault',
                      ),
                      subtitle: s.t(
                        'تشفير الملف وإخفاؤه فوراً من الاستوديو',
                        'Encrypt file and hide immediately from public Gallery',
                      ),
                      onTap: () async {
                        Navigator.pop(ctx);
                        final imported = await controller.importFilesIntoVault(
                          [
                            DeviceFileEntry(
                              name: tx.fileName,
                              path: filePath,
                              sizeBytes: tx.totalBytes,
                              dateModifiedSec: 0,
                              mimeType: '',
                              folder: parentFolder,
                              isDirectory: false,
                            ),
                          ],
                          hideOriginalFromGallery: true,
                        );
                        showSnack(
                          imported > 0
                              ? s.t(
                                  '🔒 تم تشفير ونقل «${tx.fileName}» إلى الخزنة الآمنة!',
                                  '🔒 Encrypted & moved "${tx.fileName}" to Stealth Vault!',
                                )
                              : s.t(
                                  '⚠️ تعذّر نقل الملف للخزنة.',
                                  '⚠️ Could not import file into Vault.',
                                ),
                        );
                      },
                    ),
                ],
              ],
            ),
          ),
        ),
      );
    },
  );
}

class _ActionTile extends StatelessWidget {
  const _ActionTile({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
      leading: CircleAvatar(
        backgroundColor: color.withValues(alpha: 0.16),
        child: Icon(icon, color: color, size: 20),
      ),
      title: Text(
        title,
        style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 13),
      ),
      subtitle: Text(
        subtitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 11),
      ),
      trailing: const Icon(Icons.chevron_right_rounded, size: 18),
      onTap: onTap,
    );
  }
}
