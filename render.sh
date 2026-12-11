#!/usr/bin/env bash
# render.sh - builds a slideshow video with crossfades, optional title card and
# optional background music using only FFmpeg.
#
# Inputs (all optional):
#   assets/images/*.{jpg,jpeg,png,webp}   slides, sorted by filename
#   assets/audio/*.{mp3,wav,m4a,aac,ogg}  background music (first file, looped)
# If assets/images is empty, placeholder slides are generated so the pipeline
# still works out of the box.
#
# Config via environment variables (defaults shown):
#   WIDTH=1920 HEIGHT=1080 FPS=30
#   SLIDE_SECONDS=4      length of each slide (including the crossfade overlap)
#   FADE_SECONDS=1       crossfade duration (must be < SLIDE_SECONDS)
#   TRANSITION=fade      any FFmpeg xfade transition (fade, wipeleft, dissolve, ...)
#   TITLE=""             text shown near the bottom during the first seconds
#   CRF=20 PRESET=medium x264 quality settings
#   OUTPUT=output/video.mp4

set -euo pipefail

WIDTH="${WIDTH:-1920}"
HEIGHT="${HEIGHT:-1080}"
FPS="${FPS:-30}"
SLIDE_SECONDS="${SLIDE_SECONDS:-4}"
FADE_SECONDS="${FADE_SECONDS:-1}"
TRANSITION="${TRANSITION:-fade}"
TITLE="${TITLE:-}"
CRF="${CRF:-20}"
PRESET="${PRESET:-medium}"
OUTPUT="${OUTPUT:-output/video.mp4}"
IMAGE_DIR="${IMAGE_DIR:-assets/images}"
AUDIO_DIR="${AUDIO_DIR:-assets/audio}"
FONT="${FONT:-/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf}"

log() { printf '\n==> %s\n' "$*"; }

command -v ffmpeg >/dev/null || { echo "ffmpeg not found" >&2; exit 1; }

if ! awk -v l="$SLIDE_SECONDS" -v f="$FADE_SECONDS" 'BEGIN{exit !(l>f && f>=0)}'; then
  echo "SLIDE_SECONDS must be greater than FADE_SECONDS" >&2
  exit 1
fi

# Fall back to any bold sans font if the default is missing.
if [ ! -f "$FONT" ] && command -v fc-match >/dev/null; then
  FONT="$(fc-match -f '%{file}' 'sans:bold' 2>/dev/null || true)"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$(dirname "$OUTPUT")"

