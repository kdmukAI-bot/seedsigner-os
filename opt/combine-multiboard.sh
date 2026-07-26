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
OUT_IMG="${IMAGES_DIR}/seedsigner_os.${BRANCH}.multiboard.img"
disk_timestamp="2023/01/01T12:15:05"

# board -> os_prefix subdir (build/routing order)
BOARDS=(pi0 pi2 pi02w pi4)
declare -A OS_PREFIX=( [pi0]=armv6 [pi2]=pi2 [pi02w]=pi02w [pi4]=pi4 )

sectorsToBlocks() { echo $(( ( "$1" * 512 ) / 1024 )); }
sectorsToBytes()  { echo $(( "$1" * 512 )); }
img_for()    { echo "${IMAGES_DIR}/seedsigner_os.${BRANCH}.${1}.img"; }
fat_offset() { echo $(( $(/sbin/fdisk -l -o Start "$1" | tail -n 1) * 512 )); }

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
  for b in "${present[@]}"; do
    case "$b" in
      pi0)   cat <<'A'

# --- ARMv6: Pi 1, Zero, Zero W -> armv6/ ---
[pi1]
os_prefix=armv6/
force_turbo=1
[pi0]
os_prefix=armv6/
force_turbo=1
[pi0w]
os_prefix=armv6/
force_turbo=1
A
        ;;
      pi2)   cat <<'A'

# --- ARMv7: Pi 2 B -> pi2/ ---
[pi2]
os_prefix=pi2/
dtoverlay=disable-wifi
dtoverlay=disable-bt
A
        ;;
      pi02w) cat <<'A'

# --- ARMv8 A53: Zero 2 W, Pi 3 -> pi02w/ ---
[pi02]
os_prefix=pi02w/
dtoverlay=disable-wifi
dtoverlay=disable-bt
[pi3]
os_prefix=pi02w/
dtoverlay=disable-wifi
dtoverlay=disable-bt
A
        ;;
      pi4)   cat <<'A'

# --- ARMv8 A72: Pi 4 -> pi4/ (start4.elf overrides the [all] default) ---
[pi4]
os_prefix=pi4/
start_file=start4.elf
fixup_file=fixup4.dat
dtoverlay=disable-wifi
dtoverlay=disable-bt
A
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
echo "[combine] payload ~$(( payload_kb / 1024 )) MB -> image ${size_mb} MB"

cd "$WORK"
dd if=/dev/zero of=disk.img bs=1M count="${size_mb}" status=none
/sbin/sfdisk disk.img >/dev/null <<EOF
label: dos
label-id: 0xba5eba11
disk.img1 : type=c, bootable
EOF
# Arithmetic context strips the leading whitespace fdisk right-aligns its columns
# with; mkfs.vfat --offset takes the value as a bare string and rejects " 2048".
START=$(( $(/sbin/fdisk -l -o Start disk.img | tail -n 1) ))
SECTORS=$(( $(/sbin/fdisk -l -o Sectors disk.img | tail -n 1) ))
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

mv disk.img "$OUT_IMG"
( cd "$IMAGES_DIR" && sha256sum "$(basename "$OUT_IMG")" > "$(basename "$OUT_IMG").sha256" )
echo "[combine] wrote $(basename "$OUT_IMG") (${size_mb} MB) for buckets: ${present[*]}"
cat "${OUT_IMG}.sha256"
