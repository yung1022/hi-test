#!/usr/bin/env bash
# Capture the overlay (or embedded site) and push to YouTube RTMP.
# Designed for GitHub Actions runners with a ~1 hour segment budget.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="${STREAM_CONFIG:-$ROOT/config/stream-config.json}"
OVERLAY_DIR="$ROOT/overlay"
SEGMENT_MINUTES="${SEGMENT_MINUTES:-55}"
HANDOFF_SECONDS="${HANDOFF_SECONDS:-90}"
DISPLAY_NUM="${DISPLAY_NUM:-99}"
export DISPLAY=":${DISPLAY_NUM}"

WIDTH="$(python3 -c "import json;print(json.load(open('$CONFIG'))['video']['width'])")"
HEIGHT="$(python3 -c "import json;print(json.load(open('$CONFIG'))['video']['height'])")"
FPS="$(python3 -c "import json;print(json.load(open('$CONFIG'))['video']['fps'])")"
BITRATE="$(python3 -c "import json;print(json.load(open('$CONFIG'))['video']['bitrate'])")"
SCREEN_WIDTH=$((WIDTH + 100))
SCREEN_HEIGHT=$((HEIGHT + 100))

YOUTUBE_RTMP_URL="${YOUTUBE_RTMP_URL:-rtmp://a.rtmp.youtube.com/live2}"
if [[ -z "${YOUTUBE_STREAM_KEY:-}" ]]; then
  echo "ERROR: YOUTUBE_STREAM_KEY secret is required" >&2
  exit 1
fi

STOP_FLAG="/tmp/stream-stop.flag"
SEGMENT_END_FLAG="/tmp/stream-segment-end.flag"
PID_FILE="/tmp/stream-ffmpeg.pid"
AUDIO_LOG="/tmp/audio.log"
AUDIO_DIR="$ROOT/config/audio"
AUDIO_DOWNLOAD_DIR="/tmp/stream-audio-download-$UID"
AUDIO_PLAYLIST="/tmp/stream-audio-list-$UID.txt"
AUDIO_MODE="silent"
PULSE_SOCKET="/tmp/stream-pulse-$UID.sock"
AUDIO_RUNTIME="/tmp/stream-audio-runtime-$UID"
PULSE_NATIVE_SOCKET="$AUDIO_RUNTIME/pulse/native"
PULSE_READY=0
PIPEWIRE_PID=""
PIPEWIRE_PULSE_PID=""
WIREPLUMBER_PID=""
UNCLUTTER_PID=""
HTTP_PID=""
CHROME_PID=""
XVFB_PID=""
rm -f "$STOP_FLAG" "$SEGMENT_END_FLAG" "$PID_FILE" "$PULSE_SOCKET" "$AUDIO_PLAYLIST"
rm -rf "$AUDIO_RUNTIME" "$AUDIO_DOWNLOAD_DIR"
: > "$AUDIO_LOG"

audio_log() {
  printf '[%s] %s\n' "$(date --iso-8601=seconds)" "$*" >> "$AUDIO_LOG"
}

