#!/bin/bash
# =============================================================================
# combine-multiboard.sh
#
# Combine the per-board SeedSigner OS images into ONE image that boots on every
# supported Raspberry Pi, so a user no longer has to work out which of the four
# downloads matches their board.
#
# This is a pure ASSEMBLY pass over images that have already been built. It
# reads the published per-board .img files out of images/ and never rebuilds
# them, so every per-board Buildroot target and every per-board image stays
# byte-for-byte unchanged. It can therefore also repackage an already released
# set of images without rebuilding anything:
#
#   # drop the four published seedsigner_os.0.8.7.<board>.img files in images/
#   VERSION=0.8.7 ./combine-multiboard.sh
#
# or run it as part of a build:  ./build.sh --all --multiboard
#
#
# HOW ONE CARD BOOTS FOUR ARCHITECTURES
# -------------------------------------
# Each board's operating-system files (kernel, DTBs, cmdline.txt, overlays) go
# into their own subdirectory named after the build target, and the generated
# config.txt points each Pi model at its own subdirectory with `os_prefix`. The
# firmware reads config.txt, matches the model filter sections for the board it
# is running on, and loads ONLY the files those sections name -- the other
# boards' kernels are never read.
#
# That is what keeps RAM use identical to a single-board image. SeedSigner OS
# embeds the whole rootfs in the kernel (CONFIG_INITRAMFS_SOURCE), so a zImage
# is ~30MB on the card and unpacks to a few hundred MB of RAM; loading more than
# one would not fit on a 512MB board. Bundling the other three costs card space,
# not RAM.
#
# Firmware blobs (bootcode.bin, start*.elf, fixup*.dat) stay at the FAT root,
# because os_prefix applies only to "operating system files", which the
# Raspberry Pi documentation defines as kernels, initramfs, cmdline.txt, .dtbs
# and overlays. start_x.elf and start4x.elf coexist in one directory here
# exactly as they do on a stock Raspberry Pi OS card.
#
# The generated config.txt is DERIVED from the config.txt inside each per-board
# image (which Buildroot installs from opt/<board>/board/boot_config.txt), never
# hardcoded here. Editing a board's boot_config.txt is therefore all it takes;
# this script keeps working across changes to the boot settings.
#
# Reproducibility mirrors opt/<board>/board/post-image-seedsigner.sh: fixed file
# timestamps, fixed MBR id and volume id, sorted globbing, no wall-clock inputs.
# The same four input images always produce the same output image.
#
# Design notes and the on-hardware test matrix: docs/multiboard_image.md
# =============================================================================

set -o errexit -o nounset -o pipefail

# Deterministic glob/sort order regardless of the build host's locale.
export LC_ALL=C

log() { echo "[combine] $*"; }
die() { echo "[combine] ERROR: $*" >&2; exit 1; }


# --- routing table -----------------------------------------------------------
#
# Board build -> the config.txt model filter sections that must route to it.
# Tokens are from the "Model filters" table in the Raspberry Pi config.txt
# documentation:
#
#   [pi1]  1A, 1B, 1A+, 1B+, CM1
#   [pi0]  Zero, Zero W, and ALSO Zero 2 W
#   [pi2]  2B, both its BCM2836 and its BCM2837 revision
#   [pi3]  3B, 3B+, 3A+, CM3, CM3+          ([pi3+] also sees [pi3])
#   [pi02] Zero 2 W                          (CM0 also sees [pi02])
#   [pi4]  4B, 400, CM4, CM4S
#
# so these six sections cover every model the four builds support, including the
# compute modules and the Pi 400, without naming them one by one.
#
# ORDER IS LOAD-BEARING, twice over: config.txt is applied top to bottom, and
# some models read more than one section. A Zero 2 W matches [pi0] as well as
# [pi02], so [pi02] has to come later to win -- see TOKEN_INHERITS below.
BOARDS=(pi0 pi2 pi02w pi4)
declare -A FILTERS=(
  [pi0]="pi1 pi0"
  [pi2]="pi2"
  [pi02w]="pi3 pi02"
  [pi4]="pi4"
)
declare -A MODELS=(
  [pi0]="Pi 1 B/B+, Zero, Zero W, CM1"
  [pi2]="Pi 2 B"
  [pi02w]="Zero 2 W, Pi 3 B/B+/A+, CM3/CM3+, CM0"
  [pi4]="Pi 4 B, Pi 400, CM4/CM4S"
)

