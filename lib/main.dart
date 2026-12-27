import 'package:material_ui/material_ui.dart';
import 'package:document_viewer_plus/document_viewer_plus.dart';

import 'core/l10n.dart';
import 'core/models.dart';
import 'core/themes.dart';
import 'screens/ai_studio_screen.dart';
import 'screens/home_transfer_screen.dart';
import 'screens/file_center_screen.dart';
import 'screens/phone_clone_screen.dart';
import 'screens/settings_screen.dart';
import 'screens/vault_remote_screen.dart';
import 'state/app_controller.dart';
import 'widgets/file_actions_sheet.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  DocumentRenderer.configure(
    const DocumentRendererConfig(
      maxDocumentBytes: 100 * 1024 * 1024,
      memoryCacheBytes: 16 * 1024 * 1024,
      diskCacheBytes: 0,
      maxConcurrentRenders: 2,
    ),
  );
  runApp(const TurboDropApp());
}

class TurboDropApp extends StatefulWidget {
  const TurboDropApp({super.key});

  @override
  State<TurboDropApp> createState() => _TurboDropAppState();
}

class _TurboDropAppState extends State<TurboDropApp> {
  final AppController _controller = AppController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final themeSpec = _controller.themeSpec;
        final isRtl = _controller.lang == AppLang.ar;

        return MaterialApp(
          debugShowCheckedModeBanner: false,
          title: 'TurboDrop — تربو دروب',
          theme: themeSpec.toThemeData(),
          builder: (context, child) {
            return Directionality(
              textDirection: isRtl ? TextDirection.rtl : TextDirection.ltr,
              child: child ?? const SizedBox.shrink(),
            );
          },
          home: TurboDropShell(controller: _controller),
        );
      },
    );
  }
}

class TurboDropShell extends StatefulWidget {
  const TurboDropShell({super.key, required this.controller});

  final AppController controller;

  @override
  State<TurboDropShell> createState() => _TurboDropShellState();
}

class _TurboDropShellState extends State<TurboDropShell> {
  int _tabIndex = 0;

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final s = c.s;
    final theme = c.themeSpec;
    final isWide = MediaQuery.of(context).size.width >= 820;
    final topTx = c.activeTopTransfer;

    final pages = [
      HomeTransferScreen(controller: c),
      PhoneCloneScreen(controller: c),
      AiStudioScreen(controller: c),
      VaultRemoteScreen(controller: c),
      FileCenterScreen(controller: c),
      SettingsScreen(controller: c),
    ];

    final navItems = [
      (Icons.bolt_rounded, s.navTransfer),
      (Icons.phonelink_setup_rounded, s.navClone),
      (Icons.psychology_rounded, s.navAi),
      (Icons.shield_rounded, s.navVault),
      (Icons.folder_special_rounded, s.t('ملفاتي', 'Files')),
      (Icons.tune_rounded, s.navSettings),
    ];

