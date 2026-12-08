#!/bin/sh -e

# https://github.com/dop251/diskrsync

zpool=zamd
pve_nodes="r1u36 r1u34 r1u38"

# to work with ganeti masterfailover we need to ignore host key
ssh_o='-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i /zamd/ganeti/ssh/id_rsa-diskrsync'
ssh="ssh $ssh_o"

pve_find_vm() {
	_inst="$1"
	for _n in $pve_nodes; do
		_res=$($ssh "root@$_n" "pvesh get /cluster/resources --type vm --output-format json" 2>/dev/null \
			| python3 -c '
import sys, json
target = sys.argv[1]
for r in json.load(sys.stdin):
    if r.get("type") == "qemu" and r.get("name") == target:
        print(r["node"], r["vmid"])
        sys.exit(0)
sys.exit(1)
' "$_inst" 2>/dev/null) && { echo "$_res"; return 0; }
	done
	return 1
}

backup_pve() {
	instance=$1
	disk=$2
	pve_node=$3
	vmid=$4

	zvol=$($ssh "root@$pve_node" "zfs list -H -o name -t volume | grep -E '/vm-${vmid}-disk-${disk}\$' | head -1")
	if [ -z "$zvol" ]; then
		echo "ERROR: cannot resolve ZVOL for $instance (VMID $vmid disk $disk) on $pve_node"
		exit 1
	fi

	echo "# $instance on PVE $pve_node (VMID $vmid, $zvol)"
	snap="${zvol}@diskrsync"
	clone="${zvol}-diskrsync"

	$ssh "root@$pve_node" "zfs destroy -f '$clone' 2>/dev/null || true; zfs destroy -f '$snap' 2>/dev/null || true; zfs snapshot '$snap' && zfs clone -o readonly=on '$snap' '$clone' && udevadm settle"

	rc=0
	time /usr/local/bin/diskrsync --no-compress --ssh-flags "$ssh_o" --verbose "root@${pve_node}:/dev/zvol/${clone}" "/$zpool/diskrsync/$instance/$disk" || rc=$?

	$ssh "root@$pve_node" "zfs destroy -f '$clone' 2>/dev/null || true; zfs destroy -f '$snap' 2>/dev/null || true"
	[ "$rc" -eq 0 ] || exit "$rc"

	date=$(date +%Y-%m-%d)
	zfs list -H -t snapshot "$zpool/diskrsync/$instance@$date" >/dev/null 2>&1 || zfs snap "$zpool/diskrsync/$instance@$date"
}

backup() {
	cluster_node=$1
	vg=$2
	instance=$3
	disk=$4

	zfs list "$zpool/diskrsync/$instance" >/dev/null || { echo "ERROR fix with: zfs create -p $zpool/diskrsync/$instance"; exit 1; }

	# Prefer Proxmox VE if VM has been migrated
	if pve_info=$(pve_find_vm "$instance"); then
		pve_node=$(echo "$pve_info" | awk '{print $1}')
		vmid=$(echo "$pve_info" | awk '{print $2}')
		backup_pve "$instance" "$disk" "$pve_node" "$vmid"
		return 0
	fi

	# Fallback to Ganeti LVM snapshot
	gnt_master=$($ssh "$cluster_node" gnt-cluster getmaster)
	instance=$($ssh "$gnt_master" gnt-instance list --no-headers -o name "$instance" | head -1)
	node=$($ssh "$gnt_master" gnt-instance list -o pnode --no-headers "$instance")
	echo "# $instance on Ganeti $node"

	$ssh "$node" lvs -o name,tags | grep "$instance" | tee "/dev/shm/$instance.$node.lvs" | grep "disk${disk}_data" | while read lv origin ; do
		disk_nr=$(echo "$lv" | cut -d. -f2 | tr -d a-z_)
		echo "# $lv | $origin | $disk_nr"

		$ssh "$node" lvcreate -L20480m -s "-n$lv.snap" "/dev/$vg/$lv"
		rc=0
		time /usr/local/bin/diskrsync --no-compress --ssh-flags "$ssh_o" --verbose "$node:/dev/$vg/$lv.snap" "/$zpool/diskrsync/$instance/$disk" || rc=$?
		$ssh "$node" lvremove -f "/dev/$vg/$lv.snap"
		[ "$rc" -eq 0 ] || exit "$rc"

		date=$(date +%Y-%m-%d)
		zfs list -H -t snapshot "$zpool/diskrsync/$instance@$date" >/dev/null 2>&1 || zfs snap "$zpool/diskrsync/$instance@$date"
	done
}

if [ -n "$1" ]; then
	backup "${3:-oscar.gnt.ffzg.hr}" "${4:-oscarvg}" "$1" "${2:-0}"
else
	backup oscar.gnt.ffzg.hr oscarvg kappa.ffzg.hr 0
	backup cluster.gnt.ffzg.hr ffzgvg theta.ffzg.hr 0
	backup cluster.gnt.ffzg.hr ffzgvg safeq 0
	# Retired 2022-08-30:
	# backup cluster.gnt.ffzg.hr ffzgvg electra.ffzg.hr 0
fi

zfs list -t snapshot -r "$zpool/diskrsync" | tail -n 15