# Model filters whose boards have ALREADY read an earlier board's section by the
# time they get here, and which board that was. A Zero 2 W reads [pi0] before it
# reads [pi02], so [pi02] has to undo whatever [pi0] set that the pi02w build
# does not want. The Raspberry Pi docs give the same advice for overlapping
# filters: "apply the setting to the base model, then revert the setting for all
# models that read the base model's filters".
declare -A TOKEN_INHERITS=( [pi02]="pi0" )

# Firmware defaults used to revert a leaked setting (see TOKEN_INHERITS). Only
# single-valued settings can be reverted by re-asserting a value; an additive
# dtoverlay=/dtparam= line cannot be un-applied, so those are handled by not
# emitting them a second time instead.
declare -A NEUTRAL=( [force_turbo]=0 )

# Settings handled by bootcode.bin / the EEPROM bootloader rather than by
# start*.elf, per the config.txt documentation. Where every non-Pi4 board agrees
# on a value, it is also emitted in a leading UNFILTERED [all] block so that the
# earliest boot stage sees it even if that stage does not evaluate model filters.
# The [pi4] section still overrides them for the Pi 4, which has no bootcode.bin
# and whose EEPROM bootloader must evaluate [pi4] for os_prefix to work at all.
BOOTLOADER_KEYS=(start_file fixup_file start_x start_debug gpu_mem gpu_mem_256
                 gpu_mem_512 gpu_mem_1024 total_mem sdram_freq bootcode_delay
                 uart_2ndstage)

# Reproducibility: same values as post-image-seedsigner.sh.
disk_timestamp="2023/01/01T12:15:05"
disk_id="ba5eba11"
volume_label="SEEDSIGNROS"


# --- helpers -----------------------------------------------------------------
sectorsToBlocks() { echo $(( ( "$1" * 512 ) / 1024 )); }
sectorsToBytes()  { echo $(( "$1" * 512 )); }
fat_offset()      { echo $(( $(/sbin/fdisk -l -o Start "$1" | tail -n 1) * 512 )); }

is_board()    { local x; for x in "${BOARDS[@]}";  do [[ "$x" == "$1" ]] && return 0; done; return 1; }
in_present()  { local x; for x in "${present[@]}"; do [[ "$x" == "$1" ]] && return 0; done; return 1; }
img_for()     { echo "${IMAGES_DIR}/seedsigner_os.${VERSION}.${1}.img"; }
cfg_for()     { echo "${WORK}/cfg/${1}.txt"; }

# A config.txt reduced to its settings: comments and blank lines dropped,
# original order kept. awk rather than sed because a boot_config.txt commonly has
# no trailing newline on its last line, which sed would faithfully reproduce --
# leaving the last setting unterminated and `read` skipping it.
settings() {
  awk '{ sub(/[[:space:]]*#.*$/, ""); gsub(/^[[:space:]]+|[[:space:]]+$/, ""); if (length($0)) print }' "$1"
}
# dtoverlay=/dtparam= lines accumulate instead of replacing each other.
is_additive() {
  case "${1%%=*}" in dtoverlay|dtparam|device_tree_overlay) return 0 ;; *) return 1 ;; esac
}
additive_lines() { local l; while read -r l; do if is_additive "$l"; then echo "$l"; fi; done < <(settings "$1"); }
single_keys()    { local l; while read -r l; do if ! is_additive "$l"; then echo "${l%%=*}"; fi; done < <(settings "$1") | sort -u; }
value_of()       { settings "$1" | { grep -E "^${2}=" || true; } | tail -n 1 | cut -d= -f2-; }


# --- 1. what are we combining? -----------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGES_DIR="${IMAGES_DIR:-${SCRIPT_DIR}/../images}"
[[ -d "$IMAGES_DIR" ]] || die "images directory not found: ${IMAGES_DIR}"
IMAGES_DIR="$(cd "$IMAGES_DIR" && pwd)"

