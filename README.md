# MediaPulse Pro v1.3.0 (Dopamine Rootless iOS 15.0 - 16.6.1+)

All-in-one Rootless Safari Media Detector, Max Quality Picker, Turbo High-Speed Background Downloader, and Live Progress HUD.

## Key Features in v1.3.0
- **Live Download Feedback & Floating Progress HUD:** Instant feedback from start to finish with stage badges (Starting / Downloading / Merging / Completed / Failed), thick animated progress bar, live download speed, elapsed download timer (`MM:SS`), remaining ETA, downloaded/total bytes, and detailed error diagnostics.
- **Turbo Max Speed Engine:** 16-connection `aria2c` acceleration with HTTP pipelining + up to 16 concurrent HLS/DASH fragment downloads (`--concurrent-fragments`) and 64KB network buffers.
- **Maximum Quality & Deep Detection:** Captures extension-less streams via `Content-Type` headers, hooks native `AVURLAsset` with real session headers/User-Agent, fixes HLS separate-audio tracks, sorts for maximum quality (`4K/8K`, `60fps`, `HDR`, best audio), auto-transcodes incompatible codecs via VideoToolbox for Photos App, and detects DRM early with clear alerts.
- **Hardened Rootless Architecture:** Headless daemon without `UIKit`/`Photos`, `entitlements.plist`, `SIGPIPE` ignored, local IPC authenticated with `0600` secret token, canonicalized safe file deletion, true Process-Group pause/resume/cancel, clean `stdout`/`stderr` separation for JSON probing, UI-side Photos saving, and built-in `yt-dlp` auto-installer & diagnostics.
