#!/bin/bash
# opt/combine-multiboard.sh
# ============================================================================
# Assemble ONE multi-board SeedSigner OS boot image from the per-board release
# .imgs already in images/. This is a pure ASSEMBLY pass: it reads the published
# single-board images and never rebuilds them, so every per-board Buildroot
# target stays byte-for-byte unchanged (upstream-PR requirement).
#
# Each board is routed to its own subdir via config.txt `os_prefix`, so the GPU
# firmware loads ONLY the matched board's kernel/DTBs/overlays/cmdline into RAM
# (peak RAM == a single-board image). Firmware blobs (bootcode/start/fixup) live
# at the FAT root because os_prefix does not apply to them.
#
# Buckets are included only if their .img is present, so the Step-1 fast path
# (pi0 + pi02w only) produces a valid 2-bucket image; add pi2/pi4 before the PR.
#
# Reproducibility idioms (fixed timestamp, MBR id, mkfs flags, chmod/touch,
# sorted globbing) mirror opt/pi02w/board/post-image-seedsigner.sh verbatim.
#
# Design: docs/unified_multiboard_image.md
# Recipe: docs/unified_multiboard_image_build_plan.md (Step 3)
# ============================================================================
set -euo pipefail

# --- config ------------------------------------------------------------------
BRANCH="${BRANCH:-dev}"
IMAGES_DIR="${IMAGES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../images" && pwd)}"
disk_timestamp="2023/01/01T12:15:05"

# MULTIBOARD_DEV=1 combines the --dev images (seedsigner_os.<branch>.<board>-dev.img)
# instead of the release ones. Dev images differ in two ways that matter here: they
# carry a second ext4 data partition, which the output must reproduce, and their
# boot settings enable the USB gadget + HDMI hotplug and must NOT disable wifi.
DEVIMG="${MULTIBOARD_DEV:-}"
if [[ -n "$DEVIMG" ]]; then
  IMG_SUFFIX="-dev"
  OUT_IMG="${IMAGES_DIR}/seedsigner_os.${BRANCH}.multiboard-dev.img"
else
  IMG_SUFFIX=""
  OUT_IMG="${IMAGES_DIR}/seedsigner_os.${BRANCH}.multiboard.img"
fi

# board -> os_prefix subdir (build/routing order)
BOARDS=(pi0 pi2 pi02w pi4)
declare -A OS_PREFIX=( [pi0]=armv6 [pi2]=pi2 [pi02w]=pi02w [pi4]=pi4 )

sectorsToBlocks() { echo $(( ( "$1" * 512 ) / 1024 )); }
sectorsToBytes()  { echo $(( "$1" * 512 )); }
img_for()    { echo "${IMAGES_DIR}/seedsigner_os.${BRANCH}.${1}${IMG_SUFFIX}.img"; }
# The FAT boot filesystem is always partition 1. Take the FIRST partition row, not
# the last: a dev image has a second (ext4 data) partition, and matching on the last
# row would hand back the data partition's offset and every mcopy would fail.
# $1 image, $2 fdisk column, $3 1-based partition index.
part_field() { /sbin/fdisk -l -o "$2" "$1" | awk -v k="$3" '/^[[:space:]]*[0-9]+[[:space:]]*$/{n++; if(n==k){print $1; exit}}'; }
fat_offset() { echo $(( $(part_field "$1" Start 1) * 512 )); }
# Partition 2 (dev images only): where the ext4 data filesystem lives in the source.
data_start()   { part_field "$1" Start   2; }
data_sectors() { part_field "$1" Sectors 2; }

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
STAGE="${WORK}/stage"; ROOT="${WORK}/root"
mkdir -p "$STAGE" "$ROOT"

