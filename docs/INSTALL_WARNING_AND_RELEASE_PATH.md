# TurboDrop install warning — cause and safe release path (2026-12-29)

Context: during Ahmed's trial, installing TurboDrop on the **second test
phone** (Samsung, Android 16, SM-X216B — not his primary OPPO Reno8 T 5G)
showed a warning to the effect that installing the app could expose the
phone to hacking/danger. This note separates the normal sideload warning
from real permission risk, and gives the release path that reduces it.
**Nobody should be told to disable Play Protect, Samsung Auto Blocker, or
any phone protection to install TurboDrop.**

## Why the warning appears (evidence)

1. **Sideloading outside a store is itself the trigger.**
   - Samsung Auto Blocker (Settings → Security and privacy → Auto Blocker)
     blocks/warns on app installs from sources other than Galaxy Store /
     Google Play, regardless of the app's permissions. On newer One UI it
     can be on by default. It overrides Android's per-app "install unknown
     apps" grant.
   - Google Play Protect scans sideloaded APKs and warns/asks to scan apps
     it has not seen, especially from a new/unknown signing certificate.
   A warning on a directly-installed APK on the Samsung test phone is
   therefore expected behaviour of the phone's protection, not by itself
   proof the app is harmful.
2. **Sensitive declarations raise scrutiny** (`android/app/src/main/AndroidManifest.xml`):
   - `MANAGE_EXTERNAL_STORAGE` (all-files access) — full-device + SD-card
     file browser.
   - `REQUEST_INSTALL_PACKAGES` — install a received APK.
   - `READ_CONTACTS` — read-only vCard export for phone clone.
   - Media/camera/nearby/Bluetooth runtime permissions.
   These are exactly the capabilities abuse/malware uses, so Play Protect,
   Auto Blocker and Play policy review all look harder. Each is now bound
   to one user-visible feature and requested **on demand only** (see below).
3. **What is NOT present** (verified in the manifest): no
   `QUERY_ALL_PACKAGES` (installed-app sender uses launcher `<queries>`
   only), no accessibility service, no SMS/call-log/overlay/background-
   location, `usesCleartextTraffic="false"` + network security config
   denying cleartext, `allowBackup="false"`, only `MainActivity` exported
   (launcher), service/QrCapture/PrivateMedia/FileProvider not exported,
   FileProvider exposes only app cache/files/external-files (no root or
   whole-storage path).
4. **Signing:** release builds already refuse to fall back to the debug key
   (`android/app/build.gradle.kts`: missing `TURBODROP_KEYSTORE_PATH`
   throws) and CI verifies the APK signer SHA-256 against the pinned
   release keystore (`.github/workflows/build-all-platforms.yml`). A trial
   APK built any other way (debug key, new key) will look like an unknown
   developer to Play Protect and cannot update over the release-signed app.

## Permission changes in this fix

Removed (no code path used them):
- `ACCESS_COARSE_LOCATION` (pre-13 Wi-Fi uses fine location only;
  Android 13+ has no location permission at all, `NEARBY_WIFI_DEVICES`
  with `neverForLocation`).
- `BLUETOOTH_SCAN`, `BLUETOOTH_ADMIN` (the system Bluetooth share sheet
  sends the APK invite; no discovery code exists).

Kept, but on-demand only with in-UI reason:
- Pairing asks **only** Nearby Devices (Android 13+) / fine location
  (≤12). Camera is asked only when the QR scanner is tapped;
  `BLUETOOTH_CONNECT` only on Bluetooth invite/enable tap; storage/media
  is no longer auto-asked by the pairing wizard.
- `requestStoragePermissions` is now media-only and never opens the
  all-files settings screen. All-files access is a separate explicit
  opt-in (`requestAllFilesAccess`) from the file browser's "Allow"
  action, so device-storage + SD-card browsing still works.
- `POST_NOTIFICATIONS` is requested when a transfer actually starts.
- `READ_CONTACTS` only for the explicit clone/vCard export;
  `REQUEST_INSTALL_PACKAGES` only on Install tap, still behind Android's
  per-app gate and the system installer confirmation.

## Safe release path (reduces the warning; never disables protection)

In our hands (code/CI):
1. Always distribute the **release-signed** APK/AAB from CI with the same
   fixed keystore; publish its SHA-256 + signer fingerprint with every
   trial build so Ahmed can verify the file on the Samsung test phone
   before installing. Never ship debug-signed builds for trials.
2. Keep the least-privilege manifest + guard test green; prepare Play
   declarations in advance: all-files access (file manager core feature),
   install-packages (user-confirmed received-APK install), contacts
   (vCard clone), foreground-service dataSync, with demo video/text.
3. Build an **AAB** for Play (`flutter build appbundle --release`) and
   keep APKs only as signed direct-download fallback with checksums.

Needs Ahmed's account/decision:
4. **Google Play Console** developer account (his identity/payment):
   internal testing track first (fast, no public review) for the OPPO +
   Samsung test phones, then closed testing, then production. Installing
   from Play removes the Auto Blocker/unknown-source block and most Play
   Protect friction. Personal accounts may have closed-testing
   tester/duration requirements before production — check the Console
   dashboard for the account's exact requirement.
5. Optionally **Galaxy Store** listing, which Auto Blocker also treats as
   an authorized source on Samsung devices.
6. Privacy policy URL + Data safety form answers (contacts/media stay
   on-device / peer-to-peer; declare exactly what the code does).

Until a store listing exists, the honest instruction for the Samsung test
phone is: verify the APK SHA-256/signer against the CI report, expect the
Auto Blocker / Play Protect sideload warning, and let the phone's own
scan/confirmation run. Do not ask Ahmed or any user to turn protection off.

Status: TD-005 remains PARTIAL — this fix removes unused permissions and
makes sensitive ones on-demand, but merged-manifest review, Play policy
declarations, and real-device denial/revocation proof (OPPO primary +
Samsung SM-X216B second test phone) are still open.
