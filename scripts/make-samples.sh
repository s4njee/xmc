#!/bin/bash
# Generate the M1 test corpus into samples/media. Every "sync" clip flashes white for one
# frame and beeps at each whole second. Expected properties are in samples/manifest.json.
set -euo pipefail
OUT="$(cd "$(dirname "$0")/.." && pwd)/samples/media"
mkdir -p "$OUT"; cd "$OUT"
BEEP="aevalsrc='if(lt(mod(t,1),0.05),0.5*sin(2*PI*1000*t),0)':s=48000:d=10"
video() { echo "testsrc2=s=$1:r=$2:d=10,drawbox=t=fill:c=white:enable='lt(mod(n,$3),1)'"; }
export FF="ffmpeg -v error -nostdin -y"

jobs=(
"[ -f h264_aac_24.mp4 ] || $FF -f lavfi -i \"$(video 1920x1080 24 24)\" -f lavfi -i \"$BEEP\" -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac h264_aac_24.mp4"
"[ -f hevc10_eac3_60.mkv ] || $FF -f lavfi -i \"$(video 3840x2160 60 60)\" -f lavfi -i \"$BEEP\" -c:v hevc_videotoolbox -profile:v main10 -pix_fmt p010le -b:v 30M -c:a eac3 hevc10_eac3_60.mkv"
"[ -f prores422_pcm_25.mov ] || $FF -f lavfi -i \"$(video 1920x1080 25 25)\" -f lavfi -i \"$BEEP\" -c:v prores_ks -profile:v 2 -pix_fmt yuv422p10le -c:a pcm_s16le prores422_pcm_25.mov"
"[ -f vp9_opus_odd_30.webm ] || $FF -f lavfi -i \"$(video 860x486 30 30)\" -f lavfi -i \"$BEEP\" -vf format=yuv444p,crop=853:479:0:0:exact=1,format=yuv420p -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -pix_fmt yuv420p -c:a libopus vp9_opus_odd_30.webm"
"[ -f av1_flac51_24.mkv ] || $FF -f lavfi -i \"$(video 1280x720 24 24)\" -f lavfi -i \"$BEEP\" -af 'pan=5.1|FC=c0' -c:v libsvtav1 -preset 12 -pix_fmt yuv420p10le -c:a flac av1_flac51_24.mkv"
"[ -f h264_silent_50.mp4 ] || $FF -f lavfi -i \"$(video 1280x720 50 50)\" -c:v libx264 -preset veryfast -pix_fmt yuv420p h264_silent_50.mp4"
"[ -f audio_only.m4a ] || $FF -f lavfi -i \"$BEEP\" -c:a aac audio_only.m4a"
"[ -f short_audio.mp4 ] || $FF -f lavfi -i \"$(video 1280x720 30 30)\" -f lavfi -i \"$BEEP\" -af atrim=0:4 -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac short_audio.mp4"
"[ -f late_audio.mkv ] || $FF -f lavfi -i \"$(video 1280x720 30 30)\" -itsoffset 2 -f lavfi -i \"$BEEP\" -t 10 -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac late_audio.mkv"
"[ -f two_tracks.mkv ] || $FF -f lavfi -i \"$(video 1920x1080 24 24)\" -f lavfi -i \"$BEEP\" -filter_complex '[1:a]asplit[a][b];[b]pan=5.1|FL=c0[c]' -map 0:v -map '[a]' -map '[c]' -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a:0 aac -c:a:1 ac3 -metadata:s:a:0 language=eng -metadata:s:a:1 language=fre two_tracks.mkv"
"[ -f channels71.wav ] || $FF -f lavfi -i \"aevalsrc='0.1*sin(2*PI*200*t)|0.1*sin(2*PI*300*t)|0.1*sin(2*PI*400*t)|0.1*sin(2*PI*500*t)|0.1*sin(2*PI*600*t)|0.1*sin(2*PI*700*t)|0.1*sin(2*PI*800*t)|0.1*sin(2*PI*900*t)':c=7.1:s=48000:d=2\" channels71.wav"
"[ -f mpeg2_1080i25.ts ] || $FF -f lavfi -i \"testsrc2=s=1920x1080:r=50:d=10,drawbox=t=fill:c=white:enable='lt(mod(n,50),2)',interlace=scan=tff\" -f lavfi -i \"$BEEP\" -c:v mpeg2video -flags +ilme+ildct -q:v 3 -pix_fmt yuv420p -c:a mp2 -b:a 192k mpeg2_1080i25.ts"
"[ -f mpeg4_mp3.avi ] || $FF -f lavfi -i \"$(video 640x480 25 25)\" -f lavfi -i \"$BEEP\" -c:v mpeg4 -q:v 4 -c:a libmp3lame mpeg4_mp3.avi"
"[ -f h264_444_10.mkv ] || $FF -f lavfi -i \"$(video 1280x720 24 24)\" -f lavfi -i \"$BEEP\" -c:v libx264 -preset veryfast -pix_fmt yuv444p10le -c:a dca -strict -2 -ac 2 h264_444_10.mkv"
"[ -f hevc12_422.mkv ] || $FF -f lavfi -i \"$(video 1280x720 24 24)\" -c:v libx265 -x265-params log-level=error -preset ultrafast -pix_fmt yuv422p12le hevc12_422.mkv"
"[ -f prores4444_alpha.mov ] || $FF -f lavfi -i \"$(video 640x360 24 24)\" -t 3 -c:v prores_ks -profile:v 4 -pix_fmt yuva444p10le prores4444_alpha.mov"
"[ -f vp8_vorbis.webm ] || $FF -f lavfi -i \"$(video 640x360 30 30)\" -f lavfi -i \"$BEEP\" -c:v libvpx -deadline realtime -cpu-used 8 -b:v 1M -c:a vorbis -strict -2 -ac 2 vp8_vorbis.webm"
"[ -f wmv2_wma.wmv ] || $FF -f lavfi -i \"$(video 640x480 25 25)\" -f lavfi -i \"$BEEP\" -c:v wmv2 -b:v 2M -c:a wmav2 wmv2_wma.wmv"
"[ -f mjpeg_pcm.mov ] || $FF -f lavfi -i \"$(video 640x480 25 25)\" -f lavfi -i \"$BEEP\" -c:v mjpeg -q:v 4 -pix_fmt yuvj422p -c:a pcm_s24le mjpeg_pcm.mov"
"[ -f flv1.flv ] || $FF -f lavfi -i \"$(video 640x480 25 25)\" -f lavfi -i \"$BEEP\" -c:v flv -q:v 4 -c:a aac flv1.flv"
"[ -f ffv1_rgb.mkv ] || $FF -f lavfi -i \"$(video 320x240 24 24)\" -t 3 -c:v ffv1 -pix_fmt bgr0 ffv1_rgb.mkv"
"[ -f anamorphic.mpg ] || $FF -f lavfi -i \"$(video 720x576 25 25),setsar=64/45\" -f lavfi -i \"$BEEP\" -c:v mpeg2video -q:v 3 -c:a ac3 anamorphic.mpg"
"[ -f song.flac ] || $FF -f lavfi -i \"$BEEP\" song.flac"
"[ -f song.mp3 ] || $FF -f lavfi -i \"$BEEP\" -c:a libmp3lame song.mp3"
"[ -f vfr.mp4 ] || $FF -f lavfi -i \"testsrc2=s=1280x720:r=60:d=10,select='if(lt(t,5),not(mod(n,6)),1)'\" -f lavfi -i \"$BEEP\" -fps_mode vfr -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac vfr.mp4"
"[ -f audio_hole.mkv ] || $FF -f lavfi -i \"testsrc2=s=640x360:r=24:d=20\" -f lavfi -i \"aevalsrc='0.3*sin(2*PI*440*t)':s=48000:d=1\" -c:v libx264 -preset veryfast -b:v 2M -pix_fmt yuv420p -c:a aac audio_hole.mkv"
)
printf '%s\0' "${jobs[@]}" | xargs -0 -n1 -P3 bash -c

