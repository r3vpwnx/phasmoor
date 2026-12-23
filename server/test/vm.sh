#!/bin/bash
# Fresh Debian 12 cloud VM under QEMU/KVM, the way a user gets a new VPS.
#   ./vm.sh up     download+verify image, boot with cloud-init (ssh key), wait for ssh
#   ./vm.sh ssh    ssh into it      ./vm.sh down    stop and delete the VM disk
# Ports: ssh on 127.0.0.1:2222; VM tcp/443 on 10.88.0.1:443 (an address only the client namespace can reach).
set -euo pipefail
D=${GL_DIR:-/scratch/phasmoor-p1}; mkdir -p "$D/vm"; cd "$D/vm"
IMG_URL=https://cloud.debian.org/images/cloud/bookworm/latest
IMG=debian-12-genericcloud-amd64.qcow2
SSH="ssh -i $D/vm/key -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR debian@127.0.0.1"

up() {
  [ -f "$IMG" ] || {
    curl -fsSL -o "$IMG" "$IMG_URL/$IMG"; curl -fsSL -o SHA512SUMS "$IMG_URL/SHA512SUMS"
    grep " $IMG\$" SHA512SUMS | sha512sum -c --quiet || { rm -f "$IMG"; echo "image checksum FAILED"; exit 1; }
  }
  rm -f disk.qcow2; qemu-img create -q -f qcow2 -F qcow2 -b "$IMG" disk.qcow2 8G
  [ -f key ] || ssh-keygen -q -t ed25519 -N "" -f key
  mkdir -p seed
  printf 'instance-id: gl-%s\nlocal-hostname: phasmoor-vps\n' "$(date +%s)" > seed/meta-data
  cat > seed/user-data <<EOF
#cloud-config
users:
  - name: debian
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys: [$(cat key.pub)]
EOF
  genisoimage -quiet -output seed.iso -volid cidata -joliet -rock seed/user-data seed/meta-data
  # host side of the client link: the VM's 443 is forwarded to 10.88.0.1 only
  sudo ip link add gl2-h type veth peer name gl2-c 2>/dev/null || true
  sudo ip addr add 10.88.0.1/30 dev gl2-h 2>/dev/null || true; sudo ip link set gl2-h up
  qemu-system-x86_64 -enable-kvm -m 1536 -smp 2 -display none -daemonize -pidfile qemu.pid \
    -drive file=disk.qcow2,if=virtio -drive file=seed.iso,if=virtio,format=raw \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22,hostfwd=tcp:10.88.0.1:443-:443 \
    -device virtio-net-pci,netdev=n0 -serial file:console.log
  for i in $(seq 1 90); do $SSH true 2>/dev/null && { echo "vm up (ssh after $((i*2)) s)"; return; }; sleep 2; done
  echo "vm did not come up; see $D/vm/console.log"; exit 1
}

down() {
  [ -f qemu.pid ] && kill "$(cat qemu.pid)" 2>/dev/null || true; rm -f qemu.pid disk.qcow2 seed.iso
  sudo ip link del gl2-h 2>/dev/null || true
  echo "vm down"
}

case "${1:-}" in up) up ;; down) down ;; ssh) shift; $SSH "$@" ;; *) echo "usage: $0 up|ssh|down"; exit 2 ;; esac
