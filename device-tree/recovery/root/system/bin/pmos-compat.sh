#!/sbin/sh
#
# pmos-compat.sh — make postmarketOS ext4 partitions mountable in old
# custom recoveries (TWRP / OrangeFox on devices with kernels < 4.4,
# e.g. Redmi 4X "santoni", kernel 3.18).
#
# Root cause:
#   pmbootstrap builds the rootfs image with e2fsprogs >= 1.47, whose
#   mke2fs enables the ext4 feature "metadata_csum_seed" by default
#   (INCOMPAT flag 0x2000). Kernels older than 4.4 do not know this
#   flag and refuse the mount with EINVAL, which the recovery reports
#   as:  Failed to mount '/data' (Invalid argument)
#
# Fix:
#   Clear INCOMPAT_METADATA_CSUM_SEED in the ext4 superblock and
#   rewrite the superblock CRC32C. This is safe because:
#     - mke2fs sets s_checksum_seed = crc32c(s_uuid), so with the flag
#       cleared every old kernel derives exactly the same seed from the
#       UUID and all remaining metadata_csum checksums stay valid;
#     - the script refuses to patch if s_checksum_seed != crc32c(s_uuid)
#       (i.e. the UUID was changed after mkfs) — such an fs needs
#       e2fsck >= 1.47 instead;
#     - "orphan_file" (also new in e2fsprogs 1.47) is a COMPAT flag and
#       is simply ignored by old kernels — no action needed.
#
#   The resulting fs is identical to what e2fsprogs 1.43–1.46 creates,
#   mounts fine on kernels >= 3.18 (metadata_csum era) and on modern
#   pmOS kernels alike. No data is touched.
#
# Since v1.1 (lk2nd-aware):
#   pmOS boots by mounting the rootfs wherever the initramfs finds the
#   label "pmOS_root" (eMMC partition, SD card, ...). The recovery only
#   knows by-name/userdata, which may be empty in that setup. This
#   script therefore also scans all mmcblk partitions, fixes any ext4
#   with metadata_csum_seed set, and mounts the one labelled pmOS_root
#   at /data.
#
# Usage:
#   pmos-compat.sh                # fix by-name partitions + full scan
#   pmos-compat.sh <device> [...] # fix specific block devices
#   PMOS_COMPAT_DRY_RUN=1 pmos-compat.sh   # report only, change nothing
#
# Only busybox applets are used: dd, od, printf, mount, cat.

PMOS_COMPAT_VERSION="1.1"

SB_OFF=1024                 # ext4 superblock location
INCOMPAT_OFF=$(( SB_OFF + 0x60 ))
ROCOMPAT_OFF=$(( SB_OFF + 0x64 ))
STATE_OFF=$(( SB_OFF + 0x3A ))
UUID_OFF=$(( SB_OFF + 0x68 ))
LABEL_OFF=$(( SB_OFF + 0x78 ))
CSUMSEED_OFF=$(( SB_OFF + 0x270 ))
SBCSUM_OFF=$(( SB_OFF + 0x3FC ))
SB_SIZE=1024
CRC_BODY_LEN=1020           # checksummed region of the superblock (0x3FC)

FLAG_CSUM_SEED=0x2000       # INCOMPAT_METADATA_CSUM_SEED  (the problem)

CRC_POLY=0x82F63B78
CRC=0
PMOS_ROOT_DEV=""
PROCESSED=""
PMOS_QUIET=0

log() {
    echo "pmos-compat: $*"
}

qlog() {
    [ "$PMOS_QUIET" = "1" ] || echo "pmos-compat: $*"
}

crc32c_byte() {
    local c=$(( (CRC ^ $1) & 0xFFFFFFFF ))
    local i=0
    while [ $i -lt 8 ]; do
        if [ $(( c & 1 )) -eq 1 ]; then
            c=$(( ((c >> 1) ^ CRC_POLY) & 0xFFFFFFFF ))
        else
            c=$(( (c >> 1) & 0xFFFFFFFF ))
        fi
        i=$(( i + 1 ))
    done
    CRC=$c
}

crc32c_bytes() {
    CRC=0xFFFFFFFF
    local b
    for b in "$@"; do
        crc32c_byte "$b"
    done
}

# read "$1" bytes at decimal offset "$2" from "$3", echo as decimal byte list
read_bytes() {
    dd if="$3" bs=1 skip="$2" count="$1" 2>/dev/null | od -An -v -tu1 | tr -s ' \n' '  '
}

# little-endian value from a list of bytes:  le32 b0 b1 b2 b3
le_val() {
    echo $(( $2 | ($3 << 8) | ($4 << 16) | ($5 << 24) ))
}

le16_val() {
    echo $(( $2 | ($3 << 8) ))
}

hex() {
    printf '0x%08X' $1
}