# Phone video: stored sideways, with a display matrix.
[ -f rotated90.mp4 ] || $FF -display_rotation -90 -i h264_silent_50.mp4 -c copy rotated90.mp4

# Subtitles: text, styled with an embedded font, and Blu-ray pictures; plus files next to a video.
if [ ! -f subs.mkv ]; then
  T="$(mktemp -d)"
  printf '1\n00:00:01,000 --> 00:00:02,000\nHello <i>there</i>\n\n2\n00:00:04,000 --> 00:00:05,500\nSecond line\n' > "$T/a.srt"
  # A system font under a name that no installed font has, to prove that the embedded one is used.
  LC_ALL=C perl -pe 's/Chalkduster/Xmcduster00/g; s/\0C\0h\0a\0l\0k\0d\0u\0s\0t\0e\0r/\0X\0m\0c\0d\0u\0s\0t\0e\0r\x000\x000/g' \
    /System/Library/Fonts/Supplemental/Chalkduster.ttf > "$T/font.ttf"
  cat > "$T/b.ass" <<'ASS'
[Script Info]
ScriptType: v4.00+
PlayResX: 1280
PlayResY: 720

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Xmcduster00,60,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,10,10,10,1
Style: Plain,Helvetica,60,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,2,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:02.00,Plain,,0,0,0,,{\an7\pos(320,180)\p1\1c&H0000FF&}m 0 0 l 100 0 100 50 0 50{\p0}
Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,Handgloves
Dialogue: 0,0:00:05.00,0:00:06.00,Plain,,0,0,0,,Handgloves
ASS
  python3 "$(dirname "$OUT")/../scripts/make-pgs.py" "$T/c.sup"
  $FF -i h264_silent_50.mp4 -i "$T/a.srt" -i "$T/b.ass" -i "$T/c.sup" -map 0 -map 1 -map 2 -map 3 -c copy \
    -attach "$T/font.ttf" -metadata:s:t mimetype=font/ttf -metadata:s:t filename=font.ttf \
    -metadata:s:s:0 language=eng -metadata:s:s:1 language=jpn -metadata:s:s:2 language=fre \
    -disposition:s:0 0 -disposition:s:1 0 -disposition:s:2 0 subs.mkv
  ln -f h264_silent_50.mp4 movie.mp4
  cp "$T/a.srt" movie.en.srt
  printf '1\n00:00:01,000 --> 00:00:02,000\n\xc7a va tr\xe8s bien\n' > movie.fr.srt # Latin-1
  rm -r "$T"