# ---------------------------------------------------------------- collect media
mapfile -t IMAGES < <(find "$IMAGE_DIR" -maxdepth 1 -type f \
  \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.webp' \) 2>/dev/null | sort)

if [ "${#IMAGES[@]}" -eq 0 ]; then
  log "No images found in $IMAGE_DIR - generating placeholder slides"
  colors=(0x1f3a5f 0x5f1f3a 0x1f5f3a 0x5f4b1f)
  for i in 0 1 2 3; do
    out="$WORK/placeholder_$i.png"
    ffmpeg -hide_banner -loglevel error -y \
      -f lavfi -i "color=c=${colors[$i]}:s=${WIDTH}x${HEIGHT}:d=1" \
      -vf "drawtext=fontfile=${FONT}:text='Slide $((i + 1))':fontcolor=white:fontsize=h/8:x=(w-text_w)/2:y=(h-text_h)/2" \
      -frames:v 1 "$out"
    IMAGES+=("$out")
  done
fi

mapfile -t AUDIOS < <(find "$AUDIO_DIR" -maxdepth 1 -type f \
  \( -iname '*.mp3' -o -iname '*.wav' -o -iname '*.m4a' -o -iname '*.aac' -o -iname '*.ogg' \) 2>/dev/null | sort)
AUDIO_FILE="${AUDIOS[0]:-}"

N=${#IMAGES[@]}
log "Rendering $N slide(s) at ${WIDTH}x${HEIGHT} @ ${FPS}fps"

# ---------------------------------------------------------------- build filters
INPUTS=()
FILTER=""
for i in "${!IMAGES[@]}"; do
  INPUTS+=(-loop 1 -framerate "$FPS" -t "$SLIDE_SECONDS" -i "${IMAGES[$i]}")
  FILTER+="[$i:v]scale=${WIDTH}:${HEIGHT}:force_original_aspect_ratio=decrease,"
  FILTER+="pad=${WIDTH}:${HEIGHT}:(ow-iw)/2:(oh-ih)/2:color=black,setsar=1,fps=${FPS},format=yuv420p[v$i];"
done

STEP=$(awk -v l="$SLIDE_SECONDS" -v f="$FADE_SECONDS" 'BEGIN{printf "%.3f", l-f}')
TOTAL=$(awk -v n="$N" -v l="$SLIDE_SECONDS" -v f="$FADE_SECONDS" 'BEGIN{printf "%.3f", n*l-(n-1)*f}')

LAST="v0"
for ((i = 1; i < N; i++)); do
  OFFSET=$(awk -v s="$STEP" -v i="$i" 'BEGIN{printf "%.3f", s*i}')
  FILTER+="[$LAST][v$i]xfade=transition=${TRANSITION}:duration=${FADE_SECONDS}:offset=${OFFSET}[x$i];"
  LAST="x$i"
done

if [ -n "$TITLE" ]; then
  # textfile= avoids all quoting/escaping problems with user-supplied text
  printf '%s' "$TITLE" > "$WORK/title.txt"
  FILTER+="[$LAST]drawtext=fontfile=${FONT}:textfile=${WORK}/title.txt:fontcolor=white:fontsize=h/14:"
  FILTER+="box=1:boxcolor=black@0.55:boxborderw=24:x=(w-text_w)/2:y=h*0.8:enable='between(t,0.5,3.5)'[vout]"
else
  FILTER+="[$LAST]null[vout]"
fi

ARGS=(-hide_banner -y "${INPUTS[@]}")

if [ -n "$AUDIO_FILE" ]; then
  log "Adding background music: $AUDIO_FILE"
  ARGS+=(-stream_loop -1 -i "$AUDIO_FILE")
  FADE_OUT_START=$(awk -v t="$TOTAL" 'BEGIN{s=t-2; if (s<0) s=0; printf "%.3f", s}')
  FILTER+=";[$N:a]atrim=0:${TOTAL},asetpts=N/SR/TB,afade=t=in:d=1,afade=t=out:st=${FADE_OUT_START}:d=2,loudnorm=I=-16:TP=-1.5:LRA=11[aout]"
fi

ARGS+=(-filter_complex "$FILTER" -map "[vout]")
if [ -n "$AUDIO_FILE" ]; then
  ARGS+=(-map "[aout]" -c:a aac -b:a 192k)
fi
ARGS+=(-c:v libx264 -preset "$PRESET" -crf "$CRF" -pix_fmt yuv420p -r "$FPS"
       -t "$TOTAL" -movflags +faststart "$OUTPUT")

# ---------------------------------------------------------------- render
ffmpeg "${ARGS[@]}"

# Thumbnail from 1 second in (or the start for very short videos)
THUMB="${OUTPUT%.*}.jpg"
ffmpeg -hide_banner -loglevel error -y -ss 1 -i "$OUTPUT" -frames:v 1 -q:v 2 "$THUMB" \
  || ffmpeg -hide_banner -loglevel error -y -i "$OUTPUT" -frames:v 1 -q:v 2 "$THUMB"

log "Done"
if command -v ffprobe >/dev/null; then
  ffprobe -v error -show_entries format=duration,size,bit_rate \
    -show_entries stream=codec_name,width,height -of default=noprint_wrappers=1 "$OUTPUT"
fi
ls -lh "$OUTPUT" "$THUMB"