# --- 1. which buckets? ------------------------------------------------------
# MULTIBOARD_BOARDS (space-separated, e.g. "pi0 pi02w") selects buckets EXPLICITLY
# and errors if a named image is missing. Without it, auto-detect whichever
# per-board .imgs are present. Explicit selection is what keeps a stale image left
# in images/ from an earlier build (e.g. a pre-rebuild pi4.img) from leaking in.
# Either way we iterate BOARDS in canonical order (config.txt ordering matters).
requested=""
[[ -n "${MULTIBOARD_BOARDS:-}" ]] && requested=" ${MULTIBOARD_BOARDS} "
present=()
for b in "${BOARDS[@]}"; do
  [[ -n "$requested" && "$requested" != *" $b "* ]] && continue
  if [[ -f "$(img_for "$b")" ]]; then
    present+=("$b"); echo "[combine] include ${b} -> ${OS_PREFIX[$b]}/"
  elif [[ -n "$requested" ]]; then
    echo "[combine] ERROR: requested board ${b} has no $(basename "$(img_for "$b")")" >&2; exit 1
  else
    echo "[combine] skip    ${b} (no $(basename "$(img_for "$b")"))"
  fi
done
[[ ${#present[@]} -ge 1 ]] || { echo "[combine] ERROR: no per-board images in ${IMAGES_DIR}" >&2; exit 1; }

# --- 2. extract OS files per board into stage/<os_prefix>/ -------------------
# os_prefix covers "kernels, initramfs, cmdline.txt, .dtbs and overlays", so all
# of those are namespaced; config.txt and firmware blobs are NOT (handled below).
for b in "${present[@]}"; do
  src="$(img_for "$b")"; off="$(fat_offset "$src")"; pre="${OS_PREFIX[$b]}"
  dst="${STAGE}/${pre}"; mkdir -p "$dst"
  echo "[combine] extract ${b} (offset ${off})"
  mcopy -i "${src}@@${off}" ::zImage   "${dst}/zImage"
  mcopy -i "${src}@@${off}" "::*.dtb"  "${dst}/"
  mcopy -s -i "${src}@@${off}" ::overlays "${dst}/"          # -> ${dst}/overlays/
  if ! mcopy -i "${src}@@${off}" ::cmdline.txt "${dst}/cmdline.txt" 2>/dev/null; then
    echo "[combine] WARN: ${b} image has no cmdline.txt at root" >&2
  fi
done

# --- 3. firmware blobs -> FAT root (outside os_prefix) ----------------------
# start.elf/fixup.dat/bootcode.bin are identical across the non-pi4 arches that
# ship them; take them from the first SELECTED non-pi4 board.
in_present() { local x; for x in "${present[@]}"; do [[ "$x" == "$1" ]] && return 0; done; return 1; }
fw_src=""
for b in "${present[@]}"; do [[ "$b" != pi4 ]] && { fw_src="$(img_for "$b")"; break; }; done
[[ -n "$fw_src" ]] || fw_src="$(img_for pi4)"
off="$(fat_offset "$fw_src")"
mcopy -i "${fw_src}@@${off}" ::bootcode.bin ::start.elf ::fixup.dat "${ROOT}/"
# pi4 uses its own start4.elf/fixup4.dat — only when pi4 is a SELECTED bucket
# (gating on the file would pull firmware from a stale pi4.img left in images/).
if in_present pi4; then
  off4="$(fat_offset "$(img_for pi4)")"
  mcopy -i "$(img_for pi4)@@${off4}" ::start4.elf ::fixup4.dat "${ROOT}/"
fi

# --- 4. merged config.txt (only sections for present buckets) ---------------
# Ordering is load-bearing: shared [all] first, per-model overrides after (so a
# later matching section wins, e.g. pi4's start4.elf over the [all] default).
# dtoverlay= lines are additive: every board gets ov5647 from [all] plus its own.
emit_config() {
  cat <<'HDR'
# SeedSigner OS -- unified multi-board image.
# Each model section sets os_prefix so the firmware loads ONLY that build's
# kernel/DTBs/overlays/cmdline. Firmware blobs live at the FAT root (os_prefix
# does not apply to them). Only the matched board's zImage enters RAM.

# --- shared defaults (all boards) ---
[all]
kernel=zImage
gpu_mem=32
dtoverlay=ov5647
dtparam=spi=on
boot_delay=0
disable_splash=1
start_file=start.elf
fixup_file=fixup.dat
HDR
  # Dev images drive the HDMI console and want the radios left alone; release
  # images turn the radios off on every board that has them. `radio` is emitted
  # per board section below, so it must be empty (not absent) on the dev path.
  radio="dtoverlay=disable-wifi
dtoverlay=disable-bt"
  if [[ -n "$DEVIMG" ]]; then
    printf 'hdmi_force_hotplug=1\n'
    radio=""
  fi
  for b in "${present[@]}"; do
    case "$b" in
      pi0)   cat <<'A'

# --- ARMv6: Pi 1, Zero, Zero W -> armv6/ ---
A
        # BCM2835 OTG ID-pin role detection is unreliable, so the gadget role is
        # forced; the Zero 2 W below does not need that.
        for sect in pi1 pi0 pi0w; do
          printf '[%s]\nos_prefix=armv6/\nforce_turbo=1\n' "$sect"
          if [[ -n "$DEVIMG" ]]; then printf 'dtoverlay=dwc2,dr_mode=peripheral\n'; fi
        done
        ;;
      pi2)   printf '\n# --- ARMv7: Pi 2 B -> pi2/ ---\n[pi2]\nos_prefix=pi2/\n'
        if [[ -n "$radio" ]]; then printf '%s\n' "$radio"; fi
        ;;
      pi02w) printf '\n# --- ARMv8 A53: Zero 2 W, Pi 3 -> pi02w/ ---\n'
        for sect in pi02 pi3; do
          printf '[%s]\nos_prefix=pi02w/\n' "$sect"
          if [[ -n "$DEVIMG" ]]; then printf 'dtoverlay=dwc2\n'; fi
          if [[ -n "$radio" ]]; then printf '%s\n' "$radio"; fi
        done
        ;;
      pi4)   printf '\n# --- ARMv8 A72: Pi 4 -> pi4/ (start4.elf overrides the [all] default) ---\n'
        printf '[pi4]\nos_prefix=pi4/\nstart_file=start4.elf\nfixup_file=fixup4.dat\n'
        if [[ -n "$DEVIMG" ]]; then printf 'dtoverlay=dwc2\n'; fi
        if [[ -n "$radio" ]]; then printf '%s\n' "$radio"; fi
        ;;
    esac
  done
  printf '\n# reset the conditional filter\n[all]\n'
}
emit_config > "${ROOT}/config.txt"

