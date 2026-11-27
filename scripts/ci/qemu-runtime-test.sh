#!/bin/sh
set -eu

# Boot the freshly built xnic_e1000.ko inside a minimal x86-64 QEMU guest
# against QEMU's emulated Intel 82540EM (8086:100e) NIC and verify live
# traffic, scatter-gather/checksum features, BQL, ethtool -d register dump,
# kernel tracepoints, reset recovery, and RX-allocation-failure recovery.

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
if [ -z "${KVER:-}" ]; then
	for img in /boot/vmlinuz-*-generic; do
		[ -r "$img" ] || continue
		cand=${img#/boot/vmlinuz-}
		if [ -d "/lib/modules/$cand/build" ]; then
			KVER=$cand
		fi
	done
fi
[ -n "${KVER:-}" ] || { echo "No matching /boot/vmlinuz-*-generic + /lib/modules/<ver>/build found" >&2; exit 1; }
KDIR=${KDIR:-/lib/modules/$KVER/build}
VMLINUZ=${VMLINUZ:-/boot/vmlinuz-$KVER}

[ -r "$VMLINUZ" ] || { echo "Kernel image unreadable: $VMLINUZ" >&2; exit 1; }
[ -d "$KDIR" ] || { echo "Kernel headers missing: $KDIR" >&2; exit 1; }

make -C "$ROOT/driver" KDIR="$KDIR" clean all
MOD="$ROOT/driver/xnic_e1000.ko"
[ -f "$MOD" ] || { echo "Module not built: $MOD" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT INT TERM
INITRD_DIR="$WORK/initrd"
mkdir -p "$INITRD_DIR/bin" "$INITRD_DIR/sbin" "$INITRD_DIR/usr/bin" \
	"$INITRD_DIR/usr/sbin" "$INITRD_DIR/proc" "$INITRD_DIR/sys" \
	"$INITRD_DIR/dev" "$INITRD_DIR/tmp" "$INITRD_DIR/lib" "$INITRD_DIR/lib64"

BUSYBOX=$(command -v busybox)
cp "$BUSYBOX" "$INITRD_DIR/bin/busybox"
for cmd in sh mount mkdir ls cat echo grep awk sed head tail sleep ping ip \
	insmod rmmod modprobe dmesg poweroff nc tr wc basename dirname; do
	ln -sf busybox "$INITRD_DIR/bin/$cmd"
done

copy_with_libs() {
	bin_path=$1
	dest_dir=$2
	cp "$bin_path" "$INITRD_DIR$dest_dir/"
	ldd "$bin_path" 2>/dev/null | awk '{
		for (i = 1; i <= NF; i++) {
			if ($i ~ /^\//) print $i
		}
	}' | sort -u | while IFS= read -r lib; do
		[ -f "$lib" ] || continue
		mkdir -p "$INITRD_DIR$(dirname "$lib")"
		cp -L "$lib" "$INITRD_DIR$lib"
	done
}

ETHTOOL=$(command -v ethtool)
copy_with_libs "$ETHTOOL" /sbin
cp "$MOD" "$INITRD_DIR/xnic_e1000.ko"

cat << 'EOF' > "$INITRD_DIR/init"
#!/bin/sh
set -eu
export PATH=/sbin:/usr/sbin:/bin:/usr/bin

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
mount -t tracefs tracefs /sys/kernel/tracing 2>/dev/null || true

fail() {
	echo "XNIC_QEMU_CI_FAIL: $1"
	dmesg | tail -n 60 || true
	poweroff -f
}

BDF=""
for dev in /sys/bus/pci/devices/*; do
	[ -f "$dev/vendor" ] || continue
	v=$(cat "$dev/vendor")
	d=$(cat "$dev/device")
	if [ "$v" = "0x8086" ] && [ "$d" = "0x100e" ]; then
		BDF=$(basename "$dev")
		break
	fi
done
[ -n "$BDF" ] || fail "8086:100e PCI device not found"
echo "Found 8086:100e at $BDF"

if [ -e "/sys/bus/pci/devices/$BDF/driver/unbind" ]; then
	echo "$BDF" > "/sys/bus/pci/devices/$BDF/driver/unbind"
fi

insmod /xnic_e1000.ko || fail "insmod xnic_e1000.ko failed"
if [ ! -e "/sys/bus/pci/devices/$BDF/driver" ]; then
	echo "$BDF" > /sys/bus/pci/drivers/xnic_e1000/bind || fail "bind failed"
fi

IFACE=""
for n in "/sys/bus/pci/devices/$BDF/net"/*; do
	[ -d "$n" ] || continue
	IFACE=$(basename "$n")
	break
done
[ -n "$IFACE" ] || fail "netdev did not appear"
echo "Bound interface: $IFACE"

ip link set lo up
ip addr add 10.0.2.15/24 dev "$IFACE"
ip link set "$IFACE" up
sleep 1

echo "=== ethtool -i ==="
ethtool -i "$IFACE" | grep -q "driver: xnic_e1000" || fail "wrong driver in ethtool -i"
ethtool -i "$IFACE"

echo "=== ethtool -k (SG & TX csum) ==="
ethtool -k "$IFACE" | grep -E "scatter-gather:|tx-checksumming:"
ethtool -k "$IFACE" | grep -q "scatter-gather: on" || fail "scatter-gather not enabled"
ethtool -k "$IFACE" | grep -q "tx-checksumming: on" || fail "tx-checksumming not enabled"

echo "=== ethtool -d (BAR0 register dump) ==="
ethtool -d "$IFACE" >/tmp/regs.txt || fail "ethtool -d failed"
head -n 10 /tmp/regs.txt

if [ -d /sys/kernel/tracing/events/xnic ]; then
	echo 0 > /sys/kernel/tracing/tracing_on
	echo > /sys/kernel/tracing/trace
	echo 1 > /sys/kernel/tracing/events/xnic/enable
	echo 1 > /sys/kernel/tracing/tracing_on
else
	fail "missing /sys/kernel/tracing/events/xnic tracepoints"
fi

echo "=== ICMP traffic (standard + 1400B payload) ==="
ping -c 10 -W 2 10.0.2.2 || fail "standard ping failed"
ping -c 10 -s 1400 -W 2 10.0.2.2 || fail "1400B ping failed"

echo "=== Checksummed TCP/UDP probe ==="
(echo "GET / HTTP/1.0" | nc -w 1 10.0.2.2 80 >/dev/null 2>&1) || true
sleep 1

echo "=== BQL sysfs check ==="
BQL_DIR="/sys/class/net/$IFACE/queues/tx-0/byte_queue_limits"
[ -d "$BQL_DIR" ] || fail "missing BQL sysfs directory"
INFLIGHT=$(cat "$BQL_DIR/inflight")
LIMIT=$(cat "$BQL_DIR/limit")
echo "BQL inflight=$INFLIGHT limit=$LIMIT"
[ "$INFLIGHT" -eq 0 ] || fail "BQL inflight non-zero at rest: $INFLIGHT"
[ "$LIMIT" -gt 0 ] || fail "BQL limit invalid: $LIMIT"

echo "=== Sysfs reset recovery ==="
BEFORE_RESETS=$(ethtool -S "$IFACE" | awk '/resets:/ {print $2}')
echo 1 > "/sys/bus/pci/devices/$BDF/xnic_reset"
sleep 2
AFTER_RESETS=$(ethtool -S "$IFACE" | awk '/resets:/ {print $2}')
[ "$AFTER_RESETS" -gt "$BEFORE_RESETS" ] || fail "sysfs reset did not increment resets"
ping -c 5 -W 2 10.0.2.2 || fail "ping failed after sysfs reset"

echo "=== RX allocation failure under traffic ==="
BEFORE_FAILS=$(ethtool -S "$IFACE" | awk '/rx_alloc_failures:/ {print $2}')
BEFORE_RESETS=$(ethtool -S "$IFACE" | awk '/resets:/ {print $2}')
echo 2 > /sys/module/xnic_e1000/parameters/fail_rx_alloc_after
ping -c 15 -W 1 10.0.2.2 >/dev/null 2>&1 || true
sleep 2
AFTER_FAILS=$(ethtool -S "$IFACE" | awk '/rx_alloc_failures:/ {print $2}')
AFTER_RESETS=$(ethtool -S "$IFACE" | awk '/resets:/ {print $2}')
echo "RX alloc failures: $BEFORE_FAILS -> $AFTER_FAILS, resets: $BEFORE_RESETS -> $AFTER_RESETS"
[ "$AFTER_FAILS" -gt "$BEFORE_FAILS" ] || fail "rx_alloc_failures did not increment"
[ "$AFTER_RESETS" -gt "$BEFORE_RESETS" ] || fail "reset did not recover RX alloc failure"
ping -c 5 -W 2 10.0.2.2 || fail "ping failed after RX alloc failure recovery"

echo "=== Live kernel tracepoints ==="
echo 0 > /sys/kernel/tracing/tracing_on
grep -q "xnic_tx_submit:" /sys/kernel/tracing/trace || fail "missing xnic_tx_submit trace event"
grep -q "xnic_rx_complete:" /sys/kernel/tracing/trace || fail "missing xnic_rx_complete trace event"
grep -q "xnic_reset:" /sys/kernel/tracing/trace || fail "missing xnic_reset trace event"
grep -E "xnic_(tx_submit|rx_complete|reset):" /sys/kernel/tracing/trace | head -n 15

echo "=== Final ethtool -S ==="
ethtool -S "$IFACE"

echo "=== Kernel alert check ==="
if dmesg | grep -Eq "BUG:|Oops:|WARNING:|Call Trace:|null-ptr-deref"; then
	fail "kernel warning/oops detected in dmesg"
fi

echo "XNIC_QEMU_CI_PASS"
poweroff -f
EOF
chmod +x "$INITRD_DIR/init"

(cd "$INITRD_DIR" && find . | cpio -o -H newc --quiet | gzip -1 > "$WORK/initramfs.cpio.gz")

ACCEL="tcg"
CPU_ARG=""
if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then
	ACCEL="kvm"
	CPU_ARG="-cpu host"
fi

LOG="$WORK/qemu-ci.log"
echo "Booting QEMU (accel=$ACCEL, kernel=$KVER)..."
# shellcheck disable=SC2086
timeout 180 qemu-system-x86_64 \
	-machine "pc,accel=$ACCEL" $CPU_ARG -smp 2 -m 512 \
	-kernel "$VMLINUZ" \
	-initrd "$WORK/initramfs.cpio.gz" \
	-append "console=ttyS0 panic=1 quiet nokaslr" \
	-netdev "user,id=test,net=10.0.2.0/24" \
	-device "e1000,netdev=test,mac=52:54:00:11:00:02" \
	-nographic -no-reboot > "$LOG" 2>&1 || true

cat "$LOG"
grep -q "XNIC_QEMU_CI_PASS" "$LOG" || {
	echo "QEMU runtime smoke test failed" >&2
	exit 1
}
if grep -Eq "BUG:|Oops:|Call Trace:|null-ptr-deref" "$LOG"; then
	echo "Kernel oops/BUG detected in QEMU output" >&2
	exit 1
fi
echo "PASS qemu-runtime-test (accel=$ACCEL, kernel=$KVER)"