# Use local files directly as FFmpeg's audio input. The control panel stores
# YouTube URLs, so download those tracks to the runner before FFmpeg starts.
# This keeps audio in the encoder instead of relying on Chromium autoplay or a
# PulseAudio sink input (neither of which is guaranteed on GitHub runners).
shopt -s nullglob
AUDIO_FILES=()
for audio_file in "$AUDIO_DIR"/*; do
  [[ -f "$audio_file" ]] || continue
  case "${audio_file##*.}" in
    mp3|MP3|wav|WAV|ogg|OGG|flac|FLAC|m4a|M4A|aac|AAC) AUDIO_FILES+=("$audio_file") ;;
    *) continue ;;
  esac
done
# NOTE: mapfile fed by process substitution intermittently dies with
# "shuf: write failed: Broken pipe" / Python BrokenPipeError on the runner,
# leaving MUSIC_URLS/AUDIO_FILES empty and the stream silent. Use temp files.
MUSIC_URLS_FILE="$(mktemp)"
python3 - "$CONFIG" > "$MUSIC_URLS_FILE" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as stream:
    config = json.load(stream)
for track in config.get("music", []):
    if track and track.get("enabled", True) and track.get("url"):
        print(track["url"])
PY
mapfile -t MUSIC_URLS < "$MUSIC_URLS_FILE"
rm -f "$MUSIC_URLS_FILE"
if ((${#MUSIC_URLS[@]})); then
  if ! command -v yt-dlp >/dev/null 2>&1; then
    echo "ERROR: yt-dlp is required when music URLs are configured" >&2
    echo "Install it with scripts/check-deps.sh or add local files under config/audio." >&2
    exit 1
  fi
  mkdir -p "$AUDIO_DOWNLOAD_DIR"
  for music_url in "${MUSIC_URLS[@]}"; do
    audio_log "Downloading stream audio: $music_url"
    if ! yt-dlp --no-playlist --extract-audio --audio-format wav --audio-quality 0 \
      --output "$AUDIO_DOWNLOAD_DIR/%(id)s.%(ext)s" "$music_url" >> "$AUDIO_LOG" 2>&1; then
      audio_log "WARNING: failed to download audio URL: $music_url"
    fi
  done
  for audio_file in "$AUDIO_DOWNLOAD_DIR"/*; do
    [[ -f "$audio_file" ]] && AUDIO_FILES+=("$audio_file")
  done
  if ((${#AUDIO_FILES[@]} == 0)); then
    echo "ERROR: none of the configured music URLs could be downloaded" >&2
    echo "See $AUDIO_LOG for yt-dlp errors." >&2
    exit 1
  fi
  audio_log "Prepared ${#AUDIO_FILES[@]} audio file(s) for FFmpeg"
fi
# Shuffle once per stream segment, then loop that randomized playlist.
if ((${#AUDIO_FILES[@]})); then
  SHUFFLED_FILE="$(mktemp)"
  printf '%s\n' "${AUDIO_FILES[@]}" | shuf > "$SHUFFLED_FILE"
  mapfile -t AUDIO_FILES < "$SHUFFLED_FILE"
  rm -f "$SHUFFLED_FILE"
  for audio_file in "${AUDIO_FILES[@]}"; do
    # concat demuxer quoting: an apostrophe is '\'' (close, escaped, reopen),
    # NOT \' -- the latter truncates the path at the apostrophe.
    escaped_file=${audio_file//\'/\'\\\'\'}
    printf "file '%s'\n" "$escaped_file" >> "$AUDIO_PLAYLIST"
  done
fi
if [[ -s "$AUDIO_PLAYLIST" ]]; then
  AUDIO_MODE="file"
fi
mkdir -p "$AUDIO_RUNTIME"
mkdir -p "$AUDIO_RUNTIME/pulse"
chmod 700 "$AUDIO_RUNTIME"

require_audio_command() {
  local cmd="$1"
  if ! command -v "$cmd" >/dev/null 2>&1; then
    audio_log "ERROR: required audio command '$cmd' is not installed"
    echo "ERROR: required audio command '$cmd' is not installed." >&2
    echo "Run scripts/check-deps.sh or verify the workflow's Install dependencies step completed successfully." >&2
    exit 1
  fi
}

preflight_audio_dependencies() {
  require_audio_command pipewire
  require_audio_command pipewire-pulse
  require_audio_command pactl
}

dump_audio_backend_logs() {
  cat /tmp/pipewire.log /tmp/pipewire-pulse.log /tmp/wireplumber.log >&2 2>/dev/null || true
}

wait_for_pulse_server() {
  local attempt
  for attempt in {1..30}; do
    if [[ -S "$PULSE_NATIVE_SOCKET" ]] && pactl info >> "$AUDIO_LOG" 2>&1; then
      audio_log "PulseAudio server is ready after ${attempt}s"
      return 0
    fi
    if [[ -n "$PIPEWIRE_PID" ]] && ! kill -0 "$PIPEWIRE_PID" 2>/dev/null; then
      audio_log "ERROR: pipewire exited before the PulseAudio socket was created"
      return 1
    fi
    if [[ -n "$PIPEWIRE_PULSE_PID" ]] && ! kill -0 "$PIPEWIRE_PULSE_PID" 2>/dev/null; then
      audio_log "ERROR: pipewire-pulse exited before the PulseAudio socket was created"
      return 1
    fi
    audio_log "Waiting for PulseAudio socket at $PULSE_NATIVE_SOCKET ($attempt/30)"
    sleep 1
  done
  audio_log "ERROR: PulseAudio socket was not created at $PULSE_NATIVE_SOCKET"
  return 1
}

echo "==> Stream segment starting (${SEGMENT_MINUTES}m budget, ${WIDTH}x${HEIGHT}@${FPS})"
echo "==> Overlay: $OVERLAY_DIR"
echo "==> Config: $CONFIG"

if [[ "$AUDIO_MODE" == "silent" ]]; then
  preflight_audio_dependencies
fi
# Serve overlay + config locally so Chromium can load file assets consistently
python3 -m http.server 8765 --directory "$ROOT" >/tmp/overlay-http.log 2>&1 &
HTTP_PID=$!

cleanup() {
  echo "==> Cleaning up stream processes"
  [[ -f "$PID_FILE" ]] && kill "$(cat "$PID_FILE")" 2>/dev/null || true
  kill "$HTTP_PID" 2>/dev/null || true
  kill "$CHROME_PID" 2>/dev/null || true
  [[ -n "$UNCLUTTER_PID" ]] && kill "$UNCLUTTER_PID" 2>/dev/null || true
  kill "$XVFB_PID" 2>/dev/null || true
  rm -f "$PULSE_SOCKET"
  [[ -n "$WIREPLUMBER_PID" ]] && kill "$WIREPLUMBER_PID" 2>/dev/null || true
  [[ -n "$PIPEWIRE_PULSE_PID" ]] && kill "$PIPEWIRE_PULSE_PID" 2>/dev/null || true
  [[ -n "$PIPEWIRE_PID" ]] && kill "$PIPEWIRE_PID" 2>/dev/null || true
  rm -rf "$AUDIO_RUNTIME"
  pkill -f "chromium|chrome|ffmpeg|Xvfb" 2>/dev/null || true
}
trap cleanup EXIT

# Virtual display
Xvfb "$DISPLAY" -screen 0 "${SCREEN_WIDTH}x${SCREEN_HEIGHT}x24" -ac +extension RANDR -nocursor >/tmp/xvfb.log 2>&1 &
XVFB_PID=$!
sleep 1
unclutter -display "$DISPLAY" -idle 0 -root >/tmp/unclutter.log 2>&1 &
UNCLUTTER_PID=$!

# Create a capture sink only for the legacy Chromium-audio fallback. Local audio
# files bypass Chromium and PulseAudio entirely.
if [[ "$AUDIO_MODE" == "silent" ]] && command -v pipewire >/dev/null 2>&1 && command -v pipewire-pulse >/dev/null 2>&1; then
  audio_log "Starting PipeWire audio backend"
  export XDG_RUNTIME_DIR="$AUDIO_RUNTIME"
  unset DBUS_SESSION_BUS_ADDRESS DBUS_STARTER_ADDRESS DBUS_STARTER_BUS_TYPE
  pipewire >/tmp/pipewire.log 2>&1 &
  PIPEWIRE_PID=$!
  pipewire-pulse >/tmp/pipewire-pulse.log 2>&1 &
  PIPEWIRE_PULSE_PID=$!
  if command -v wireplumber >/dev/null 2>&1; then
    wireplumber >/tmp/wireplumber.log 2>&1 &
    WIREPLUMBER_PID=$!
  fi
  export PULSE_SERVER="unix:$PULSE_NATIVE_SOCKET"
  export PULSE_SINK=stream_audio
  export PULSE_LATENCY_MSEC=60
  if wait_for_pulse_server; then
    PULSE_READY=1
    audio_log "PipeWire server: $PULSE_SERVER"
  else
    dump_audio_backend_logs
  fi
elif [[ "$AUDIO_MODE" == "silent" ]]; then
  audio_log "ERROR: PipeWire packages are unavailable"
fi

if [[ "$AUDIO_MODE" == "silent" ]] && [[ "$PULSE_READY" == "1" ]] && command -v pactl >/dev/null 2>&1 && [[ -n "${PULSE_SERVER:-}" ]]; then
  # GitHub runners may provide a malformed desktop-session bus address.
  # Chromium does not need D-Bus for this capture and the bad value obscures
  # the real audio diagnostics.
  unset DBUS_SESSION_BUS_ADDRESS DBUS_STARTER_ADDRESS DBUS_STARTER_BUS_TYPE
  if pactl info >> "$AUDIO_LOG" 2>&1; then
    if pactl list short sinks 2>/dev/null | awk '$2 == "stream_audio" { found = 1 } END { exit !found }'; then
      audio_log "PipeWire pulse-compat stream_audio sink already exists"
    else
      audio_log "Creating PipeWire pulse-compat stream_audio null sink"
      pactl load-module module-null-sink sink_name=stream_audio sink_properties=device.description="StreamAudio" >> "$AUDIO_LOG" 2>&1 || audio_log "ERROR: could not create stream_audio"
    fi
    pactl set-default-sink stream_audio >> "$AUDIO_LOG" 2>&1 || audio_log "ERROR: could not set stream_audio as default sink"
  else
    audio_log "ERROR: pactl could not connect to $PULSE_SERVER"
    dump_audio_backend_logs
  fi
  if ! pactl list short sinks 2>/dev/null | awk '$2 == "stream_audio" { found = 1 } END { exit !found }'; then
    audio_log "ERROR: PulseAudio stream_audio sink was not created"
    dump_audio_backend_logs
  else
    AUDIO_MODE="real"
    audio_log "Real audio capture is available through PipeWire"
  fi
  pactl list short sinks >> "$AUDIO_LOG" 2>&1 || true
elif [[ "$AUDIO_MODE" == "silent" ]] && [[ -n "${PULSE_SERVER:-}" ]] && [[ "$PULSE_READY" != "1" ]]; then
  audio_log "ERROR: PulseAudio server never became ready; using silent audio fallback"
else
    audio_log "ERROR: pactl is unavailable; using silent audio fallback"
  fi
  if [[ "$AUDIO_MODE" == "file" ]]; then
    audio_log "Using local audio playlist from $AUDIO_DIR"
  else
    audio_log "WARNING: No audio files found in $AUDIO_DIR; using silent audio fallback"
  fi
  # Open overlay in Chromium (kiosk)
CHROME_BIN="$(command -v google-chrome || command -v chromium-browser || command -v chromium || true)"
if [[ -z "$CHROME_BIN" ]]; then
  echo "ERROR: Chromium/Chrome not found" >&2
  exit 1
fi

"$CHROME_BIN" \
  --display="$DISPLAY" \
  --window-size="${WIDTH},${HEIGHT}" \
  --window-position=0,0 \
  --kiosk \
  --no-sandbox \
  --disable-dev-shm-usage \
  --noerrdialogs \
  --disable-infobars \
  --disable-session-crashed-bubble \
  --no-first-run \
  --no-default-browser-check \
  --enable-logging=stderr \
  --log-level=0 \
  --disable-features=AudioServiceOutOfProcess,PreloadMediaEngagementData,MediaEngagementBypassAutoplayPolicies \
  --audio-service-sandbox=false \
  --audio-output-channels=2 \
  --disable-translate \
  --disable-background-timer-throttling \
  --disable-renderer-backgrounding \
  --disable-backgrounding-occluded-windows \
  --autoplay-policy=no-user-gesture-required \
  --user-data-dir=/tmp/chrome-stream-profile \
  "http://127.0.0.1:8765/overlay/" \
  >>/tmp/chrome.log 2>&1 &
CHROME_PID=$!
sleep 4

# Confirm Chromium opened an audio stream before FFmpeg starts reading the
# monitor. A healthy sink alone can still produce silence.
if [[ "$AUDIO_MODE" == "real" ]] && command -v pactl >/dev/null 2>&1; then
  AUDIO_INPUTS=""
  for attempt in {1..30}; do
    AUDIO_INPUTS="$(pactl list short sink-inputs 2>/dev/null || true)"
    [[ -n "$AUDIO_INPUTS" ]] && break
    audio_log "Waiting for Chromium PulseAudio sink input ($attempt/30)"
    sleep 1
  done
  if [[ -z "$AUDIO_INPUTS" ]]; then
    audio_log "ERROR: Chromium did not create a PulseAudio sink input after 30 seconds"
    audio_log "PulseAudio clients:"
    pactl list short clients >> "$AUDIO_LOG" 2>&1 || true
    audio_log "PulseAudio sink inputs:"
    pactl list sink-inputs >> "$AUDIO_LOG" 2>&1 || true
    echo "WARNING: Chromium did not create an audio sink input; continuing with silent audio" >&2
    cat /tmp/chrome.log >&2 || true
    AUDIO_MODE="silent"
  fi
  while read -r input_id _; do
    [[ -z "$input_id" ]] && continue
    pactl move-sink-input "$input_id" stream_audio >> "$AUDIO_LOG" 2>&1 || audio_log "ERROR: could not move sink input $input_id to stream_audio"
  done <<< "$AUDIO_INPUTS"
  AUDIO_INPUTS="$(pactl list short sink-inputs 2>/dev/null || true)"
  printf '%s\n' "$AUDIO_INPUTS" >> "$AUDIO_LOG"
  echo "==> PulseAudio sink inputs:"
  printf '%s\n' "$AUDIO_INPUTS"
fi

# Keep the X11 pointer out of the captured content.
if command -v xdotool >/dev/null 2>&1; then
  xdotool mousemove --display "$DISPLAY" "$((WIDTH + 50))" "$((HEIGHT + 50))" >/dev/null 2>&1 || true
fi

if [[ "$AUDIO_MODE" == "file" ]]; then
  audio_log "Starting FFmpeg with local audio files"
  ffmpeg -hide_banner -loglevel error \
    -re -stream_loop -1 -f concat -safe 0 -i "$AUDIO_PLAYLIST" \
    -thread_queue_size 512 -f x11grab -draw_mouse 0 -video_size "${WIDTH}x${HEIGHT}" -framerate "$FPS" -i "$DISPLAY" \
    -map 1:v:0 -map 0:a:0 \
    -c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p \
    -b:v "$BITRATE" -maxrate "$BITRATE" -bufsize 5000k -g $((FPS * 2)) \
    -c:a aac -b:a 128k -ar 44100 \
    -f flv "${YOUTUBE_RTMP_URL}/${YOUTUBE_STREAM_KEY}" \
    >>/tmp/ffmpeg.log 2>&1 &
else
  audio_log "WARNING: Starting FFmpeg with silent audio fallback"
  ffmpeg -hide_banner -loglevel error \
    -f lavfi -i "anullsrc=channel_layout=stereo:sample_rate=44100" \
    -thread_queue_size 512 -f x11grab -draw_mouse 0 -video_size "${WIDTH}x${HEIGHT}" -framerate "$FPS" -i "$DISPLAY" \
    -map 0:a:0 -map 1:v:0 \
    -c:v libx264 -preset ultrafast -tune zerolatency -pix_fmt yuv420p \
    -b:v "$BITRATE" -maxrate "$BITRATE" -bufsize 5000k -g $((FPS * 2)) \
    -c:a aac -b:a 128k -ar 44100 \
    -f flv "${YOUTUBE_RTMP_URL}/${YOUTUBE_STREAM_KEY}" \
    >>/tmp/ffmpeg.log 2>&1 &
fi
FFMPEG_PID=$!
audio_log "FFmpeg started with PID $FFMPEG_PID"
echo "$FFMPEG_PID" > "$PID_FILE"
echo "==> FFmpeg PID $FFMPEG_PID pushing to YouTube"

SEGMENT_SECONDS=$((SEGMENT_MINUTES * 60))
START_TS=$(date +%s)
HANDOFF_AT=$((START_TS + SEGMENT_SECONDS - HANDOFF_SECONDS))
HANDOFF_TRIGGERED=0

should_stop() {
  if [[ -f "$STOP_FLAG" ]]; then
    return 0
  fi
  if [[ "${CHECK_STOP_VIA_API:-1}" == "1" && -n "${GITHUB_TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
    # Repository variable STREAM_ACTIVE=false means operator requested end
    local val
    val=$(curl -sS -H "Authorization: Bearer $GITHUB_TOKEN" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/repos/${GITHUB_REPOSITORY}/actions/variables/STREAM_ACTIVE" \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(d.get('value',''))" 2>/dev/null || true)
    if [[ "$val" == "false" || "$val" == "0" ]]; then
      return 0
    fi
  fi
  return 1
}

trigger_continuation() {
  local next_workflow="${CONTINUE_WORKFLOW:-continue-livestream.yml}"
  local segment_num="${SEGMENT_NUMBER:-1}"
  local next_segment=$((segment_num + 1))
  local event_type="continue-stream"
  if [[ "$next_workflow" == *"livestream.yml" && "$next_workflow" != *"continue"* ]]; then
    event_type="start-stream"
  fi

  echo "==> Handing off to workflow: $next_workflow (segment $next_segment)"
  if [[ -n "${GITHUB_TOKEN:-}" && -n "${GITHUB_REPOSITORY:-}" ]]; then
    if gh workflow run "$next_workflow" \
      --repo "$GITHUB_REPOSITORY" \
      -f segment="$next_segment" \
      -f reason="hourly-handoff"; then
      echo "==> Triggered $next_workflow via workflow_dispatch"
    else
      echo "==> workflow_dispatch failed — falling back to repository_dispatch ($event_type)"
      curl -sS -X POST \
        -H "Authorization: Bearer $GITHUB_TOKEN" \
        -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/${GITHUB_REPOSITORY}/dispatches" \
        -d "{\"event_type\":\"${event_type}\",\"client_payload\":{\"segment\":${next_segment},\"reason\":\"hourly-handoff\"}}"
    fi
  else
    echo "WARN: Cannot trigger continuation without GITHUB_TOKEN/GITHUB_REPOSITORY" >&2
  fi
}

while kill -0 "$FFMPEG_PID" 2>/dev/null; do
  NOW=$(date +%s)
  ELAPSED=$((NOW - START_TS))

  if should_stop; then
    echo "==> Stop requested — ending stream segment"
    touch "$STOP_FLAG"
    break
  fi

  if [[ $HANDOFF_TRIGGERED -eq 0 && $NOW -ge $HANDOFF_AT ]]; then
    touch "$SEGMENT_END_FLAG"
    trigger_continuation
    HANDOFF_TRIGGERED=1
    # Keep streaming briefly so the next runner can connect before we drop
    echo "==> Overlap window ${HANDOFF_SECONDS}s for seamless reconnect"
  fi

  if [[ $ELAPSED -ge $SEGMENT_SECONDS ]]; then
    echo "==> Segment time budget reached"
    break
  fi

  sleep 10
done

if ! kill -0 "$FFMPEG_PID" 2>/dev/null; then
  audio_log "ERROR: FFmpeg exited early; see /tmp/ffmpeg.log"
  echo "ERROR: FFmpeg exited early — see $AUDIO_LOG and /tmp/ffmpeg.log" >&2
  tail -n 50 /tmp/ffmpeg.log || true
  exit 1
fi

echo "==> Stopping FFmpeg for this segment"
kill "$FFMPEG_PID" 2>/dev/null || true
wait "$FFMPEG_PID" 2>/dev/null || true
echo "==> Segment complete"
