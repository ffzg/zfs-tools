#!/bin/sh -e

# Usage: /srv/zfs-tools/ganeti-bridge.sh [pattern]
# /srv/zfs-tools/ganeti-bridge.sh monitor

# docker on host changes this to DROP, so we need ACCEPT rule
#sudo iptables -P FORWARD ACCEPT

if [ "$1" = "monitor" ] ; then
	udevadm monitor -k /devices/virtual/net | grep --line-buffered -v /queues/ | grep --line-buffered 'add .*br' | xargs -i $0
	exit 1
fi

test -z "$1" && grep=DOWN || grep=$1

ip link | grep $grep | grep -- -br | cut -d: -f2 | while read link ; do
	if=$( echo $link | cut -d@ -f1 )
	br=$( echo $if | cut -d- -f2 )
	echo "# $link -> $br $if"
	brctl show $br || brctl addbr $br
	brctl show $br | grep $if || brctl addif $br $if
	ip link set $if up
	ip link set $br up
	# ensure that FORWARD chain has bridge accept
	iptables -L FORWARD -v -n | grep $br || iptables -A FORWARD -i $br -o $br -j ACCEPT
done
