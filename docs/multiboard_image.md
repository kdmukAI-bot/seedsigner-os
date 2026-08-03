# Unified multi-board image

One `.img` that boots on every supported Raspberry Pi, so a user does not have to
work out which of the four downloads matches their board. Each board still loads
**only its own** OS into RAM, so the per-boot RAM footprint is identical to a
single-board image.

The four per-board images and per-board Buildroot targets are unchanged; this is
an additional artifact assembled from them.

```bash
# as part of a build
SS_ARGS="--all --multiboard --app-branch=$RELEASE_TAG" docker compose up --force-recreate --build

# or repackage images that already exist in images/, nothing rebuilt
opt/combine-multiboard.sh
```

Either way the result is `images/seedsigner_os.<tag>.multiboard.img`.

## Why one image can serve four architectures

The four release targets differ almost entirely in **CPU architecture**, which is
fixed at compile time — that is why they cannot be a single build:

| Board build | Arch | Boards |
|---|---|---|
| `pi0`   | ARMv6 `arm1176jzf_s`  | Pi 1 B/B+, Zero, Zero W, CM1 |
| `pi2`   | ARMv7 `cortex_a7`     | Pi 2 B |
| `pi02w` | ARMv8 `cortex_a53`    | Zero 2 W, Pi 3 B/B+/A+, CM3/CM3+, CM0 |
| `pi4`   | ARMv8 `cortex_a72`    | Pi 4 B, Pi 400, CM4/CM4S |

Two properties of the existing design make combining them straightforward:

1. **One image already spans several boards.** `pi0` ships the Pi 1, Zero and
   Zero W device trees and the GPU bootloader picks the matching `.dtb` from the
   board revision. This is the same mechanism, applied across architectures
   instead of within one.

2. **The rootfs is RAM-resident, embedded in the kernel.** Every board sets
   `CONFIG_INITRAMFS_SOURCE` (`opt/<board>/board/kernel.config`), so the whole
   rootfs is compiled into `zImage`. There is no rootfs partition and no `root=`;
   the shipped image is just the FAT boot partition. This is also why **more than
   one board's OS must never be loaded**: a `zImage` is ~30 MB on the card and
   unpacks to a multiple of that in RAM, on a board that may only have 512 MB.

## How the firmware picks one board

The GPU bootloader reads `config.txt`, evaluates its **model filters**, and loads
only the files the matching sections name:

- **Model filter tokens** select sections by board: `[pi1]`, `[pi0]`, `[pi2]`,
  `[pi3]`, `[pi02]`, `[pi4]`, `[all]`.
- **`os_prefix`** prepends a subdirectory to *operating-system files*, which the
  Raspberry Pi documentation defines as "kernels, `initramfs`, `cmdline.txt`,
  `.dtbs` and overlays".

So each board is routed to a subdirectory named after its build target:

| Filter section(s) | `os_prefix` | Models |
|---|---|---|
| `[pi1]`, `[pi0]`  | `pi0/`   | Pi 1 B/B+, Zero, Zero W, CM1 |
| `[pi2]`           | `pi2/`   | Pi 2 B (both the BCM2836 and BCM2837 revisions) |
| `[pi3]`, `[pi02]` | `pi02w/` | Zero 2 W, Pi 3 B/B+/A+, CM3/CM3+, CM0 |
| `[pi4]`           | `pi4/`   | Pi 4 B, Pi 400, CM4/CM4S |

Six sections cover every supported model, including the compute modules and the
Pi 400, because several tokens imply others (`[pi3+]` also sees `[pi3]`, `[cm4]`
also sees `[pi4]`, and so on).

At boot the firmware reads the board revision, matches its sections, loads
**only** `<os_prefix>zImage` plus that board's DTB and overlays, and never reads
the other three kernels. Peak RAM is one kernel and its unpacked rootfs —
unchanged from a single-board image. The other three builds cost card space, not
RAM.

## Layout

Everything is on the **single FAT boot partition**; there are no rootfs
partitions, so the MBR four-partition limit is not a factor.

```
/config.txt                                     generated: routing + per-board settings
/bootcode.bin  /start_x.elf   /fixup_x.dat      shared GPU firmware
               /start4x.elf   /fixup4x.dat      Pi 4 firmware (coexists, as on Raspberry Pi OS)
/pi0/    zImage  bcm2708-rpi-{zero,zero-w,b,b-plus}.dtb   cmdline.txt  overlays/
/pi2/    zImage  bcm2709-rpi-2-b.dtb                      cmdline.txt  overlays/
/pi02w/  zImage  bcm2710-rpi-{zero-2-w,3-b,3-b-plus}.dtb  cmdline.txt  overlays/
/pi4/    zImage  bcm2711-rpi-4-b.dtb                      cmdline.txt  overlays/
```

Firmware blobs stay at the root because `os_prefix` applies only to operating
system files, not to firmware. `cmdline.txt` **is** an OS file and is namespaced,
which matters because the boards do not share one (`pi0` passes
`spidev.bufsiz=131072`, the others pass nothing).