fi

# Chapters.
if [ ! -f chapters.mkv ]; then
  printf ';FFMETADATA1\ntitle=Chapter test\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=4000\ntitle=Opening\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=4000\nEND=10000\ntitle=Ending\n' > chapters.txt
  $FF -i h264_aac_24.mp4 -i chapters.txt -map 0 -map_metadata 1 -map_chapters 1 -c copy chapters.mkv
  rm chapters.txt
fi

# Two recordings joined end to end: the clock jumps back in the middle.
if [ ! -f discontinuity.ts ]; then
  for i in 1 2; do $FF -ss $((i * 2 - 2)) -t 4 -i h264_aac_24.mp4 -c:v libx264 -preset veryfast -c:a aac -output_ts_offset $((i == 1 ? 5000 : 10)) part$i.ts; done
  cat part1.ts part2.ts > discontinuity.ts
  rm part1.ts part2.ts
fi

# 8K.
[ -f hevc_8k.mp4 ] || $FF -f lavfi -i testsrc2=s=7680x4320:r=30:d=4 -c:v hevc_videotoolbox -b:v 80M -tag:v hvc1 hevc_8k.mp4

# HTTP live streaming: plain and encrypted, in a folder of their own.
if [ ! -f ../hls/plain.m3u8 ]; then
  mkdir -p ../hls
  $FF -i h264_aac_24.mp4 -c:v libx264 -preset veryfast -g 48 -c:a aac -f hls -hls_time 2 -hls_playlist_type vod \
    -hls_segment_filename ../hls/plain%d.ts ../hls/plain.m3u8
  head -c 16 /dev/urandom > ../hls/key.bin
  printf 'key.bin\n../hls/key.bin\n' > ../hls/keyinfo
  $FF -i h264_aac_24.mp4 -c:v libx264 -preset veryfast -g 48 -c:a aac -f hls -hls_time 2 -hls_playlist_type vod \
    -hls_key_info_file ../hls/keyinfo -hls_segment_filename ../hls/secret%d.ts ../hls/secret.m3u8
fi

# Broken on purpose: cut off mid-file, and not media at all.
[ -f truncated.mkv ] || head -c 400000 av1_flac51_24.mkv > truncated.mkv
[ -f garbage.mp4 ] || head -c 100000 /dev/urandom > garbage.mp4
ls -lh
