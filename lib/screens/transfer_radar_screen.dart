import 'package:material_ui/material_ui.dart';

import '../core/models.dart';
import '../platform/native_bridge.dart';
import '../state/app_controller.dart';
import '../widgets/qr_matrix.dart';
import '../widgets/radar_speedometer.dart';
import 'file_browser_screen.dart';

enum TransferRadarMode { send, receive }

/// Full-screen LIVE 5GHz Send & Receive Radar:
/// - [TransferRadarMode.receive]: Activates Receive Beacon (`readyToReceive: true`),
///   scans LAN for nearby senders, lets user pick or create Save Folder / enable
///   Direct-to-Vault, displays real LAN IP & QR Code, and shows live receive progress!
/// - [TransferRadarMode.send]: Actively scans LAN (UDP + HTTP /24 subnet sweep)
///   for REAL devices ready to receive, allows 1-tap pairing & real byte-by-byte
///   file transfer, OR instant direct IP pairing / Web Drop QR fallback!
class TransferRadarScreen extends StatefulWidget {
  const TransferRadarScreen({
    super.key,
    required this.controller,
    required this.mode,
    this.filesToSend = const [],
    this.vaultToVault = false,
  });

  final AppController controller;
  final TransferRadarMode mode;
  final List<DeviceFileEntry> filesToSend;
  final bool vaultToVault;

  @override
  State<TransferRadarScreen> createState() => _TransferRadarScreenState();
}

