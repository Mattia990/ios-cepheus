#!/bin/sh
# Pull the ADSP and SLPI firmware and the cepheus audio configuration off a
# phone booted in TWRP into work/audio/fw/ (gitignored: Qualcomm firmware and
# the phone's own calibration data).
#   tools/cepheus-audio-fw-extract.sh
#
# The ADSP and SLPI images (adsp.mdt + adsp.bNN, slpi.mdt + slpi.bNN) live in
# the modem partition's vfat /image directory on this platform, next to
# modem.mdt.  The CS35L41 speaker amplifier's DSP firmware and the mixer XMLs
# are in the vendor partition.  Nothing is written to the phone; this only
# mounts the partitions read-only and pulls files.
set -eu
cd "$(dirname "$0")/.."
ROOT=$PWD
if [ -d "$ROOT/../platform-tools" ]; then
	PATH="$ROOT/../platform-tools:$PATH"
	export PATH
fi
adb devices | grep -q recovery || { echo "phone not in TWRP/recovery" >&2; exit 1; }

A=$ROOT/work/audio/fw/adsp
S=$ROOT/work/audio/fw/slpi
C=$ROOT/work/audio/fw/cs35l41
E=$ROOT/work/audio/fw/etc
mkdir -p "$A" "$S" "$C" "$E"

# Pull <name>.mdt and <name>.bNN from a mounted firmware directory.
pull_fw() {
	name=$1 dir=$2 src=${3:-}
	[ -n "$src" ] || return 1
	: > "$dir/.list"
	adb shell "ls $src" | grep -E "^$name\\.(mdt|b[0-9a-f]+)$" > "$dir/.list" || true
	[ -s "$dir/.list" ] || { rm -f "$dir/.list"; return 1; }
	while IFS= read -r f; do
		adb pull "$src/$f" "$dir/$f" >/dev/null
	done < "$dir/.list"
	rm -f "$dir/.list"
}

# The modem/firmware partition is vfat with the images under /image.
adb shell 'mkdir -p /tmp/fw; mountpoint -q /tmp/fw || mount -t vfat -o ro /dev/block/by-name/modem /tmp/fw' >/dev/null 2>&1 || true
SRC=
if adb shell 'test -d /tmp/fw/image' >/dev/null 2>&1; then
	SRC=/tmp/fw/image
fi

got_adsp=0
if [ -n "$SRC" ]; then
	pull_fw adsp "$A" "$SRC" && got_adsp=1
	pull_fw slpi "$S" "$SRC" || true
fi
if [ "$got_adsp" = 0 ]; then
	# Some releases keep adsp on its own partition instead (dsp on cepheus).
	for part in adsp dsp; do
		adb shell "mkdir -p /tmp/$part; mountpoint -q /tmp/$part || mount -t vfat -o ro /dev/block/by-name/$part /tmp/$part" >/dev/null 2>&1 || true
		if adb shell "test -d /tmp/$part/image" >/dev/null 2>&1; then
			src=/tmp/$part/image
		elif adb shell "test -f /tmp/$part/adsp.mdt" >/dev/null 2>&1; then
			src=/tmp/$part
		else
			adb shell "mkdir -p /tmp/$part; mountpoint -q /tmp/$part || mount -t ext4 -o ro /dev/block/by-name/$part /tmp/$part" >/dev/null 2>&1 || true
			src=/tmp/$part
		fi
		if pull_fw adsp "$A" "$src"; then
			pull_fw slpi "$S" "$src" || true
			got_adsp=1
			break
		fi
	done
fi
[ "$got_adsp" = 1 ] || { echo "no adsp.mdt in the modem or dsp partition" >&2; exit 1; }
[ -n "$(ls "$S")" ] || echo "warning: no slpi.mdt found; the sensor core firmware may be on another partition" >&2

# The codec firmware and the mixer XMLs are on the vendor partition.
adb shell 'mkdir -p /tmp/vendor; mountpoint -q /tmp/vendor || mount -t ext4 -o ro /dev/block/by-name/vendor /tmp/vendor' >/dev/null 2>&1 || true
V=/tmp/vendor
for f in \
	firmware/cs35l41-dsp1-spk-prot.wmfw \
	firmware/cs35l41-dsp1-spk-prot.bin \
	firmware/cs35l41-dsp1-diag.wmfw \
	firmware/cs35l41-dsp1-diag-z.wmfw \
	firmware/cs35l41-dsp1-diag-z.bin
do
	adb pull "$V/$f" "$C/$(basename "$f")" >/dev/null 2>&1 || true
done
for f in \
	etc/mixer_paths_tavil.xml \
	etc/mixer_paths_overlay_static.xml \
	etc/mixer_paths_overlay_dynamic.xml \
	etc/audio_platform_info.xml \
	etc/audio_policy_configuration.xml \
	etc/acdbdata/adsp_avs_config.acdb
do
	adb pull "$V/$f" "$E/$(basename "$f")" >/dev/null 2>&1 || true
done

echo "adsp:    $(ls "$A" | wc -l | tr -d ' ') files, $(du -sh "$A" | cut -f1)"
echo "slpi:    $(ls "$S" | wc -l | tr -d ' ') files, $(du -sh "$S" | cut -f1)"
echo "cs35l41: $(ls "$C" | wc -l | tr -d ' ') files, $(du -sh "$C" | cut -f1)"
echo "config:  $(ls "$E" | wc -l | tr -d ' ') files, $(du -sh "$E" | cut -f1)"
echo "phone-only data: do not commit work/audio/fw"