bytes_to_str() {  # decimal byte list -> string (stop at NUL)
    local out="" b
    for b in "$@"; do
        [ "$b" -eq 0 ] && break
        out="$out$(printf "\\$(printf '%03o' "$b")")"
    done
    echo "$out"
}

write_u32_le() {  # $1 device  $2 decimal offset  $3 decimal value
    local o1=$(printf '%03o' $(($3 & 255)))
    local o2=$(printf '%03o' $((($3 >> 8) & 255)))
    local o3=$(printf '%03o' $((($3 >> 16) & 255)))
    local o4=$(printf '%03o' $((($3 >> 24) & 255)))
    printf "\\$o1\\$o2\\$o3\\$o4" \
        | dd of="$1" bs=1 seek="$2" count=4 conv=notrunc 2>/dev/null
}

feature_names() {  # $1 value — echo known INCOMPAT names
    local v=$1 names=""
    [ $(( v & 0x0002 )) -ne 0 ] && names="$names filetype"
    [ $(( v & 0x0040 )) -ne 0 ] && names="$names extents"
    [ $(( v & 0x0080 )) -ne 0 ] && names="$names 64bit"
    [ $(( v & 0x0100 )) -ne 0 ] && names="$names mmp"
    [ $(( v & 0x0200 )) -ne 0 ] && names="$names flex_bg"
    [ $(( v & 0x0400 )) -ne 0 ] && names="$names ea_inode"
    [ $(( v & 0x2000 )) -ne 0 ] && names="$names metadata_csum_seed"
    [ $(( v & 0x4000 )) -ne 0 ] && names="$names large_dir"
    [ $(( v & 0x8000 )) -ne 0 ] && names="$names inline_data"
    [ $(( v & 0x10000 )) -ne 0 ] && names="$names encrypt"
    [ $(( v & 0x20000 )) -ne 0 ] && names="$names casefold"
    echo "$names"
}

ro_feature_names() {
    local v=$1 names=""
    [ $(( v & 0x0008 )) -ne 0 ] && names="$names huge_file"
    [ $(( v & 0x0010 )) -ne 0 ] && names="$names gdt_csum"
    [ $(( v & 0x0020 )) -ne 0 ] && names="$names dir_nlink"
    [ $(( v & 0x0040 )) -ne 0 ] && names="$names extra_isize"
    [ $(( v & 0x0100 )) -ne 0 ] && names="$names quota"
    [ $(( v & 0x0200 )) -ne 0 ] && names="$names bigalloc"
    [ $(( v & 0x0400 )) -ne 0 ] && names="$names metadata_csum"
    [ $(( v & 0x2000 )) -ne 0 ] && names="$names project"
    [ $(( v & 0x8000 )) -ne 0 ] && names="$names verity"
    echo "$names"
}

already_processed() {  # $1 device — dedupe by canonical path
    local canon=$(readlink -f "$1" 2>/dev/null)
    [ -n "$canon" ] || canon="$1"
    case " $PROCESSED " in
        *" $canon "*) return 0 ;;
    esac
    PROCESSED="$PROCESSED $canon"
    return 1
}