Namespacing each build's kernel, DTBs and overlays together also removes a
standing hazard: an overlay whose symbols do not resolve against the running
`.dtb` is dropped silently. Under `os_prefix` a board can only ever see the
overlays built alongside its own kernel.

## The generated config.txt

`config.txt` is **generated** from the `config.txt` inside each per-board image —
which Buildroot installs from `opt/<board>/board/boot_config.txt` — and is never
hardcoded in the combine script. Each board's settings are re-emitted inside its
own filter sections, so a board gets exactly what its single-board image gave it
plus an `os_prefix`. To change a boot setting, edit that board's
`boot_config.txt` as before.

Two details in the generated file are worth knowing:

- **A leading unfiltered `[all]` block** repeats the settings that
  `bootcode.bin` / the EEPROM bootloader handle rather than `start*.elf`
  (`start_file`, `fixup_file`, `start_x`, `gpu_mem`, …) wherever every non-Pi 4
  board agrees on the value. They are also present in each board's own section;
  emitting them unfiltered as well means the earliest boot stage sees them even
  if that stage does not evaluate model filters. `[pi4]` overrides them for the
  Pi 4, which has no `bootcode.bin`.

- **`[pi02]` is not simply a copy of `[pi3]`.** A Zero 2 W matches `[pi0]` as
  well as `[pi02]`, so by the time it reads `[pi02]` it has already applied the
  ARMv6 board's settings. `[pi02]` therefore comes after `[pi0]`, does not repeat
  additive `dtoverlay=`/`dtparam=` lines that `[pi0]` already applied, and
  reverts the settings `[pi0]` made that the `pi02w` build does not want
  (`force_turbo`). This mirrors the advice in the Raspberry Pi documentation for
  overlapping filters. If a board's `boot_config.txt` ever gains a setting that
  leaks this way and cannot be reverted, the combine step fails with a message
  naming it rather than shipping a wrong configuration.

## Reproducibility

The combine step uses the same idioms as `post-image-seedsigner.sh`: fixed file
and directory timestamps, fixed MBR id and volume id, `mkfs.vfat --invariant`,
sorted globbing, and no wall-clock or locale inputs. The same input images always
produce the same output image, byte for byte.

Because it only reads published images, it can also repackage an existing
release. For example, using the four signed 0.8.7 images:

```bash
# from a directory holding the four published seedsigner_os.0.8.7.<board>.img files
IMAGES_DIR=$PWD VERSION=0.8.7 opt/combine-multiboard.sh
```

Anyone can rerun that and compare the checksum, so the combined image inherits
the verifiability of the per-board images it was built from.

## Verifying a combined image

`os_prefix` failures are silent: if the kernel or `.dtb` cannot be found under the
prefix, the firmware ignores the prefix instead of reporting an error, and the
only symptom is a board that boots wrong or not at all. The combine step
pre-flights what it can — every bucket has a `zImage` and a `.dtb`, every
`dtoverlay=` a board asks for resolves inside that board's `overlays/`, every
`os_prefix` path exists — but **booting one board per bucket is the acceptance
gate**:

| Board | Expected `os_prefix` | Check |
|---|---|---|
| Pi Zero or Zero W | `pi0/`   | boots, display and camera work, QR scan works |
| Pi 2 B            | `pi2/`   | boots, display and camera work |
| Pi Zero 2 W       | `pi02w/` | boots the A53 build, display and camera work |
| Pi 4 B            | `pi4/`   | boots from `start4x.elf`, display and camera work |

For each board also confirm free RAM matches that board's single-board image, which
is what demonstrates that only one kernel was loaded.

## Known limits

- **Raspberry Pi 5 is not supported** and matches no section, so it will not
  boot. That is unchanged: no per-board build targets it either.
- **`--dev` images are out of scope.** They carry a second data partition, which
  the combine step has no way to merge; `--multiboard --dev` is rejected.
- **A board's `boot_config.txt` must not contain conditional filters of its own** —
  filters cannot be nested. The combine step fails if it finds any.
- **Overlays need a marker file.** Per the `overlay_prefix` documentation,
  `os_prefix` is honoured for overlays only if `<os_prefix>overlays/README`
  exists; without it overlays silently fall back to `/overlays` at the FAT root.
  The per-board images ship that file already (it comes from rpi-firmware, and
  only its existence matters, not its contents); the combine step asserts it and
  creates one if a future build stops shipping it.

## References

- Raspberry Pi `config.txt` — conditional filters, `os_prefix`, `overlay_prefix`:
  <https://www.raspberrypi.com/documentation/computers/config_txt.html>
- `opt/combine-multiboard.sh` — the assembly step
- `opt/<board>/configs/<board>_defconfig` — architecture and device tree lists
- `opt/<board>/board/boot_config.txt` — per-board boot settings, the input to the
  generated `config.txt`
- `opt/<board>/board/post-image-seedsigner.sh` — per-board boot partition assembly
