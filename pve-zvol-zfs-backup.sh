#!/usr/bin/env bash
# ==============================================================================
# pve-zvol-zfs-backup.sh
# Pure ZFS-native incremental ZVOL backup from Proxmox VE -> zamd.
#
# - Dynamically resolves a VM's current Proxmox node and VMID across the cluster
#   so live VM migrations between r1u34/r1u36/r1u38 never break backups.
# - Takes a daily @zamd-YYYY-MM-DD snapshot on the VM's primary Proxmox node
#   (automatically replicated to the peer node by pvesr */15).
# - Pulls a compressed raw ZFS stream (zfs send -c [-i @common]) into
#   zamd/pve-zvol/<instance>/<disk>, transferring only changed blocks daily.
# - Retains only the newest PVE_KEEP_SNAPS (default 2) @zamd-* snapshots on
#   Proxmox while keeping full snapshot history on zamd.
#
# Usage:
#   ./pve-zvol-zfs-backup.sh                    # default Windows ZVOL list
#   ./pve-zvol-zfs-backup.sh <instance> [disk]  # single VM disk (default: 0)
#   ./pve-zvol-zfs-backup.sh --tag 2026-12-08-test theta.ffzg.hr 0
# ==============================================================================
set -euo pipefail

PVE_NODES="${PVE_NODES:-r1u36 r1u34 r1u38}"
ZAMD_BASE="${ZAMD_BASE:-zamd/pve-zvol}"
SNAP_PREFIX="${SNAP_PREFIX:-zamd-}"
PVE_KEEP_SNAPS="${PVE_KEEP_SNAPS:-2}"
SSH_CIPHER="${SSH_CIPHER:-aes128-gcm@openssh.com}"
SSH_OPTS=(-n -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null)

TAG="$(date +%Y-%m-%d)"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --tag) TAG="${2:?--tag requires value}"; shift 2 ;;
        -h|--help)
            sed -n '2,20p' "$0"
            exit 0
            ;;
        *) break ;;
    esac
done

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

pve_find_vm() {
    local target="$1" n res
    for n in $PVE_NODES; do
        if res="$(ssh "${SSH_OPTS[@]}" "root@${n}" "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
            | python3 -c '
import sys, json
target = sys.argv[1]
for r in json.load(sys.stdin):
    if r.get("type") == "qemu" and r.get("name") == target:
        print(r["node"], r["vmid"])
        sys.exit(0)
sys.exit(1)
' "$target" 2>/dev/null)"; then
            printf '%s\n' "$res"
            return 0
        fi
    done
    return 1
}

backup_vm() {
    local instance="$1"
    local disk="${2:-0}"
    local snap_name="${SNAP_PREFIX}${TAG}"
    local dst="${ZAMD_BASE}/${instance}/${disk}"

    if zfs list -H -t snapshot "${dst}@${snap_name}" >/dev/null 2>&1; then
        log "[SKIP] ${dst}@${snap_name} already exists on zamd"
        return 0
    fi

    local pve_info pve_node vmid zvol
    pve_info="$(pve_find_vm "$instance")" || {
        log "[ERROR] VM '${instance}' not found on Proxmox nodes (${PVE_NODES})"
        return 1
    }
    pve_node="$(awk '{print $1}' <<<"$pve_info")"
    vmid="$(awk '{print $2}' <<<"$pve_info")"

    zvol="$(ssh "${SSH_OPTS[@]}" "root@${pve_node}" \
        "zfs list -H -o name -t volume | grep -E '/vm-${vmid}-disk-${disk}\$' | head -1")"
    [[ -n "$zvol" ]] || {
        log "[ERROR] ZVOL vm-${vmid}-disk-${disk} not found on ${pve_node}"
        return 1
    }

    log "[INFO] ${instance} disk ${disk} -> ${pve_node}:${zvol} (VMID ${vmid}) => ${dst}@${snap_name}"
    zfs create -p "${ZAMD_BASE}/${instance}"

    # Create target snapshot on Proxmox if not already present
    ssh "${SSH_OPTS[@]}" "root@${pve_node}" \
        "zfs list -H -t snapshot '${zvol}@${snap_name}' >/dev/null 2>&1 || zfs snapshot '${zvol}@${snap_name}'"

    # Find latest common @zamd-* snapshot between Proxmox source and zamd target
    local common=""
    if zfs list -H "${dst}" >/dev/null 2>&1; then
        local src_snaps dst_snaps
        src_snaps="$(ssh "${SSH_OPTS[@]}" "root@${pve_node}" \
            "zfs list -H -t snapshot -o name -s creation '${zvol}'" | awk -F@ -v p="$SNAP_PREFIX" 'index($2, p)==1 {print $2}')"
        dst_snaps="$(zfs list -H -t snapshot -o name -s creation "${dst}" \
            | awk -F@ -v p="$SNAP_PREFIX" 'index($2, p)==1 {print $2}')"
        common="$(awk 'NR==FNR{seen[$0]=1; next} ($0 in seen){last=$0} END{print last}' \
            <(printf '%s\n' "$dst_snaps") <(printf '%s\n' "$src_snaps"))"
    fi

    local t0 t1 elapsed
    t0="$(date +%s)"
    if [[ -n "$common" ]]; then
        log "[SEND] incremental ${zvol}@${common} -> @${snap_name} (compressed)"
        ssh "${SSH_OPTS[@]}" -c "$SSH_CIPHER" "root@${pve_node}" \
            "zfs send -c -i '${zvol}@${common}' '${zvol}@${snap_name}'" \
            | zfs recv -uF "${dst}"
    else
        log "[SEND] full initial seed ${zvol}@${snap_name} (compressed)"
        ssh "${SSH_OPTS[@]}" -c "$SSH_CIPHER" "root@${pve_node}" \
            "zfs send -c '${zvol}@${snap_name}'" \
            | zfs recv -uF "${dst}"
    fi
    t1="$(date +%s)"
    elapsed=$(( t1 - t0 ))

    # Prune old @zamd-* snapshots on Proxmox (keep newest PVE_KEEP_SNAPS; never touch pvesr snapshots)
    ssh "${SSH_OPTS[@]}" "root@${pve_node}" \
        "zfs list -H -t snapshot -o name -s creation '${zvol}' \
         | awk -F@ -v p='${SNAP_PREFIX}' 'index(\$2, p)==1 {print \$0}' \
         | head -n -'${PVE_KEEP_SNAPS}' \
         | xargs -r -n1 zfs destroy"

    local stats
    stats="$(zfs list -H -o used,refer,written,compressratio "${dst}@${snap_name}")"
    log "[OK]   ${dst}@${snap_name} done in ${elapsed}s (${stats})"
}

if [[ $# -ge 1 ]]; then
    backup_vm "$1" "${2:-0}"
else
    backup_vm kappa.ffzg.hr 0
    backup_vm theta.ffzg.hr 0
    backup_vm safeq 0
fi

zfs list -t snapshot -o name,used,refer,written -r "${ZAMD_BASE}" | tail -n 15
