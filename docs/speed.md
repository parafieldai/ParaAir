# ParaAir drive speed

Last updated: 2026-12-17

How fast ParaAir drives read, measured through the mounted drive on one Mac, how that compares with other drives that stream files on demand, and what limits it. This is the canonical record for speed; the README's [acceptance matrix](../README.md#acceptance-matrix-and-remaining-gates) links here. The latest run (2026-12-16 to 17) compares ParaAir Cloud with FlashDrive, Google Drive for desktop and an rclone mount of a Backblaze B2 bucket, on the same Mac, network line and files. Space (SpaceFS) wasn't measured; its published claims are [listed separately](#space-spacefs-their-published-claims-not-our-measurement). Older runs are under [Earlier run: 2026-11-26](#earlier-run-2026-11-26-workers-free).

## Summary (2026-12-16 to 17)

Cold reads, 3 rounds per product interleaved round by round, every operation started from an emptied cache, over a direct Hong Kong line that allows 54 MiB/s down. Medians; ranges are in [Results](#results-2026-12-16-to-17).

- **ParaAir Cloud works now, but it isn't the fastest.** No ParaAir read failed in any round (on 2026-11-26, on Cloudflare's free Workers plan, every cold read failed). On the 704 MB video it took 2.6 s to the first byte, 7.3 s until playback started and 4.4 s from a seek to its frame. FlashDrive took 1.3 s, 4.2 s and 2.8 s, and Google Drive 1.7 s, 3.5 s and 3.9 s, though one of Google Drive's three rounds took 39 s to the first byte and three minutes to play. rclone's NFS mount took 2.4 s, 13.5 s and 16.1 s.
- **ParaAir downloads less than FlashDrive and Google Drive.** Starting the video and seeking twice pulled 83 MiB through ParaAir, 232 MiB through FlashDrive and 463 MiB through Google Drive (rclone: 20 MiB). For 200 scattered 32 KiB reads, ParaAir downloaded 74 times the bytes read, FlashDrive 95 times, Google Drive 540 times and rclone 32 times. Every ParaAir read fetches its whole 4 MiB chunk.
- **Reading a whole file runs at a fifth of the line.** ParaAir read the cold video at 10.2 MiB/s, FlashDrive at 21.7 and Google Drive at 13.1; rclone's NFS mount managed 0.8 MiB/s in a spot check. ParaAir keeps only 2 chunk downloads in flight, each about 5 MiB/s from Hong Kong to storage in US West.
- **ParaAir's own cache is slow too.** A cached 64 KiB read took 2.5 ms (FlashDrive 0.7 ms, Google Drive 0.15 ms) and a cached whole-file read ran at 211 MiB/s (FlashDrive 1.4 GiB/s, Google Drive 2.1 GiB/s).
- **The route decides the ranking.** Through a tunnel to a US West exit, near ParaAir's storage, ParaAir was level with FlashDrive on the first byte (1.2–1.3 s) and ahead on several seeks; on the Hong Kong line its first byte grew by about 1 s while FlashDrive's barely moved. That explains why the 2026-11-29 comparison, run through the tunnel with a low-bitrate video, came out level or in ParaAir's favour ([Route check](#route-check-us-tunnel-against-the-hong-kong-line-2026-12-17)).
- **What to fix first** is in [What limits ParaAir's reads](#what-limits-paraairs-reads). Uploads, creates and renames weren't part of this run.

| 704 MB video, cold, median | ParaAir Cloud | FlashDrive | Google Drive | rclone NFS mount, B2 |
|---|---|---|---|---|
| Open + first 64 KiB | 2.59 s | **1.26 s** | 1.72 s | 2.44 s |
| Seek: 64 KiB at 85% | 1.85 s | 1.21 s | **1.15 s** | 2.95 s |
| ffmpeg: frame at 120 s | 7.17 s | 5.26 s | **4.95 s** | 23.0 s |
| AVFoundation: open to playing | 7.26 s | 4.18 s | **3.50 s** | 13.5 s |
| AVFoundation: seek to frame | 4.41 s | **2.80 s** | 3.88 s | 16.1 s |
| Quick Look thumbnail | 7.50 s | 4.08 s | **2.87 s** | 5.40 s |
| Whole file, cold | 10.2 MiB/s | **21.7 MiB/s** | 13.1 MiB/s | not run (0.8 MiB/s) |
| 200 scattered 32 KiB reads | 114 s | **92.5 s** | 125 s | 338 s |
| Downloaded per byte read, scattered | 74× | 95× | 540× | **32×** |
| Downloaded to play and seek twice | 83 MiB | 232 MiB | 463 MiB | **20 MiB** |
| Failed operations, 3 rounds | 0 | 0 | 2 | 0 |

The fastest (or smallest) in each row is in bold. One Mac, one line, one evening: these numbers describe this setup, not every network.

## Setup (2026-12-16)

| | |
|---|---|
| Mac | Apple M2 Max, 96 GB, macOS 27.3 (26C5047e), internal SSD, Wi-Fi to a Hong Kong home line |
| Network | Each product's processes sent through a temporary per-app proxy rule onto the direct Hong Kong line, bound to Wi-Fi, for this run only (the Mac's other traffic stays on its US tunnel). `scripts/measure-path.py --curl` with a renamed curl under the same rule: Cloudflare served it from Hong Kong; 54 MiB/s down, 34 MiB/s up; first byte on a new connection 150 ms to ParaAir Cloud, 81 ms to the Cloudflare API, 590 ms to Backblaze B2 `us-west-004` |
| ParaAir Cloud | Production service (Cloudflare Worker on Workers Paid, chunks in Backblaze B2 `us-west-004`). ParaAir 0.1.0 alpha 28 (build 149) from `/Applications`, FSKit mount at `/Volumes/SpeedTest`, the team workspace's `SpeedTest` drive attached in a state folder of its own. Default cloud profile: 4 MiB blocks, readahead up to 8 blocks with 2 in flight; read cache limit set to 10 GiB |
| FlashDrive | flashdrive-cli 1.3.1 with its `wd-fs` 0.1.0 helper (loopback NFS on macOS), the free plan's default drive, mounted with `flashdrive mount` and default settings (10 GiB block cache; it fetches 8 MiB blocks). Its API and storage hosts were served by Cloudflare Hong Kong; where the bytes are stored isn't published |
| Google Drive for desktop | 135.0 (File Provider, streaming mode, the default), a personal Google account. Files online-only before every operation |
| rclone | 1.73.4, `rclone nfsmount` (macOS's built-in NFS client; `rclone mount` needs macFUSE or FUSE-T, neither installed) of a prefix in a Backblaze B2 `us-west-004` bucket (the same region and storage class as ParaAir Cloud's chunks, read directly, no Worker), native `b2` backend, `--vfs-cache-mode full --vfs-cache-max-size 10G`, and NFS `rsize=1048576,readahead=16` (see [rclone](#rclone-on-macos)) |
| Test files | Generated, the same bytes in every product (SHA-256 checked): `video.mp4` 704,059,921 bytes, 140 s of 1080p30 H.264 at 40 Mbit/s with AAC audio and the `moov` index at the end, as cameras write it; `photo.jpg` 8000×6000, 24,361,818 bytes; `doc.pdf` six 8000×6000 photo pages, 152,279,597 bytes |

Local floors (the same files on the internal SSD, 3 rounds): first 64 KiB 0.3 ms; ffmpeg frame at 120 s 0.25 s; AVFoundation open to playing 0.50 s; Quick Look 0.23 s (video), 0.17 s (photo), 0.36 s (PDF). Time above these is the drive's.

## Results (2026-12-16 to 17)

Median (min–max) over 3 rounds, 23:12 on 2026-12-16 to 01:26 on 2026-12-17 (UTC+8). Each round ran ParaAir, FlashDrive, rclone and Google Drive in turn on the video, then on the photo and the PDF, so drift over the evening reached every product alike. Google Drive's photo round 1 was rerun at 01:26 because its eviction failed (the file was busy). "Downloaded" is what the product's processes received over the network during the operation (see [Method](#method)).

### Video: 704 MB, 1080p, index at the end

| Measure | ParaAir Cloud | FlashDrive | Google Drive | rclone NFS mount |
|---|---|---|---|---|
| Open + first 64 KiB | 2.59 s (2.56–2.71) | 1.26 s (1.22–1.50) | 1.72 s (1.15–39.2) | 2.44 s (2.27–3.23) |
| 64 KiB at 85% | 1.85 s (0.73–2.11) | 1.21 s (1.11–1.27) | 1.15 s (0.95–43.4) | 2.95 s (2.47–3.36) |
| ffmpeg: open and decode the frame at 120 s | 7.17 s (6.06–8.09) | 5.26 s (4.98–5.70) | 4.95 s (3.32–152) | 23.0 s (20.5–23.6) |
| AVFoundation: open to playing | 7.26 s (6.08–8.99) | 4.18 s (4.08–4.95) | 3.50 s (2.81–175) | 13.5 s (13.0–15.0) |
| AVFoundation: seek to 50% and 90%, until the frame shows (6 seeks) | 4.41 s (3.89–5.86) | 2.80 s (2.60–3.25) | 3.88 s (3.28–4.24), 4 seeks | 16.1 s (11.8–23.1) |
| AVFoundation: stalls while playing | 0 | 0 | 0 | 0 |
| Quick Look 256 px thumbnail | 7.50 s (7.36–8.09) | 4.08 s (3.67–5.58) | 2.87 s (2.45–3.29), 1 of 3 timed out at 120 s | 5.40 s (5.39–6.00) |
| Whole file, cold | 10.2 MiB/s (10.0–10.6) | 21.7 MiB/s (21.0–27.3) | 13.1 MiB/s (0.7–22.8) | not run, see [rclone](#rclone-on-macos) |
| Whole file again, from the product's cache | 211 MiB/s (172–217) | 1,385 MiB/s (855–1,666) | 2,154 MiB/s (2,134–2,288) | not run |
| 64 KiB from the product's cache | 2.68 ms (2.52–2.86) | 0.70 ms (0.68–0.74) | 0.15 ms (0.14–0.16) | 1.85 ms (1.80–3.17) |
| 200 scattered 32 KiB reads, total | 114 s (112–129) | 92.5 s (88.6–101) | 125 s (123–127), 1 of 3 failed | 338 s (319–342) |
| Downloaded per byte read, scattered | 73.5× | 94.8× (94.8–96.1) | 542× (507–577) | 31.6× (27.0–34.8) |
| Downloaded: first 64 KiB | 4.0 MiB | 8.0 MiB | 52.7 MiB (38.6–60.1) | 1.4 MiB (1.3–3.8) |
| Downloaded: ffmpeg frame | 15.4 MiB | 47.5 MiB | 83.0 MiB (76.7–277) | 9.5 MiB (6.4–9.6) |
| Downloaded: AVFoundation open, 5 s of play, 2 seeks | 83 MiB (79–87) | 232 MiB | 463 MiB (371–932) | 20 MiB (19–29) |

### Photo: 24 MB JPEG, 8000×6000

| Measure | ParaAir Cloud | FlashDrive | Google Drive | rclone NFS mount |
|---|---|---|---|---|
| Open + first 64 KiB | 2.53 s (2.51–2.74) | 1.23 s (1.22–1.45) | 0.95 s (0.81–1.26) | 2.48 s (2.35–2.77) |
| 64 KiB at 85% | 2.23 s (2.10–2.34) | 1.34 s (1.11–1.48) | 0.79 s (0.76–0.84) | 2.37 s (2.19–2.50) |
| Quick Look 256 px thumbnail | 5.18 s (2.96–6.99) | 2.74 s (2.48–2.88) | 1.42 s (1.38–1.44) | 18.4 s (14.4–23.8) |
| Whole file, cold | 3.9 MiB/s (3.8–4.8) | 8.0 MiB/s (7.1–9.0) | 13.6 MiB/s (11.4–19.2) | 1.1 MiB/s (1.0–1.2) |
| Downloaded: first 64 KiB | 4.0 MiB | 8.0 MiB | 23.3 MiB | 0.8 MiB (0.4–1.4) |

### PDF: 152 MB, six photo pages

| Measure | ParaAir Cloud | FlashDrive | Google Drive | rclone NFS mount |
|---|---|---|---|---|
| Open + first 64 KiB | 2.32 s (2.14–2.80) | 1.31 s (1.22–1.46) | 0.99 s (0.97–2.53) | 2.44 s (2.42–2.46) |
| 64 KiB at 85% | 2.02 s (0.61–4.07) | 1.20 s (1.18–1.32) | 1.13 s (0.94–2.52) | 2.29 s (2.24–2.66) |
| Quick Look 256 px thumbnail | not cold, see below | 5.09 s (5.04–5.38) | 5.60 s (4.44–7.32) | 24.6 s (24.4–34.6) |
| Whole file, cold | 11.6 MiB/s (6.1–11.7) | 16.3 MiB/s (16.1–16.8) | 14.6 MiB/s (1.4–21.6) | 1.3 MiB/s (1.2–1.4) |
| Downloaded: first 64 KiB | 4.0 MiB | 8.0 MiB | 46.3 MiB (5.9–49.8) | 0.7 MiB (0.5–0.8) |

The photo and PDF Quick Look rows come from a separate 3-round run (01:27–01:47 on 2026-12-17) with the cache emptied right before the thumbnail: in the main run the first and 85% reads had already cached part of each file, which favoured products with larger blocks.

### Reading the numbers

- **Block size decides both the first byte and the waste.** Each product fetches a fixed unit around the byte asked for: ParaAir a whole 4 MiB chunk, FlashDrive an 8 MiB block, Google Drive tens of MiB (it asks storage for 256 MiB ranges and cancels them), rclone the rest of a 128 MiB chunk until the read stops (its NFS mount restarts that on every read, see below). Bigger units waste more on scattered reads; the first read costs the unit plus the round trip.
- **The first read of a ParaAir file costs about 2 s more than a later chunk read.** Scattered reads of not-yet-cached chunks took a median 520 ms each, the first 64 KiB of a file 2.1–2.8 s, both for one 4 MiB chunk. A folder listing after the cache was emptied took 0.6–1.5 s (the others answered from memory in about 1 ms). The extra time is most likely the file details and chunk list the service sends before the first chunk; this run didn't trace it.
- **Whole-file reads are bounded by readahead.** With 2 chunk downloads in flight and each 4 MiB chunk taking about 0.8 s from Hong Kong to B2 `us-west-004` through the Worker, ParaAir reads about 10 MiB/s however fast the line is.
- **Google Drive varied the most.** In round 1 its log shows 125 range requests for the video, each up to 256 MiB, restarted every few MiB as the reader moved on: it received 10 GB to deliver the 704 MB file once (0.7 MiB/s), took 39 s to the first byte and 175 s to play, and two operations failed (Quick Look timed out at 120 s; a scattered read returned `ETIMEDOUT`). Rounds 2 and 3, about one and one and a half hours later, were the fastest of all four drives on several rows. The cause of round 1 wasn't found.
- **Two thumbnails came from somewhere the harness doesn't clear.** In the main run FlashDrive made the photo's thumbnail with 12 KB on the network in 0.2 s; the separate run, with its cache emptied right before, is the one reported. In the separate run ParaAir made the PDF's thumbnail in 1.3 s (0.4–1.4) without fetching a byte, and the first 64 KiB of the PDF also came back with nothing fetched although its cache had just been emptied, so that row isn't a cold result. The likely cause is macOS's own page cache: Quick Look reads the file normally, and `paraair cache --evict` empties ParaAir's cache but not pages macOS already holds for a mounted file (the other products' evictions unmount the drive or remove the download, which drops them). Every ParaAir operation in the main run fetched from storage (checked from its counters). In the main run, with the first and 85% chunks already cached, ParaAir's PDF thumbnail took 10.5 s (6.8–12.1).

### Route check: US tunnel against the Hong Kong line (2026-12-17)

An earlier hands-on comparison (2026-11-29, ParaAir alpha 16 against FlashDrive 1.3.0) found ParaAir level with or ahead of FlashDrive on cold reads. That run went through this Mac's tunnel to a US West exit, where Cloudflare serves from Seattle, and used a 2.5 Mbit/s video. To tell a change in FlashDrive from a change in the setup, ParaAir and FlashDrive read the same files over both routes within one hour, 07:57–08:28 on 2026-12-17, 2 rounds each, with the same cold method. Medians:

| | Tunnel: ParaAir | Tunnel: FlashDrive | HK line: ParaAir | HK line: FlashDrive |
|---|---|---|---|---|
| **128 MiB random file:** open + first 64 KiB | 1.28 s | 1.22 s | 2.16 s | 1.45 s |
| 64 KiB at 85% | 1.17 s | 1.62 s | 1.71 s | 1.30 s |
| Whole file | 8.4 MiB/s | 11.1 MiB/s | 7.8 MiB/s | 15.7 MiB/s |
| 100 scattered 32 KiB reads | 29.5 s | 22.1 s | 40.6 s | 19.5 s |
| **2.6 Mbit/s video, 10 min:** open + first 64 KiB | 1.20 s | 1.12 s | 2.28 s | 1.38 s |
| ffmpeg: frame at 120 s | 3.02 s | 2.96 s | 4.80 s | 4.55 s |
| AVFoundation: open to playing | 3.04 s | 6.01 s (2.44–9.58) | 3.14 s | 2.85 s |
| AVFoundation: seek to frame | 1.20 s | 1.38 s | 2.38 s | 1.49 s |
| **40 Mbit/s video, 1 min:** open + first 64 KiB | 2.66 s (2.10–3.23) | 1.03 s | 2.18 s | 1.24 s |
| ffmpeg: frame at 45 s | 3.48 s | 5.00 s | 5.71 s | 5.10 s |
| AVFoundation: open to playing | 4.93 s | 3.74 s | 7.67 s | 3.92 s |
| AVFoundation: seek to frame | 3.20 s | 2.77 s | 3.54 s | 2.96 s |

- **FlashDrive hardly depends on the route.** Its first byte was 1.0–1.2 s through the tunnel and 1.2–1.5 s on the HK line, and its whole-file rate rose with the faster line (11.1 → 15.7 MiB/s). Where it stores data isn't published, but its reads behave as if served from near Hong Kong or from Cloudflare's edge.
- **ParaAir depends on it.** Through the tunnel its chunks travel Seattle → B2 `us-west-004`, a short hop; on the HK line each one crosses the Pacific. Its first byte rose by about 1 s and its seeks slowed, while its whole-file rate stayed at about 8 MiB/s on both routes, held by the 2 downloads in flight rather than by the line.
- **The video matters too.** At 2.6 Mbit/s a few MiB start playback and ParaAir kept up on both routes; at 40 Mbit/s each second of video needs 16 times the data and the slower chunk path shows.
- So FlashDrive didn't get faster since 2026-11-29 (its CLI went from 1.3.0 to 1.3.1 and its mount helper is unchanged); the HK route and the higher-bitrate video turned the comparison. ParaAir's position depends on how far the reader is from US West, which points at fixes 1 and 5 in [What limits ParaAir's reads](#what-limits-paraairs-reads).
- The tunnel itself allowed about 4–13 MiB/s; it caps whole-file reads on that route, not latency.

### Readahead with 6 fetches in flight (test build, 2026-12-17)

`perf/readahead-concurrency` changes `ReadaheadPolicy.standard` from 8 blocks ahead with 2 fetches at once to 16 blocks with 6. A Developer ID build of alpha 28 plus that change was installed in place of alpha 28 and measured on the HK line, 09:14–09:52 on 2026-12-17, 4 rounds, with the same cold method and files generated the same way. "Before" is alpha 28: the main run for the 704 MB video (3 rounds) and the route check for the others (2 rounds, 08:12–08:28). FlashDrive ran in the same window as the after rounds (2 rounds) for reference. Medians:

| HK line | ParaAir before | ParaAir after | FlashDrive, same window |
|---|---|---|---|
| **704 MB video:** whole file, cold | 10.2 MiB/s | **28.5 MiB/s** (28.2–29.8) | 21.7 MiB/s (main run) |
| AVFoundation: open to playing | 7.26 s | 7.11 s (5.64–7.65) | 4.18 s (main run) |
| AVFoundation: seek to frame | 4.41 s | 5.35 s (3.73–11.3) | 2.80 s (main run) |
| ffmpeg: frame at 120 s | 7.17 s | 6.08 s (3.71–16.4) | 5.26 s (main run) |
| Quick Look | 7.50 s | 6.19 s (4.30–7.00) | 4.08 s (main run) |
| 200 scattered 32 KiB reads | 114 s | 118 s (94–133) | 92.5 s (main run) |
| **128 MiB file:** whole file, cold | 7.75 MiB/s | **14.7 MiB/s** (7.6–20.5) | 16.4 MiB/s |
| 100 scattered 32 KiB reads | 40.6 s | 33.5 s (27.6–35.6) | 19.7 s |
| **40 Mbit/s video, 1 min:** open to playing | 7.67 s | 6.80 s (5.42–16.3) | 3.72 s |
| seek to frame | 3.54 s | 3.65 s (2.32–11.7) | 2.91 s |
| **2.6 Mbit/s video, 10 min:** open to playing | 3.14 s | 2.67 s (2.24–4.34) | 2.60 s |
| seek to frame | 2.38 s | 0.95 s (0.88–2.27) | 1.40 s |

- **Whole files read 2–3 times faster**, and on the 704 MB video faster than FlashDrive's main-run figure. No operation failed and playback never stalled.
- **Starting and seeking hardly changed**: most medians moved by less than a second either way. Single rounds still took 11–16 s now and then; before the change single reads also reached 10 s. These waits are set by the time to fetch the first chunk (fix 2), not by how many fetches run at once; with 6 in flight, fetches for the old position can still be downloading when a seek lands, which may explain the slightly slower seeks on the 704 MB video.
- Downloaded bytes didn't change: readahead fetches only what a sequential reader is about to read.
- **Cancelling prefetches on a seek didn't measurably help.** A second test build (branch `perf/readahead-seek-cancel`, not proposed) ran each prefetch under a cancellation scope and cancelled the old position's prefetches in flight on a seek. 8 rounds on the HK line, 10:40–11:24 on 2026-12-17: seek to frame on the 704 MB video 4.93 s (2.3–28.8, 16 seeks) against 5.35 s without it; open to playing 7.80 s (4.3–46.5) against 7.11 s; on the other videos the medians moved by under a second either way. In the same rounds single uncached 64 KiB reads, which no prefetch touches, took 0.6–10 s, so the storage path's own delays decide start and seek, not competing prefetches.

### rclone on macOS

`rclone mount` needs macFUSE (a kernel extension) or FUSE-T on a Mac, and neither was installed; `rclone nfsmount`, built into rclone, serves the mount to macOS's own NFS client instead. That server opens and closes the file for every NFS read, and each open starts a new ranged download from B2: with the default 32 KiB NFS reads, 0.1 MiB/s; with `rsize=1048576`, the setting used, 0.79 MiB/s in a 15 s spot check. Reading the 704 MB video whole would have taken about 15 minutes a round, so it wasn't run. The numbers above are for this mount on macOS, not for rclone on Linux or with macFUSE.

## Space (SpaceFS): their published claims, not our measurement

Space wasn't installed or measured. Everything here is what Space publishes, read on [spacefs.com](https://spacefs.com/) and in its [developer docs](https://docs.spacefs.com/) ([full text](https://docs.spacefs.com/llms-full.txt)) on 2026-12-16:

- **Build benchmark:** nine open-source projects (SQLite, jq, curl, Apache Ant, ripgrep, OpenSSL, Git, Go, CMake) built in a Vercel sandbox (8 vCPU, 16 GB) with default settings in 10.9 minutes on SpaceFS, against 21.8 minutes for an unnamed competitor, 70.7 for Amazon EFS, 97.5 for Amazon S3 Files and 98.5 for JuiceFS.
- **Many machines on one drive:** 4 KiB files and blocks, 256 threads per machine, one run per step, Space 0.1.233 against an unnamed competing filesystem. At 128 machines: 8.1 million cold file reads a second (360× the competitor), 11.4 million hot, 3.4 million random block reads (47×), 1.4 million creates a second per writer (18×). Space notes that repeat cold reads could come from memory and that creates count filesystem acceptance, not durable writes.
- **Large files:** "Pro-res footage, CAD models, and huge datasets open instantly." No time to first byte, seek or throughput figure is published. Files are stored in 4 MiB packs by default (`--pack-size`, 1–64 MiB; the docs suggest 16 MiB for large sequential files), the same unit as ParaAir Cloud's 4 MiB chunks, and each machine reads and writes its bucket directly.
- **On a Mac:** "macOS mounts use SMB."

None of these is a single-Mac, large-file, over-the-internet measurement like the ones above, so they can't be set beside our numbers. To compare, run this method against a mounted Space drive.

## What limits ParaAir's reads

In order of what they cost a user today:

1. **Only 2 chunk downloads in flight.** `ReadaheadPolicy.standard` (8 blocks, 2 at once, [`Engine.swift`](../Sources/StreamDriveCore/Engine.swift)) caps sequential reads at about 10 MiB/s from Hong Kong, a fifth of what the line allows, and makes the player wait for each chunk in turn. FlashDrive reached 21.7 MiB/s on the same line. With 6 in flight (16 blocks ahead) a test build read the video at 28.5 MiB/s; see [Readahead with 6 fetches in flight](#readahead-with-6-fetches-in-flight-test-build-2026-12-17).
2. **About 2 s before the first chunk.** Find out what the first read of a file waits for (file details, chunk list, a new connection) and overlap it with the chunk fetch or keep it warm from the listing.
3. **Whole 4 MiB chunks for small reads.** The first 64 KiB of a file, a thumbnail or a database page costs a full chunk: 74× the bytes read on scattered reads. B2 serves byte ranges, and the Worker's storage layer already handles ranged chunk reads; fetching the needed range first and the rest of the chunk behind it would cut the first byte and the waste.
4. **The local cache.** 2.7 ms for a cached 64 KiB read and 211 MiB/s for a cached whole file, against 0.15–1.85 ms and 1.4–2.2 GiB/s for the others. Profile the FSKit read path and the cache lookup.
5. **Distance to storage.** Chunks live in Backblaze B2 `us-west-004`; Cloudflare served this Mac from Hong Kong and the Worker fetched each chunk across the Pacific, uncached (B2's first byte from Hong Kong: 590 ms). Through a US West route ParaAir's first byte was about 1 s shorter ([Route check](#route-check-us-tunnel-against-the-hong-kong-line-2026-12-17)); caching hot chunks at the edge or storing near readers would help readers elsewhere.

The per-request CPU cut-offs of 2026-11-26 are gone: the Worker now runs on Workers Paid, and no ParaAir read failed in this run.

## Method

```sh
# Network: what the line allows for a process under the same route rule as the drives
cp /usr/bin/curl /tmp/curl-direct && codesign -f -s - /tmp/curl-direct   # a copy with its own process name
python3 scripts/measure-path.py --curl /tmp/curl-direct > path.json

# Reads, one product per call, 1 round per call, products interleaved round by round
CLI=/Applications/ParaAir.app/Contents/Helpers/ParaAirCLI.app/Contents/MacOS/paraair
VIDEO="--video-seek 120 --play --quick-look --scattered 200 --scattered-bytes 32768 --sequential \
  --range-bytes 65536 --seek-fraction 0.85 --settle 1"
python3 scripts/compare-mounts.py --rounds 1 --evict $VIDEO --cli "$CLI" --profile SpeedTest --state-dir "$STATE" \
  --net-process '^StreamDriveFS\.<pid>$' --candidate video=/Volumes/SpeedTest/bench/video.mp4 > paraair-video-r1.json
python3 scripts/compare-mounts.py --rounds 1 --evict $VIDEO --evict-command "fp-evict '$GDRIVE/video.mp4'" \
  --net-process '^Google Drive\.' --settle 2 --candidate "video=$GDRIVE/video.mp4" > gdrive-video-r1.json
python3 scripts/compare-mounts.py --rounds 1 --evict $VIDEO --evict-command "flashdrive-evict" \
  --net-pids-command "flashdrive-pids" --candidate video=$FLASHDRIVE/bench/video.mp4 > flashdrive-video-r1.json
# Photo and PDF: --quick-look --sequential --range-bytes 65536 --seek-fraction 0.85
```

- **Cold every time.** `--evict` empties the drive's cache before the round and again, untimed, before the ffmpeg seek, the AVFoundation run, Quick Look, the scattered reads and the whole-file read, and resets Quick Look's thumbnail cache. ParaAir: `paraair cache SpeedTest --evict`. Google Drive: Finder's "Remove Download" through `FileManager.evictUbiquitousItem` ([`scripts/fp-evict.swift`](../scripts/fp-evict.swift)), retried while the file is busy. FlashDrive has no evict command: unmount, delete the mount's block cache, mount again. rclone: unmount, delete its VFS cache, mount again. File details may stay cached, as they would for a user. ParaAir's eviction leaves macOS's page cache for the mounted files alone; a ParaAir operation that fetched nothing from storage is flagged rather than reported as cold.
- **Time to first byte** is `open()` plus the first 64 KiB read. **Seek** is one 64 KiB read ending at 85% of the file. **ffmpeg** opens the video and decodes the frame at 120 s, which reads the `moov` index at the end and the keyframe region. **AVFoundation** ([`scripts/avplay.swift`](../scripts/avplay.swift), the framework QuickTime Player uses) loads the asset, plays until the clock moves (open to playing), plays 5 s, then seeks to 50% and 90% and times each until playback moves again. **Quick Look** is `qlmanage -t -s 256`. **Scattered** is 200 reads of 32 KiB at random 32 KiB-aligned offsets (the same seeded offsets for every product) in one open file. **Whole file** reads it in 1 MiB reads, cold, then again from the product's cache.
- Reads in the harness use `F_NOCACHE`, so macOS's page cache doesn't answer them; ffmpeg, AVFoundation and Quick Look read normally, as apps do.
- **Bytes downloaded** come from the product's own processes: a background `nettop` samples every TCP flow once a second and keeps each flow's last total after it closes (nettop's per-process total counts only open connections). For ParaAir the tables use the drive's own `objectReadBytes` counter; summed over all of ParaAir's operations, the sampled flows agreed with it within 0.1%, while single operations differed by up to 60% where a transfer straddled the start or end of an operation. A flow that opens and closes within a second can be missed: two FlashDrive first-byte reads show about 1 KB although they took the usual 1.2 s, so the tables give medians.
- **Routing.** For the run only, a per-app rule in this Mac's proxy sent ParaAir (`/Applications/ParaAir.app/`, which includes the `StreamDriveFS` extension), Google Drive (`/Applications/Google Drive.app/`), `rclone`, the renamed curl and FlashDrive's hosts (`*.flashdrive.space`) out of the Wi-Fi interface on the direct line; it was removed afterwards. Each product's connections were checked in the proxy's connection list.
- **Failures** are recorded with the error and time to failure and left out of the medians: an I/O error, a timeout (120 s for Quick Look, 300 s for ffmpeg, 600 s for AVFoundation), ffmpeg exiting nonzero, or no thumbnail.
- **Medians and spread** are over rounds; min–max is shown, not a percentile, because 3 rounds can't support one.
- **Raw results** (one JSON file per product, file and round, the route checks and the scripts used) are kept outside the repository with the test run; the test files were generated with:

```sh
ffmpeg -f lavfi -i "testsrc2=size=1920x1080:rate=30,noise=alls=24:allf=t+u" -f lavfi -i "sine=frequency=440:sample_rate=48000" \
  -t 140 -c:v libx264 -preset veryfast -b:v 40M -minrate 40M -maxrate 40M -bufsize 40M -g 60 -pix_fmt yuv420p \
  -c:a aac -b:a 128k video.mp4
ffmpeg -f lavfi -i "testsrc2=size=8000x6000:rate=1,noise=alls=30:allf=u" -frames:v 1 -q:v 2 photo.jpg
# doc.pdf: six such JPEGs (noise 30–35) as pages of one PDF, written without re-encoding
```

## Caveats

- One Mac, one evening (UTC+8), one Hong Kong line for the main run. The route check approximates a US reader with a tunnel to a US West exit; a Mac actually in the US, without a tunnel's extra hop, wasn't measured.
- Provider caches (Cloudflare, B2, Google) aren't controlled. All products stored the same bytes, uploaded the same evening.
- Each product ran with its defaults except where stated (ParaAir's cache limit 10 GiB; rclone's cache mode and NFS read size). Google Drive ran under a personal account in its default streaming mode.
- ParaAir served two other mounted drives from the same Mac during the run, in light use; its counters and the flow sampler count only the test drive's process. Other apps on the Mac kept running on their usual route.
- Synthetic media: real camera files with other GOP lengths or `moov` placement read differently.
- Three rounds show the spread but not rare events; Google Drive's slow round is one of three.

## Earlier run: 2026-11-26 (Workers Free)

The first run, on the production service while its Worker ran on Cloudflare Workers Free (10 ms of CPU per request), through this Mac's tunnel to a US West exit. Every cold read failed. It is kept for the failure record and because its upload numbers haven't been remeasured since. The service has since moved to Workers Paid.

### Setup (2026-11-26)

| | |
|---|---|
| Mac | Apple M2 Max, 96 GB, macOS 27.3 (26C5035r), internal SSD; ParaAir 0.1.0 build 65 from `/Applications`, FSKit native mount |
| ParaAir Cloud | Production service, a test drive made for this run, mounted at `/Volumes/SpeedTest` with the default cloud profile (4 MiB blocks, readahead up to 8 blocks with 2 in flight, up to 4 chunk uploads at once). Chunks are stored in Backblaze B2 `us-west-004`, read and written through the Cloudflare Worker |
| Bring-your-own R2 | Not measured: the existing R2 connection's Cloudflare sign-in has ended, so the drive doesn't mount (see [Not measured](#not-measured)) |
| Network | This Mac reaches the internet through a proxy tunnel to a US West exit; Cloudflare served it from its Seattle location. The same Mac on its direct Hong Kong line reaches Cloudflare Hong Kong. ParaAir's traffic took the tunnel; the route was not changed for the test |
| Test files | Generated: `video.mp4` 716 MiB (750,789,122 bytes), 143 s of 1080p30 H.264 at 42 Mbit/s with the `moov` atom at the end, as cameras write it; `photo.jpg` 8000×6000, 29 MiB; `doc.pdf` that JPEG as one page, 29 MiB; after the first video stalled, `video-90s.mp4` 120 MiB (90 s at 11 Mbit/s) |

#### What the network allows

`scripts/measure-path.py`, curl over the same route as ParaAir, 7 samples for first-byte times and 3 transfers of 64 MiB for bulk rates (median, then min–max):

| Route | Cloudflare location | First byte, new connection: ParaAir Cloud / Cloudflare API / B2 | Download | Upload |
|---|---|---|---|---|
| Tunnel (ParaAir's route) | Seattle | 389 / 417 / 510 ms | 8.0 MiB/s (2.9–13.1) | 4.7 MiB/s (3.6–5.2) |
| Direct, Hong Kong | Hong Kong | 80 / 55 / 612 ms | 57.1 MiB/s (53.5–57.5) | 53.1 MiB/s (50.3–53.6) |

A recheck at 20:27 that also required HTTP 200 and the full size for every bulk sample (none failed) gave the same picture: tunnel 12.5 MiB/s down (5.4–14.0) and 3.9 up (3.7–4.0); direct 55.2 down and 41.9 up.

ParaAir can't be faster than the route it takes: on this Mac, every ParaAir number below sits under the tunnel row. Read the results as a share of that ceiling, not as what a direct connection would give.

#### Local floors

The same files on the internal SSD, 5 rounds: decoding one frame at 120 s with ffmpeg takes 166 ms; Quick Look 256-pixel thumbnails take 190 ms (JPEG), 197 ms (video) and 441 ms (PDF). Time above these on a drive is the drive's.

### Results (2026-11-26)

Cold reads, 5 rounds, each after emptying ParaAir's read cache, on the 29 MiB JPEG stored in the drive (18:49–18:51, after a 13-minute pause in the test):

| Measure | Result |
|---|---|
| Folder listing | 748 ms when the drive asked the service (round 1), 2.1–2.5 ms from its 2-minute metadata cache |
| Open + first 64 KiB (time to first byte) | **Failed 5 of 5**: `ECONNRESET` after 3.2–4.5 s |
| 64 KiB at 85% of the file (distant seek) | **Failed 5 of 5**: `ECONNRESET` after 3.3–4.0 s |
| Whole-file sequential read | Failed with `ECONNRESET` (one try, 18:27) |
| Quick Look thumbnail | No thumbnail within 120 s (one try, 18:33) |
| Video seek, video thumbnail, sequential read of a large video | Not run: neither video could be stored (see [Uploads](#uploads)) |
| Warm reads | Not run: nothing could be cached |

On the Worker side, 210 chunk reads were logged during the read tests. Six returned their chunk, using 16–80 ms of CPU and taking 225–976 ms; 204 were cut off for CPU (most at 9–10 ms). Each cold 64 KiB read became three attempts at the same chunk, all cut off, and the app saw a connection reset after about 4 s. The two earlier tries (18:27 and 18:33) got past the first-byte and seek reads but failed at the sequential read and the thumbnail, and the harness stopped without writing their timings; it now records a failed operation and carries on.

These are failures, not speeds. They show what a user of the production service would hit with large files today, not what the design can do.

#### Uploads

Uploads ran first (17:38), so their run also stored the files the reads used.

Copying into the drive is local and quick: 716 MiB in 10.4 s and 120 MiB in 3.9 s (the journal on the internal SSD; this is what Finder's progress bar shows). Getting it to storage is the problem:

| Run | File | Stored | Time | Effective rate |
|---|---|---|---|---|
| 1, first 54 s | 716 MiB video (plus the JPEG and PDF) | 31 chunks, 124 MiB | 17:39:10–17:40:04 | **2.3 MiB/s**, half the route's 4.7 MiB/s upload ceiling |
| 1, after that | same | 76 chunks in all (304 MiB, the JPEG and PDF included) by 18:11; the video was then deleted unfinished | 31 min | 0.1 MiB/s |
| 2, fresh file after a quiet pause | 120 MiB video | all 31 chunks | 20 min (18:12:49–18:32:52) | **0.1 MiB/s** |

Worker logs (`wrangler tail`, read-only) for the same PUTs:

- Chunk PUTs that stored a 4 MiB chunk used **38–80 ms of CPU, median 62 ms** (31 samples). The service runs on Cloudflare Workers Free, whose limit is **10 ms of CPU per request** ([limits](https://developers.cloudflare.com/workers/platform/limits/)). Cloudflare let the first PUTs through and then cut more and more off with error 1102 (outcome `exceededCpu`): in run 2, 27 PUTs were cut off for 31 stored.
- A PUT that is cut off never releases its chunk's lease, so for up to 120 s every retry of that chunk gets `503 chunk_busy`; run 2 logged 268 of them. The Mac retries a busy chunk three times, 5 s apart, then fails the whole file's pass and starts it again later.
- Each rejected PUT still carries its full 4 MiB body, because the Mac sends the body before it sees the answer. Through this Mac's tunnel, which accepts bytes faster than it delivers them, the rejected bodies queue up: the extension pushed 3.5 GiB into the tunnel for 304 MiB stored in run 1, later requests waited behind them past the Mac's 30 s request timeout, and the retries made the queue longer.

### Bottlenecks found on 2026-11-26

In order of impact at the time. Item 1 is resolved: the Worker now runs on Workers Paid, and no read failed on 2026-12-16. Items 2 to 5 still describe the upload path, which hasn't been remeasured.

1. **Per-request CPU on the service (decisive today).** The Worker runs on Cloudflare Workers Free, which allows 10 ms of CPU per request ([limits](https://developers.cloudflare.com/workers/platform/limits/)). A stored 4 MiB chunk PUT measured 38–80 ms (median 62 ms, 31 samples), and a chunk GET 16–80 ms. Uploads hash each chunk while streaming it to storage, and reads pass every downloaded byte through a JavaScript metering loop. Cloudflare tolerated this for about a minute, then cut off nearly every chunk request (`exceededCpu`, error 1102). The service had no errors that day until the test began. Fixes, one or both: the Workers Paid plan (30 s of CPU by default), or less CPU per chunk (stream the stored object straight through and meter by length; let storage check the upload's checksum). Either way, measure again afterwards.
2. **The Mac's upload retries turn a failure into a storm** (this repository):
   - One busy chunk fails the whole file's pass: `putChunks` in [`ParaAirCloudBackend.swift`](../Sources/StreamDriveCore/Cloud/ParaAirCloudBackend.swift) stops at the first error, and `perform` in [`ParaAirCloudAPI.swift`](../Sources/StreamDriveCore/Cloud/ParaAirCloudAPI.swift) waits at most 3 × 5 s on `chunk_busy`, while a chunk whose PUT was cut off stays leased for 120 s.
   - The full 4 MiB body goes out even when the answer will be an immediate 503. The Mac's 30 s request timeout ([`ParaAirCloudHTTP.swift`](../Sources/StreamDriveCore/Cloud/ParaAirCloudHTTP.swift)) is shorter than the service's 60 s idle cut-off, so on a slow or buffered uplink the Mac retries while its first PUT still holds the lease.
   - macOS's periodic volume syncs start immediate passes that skip the retry backoff.
   - A file whose upload keeps failing can't be deleted while a pass runs (`rm` returns `EAGAIN`). Unmounting doesn't stop the pass: the extension kept uploading after unmount and ignored SIGTERM.
3. **This Mac's route.** The tunnel allows 8 MiB/s down and 4.7 MiB/s up. It accepts bytes faster than it delivers them, so rejected bodies queue: 3.5 GiB went into the tunnel for 304 MiB stored in run 1.
4. **Distance to storage (expected, not yet measurable).** Chunks live in Backblaze B2 `us-west-004` and the Worker reads them uncached. A reader served by Cloudflare's Hong Kong location pays a trans-Pacific fetch for each chunk; B2's first byte from the direct Hong Kong line was 612 ms. Readahead (8 blocks, 2 in flight) hides this for sequential reads but not for a first open or a seek.
5. **Bring-your-own R2 with Cloudflare sign-in.** Objects go through the Cloudflare API: 1,200 requests per 5 minutes per user, about 16 MiB/s of 4 MiB objects at most, and the JuiceFS engine reads one object at a time with readahead off. An R2 API-token connection avoids the first limit; turning readahead on for connected drives would address the second.

### Method, uploads

```sh
# Uploads: fresh random bytes each round, then wait until the drive has nothing pending
python3 scripts/measure-upload.py --target-dir /Volumes/SpeedTest/bench --scratch-dir /tmp/up \
  --size-mib 2048 --rounds 3 --cli "$CLI" --profile SpeedTest --state-dir "$STATE" > uploads.json
```

- **Uploads** are timed end to end, from the start of the copy until the drive reports nothing pending. The drive's pending-byte figure is journal space, not transfer progress, so no upload-only rate is derived from it. A round that doesn't finish stops the run.

### Caveats (2026-11-26)

- One Mac, one afternoon (UTC+8), one route. The tunnel's bandwidth moved between 2.9 and 13 MiB/s within minutes.
- Provider caches (Cloudflare, B2) aren't controlled; the Worker reads chunks from B2 uncached.
- The service had other drives' traffic at the same time (light). The test's own chunk traffic is what pushed the service into CPU enforcement; whether large files fail at lower, everyday rates wasn't tested.
- The test drive is new and almost empty; listing times for large folders aren't covered.
- Synthetic media: real camera files with different GOP lengths or `moov` placement read differently.

## Creates, renames and deletes

Measured 2026-11-28 through a mounted ParaAir Cloud drive (build 92, about 0.26 s per request on this Mac's route), 20 of each in a hands-on comparison with a local-first drive: mkdir 1.4 s, create 1.0 s, rename 3.8 s, unlink 1.8 s, rmdir 2.0 s, medians. A local-first competitor took 2–60 ms. Every create, rename and delete waited for the service, one at a time, and asked it more than once:

- a create asked twice whether the name existed (FSKit's lookup, then Engine.create's own check), as nothing remembered a 404;
- a rename or delete forgot every saved file detail and listing on the drive, so the lookups after it all went to the service;
- one serial FSKit queue, and mkdir, rename and removal requests sent under the drive's state lock, made each request hold up every other operation;
- the background pass uploaded one file at a time.

Since 2026-11-29 (branch `perf/namespace-ops`): a 404, a fresh listing without the name, or this Mac's own delete or rename away is remembered as absent for the metadata lifetime (until this Mac creates something there or the change feed names it); a rename or delete forgets only what it touched and updates its folders' saved listings; operations on unrelated paths run at once (mkdir, rename and removal requests no longer hold the state lock); the background pass uploads small files four at a time within 480 of the service's 600 changes a minute. mkdir still claims the name on the service (EEXIST across Macs), a rename still uploads pending changes first, and deletes still go to the service at once.

Since 2026-12-01 (branch `fix/engine-audit-findings`): a failed mkdir, rename or delete forgets what this Mac knows there only when it may have happened (a lost reply, a 5xx) or storage contradicted the cache (EEXIST, ENOENT and the like); one that never left the Mac (offline) or that the service refused outright keeps it, so pinned folders stay readable offline. An upload that can't connect to the service gives its two changes back and ends the side-by-side pass, and a full drive or a refused old version ends it too, so an offline `synchronize` returns at once instead of spending the minute's budget and waiting for the next. One file's 5xx or short read doesn't stop the others.

Since 2026-12-01 (branch `perf/budget-cache-queue`): an absence answers without asking storage for the metadata lifetime only while the app's change stream for the drive is up (a lease in the drive's state, renewed every 10 s); without it (CLI or extension alone, stream down, Windows) for 2 s, so another device's new file shows at the next lookup; offline, an absence still answers for the metadata lifetime, so creating a file offline works as before. The 480-a-minute budget is one per account on this Mac (a locked file under `budgets/`, shared by the app, the extension, the CLI and every drive of the account), and the service's 429 `rate_limited` pauses every background upload of the account for its Retry-After (15 s when none); a `synchronize` during the pause returns at once instead of waiting it out. A write waiting on another process's rename or delete checks the state database with a growing wait (2 ms to 200 ms) instead of asking storage every 5 ms. Listings, lookups, creates, writes and closes are ordered only against changes to the item or the names directly in it, so a Finder refresh of the root no longer waits for every write; a concurrent read is retried only when a rename or removal touched its own path.

Requests the service gets per operation, as FSKit makes them (a lookup first), 20 each in a folder made on the Mac, from `testNamespaceOperationsAskTheServiceOnce` against the in-memory service:

| Operation | Before | After |
|---|---|---|
| mkdir | 3 | 1 |
| create (until it uploads) | 2 | 0 |
| rename | 2.95 | 1 |
| unlink | 1.95 | 1 |
| rmdir | 2 | 1 |
| listing the folder after those | 1 | 0 |

With 0.1 s added to every request of the in-memory service: 40 small files uploaded in 13.3 s one at a time and 2.4 s four at a time; 8 mkdirs in 8 folders took 0.87 s one after another and 0.12 s from 8 threads at once (before, the state lock serialized them). **Still to do:** the same `meta_bench` and small-file runs through a mounted ParaAir Cloud drive, before and after, on the live service. That needs this branch's build installed in place of the app; on 2026-11-29 the owner chose to keep the counts above as the result for now.

## Not measured

- **Uploads since the move to Workers Paid.** The upload numbers above are from 2026-11-26, when the Worker's CPU limit cut most chunk uploads off. Rerun `scripts/measure-upload.py` (see [Method, uploads](#method-uploads)).
- **Space, LucidLink and Helumi.** Each needs an account and a desktop install; Space's own claims are [listed above](#space-spacefs-their-published-claims-not-our-measurement). What each needed, checked 2026-11-26:

| Product | Needs | Notes |
|---|---|---|
| LucidLink | An account at app.lucidlink.com/register and the desktop client | 30-day trial, no card. Starter $7 per member a month |
| Helumi | An account and a plan (1 TB $10 a month; refund within 3 days) | Needs macOS 26.2. Publishes "0.8 s to start playing" |
| Space | An account at app.spacefs.com and the desktop app | 7-day trial without a card (recorded 2026-10-13; its pricing page now returns 404). Defaults to a loopback SMB mount, FSKit optional |

- **rclone with macFUSE or FUSE-T, and on Linux.** Only `rclone nfsmount` on macOS was measured.
- **Bring-your-own R2.** The R2 connection on this Mac (Cloudflare sign-in) has ended: the app logs `outcome=authorizationEnded` and won't mount the drive. Its owner has to sign in again in ParaAir → Connections. Two limits apply to that route whatever the network: the Cloudflare API allows 1,200 requests per 5 minutes per user ([limits](https://developers.cloudflare.com/fundamentals/api/reference/limits/)), which with 4 MiB objects caps a drive at about 16 MiB/s of reads and writes together and, once exceeded, blocks every API call of that user for 5 minutes; and the JuiceFS engine reads one 4 MiB object at a time with readahead off, so sequential reads pay a full round trip per object. An R2 API-token (S3) connection avoids the first limit.
- **Multi-GB uploads on ParaAir Cloud.** Planned as three 2 GiB files. Not run after the 716 MiB upload showed the CPU limit above: each 2 GiB file would take an hour or more and thousands of requests to measure the same failure.
