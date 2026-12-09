#!/bin/bash
# ==============================================================================
# pve-zvol-snap-shell.sh
# Proxmox VE ZFS-clone snapshot mount helper compatible with zamd's rsync-ganeti.sh.
#
# Resolves <instance> across all online Proxmox cluster nodes (r1u34/r1u36/r1u38),
# creates a zero-copy ZFS snapshot + disposable clone of zfs/vm-<id>-disk-<disk>,
# mounts the guest ext2/3/4 partition on the PVE node (replaying journal cleanly
# in the disposable clone without touching the live VM ZVOL), saves the VM's
# Proxmox config into /zamd/cluster/<instance>/pve-<vmid>.conf, and emits the
# exact rsync-from + umount contract expected by /srv/zfs-tools/rsync-ganeti.sh:
#
#   rsync-from root@<node>:/dev/shm/zamd-pve-<vmid>-<disk>/
#   ssh root@<node> sh -xe /dev/shm/zamd-pve-<vmid>-<disk>-umount.sh
#
# Exit codes:
#   0  - Found migrated VM on Proxmox and mounted snapshot clone cleanly
#   2  - Instance not active/migrated on Proxmox (caller should fall back to Ganeti)
#   1  - Operational error on Proxmox node
# ==============================================================================

set -euo pipefail

INSTANCE="${1:-}"
DISK="${2:-0}"
PVE_API_HOST="${PVE_API_HOST:-r1u38}"
STORAGE="${STORAGE:-zfs}"
CACHE_JSON="${PVE_RESOURCES_CACHE:-/dev/shm/pve-resources.json}"
CACHE_MAX_AGE=300
DEBUG="${DEBUG:-0}"

log() {
    printf '# [pve-zvol-snap] [%s] %s\n' "$1" "$2" >&2
}

dbg() {
    if [[ "$DEBUG" == "1" ]]; then
        log "DEBUG" "$*"
    fi
}

if [[ -z "$INSTANCE" ]]; then
    echo "Usage: $0 <instance_fqdn> <disk_index>" >&2
    exit 1
fi

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=10)

# Refresh cluster resource cache if missing or older than CACHE_MAX_AGE seconds
refresh_cache=0
if [[ ! -s "$CACHE_JSON" ]]; then
    refresh_cache=1
else
    now_s="$(date +%s)"
    mtime_s="$(stat -c %Y "$CACHE_JSON" 2>/dev/null || echo 0)"
    if (( now_s - mtime_s > CACHE_MAX_AGE )); then
        refresh_cache=1
    fi
fi

if [[ "$refresh_cache" -eq 1 ]]; then
    dbg "Refreshing PVE cluster resources from root@${PVE_API_HOST} -> ${CACHE_JSON}"
    ssh -n "${SSH_OPTS[@]}" "root@${PVE_API_HOST}" "pvesh get /cluster/resources --output-format json" > "${CACHE_JSON}.tmp"
    mv "${CACHE_JSON}.tmp" "$CACHE_JSON"
fi

# Resolve instance FQDN -> VMID, NODE, STATUS, TAGS
RESOLVED="$(python3 - "$CACHE_JSON" "$INSTANCE" <<'PY'
import json, sys

with open(sys.argv[1]) as f:
    res = json.load(f)
target = sys.argv[2]

for r in res:
    if r.get("type") == "qemu" and r.get("name") == target:
        print("{}|{}|{}|{}".format(
            r["vmid"], r["node"], r.get("status", ""), r.get("tags", "")
        ))
        sys.exit(0)
sys.exit(2)
PY
)" || exit 2

IFS='|' read -r VMID PVE_NODE PVE_STATUS PVE_TAGS <<< "$RESOLVED"
dbg "Matched ${INSTANCE} on PVE: VMID=${VMID} node=${PVE_NODE} status=${PVE_STATUS} tags=${PVE_TAGS}"

# Safety guard: if VM is still staged in pass1 (stopped with link_down=1), do NOT claim it yet;
# let Ganeti continue backing up the live production instance until cutover completes!
if [[ "$PVE_STATUS" != "running" ]]; then
    if ssh -n "${SSH_OPTS[@]}" "root@${PVE_NODE}" "qm config '${VMID}' | grep -q 'link_down=1'"; then
        log "INFO" "VMID ${VMID} (${INSTANCE}) on ${PVE_NODE} is still staged (link_down=1); deferring to Ganeti"
        exit 2
    fi
fi

ZVOL_DS="${STORAGE}/vm-${VMID}-disk-${DISK}"
CLONE_DS="${ZVOL_DS}-zamd-mnt"
SNAP_NAME="zamd-backup"
MNT_DIR="/dev/shm/zamd-pve-${VMID}-${DISK}"
UMOUNT_SH="/dev/shm/zamd-pve-${VMID}-${DISK}-umount.sh"

# Archive current PVE VM config alongside the ZFS backup dataset if parent dir exists
for parent in /zamd/cluster /zamd/oscar; do
    if [[ -d "${parent}/${INSTANCE}" ]]; then
        ssh -n "${SSH_OPTS[@]}" "root@${PVE_NODE}" "qm config '${VMID}'" > "${parent}/${INSTANCE}/pve-${VMID}.conf" || true
    fi
