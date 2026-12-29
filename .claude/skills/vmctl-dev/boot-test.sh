#!/bin/bash
# Creates, boots and stops a throwaway QEMU VM with a given vmctl, e.g. the one in a port's destroot:
#   GLTEST=<folder with disk-amd64.qcow2> ./boot-test.sh <vmctl>
# It uses its own VM folder and an overlay, so neither the user's VMs nor the test disk change.
export PATH=/opt/local/bin:/opt/local/sbin:$PATH VMCTL_HOME=/tmp/vmctl-boot-test
vmctl=${1:?which vmctl?} disk=${GLTEST:?set GLTEST}/disk-amd64.qcow2
ssh_options="-o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
rm -rf "$VMCTL_HOME"; mkdir "$VMCTL_HOME"
trap 'rm -rf "$VMCTL_HOME"' EXIT
failed=0; check() { echo "$1: $2"; [ "$2" = ok ] || failed=1; }

"$vmctl" create boottest --qemu --architecture x86_64 --firmware bios --cpus 2 --memory 2G --disk 8G \
    --network mode=shared,subnet=10.77.0.0/24,mac=52:54:00:12:34:56 || exit 1     # the MAC the disk was set up for
rm "$VMCTL_HOME/boottest/root"
qemu-img create -q -f qcow2 -b "$disk" -F qcow2 "$VMCTL_HOME/boottest/root" || exit 1

"$vmctl" start boottest && check start ok || check start FAILED
guest=FAILED
for _ in $(seq 40); do
    address=$(arp -an | sed -n 's/.*(\(10\.77\.0\.[0-9]*\)) at [0-9a-f].*/\1/p' | grep -v '\.\(1\|255\)$' | head -1)
    [ -n "$address" ] && ssh $ssh_options "tester@$address" true 2>/dev/null && { guest=ok; break; }
    sleep 3
done
check "guest answers" $guest
"$vmctl" list
"$vmctl" screenshot boottest --output "$VMCTL_HOME/screen.png" && check screenshot ok || check screenshot FAILED
"$vmctl" stop boottest && check stop ok || check stop FAILED
sleep 2
pgrep -f "$VMCTL_HOME|name boottest" > /dev/null && check "nothing left running" FAILED || check "nothing left running" ok
exit $failed