# VERSION is the middle field of seedsigner_os.<version>.<board>.img: the app
# release, branch or commit id the images were built from. build.sh passes it;
# a standalone run can pass it or let it be detected from images/.
VERSION="${VERSION:-${BRANCH:-}}"
if [[ -z "$VERSION" ]]; then
  candidates=()
  for f in "${IMAGES_DIR}"/seedsigner_os.*.img; do
    [[ -e "$f" ]] || continue
    stem="$(basename "$f" .img)"; stem="${stem#seedsigner_os.}"
    if is_board "${stem##*.}"; then candidates+=("${stem%.*}"); fi
  done
  [[ ${#candidates[@]} -gt 0 ]] || die "no seedsigner_os.<version>.<board>.img files in ${IMAGES_DIR}"
  mapfile -t versions < <(printf '%s\n' "${candidates[@]}" | sort -u)
  [[ ${#versions[@]} -eq 1 ]] || die "images/ holds more than one version (${versions[*]}); set VERSION=<version>"
  VERSION="${versions[0]}"
fi
OUT_IMG="${IMAGES_DIR}/seedsigner_os.${VERSION}.multiboard.img"

# MULTIBOARD_BOARDS ("pi0 pi02w") selects the buckets explicitly and fails if one
# of them is missing; build.sh passes the boards it actually built this run so a
# stale image left over in images/ cannot leak into the combined image. Without
# it, whichever per-board images are present are used. Either way the canonical
# BOARDS order is preserved, because section order in config.txt matters.
requested=""
[[ -n "${MULTIBOARD_BOARDS:-}" ]] && requested=" ${MULTIBOARD_BOARDS} "
present=()
for b in "${BOARDS[@]}"; do
  if [[ -n "$requested" && "$requested" != *" ${b} "* ]]; then continue; fi
  if [[ -f "$(img_for "$b")" ]]; then
    present+=("$b")
    log "include ${b} -> ${b}/  (${MODELS[$b]})"
  elif [[ -n "$requested" ]]; then
    die "board ${b} was requested but $(basename "$(img_for "$b")") is missing"
  else
    log "skip    ${b}  (no $(basename "$(img_for "$b")"))"
  fi
done
[[ ${#present[@]} -ge 1 ]] || die "no per-board images for version ${VERSION} in ${IMAGES_DIR}"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
ROOT="${WORK}/root"          # files that belong at the FAT root
STAGE="${WORK}/stage"        # per-board os_prefix subdirectories
mkdir -p "$ROOT" "$STAGE" "${WORK}/cfg"


# --- 2. take each per-board image apart --------------------------------------
# Everything on a per-board image's boot partition is one of:
#   os files      -> namespaced under <board>/ (os_prefix covers these)
#   config.txt    -> input to the merged config.txt generated below
#   firmware blob -> the FAT root, shared, must be identical across boards
for b in "${present[@]}"; do
  src="$(img_for "$b")"
  off="$(fat_offset "$src")"
  raw="${WORK}/raw/${b}"
  stage="${STAGE}/${b}"
  mkdir -p "$raw" "$stage"

  log "extract ${b} from $(basename "$src") (FAT at byte ${off})"
  mcopy -s -i "${src}@@${off}" "::*" "${raw}/" || die "${b}: could not read the boot partition"

  shopt -s nullglob
  for f in "${raw}"/*; do
    name="$(basename "$f")"
    case "$name" in
      zImage|*.dtb|cmdline.txt) mv "$f" "${stage}/${name}" ;;
      overlays)                 mv "$f" "${stage}/overlays" ;;
      config.txt)               mv "$f" "$(cfg_for "$b")" ;;
      *)
        # Shared firmware. Boards that ship the same blob must ship the same
        # bytes, otherwise one of them would silently boot the other's firmware.
        if [[ -e "${ROOT}/${name}" ]]; then
          cmp -s "$f" "${ROOT}/${name}" \
            || die "${b} ships a different ${name} than an earlier board; cannot share one FAT root"
        else
          mv "$f" "${ROOT}/${name}"
        fi
        ;;
    esac
  done
  shopt -u nullglob

  [[ -f "$(cfg_for "$b")" ]] || die "${b}: no config.txt on the boot partition"

  # os_prefix is IGNORED for overlays unless <os_prefix>overlays/README exists
  # ("Unless ${os_prefix}${overlay_prefix}README exists, overlays are shared
  # with the main OS"). Without it the firmware looks for /overlays at the FAT
  # root, which this image deliberately does not have, and then drops every
  # dtoverlay= line without reporting an error. The per-board images ship the
  # rpi-firmware README already; create one if a build ever stops doing so.
  mkdir -p "${stage}/overlays"
  if [[ ! -f "${stage}/overlays/README" ]]; then
    printf '%s\n' \
      'This file must exist for the firmware to honour os_prefix for overlays.' \
      'See overlay_prefix in the Raspberry Pi config.txt documentation.' \
      > "${stage}/overlays/README"
  fi
done


# --- 3. generate the merged config.txt ---------------------------------------
# Each board's own settings are re-emitted verbatim inside its model filter
# sections, so a board gets exactly what its single-board image gave it, plus
# the os_prefix that points it at its own subdirectory.
for b in "${present[@]}"; do
  if grep -qE '^[[:space:]]*\[' "$(cfg_for "$b")"; then
    die "${b}/board/boot_config.txt already uses conditional filters; they cannot be nested inside the merged config.txt"
  fi
done

emit_config() {
  cat <<HDR
# SeedSigner OS ${VERSION} -- unified multi-board image.
#
# GENERATED by opt/combine-multiboard.sh from the config.txt of each per-board
# image; edit opt/<board>/board/boot_config.txt instead of editing this file.
#
# Every model filter section below sets os_prefix, so the firmware loads only
# that board's kernel, DTBs, cmdline.txt and overlays out of its own
# subdirectory, and only that board's kernel is ever read into RAM. The firmware
# blobs at the root of this partition are shared and are not affected by
# os_prefix.
#
# Boards in this image: ${present[*]}
HDR

  # Bootloader-stage settings, unfiltered, where all non-Pi4 boards agree.
  local -a prelude=()
  local -a nonpi4=()
  local b k v bv agree
  for b in "${present[@]}"; do
    if [[ "$b" != "pi4" ]]; then nonpi4+=("$b"); fi
  done
  if [[ ${#nonpi4[@]} -gt 0 ]]; then
    for k in "${BOOTLOADER_KEYS[@]}"; do
      v=""; agree=1
      for b in "${nonpi4[@]}"; do
        bv="$(value_of "$(cfg_for "$b")" "$k")"
        if [[ -z "$bv" ]]; then agree=0; break; fi
        if [[ -z "$v" ]]; then v="$bv"; fi
        if [[ "$bv" != "$v" ]]; then agree=0; break; fi
      done
      if [[ $agree -eq 1 && -n "$v" ]]; then prelude+=("${k}=${v}"); fi
    done
  fi
  if [[ ${#prelude[@]} -gt 0 ]]; then
    echo ""
    echo "# --- read by bootcode.bin / the EEPROM bootloader, so kept unfiltered ---"
    echo "# (the [pi4] section overrides these where the Pi 4 differs)"
    echo "[all]"
    printf '%s\n' "${prelude[@]}"
  fi

  local f parent leaked reverts
  for b in "${present[@]}"; do
    echo ""
    echo "# --- ${MODELS[$b]} -> ${b}/ ---"
    for f in ${FILTERS[$b]}; do
      echo "[${f}]"
      echo "os_prefix=${b}/"
      parent="${TOKEN_INHERITS[$f]:-}"
      if [[ -n "$parent" ]] && in_present "$parent"; then
        # These models already applied [$parent]'s section. Do not repeat its
        # additive lines (they would be applied twice), and reset the settings it
        # made that this board does not want.
        echo "# these models also read [${parent}] above"
        settings "$(cfg_for "$b")" | { grep -vxF -f <(additive_lines "$(cfg_for "$parent")") || true; }
        leaked="$(additive_lines "$(cfg_for "$parent")" | { grep -vxF -f <(additive_lines "$(cfg_for "$b")") || true; })"
        [[ -z "$leaked" ]] || die "[${parent}] applies '${leaked//$'\n'/, }', which ${b} does not want and an additive setting cannot undo"
        reverts="$(comm -23 <(single_keys "$(cfg_for "$parent")") <(single_keys "$(cfg_for "$b")"))"
        while read -r k; do
          [[ -n "$k" ]] || continue
          [[ -v NEUTRAL[$k] ]] \
            || die "[${parent}] sets '${k}', which ${b} does not; add ${k}'s firmware default to NEUTRAL in combine-multiboard.sh"
          echo "${k}=${NEUTRAL[$k]}"
        done <<< "$reverts"
      else
        settings "$(cfg_for "$b")"
      fi
    done
  done

  echo ""
  echo "# reset the filter so nothing added later is model specific"
  echo "[all]"
}
emit_config > "${ROOT}/config.txt"


# --- 4. pre-flight ------------------------------------------------------------
# An os_prefix the firmware cannot use is not an error it reports: it silently
# falls back, and the only symptom is a board that boots wrong or not at all.
# Check here rather than on a user's card.
for b in "${present[@]}"; do
  stage="${STAGE}/${b}"
  [[ -f "${stage}/zImage" ]] || die "${b}: no zImage was extracted"
  # "unless the expected kernel and .dtb can be found at the new location, the
  # prefix is ignored" -- so a bucket with no DTB would fall back to the root.
  compgen -G "${stage}/*.dtb" > /dev/null || die "${b}: no .dtb was extracted"
  [[ -f "${stage}/overlays/README" ]] || die "${b}: overlays/README missing"
  # Every overlay the board asks for has to resolve inside its own overlays/.
  while read -r line; do
    ov="${line#dtoverlay=}"; ov="${ov%%,*}"
    [[ -n "$ov" ]] || continue
    [[ -f "${stage}/overlays/${ov}.dtbo" ]] \
      || die "${b} asks for dtoverlay=${ov} but ${b}/overlays/${ov}.dtbo is missing (the firmware would drop it silently)"
  done < <(settings "$(cfg_for "$b")" | { grep -E '^dtoverlay=' || true; })
done
# The generated config.txt must not point anywhere that does not exist.
while read -r prefix; do
  [[ -d "${STAGE}/${prefix%/}" ]] || die "config.txt sets os_prefix=${prefix} but no such directory was staged"
done < <(grep -E '^os_prefix=' "${ROOT}/config.txt" | cut -d= -f2- | sort -u)


# --- 5. build the combined FAT image ------------------------------------------
# Sized from the real staged payload -- never from the per-board image size,
# which only ever held one kernel. The margin covers the two FATs plus the
# per-file cluster slack of ~330 small overlays per board.
payload_kb="$(du -sk "$STAGE" "$ROOT" | awk '{s+=$1} END {print s}')"
size_mb=$(( payload_kb * 105 / 100 / 1024 + 12 ))
log "payload $(( payload_kb / 1024 )) MB -> image ${size_mb} MB"

# Directory entries carry timestamps too, so they also have to be fixed for the
# image to be reproducible. mmd offers no way to set one, but copying an EMPTY
# directory with -pm creates it with the source directory's timestamp.
DIRS="${WORK}/dirs"
for b in "${present[@]}"; do mkdir -p "${DIRS}/${b}/overlays"; done

cd "$WORK"
dd if=/dev/zero of=disk.img bs=1M count="${size_mb}" status=none

/sbin/sfdisk disk.img > /dev/null <<EOF
  label: dos
  label-id: 0x${disk_id}

  disk.img1 : type=c, bootable
EOF

# Arithmetic expansion strips the leading blanks fdisk right-aligns its columns
# with; mkfs.vfat takes --offset as a bare string and rejects " 2048".
START=$(( $(/sbin/fdisk -l -o Start disk.img | tail -n 1) ))
SECTORS=$(( $(/sbin/fdisk -l -o Sectors disk.img | tail -n 1) ))
# -F 32 is explicit because this partition is several times larger than a
# single-board image: left to auto-select, mkfs.vfat would pick FAT16 and run
# out of clusters. It also matches the type-c (W95 FAT32 LBA) partition entry.
/sbin/mkfs.vfat -F 32 --invariant -i "$disk_id" -n "$volume_label" \
  disk.img --offset "$START" "$(sectorsToBlocks "$SECTORS")"
OFFSET="$(sectorsToBytes "$START")"

# Reproducible metadata on everything before it is copied in.
find "$ROOT" "$STAGE" "$DIRS" -exec chmod 0755 {} +
find "$ROOT" "$STAGE" "$DIRS" -exec touch -d "$disk_timestamp" {} +

# mcopy WITHOUT -b: mtools' batch mode fails on an image this size with
# "Streamcache allocation problem". -p (attributes) and -m (mtime) are what
# reproducibility needs and they work at any size.
mcopy -pm -i "disk.img@@${OFFSET}" "$ROOT"/* ::

# mcopy does not copy directory trees deterministically, so each directory is
# created empty and then filled from sorted globs, as post-image-seedsigner.sh
# does.
for b in "${present[@]}"; do
  mcopy -pm -i "disk.img@@${OFFSET}" "${DIRS}/${b}" ::
  mcopy -pm -i "disk.img@@${OFFSET}" "${DIRS}/${b}/overlays" "::${b}/"
  mcopy -pm -i "disk.img@@${OFFSET}" "${STAGE}/${b}"/*.dtb "${STAGE}/${b}/zImage" "::${b}/"
  if [[ -f "${STAGE}/${b}/cmdline.txt" ]]; then
    mcopy -pm -i "disk.img@@${OFFSET}" "${STAGE}/${b}/cmdline.txt" "::${b}/"
  fi
  mcopy -pm -i "disk.img@@${OFFSET}" "${STAGE}/${b}/overlays"/* "::${b}/overlays/"
done

mv disk.img "$OUT_IMG"
log "wrote $(basename "$OUT_IMG") (${size_mb} MB) for: ${present[*]}"
sha256sum "$OUT_IMG"