# --- 4b. pre-flight: every os_prefix path we reference must exist ------------
for b in "${present[@]}"; do
  [[ -f "${STAGE}/${OS_PREFIX[$b]}/zImage" ]] \
    || { echo "[combine] ERROR: missing ${OS_PREFIX[$b]}/zImage after extract" >&2; exit 1; }
done

# --- 5. assemble the merged FAT image ---------------------------------------
# Size from the REAL staged payload + slack (FAT overhead + small-file cluster
# slack), never the per-board 50 MB. Floor keeps tiny/1-bucket builds valid.
payload_kb=$(du -sk "$STAGE" "$ROOT" | awk '{s+=$1} END{print s}')
size_mb=$(( payload_kb / 1024 * 130 / 100 + 40 ))
[[ $size_mb -ge 128 ]] || size_mb=128
echo "[combine] payload ~$(( payload_kb / 1024 )) MB -> boot partition ${size_mb} MB"

# Dev images carry a second ext4 partition mounted at /mnt/data (S30devdata), so the
# combined card must have one too or every board loses its persistent scratch space.
# It is board-agnostic -- a pristine empty filesystem straight from genimage -- so it
# is copied verbatim out of the first selected bucket rather than recreated here
# (mkfs.ext4 is not guaranteed present in this container). It stays the LAST
# partition, which is what lets S30devdata grow it to fill the card on first boot.
DATA_SRC=""; DATA_SECTORS=0; total_mb=$size_mb
if [[ -n "$DEVIMG" ]]; then
  DATA_SRC="$(img_for "${present[0]}")"
  DATA_SECTORS="$(data_sectors "$DATA_SRC")"
  [[ -n "$DATA_SECTORS" && "$DATA_SECTORS" -gt 0 ]] \
    || { echo "[combine] ERROR: no data partition in $(basename "$DATA_SRC"); is it really a --dev image?" >&2; exit 1; }
  # +2 MB covers the 1 MB alignment gap sfdisk leaves before partition 1 and rounding.
  total_mb=$(( size_mb + (DATA_SECTORS + 2047) / 2048 + 2 ))
  echo "[combine] data partition ${DATA_SECTORS} sectors from $(basename "$DATA_SRC") -> image ${total_mb} MB"