    final mainContent = IndexedStack(index: _tabIndex, children: pages);

    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                gradient: theme.heroGradient,
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(
                Icons.bolt_rounded,
                color: Colors.white,
                size: 20,
              ),
            ),
            const SizedBox(width: 10),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      s.appTitle,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w900,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        gradient: theme.heroGradient,
                        borderRadius: BorderRadius.circular(99),
                      ),
                      child: Text(
                        c.edition.isUltra ? 'ULTRA' : 'LITE',
                        style: const TextStyle(
                          fontSize: 9,
                          fontWeight: FontWeight.w900,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
                Text(
                  s.t(
                    'صفر إعلانات • 5GHz Hyper-Turbo',
                    'Zero Ads • 5GHz Hyper-Turbo',
                  ),
                  style: TextStyle(fontSize: 10, color: theme.textSecondary),
                ),
              ],
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: s.t('تبديل الثيم (5 ثيمات)', 'Cycle Theme (5 Themes)'),
            onPressed: () {
              final all = TurboThemeId.values;
              final next = all[(all.indexOf(c.themeId) + 1) % all.length];
              c.setTheme(next);
            },
            icon: Icon(Icons.palette_outlined, color: theme.primary),
          ),
          TextButton(
            onPressed: c.toggleLanguage,
            child: Text(
              c.lang == AppLang.ar ? 'EN' : 'عربي',
              style: TextStyle(
                fontWeight: FontWeight.w900,
                color: theme.primary,
              ),
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: Column(
        children: [
          // PINNED REAL-TIME TOP TRANSFER PROGRESS BAR (Visible on EVERY tab!)
          if (topTx != null)
            InkWell(
              onTap: topTx.completed
                  ? () {
                      final matched = c.transfers.cast<TransferItem?>().firstWhere(
                        (t) =>
                            t != null &&
                            (t.id == topTx.transferId ||
                                t.fileName == topTx.fileName),
                        orElse: () => null,
                      );
                      if (matched != null) {
                        showTransferredFileActionsSheet(
                          context: context,
                          controller: c,
                          tx: matched,
                        );
                      }
                    }
                  : null,
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: theme.surfaceElevated,
                  border: Border(
                    bottom: BorderSide(
                      color: topTx.failed
                          ? theme.danger
                          : topTx.completed
                          ? theme.success
                          : theme.primary,
                      width: 1.5,
                    ),
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          topTx.failed
                              ? Icons.error_outline_rounded
                              : topTx.completed
                              ? Icons.check_circle_rounded
                              : (topTx.isOutgoing
                                    ? Icons.upload_rounded
                                    : Icons.download_rounded),
                          size: 18,
                          color: topTx.failed
                              ? theme.danger
                              : topTx.completed
                              ? theme.success
                              : theme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '${topTx.isOutgoing ? s.t("⬆️ إرسال", "⬆️ Sending") : s.t("⬇️ استقبال", "⬇️ Receiving")}: ${topTx.fileName}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: theme.textPrimary,
                            ),
                          ),
                        ),
                        Text(
                          topTx.completed
                              ? s.t('اضغط للفتح 👆', 'Tap to Open 👆')
                              : '${(topTx.progress * 100).toStringAsFixed(0)}%',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w900,
                            color: topTx.completed
                                ? theme.success
                                : theme.primary,
                          ),
                        ),
                        if (topTx.completed || topTx.failed)
                          IconButton(
                            onPressed: c.dismissTopTransferBar,
                            icon: Icon(
                              Icons.close,
                              size: 16,
                              color: theme.textSecondary,
                            ),
                            visualDensity: VisualDensity.compact,
                          ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(99),
                      child: LinearProgressIndicator(
                        value: topTx.progress,
                        minHeight: 6,
                        color: topTx.failed
                            ? theme.danger
                            : topTx.completed
                            ? theme.success
                            : theme.primary,
                        backgroundColor: theme.background,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${formatBytes(topTx.transferredBytes)} / ${formatBytes(topTx.totalBytes)} • ⚡ ${topTx.speedMBps.toStringAsFixed(1)} MB/s • ${topTx.peerName}',
                      style: TextStyle(
                        fontSize: 10,
                        color: theme.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
            ),

          Expanded(
            child: isWide
                ? Row(
                    children: [
                      NavigationRail(
                        backgroundColor: theme.surface,
                        selectedIndex: _tabIndex,
                        onDestinationSelected: (i) =>
                            setState(() => _tabIndex = i),
                        labelType: NavigationRailLabelType.all,
                        indicatorColor: theme.primary.withValues(alpha: 0.18),
                        destinations: [
                          for (final item in navItems)
                            NavigationRailDestination(
                              icon: Icon(item.$1),
                              label: Text(item.$2),
                            ),
                        ],
                      ),
                      Expanded(
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 960),
                            child: mainContent,
                          ),
                        ),
                      ),
                    ],
                  )
                : mainContent,
          ),
        ],
      ),
      bottomNavigationBar: isWide
          ? null
          : NavigationBar(
              selectedIndex: _tabIndex,
              onDestinationSelected: (i) => setState(() => _tabIndex = i),
              destinations: [
                for (final item in navItems)
                  NavigationDestination(icon: Icon(item.$1), label: item.$2),
              ],
            ),
    );
  }
}