fix_device() {
    local dev="$1"
    local magic incompat rocompat state uuid seed_stored seed_calc label
    local new_incompat new_csum body i b

    if [ ! -e "$dev" ]; then
        qlog "$dev: not found, skipped"
        return 2
    fi
    already_processed "$dev" && return 0

    set -- $(read_bytes 2 $(( SB_OFF + 0x38 )) "$dev")
    magic=$(le16_val 0 "$@")
    if [ "$magic" != "$(( 0xEF53 ))" ]; then
        qlog "$dev: not an ext4 filesystem (magic $(hex $magic)), nothing to do"
        return 1
    fi

    set -- $(read_bytes 4 "$INCOMPAT_OFF" "$dev")
    incompat=$(le_val 0 "$@")
    set -- $(read_bytes 4 "$ROCOMPAT_OFF" "$dev")
    rocompat=$(le_val 0 "$@")
    set -- $(read_bytes 2 "$STATE_OFF" "$dev")
    state=$(le16_val 0 "$@")
    set -- $(read_bytes 16 "$UUID_OFF" "$dev")
    uuid="$@"
    set -- $(read_bytes 16 "$LABEL_OFF" "$dev")
    label=$(bytes_to_str "$@")
    set -- $(read_bytes 4 "$CSUMSEED_OFF" "$dev")
    seed_stored=$(le_val 0 "$@")
    set -- $(read_bytes 4 "$SBCSUM_OFF" "$dev")
    local csum_stored=$(le_val 0 "$@")

    log "$dev: ext4 label=\"$label\", incompat=$(hex $incompat) ro_compat=$(hex $rocompat) state=$(hex $state)"
    log "$dev: features: incompat:$(feature_names $incompat) ro:$(ro_feature_names $rocompat)"

    if [ "$label" = "pmOS_root" ]; then
        PMOS_ROOT_DEV="$dev"
        log "$dev: this is the postmarketOS rootfs"
    fi

    if [ $(( incompat & FLAG_CSUM_SEED )) -eq 0 ]; then
        log "$dev: metadata_csum_seed is not set, nothing to fix"
        return 0
    fi

    # safety: metadata checksums of inodes/group descriptors stay valid
    # after clearing the flag only if the seed equals crc32c(uuid)
    crc32c_bytes $uuid
    seed_calc=$CRC
    if [ "$seed_calc" != "$seed_stored" ]; then
        log "$dev: ERROR s_checksum_seed=$(hex $seed_stored) != crc32c(uuid)=$(hex $seed_calc)"
        log "$dev: the UUID was changed after mkfs; automatic fix is unsafe."
        log "$dev: rebuild the image (newer pmbootstrap keeps UUID) or run e2fsck >= 1.47."
        return 3
    fi

    new_incompat=$(( incompat & ~FLAG_CSUM_SEED & 0xFFFFFFFF ))

    if [ "$PMOS_COMPAT_DRY_RUN" = "1" ]; then
        log "$dev: DRY RUN: would clear metadata_csum_seed ($(hex $incompat) -> $(hex $new_incompat))"
        return 0
    fi

    # recompute the superblock checksum: crc32c(~0) over bytes 0x000-0x3FB,
    # with the patched incompat value substituted at 0x60
    set -- $(read_bytes "$CRC_BODY_LEN" "$SB_OFF" "$dev")
    body="$@"
    i=1
    CRC=0xFFFFFFFF
    for b in $body; do
        case $i in
            97)  crc32c_byte $(( new_incompat & 255 )) ;;
            98)  crc32c_byte $(((new_incompat >> 8) & 255)) ;;
            99)  crc32c_byte $(((new_incompat >> 16) & 255)) ;;
            100) crc32c_byte $(((new_incompat >> 24) & 255)) ;;
            *)   crc32c_byte "$b" ;;
        esac
        i=$(( i + 1 ))
    done
    new_csum=$CRC

    write_u32_le "$dev" "$INCOMPAT_OFF" "$new_incompat"
    write_u32_le "$dev" "$SBCSUM_OFF" "$new_csum"
    sync

    log "$dev: cleared metadata_csum_seed ($(hex $incompat) -> $(hex $new_incompat)), sb csum $(hex $csum_stored) -> $(hex $new_csum)"
    return 0
}

try_mount() {
    local dev="$1" mnt="$2"
    [ -d "$mnt" ] || mkdir -p "$mnt" 2>/dev/null
    mount -t ext4 -o noatime "$dev" "$mnt" 2>/dev/null && log "mounted $dev -> $mnt"
}

main() {
    local rc_any=1 dev

    log "v$PMOS_COMPAT_VERSION — postmarketOS ext4 compatibility fix"
    log "kernel: $(uname -r)"

    if [ $# -gt 0 ]; then
        for dev in "$@"; do
            fix_device "$dev"
            [ $? -eq 0 ] && rc_any=0
        done
    elif [ -n "$PMOS_COMPAT_DEVS" ]; then
        for dev in $PMOS_COMPAT_DEVS; do
            fix_device "$dev"
            [ $? -eq 0 ] && rc_any=0
        done
    else
        BYNAME=/dev/block/bootdevice/by-name
        [ -d "$BYNAME" ] || BYNAME=/dev/block/by-name
        local tries=0
        while [ ! -d "$BYNAME" ] && [ $tries -lt 10 ]; do
            sleep 1
            tries=$(( tries + 1 ))
        done

        for part in userdata system cache; do
            fix_device "$BYNAME/$part"
            [ $? -eq 0 ] && rc_any=0
        done

        # lk2nd/pmOS: the rootfs may live on any eMMC partition or on the
        # SD card — scan them all (read-only scan, only ext4 partitions
        # with metadata_csum_seed get patched)
        for dev in /dev/block/mmcblk0p* /dev/block/mmcblk1p* \
                   /dev/block/mmcblk2p*; do
            [ -e "$dev" ] || continue
            PMOS_QUIET=1
            fix_device "$dev"
            local rc=$?
            PMOS_QUIET=0
            [ $rc -eq 0 ] && rc_any=0
        done

        [ "$rc_any" -eq 0 ] || log "no patchable ext4 partitions found"
    fi

    [ "$PMOS_COMPAT_DRY_RUN" = "1" ] && return 0

    if [ -n "$PMOS_ROOT_DEV" ]; then
        try_mount "$PMOS_ROOT_DEV" /data
    elif [ -n "$BYNAME" ] && [ -e "$BYNAME/userdata" ]; then
        try_mount "$BYNAME/userdata" /data
    fi
    if [ -n "$BYNAME" ] && [ -e "$BYNAME/system" ]; then
        try_mount "$BYNAME/system" /system
    fi
    return $rc_any
}

main "$@"