fi

cd "$WORK"
dd if=/dev/zero of=disk.img bs=1M count="${total_mb}" status=none
if [[ -n "$DEVIMG" ]]; then
  # Partition 1 is sized explicitly so partition 2 gets the remainder.
  /sbin/sfdisk disk.img >/dev/null <<EOF
label: dos
label-id: 0xba5eba11
disk.img1 : type=c, bootable, size=$(( size_mb * 2048 ))
disk.img2 : type=83
EOF
else
  /sbin/sfdisk disk.img >/dev/null <<EOF
label: dos
label-id: 0xba5eba11
disk.img1 : type=c, bootable
EOF
fi
# Arithmetic context strips the leading whitespace fdisk right-aligns its columns
# with; mkfs.vfat --offset takes the value as a bare string and rejects " 2048".
START=$(( $(part_field disk.img Start 1) ))
SECTORS=$(( $(part_field disk.img Sectors 1) ))
# -F 32: the multiboard payload far exceeds a single-board 50 MB image, so FAT16
# auto-selection would overrun its ~65525-cluster ceiling; FAT32 also matches the
# type-c (W95 FAT32 LBA) partition.
/sbin/mkfs.vfat -F 32 --invariant -i ba5eba11 -n SEEDSIGNROS disk.img --offset "$START" "$(sectorsToBlocks "$SECTORS")"
OFFSET=$(sectorsToBytes "$START")

# reproducible metadata on everything BEFORE copy (mirrors post-image idioms)
find "$ROOT" "$STAGE" -exec chmod 0755 {} +
find "$ROOT" "$STAGE" -exec touch -d "$disk_timestamp" {} +

# mcopy WITHOUT -b: this mtools (4.0.32) -b/batch (streamcache) mode fails writes
# into the image with "Streamcache allocation problem" / "Internal error, size too
# big". -p (attrs) + -m (mtime) are what reproducibility needs and work reliably.
mcopy -pm -i "disk.img@@${OFFSET}" "$ROOT"/* ::

# per-bucket trees. mcopy doesn't copy directories deterministically, so create
# the dirs and copy files via sorted globs, matching post-image-seedsigner.sh.
for b in "${present[@]}"; do
  pre="${OS_PREFIX[$b]}"
  mmd -i "disk.img@@${OFFSET}" "::${pre}"
  mmd -i "disk.img@@${OFFSET}" "::${pre}/overlays"
  mcopy -pm -i "disk.img@@${OFFSET}" \
    "${STAGE}/${pre}"/*.dtb "${STAGE}/${pre}/zImage" "${STAGE}/${pre}/cmdline.txt" "::${pre}/"
  mcopy -pm -i "disk.img@@${OFFSET}" "${STAGE}/${pre}/overlays"/* "::${pre}/overlays/"
done

# --- 6. dev only: copy the ext4 data filesystem into partition 2 -------------
if [[ -n "$DEVIMG" ]]; then
  d_out_start="$(part_field disk.img Start   2)"
  d_out_sect="$(part_field disk.img Sectors 2)"
  [[ -n "$d_out_start" && "$d_out_sect" -ge "$DATA_SECTORS" ]] \
    || { echo "[combine] ERROR: output partition 2 (${d_out_sect:-none} sectors) cannot hold ${DATA_SECTORS}" >&2; exit 1; }
  dd if="$DATA_SRC" of=disk.img bs=512 \
     skip="$(data_start "$DATA_SRC")" seek="$d_out_start" count="$DATA_SECTORS" \
     conv=notrunc status=none
  echo "[combine] data partition written at sector ${d_out_start}"
fi

mv disk.img "$OUT_IMG"
( cd "$IMAGES_DIR" && sha256sum "$(basename "$OUT_IMG")" > "$(basename "$OUT_IMG").sha256" )
echo "[combine] wrote $(basename "$OUT_IMG") (${total_mb} MB) for buckets: ${present[*]}"
cat "${OUT_IMG}.sha256"