done

echo "# ${INSTANCE} -> PVE VMID ${VMID} on ${PVE_NODE} (${ZVOL_DS})"

# Create snapshot + disposable clone + loop-mount on the VM's current PVE node
ssh "${SSH_OPTS[@]}" "root@${PVE_NODE}" "bash -se" <<EOF
set -euo pipefail

ZVOL_DS='${ZVOL_DS}'
CLONE_DS='${CLONE_DS}'
CLONE_DEV="/dev/zvol/\${CLONE_DS}"
SNAP_DS="\${ZVOL_DS}@${SNAP_NAME}"
MNT_DIR='${MNT_DIR}'
UMOUNT_SH='${UMOUNT_SH}'

# Verify target ZVOL exists on this node
zfs list -H "\$ZVOL_DS" >/dev/null 2>&1

# Clean up any leftover mount/loop/clone/snapshot from an interrupted previous run
if mountpoint -q "\$MNT_DIR" 2>/dev/null; then
    umount "\$MNT_DIR"
fi
for ld in \$(losetup -j "\$CLONE_DEV" 2>/dev/null | cut -d: -f1); do
    losetup -d "\$ld" 2>/dev/null || true
done
zfs destroy -f "\$CLONE_DS" 2>/dev/null || true
zfs destroy -f "\$SNAP_DS" 2>/dev/null || true
rmdir "\$MNT_DIR" 2>/dev/null || true

# Zero-copy ZFS snapshot + disposable read-write clone (allows clean ext4 journal replay)
zfs snapshot "\$SNAP_DS"
zfs clone "\$SNAP_DS" "\$CLONE_DS"
udevadm settle 2>/dev/null || sleep 1
test -b "\$CLONE_DEV"

LOOP_DEV=\$(losetup -f -P --show "\$CLONE_DEV")
udevadm settle 2>/dev/null || sleep 0.5
for i in 1 2 3 4 5; do
    [ -b "\${LOOP_DEV}p1" ] && break
    sleep 0.3
done

# Select the largest mountable Linux filesystem partition (handles GPT p1=BIOS-boot/EFI + p2=ext4,
# separate /boot + root, standard MBR p1=ext4, or raw unpartitioned filesystems).
MOUNT_DEV=""
BEST_SIZE=0
BEST_FSTYPE=""
CANDIDATES=()
shopt -s nullglob
PARTS=("\${LOOP_DEV}"p*)
shopt -u nullglob
if [ "\${#PARTS[@]}" -gt 0 ]; then
    CANDIDATES=("\${PARTS[@]}")
else
    CANDIDATES=("\$LOOP_DEV")
fi

for dev in "\${CANDIDATES[@]}"; do
    [ -b "\$dev" ] || continue
    ft=\$(blkid -s TYPE -o value "\$dev" 2>/dev/null || true)
    case "\$ft" in
        ext2|ext3|ext4|xfs|btrfs)
            sz=\$(blockdev --getsize64 "\$dev" 2>/dev/null || echo 0)
            if [ "\$sz" -ge "\$BEST_SIZE" ]; then
                BEST_SIZE="\$sz"
                MOUNT_DEV="\$dev"
                BEST_FSTYPE="\$ft"
            fi
            ;;
    esac
done

if [ -z "\$MOUNT_DEV" ]; then
    echo "# Unsupported filesystem (no ext2/3/4/xfs/btrfs found on \${CANDIDATES[*]})" >&2
    losetup -d "\$LOOP_DEV" 2>/dev/null || true
    udevadm settle 2>/dev/null || sleep 1
    for i in 1 2 3 4 5; do
        zfs destroy -f "\$CLONE_DS" 2>/dev/null && break
        sleep 1
    done
    for i in 1 2 3 4 5; do
        zfs destroy -f "\$SNAP_DS" 2>/dev/null && break
        sleep 1
    done
    exit 1
fi

mkdir -p "\$MNT_DIR"
mount -o noatime "\$MOUNT_DEV" "\$MNT_DIR"

# Write idempotent cleanup script on PVE node matching rsync-ganeti.sh umount contract
cat > "\$UMOUNT_SH" <<__UMOUNT__
#!/bin/sh -xe
mountpoint -q '\$MNT_DIR' && umount '\$MNT_DIR' || true
rmdir '\$MNT_DIR' 2>/dev/null || true
losetup -d '\$LOOP_DEV' 2>/dev/null || true
udevadm settle 2>/dev/null || sleep 1
for i in 1 2 3 4 5; do
    zfs destroy -f '\$CLONE_DS' 2>/dev/null && break
    sleep 1
done
for i in 1 2 3 4 5; do
    zfs destroy -f '\$SNAP_DS' 2>/dev/null && break
    sleep 1
done
rm -f '\$UMOUNT_SH'
__UMOUNT__
chmod +x "\$UMOUNT_SH"
EOF

echo "rsync-from root@${PVE_NODE}:${MNT_DIR}/"
echo "ssh root@${PVE_NODE} sh -xe ${UMOUNT_SH}"
