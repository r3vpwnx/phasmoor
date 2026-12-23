#!/bin/bash
# Named Debian 12 cloud VMs for building and desktop testing (QEMU/KVM, cloud-init, user-mode network).
#   vm2.sh up NAME SSHPORT MEM_MB CPUS DISK_GB     boot (first run downloads + verifies the image)
#   vm2.sh ssh NAME [cmd...]                        ssh in (user debian)
#   vm2.sh shot NAME OUT.png                        screenshot of the VM's display (QMP screendump)
#   vm2.sh down NAME                                stop and delete the VM disk
set -euo pipefail
D=${GL_DIR:-/scratch/phasmoor-p1}; mkdir -p "$D/vm"
# OS=debian12 (default) or OS=ubuntu2404; EXTRA_FWD="tcp:127.0.0.1:8443-:443" adds a port forward
OS=${OS:-debian12}
case "$OS" in
  debian12)   IMG_URL=https://cloud.debian.org/images/cloud/bookworm/latest; IMG=$D/vm/debian-12-genericcloud-amd64.qcow2; SUMS=SHA512SUMS; SUMCMD=sha512sum ;;
  ubuntu2404) IMG_URL=https://cloud-images.ubuntu.com/noble/current; IMG=$D/vm/noble-server-cloudimg-amd64.img; SUMS=SHA256SUMS; SUMCMD=sha256sum ;;
  *) echo "unknown OS $OS"; exit 2 ;;
esac
KEY=$D/vm/key
cmd=${1:?}; name=${2:?}; V=$D/vm/$name; mkdir -p "$V"
port() { cat "$V/sshport"; }
SSH() { ssh -i "$KEY" -p "$(port)" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ServerAliveInterval=30 debian@127.0.0.1 "$@"; }
case "$cmd" in
up)
  sp=${3:?}; mem=${4:?}; cpus=${5:?}; disk=${6:?}; echo "$sp" > "$V/sshport"
  [ -f "$IMG" ] || { curl -fsSL -o "$IMG" "$IMG_URL/$(basename "$IMG")"; curl -fsSL -o "$D/vm/$OS-$SUMS" "$IMG_URL/$SUMS"
                     (cd "$D/vm" && grep -E " \*?$(basename "$IMG")\$" "$OS-$SUMS" | sed 's/ \*/  /' | $SUMCMD -c --quiet) || { rm -f "$IMG"; echo "image checksum FAILED"; exit 1; }; }
  [ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N "" -f "$KEY"
  rm -f "$V/disk.qcow2"; qemu-img create -q -f qcow2 -F qcow2 -b "$IMG" "$V/disk.qcow2" "${disk}G"
  mkdir -p "$V/seed"
  printf 'instance-id: gl-%s-%s\nlocal-hostname: %s\n' "$name" "$(date +%s)" "$name" > "$V/seed/meta-data"
  cat > "$V/seed/user-data" <<EOF
#cloud-config
users:
  - name: debian
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys: [$(cat "$KEY.pub")]
growpart: {mode: auto, devices: ['/']}
EOF
  genisoimage -quiet -output "$V/seed.iso" -volid cidata -joliet -rock "$V/seed/user-data" "$V/seed/meta-data"
  qemu-system-x86_64 -enable-kvm -cpu host -m "$mem" -smp "$cpus" -display none -vga virtio -daemonize -pidfile "$V/qemu.pid" \
    -qmp "unix:$V/qmp.sock,server,nowait" \
    -drive file="$V/disk.qcow2",if=virtio -drive file="$V/seed.iso",if=virtio,format=raw \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$sp"-:22${EXTRA_FWD:+,hostfwd=$EXTRA_FWD} -device virtio-net-pci,netdev=n0 -serial file:"$V/console.log"
  for i in $(seq 1 90); do SSH true 2>/dev/null && { echo "$name up (ssh after $((i*2)) s)"; exit 0; }; sleep 2; done
  echo "$name did not come up; see $V/console.log"; exit 1 ;;
ssh) shift 2; SSH "$@" ;;
shot)
  out=${3:?}
  python3 - "$V/qmp.sock" "$V/screen.ppm" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); f = s.makefile("rw")
f.readline()
for c in ({"execute": "qmp_capabilities"}, {"execute": "screendump", "arguments": {"filename": sys.argv[2]}}):
    f.write(json.dumps(c) + "\n"); f.flush(); f.readline()
PY
  convert "$V/screen.ppm" "$out" ;;
down)
  [ -f "$V/qemu.pid" ] && kill "$(cat "$V/qemu.pid")" 2>/dev/null || true
  sleep 1; rm -rf "$V"; echo "$name down" ;;
*) echo "usage: $0 up|ssh|shot|down NAME ..."; exit 2 ;;
esac
