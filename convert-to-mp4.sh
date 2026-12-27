#!/usr/bin/env bash

set -e
set -o pipefail

usage="
Usage: ${0##*/} [OPTION]... input output
Convert to mp4 format fit for online viewing.

OPTION:
    -y, --yes     yes to all questions, overwrite output file without asking.
    -c, --codec=CODEC   codec to use: h264 or hevc/h265, default to h264.
    -a, --audio   audio codec to use, default to aac.
    -p, --pix_fmt pix_fmt to use, default to yuv420p.
    -v, --verbose show full ffmpeg logs.
"

# shellcheck source=/dev/null
. "$(dirname "$(realpath "$0")")/base-for-all.sh"

getopt_from_usage "$usage" "$@"
require_basic_commands
# require_command

FFMPEG="${FFMPEG:-ffmpeg}"
FFPROBE="${FFPROBE:-ffprobe}"

input="${PARAMS[0]}"
output="${PARAMS[1]}"
if ! [ -f "$input" ]; then
	echo >&2 "Not a file: $input"
	exit 1
fi

if [ -z "$output" ]; then
	echo >&2 "output not set, try --help for more information"
	exit 1
fi

case "$CODEC" in
h264 | "")
	CODEC="h264"
	;;
hevc | h265)
	CODEC="hevc"
	;;
*)
	echo >&2 "unknown codec: $CODEC, select h264, hevc or h265"
	exit 1
	;;
esac

# Chrome plays HEVC in MP4 when the sample entry is hvc1.
VIDEO_TAG_ARGS=()
if [ "$CODEC" = "hevc" ]; then
	VIDEO_TAG_ARGS=(-tag:v hvc1)
fi

case "$AUDIO_CODEC" in
aac | "")
	AUDIO_CODEC="aac"
	;;
*)
	echo >&2 "unknown audio codec: $AUDIO_CODEC, aac is supported"
	exit 1
	;;
esac

case "$PIX_FMT" in
yuv420p | "")
	PIX_FMT="yuv420p"
	;;
*)
	echo >&2 "unknown pix_fmt: $PIX_FMT, yuv420p is supported"
	exit 1
	;;
esac

YESOPTION=
if istrue "$YES"; then
	YESOPTION='-y'
fi

loglevel=(-loglevel warning -stats)
if istrue "$VERBOSE"; then
	loglevel=()
fi

ffmpeg_pid=""

on_signal() {
	local sig="$1"
	trap - INT TERM
	if [ -n "$ffmpeg_pid" ] && kill -0 "$ffmpeg_pid" 2>/dev/null; then
		kill -s "$sig" "$ffmpeg_pid" 2>/dev/null || true
		wait "$ffmpeg_pid" 2>/dev/null || true
	fi
	if [ "$sig" = INT ]; then
		# Die from SIGINT so a parent for/while loop also stops.
		kill -INT $$
	fi
	exit 143
}

trap 'on_signal INT' INT
trap 'on_signal TERM' TERM

# Run ffmpeg in the background and wait, so Ctrl+C can stop the script
# instead of being swallowed while bash waits for a foreground ffmpeg.
vexec() {
	local status=0
	printf >&2 '%q ' "$@"
	printf >&2 "\n"
	"$@" &
	ffmpeg_pid=$!
	wait "$ffmpeg_pid" || status=$?
	ffmpeg_pid=""
	return "$status"
}

audio_codec() {
	"$FFPROBE" -v error -select_streams a:0 \
		-show_entries \
		stream=codec_name -of \
		default=noprint_wrappers=1:nokey=1 \
		"$1"
}

video_codec() {
	"$FFPROBE" -v error -select_streams v:0 \
		-show_entries \
		stream=codec_name -of \
		default=noprint_wrappers=1:nokey=1 \
		"$1"
}

pix_fmt() {
	"$FFPROBE" -v error -select_streams v:0 -show_entries stream=pix_fmt -of default=noprint_wrappers=1:nokey=1 "$1"
}

video_tag() {
	"$FFPROBE" -v error -select_streams v:0 -show_entries stream=codec_tag_string -of default=noprint_wrappers=1:nokey=1 "$1"
}

just_copy() {
	echo >&2 "just copy file: $1 -> $2"
	if istrue "$YES"; then
		cp -f -- "$1" "$2"
	else
		cp -- "$1" "$2"
	fi
}

copy_encode() {
	local args
	args=(
		"$FFMPEG" -hide_banner "${loglevel[@]}" $YESOPTION
		-i "$1" -map 0 -map -0:d
		# video
		-c:v copy
		"${VIDEO_TAG_ARGS[@]}"
		# audio
		-c:a copy
		# subtitles
		-c:s mov_text
		# move moov to the beginning of the file to improve online viewing experience
		-movflags +faststart
		"$2"
	)
	vexec "${args[@]}"
}

copy_video_encode() {
	local args
	args=(
		"$FFMPEG" -hide_banner "${loglevel[@]}" $YESOPTION
		-i "$1" -map 0 -map -0:d
		# video
		-c:v copy
		"${VIDEO_TAG_ARGS[@]}"
		# audio
		-c:a aac -b:a 192k
		# subtitles
		-c:s mov_text
		# move moov to the beginning of the file to improve online viewing experience
		-movflags +faststart
		"$2"
	)
	vexec "${args[@]}"
}

