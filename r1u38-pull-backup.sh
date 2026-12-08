#!/bin/sh

today=$( date +%Y-%m-%d )

# Exclude clones and migrated Ganeti VMs (VMIDs 200-999 are backed up via
# zamd/cluster/*, zamd/oscar/*, zamd/diskrsync/*, and zamd/oscar-zfs/mudrac).
EXCLUDE='/clone/|/(vm|subvol)-[2-9][0-9]{2}-' ./zfs-snap-sync.pl r1u38:zfs zamd/proxmox/r1u38

# TODO: expire snapshots on r1u38
