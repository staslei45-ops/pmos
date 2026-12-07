# pmos-compat — postmarketOS compatibility module for TWRP / OrangeFox (santoni)

Fixes `Failed to mount '/data' (Invalid argument)` / `Failed to mount '/system'
(Invalid argument)` in old custom recoveries (TWRP, OrangeFox) when the
partitions were written by a modern pmbootstrap (postmarketOS) image.

Verified against Redmi 4X (**santoni**, Snapdragon 435) with the
OrangeFox R11.1 build from the reported log. Since v1.1 the module is also
**lk2nd-aware** (see below).

## v1.1: lk2nd / pmOS rootfs discovery

With **lk2nd**, pmOS boots by scanning block devices for the volume label
`pmOS_root` — the rootfs may live on any eMMC partition *or on the SD card*,
while `by-name/userdata` can be empty (all zeros). The recovery only looks at
`by-name/userdata`, so it sees nothing.

Since v1.1 the script additionally:

- scans **all** `mmcblk*p*` partitions (eMMC + SD) read-only;
- patches every ext4 it finds that has `metadata_csum_seed` set;
- mounts the partition labelled `pmOS_root` at `/data` (falling back to
  `by-name/userdata` when no label match).

The scan prints a line for every ext4 partition it finds, including its label
— useful as a partition map during debugging.

## Root cause

pmbootstrap builds the rootfs image with **e2fsprogs >= 1.47**, and since
e2fsprogs 1.47.0 `mke2fs` enables the ext4 feature **`metadata_csum_seed`**
(INCOMPAT flag `0x2000`) by default. The santoni recovery kernel is 3.18,
which predates this feature (added in Linux 4.4). When the kernel meets an
INCOMPAT feature bit it does not know, it refuses the mount with `EINVAL` —
the recovery reports it as `Invalid argument`.

Two related facts, confirmed against kernel and e2fsprogs sources:

| feature | class | bit | first kernel | old recovery |
|---|---|---|---|---|
| `metadata_csum_seed` | INCOMPAT | 0x2000 | 4.4 | **refuses mount (EINVAL)** — the bug |
| `orphan_file` | COMPAT | 0x1000 | 5.15 | ignored, harmless |
| `metadata_csum` | RO_COMPAT | 0x0400 | 3.18 | supported on santoni |
| `64bit`, `flex_bg`, `extents` | INCOMPAT | — | <= 3.7 | supported |

So the only blocking bit is `metadata_csum_seed`.

`/system` and `/cache` fail the same way if they were also formatted by new
e2fsprogs, or simply contain no filesystem after wiping (that also yields
`Invalid argument` — the script reports which case each partition is in).

## What the module does

`pmos-compat.sh` (pure POSIX sh, busybox `dd`/`od`/`printf` only — no extra
binaries) for each of `userdata`, `system`, `cache` under
`/dev/block/bootdevice/by-name`:

1. Verifies the ext4 magic and dumps the feature sets (useful diagnostics on
   its own).
2. If `INCOMPAT_METADATA_CSUM_SEED` is set:
   - checks `s_checksum_seed == crc32c(s_uuid)` (the e2fsprogs default). If
     the UUID was changed after `mkfs` the fix is refused, because clearing
     the flag would invalidate all metadata checksums;
   - clears the `0x2000` bit in `s_feature_incompat` (superblock offset
     `0x60`);
   - recomputes and rewrites the superblock CRC32C
     (`crc32c(~0, bytes 0x000..0x3FB)`) — the kernel validates it at mount.
3. Tries to mount `/data` and `/system` right away.

The result is byte-for-byte the kind of ext4 that e2fsprogs 1.43–1.46
creates: mountable by the old recovery kernel **and** by modern pmOS
kernels, with `metadata_csum` integrity retained. No data blocks are
touched, and the change is persistent (it lives in the superblock, not in
the recovery).

## Why this is safe

- `s_checksum_seed` on freshly made filesystems equals `crc32c(uuid)`
  (verified in `mke2fs.c`, line ~3393), so after clearing the flag old
  kernels derive the identical seed from the UUID and every remaining
  metadata checksum stays valid.
- The superblock checksum is always computed from seed `~0`
  (`e2fsprogs lib/ext2fs/csum.c`, `ext2fs_superblock_csum`), so rewriting it
  after clearing the bit is straightforward.
- Clearing only `metadata_csum_seed` is exactly what `tune2fs
  -O ^metadata_csum_seed` (e2fsprogs >= 1.47) does; the module implements
  the same operation with a busybox-only CRC32C for recoveries that ship
  old e2fsprogs binaries.

## Usage

### One-shot (flashable zip)

```sh
./build.sh   # produces pmos-compat-flashable-v1.0.zip
```

Boot the recovery, flash the zip. It patches the partitions immediately in
the running session — then just open `Mount -> /data` (or use Wipe /
Install as usual).

### Persistent (device tree integration)

1. Copy `device-tree/recovery/root/system/bin/pmos-compat.sh` into your
   tree's `recovery/root/system/bin/`.
2. Add the service from `device-tree/init.recovery.pmos-compat.rc` to your
   `init.recovery.santoni.rc` (or `import` the file).

With this, the fix runs at every recovery boot before TWRP/OrangeFox tries
to mount partitions.

### Manual

```sh
sh pmos-compat.sh                                  # all known partitions
sh pmos-compat.sh /dev/block/mmcblk0p46            # specific device
PMOS_COMPAT_DRY_RUN=1 sh pmos-compat.sh            # report only
```

## Verification performed

- Built ext4 images with `mkfs.ext4 -O metadata_csum,metadata_csum_seed,64bit`
  (the exact layout of a modern pmbootstrap rootfs).
- After the module: `e2fsck -fn` passes with rc=0, the feature bit is gone,
  the superblock checksum validates (checked independently in Python), the
  remaining metadata checksums stay valid.
- Edge cases: idempotent second run, non-ext4/garbage partition, older
  (e2fsprogs 1.46-style) filesystems, and UUID-changed images (refused with
  explanation).

## Limitations

- A pmOS rootfs formatted as **f2fs** cannot be fixed by superblock patching;
  the script reports `not an ext4 filesystem` and the recovery needs a kernel
  with f2fs support instead.
- `encrypt` / `casefold` / `large_dir` INCOMPAT bits (not used by pmOS
  rootfs) are reported but intentionally not cleared — removing those would
  corrupt data.
- If `data` is FDE/FBE-encrypted (stock MIUI), that is a different problem —
  this module is for the unencrypted postmarketOS layout.

## Files

```
pmos-compat.sh                                          the fixer (POSIX sh, busybox-only)
zip/update-binary                                       flashable-zip installer, runs the fix at flash time
zip/updater-script                                      edify placeholder
device-tree/recovery/root/system/bin/pmos-compat.sh     copy for the device tree
device-tree/init.recovery.pmos-compat.rc                service definition
build.sh                                                builds pmos-compat-flashable-v1.0.zip
```
