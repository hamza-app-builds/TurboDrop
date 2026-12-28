# SHAREit parity review — 2026-12-28

This is a source-backed feature comparison, not a claim that TurboDrop is already feature-equivalent. SHAREit behavior below is taken from its official Help Center. TurboDrop status is based on the current source tree and automated tests. Physical-device, cellular-usage and adversarial-network evidence remain separate acceptance requirements.

## Feature comparison

| Area | SHAREit documented behavior | TurboDrop evidence and current gap |
|---|---|---|
| Receiver-first pairing | Receiver opens Receive and displays a QR; sender discovers the receiver or scans its QR. | Receiver starts its local listener and bounded LAN discovery, and exposes a one-use QR ticket. The receiver UI keeps QR available. Hotspot fallback is offered only after the fresh discovery scan finds no peer; regression tests cover found/no-peer policy. QR ticket redemption and Safari session setup still use HTTP; identity-bound transport and MITM resistance are not proven. |
| Android ↔ iPhone | Android is the receiver for initial pairing, creates a temporary hotspot, and iPhone scans the QR and joins it; both can send after pairing. | TurboDrop has an iPhone Safari portal and Android LocalOnlyHotspot support. iPhone Personal Hotspot may require manual activation. Real iPhone/iPad device acceptance is still outstanding. |
| No mobile data / offline | SHAREit states phone-to-phone transfers work without internet or mobile data. | TurboDrop uses local LAN/SoftAP paths. This source-level design is not proof of zero cellular use; packet capture and a two-device cellular-counter test are still required. |
| Original files and folders | SHAREit documents original-quality media transfer, multi-category selection and whole-folder transfer with structure. | TurboDrop has file staging and chunked transfer paths plus byte-integrity tests. Full folder-tree and mixed-category parity still needs a dedicated acceptance matrix; do not claim identical behavior from the current tests alone. |
| Installed Android apps | SHAREit can send installed apps, including split/bundle APK packages, for manual installation on the receiver. | TurboDrop exports a `.tdapp` bundle containing available base/split APK and OBB parts. The receiver checks extracted package identity, version and signer consistency; OBB version mismatch and signer mismatch are regression-tested. This does not yet prove a sender identity is trusted independently or a complete physical install/upgrade flow. |
| Phone clone / app data | SHAREit Phone Clone documents photos, videos, music, contacts and installed app packages; it explicitly excludes app data, logins and preinstalled/system apps. | TurboDrop supports installed-app bundle export and has explicit contacts/media/migration paths. Private app databases, logins and protected app data are not claimed as clonable. |
| Interrupted transfers | SHAREit documents phone-to-phone resume from temporary partial files; its WebShare path does not resume. | TurboDrop has chunk/status and resume-related paths, but process-death/reboot and two-device reconnect acceptance remain open in the defect register. Do not equate unit/loopback tests with full SHAREit-style resume. |
| Phone ↔ computer browser | SHAREit WebShare uses a browser QR on the same local network and documents no resume after disconnect. | TurboDrop builds a Web companion and provides an iPhone Safari bridge. Browser concurrency is tied to the selected lane preference, but physical browser/device acceptance and transport security remain open. |
| Receiver storage preflight | SHAREit tells users to ensure free space before large transfers and prompts if storage runs out. | TurboDrop's receive engine checks destination free bytes and reserves headroom; resume preflight subtracts only previously verified staged bytes. Device-level low-storage and storage-full recovery tests remain required. |

## Priority gaps from the comparison

1. **Security before parity claims:** migrate QR redemption, Safari bootstrap, session metadata and file payloads to a mutually authenticated encrypted transport. Current HTTP bearer exposure prevents a secure-transfer claim.
2. **Prove offline behavior:** packet capture plus two physical devices with cellular enabled and counters sampled before/after; verify no WAN or mobile-data path is used.
3. **Prove resume:** interrupt a large transfer, kill/restart the app and reboot each device, then verify only authenticated chunks resume and final hashes match.
4. **Finish Android app migration:** verify real base/split APKs and OBB, installed signer continuity, package/version checks, storage-full behavior and explicit install consent on supported Android API levels.
5. **Complete iPhone/browser acceptance:** Android hotspot → iPhone QR → bidirectional files, background/foreground, Safari upload/download, permissions and reconnect.
6. **Keep product claims bounded:** no app-data cloning, zero-data guarantees, E2E encryption, unlimited-size promises or universal format claims without the matching evidence.

## Official SHAREit sources

- Android send/receive, QR/radar, folders, installed apps, split packages and storage guidance: https://www.ushareit.com/help/send-and-receive/
- Android ↔ iPhone pairing, hotspot, supported files and iOS limitations: https://www.ushareit.com/help/android-to-iphone/
- Phone Clone scope, contacts/apps and explicit app-data exclusions: https://www.ushareit.com/help/phone-clone/
- Interrupted phone-to-phone resume and WebShare non-resume behavior: https://www.ushareit.com/help/transfer-troubleshooting/
- Browser WebShare QR and same-network flow: https://www.ushareit.com/help/webshare-help/