class _TransferRadarScreenState extends State<TransferRadarScreen> {
  final TextEditingController _ipController = TextEditingController();
  bool _sendingNow = false;
  String? _statusNote;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (widget.mode == TransferRadarMode.receive) {
        widget.controller.startReceiveRadar();
      } else {
        widget.controller.stageSelectedFilesForWebDrop(widget.filesToSend);
        widget.controller.scanRadar();
      }
    });
  }

  @override
  void dispose() {
    _ipController.dispose();
    if (widget.mode == TransferRadarMode.receive) {
      widget.controller.stopReceiveRadar();
    }
    super.dispose();
  }

  Future<void> _sendToPeer(PeerDevice peer) async {
    if (_sendingNow || widget.filesToSend.isEmpty) return;
    setState(() {
      _sendingNow = true;
      _statusNote = widget.controller.s.t(
        '⚡ جاري إرسال ${widget.filesToSend.length} ملف حقيقي إلى ${peer.name}...',
        '⚡ Sending ${widget.filesToSend.length} real file(s) to ${peer.name}...',
      );
    });
    final sentCount = await widget.controller.sendFilesToPeer(
      peer: peer,
      files: widget.filesToSend,
      vaultToVault: widget.vaultToVault,
    );
    if (mounted) {
      setState(() {
        _sendingNow = false;
        _statusNote = sentCount == widget.filesToSend.length
            ? widget.controller.s.t(
                '✅ تم إرسال $sentCount ملف بنجاح 100% إلى ${peer.name}!',
                '✅ Successfully sent $sentCount file(s) to ${peer.name}!',
              )
            : widget.controller.s.t(
                '⚠️ فشل الاتصال بالجهاز — تأكد أن الطرف الآخر فاتح شاشة «استقبال» على نفس الواي فاي أو الهوتسبوت.',
                '⚠️ Could not reach receiver — ensure they have Receive Radar open on the same Wi-Fi/Hotspot.',
              );
      });
    }
  }

  Future<void> _connectManualIp() async {
    final ip = _ipController.text.trim();
    if (ip.isEmpty) return;
    setState(() {
      _statusNote = widget.controller.s.t(
        'جاري البحث والاقتران بالعنوان $ip...',
        'Connecting to $ip...',
      );
    });
    final peer = await widget.controller.connectPeerByIp(ip);
    if (!mounted) return;
    if (peer == null) {
      setState(() {
        _statusNote = widget.controller.s.t(
          '❌ لم يتم العثور على TurboDrop على العنوان $ip — تأكد أن الجهازين على نفس الشبكة.',
          '❌ No TurboDrop device answered at $ip — verify both devices share Wi-Fi/Hotspot.',
        );
      });
      return;
    }
    setState(() {
      _statusNote = widget.controller.s.t(
        '✅ تم الاقتران بجهاز ${peer.name} (${peer.ip})!',
        '✅ Paired with ${peer.name} (${peer.ip})!',
      );
    });
    if (widget.mode == TransferRadarMode.send && widget.filesToSend.isNotEmpty) {
      await _sendToPeer(peer);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final c = widget.controller;
        final s = c.s;
        final theme = c.themeSpec;
        final isSend = widget.mode == TransferRadarMode.send;
        final topTx = c.activeTopTransfer;

        return Scaffold(
          appBar: AppBar(
            title: Text(
              isSend
                  ? s.t('📡 رادار الإرسال (البحث عن المستقبل)', '📡 Send Radar (Finding Receiver)')
                  : s.t('📥 رادار الاستقبال (جاهز للاقتران)', '📥 Receive Radar (Ready to Pair)'),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w900,
                color: theme.textPrimary,
              ),
            ),
            actions: [
              IconButton(
                tooltip: s.t('إعادة مسح الشبكة', 'Rescan LAN'),
                onPressed: c.isScanningPeers ? null : c.scanRadar,
                icon: c.isScanningPeers
                    ? SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: theme.primary,
                        ),
                      )
                    : Icon(Icons.refresh_rounded, color: theme.primary),
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 28),
            children: [
              // LIVE REAL TRANSFER PROGRESS BANNER AT THE VERY TOP!
              if (topTx != null) ...[
                Container(
                  padding: const EdgeInsets.all(14),
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        (topTx.failed
                                ? theme.danger
                                : topTx.completed
                                ? theme.success
                                : theme.primary)
                            .withValues(alpha: 0.22),
                        theme.surface,
                      ],
                    ),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: topTx.failed
                          ? theme.danger
                          : topTx.completed
                          ? theme.success
                          : theme.primary,
                      width: 1.6,
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            topTx.isOutgoing
                                ? Icons.upload_rounded
                                : Icons.download_rounded,
                            color: topTx.completed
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
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                                color: theme.textPrimary,
                              ),
                            ),
                          ),
                          Text(
                            '${(topTx.progress * 100).toStringAsFixed(0)}%',
                            style: TextStyle(
                              fontWeight: FontWeight.w900,
                              color: topTx.completed
                                  ? theme.success
                                  : theme.primary,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(99),
                        child: LinearProgressIndicator(
                          value: topTx.progress,
                          minHeight: 8,
                          color: topTx.failed
                              ? theme.danger
                              : topTx.completed
                              ? theme.success
                              : theme.primary,
                          backgroundColor: theme.background,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '${formatBytes(topTx.transferredBytes)} / ${formatBytes(topTx.totalBytes)} • ⚡ ${topTx.speedMBps.toStringAsFixed(1)} MB/s • ${topTx.peerName}',
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              // Summary Banner (Send files info OR Receive destination controls)
              if (isSend) ...[
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: theme.surface,
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: theme.primary.withValues(alpha: 0.5)),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        widget.vaultToVault
                            ? Icons.lock_rounded
                            : Icons.file_present_rounded,
                        color: widget.vaultToVault ? theme.accent : theme.primary,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              s.t(
                                'جاهز لإرسال ${widget.filesToSend.length} ملف حقيقي (${formatBytes(widget.filesToSend.fold(0, (a, b) => a + b.sizeBytes))})',
                                'Ready to send ${widget.filesToSend.length} real file(s) (${formatBytes(widget.filesToSend.fold(0, (a, b) => a + b.sizeBytes))})',
                              ),
                              style: TextStyle(
                                fontWeight: FontWeight.w800,
                                fontSize: 13,
                                color: theme.textPrimary,
                              ),
                            ),
                            Text(
                              widget.vaultToVault
                                  ? s.t(
                                      '🔒 وضع خزنة لخزنة: سيُحفظ مشفراً في خزنة المستقبل مباشرة',
                                      '🔒 Vault-to-Vault: encrypts straight into receiver Vault',
                                    )
                                  : s.t(
                                      'اضغط على الجهاز المستقبل من الرادار بالأسفل للبدء فوراً!',
                                      'Tap the receiver device on the Radar below to send immediately!',
                                    ),
                              style: TextStyle(
                                fontSize: 11,
                                color: theme.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ] else ...[
                // RECEIVE DESTINATION CONTROLS (Folder + Create Folder + Direct Vault)
                Material(
                  color: c.receiveDirectToVault
                      ? theme.accent.withValues(alpha: 0.16)
                      : theme.surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(18),
                    side: BorderSide(
                      color: c.receiveDirectToVault ? theme.accent : theme.border,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: SwitchListTile(
                    value: c.receiveDirectToVault,
                    activeTrackColor: theme.accent,
                    onChanged: c.setReceiveDirectToVault,
                    secondary: Icon(Icons.lock_rounded, color: theme.accent),
                    title: Text(
                      s.t(
                        '🔒 الحفظ المباشر داخل الخزنة الآمنة',
                        '🔒 Save Directly to Encrypted Stealth Vault',
                      ),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: theme.textPrimary,
                      ),
                    ),
                    subtitle: Text(
                      s.t(
                        'تشفير فوري للملفات المستلمة بدون ظهورها في المعرض',
                        'Encrypt incoming files immediately & hide from Gallery',
                      ),
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.textSecondary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: theme.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: theme.border),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.folder_rounded, color: theme.primary),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              s.t('📁 مجلد حفظ الملفات المستلمة:', '📁 Save Folder:'),
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: theme.textSecondary,
                              ),
                            ),
                            Text(
                              c.destinationFolder,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w800,
                                color: theme.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      FilledButton.tonal(
                        onPressed: () async {
                          await Navigator.of(context).push<Object?>(
                            MaterialPageRoute<Object?>(
                              builder: (_) => DeviceFileBrowserScreen(
                                controller: c,
                                mode: FileBrowserMode.pickDestinationFolder,
                              ),
                            ),
                          );
                        },
                        child: Text(
                          s.t('تغيير / مجلد جديد', 'Pick / New'),
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),

              // LIVE 5GHz RADAR WIDGET
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: theme.surface,
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: theme.primary.withValues(alpha: 0.45)),
                ),
                child: Column(
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.radar_rounded,
                          color: theme.primary,
                          size: 18,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            c.isScanningPeers
                                ? s.t(
                                    'جاري البحث الحقيقي عن الأجهزة على الواي فاي/الهوتسبوت...',
                                    'Scanning real Wi-Fi / Hotspot LAN for TurboDrop devices...',
                                  )
                                : s.t(
                                    'الأجهزة الحقيقية المكتشفة (${c.peers.length})',
                                    'Real Discovered Devices (${c.peers.length})',
                                  ),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: theme.textPrimary,
                            ),
                          ),
                        ),
                      ],
                    ),
                    TurboRadarWidget(
                      theme: theme,
                      peers: c.peers,
                      selectedPeerId: c.selectedPeer?.id,
                      onSelectPeer: (id) {
                        c.selectPeer(id);
                        if (isSend) {
                          final target = c.peers.firstWhere((p) => p.id == id);
                          _sendToPeer(target);
                        }
                      },
                      isHyperTurbo: true,
                    ),
                    if (c.peers.isEmpty)
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: theme.surfaceElevated,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Column(
                          children: [
                            Text(
                              s.t(
                                'لم يتم اكتشاف جهاز آخر بعد — تأكد من:\n1) توصيل الجهازين بنفس الواي فاي (أو فتح Hotspot على أحد الجهازين).\n2) فتح شاشة «استقبال 📥» على الجهاز المستقبل ثم اضغط «إعادة مسح».',
                                'No peer discovered yet — make sure:\n1) Both devices share the same Wi-Fi or Mobile Hotspot.\n2) Open Receive 📥 on the other phone, then tap Rescan.',
                              ),
                              style: TextStyle(
                                fontSize: 11,
                                color: theme.textSecondary,
                              ),
                            ),
                            const SizedBox(height: 8),
                            FilledButton.icon(
                              onPressed: c.isScanningPeers ? null : c.scanRadar,
                              icon: const Icon(Icons.radar_rounded, size: 16),
                              label: Text(
                                s.t('إعادة البحث الآن 🔄', 'Rescan Radar Now 🔄'),
                              ),
                            ),
                          ],
                        ),
                      )
                    else ...[
                      const Divider(),
                      for (final peer in c.peers)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          leading: CircleAvatar(
                            backgroundColor: theme.primary.withValues(alpha: 0.16),
                            child: Icon(
                              Icons.smartphone_rounded,
                              color: theme.primary,
                            ),
                          ),
                          title: Text(
                            peer.name,
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: 13,
                              color: theme.textPrimary,
                            ),
                          ),
                          subtitle: Text(
                            '${peer.ip}:${peer.port} • ${peer.protocolLabel}',
                            style: TextStyle(
                              fontSize: 11,
                              color: theme.success,
                            ),
                          ),
                          trailing: isSend
                              ? FilledButton.icon(
                                  onPressed: _sendingNow
                                      ? null
                                      : () => _sendToPeer(peer),
                                  icon: const Icon(Icons.send_rounded, size: 16),
                                  label: Text(
                                    s.t('إرسال الآن ⚡', 'Send ⚡'),
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                )
                              : Icon(
                                  Icons.check_circle_rounded,
                                  color: theme.success,
                                ),
                        ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),

              if (_statusNote != null)
                Container(
                  padding: const EdgeInsets.all(12),
                  margin: const EdgeInsets.only(bottom: 12),
                  decoration: BoxDecoration(
                    color: theme.surfaceElevated,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Text(
                    _statusNote!,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: theme.primary,
                    ),
                  ),
                ),

              // INSTANT DIRECT IP PAIRING + THIS PHONE'S IP & QR
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: theme.surface,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: theme.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      isSend
                          ? s.t(
                              '🔗 اقتران سريع فوري بعـنوان الجهاز المستقبل (IP)',
                              '🔗 Instant Direct Pair by Receiver IP',
                            )
                          : s.t(
                              '📱 عنوان جهازك الحالي للاقتران المباشر أو عبر المتصفح',
                              '📱 Your Device IP & QR for Instant Pairing / Web Drop',
                            ),
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                        color: theme.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 8),
                    if (isSend) ...[
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _ipController,
                              keyboardType: TextInputType.url,
                              decoration: InputDecoration(
                                hintText: s.t(
                                  'اكتب IP المستقبل (مثال: 192.168.1.14)',
                                  'Receiver IP (e.g. 192.168.1.14)',
                                ),
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton(
                            onPressed: _sendingNow ? null : _connectManualIp,
                            child: Text(s.t('اقتران وإرسال', 'Pair & Send')),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ],
                    Center(
                      child: Column(
                        children: [
                          QrMatrixView(data: c.webDropStatus.url, size: 136),
                          const SizedBox(height: 8),
                          SelectableText(
                            'IP: ${c.webDropStatus.localIp}  •  ${c.webDropStatus.url}',
                            style: TextStyle(
                              fontWeight: FontWeight.w900,
                              fontSize: 13,
                              color: theme.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