qsv_hw_encode() {
	local args
	args=(
		"$FFMPEG" -hide_banner "${loglevel[@]}" $YESOPTION
		-hwaccel qsv -hwaccel_output_format qsv
		-i "$1" -map 0 -map -0:d
		# h264_qsv needs 8-bit nv12; convert 10-bit sources on GPU
		-vf scale_qsv=format=nv12
		# video
		-c:v ${CODEC}_qsv -global_quality 20
		"${VIDEO_TAG_ARGS[@]}"
		# audio
		-c:a aac -b:a 192k
		# subtitles
		-c:s mov_text
		# move moov to the beginning of the file to improve online viewing experience
		-movflags +faststart
		"$2"
	)
	vexec "${args[@]}"
}

qsv_encode() {
	local args
	args=(
		"$FFMPEG" -hide_banner "${loglevel[@]}" $YESOPTION
		-i "$1" -map 0 -map -0:d
		# software decode, then hand nv12 frames to QSV encoder
		-vf format=nv12
		# video
		-c:v ${CODEC}_qsv -global_quality 20
		"${VIDEO_TAG_ARGS[@]}"
		# audio
		-c:a aac -b:a 192k
		# subtitles
		-c:s mov_text
		# move moov to the beginning of the file to improve online viewing experience
		-movflags +faststart
		"$2"
	)
	vexec "${args[@]}"
}

software_encode() {
	local encoder args
	encoder="libx264"
	if [ "$CODEC" = "hevc" ]; then
		encoder="libx265"
	fi
	args=(
		"$FFMPEG" -hide_banner "${loglevel[@]}" $YESOPTION
		-i "$1" -map 0 -map -0:d
		# video
		-c:v "$encoder" -crf 20 -pix_fmt yuv420p
		"${VIDEO_TAG_ARGS[@]}"
		# audio
		-c:a aac -b:a 192k
		# subtitles
		-c:s mov_text
		# move moov to the beginning of the file to improve online viewing experience
		-movflags +faststart
		"$2"
	)
	vexec "${args[@]}"
}

hw_encode() {
	local existed=0
	if [ -e "$output" ]; then
		existed=1
	fi

	if support_hwaccel "cuda"; then
		cude_encode "$input" "$output"
		return
	fi

	if support_hwaccel "qsv"; then
		if qsv_hw_encode "$input" "$output"; then
			return 0
		fi
		# Do not replace a file that already existed unless overwrite was allowed.
		if [ "$existed" -eq 1 ] && ! istrue "$YES"; then
			return 1
		fi
		echo >&2 "qsv hardware transcode failed, retry with software decode"
		rm -f -- "$output"
		YESOPTION='-y'
		if qsv_encode "$input" "$output"; then
			return 0
		fi
		echo >&2 "qsv encode failed, fallback to software encode"
		rm -f -- "$output"
		software_encode "$input" "$output"
		return
	fi

	software_encode "$input" "$output"
}

cude_encode() {
	local args
	args=(
		"$FFMPEG" -hide_banner "${loglevel[@]}" $YESOPTION
		-hwaccel cuda
		-i "$1" -map 0 -map -0:d
		-c:v ${CODEC}_nvenc -cq 20 -pix_fmt "$PIX_FMT"
		"${VIDEO_TAG_ARGS[@]}"
		# audio
		-c:a aac -b:a 192k
		# 字幕
		-c:s mov_text
		# 将视频文件的元信息（moov 块）移动到文件开头。这样，浏览器无需加载完整视频就能开始播放和跳转，极大提升在线观看体验
		-movflags +faststart
		"$2"
	)
	vexec "${args[@]}"
}

is_faststart() {
	local pat
	# moov appears before mdat means faststart
	pat=$("$FFMPEG" -v trace -i "$1" 2>&1 | grep -o -e type:\'mdat\' -e type:\'moov\' | xargs)
	echo >&2 "is_faststart: ${pat}"
	case "$pat" in
	*moov*mdat*)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

is_mp4_format() {
	local fmt
	fmt=$("$FFPROBE" -v error -select_streams v:0 -show_entries format=format_name -of default=noprint_wrappers=1:nokey=1 "$1")
	echo >&2 "video_format: $fmt"
	case "$fmt" in
	*mp4*)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

support_hwaccel() {
	"$FFMPEG" -hide_banner -hwaccels 2>&1 | grep -q "$1" >/dev/null 2>&1
}

codec="$(video_codec "$input")_$(audio_codec "$input")"
pix_fmt="$(pix_fmt "$input")"
echo >&2 "-- PIX_FMT: ${pix_fmt}"
codec="${codec}_${pix_fmt}"
if is_faststart "$input"; then
	codec="${codec}_faststart"
else
	codec="${codec}_notfaststart"
fi
if is_mp4_format "$input"; then
	codec="${codec}_mp4"
else
	codec="${codec}_notmp4"
fi
if [ "$CODEC" = "hevc" ]; then
	codec="${codec}_$(video_tag "$input")"
fi

echo >&2 "-- CODEC: ${codec}"

ready_suffix=""
if [ "$CODEC" = "hevc" ]; then
	ready_suffix="_hvc1"
fi

case "$codec" in
${CODEC}_${AUDIO_CODEC}_${PIX_FMT}_faststart_mp4${ready_suffix})
	just_copy "$input" "$output"
	;;
${CODEC}_${AUDIO_CODEC}_${PIX_FMT}_*)
	copy_encode "$input" "$output"
	;;
${CODEC}_*_${PIX_FMT}_*)
	copy_video_encode "$input" "$output"
	;;
*)
	hw_encode
	;;
esac
