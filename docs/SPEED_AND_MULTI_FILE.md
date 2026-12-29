# TurboDrop multi-file and speed — measured notes (2026-12-29)

## What Ahmed observed on real devices

- One 7.4 MB video alone transferred and played in the internal player.
- Five videos together: none passed.
- Receiver showed average 1.2 MB/s, peak 1.7 MB/s.
- No sender panel in pull direction; file manager tab blank.

## Root causes found in code

1. **Pure-Dart AES-256-GCM was the hot-path ceiling.** Measured on the VM:
   AES-GCM encrypt 8.06 MiB/s, decrypt 8.73 MiB/s for 8 MiB. Every chunk
   paid that on both phones, on the UI isolate, alongside HTTP, CRC,
   disk writes and UI updates.
2. **Unknown link estimate pinned lanes to 2.** QR peers carry
   `estimatedMbps = 0` meaning unknown; the policy treated it as a
   measured slow link and chose 2 application lanes.
3. **Batch barriers idled lanes.** Push and pull waited for the slowest
   chunk of each batch before starting the next batch.
4. **Manifest hashed the whole queue first.** `/api/turbodrop/files`
   computed CRC32 of every queued file before replying; with the client
   list timeout this could kill a multi-file pull before the first byte.
5. **One failure aborted the batch.** A failed manifest/handshake/file
   in pull ended the whole queue silently; push small-batch exceptions
   and the data-guard stop were silent.
6. **Sender had no pull progress.** The download server never reported
   served chunks, so the sender panel could not exist in that direction.
7. **Speed shown was a since-start average**, not instantaneous, and
   there was no average/peak distinction.

## Fixes

- Native handshake v3 negotiates **ChaCha20-Poly1305** first (measured
  27.03 MiB/s encrypt, 35.40 MiB/s decrypt on the same VM), AES-256-GCM
  second. Offer and selection are inside the HMAC-authenticated
  transcripts; chunk AAD binds the cipher. Older peers fall back to the
  exact v1 AES handshake; browser portal stays WebCrypto AES-GCM.
  Same AEAD properties: 256-bit key, 96-bit random nonce, 128-bit tag.
- Unknown link estimate starts at **6 lanes**; measured throughput and
  retry telemetry still bound it. Lanes are application HTTP requests,
  not radio channels — more lanes than ~6 mostly add memory/CPU pressure
  on one Wi-Fi link.
- **Work-stealing lanes** in push and pull; pause/cancel checked per
  chunk; chunk response/body timeouts; cancelled sender returns 410 and
  the receiver stops instead of retrying 15 times.
- Chunk size: Turbo 2 MiB (was 1 MiB), Standard 1 MiB, Eco 256 KiB.
- Manifest replies immediately (name/size/etag only). Integrity still
  comes from per-chunk AEAD tags + chunk CRC + full-file assembly CRC.
- Pull: manifest retried 3 times, each file retried once with a fresh
  secure session, a failed file is reported and the rest continue.
  Push: a failed small batch or file no longer aborts the batch; the
  data-guard stop is explained in Arabic and remaining files stay queued.
- Sender panel: staged files appear as queued rows immediately; served
  unique chunks stream real per-file progress; panel opens on first
  served chunk. Counts (done/active/waiting/paused/failed), per-file
  percent/size/speed/ETA, pause/resume/cancel/retry, send-more.
- Panel speed trio is measured: instantaneous rolling rate, average
  (transferred/elapsed), peak rolling rate observed.
- Hotspot prefers **5 GHz** SoftAP on Android 11+ with one automatic
  retry on the system default band if Android refuses.

## Measured before/after (VM loopback, both engines in one process)

Same test (`test/multi_file_speed_e2e_test.dart`), 6 lanes after fix:

| Case | Before | After |
| --- | --- | --- |
| 5 files pull, 18.0 MiB | 2.68 MiB/s, first byte 2390 ms | 7.47–8.13 MiB/s, first byte ~971–1001 ms |
| 5 files push, 20.0 MiB | 2.96 MiB/s | 7.93 MiB/s |
| 1 large file pull, 48.0 MiB | — | 7.93 MiB/s |

Every file SHA-256 verified in the test. VM loopback shares one CPU
between sender and receiver and has no radio, so these numbers prove
the software ceiling moved ~2.7x; they are not a phone speed promise.

## Honest maximum-speed expectations on Ahmed's devices

OPPO Reno8 T 5G (CPH2505) is Wi-Fi 5 (802.11ac) dual-band
(2.4/5.1/5.8 GHz) per OPPO's official specs. The Samsung trial device
(SM-X216B) is also dual-band Wi-Fi 5 class hardware.

- **2.4 GHz hotspot/router:** real TCP throughput is commonly only
  ~20–50 Mbit/s, i.e. roughly **2.5–6 MB/s**, worse with interference
  or distance. Ahmed's 1.2 MB/s average was below even that because of
  the software ceilings above.
- **5 GHz close range:** link rates of 433 Mbit/s class are typical;
  real application throughput after crypto/storage is realistically
  **about 10–25 MB/s** on these phones, sometimes higher very close,
  sometimes much lower through walls or on a busy channel.
- No app can exceed the radio/storage/CPU limits of the two phones.
  TurboDrop now removes its own software bottlenecks (cipher, lanes,
  barriers, manifest hashing); the remaining ceiling is the link.
  Keep phones close, prefer the 5 GHz hotspot, and avoid a crowded
  2.4 GHz router for large batches.

## Still to prove on Ahmed's devices

One file, five together, sender panel per file, reverse direction,
file-manager internal + memory-card roots, icons, install warning,
and the actual MB/s + total time for the same five videos on 5 GHz
versus 2.4 GHz.
