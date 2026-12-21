# MediaPulse Pro v2.0.0 (Rootless iOS 15+)

## Features
- **Triple-Layer Safari Sniffer**: JS `fetch` & `XMLHttpRequest` with `Content-Type` header inspection, `MutationObserver` DOM scanner (`video`, `audio`, `source`, `track`), and native `AVURLAsset` hook.
- **Universal Non-DRM Extraction**: Supports 1,000+ sites via `yt-dlp`, HLS (`.m3u8`), DASH (`.mpd`), direct video/audio (`MP4`, `MKV`, `WebM`, `MOV`, `AVI`, `FLV`, `M4A`, `MP3`, `FLAC`, `Opus`, `WAV`), plus automatic subtitle pairing & muxing (`.vtt`, `.srt`, `.ass`).
- **Maximum Speed Hybrid Engine**:
  - Direct files -> `aria2c` (up to 16 parallel connections with resume).
  - HLS/DASH & Websites -> `N_m3u8DL-RE` (if installed) or `yt-dlp` with `--concurrent-fragments 16` and `http/https:aria2c` (never breaking HLS/DASH).
  - Raw/Extensionless fallback -> `ffmpeg` with auto-reconnect and full multi-stream mapping (`-map 0:v? -map 0:a? -map 0:s?`).
- **Zero-Freeze Async Architecture**: Multi-threaded IPC server (`127.0.0.1:18899`), non-blocking client sockets with 2s timeouts, `SIGPIPE` protection, and full JSON framing.
- **Live Dashboard & Floating HUD**: Instant tab switching between **Detected** and **Live Downloads**, quality picker with DRM pre-detection, real-time speed/progress/ETA, process-group Pause/Resume/Cancel, and safe Safari-side Save to Photos / Share.
- **Auto `yt-dlp` Installer**: Automatically fetches official `yt-dlp` into `/var/jb/usr/local/bin/yt-dlp` if not already installed.

## Build
```bash
make clean package
```

## CLI Usage (`mediapulse-ctl`)
```bash
mediapulse-ctl ping
mediapulse-ctl status
mediapulse-ctl probe "<url>"
mediapulse-ctl download "<url>" [0|1|2]
mediapulse-ctl pause <task_id>
mediapulse-ctl resume <task_id>
mediapulse-ctl cancel <task_id>
mediapulse-ctl update
mediapulse-ctl install-ytdlp
```
