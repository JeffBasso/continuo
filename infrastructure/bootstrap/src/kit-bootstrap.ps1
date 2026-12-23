# kit-bootstrap.ps1: the least-click bootstrap, Hyper-V or Proxmox to a running K3s cluster.
# Built by bootstrap/build.ps1 from pcb-design-kit; do not edit. Run it with -Target hyperv or
# -Target proxmox -ProxmoxHost <name>; -WhatIf lists the steps and changes nothing.

# ---- src/00-Param.ps1 ----
param(
    [ValidateSet('hyperv', 'proxmox')][string]$Target,
    [string]$ProxmoxHost,
    [string]$ProxmoxIp,
    [string]$Name,
    [int]$Cpu,
    [int]$MemoryGiB,
    [int]$DiskGiB,
    [int]$LonghornDiskGiB,
    [switch]$Throwaway,
    [string]$Temperament,
    [ValidateSet('test', 'prod')][string]$Environment,
    [switch]$Remove,
    [switch]$RemoveData,
    [switch]$Uninstall,
    [switch]$WhatIf,
    [switch]$Resume,
    [switch]$UsbBackup,
    [string]$AlertLabel,
    [string]$ReportIssue,
    [switch]$CollectorOnly,
    [switch]$CollectorPc,
    [ValidateSet('collector', 'helper')][string]$DeskUpdate
)

$script:KbBuilt = $true
$script:KbData = @{}
$script:KbData['cloud-init/backup-tunnel.sh'] = @'
#!/usr/bin/env bash
# backup-tunnel.sh: the VM's side of the USB stick backups. The bootstrap's backup tunnel step pipes it
# to the VM over SSH and runs it under sudo:
#   bash -s -- state <garage-s3 clusterIP> <key type> <key base64>   prints user=, keys= and sshd= lines
#   bash -s -- apply <garage-s3 clusterIP> <key type> <key base64>   makes them so; says what changed
# It makes the `kit-backup` user (no password, no shell, no sudo, no groups; `*` in shadow, not the locked `!` useradd
# leaves, because an sshd without PAM refuses every key of a locked account), gives it the Proxmox host's one tunnel key,
# restricted to a local forward to <clusterIP>:3900, and an sshd Match block that allows nothing else. The tunnel rides
# the VM's existing port 22: nothing new opens. sshd -t checks the block before sshd reloads; a block it refuses is
# taken out again (the old one put back), so sshd never reloads a broken config. Exit 3 with one line: refused.
# Not `backup`: Debian and Ubuntu already have a system user by that name (home /var/backups). A kit-backup user with
# another home is someone else's: state says user=other and apply refuses it.
# BT_ROOT prefixes every path (the tests).
set -u

R="${BT_ROOT:-}"
U=kit-backup
HOME_DIR=/var/lib/kit-backup
KEYS="$R$HOME_DIR/.ssh/authorized_keys"
DROPIN="$R/etc/ssh/sshd_config.d/60-kit-backup.conf"

refuse() { echo "backup-tunnel: $*" >&2; exit 3; }

[ "$#" -eq 4 ] || refuse "usage: backup-tunnel.sh state|apply <clusterIP> <key type> <key base64>"
cmd="$1" ip="$2" ktype="$3" kb64="$4"
case "$cmd" in state|apply) ;; *) refuse "unknown command '$cmd'" ;; esac
[[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || refuse "'$ip' isn't an IPv4 address"
[ "$ktype" = ssh-ed25519 ] || refuse "the tunnel key must be ssh-ed25519, not '$ktype'"
[[ "$kb64" =~ ^[A-Za-z0-9+/]+=*$ ]] || refuse "the tunnel key isn't base64"

want_keys() { printf 'restrict,port-forwarding,permitopen="%s:3900" %s %s kit-usb-backup\n' "$ip" "$ktype" "$kb64"; }
want_dropin() {
  cat <<EOF
# The USB stick backups' tunnel: the Proxmox host's kit-backup user may only forward to Garage's
# S3 endpoint. Written by the bootstrap's backup tunnel step; it rewrites this file on every run.
Match User $U
    AllowTcpForwarding local
    PermitOpen $ip:3900
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
    ForceCommand /bin/false
    PasswordAuthentication no
    KbdInteractiveAuthentication no
Match all
EOF
}
# same <file> <function>: 0 the file holds exactly what the function prints, 1 missing, 2 something else
same() {
  [ -f "$1" ] || return 1
  [ "$(cat "$1")" = "$("$2")" ] && return 0
  return 2
}
word() { case "$1" in 0) echo ok ;; 1) echo missing ;; *) echo other ;; esac; }
# locked: 0 when kit-backup's shadow entry starts with ! (useradd's default), which an sshd without PAM refuses keys for
locked() { case "$(getent shadow "$U" 2>/dev/null | cut -d: -f2)" in '!'*) return 0 ;; *) return 1 ;; esac; }
# user_home: kit-backup's home from passwd; empty when there is no such user
user_home() { getent passwd "$U" 2>/dev/null | cut -d: -f6; }

if [ "$cmd" = state ]; then
  h="$(user_home)"
  if [ -z "$h" ]; then echo user=no; elif [ "$h" != "$HOME_DIR" ]; then echo user=other; elif locked; then echo user=locked; else echo user=yes; fi
  same "$KEYS" want_keys; echo "keys=$(word $?)"
  same "$DROPIN" want_dropin; echo "sshd=$(word $?)"
  exit 0
fi

changed=0
umask 077
h="$(user_home)"
if [ -z "$h" ]; then
  useradd --system --shell /usr/sbin/nologin --no-create-home --home-dir "$HOME_DIR" "$U" ||
    refuse "useradd $U failed"
  echo "made the $U user"; changed=1
elif [ "$h" != "$HOME_DIR" ]; then
  refuse "a user $U already exists with home $h, not $HOME_DIR: it isn't the kit's, so nothing was changed"
fi
if locked; then
  usermod -p '*' "$U" || refuse "usermod -p '*' $U failed"
  echo "unlocked the $U user (no password; keys only)"; changed=1
fi
if ! same "$KEYS" want_keys; then
  mkdir -p "${KEYS%/*}" && chmod 755 "$R$HOME_DIR" && chmod 700 "${KEYS%/*}" || refuse "couldn't make ${KEYS%/*}"
  want_keys > "$KEYS.new" && chmod 600 "$KEYS.new" && mv "$KEYS.new" "$KEYS" || refuse "couldn't write $KEYS"
  chown -R "$U:$U" "${KEYS%/*}" || refuse "couldn't give ${KEYS%/*} to $U"
  echo "set the $U user's tunnel key"; changed=1
fi
if ! same "$DROPIN" want_dropin; then
  old=""
  [ -f "$DROPIN" ] && old="$(cat "$DROPIN")"
  umask 022
  want_dropin > "$DROPIN.new" && chmod 644 "$DROPIN.new" && mv "$DROPIN.new" "$DROPIN" || refuse "couldn't write $DROPIN"
  if ! err="$(sshd -t 2>&1)"; then
    if [ -n "$old" ]; then printf '%s\n' "$old" > "$DROPIN"; else rm -f "$DROPIN"; fi
    refuse "sshd -t refused the backup block, so it was taken out again: $(printf '%s' "$err" | head -n 1)"
  fi
  if systemctl is-active --quiet ssh; then
    systemctl reload ssh || refuse "systemctl reload ssh failed"
  fi
  echo "wrote $DROPIN (sshd -t passed)"; changed=1
fi
[ "$changed" = 1 ] || echo "backup tunnel: no change"
exit 0
'@
$script:KbData['cloud-init/bootstrap.sh.tmpl'] = @'
#!/bin/bash
# kit-bootstrap's in-VM step, run once by cloud-init's runcmd.
# K3s and its install.sh are sha256-checked before anything runs; any failure writes its reason to
# /var/lib/kit/bootstrap.failed, which the PC reports. The node Ready writes bootstrap.done and turns cloud-init off.
# It never prints /etc/rancher/k3s/config.yaml: that file holds the token.
set -u
state=/var/lib/kit
mkdir -p "$state" /usr/local/lib/kit
# Proxmox: the guest agent was installed this boot and doesn't start by itself until the next one, and the
# PC reads the VM's address from it. Hyper-V has no such unit.
if systemctl cat qemu-guest-agent >/dev/null 2>&1; then systemctl start qemu-guest-agent || true; fi
rm -f "$state/bootstrap.failed"
[ -f "$state/bootstrap.done" ] && exit 0

fail() {
  echo "$1" > "$state/bootstrap.failed"
  echo "kit-bootstrap: failed: $1"
  exit 1
}

# fetch <url> <file> <sha256> <name>: to <file>.part, checked, then moved into place.
fetch() {
  rm -f "$2.part"
  curl -fsSL --retry 5 --retry-delay 5 --connect-timeout 20 -o "$2.part" "$1" || { rm -f "$2.part"; fail "$4: download failed"; }
  echo "$3  $2.part" | sha256sum -c --status || { rm -f "$2.part"; fail "$4: sha256 mismatch (expected $3); the file was deleted"; }
  mv "$2.part" "$2"
}

fetch '{{K3S_URL}}' /usr/local/bin/k3s '{{K3S_SHA256}}' k3s
chmod 0755 /usr/local/bin/k3s
fetch '{{INSTALL_URL}}' /usr/local/lib/kit/install.sh '{{INSTALL_SHA256}}' install.sh
echo "kit-bootstrap: k3s and install.sh match their pins; installing K3s {{K3S_VERSION}}"
INSTALL_K3S_SKIP_DOWNLOAD=true INSTALL_K3S_VERSION='{{K3S_VERSION}}' sh /usr/local/lib/kit/install.sh || fail "install.sh failed (exit $?)"

# Cilium: K3s runs with no flannel and no kube-proxy, so the node can't be Ready until it's in. The seed put the
# manifest here; it must still match the hash the PC pinned. The API answers well before the node is Ready.
api=no
for i in $(seq 1 60); do
  if /usr/local/bin/k3s kubectl get --raw /readyz >/dev/null 2>&1; then api=yes; break; fi
  sleep 5
done
[ "$api" = yes ] || fail "the K3s API didn't answer 5 minutes after K3s started"
sha256sum -c --status /var/lib/kit/cilium-lkg.yaml.sha256 || fail "cilium: the manifest's sha256 doesn't match the seed"
/usr/local/bin/k3s kubectl apply --server-side --field-manager=kit-bootstrap -f /var/lib/kit/cilium-lkg.yaml >/dev/null || fail "cilium: apply failed (exit $?)"
echo "kit-bootstrap: Cilium {{CILIUM_VERSION}} applied; waiting for the node"

for i in $(seq 1 180); do
  s=$(/usr/local/bin/k3s kubectl get node '{{NAME}}' -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  if [ "$s" = "True" ]; then
    touch /etc/cloud/cloud-init.disabled
    date -u +%Y-%m-%dT%H:%M:%SZ > "$state/bootstrap.done"
    echo "kit-bootstrap: node {{NAME}} is Ready"
    exit 0
  fi
  sleep 5
done
fail "node {{NAME}} was not Ready 15 minutes after Cilium was applied"
'@
$script:KbData['cloud-init/longhorn-node.sh'] = @'
#!/usr/bin/env bash
# longhorn-node.sh: readies a bootstrap node for Longhorn. kit-bootstrap sends it over SSH on every paste
# (sudo bash -s -- <command> ...); it only reads until a command says to change something.
#   state <selector> [node]  key=value lines: the disk, its filesystem, the mount, marker, fstab, drop-in, packages,
#                            iscsid, multipath, the local-path .skip file and the node label
#   prepare <selector>       formats a blank disk (ext4, label kit-longhorn), makes the empty directory under it
#                            immutable, adds the fstab line and K3s's drop-in, mounts it, writes the marker once
#   grow <selector>          the disk was made bigger: rescan it and grow the filesystem
#   packages                 open-iscsi and nfs-common from Ubuntu's archive, iscsid on, multipath kept off sd*
#   skip                     K3s stops managing local-storage.yaml (only once it has made its objects)
#   label [node]             (default: this host's name, which is K3s's node name) node.longhorn.io/create-default-disk=true, only on a mounted disk whose marker matches
# <selector> is lun:<n> (Hyper-V: SCSI location n) or serial:<s> (Proxmox: the disk serial). Refusals exit 3 with one
# line on stderr and change nothing. LH_ROOT prefixes every file path (the tests' fake root).
set -eu

R="${LH_ROOT:-}"
MNT=/var/lib/longhorn
LABEL=kit-longhorn
MARKER="$R$MNT/.kit-longhorn-disk"
FSTAB="$R/etc/fstab"
FSTAB_LINE="LABEL=$LABEL $MNT ext4 defaults,discard,nofail,x-systemd.device-timeout=30s 0 2"
DROPIN="$R/etc/systemd/system/k3s.service.d/10-kit-longhorn.conf"
MPCONF="$R/etc/multipath/conf.d/kit-longhorn.conf"
SKIP="$R/var/lib/rancher/k3s/server/manifests/local-storage.yaml.skip"
NODE_LABEL=node.longhorn.io/create-default-disk

refuse() { echo "$*" >&2; exit 3; }

field() { printf '%s' "$1" | sed -n "s/.*$2=\"\\([^\"]*\\)\".*/\\1/p"; }

# The disk the selector names, never the one / is on; empty when there is none.
find_dev() {
  local sel="$1" kind="${1%%:*}" want="${1#*:}" line name type hctl serial
  case "$kind" in lun|serial) ;; *) refuse "selector '$sel' is not lun:<n> or serial:<s>" ;; esac
  lsblk -dnpPo NAME,TYPE,HCTL,SERIAL | while IFS= read -r line; do
    name="$(field "$line" NAME)"; type="$(field "$line" TYPE)"; hctl="$(field "$line" HCTL)"; serial="$(field "$line" SERIAL)"
    [ "$type" = disk ] || continue
    if [ "$kind" = lun ] && [ "${hctl##*:}" = "$want" ]; then echo "$name"; break; fi
    if [ "$kind" = serial ] && [ "$serial" = "$want" ]; then echo "$name"; break; fi
  done
}

root_disk() { echo "/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" | head -n 1)"; }

# blkid's view of a device as TYPE, LABEL, UUID, PTTYPE variables (empty when blank).
probe() {
  TYPE=''; LABEL_=''; UUID=''; PTTYPE=''
  local out k v
  out="$(blkid -p -o export "$1" 2>/dev/null || true)"
  while IFS='=' read -r k v; do
    case "$k" in TYPE) TYPE="$v" ;; LABEL) LABEL_="$v" ;; UUID) UUID="$v" ;; PTTYPE) PTTYPE="$v" ;; esac
  done <<EOF
$out
EOF
}

mounted() { mountpoint -q "$R$MNT"; }
mounted_uuid() { findmnt -no UUID "$R$MNT" 2>/dev/null || true; }

marker_state() {
  local u
  [ -f "$MARKER" ] || { echo missing; return; }
  u="$(mounted_uuid)"
  if [ -n "$u" ] && grep -q "^kit-longhorn uuid=$u " "$MARKER"; then echo ok; else echo wrong; fi
}

osdir_state() {
  if mounted; then echo hidden
  elif [ ! -d "$R$MNT" ]; then echo absent
  elif [ -z "$(ls -A "$R$MNT")" ]; then echo empty
  else echo files; fi
}

pkgs_ok() { dpkg-query -W -f='${Status}\n' open-iscsi nfs-common 2>/dev/null | grep -c '^install ok installed$' | grep -qx 2; }
yn() { if "$@"; then echo yes; else echo no; fi; }

cmd_state() {
  local sel="$1" node="${2:-$(hostname)}" dev size=0 imm=n/a
  dev="$(find_dev "$sel")"
  probe "${dev:-/dev/null}"
  [ -z "$dev" ] || size="$(blockdev --getsize64 "$dev")"
  if ! mounted && [ -d "$R$MNT" ]; then
    case "$(lsattr -d "$R$MNT" 2>/dev/null | cut -d' ' -f1)" in *i*) imm=yes ;; *) imm=no ;; esac
  fi
  echo "device=$dev"
  echo "size=$size"
  echo "fs=${dev:+$TYPE}"
  echo "label=${dev:+$LABEL_}"
  echo "parttable=${dev:+$PTTYPE}"
  echo "mounted=$(yn mounted)"
  echo "uuid=$(mounted_uuid)"
  echo "marker=$(marker_state)"
  echo "fstab=$(yn grep -qxF "$FSTAB_LINE" "$FSTAB")"
  echo "dropin=$(yn grep -qx "RequiresMountsFor=$MNT" "$DROPIN")"
  echo "immutable=$imm"
  echo "osdir=$(osdir_state)"
  echo "packages=$(yn pkgs_ok)"
  echo "iscsid=$(yn systemctl is-enabled -q iscsid)"
  echo "multipath=$(yn grep -qF 'devnode "^sd[a-z0-9]+"' "$MPCONF")"
  echo "skip=$(yn test -e "$SKIP")"
  echo "provisioner=$(yn k3s kubectl -n kube-system get deploy local-path-provisioner -o name)"
  if [ -n "$node" ] && [ "$(k3s kubectl get node "$node" -o "jsonpath={.metadata.labels.node\\.longhorn\\.io/create-default-disk}" 2>/dev/null || true)" = true ]; then
    echo "labelled=yes"
  else
    echo "labelled=no"
  fi
}

cmd_prepare() {
  local sel="$1" dev fresh=0 waited=0
  # A disk the paste just hot-added can take a few seconds to show up.
  while dev="$(find_dev "$sel")"; [ -z "$dev" ] && [ "$waited" -lt "${LH_WAIT:-30}" ]; do
    command -v udevadm > /dev/null 2>&1 && udevadm settle 2>/dev/null || true
    sleep 1; waited=$((waited + 1))
  done
  [ -n "$dev" ] || refuse "no disk matches $sel; nothing was formatted"
  [ "$dev" != "$(root_disk)" ] || refuse "$sel is $dev, the OS disk; nothing was formatted"
  probe "$dev"
  [ -z "$PTTYPE" ] || refuse "$dev holds a partition table ($PTTYPE); nothing was formatted"
  if [ -n "$TYPE" ] && { [ "$TYPE" != ext4 ] || [ "$LABEL_" != "$LABEL" ]; }; then
    refuse "$dev holds $TYPE labelled '$LABEL_', not ext4 labelled $LABEL; nothing was formatted"
  fi
  if grep -v '^[[:space:]]*#' "$FSTAB" | awk '{print $2}' | grep -qx "$MNT" && ! grep -qxF "$FSTAB_LINE" "$FSTAB"; then
    refuse "$FSTAB mounts something else at $MNT; nothing was changed"
  fi
  if mounted; then
    [ -n "$UUID" ] && [ "$(mounted_uuid)" = "$UUID" ] || refuse "something other than $dev is mounted at $MNT; nothing was changed"
  else
    case "$(osdir_state)" in
      files) refuse "$MNT holds files on the OS disk; move them away first, nothing was changed" ;;
      absent) mkdir -p "$R$MNT" ;;
    esac
    case "$(lsattr -d "$R$MNT" 2>/dev/null | cut -d' ' -f1)" in *i*) ;; *) chattr +i "$R$MNT" ;; esac
  fi
  if [ -f "$MARKER" ] && mounted && [ "$(marker_state)" = wrong ]; then
    refuse "$MARKER names another filesystem than $dev's ($(mounted_uuid)); nothing was changed"
  fi
  if [ -z "$TYPE" ]; then mkfs.ext4 -q -L "$LABEL" "$dev"; fresh=1; fi
  grep -qxF "$FSTAB_LINE" "$FSTAB" || echo "$FSTAB_LINE" >> "$FSTAB"
  if ! grep -qx "RequiresMountsFor=$MNT" "$DROPIN" 2>/dev/null; then
    mkdir -p "$(dirname "$DROPIN")"
    printf '# kit-bootstrap: K3s starts only with the Longhorn disk mounted.\n[Unit]\nRequiresMountsFor=%s\n' "$MNT" > "$DROPIN"
  fi
  systemctl daemon-reload
  mounted || mount "$R$MNT"
  case "$(marker_state)" in
    missing) echo "kit-longhorn uuid=$(mounted_uuid) made=$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$MARKER"; chmod 0644 "$MARKER" ;;
    wrong) refuse "$MARKER names another filesystem than $dev's ($(mounted_uuid)); nothing was changed" ;;
  esac
  [ "$fresh" = 0 ] || echo "formatted $dev as ext4 $LABEL"
  echo "mounted $dev at $MNT"
  # A VM that booted without its disk has K3s waiting for this mount (RequiresMountsFor); now it can start.
  if systemctl is-enabled -q k3s 2>/dev/null && ! systemctl is-active -q k3s; then
    systemctl start --no-block k3s
    echo "started K3s, which was waiting for the disk"
  fi
}

cmd_grow() {
  local dev
  dev="$(find_dev "$1")"
  [ -n "$dev" ] || refuse "no disk matches $1"
  echo 1 > "$R/sys/class/block/$(basename "$dev")/device/rescan"
  resize2fs "$dev"
}

cmd_packages() {
  if ! pkgs_ok; then
    apt-get update -q
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q open-iscsi nfs-common
  fi
  systemctl is-enabled -q iscsid && systemctl is-active -q iscsid || systemctl enable --now iscsid
  if ! grep -qF 'devnode "^sd[a-z0-9]+"' "$MPCONF" 2>/dev/null; then
    mkdir -p "$(dirname "$MPCONF")"
    printf '# kit-bootstrap: Longhorn attaches its volumes as sd* devices; multipathd must leave them alone.\nblacklist {\n    devnode "^sd[a-z0-9]+"\n}\n' > "$MPCONF"
    if systemctl is-active -q multipathd; then systemctl restart multipathd; fi
  fi
}

cmd_skip() {
  k3s kubectl -n kube-system get deploy local-path-provisioner -o name > /dev/null 2>&1 ||
    refuse "K3s hasn't made its local-path provisioner yet; the .skip file waits for it"
  mkdir -p "$(dirname "$SKIP")"
  [ -e "$SKIP" ] || : > "$SKIP"
}

cmd_label() {
  local node="${1:-$(hostname)}"
  mounted && [ "$(marker_state)" = ok ] || refuse "$MNT isn't the mounted Longhorn disk with its marker; the node isn't labelled"
  k3s kubectl label node "$node" "$NODE_LABEL=true" --overwrite > /dev/null
}

c="${1:-}"; shift || true
case "$c" in
  state)    cmd_state "$@" ;;
  prepare)  cmd_prepare "$@" ;;
  grow)     cmd_grow "$@" ;;
  packages) cmd_packages ;;
  skip)     cmd_skip ;;
  label)    cmd_label "$@" ;;
  *) refuse "usage: longhorn-node.sh state|prepare|grow|packages|skip|label" ;;
esac
'@
$script:KbData['cloud-init/user-data.tmpl'] = @'
#cloud-config
# kit-bootstrap seed, rendered by bootstrap/src/06-Seed.ps1.
# It holds the K3s token and the VM's SSH host key: the PC keeps the ISO owner-only and deletes it once Ready.
hostname: {{NAME}}
users:
  - name: kit
    gecos: kit-bootstrap
    shell: /bin/bash
    lock_passwd: true
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    ssh_authorized_keys:
      - {{PUBLIC_KEY}}
disable_root: true
ssh_pwauth: false
ssh_deletekeys: true
ssh_genkeytypes: []
ssh_keys:
  ed25519_private: |
{{HOST_KEY_PRIVATE}}
  ed25519_public: {{HOST_KEY_PUBLIC}}
package_update: true
packages:
  - {{GUEST_PACKAGE}}
  # Longhorn's node needs: iSCSI for its volumes, NFS for RWX and backups. The paste's Longhorn packages
  # step checks them on every run, so an older VM gets them there.
  - open-iscsi
  - nfs-common
write_files:
  - path: /etc/rancher/k3s/config.yaml
    owner: root:root
    permissions: '0600'
    content: |
      write-kubeconfig-mode: "0600"
      node-name: {{NAME}}
      flannel-backend: "none"
      disable-network-policy: true
      disable-kube-proxy: true
{{TLS_SAN}}      token: {{TOKEN}}
  # Cilium, the cluster's network: bootstrap.sh checks and applies it before the node can be Ready. It stays here as
  # the last-known-good copy for break-glass (continuo's infrastructure/cilium/README.md).
  - path: /var/lib/kit/cilium-lkg.yaml
    owner: root:root
    permissions: '0600'
    encoding: gz+b64
    content: {{CILIUM_GZ_B64}}
  - path: /var/lib/kit/cilium-lkg.yaml.sha256
    owner: root:root
    permissions: '0600'
    content: "{{CILIUM_SHA256}}  /var/lib/kit/cilium-lkg.yaml\n"
  - path: /usr/local/lib/kit/bootstrap.sh
    owner: root:root
    permissions: '0700'
    encoding: b64
    content: {{BOOTSTRAP_SH_B64}}
runcmd:
  - [ /usr/local/lib/kit/bootstrap.sh ]
'@
$script:KbData['collector/SHA256SUMS'] = @'
837c1ff43b15cc5088f57bf06b59a5b3b694db0afbeae55d0762c91b41c989e8  config/base.yaml
bed77630194d06ccf69d069e53f8dc2671deca7dc71d5c61d18183baf567e0b1  config/desktop.yaml
370c5649247cc86b3259ca4f514fcd022c8fe026c02f134a4f2d4af531146d8c  config/host-hyperv.yaml
a173d183fd835b5ece15c9a79ed0a0b1dcd52534c51c71977a81d6bd071813f9  config/host-proxmox.yaml
6e39030bc5a349cc2502b374f20ef1867a0c9fb38dfd035802a170fea3482818  config/host.yaml
9b59897c2306cd77c6fc3d69043750fa7119aa9c906e8a7c3d43f9f177114399  config/sender-claude-code.yaml
b051451db9b7cfe59fab99bf9caec50d72abf14a1e20ed50397c9887064ae4a4  config/sender-codex_exec.yaml
edc225ecde5f69332b3e29a0d9c347eefe5f4ffc1b6379acae23fdb8d711e7ba  config/sender-kit-agent-telemetry.yaml
f5232e34fa6f1aae13eb58ac8344eb0740b9c197650066078e1ea8bf3240324d  config/sender-kit-collector-test.yaml
5a900eaad812a17da3ff673d724727a0c08955503d19766a91d3aed61876ad05  config/with-both.yaml
7a82d2f8ec4d09914161b214a2ca6d135ea7c531aa2aa0956486b72d3acd5208  config/with-desktop.yaml
4bd14f44f2e10bf054cb8896c3ff3c28d36813d5d0e52655b85f5d8a30f533c2  config/with-host.yaml
049ee1436d8bb20809c6468b9f45fe659a699578f4ea078d5f67f467fe10e173  install-linux.sh
1483fec0ab7884e3e2806707bc6b1917cc4157788a4a90917668251aea024c11  kit-otelcol.service
3874caf6800a58555af1f98bd8835b26b488d0348cae5453c98e5bf1dd85ba6b  pins.json
'@
$script:KbData['collector/config/base.yaml'] = @'
# Every machine: the positions, the memory limit and the collector's own numbers.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
extensions:
  file_storage/positions:
    directory: "${env:KIT_OTEL_DATA}/positions"
    create_directory: true
processors:
  memory_limiter:
    check_interval: 1s
    limit_mib: 200
    spike_limit_mib: 40
service:
  extensions:
  - file_storage/positions
  telemetry:
    logs:
      level: info
      encoding: json
    metrics:
      level: normal
      readers:
      - pull:
          exporter:
            prometheus:
              host: 127.0.0.1
              port: "${env:KIT_OTEL_METRICS_PORT}"
'@
$script:KbData['collector/config/desktop.yaml'] = @'
# The desktop stream: the intake on 127.0.0.1 and its way out.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
extensions:
  file_storage/desktop:
    directory: "${env:KIT_OTEL_DATA}/queue-desktop"
    create_directory: true
    compaction:
      on_start: true
      on_rebound: true
      directory: "${env:KIT_OTEL_DATA}/queue-desktop"
  bearertokenauth/desktop:
    filename: "${env:KIT_OTEL_KEYS}/desktop.token"
  bearertokenauth/intake:
    filename: "${env:KIT_OTEL_KEYS}/intake.key"
receivers:
  otlp:
    protocols:
      grpc:
        endpoint: "127.0.0.1:${env:KIT_OTEL_GRPC_PORT}"
        auth:
          authenticator: bearertokenauth/intake
        max_recv_msg_size_mib: 4
      http:
        endpoint: "127.0.0.1:${env:KIT_OTEL_HTTP_PORT}"
        auth:
          authenticator: bearertokenauth/intake
        max_request_body_size: 4194304
exporters:
  otlp_http/desktop:
    endpoint: "${env:KIT_OTEL_DESKTOP_ENDPOINT}"
    auth:
      authenticator: bearertokenauth/desktop
    tls:
      ca_file: "${env:KIT_OTEL_KEYS}/desktop-ca.crt"
      min_version: '1.2'
      reload_interval: 1m
    timeout: 10s
    retry_on_failure:
      enabled: true
      initial_interval: 1s
      max_interval: 1m
      max_elapsed_time: 0s
    sending_queue:
      enabled: true
      storage: file_storage/desktop
      sizer: bytes
      queue_size: 314572800
      block_on_overflow: false
      num_consumers: 2
'@
$script:KbData['collector/config/host-hyperv.yaml'] = @'
# Reading the Hyper-V host's activity: the JEA transcripts.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
receivers:
  file_log/host:
    include:
    - "${env:KIT_OTEL_HOST_FILES}/PowerShell_transcript.*.txt"
    start_at: beginning
    fingerprint_size: 500
    include_file_name: true
    include_file_record_offset: true
    storage: file_storage/positions
    max_log_size: 64KiB
    retry_on_failure:
      enabled: true
      initial_interval: 1s
      max_interval: 30s
      max_elapsed_time: 0s
    header:
      pattern: '^\x{FEFF}?(\*{22}|Windows PowerShell transcript start|(Start time|Username|RunAs User|Configuration Name|Machine|Host Application|Process ID|PSVersion|PSEdition|PSCompatibleVersions|BuildVersion|CLRVersion|WSManStackVersion|PSRemotingProtocolVersion|SerializationVersion): .*)\s*$$'
      metadata_operators:
      - type: regex_parser
        on_error: send_quiet
        regex: '^Username: (?P<account>[A-Za-z0-9._-]{1,64}\\[A-Za-z0-9._-]{1,64})\s*$$'
      - type: regex_parser
        on_error: send_quiet
        regex: '^RunAs User: (?P<run_as>WinRM Virtual Users\\[A-Za-z0-9 ._-]{1,128})\s*$$'
      - type: regex_parser
        on_error: send_quiet
        regex: '^Configuration Name: (?P<door>kit\.hv\.install|kit\.hv\.read)\s*$$'
    operators:
    - type: regex_parser
      parse_from: body
      on_error: drop_quiet
      regex: '^(PS>|>> )?(CommandInvocation\((?P<cmd>Get-VMIntegrationService|Remove-VMNetworkAdapter|Remove-VMHardDiskDrive|Add-VMNetworkAdapter|Get-VMNetworkAdapter|Add-VMHardDiskDrive|Get-VMHardDiskDrive|Remove-VMDvdDrive|Set-KitHvBootDisk|Set-VMProcessor|Add-VMDvdDrive|Exit-PSSession|Get-FormatData|Get-VMDvdDrive|Get-VMFirmware|Get-VMSnapshot|Measure-Object|Set-VMFirmware|Select-Object|Get-VMSwitch|Get-WinEvent|New-VMSwitch|Set-VMMemory|Get-Command|Clear-Host|Get-VMBios|Get-VMHost|Measure-VM|Resize-VHD|Remove-VM|Rename-VM|Get-Help|Start-VM|Get-VHD|New-VHD|Stop-VM|Get-VM|New-VM|Set-VM)\): "|ParameterBinding\((?P<pcmd>Get-VMIntegrationService|Remove-VMNetworkAdapter|Remove-VMHardDiskDrive|Add-VMNetworkAdapter|Get-VMNetworkAdapter|Add-VMHardDiskDrive|Get-VMHardDiskDrive|Remove-VMDvdDrive|Set-KitHvBootDisk|Set-VMProcessor|Add-VMDvdDrive|Exit-PSSession|Get-FormatData|Get-VMDvdDrive|Get-VMFirmware|Get-VMSnapshot|Measure-Object|Set-VMFirmware|Select-Object|Get-VMSwitch|Get-WinEvent|New-VMSwitch|Set-VMMemory|Get-Command|Clear-Host|Get-VMBios|Get-VMHost|Measure-VM|Resize-VHD|Remove-VM|Rename-VM|Get-Help|Start-VM|Get-VHD|New-VHD|Stop-VM|Get-VM|New-VM|Set-VM)\): name="(?P<param>AutomaticCheckpointsEnabled|AutomaticStartAction|DynamicMemoryEnabled|AutomaticStopAction|InformationVariable|ControllerLocation|MemoryStartupBytes|SecureBootTemplate|InformationAction|ControllerNumber|EnableSecureBoot|PipelineVariable|StaticMacAddress|WarningVariable|CheckpointType|ControllerType|ErrorVariable|WarningAction|ArgumentList|ComputerName|ListImported|StartupBytes|CommandType|ErrorAction|OutVariable|Generation|SwitchName|SwitchType|MaxEvents|OutBuffer|SizeBytes|Property|TypeName|Confirm|Dynamic|LogName|NewName|TurnOff|Verbose|Module|VMName|WhatIf|Count|Debug|Force|NoVHD|Notes|Name|Path|All|Id)"; value=)'
    - type: add
      field: body
      value: 'EXPR((attributes.param ?? "") == "" ? "!" : attributes.param)'
    - type: filter
      expr: attributes.door == nil
    - type: regex_parser
      parse_from: attributes["log.file.name"]
      on_error: drop_quiet
      regex: ^PowerShell_transcript\.[^.]{1,64}\.(?P<session>[A-Za-z0-9+_=%-]{1,40})\.(?P<y>\d{4})(?P<mo>\d\d)(?P<d>\d\d)(?P<h>\d\d)(?P<mi>\d\d)(?P<s>\d\d)\.txt$$
    - type: add
      field: attributes.action
      value: 'EXPR((attributes.cmd ?? "") == "" ? attributes.pcmd : attributes.cmd)'
    - type: add
      field: attributes.ident
      value: EXPR(attributes["log.file.name"])
    - type: add
      field: attributes.offset
      value: EXPR(attributes["log.file.record_offset"])
    - type: add
      field: attributes.started
      value: EXPR(attributes.y + "-" + attributes.mo + "-" + attributes.d + "T" + attributes.h + ":" + attributes.mi + ":" + attributes.s)
    - type: add
      field: attributes.key
      value: EXPR(attributes.ident + "|" + attributes.action)
    - type: recombine
      combine_field: body
      combine_with: ','
      is_first_entry: body == "!"
      source_identifier: attributes.key
      overwrite_with: oldest
      force_flush_period: 1s
      max_log_size: 16KiB
    - type: filter
      expr: not (body startsWith "!")
    - type: add
      field: attributes.parameters
      value: 'EXPR(len(body) > 2 ? body[2:] : "")'
service:
  pipelines:
    logs/host:
      receivers:
      - file_log/host
      processors:
      - memory_limiter
      - filter/host
      - transform/host
      exporters:
      - failover/host
'@
$script:KbData['collector/config/host-proxmox.yaml'] = @'
# Reading the Proxmox host's activity: the API access log and the task log.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
receivers:
  file_log/api:
    include:
    - "${env:KIT_OTEL_HOST_FILES}/pveproxy/access.log"
    - "${env:KIT_OTEL_HOST_FILES}/pveproxy/access.log.1"
    start_at: beginning
    fingerprint_size: 72
    include_file_name: true
    include_file_record_offset: true
    storage: file_storage/positions
    max_log_size: 64KiB
    retry_on_failure:
      enabled: true
      initial_interval: 1s
      max_interval: 30s
      max_elapsed_time: 0s
    operators:
    - type: regex_parser
      parse_from: body
      on_error: drop_quiet
      regex: '^\S+ - (?P<account>(mcp-install@pve|mcp-reader@pve)(![A-Za-z0-9._-]{1,64})?) \[(?P<time>\d\d/\d\d/\d{4}:\d\d:\d\d:\d\d [+-]\d{4})\] "(?P<method>GET|POST|PUT|DELETE) /api2/(json|extjs)(?P<path>/[^? "]*)[^"]*" ((?P<good>[123]\d\d)|\d{3}) '
    - type: add
      field: body
      value: ''
    - type: add
      field: attributes.action
      value: 'EXPR(attributes.method + " " + join(map(split(trimSuffix(attributes.path, "/"), "/"), # == "" or # in ["access", "acl", "acme", "agent", "aplinfo", "apt", "backup", "backup-info", "capabilities", "ceph", "certificates", "clone", "cloudinit", "cluster", "config", "content", "current", "directory", "disks", "dns", "domains", "download-url", "exec", "exec-status", "feature", "file-read", "firewall", "get-fsinfo", "get-host-name", "get-osinfo", "groups", "ha", "hardware", "hosts", "info", "jobs", "journal", "list", "log", "lvm", "lvmthin", "lxc", "mapping", "metrics", "migrate", "move_disk", "netstat", "network", "network-get-interfaces", "nextid", "nodes", "notifications", "options", "pci", "pending", "permissions", "ping", "pools", "qemu", "query-url-metadata", "reboot", "replication", "report", "reset", "resize", "resources", "resume", "roles", "rollback", "rrd", "rrddata", "scan", "sdn", "sendkey", "services", "shutdown", "smart", "snapshot", "start", "startall", "status", "stop", "stopall", "storage", "subscription", "suspend", "syslog", "tasks", "template", "termproxy", "ticket", "time", "token", "unlink", "updates", "upload", "usb", "users", "version", "vmstate", "vncproxy", "vncshell", "vncwebsocket", "vnets", "vzdump", "zfs", "zones"] ? # : "{}"), "/"))'
    - type: remove
      field: attributes.path
    - type: time_parser
      parse_from: attributes.time
      layout: '%d/%m/%Y:%H:%M:%S %z'
      on_error: send_quiet
    - type: add
      field: attributes.door
      value: api
    - type: add
      field: attributes.result
      value: 'EXPR((attributes.good ?? "") == "" ? "error" : "ok")'
    - type: add
      field: attributes.offset
      value: EXPR(attributes["log.file.record_offset"])
    - type: add
      field: attributes.ident
      value: EXPR(attributes.time + "|" + attributes.account + "|" + string(attributes.offset))
  file_log/task:
    include:
    - "${env:KIT_OTEL_HOST_FILES}/pve/tasks/index"
    - "${env:KIT_OTEL_HOST_FILES}/pve/tasks/index.1"
    start_at: beginning
    fingerprint_size: 64
    include_file_name: true
    include_file_record_offset: true
    storage: file_storage/positions
    max_log_size: 64KiB
    retry_on_failure:
      enabled: true
      initial_interval: 1s
      max_interval: 30s
      max_elapsed_time: 0s
    operators:
    - type: regex_parser
      parse_from: body
      on_error: drop_quiet
      regex: '^UPID:[^:\s]{1,64}:(?P<session>[0-9A-F]{8}):(?P<pstart>[0-9A-F]{8,9}):(?P<started_hex>[0-9A-F]{8}):((?P<kind>auth-realm-sync-test|reloadnetworkall|auth-realm-sync|cephdestroypool|acmedeactivate|cephcreatepool|cephdestroymds|cephdestroymgr|cephdestroymon|cephdestroyosd|cephcreatemds|cephcreatemgr|cephcreatemon|cephcreateosd|lvmthincreate|lvmthinremove|qmdelsnapshot|unknownimgdel|vzdelsnapshot|acmeregister|cephfscreate|pbs-download|acmenewcert|acmerefresh|clusterjoin|move_volume|acmerevoke|acmeupdate|hashutdown|migrateall|qmrollback|qmshutdown|qmsnapshot|qmtemplate|spiceproxy|spiceshell|srvrestart|suspendall|vzrollback|vzshutdown|vzsnapshot|vztemplate|acmerenew|aptupdate|dircreate|dirremove|hamigrate|lvmcreate|lvmremove|pull_file|push_file|qmdestroy|qmrestore|qmsuspend|srvreload|vzdestroy|vzmigrate|vzrestore|vzsuspend|zfscreate|zfsremove|download|qmconfig|qmcreate|qmigrate|qmreboot|qmresize|qmresume|srvstart|startall|vncproxy|vncshell|vzcreate|vzreboot|vzresume|vzumount|wipedisk|hastart|imgcopy|qmclone|qmpause|qmreset|qmstart|srvstop|stopall|vzclone|vzmount|vzstart|backup|hastop|imgdel|qmmove|qmstop|resize|vzdump|vzstop)|[^:\s]{1,64}):[^:\s]*:(?P<account>[A-Za-z0-9._-]{1,64}@[A-Za-z0-9._-]{1,64}(![A-Za-z0-9._-]{1,64})?): (?P<end_hex>[0-9A-F]{8}) ((?P<good>OK|WARNINGS: \d{1,9})\s*$$|.)'
    - type: add
      field: body
      value: ''
    - type: add
      field: attributes.action
      value: 'EXPR((attributes.kind ?? "") == "" ? "other" : attributes.kind)'
    - type: add
      field: attributes.door
      value: task
    - type: add
      field: attributes.result
      value: 'EXPR((attributes.good ?? "") == "" ? "error" : "ok")'
    - type: add
      field: attributes.ident
      value: EXPR("task|" + attributes.session + attributes.pstart + attributes.started_hex)
    - type: add
      field: attributes.offset
      value: 0
service:
  pipelines:
    logs/host:
      receivers:
      - file_log/api
      - file_log/task
      processors:
      - memory_limiter
      - filter/host
      - transform/host
      exporters:
      - failover/host
'@
$script:KbData['collector/config/host.yaml'] = @'
# The host stream, the same on both hosts: one record per action, names only.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
extensions:
  file_storage/host:
    directory: "${env:KIT_OTEL_DATA}/queue-host"
    create_directory: true
    compaction:
      on_start: true
      on_rebound: true
      directory: "${env:KIT_OTEL_DATA}/queue-host"
  bearertokenauth/host:
    filename: "${env:KIT_OTEL_KEYS}/host.token"
processors:
  filter/host:
    error_mode: propagate
    logs:
      log_record:
      - log.attributes["action"] == nil or log.attributes["door"] == nil or log.attributes["ident"] == nil
  transform/host:
    error_mode: propagate
    log_statements:
    - keep_keys(resource.attributes, [])
    - set(resource.attributes["service.name"], "kit-host-activity")
    - "set(resource.attributes[\"kit.host.kind\"], \"${env:KIT_OTEL_HOST_KIND}\")"
    - set(log.attributes["started"], FormatTime(Unix(ParseInt(log.attributes["started_hex"], 16)), "%Y-%m-%dT%H:%M:%S%z")) where log.attributes["started_hex"] != nil
    - set(log.time, Unix(ParseInt(log.attributes["end_hex"], 16))) where log.attributes["end_hex"] != nil
    - set(log.trace_id.string, Substring(SHA256(log.attributes["ident"]), 0, 32))
    - set(log.span_id.string, Substring(SHA256(Concat([log.attributes["ident"], log.attributes["action"], String(log.attributes["offset"])], "|")), 0, 16))
    - set(log.body, log.attributes["action"])
    - set(log.attributes["kit.host.door"], log.attributes["door"]) where log.attributes["door"] != nil and log.attributes["door"] != ""
    - set(log.attributes["kit.host.account"], log.attributes["account"]) where log.attributes["account"] != nil and log.attributes["account"] != ""
    - set(log.attributes["kit.host.run_as"], log.attributes["run_as"]) where log.attributes["run_as"] != nil and log.attributes["run_as"] != ""
    - set(log.attributes["kit.host.action"], log.attributes["action"]) where log.attributes["action"] != nil and log.attributes["action"] != ""
    - set(log.attributes["kit.host.parameters"], log.attributes["parameters"]) where log.attributes["parameters"] != nil and log.attributes["parameters"] != ""
    - set(log.attributes["kit.host.result"], log.attributes["result"]) where log.attributes["result"] != nil and log.attributes["result"] != ""
    - set(log.attributes["kit.host.session"], log.attributes["session"]) where log.attributes["session"] != nil and log.attributes["session"] != ""
    - set(log.attributes["kit.host.started"], log.attributes["started"]) where log.attributes["started"] != nil and log.attributes["started"] != ""
    - keep_matching_keys(log.attributes, "^kit[.]host[.]")
exporters:
  otlp_http/host:
    endpoint: "${env:KIT_OTEL_HOST_ENDPOINT}"
    auth:
      authenticator: bearertokenauth/host
    tls:
      ca_file: "${env:KIT_OTEL_KEYS}/host-ca.crt"
      min_version: '1.2'
      reload_interval: 1m
    timeout: 10s
    retry_on_failure:
      enabled: true
      initial_interval: 1s
      max_interval: 1m
      max_elapsed_time: 0s
    sending_queue:
      enabled: false
  file/refused:
    path: "${env:KIT_OTEL_DATA}/refused/host.json"
    create_directory: true
    flush_interval: 1s
    rotation:
      max_megabytes: 100
      max_backups: 1
connectors:
  failover/host:
    priority_levels:
    - - logs/host-send
    - - logs/host-refused
    retry_interval: 1m
    condition:
      error:
        contains:
        - HTTP Status Code 400
        - HTTP Status Code 401
        - HTTP Status Code 403
        - HTTP Status Code 404
        - HTTP Status Code 405
        - HTTP Status Code 413
        - HTTP Status Code 415
        - HTTP Status Code 500
        - HTTP Status Code 501
    sending_queue:
      enabled: true
      storage: file_storage/host
      sizer: bytes
      queue_size: 314572800
      block_on_overflow: true
      num_consumers: 2
receivers:
  otlp_json_file/replay:
    include:
    - "${env:KIT_OTEL_DATA}/refused/replay-*.json"
    start_at: beginning
    storage: file_storage/positions
service:
  pipelines:
    logs/host-replay:
      receivers:
      - otlp_json_file/replay
      processors:
      - memory_limiter
      exporters:
      - failover/host
    logs/host-send:
      receivers:
      - failover/host
      exporters:
      - otlp_http/host
    logs/host-refused:
      receivers:
      - failover/host
      exporters:
      - file/refused
'@
$script:KbData['collector/config/sender-claude-code.yaml'] = @'
# One sender's pipelines.
# Generated from kit/telemetry/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
processors:
  groupbyattrs/plain: {}
  filter/claude-code-logs:
    error_mode: propagate
    logs:
      log_record:
      - resource.attributes["service.name"] != "claude-code"
  transform/claude-code-logs:
    error_mode: propagate
    log_statements:
    - context: resource
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["service.name", "service.version", "kit.machine.role"])
      - set(attributes["service.name"], "true") where attributes["service.name"] == true
      - set(attributes["service.name"], "false") where attributes["service.name"] == false
      - delete_key(attributes, "service.name") where attributes["service.name"] != nil and (not (attributes["service.name"] == "claude-code" or attributes["service.name"] == "codex_exec" or attributes["service.name"] == "kit-agent-telemetry"))
      - delete_key(attributes, "service.version") where attributes["service.version"] != nil and not (IsString(attributes["service.version"]) and IsMatch(attributes["service.version"], "^(?:[A-Za-z0-9._+-]{1,64})$$"))
      - delete_key(attributes, "kit.machine.role") where attributes["kit.machine.role"] != nil and not (IsString(attributes["kit.machine.role"]) and IsMatch(attributes["kit.machine.role"], "^(?:[a-z0-9-]{1,32})$$"))
      - "set(attributes[\"kit.machine.role\"], \"${env:KIT_OTEL_MACHINE_ROLE:-desk}\")"
    - context: scope
      statements:
      - set(name, "")
      - set(version, "")
      - keep_keys(attributes, [])
    - context: log
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - set(body, "")
      - set(body, attributes["event.name"]) where attributes["event.name"] == "user_prompt" or attributes["event.name"] == "assistant_response" or attributes["event.name"] == "api_request" or attributes["event.name"] == "api_error" or attributes["event.name"] == "api_retries_exhausted" or attributes["event.name"] == "tool_decision" or attributes["event.name"] == "tool_result" or attributes["event.name"] == "mcp_server_connection" or attributes["event.name"] == "hook_execution_complete" or attributes["event.name"] == "compaction" or attributes["event.name"] == "subagent_completed" or attributes["event.name"] == "permission_mode_changed" or attributes["event.name"] == "internal_error"
      - set(body, "") where body == "mcp_server_connection" and not (attributes["status"] == "failed")
      - delete_key(attributes, "kit.agent.session_id")
      - set(attributes["kit.agent.session_id"], attributes["session.id"]) where attributes["session.id"] != nil
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "prompt_length"]) where body == "user_prompt"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "response_length"]) where body == "assistant_response"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "input_tokens", "output_tokens", "cache_read_tokens", "cache_creation_tokens", "cost_usd", "duration_ms", "ttft_ms"]) where body == "api_request"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "status_code", "attempt", "duration_ms"]) where body == "api_error"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "status_code", "total_attempts", "total_retry_duration_ms"]) where body == "api_retries_exhausted"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "tool_name", "decision", "source", "tool_use_id"]) where body == "tool_decision"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "tool_name", "success", "duration_ms", "error_type", "tool_result_size_bytes", "tool_use_id"]) where body == "tool_result"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "status", "transport_type", "duration_ms", "error_code"]) where body == "mcp_server_connection"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "hook_event", "num_hooks", "num_success", "num_blocking", "num_non_blocking_error", "num_cancelled", "total_duration_ms"]) where body == "hook_execution_complete"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "trigger", "success", "duration_ms", "pre_tokens", "post_tokens"]) where body == "compaction"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "agent_type", "is_built_in", "is_async", "total_tokens", "total_tool_uses", "duration_ms"]) where body == "subagent_completed"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "from_mode", "to_mode", "trigger"]) where body == "permission_mode_changed"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "session.id", "event.sequence", "prompt.id", "model", "effort", "speed", "query_source", "error_name", "error_code"]) where body == "internal_error"
      - keep_keys(attributes, []) where body == ""
      - set(attributes["event.sequence"], Int(attributes["event.sequence"])) where IsString(attributes["event.sequence"]) and IsMatch(attributes["event.sequence"], "^[0-9]{1,15}$$")
      - set(attributes["event.sequence"], Int(attributes["event.sequence"])) where IsDouble(attributes["event.sequence"])
      - set(attributes["prompt_length"], Int(attributes["prompt_length"])) where IsString(attributes["prompt_length"]) and IsMatch(attributes["prompt_length"], "^[0-9]{1,15}$$")
      - set(attributes["prompt_length"], Int(attributes["prompt_length"])) where IsDouble(attributes["prompt_length"])
      - set(attributes["response_length"], Int(attributes["response_length"])) where IsString(attributes["response_length"]) and IsMatch(attributes["response_length"], "^[0-9]{1,15}$$")
      - set(attributes["response_length"], Int(attributes["response_length"])) where IsDouble(attributes["response_length"])
      - set(attributes["input_tokens"], Int(attributes["input_tokens"])) where IsString(attributes["input_tokens"]) and IsMatch(attributes["input_tokens"], "^[0-9]{1,15}$$")
      - set(attributes["input_tokens"], Int(attributes["input_tokens"])) where IsDouble(attributes["input_tokens"])
      - set(attributes["output_tokens"], Int(attributes["output_tokens"])) where IsString(attributes["output_tokens"]) and IsMatch(attributes["output_tokens"], "^[0-9]{1,15}$$")
      - set(attributes["output_tokens"], Int(attributes["output_tokens"])) where IsDouble(attributes["output_tokens"])
      - set(attributes["cache_read_tokens"], Int(attributes["cache_read_tokens"])) where IsString(attributes["cache_read_tokens"]) and IsMatch(attributes["cache_read_tokens"], "^[0-9]{1,15}$$")
      - set(attributes["cache_read_tokens"], Int(attributes["cache_read_tokens"])) where IsDouble(attributes["cache_read_tokens"])
      - set(attributes["cache_creation_tokens"], Int(attributes["cache_creation_tokens"])) where IsString(attributes["cache_creation_tokens"]) and IsMatch(attributes["cache_creation_tokens"], "^[0-9]{1,15}$$")
      - set(attributes["cache_creation_tokens"], Int(attributes["cache_creation_tokens"])) where IsDouble(attributes["cache_creation_tokens"])
      - set(attributes["cost_usd"], Double(attributes["cost_usd"])) where IsString(attributes["cost_usd"]) and IsMatch(attributes["cost_usd"], "^[0-9]{1,15}([.][0-9]{1,20})?$$")
      - set(attributes["duration_ms"], Int(attributes["duration_ms"])) where IsString(attributes["duration_ms"]) and IsMatch(attributes["duration_ms"], "^[0-9]{1,15}$$")
      - set(attributes["duration_ms"], Int(attributes["duration_ms"])) where IsDouble(attributes["duration_ms"])
      - set(attributes["ttft_ms"], Int(attributes["ttft_ms"])) where IsString(attributes["ttft_ms"]) and IsMatch(attributes["ttft_ms"], "^[0-9]{1,15}$$")
      - set(attributes["ttft_ms"], Int(attributes["ttft_ms"])) where IsDouble(attributes["ttft_ms"])
      - set(attributes["status_code"], Int(attributes["status_code"])) where IsString(attributes["status_code"]) and IsMatch(attributes["status_code"], "^[0-9]{1,15}$$")
      - set(attributes["status_code"], Int(attributes["status_code"])) where IsDouble(attributes["status_code"])
      - set(attributes["attempt"], Int(attributes["attempt"])) where IsString(attributes["attempt"]) and IsMatch(attributes["attempt"], "^[0-9]{1,15}$$")
      - set(attributes["attempt"], Int(attributes["attempt"])) where IsDouble(attributes["attempt"])
      - set(attributes["total_attempts"], Int(attributes["total_attempts"])) where IsString(attributes["total_attempts"]) and IsMatch(attributes["total_attempts"], "^[0-9]{1,15}$$")
      - set(attributes["total_attempts"], Int(attributes["total_attempts"])) where IsDouble(attributes["total_attempts"])
      - set(attributes["total_retry_duration_ms"], Int(attributes["total_retry_duration_ms"])) where IsString(attributes["total_retry_duration_ms"]) and IsMatch(attributes["total_retry_duration_ms"], "^[0-9]{1,15}$$")
      - set(attributes["total_retry_duration_ms"], Int(attributes["total_retry_duration_ms"])) where IsDouble(attributes["total_retry_duration_ms"])
      - set(attributes["success"], "true") where attributes["success"] == true
      - set(attributes["success"], "false") where attributes["success"] == false
      - set(attributes["tool_result_size_bytes"], Int(attributes["tool_result_size_bytes"])) where IsString(attributes["tool_result_size_bytes"]) and IsMatch(attributes["tool_result_size_bytes"], "^[0-9]{1,15}$$")
      - set(attributes["tool_result_size_bytes"], Int(attributes["tool_result_size_bytes"])) where IsDouble(attributes["tool_result_size_bytes"])
      - set(attributes["num_hooks"], Int(attributes["num_hooks"])) where IsString(attributes["num_hooks"]) and IsMatch(attributes["num_hooks"], "^[0-9]{1,15}$$")
      - set(attributes["num_hooks"], Int(attributes["num_hooks"])) where IsDouble(attributes["num_hooks"])
      - set(attributes["num_success"], Int(attributes["num_success"])) where IsString(attributes["num_success"]) and IsMatch(attributes["num_success"], "^[0-9]{1,15}$$")
      - set(attributes["num_success"], Int(attributes["num_success"])) where IsDouble(attributes["num_success"])
      - set(attributes["num_blocking"], Int(attributes["num_blocking"])) where IsString(attributes["num_blocking"]) and IsMatch(attributes["num_blocking"], "^[0-9]{1,15}$$")
      - set(attributes["num_blocking"], Int(attributes["num_blocking"])) where IsDouble(attributes["num_blocking"])
      - set(attributes["num_non_blocking_error"], Int(attributes["num_non_blocking_error"])) where IsString(attributes["num_non_blocking_error"]) and IsMatch(attributes["num_non_blocking_error"], "^[0-9]{1,15}$$")
      - set(attributes["num_non_blocking_error"], Int(attributes["num_non_blocking_error"])) where IsDouble(attributes["num_non_blocking_error"])
      - set(attributes["num_cancelled"], Int(attributes["num_cancelled"])) where IsString(attributes["num_cancelled"]) and IsMatch(attributes["num_cancelled"], "^[0-9]{1,15}$$")
      - set(attributes["num_cancelled"], Int(attributes["num_cancelled"])) where IsDouble(attributes["num_cancelled"])
      - set(attributes["total_duration_ms"], Int(attributes["total_duration_ms"])) where IsString(attributes["total_duration_ms"]) and IsMatch(attributes["total_duration_ms"], "^[0-9]{1,15}$$")
      - set(attributes["total_duration_ms"], Int(attributes["total_duration_ms"])) where IsDouble(attributes["total_duration_ms"])
      - set(attributes["pre_tokens"], Int(attributes["pre_tokens"])) where IsString(attributes["pre_tokens"]) and IsMatch(attributes["pre_tokens"], "^[0-9]{1,15}$$")
      - set(attributes["pre_tokens"], Int(attributes["pre_tokens"])) where IsDouble(attributes["pre_tokens"])
      - set(attributes["post_tokens"], Int(attributes["post_tokens"])) where IsString(attributes["post_tokens"]) and IsMatch(attributes["post_tokens"], "^[0-9]{1,15}$$")
      - set(attributes["post_tokens"], Int(attributes["post_tokens"])) where IsDouble(attributes["post_tokens"])
      - set(attributes["is_built_in"], "true") where attributes["is_built_in"] == true
      - set(attributes["is_built_in"], "false") where attributes["is_built_in"] == false
      - set(attributes["is_async"], "true") where attributes["is_async"] == true
      - set(attributes["is_async"], "false") where attributes["is_async"] == false
      - set(attributes["total_tokens"], Int(attributes["total_tokens"])) where IsString(attributes["total_tokens"]) and IsMatch(attributes["total_tokens"], "^[0-9]{1,15}$$")
      - set(attributes["total_tokens"], Int(attributes["total_tokens"])) where IsDouble(attributes["total_tokens"])
      - set(attributes["total_tool_uses"], Int(attributes["total_tool_uses"])) where IsString(attributes["total_tool_uses"]) and IsMatch(attributes["total_tool_uses"], "^[0-9]{1,15}$$")
      - set(attributes["total_tool_uses"], Int(attributes["total_tool_uses"])) where IsDouble(attributes["total_tool_uses"])
      - delete_key(attributes, "event.name") where attributes["event.name"] != nil and not (IsString(attributes["event.name"]) and IsMatch(attributes["event.name"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "kit.agent.session_id") where attributes["kit.agent.session_id"] != nil and not (IsString(attributes["kit.agent.session_id"]) and IsMatch(attributes["kit.agent.session_id"], "^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$$"))
      - delete_key(attributes, "session.id") where attributes["session.id"] != nil and not (IsString(attributes["session.id"]) and IsMatch(attributes["session.id"], "^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$$"))
      - delete_key(attributes, "event.sequence") where attributes["event.sequence"] != nil and not (IsInt(attributes["event.sequence"]) and attributes["event.sequence"] >= 0 and attributes["event.sequence"] <= 1000000000000)
      - delete_key(attributes, "prompt.id") where attributes["prompt.id"] != nil and not (IsString(attributes["prompt.id"]) and IsMatch(attributes["prompt.id"], "^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$$"))
      - delete_key(attributes, "model") where attributes["model"] != nil and not (IsString(attributes["model"]) and IsMatch(attributes["model"], "^(?:[A-Za-z0-9_.:-]{1,128}(\\[[0-9a-z]{1,8}\\])?)$$"))
      - delete_key(attributes, "effort") where attributes["effort"] != nil and not (IsString(attributes["effort"]) and IsMatch(attributes["effort"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "speed") where attributes["speed"] != nil and not (IsString(attributes["speed"]) and IsMatch(attributes["speed"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "query_source") where attributes["query_source"] != nil and not (IsString(attributes["query_source"]) and IsMatch(attributes["query_source"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "prompt_length") where attributes["prompt_length"] != nil and not (IsInt(attributes["prompt_length"]) and attributes["prompt_length"] >= 0 and attributes["prompt_length"] <= 1000000000000)
      - delete_key(attributes, "response_length") where attributes["response_length"] != nil and not (IsInt(attributes["response_length"]) and attributes["response_length"] >= 0 and attributes["response_length"] <= 1000000000000)
      - delete_key(attributes, "input_tokens") where attributes["input_tokens"] != nil and not (IsInt(attributes["input_tokens"]) and attributes["input_tokens"] >= 0 and attributes["input_tokens"] <= 1000000000000)
      - delete_key(attributes, "output_tokens") where attributes["output_tokens"] != nil and not (IsInt(attributes["output_tokens"]) and attributes["output_tokens"] >= 0 and attributes["output_tokens"] <= 1000000000000)
      - delete_key(attributes, "cache_read_tokens") where attributes["cache_read_tokens"] != nil and not (IsInt(attributes["cache_read_tokens"]) and attributes["cache_read_tokens"] >= 0 and attributes["cache_read_tokens"] <= 1000000000000)
      - delete_key(attributes, "cache_creation_tokens") where attributes["cache_creation_tokens"] != nil and not (IsInt(attributes["cache_creation_tokens"]) and attributes["cache_creation_tokens"] >= 0 and attributes["cache_creation_tokens"] <= 1000000000000)
      - delete_key(attributes, "cost_usd") where attributes["cost_usd"] != nil and (not ((IsInt(attributes["cost_usd"]) or IsDouble(attributes["cost_usd"])) and attributes["cost_usd"] >= 0 and attributes["cost_usd"] <= 1000000))
      - delete_key(attributes, "duration_ms") where attributes["duration_ms"] != nil and not (IsInt(attributes["duration_ms"]) and attributes["duration_ms"] >= 0 and attributes["duration_ms"] <= 1000000000000)
      - delete_key(attributes, "ttft_ms") where attributes["ttft_ms"] != nil and not (IsInt(attributes["ttft_ms"]) and attributes["ttft_ms"] >= 0 and attributes["ttft_ms"] <= 1000000000000)
      - delete_key(attributes, "status_code") where attributes["status_code"] != nil and not (IsInt(attributes["status_code"]) and attributes["status_code"] >= 0 and attributes["status_code"] <= 999)
      - delete_key(attributes, "attempt") where attributes["attempt"] != nil and not (IsInt(attributes["attempt"]) and attributes["attempt"] >= 0 and attributes["attempt"] <= 1000000000000)
      - delete_key(attributes, "total_attempts") where attributes["total_attempts"] != nil and not (IsInt(attributes["total_attempts"]) and attributes["total_attempts"] >= 0 and attributes["total_attempts"] <= 1000000000000)
      - delete_key(attributes, "total_retry_duration_ms") where attributes["total_retry_duration_ms"] != nil and not (IsInt(attributes["total_retry_duration_ms"]) and attributes["total_retry_duration_ms"] >= 0 and attributes["total_retry_duration_ms"] <= 1000000000000)
      - delete_key(attributes, "tool_name") where attributes["tool_name"] != nil and not (IsString(attributes["tool_name"]) and IsMatch(attributes["tool_name"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "decision") where attributes["decision"] != nil and not (IsString(attributes["decision"]) and IsMatch(attributes["decision"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "source") where attributes["source"] != nil and not (IsString(attributes["source"]) and IsMatch(attributes["source"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "tool_use_id") where attributes["tool_use_id"] != nil and not (IsString(attributes["tool_use_id"]) and IsMatch(attributes["tool_use_id"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "success") where attributes["success"] != nil and (not (attributes["success"] == "true" or attributes["success"] == "false"))
      - delete_key(attributes, "error_type") where attributes["error_type"] != nil and not (IsString(attributes["error_type"]) and IsMatch(attributes["error_type"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "tool_result_size_bytes") where attributes["tool_result_size_bytes"] != nil and not (IsInt(attributes["tool_result_size_bytes"]) and attributes["tool_result_size_bytes"] >= 0 and attributes["tool_result_size_bytes"] <= 1000000000000)
      - delete_key(attributes, "status") where attributes["status"] != nil and not (IsString(attributes["status"]) and IsMatch(attributes["status"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "transport_type") where attributes["transport_type"] != nil and not (IsString(attributes["transport_type"]) and IsMatch(attributes["transport_type"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "error_code") where attributes["error_code"] != nil and not (IsString(attributes["error_code"]) and IsMatch(attributes["error_code"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "hook_event") where attributes["hook_event"] != nil and not (IsString(attributes["hook_event"]) and IsMatch(attributes["hook_event"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "num_hooks") where attributes["num_hooks"] != nil and not (IsInt(attributes["num_hooks"]) and attributes["num_hooks"] >= 0 and attributes["num_hooks"] <= 1000000000000)
      - delete_key(attributes, "num_success") where attributes["num_success"] != nil and not (IsInt(attributes["num_success"]) and attributes["num_success"] >= 0 and attributes["num_success"] <= 1000000000000)
      - delete_key(attributes, "num_blocking") where attributes["num_blocking"] != nil and not (IsInt(attributes["num_blocking"]) and attributes["num_blocking"] >= 0 and attributes["num_blocking"] <= 1000000000000)
      - delete_key(attributes, "num_non_blocking_error") where attributes["num_non_blocking_error"] != nil and not (IsInt(attributes["num_non_blocking_error"]) and attributes["num_non_blocking_error"] >= 0 and attributes["num_non_blocking_error"] <= 1000000000000)
      - delete_key(attributes, "num_cancelled") where attributes["num_cancelled"] != nil and not (IsInt(attributes["num_cancelled"]) and attributes["num_cancelled"] >= 0 and attributes["num_cancelled"] <= 1000000000000)
      - delete_key(attributes, "total_duration_ms") where attributes["total_duration_ms"] != nil and not (IsInt(attributes["total_duration_ms"]) and attributes["total_duration_ms"] >= 0 and attributes["total_duration_ms"] <= 1000000000000)
      - delete_key(attributes, "trigger") where attributes["trigger"] != nil and not (IsString(attributes["trigger"]) and IsMatch(attributes["trigger"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "pre_tokens") where attributes["pre_tokens"] != nil and not (IsInt(attributes["pre_tokens"]) and attributes["pre_tokens"] >= 0 and attributes["pre_tokens"] <= 1000000000000)
      - delete_key(attributes, "post_tokens") where attributes["post_tokens"] != nil and not (IsInt(attributes["post_tokens"]) and attributes["post_tokens"] >= 0 and attributes["post_tokens"] <= 1000000000000)
      - delete_key(attributes, "agent_type") where attributes["agent_type"] != nil and not (IsString(attributes["agent_type"]) and IsMatch(attributes["agent_type"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "is_built_in") where attributes["is_built_in"] != nil and (not (attributes["is_built_in"] == "true" or attributes["is_built_in"] == "false"))
      - delete_key(attributes, "is_async") where attributes["is_async"] != nil and (not (attributes["is_async"] == "true" or attributes["is_async"] == "false"))
      - delete_key(attributes, "total_tokens") where attributes["total_tokens"] != nil and not (IsInt(attributes["total_tokens"]) and attributes["total_tokens"] >= 0 and attributes["total_tokens"] <= 1000000000000)
      - delete_key(attributes, "total_tool_uses") where attributes["total_tool_uses"] != nil and not (IsInt(attributes["total_tool_uses"]) and attributes["total_tool_uses"] >= 0 and attributes["total_tool_uses"] <= 1000000000000)
      - delete_key(attributes, "from_mode") where attributes["from_mode"] != nil and not (IsString(attributes["from_mode"]) and IsMatch(attributes["from_mode"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "to_mode") where attributes["to_mode"] != nil and not (IsString(attributes["to_mode"]) and IsMatch(attributes["to_mode"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "error_name") where attributes["error_name"] != nil and not (IsString(attributes["error_name"]) and IsMatch(attributes["error_name"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - set(time, observed_time) where time_unix_nano == 0
      - set(severity_text, "") where not IsMatch(severity_text, "^[A-Za-z0-9]{0,16}$$")
      - set(event_name, "")
  filter/claude-code-logs-kept:
    error_mode: propagate
    logs:
      log_record:
      - body == ""
  filter/claude-code-metrics:
    error_mode: propagate
    metrics:
      metric:
      - resource.attributes["service.name"] != "claude-code" or not (name == "claude_code.session.count" or name == "claude_code.lines_of_code.count" or name == "claude_code.pull_request.count" or name == "claude_code.commit.count" or name == "claude_code.cost.usage" or name == "claude_code.token.usage" or name == "claude_code.code_edit_tool.decision" or name == "claude_code.active_time.total")
  transform/claude-code-metrics:
    error_mode: propagate
    metric_statements:
    - context: resource
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["service.name", "service.version", "kit.machine.role"])
      - set(attributes["service.name"], "true") where attributes["service.name"] == true
      - set(attributes["service.name"], "false") where attributes["service.name"] == false
      - delete_key(attributes, "service.name") where attributes["service.name"] != nil and (not (attributes["service.name"] == "claude-code" or attributes["service.name"] == "codex_exec" or attributes["service.name"] == "kit-agent-telemetry"))
      - delete_key(attributes, "service.version") where attributes["service.version"] != nil and not (IsString(attributes["service.version"]) and IsMatch(attributes["service.version"], "^(?:[A-Za-z0-9._+-]{1,64})$$"))
      - delete_key(attributes, "kit.machine.role") where attributes["kit.machine.role"] != nil and not (IsString(attributes["kit.machine.role"]) and IsMatch(attributes["kit.machine.role"], "^(?:[a-z0-9-]{1,32})$$"))
      - "set(attributes[\"kit.machine.role\"], \"${env:KIT_OTEL_MACHINE_ROLE:-desk}\")"
    - context: scope
      statements:
      - set(name, "")
      - set(version, "")
      - keep_keys(attributes, [])
    - context: metric
      statements:
      - set(description, "")
      - set(unit, "")
      - clear(metadata)
    - context: datapoint
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["session.id", "model", "start_type"]) where metric.name == "claude_code.session.count"
      - keep_keys(attributes, ["session.id", "model", "type"]) where metric.name == "claude_code.lines_of_code.count"
      - keep_keys(attributes, ["session.id", "model"]) where metric.name == "claude_code.pull_request.count"
      - keep_keys(attributes, ["session.id", "model"]) where metric.name == "claude_code.commit.count"
      - keep_keys(attributes, ["session.id", "model", "query_source", "speed", "effort"]) where metric.name == "claude_code.cost.usage"
      - keep_keys(attributes, ["session.id", "model", "type", "query_source", "speed", "effort"]) where metric.name == "claude_code.token.usage"
      - keep_keys(attributes, ["session.id", "model", "tool_name", "decision", "source"]) where metric.name == "claude_code.code_edit_tool.decision"
      - keep_keys(attributes, ["session.id", "model", "type"]) where metric.name == "claude_code.active_time.total"
      - delete_key(attributes, "session.id") where attributes["session.id"] != nil and not (IsString(attributes["session.id"]) and IsMatch(attributes["session.id"], "^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$$"))
      - delete_key(attributes, "model") where attributes["model"] != nil and not (IsString(attributes["model"]) and IsMatch(attributes["model"], "^(?:[A-Za-z0-9_.:-]{1,128}(\\[[0-9a-z]{1,8}\\])?)$$"))
      - delete_key(attributes, "effort") where attributes["effort"] != nil and not (IsString(attributes["effort"]) and IsMatch(attributes["effort"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "speed") where attributes["speed"] != nil and not (IsString(attributes["speed"]) and IsMatch(attributes["speed"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "query_source") where attributes["query_source"] != nil and not (IsString(attributes["query_source"]) and IsMatch(attributes["query_source"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "tool_name") where attributes["tool_name"] != nil and not (IsString(attributes["tool_name"]) and IsMatch(attributes["tool_name"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "decision") where attributes["decision"] != nil and not (IsString(attributes["decision"]) and IsMatch(attributes["decision"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "source") where attributes["source"] != nil and not (IsString(attributes["source"]) and IsMatch(attributes["source"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "start_type") where attributes["start_type"] != nil and not (IsString(attributes["start_type"]) and IsMatch(attributes["start_type"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "type") where attributes["type"] != nil and not (IsString(attributes["type"]) and IsMatch(attributes["type"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
    - context: exemplar
      statements:
      - keep_keys(filtered_attributes, [])
service:
  pipelines:
    logs/claude-code:
      receivers:
      - otlp
      exporters:
      - otlp_http/desktop
      processors:
      - memory_limiter
      - filter/claude-code-logs
      - transform/claude-code-logs
      - filter/claude-code-logs-kept
      - groupbyattrs/plain
    metrics/claude-code:
      receivers:
      - otlp
      exporters:
      - otlp_http/desktop
      processors:
      - memory_limiter
      - filter/claude-code-metrics
      - transform/claude-code-metrics
      - groupbyattrs/plain
'@
$script:KbData['collector/config/sender-codex_exec.yaml'] = @'
# One sender's pipelines.
# Generated from kit/telemetry/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
processors:
  groupbyattrs/plain: {}
  filter/codex_exec-logs:
    error_mode: propagate
    logs:
      log_record:
      - resource.attributes["service.name"] != "codex_exec"
  transform/codex_exec-logs:
    error_mode: propagate
    log_statements:
    - context: resource
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["service.name", "service.version", "kit.machine.role"])
      - set(attributes["service.name"], "true") where attributes["service.name"] == true
      - set(attributes["service.name"], "false") where attributes["service.name"] == false
      - delete_key(attributes, "service.name") where attributes["service.name"] != nil and (not (attributes["service.name"] == "claude-code" or attributes["service.name"] == "codex_exec" or attributes["service.name"] == "kit-agent-telemetry"))
      - delete_key(attributes, "service.version") where attributes["service.version"] != nil and not (IsString(attributes["service.version"]) and IsMatch(attributes["service.version"], "^(?:[A-Za-z0-9._+-]{1,64})$$"))
      - delete_key(attributes, "kit.machine.role") where attributes["kit.machine.role"] != nil and not (IsString(attributes["kit.machine.role"]) and IsMatch(attributes["kit.machine.role"], "^(?:[a-z0-9-]{1,32})$$"))
      - "set(attributes[\"kit.machine.role\"], \"${env:KIT_OTEL_MACHINE_ROLE:-desk}\")"
    - context: scope
      statements:
      - set(name, "")
      - set(version, "")
      - keep_keys(attributes, [])
    - context: log
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - set(body, "")
      - set(body, attributes["event.name"]) where attributes["event.name"] == "codex.conversation_starts" or attributes["event.name"] == "codex.user_prompt" or attributes["event.name"] == "codex.api_request" or attributes["event.name"] == "codex.websocket_connect" or attributes["event.name"] == "codex.websocket_request" or attributes["event.name"] == "codex.sse_event" or attributes["event.name"] == "codex.tool_decision" or attributes["event.name"] == "codex.tool_result" or attributes["event.name"] == "codex.turn_cost" or attributes["event.name"] == "codex.turn_ttft"
      - set(attributes["success"], "false") where attributes["error.message"] != nil
      - set(body, "") where body == "codex.sse_event" and (not (attributes["input_token_count"] != nil or attributes["success"] == "false" or attributes["success"] == false))
      - delete_key(attributes, "kit.agent.session_id")
      - set(attributes["kit.agent.session_id"], attributes["conversation.id"]) where attributes["conversation.id"] != nil
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "provider_name", "approval_policy"]) where body == "codex.conversation_starts"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "prompt_length"]) where body == "codex.user_prompt"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "http.response.status_code", "attempt", "success", "duration_ms"]) where body == "codex.api_request"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "http.response.status_code", "attempt", "success", "duration_ms"]) where body == "codex.websocket_connect"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "http.response.status_code", "attempt", "success", "duration_ms"]) where body == "codex.websocket_request"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "event.kind", "success", "duration_ms", "input_token_count", "output_token_count", "cached_token_count", "cache_write_token_count", "reasoning_token_count", "tool_token_count"]) where body == "codex.sse_event"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "tool_name", "call_id", "decision", "source"]) where body == "codex.tool_decision"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "tool_name", "call_id", "success", "duration_ms", "output_truncated"]) where body == "codex.tool_result"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "usage.estimated_usd", "turn.interrupted"]) where body == "codex.turn_cost"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "conversation.id", "model", "reasoning_effort", "speed", "duration_ms"]) where body == "codex.turn_ttft"
      - keep_keys(attributes, []) where body == ""
      - set(attributes["prompt_length"], Int(attributes["prompt_length"])) where IsString(attributes["prompt_length"]) and IsMatch(attributes["prompt_length"], "^[0-9]{1,15}$$")
      - set(attributes["prompt_length"], Int(attributes["prompt_length"])) where IsDouble(attributes["prompt_length"])
      - set(attributes["http.response.status_code"], Int(attributes["http.response.status_code"])) where IsString(attributes["http.response.status_code"]) and IsMatch(attributes["http.response.status_code"], "^[0-9]{1,15}$$")
      - set(attributes["http.response.status_code"], Int(attributes["http.response.status_code"])) where IsDouble(attributes["http.response.status_code"])
      - set(attributes["attempt"], Int(attributes["attempt"])) where IsString(attributes["attempt"]) and IsMatch(attributes["attempt"], "^[0-9]{1,15}$$")
      - set(attributes["attempt"], Int(attributes["attempt"])) where IsDouble(attributes["attempt"])
      - set(attributes["success"], "true") where attributes["success"] == true
      - set(attributes["success"], "false") where attributes["success"] == false
      - set(attributes["duration_ms"], Int(attributes["duration_ms"])) where IsString(attributes["duration_ms"]) and IsMatch(attributes["duration_ms"], "^[0-9]{1,15}$$")
      - set(attributes["duration_ms"], Int(attributes["duration_ms"])) where IsDouble(attributes["duration_ms"])
      - set(attributes["input_token_count"], Int(attributes["input_token_count"])) where IsString(attributes["input_token_count"]) and IsMatch(attributes["input_token_count"], "^[0-9]{1,15}$$")
      - set(attributes["input_token_count"], Int(attributes["input_token_count"])) where IsDouble(attributes["input_token_count"])
      - set(attributes["output_token_count"], Int(attributes["output_token_count"])) where IsString(attributes["output_token_count"]) and IsMatch(attributes["output_token_count"], "^[0-9]{1,15}$$")
      - set(attributes["output_token_count"], Int(attributes["output_token_count"])) where IsDouble(attributes["output_token_count"])
      - set(attributes["cached_token_count"], Int(attributes["cached_token_count"])) where IsString(attributes["cached_token_count"]) and IsMatch(attributes["cached_token_count"], "^[0-9]{1,15}$$")
      - set(attributes["cached_token_count"], Int(attributes["cached_token_count"])) where IsDouble(attributes["cached_token_count"])
      - set(attributes["cache_write_token_count"], Int(attributes["cache_write_token_count"])) where IsString(attributes["cache_write_token_count"]) and IsMatch(attributes["cache_write_token_count"], "^[0-9]{1,15}$$")
      - set(attributes["cache_write_token_count"], Int(attributes["cache_write_token_count"])) where IsDouble(attributes["cache_write_token_count"])
      - set(attributes["reasoning_token_count"], Int(attributes["reasoning_token_count"])) where IsString(attributes["reasoning_token_count"]) and IsMatch(attributes["reasoning_token_count"], "^[0-9]{1,15}$$")
      - set(attributes["reasoning_token_count"], Int(attributes["reasoning_token_count"])) where IsDouble(attributes["reasoning_token_count"])
      - set(attributes["tool_token_count"], Int(attributes["tool_token_count"])) where IsString(attributes["tool_token_count"]) and IsMatch(attributes["tool_token_count"], "^[0-9]{1,15}$$")
      - set(attributes["tool_token_count"], Int(attributes["tool_token_count"])) where IsDouble(attributes["tool_token_count"])
      - set(attributes["output_truncated"], "true") where attributes["output_truncated"] == true
      - set(attributes["output_truncated"], "false") where attributes["output_truncated"] == false
      - set(attributes["usage.estimated_usd"], Double(attributes["usage.estimated_usd"])) where IsString(attributes["usage.estimated_usd"]) and IsMatch(attributes["usage.estimated_usd"], "^[0-9]{1,15}([.][0-9]{1,20})?$$")
      - set(attributes["turn.interrupted"], "true") where attributes["turn.interrupted"] == true
      - set(attributes["turn.interrupted"], "false") where attributes["turn.interrupted"] == false
      - delete_key(attributes, "event.name") where attributes["event.name"] != nil and not (IsString(attributes["event.name"]) and IsMatch(attributes["event.name"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "kit.agent.session_id") where attributes["kit.agent.session_id"] != nil and not (IsString(attributes["kit.agent.session_id"]) and IsMatch(attributes["kit.agent.session_id"], "^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$$"))
      - delete_key(attributes, "conversation.id") where attributes["conversation.id"] != nil and not (IsString(attributes["conversation.id"]) and IsMatch(attributes["conversation.id"], "^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$$"))
      - delete_key(attributes, "model") where attributes["model"] != nil and not (IsString(attributes["model"]) and IsMatch(attributes["model"], "^(?:[A-Za-z0-9_.:-]{1,128}(\\[[0-9a-z]{1,8}\\])?)$$"))
      - delete_key(attributes, "reasoning_effort") where attributes["reasoning_effort"] != nil and not (IsString(attributes["reasoning_effort"]) and IsMatch(attributes["reasoning_effort"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "speed") where attributes["speed"] != nil and not (IsString(attributes["speed"]) and IsMatch(attributes["speed"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "provider_name") where attributes["provider_name"] != nil and not (IsString(attributes["provider_name"]) and IsMatch(attributes["provider_name"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "approval_policy") where attributes["approval_policy"] != nil and not (IsString(attributes["approval_policy"]) and IsMatch(attributes["approval_policy"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "prompt_length") where attributes["prompt_length"] != nil and not (IsInt(attributes["prompt_length"]) and attributes["prompt_length"] >= 0 and attributes["prompt_length"] <= 1000000000000)
      - delete_key(attributes, "http.response.status_code") where attributes["http.response.status_code"] != nil and not (IsInt(attributes["http.response.status_code"]) and attributes["http.response.status_code"] >= 0 and attributes["http.response.status_code"] <= 999)
      - delete_key(attributes, "attempt") where attributes["attempt"] != nil and not (IsInt(attributes["attempt"]) and attributes["attempt"] >= 0 and attributes["attempt"] <= 1000000000000)
      - delete_key(attributes, "success") where attributes["success"] != nil and (not (attributes["success"] == "true" or attributes["success"] == "false"))
      - delete_key(attributes, "duration_ms") where attributes["duration_ms"] != nil and not (IsInt(attributes["duration_ms"]) and attributes["duration_ms"] >= 0 and attributes["duration_ms"] <= 1000000000000)
      - delete_key(attributes, "event.kind") where attributes["event.kind"] != nil and not (IsString(attributes["event.kind"]) and IsMatch(attributes["event.kind"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "input_token_count") where attributes["input_token_count"] != nil and not (IsInt(attributes["input_token_count"]) and attributes["input_token_count"] >= 0 and attributes["input_token_count"] <= 1000000000000)
      - delete_key(attributes, "output_token_count") where attributes["output_token_count"] != nil and not (IsInt(attributes["output_token_count"]) and attributes["output_token_count"] >= 0 and attributes["output_token_count"] <= 1000000000000)
      - delete_key(attributes, "cached_token_count") where attributes["cached_token_count"] != nil and not (IsInt(attributes["cached_token_count"]) and attributes["cached_token_count"] >= 0 and attributes["cached_token_count"] <= 1000000000000)
      - delete_key(attributes, "cache_write_token_count") where attributes["cache_write_token_count"] != nil and not (IsInt(attributes["cache_write_token_count"]) and attributes["cache_write_token_count"] >= 0 and attributes["cache_write_token_count"] <= 1000000000000)
      - delete_key(attributes, "reasoning_token_count") where attributes["reasoning_token_count"] != nil and not (IsInt(attributes["reasoning_token_count"]) and attributes["reasoning_token_count"] >= 0 and attributes["reasoning_token_count"] <= 1000000000000)
      - delete_key(attributes, "tool_token_count") where attributes["tool_token_count"] != nil and not (IsInt(attributes["tool_token_count"]) and attributes["tool_token_count"] >= 0 and attributes["tool_token_count"] <= 1000000000000)
      - delete_key(attributes, "tool_name") where attributes["tool_name"] != nil and not (IsString(attributes["tool_name"]) and IsMatch(attributes["tool_name"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "call_id") where attributes["call_id"] != nil and not (IsString(attributes["call_id"]) and IsMatch(attributes["call_id"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "decision") where attributes["decision"] != nil and not (IsString(attributes["decision"]) and IsMatch(attributes["decision"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "source") where attributes["source"] != nil and not (IsString(attributes["source"]) and IsMatch(attributes["source"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "output_truncated") where attributes["output_truncated"] != nil and (not (attributes["output_truncated"] == "true" or attributes["output_truncated"] == "false"))
      - delete_key(attributes, "usage.estimated_usd") where attributes["usage.estimated_usd"] != nil and (not ((IsInt(attributes["usage.estimated_usd"]) or IsDouble(attributes["usage.estimated_usd"])) and attributes["usage.estimated_usd"] >= 0 and attributes["usage.estimated_usd"] <= 1000000))
      - delete_key(attributes, "turn.interrupted") where attributes["turn.interrupted"] != nil and (not (attributes["turn.interrupted"] == "true" or attributes["turn.interrupted"] == "false"))
      - set(time, observed_time) where time_unix_nano == 0
      - set(severity_text, "") where not IsMatch(severity_text, "^[A-Za-z0-9]{0,16}$$")
      - set(event_name, "")
  filter/codex_exec-logs-kept:
    error_mode: propagate
    logs:
      log_record:
      - body == ""
  filter/codex_exec-metrics:
    error_mode: propagate
    metrics:
      metric:
      - resource.attributes["service.name"] != "codex_exec" or not (name == "codex.turn.token_usage" or name == "codex.turn.cost_microusd" or name == "codex.turn.e2e_duration_ms" or name == "codex.turn.ttft.duration_ms" or name == "codex.tool.call" or name == "codex.tool.call.duration_ms" or name == "codex.api_request" or name == "codex.api_request.duration_ms")
  transform/codex_exec-metrics:
    error_mode: propagate
    metric_statements:
    - context: resource
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["service.name", "service.version", "kit.machine.role"])
      - set(attributes["service.name"], "true") where attributes["service.name"] == true
      - set(attributes["service.name"], "false") where attributes["service.name"] == false
      - delete_key(attributes, "service.name") where attributes["service.name"] != nil and (not (attributes["service.name"] == "claude-code" or attributes["service.name"] == "codex_exec" or attributes["service.name"] == "kit-agent-telemetry"))
      - delete_key(attributes, "service.version") where attributes["service.version"] != nil and not (IsString(attributes["service.version"]) and IsMatch(attributes["service.version"], "^(?:[A-Za-z0-9._+-]{1,64})$$"))
      - delete_key(attributes, "kit.machine.role") where attributes["kit.machine.role"] != nil and not (IsString(attributes["kit.machine.role"]) and IsMatch(attributes["kit.machine.role"], "^(?:[a-z0-9-]{1,32})$$"))
      - "set(attributes[\"kit.machine.role\"], \"${env:KIT_OTEL_MACHINE_ROLE:-desk}\")"
    - context: scope
      statements:
      - set(name, "")
      - set(version, "")
      - keep_keys(attributes, [])
    - context: metric
      statements:
      - set(description, "")
      - set(unit, "")
      - clear(metadata)
    - context: datapoint
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["model", "token_type"]) where metric.name == "codex.turn.token_usage"
      - keep_keys(attributes, ["model", "turn.interrupted", "speed", "reasoning_effort"]) where metric.name == "codex.turn.cost_microusd"
      - keep_keys(attributes, ["model"]) where metric.name == "codex.turn.e2e_duration_ms"
      - keep_keys(attributes, ["model"]) where metric.name == "codex.turn.ttft.duration_ms"
      - keep_keys(attributes, ["model", "tool", "success"]) where metric.name == "codex.tool.call"
      - keep_keys(attributes, ["model", "tool", "success"]) where metric.name == "codex.tool.call.duration_ms"
      - keep_keys(attributes, ["model", "status", "success"]) where metric.name == "codex.api_request"
      - keep_keys(attributes, ["model", "status", "success"]) where metric.name == "codex.api_request.duration_ms"
      - set(attributes["success"], "true") where attributes["success"] == true
      - set(attributes["success"], "false") where attributes["success"] == false
      - set(attributes["turn.interrupted"], "true") where attributes["turn.interrupted"] == true
      - set(attributes["turn.interrupted"], "false") where attributes["turn.interrupted"] == false
      - delete_key(attributes, "model") where attributes["model"] != nil and not (IsString(attributes["model"]) and IsMatch(attributes["model"], "^(?:[A-Za-z0-9_.:-]{1,128}(\\[[0-9a-z]{1,8}\\])?)$$"))
      - delete_key(attributes, "reasoning_effort") where attributes["reasoning_effort"] != nil and not (IsString(attributes["reasoning_effort"]) and IsMatch(attributes["reasoning_effort"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "speed") where attributes["speed"] != nil and not (IsString(attributes["speed"]) and IsMatch(attributes["speed"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "success") where attributes["success"] != nil and (not (attributes["success"] == "true" or attributes["success"] == "false"))
      - delete_key(attributes, "turn.interrupted") where attributes["turn.interrupted"] != nil and (not (attributes["turn.interrupted"] == "true" or attributes["turn.interrupted"] == "false"))
      - delete_key(attributes, "token_type") where attributes["token_type"] != nil and not (IsString(attributes["token_type"]) and IsMatch(attributes["token_type"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "tool") where attributes["tool"] != nil and not (IsString(attributes["tool"]) and IsMatch(attributes["tool"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "status") where attributes["status"] != nil and not (IsString(attributes["status"]) and IsMatch(attributes["status"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
    - context: exemplar
      statements:
      - keep_keys(filtered_attributes, [])
service:
  pipelines:
    logs/codex_exec:
      receivers:
      - otlp
      exporters:
      - otlp_http/desktop
      processors:
      - memory_limiter
      - filter/codex_exec-logs
      - transform/codex_exec-logs
      - filter/codex_exec-logs-kept
      - groupbyattrs/plain
    metrics/codex_exec:
      receivers:
      - otlp
      exporters:
      - otlp_http/desktop
      processors:
      - memory_limiter
      - filter/codex_exec-metrics
      - transform/codex_exec-metrics
      - groupbyattrs/plain
'@
$script:KbData['collector/config/sender-kit-agent-telemetry.yaml'] = @'
# One sender's pipelines.
# Generated from kit/telemetry/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
processors:
  groupbyattrs/plain: {}
  filter/kit-agent-telemetry-logs:
    error_mode: propagate
    logs:
      log_record:
      - resource.attributes["service.name"] != "kit-agent-telemetry"
  transform/kit-agent-telemetry-logs:
    error_mode: propagate
    log_statements:
    - context: resource
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["service.name", "service.version", "kit.machine.role"])
      - set(attributes["service.name"], "true") where attributes["service.name"] == true
      - set(attributes["service.name"], "false") where attributes["service.name"] == false
      - delete_key(attributes, "service.name") where attributes["service.name"] != nil and (not (attributes["service.name"] == "claude-code" or attributes["service.name"] == "codex_exec" or attributes["service.name"] == "kit-agent-telemetry"))
      - delete_key(attributes, "service.version") where attributes["service.version"] != nil and not (IsString(attributes["service.version"]) and IsMatch(attributes["service.version"], "^(?:[A-Za-z0-9._+-]{1,64})$$"))
      - delete_key(attributes, "kit.machine.role") where attributes["kit.machine.role"] != nil and not (IsString(attributes["kit.machine.role"]) and IsMatch(attributes["kit.machine.role"], "^(?:[a-z0-9-]{1,32})$$"))
      - "set(attributes[\"kit.machine.role\"], \"${env:KIT_OTEL_MACHINE_ROLE:-desk}\")"
    - context: scope
      statements:
      - set(name, "")
      - set(version, "")
      - keep_keys(attributes, [])
    - context: log
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - set(body, "")
      - set(body, attributes["event.name"]) where attributes["event.name"] == "kit.agent.session"
      - keep_keys(attributes, ["event.name", "kit.agent.session_id", "kit.agent.client", "kit.repo", "kit.issue", "kit.agent.kind"]) where body == "kit.agent.session"
      - keep_keys(attributes, []) where body == ""
      - set(attributes["kit.agent.client"], "true") where attributes["kit.agent.client"] == true
      - set(attributes["kit.agent.client"], "false") where attributes["kit.agent.client"] == false
      - set(attributes["kit.issue"], Int(attributes["kit.issue"])) where IsString(attributes["kit.issue"]) and IsMatch(attributes["kit.issue"], "^[0-9]{1,15}$$")
      - set(attributes["kit.issue"], Int(attributes["kit.issue"])) where IsDouble(attributes["kit.issue"])
      - set(attributes["kit.agent.kind"], "true") where attributes["kit.agent.kind"] == true
      - set(attributes["kit.agent.kind"], "false") where attributes["kit.agent.kind"] == false
      - delete_key(attributes, "event.name") where attributes["event.name"] != nil and not (IsString(attributes["event.name"]) and IsMatch(attributes["event.name"], "^(?:[A-Za-z0-9_.:-]{1,128})$$"))
      - delete_key(attributes, "kit.agent.session_id") where attributes["kit.agent.session_id"] != nil and not (IsString(attributes["kit.agent.session_id"]) and IsMatch(attributes["kit.agent.session_id"], "^(?:[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$$"))
      - delete_key(attributes, "kit.agent.client") where attributes["kit.agent.client"] != nil and (not (attributes["kit.agent.client"] == "claude-code" or attributes["kit.agent.client"] == "codex"))
      - delete_key(attributes, "kit.repo") where attributes["kit.repo"] != nil and not (IsString(attributes["kit.repo"]) and IsMatch(attributes["kit.repo"], "^(?:[A-Za-z0-9_.-]{1,100}/[A-Za-z0-9_.-]{1,100})$$"))
      - delete_key(attributes, "kit.issue") where attributes["kit.issue"] != nil and not (IsInt(attributes["kit.issue"]) and attributes["kit.issue"] >= 1 and attributes["kit.issue"] <= 1000000000)
      - delete_key(attributes, "kit.agent.kind") where attributes["kit.agent.kind"] != nil and (not (attributes["kit.agent.kind"] == "build" or attributes["kit.agent.kind"] == "sweep" or attributes["kit.agent.kind"] == "spec" or attributes["kit.agent.kind"] == "gate" or attributes["kit.agent.kind"] == "pr" or attributes["kit.agent.kind"] == "review" or attributes["kit.agent.kind"] == "check"))
      - set(time, observed_time) where time_unix_nano == 0
      - set(severity_text, "") where not IsMatch(severity_text, "^[A-Za-z0-9]{0,16}$$")
      - set(event_name, "")
  filter/kit-agent-telemetry-logs-kept:
    error_mode: propagate
    logs:
      log_record:
      - body == ""
service:
  pipelines:
    logs/kit-agent-telemetry:
      receivers:
      - otlp
      exporters:
      - otlp_http/desktop
      processors:
      - memory_limiter
      - filter/kit-agent-telemetry-logs
      - transform/kit-agent-telemetry-logs
      - filter/kit-agent-telemetry-logs-kept
      - groupbyattrs/plain
'@
$script:KbData['collector/config/sender-kit-collector-test.yaml'] = @'
# One sender's pipelines.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
processors:
  groupbyattrs/plain: {}
  filter/kit-collector-test-logs:
    error_mode: propagate
    logs:
      log_record:
      - resource.attributes["service.name"] != "kit-collector-test"
  transform/kit-collector-test-logs:
    error_mode: propagate
    log_statements:
    - context: resource
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["service.name", "service.version", "service.instance.id"])
      - delete_key(attributes, "service.name") where attributes["service.name"] != nil and not (attributes["service.name"] == "kit-collector-test")
      - delete_key(attributes, "service.version") where attributes["service.version"] != nil and not (IsString(attributes["service.version"]) and IsMatch(attributes["service.version"], "^([A-Za-z0-9._+-]{1,64})$$"))
      - delete_key(attributes, "service.instance.id") where attributes["service.instance.id"] != nil and not (IsString(attributes["service.instance.id"]) and IsMatch(attributes["service.instance.id"], "^([0-9a-fA-F-]{1,64})$$"))
    - context: scope
      statements:
      - set(name, "")
      - set(version, "")
      - keep_keys(attributes, [])
    - context: log
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["kit.test.run", "kit.test.kind", "kit.test.count"])
      - delete_key(attributes, "kit.test.run") where attributes["kit.test.run"] != nil and not (IsString(attributes["kit.test.run"]) and IsMatch(attributes["kit.test.run"], "^([a-z0-9-]{1,64})$$"))
      - delete_key(attributes, "kit.test.kind") where attributes["kit.test.kind"] != nil and not (attributes["kit.test.kind"] == "install" or attributes["kit.test.kind"] == "update" or attributes["kit.test.kind"] == "status")
      - delete_key(attributes, "kit.test.count") where attributes["kit.test.count"] != nil and not (IsInt(attributes["kit.test.count"]) and attributes["kit.test.count"] >= 0 and attributes["kit.test.count"] <= 1000)
      - set(body, "kit.unlisted") where not IsString(body)
      - set(body, "kit.unlisted") where not (body == "collector.test")
      - set(severity_text, "") where not IsMatch(severity_text, "^[A-Za-z0-9]{0,16}$$")
      - set(event_name, "")
  filter/kit-collector-test-traces:
    error_mode: propagate
    traces:
      span:
      - resource.attributes["service.name"] != "kit-collector-test"
  transform/kit-collector-test-traces:
    error_mode: propagate
    trace_statements:
    - context: resource
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["service.name", "service.version", "service.instance.id"])
      - delete_key(attributes, "service.name") where attributes["service.name"] != nil and not (attributes["service.name"] == "kit-collector-test")
      - delete_key(attributes, "service.version") where attributes["service.version"] != nil and not (IsString(attributes["service.version"]) and IsMatch(attributes["service.version"], "^([A-Za-z0-9._+-]{1,64})$$"))
      - delete_key(attributes, "service.instance.id") where attributes["service.instance.id"] != nil and not (IsString(attributes["service.instance.id"]) and IsMatch(attributes["service.instance.id"], "^([0-9a-fA-F-]{1,64})$$"))
    - context: scope
      statements:
      - set(name, "")
      - set(version, "")
      - keep_keys(attributes, [])
    - context: span
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["kit.test.run", "kit.test.kind", "kit.test.count"])
      - delete_key(attributes, "kit.test.run") where attributes["kit.test.run"] != nil and not (IsString(attributes["kit.test.run"]) and IsMatch(attributes["kit.test.run"], "^([a-z0-9-]{1,64})$$"))
      - delete_key(attributes, "kit.test.kind") where attributes["kit.test.kind"] != nil and not (attributes["kit.test.kind"] == "install" or attributes["kit.test.kind"] == "update" or attributes["kit.test.kind"] == "status")
      - delete_key(attributes, "kit.test.count") where attributes["kit.test.count"] != nil and not (IsInt(attributes["kit.test.count"]) and attributes["kit.test.count"] >= 0 and attributes["kit.test.count"] <= 1000)
      - set(name, "kit.unlisted") where not (name == "collector.test")
      - set(status.message, "")
      - set(trace_state, "")
      - set(links, nil)
    - context: spanevent
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["kit.test.run", "kit.test.kind", "kit.test.count"])
      - delete_key(attributes, "kit.test.run") where attributes["kit.test.run"] != nil and not (IsString(attributes["kit.test.run"]) and IsMatch(attributes["kit.test.run"], "^([a-z0-9-]{1,64})$$"))
      - delete_key(attributes, "kit.test.kind") where attributes["kit.test.kind"] != nil and not (attributes["kit.test.kind"] == "install" or attributes["kit.test.kind"] == "update" or attributes["kit.test.kind"] == "status")
      - delete_key(attributes, "kit.test.count") where attributes["kit.test.count"] != nil and not (IsInt(attributes["kit.test.count"]) and attributes["kit.test.count"] >= 0 and attributes["kit.test.count"] <= 1000)
      - set(name, "kit.unlisted")
  filter/kit-collector-test-metrics:
    error_mode: propagate
    metrics:
      metric:
      - resource.attributes["service.name"] != "kit-collector-test" or not (name == "kit.collector.test")
  transform/kit-collector-test-metrics:
    error_mode: propagate
    metric_statements:
    - context: resource
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["service.name", "service.version", "service.instance.id"])
      - delete_key(attributes, "service.name") where attributes["service.name"] != nil and not (attributes["service.name"] == "kit-collector-test")
      - delete_key(attributes, "service.version") where attributes["service.version"] != nil and not (IsString(attributes["service.version"]) and IsMatch(attributes["service.version"], "^([A-Za-z0-9._+-]{1,64})$$"))
      - delete_key(attributes, "service.instance.id") where attributes["service.instance.id"] != nil and not (IsString(attributes["service.instance.id"]) and IsMatch(attributes["service.instance.id"], "^([0-9a-fA-F-]{1,64})$$"))
    - context: scope
      statements:
      - set(name, "")
      - set(version, "")
      - keep_keys(attributes, [])
    - context: metric
      statements:
      - set(description, "")
      - set(unit, "")
      - clear(metadata)
    - context: datapoint
      statements:
      - merge_maps(cache, attributes, "upsert")
      - set(attributes, cache)
      - keep_keys(attributes, ["kit.test.run", "kit.test.kind", "kit.test.count"])
      - delete_key(attributes, "kit.test.run") where attributes["kit.test.run"] != nil and not (IsString(attributes["kit.test.run"]) and IsMatch(attributes["kit.test.run"], "^([a-z0-9-]{1,64})$$"))
      - delete_key(attributes, "kit.test.kind") where attributes["kit.test.kind"] != nil and not (attributes["kit.test.kind"] == "install" or attributes["kit.test.kind"] == "update" or attributes["kit.test.kind"] == "status")
      - delete_key(attributes, "kit.test.count") where attributes["kit.test.count"] != nil and not (IsInt(attributes["kit.test.count"]) and attributes["kit.test.count"] >= 0 and attributes["kit.test.count"] <= 1000)
    - context: exemplar
      statements:
      - keep_keys(filtered_attributes, [])
service:
  pipelines:
    logs/kit-collector-test:
      receivers:
      - otlp
      processors:
      - memory_limiter
      - filter/kit-collector-test-logs
      - transform/kit-collector-test-logs
      - groupbyattrs/plain
      exporters:
      - otlp_http/desktop
    traces/kit-collector-test:
      receivers:
      - otlp
      processors:
      - memory_limiter
      - filter/kit-collector-test-traces
      - transform/kit-collector-test-traces
      - groupbyattrs/plain
      exporters:
      - otlp_http/desktop
    metrics/kit-collector-test:
      receivers:
      - otlp
      processors:
      - memory_limiter
      - filter/kit-collector-test-metrics
      - transform/kit-collector-test-metrics
      - groupbyattrs/plain
      exporters:
      - otlp_http/desktop
'@
$script:KbData['collector/config/with-both.yaml'] = @'
# Which extensions start.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
service:
  extensions:
  - file_storage/positions
  - file_storage/host
  - bearertokenauth/host
  - file_storage/desktop
  - bearertokenauth/desktop
  - bearertokenauth/intake
'@
$script:KbData['collector/config/with-desktop.yaml'] = @'
# Which extensions start.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
service:
  extensions:
  - file_storage/positions
  - file_storage/desktop
  - bearertokenauth/desktop
  - bearertokenauth/intake
'@
$script:KbData['collector/config/with-host.yaml'] = @'
# Which extensions start.
# Generated from kit/collector/allowlist.yaml by `uv run kit docs`; don't edit it by hand.
service:
  extensions:
  - file_storage/positions
  - file_storage/host
  - bearertokenauth/host
'@
$script:KbData['collector/install-linux.sh'] = @'
#!/bin/sh
# The collector on a Proxmox host (any Linux with systemd): status, install or remove. The bootstrap runs it as root
# over its own SSH connection; docs/features/collector.md has the whole picture.
#
#   install-linux.sh status            what is set up, as key=value lines (nothing when it isn't)
#   install-linux.sh install <folder>  from a folder that holds: settings, host.token, host-ca.crt, config/*.yaml,
#                                      kit-otelcol.service
#   install-linux.sh remove
#
# settings holds key=value lines: version url sha256 config configs gates kind files endpoint mark port
# An install that doesn't come up is put back to the one before. No token is printed or put on a command line.
set -eu
umask 077

name=kit-otelcol
opt=/opt/kit/otelcol
etc=/etc/kit/otelcol
lib=/var/lib/$name
unit=/etc/systemd/system/$name.service

die() { echo "$*" >&2; exit 1; }

# get <file> <key>: the value, or nothing
get() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

metrics() { curl -s --max-time 5 "http://127.0.0.1:$1/metrics" 2>/dev/null || true; }

# sum <port> <metric> <exporter>: a counter over its lines, 0 without one
sum() {
  metrics "$1" | awk -v m="$2" -v e="exporter=\"$3\"" \
    'index($0, m) == 1 && index($0, e) { n += $NF } END { printf "%d\n", n }'
}

status() {
  [ -f "$etc/installed" ] || return 0
  cat "$etc/installed"
  echo "service=$(systemctl is-active "$name" 2>/dev/null || true)"
  port=$(get "$etc/installed" port)
  echo "sent=$(sum "$port" otelcol_exporter_sent_log_records otlp_http/host)"
  # what waits in the file, also from before a restart: one line is one batch
  echo "refused=$(cat "$lib"/refused/host*.json 2>/dev/null | wc -l)"
  echo "queue=$(sum "$port" otelcol_exporter_queue_size failover/host)"
}

# Up: three answers in a row, so one that starts and then stops doesn't count.
wait_up() {
  ok=0
  i=0
  while [ "$i" -lt 60 ]; do
    case "$(metrics "$1")" in
      *otelcol_process_uptime*) ok=$((ok + 1)); [ "$ok" -ge 3 ] && return 0 ;;
      *) ok=0 ;;
    esac
    i=$((i + 1))
    sleep 1
  done
  return 1
}

# The last error it logged, with the lines after it, which have the reason; without one, systemd's last line.
last_error() {
  journalctl -u "$name" -n 60 --no-pager -o cat 2>/dev/null |
    awk 'NF { l = $0 } /^Error:|\terror\t/ { t = $0; next } t != "" && NF && !/^kit-otelcol\.service: |^(Started|Stopped|Starting|Stopping) / { t = t " " $0 } END { print substr(t != "" ? t : l, 1, 400) }'
}

# What the cluster refused is sent again: the collector reads refused/replay-*.json once.
replay() {
  [ -d "$lib/refused" ] || return 0
  find "$lib/refused" -maxdepth 1 -type f -name 'replay-*.json' -mtime +7 -delete
  n=0
  for f in "$lib"/refused/host*.json; do
    [ -s "$f" ] || continue
    n=$((n + 1))
    to=$lib/refused/replay-$(date -u +%Y%m%d%H%M%S)-$n.json
    mv "$f" "$to"
    touch "$to"   # its week to be read starts now
  done
}

# send_record <folder> <endpoint>: one record of the kit's own, straight to the cluster, with the folder's token and
# certificate. Sets id and code (the HTTP status it answered).
send_record() {
  id=$(cat /proc/sys/kernel/random/uuid)
  printf 'Authorization: Bearer %s\n' "$(cat "$1/host.token")" > "$1/header"
  printf '%s' '{"resourceLogs":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"kit-collector-test"}}]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"'"$(date +%s)"'000000000","body":{"stringValue":"collector.test"},"attributes":[{"key":"kit.test.run","value":{"stringValue":"'"$id"'"}},{"key":"kit.test.kind","value":{"stringValue":"install"}}]}]}]}]}' > "$1/record"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 --cacert "$1/host-ca.crt" -H "@$1/header" \
    -H 'Content-Type: application/json' --data-binary "@$1/record" "$2/v1/logs" || true)
}

# The cluster's collector has a new token a minute or two after its Secret, and answers 401 until then. This runs before
# anything here changes, so the collector that runs keeps the token that works. Any other answer is for test_record.
wait_token() {
  i=0
  while send_record "$1" "$2"; [ "$code" = 401 ]; do
    [ "$i" -lt 24 ] || die "the cluster refuses this host's token, also after four minutes ($2 answered 401). Nothing was changed"
    [ "$i" -gt 0 ] || echo "the cluster doesn't know the token yet; asking again for up to four minutes"
    i=$((i + 1))
    sleep 10
  done
}

# The certificate, the token and the address all work from here.
test_record() {
  send_record "$1" "$2"
  [ "$code" = 200 ] || die "the collector runs, but the cluster didn't take its test record from this host ($2 answered $code)"
  echo "the cluster took the test record $id"
}

# The new files in place of the old ones, and the service up with them. Any failure in here is undone by install_it.
put_new() {
  systemctl stop "$name" 2>/dev/null || true
  replay
  chown root:"$name" "$etc/keys"
  chmod 0750 "$etc/keys"
  for f in host.token host-ca.crt; do install -o root -g "$name" -m 0640 "$d/$f" "$etc/keys/$f"; done
  args="--feature-gates=$(get "$s" gates)"
  for f in $(get "$s" configs); do
    [ -f "$etc/config/$config/$f" ] || die "the config file $f wasn't sent"
    args="$args --config=$etc/config/$config/$f"
  done
  {
    echo "KIT_OTELCOL_ARGS=$args"
    echo "KIT_OTEL_DATA=$lib"
    echo "KIT_OTEL_KEYS=$etc/keys"
    echo "KIT_OTEL_METRICS_PORT=$port"
    echo "KIT_OTEL_HOST_KIND=$(get "$s" kind)"
    echo "KIT_OTEL_HOST_ENDPOINT=$endpoint"
    echo "KIT_OTEL_HOST_FILES=$(get "$s" files)"
    echo "GOMEMLIMIT=200MiB"
  } > "$etc/service.env"
  install -o root -g root -m 0644 "$d/kit-otelcol.service" "$unit"
  ln -sfn "$opt/$version" "$opt/current"
  systemctl daemon-reload
  systemctl enable --quiet "$name"
  systemctl start "$name"
  wait_up "$port" || die "it didn't answer on 127.0.0.1:$port within a minute"
}

install_it() {
  d=$1
  s=$d/settings
  version=$(get "$s" version)
  config=$(get "$s" config)
  port=$(get "$s" port)
  endpoint=$(get "$s" endpoint)
  echo "$version" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' || die "no version in the settings"
  echo "$config" | grep -Eq '^[0-9a-f]{12}$' || die "no config in the settings"
  echo "$port" | grep -Eq '^[0-9]{2,5}$' || die "no port in the settings"
  [ -s "$d/host.token" ] && [ -s "$d/host-ca.crt" ] || die "no token or certificate was sent"
  command -v curl >/dev/null || die "curl isn't on this host"
  [ "$(uname -m)" = x86_64 ] || die "the collector's download is for x86_64, and this host is $(uname -m)"
  wait_token "$d" "$endpoint"

  mkdir -p "$opt" "$etc/config" "$etc/keys"
  chmod 0755 /opt/kit "$opt" /etc/kit "$etc" "$etc/config"
  if [ ! -x "$opt/$version/otelcol-contrib" ]; then
    rm -rf "${opt:?}/$version" "$opt/new"
    mkdir "$opt/new"
    curl -fsSL --proto '=https' --max-time 900 -o "$opt/new/otelcol.tar.gz" "$(get "$s" url)" || die "the collector's download failed"
    echo "$(get "$s" sha256)  $opt/new/otelcol.tar.gz" | sha256sum -c --quiet >/dev/null 2>&1 || { rm -rf "$opt/new"; die "the collector's download doesn't match its SHA-256; nothing was installed"; }
    tar -xzf "$opt/new/otelcol.tar.gz" -C "$opt/new" --no-same-owner otelcol-contrib
    rm "$opt/new/otelcol.tar.gz"
    chmod 0755 "$opt/new" "$opt/new/otelcol-contrib"
    mv "$opt/new" "$opt/$version"
  fi
  getent passwd "$name" >/dev/null || useradd --system --user-group --no-create-home --home-dir "$lib" --shell /usr/sbin/nologin "$name"
  mkdir -p "$etc/config/$config"
  cp "$d"/config/*.yaml "$etc/config/$config/"
  chmod 0755 "$etc/config/$config"
  chmod 0644 "$etc/config/$config"/*.yaml

  # The one before, kept until the new one is up.
  old=$d/old
  mkdir "$old"
  for f in "$unit" "$etc/service.env" "$etc/keys/host.token" "$etc/keys/host-ca.crt"; do [ -f "$f" ] && cp -p "$f" "$old/"; done
  was=$(readlink "$opt/current" 2>/dev/null || true)

  # In its own shell, and not in an if, so that set -e stops it at the first failure.
  set +e
  ( set -e; put_new ) 2> "$d/why"
  rc=$?
  set -e
  if [ "$rc" != 0 ]; then
    why="$(tr '\n' ' ' < "$d/why" | cut -c1-300) $(last_error)"
    systemctl stop "$name" 2>/dev/null || true
    if [ -n "$was" ] && [ -f "$old/service.env" ]; then
      cp -p "$old/kit-otelcol.service" "$unit"
      cp -p "$old/service.env" "$etc/service.env"
      cp -p "$old/host.token" "$old/host-ca.crt" "$etc/keys/"
      ln -sfn "$was" "$opt/current"
      systemctl daemon-reload
      systemctl start "$name" || true
      wait_up "$(get "$old/service.env" KIT_OTEL_METRICS_PORT)" || die "the collector did not start with its new version or settings ($why), and the one before does not run either"
      die "the collector did not start with its new version or settings, so the one before runs again: $why"
    fi
    die "the collector did not start: $why"
  fi

  record() {
    for k in version config endpoint mark port; do echo "$k=$(get "$s" "$k")"; done
    echo "tested=$1"
  }
  record no > "$etc/installed"
  for x in "$opt"/*; do case "$x" in "$opt/$version" | "$opt/current") ;; *) rm -rf "$x" ;; esac; done
  for x in "$etc"/config/*; do [ "$x" = "$etc/config/$config" ] || rm -rf "$x"; done
  test_record "$d" "$endpoint"
  record yes > "$etc/installed"
  echo "the collector $version is running"
}

remove_it() {
  systemctl disable --now "$name" 2>/dev/null || true
  rm -f "$unit"
  systemctl daemon-reload
  rm -rf "$opt" "$etc" "$lib"
  rmdir /opt/kit /etc/kit 2>/dev/null || true
  if getent passwd "$name" >/dev/null; then userdel "$name"; fi
  echo "the collector, its account and its files are off this host (the host's own logs stay)"
}

[ "$(id -u)" = 0 ] || die "run this as root"
case "${1:-}" in
  status) status ;;
  install) [ -d "${2:-}" ] || die "install needs the folder with the files"; install_it "$2" ;;
  remove) remove_it ;;
  *) die "use: install-linux.sh status | install <folder> | remove" ;;
esac
'@
$script:KbData['collector/kit-otelcol.service'] = @'
# The collector on a Proxmox host. install-linux.sh puts it in place; its settings are in /etc/kit/otelcol/service.env.
[Unit]
Description=PCB Kit telemetry collector
Documentation=https://github.com/JeffBasso/continuo
Wants=network-online.target
After=network-online.target

[Service]
User=kit-otelcol
Group=kit-otelcol
# The group that owns the API access log. Everything else it can read is hidden below.
SupplementaryGroups=www-data
EnvironmentFile=/etc/kit/otelcol/service.env
ExecStart=/opt/kit/otelcol/current/otelcol-contrib $KIT_OTELCOL_ARGS
Restart=always
RestartSec=5
StateDirectory=kit-otelcol
StateDirectoryMode=0700
UMask=0077
MemoryMax=256M
TasksMax=128

# It sees the two logs it reads, its own folders and the system's programs, all read-only but its data.
ProtectSystem=strict
ProtectHome=yes
InaccessiblePaths=-/etc/pve -/var/lib/pve-cluster -/var/lib/vz -/etc/ssh
TemporaryFileSystem=/var/log:ro
BindReadOnlyPaths=-/var/log/pveproxy -/var/log/pve/tasks
PrivateTmp=yes
PrivateDevices=yes
ProtectProc=invisible
ProtectClock=yes
ProtectHostname=yes
ProtectControlGroups=yes
ProtectKernelLogs=yes
ProtectKernelModules=yes
ProtectKernelTunables=yes
NoNewPrivileges=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
# One of its libraries tries a call outside that list as it starts: it is told no, not stopped.
SystemCallErrorNumber=EPERM

[Install]
WantedBy=multi-user.target
'@
$script:KbData['collector/pins.json'] = @'
{
  "version": "0.167.0",
  "feature_gates": "stanza.synchronousLogEmitter",
  "windows": {
    "url": "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v0.167.0/otelcol-contrib_0.167.0_windows_amd64.tar.gz",
    "sha256": "ef35fd842f49c3627c3b252a4ff59842114753160fd97fdac877b3dc218dd51a"
  },
  "linux": {
    "url": "https://github.com/open-telemetry/opentelemetry-collector-releases/releases/download/v0.167.0/otelcol-contrib_0.167.0_linux_amd64.tar.gz",
    "sha256": "d18d46290e760f6bdd3bed1a5d867e3431609532f429976d70082f37418872b8"
  },
  "winsw": {
    "version": "2.15.0",
    "url": "https://github.com/winsw/winsw/releases/download/v2.15.0/WinSW-x64.exe",
    "sha256": "224bc2a25e9a7897cd465fa77e1e042d8fe317e48ab45c6f8ae1f15452f8f99a"
  }
}
'@
$script:KbData['defaults.psd1'] = @'
# Sizes and names for the bootstrap's cluster VM.
# The script's -Name, -Cpu, -MemoryGiB, -DiskGiB, -LonghornDiskGiB and -ProxmoxIp override these. Constants only.
@{
    Name           = 'kit-k3s'
    Cpu            = 4
    MemoryGiB      = 24               # Proxmox; Hyper-V uses HyperVMemoryGiB unless -MemoryGiB is given
    HyperVMemoryGiB = 12              # a desktop PC: the VM plus 4 GiB for Windows must be free
    DiskGiB        = 100
    # Longhorn's own disk, outside the VM so a rebuild keeps it: the sizing is docs/features/longhorn.md.
    # Never shrunk; a larger value grows it.
    LonghornDiskGiB = 200
    WaitMinutes    = 15

    # Hyper-V: the VM's static address on kit-nat, clear of .10 and .20, which other kit VMs may use.
    Switch         = 'kit-nat'
    Address        = '10.47.0.30'
    ThrowawayAddress = '10.47.0.31'   # -Throwaway's VM, kit-test-<Name>, next to the kept one
    PrefixLength   = 24
    Gateway        = '10.47.0.1'
    NatPrefix      = '10.47.0.0/24'
    Dns            = @('1.1.1.1', '9.9.9.9')

    # Proxmox: storage in order of preference, the bridge, an optional VLAN tag on net0 (empty is untagged),
    # the VMID range, and an optional static address as <ip>/<prefix>,gw=<gateway> (empty means DHCP, read
    # through the guest agent).
    ProxmoxStorage = @('local-zfs', 'local-lvm')
    # The Longhorn disk's storage, in order of preference: a data pool, never local-zfs or rpool (the boot pool).
    ProxmoxDataStorage = @('data')
    ProxmoxBridge  = 'vmbr0'
    ProxmoxVlan    = ''
    VmidMin        = 9900
    VmidMax        = 9999
    ProxmoxIp      = ''

    # Claude Desktop: seconds of countdown before the bootstrap restarts it to load k8s-<target> (n cancels);
    # 0 restarts at once.
    DesktopRestartSeconds = 30

    # Flux: the public base a paste without -Temperament watches (its main branch).
    ContinuoUrl    = 'https://github.com/JeffBasso/continuo.git'
}
'@
$script:KbData['desk/kit-desk-update.ps1'] = @'
# The administrator's part of the desktop icon "Kit updates waiting" (docs/features/desk-updates.md). The bootstrap puts
# it in %ProgramFiles%\kit\desk, where only administrators write; the icon starts it through one Windows prompt.
#   kit-desk-update.ps1 -Names collector,helper
# It takes names of updates it knows and nothing else: no path, no command. Each update's files come from the newest
# published bootstrap release, checked against its SHA256SUMS, and never from a folder the person's account can write.
# It never goes back to an older release. What happened goes in result.json next to it.
param([string]$Names)
# Only Windows' own modules, and before any cmdlet: the first one called would be looked up in the person's own module
# folder, where any of their programs can put one.
if ($MyInvocation.InvocationName -ne '.') { $env:PSModulePath = [Environment]::SystemDirectory + '\WindowsPowerShell\v1.0\Modules' }
$ErrorActionPreference = 'Stop'

$script:DeskKnown = @('collector', 'helper')
$script:DeskRepo = 'JeffBasso/continuo'
$script:DeskDir = $PSScriptRoot

# ---- Seams the tests stand in for.
function Test-DeskAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
function Get-DeskWeb([string]$Url, [string]$OutFile) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    if ($OutFile) { Invoke-WebRequest -UseBasicParsing -TimeoutSec 300 -Uri $Url -OutFile $OutFile -UserAgent 'kit-desk-update'; return }
    return [string](Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -Uri $Url -UserAgent 'kit-desk-update').Content
}
# Runs the release's own steps for one update. @{ Exit; Out }
function Invoke-DeskBootstrap([string]$Script, [string]$Name) {
    $exe = [Environment]::SystemDirectory + '\WindowsPowerShell\v1.0\powershell.exe'
    $ErrorActionPreference = 'Continue'
    $out = & $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $Script -Target hyperv -DeskUpdate $Name 2>&1 | Out-String
    return @{ Exit = $LASTEXITCODE; Out = $out }
}

# ----
function Get-DeskSha256([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($Path)
    try { return (-join ($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') })) } finally { $fs.Dispose(); $sha.Dispose() }
}
function Get-DeskNewest {
    $n = 0
    foreach ($r in @(ConvertFrom-Json (Get-DeskWeb "https://api.github.com/repos/$($script:DeskRepo)/releases?per_page=30") | ForEach-Object { $_ })) {
        if (-not $r.draft -and -not $r.prerelease -and [string]$r.tag_name -match '^bootstrap-v(\d{1,9})$') { $n = [Math]::Max($n, [int]$Matches[1]) }
    }
    if (-not $n) { throw 'no published bootstrap release was found' }
    return $n
}
function Get-DeskInstalled {
    $f = Join-Path $script:DeskDir 'installed.json'
    if (-not (Test-Path -LiteralPath $f)) { return 0 }
    return [int](ConvertFrom-Json ([IO.File]::ReadAllText($f))).Release
}
function Write-DeskJson([string]$Name, $Value) {
    $f = Join-Path $script:DeskDir $Name
    [IO.File]::WriteAllText("$f.new", (ConvertTo-Json $Value -Depth 5), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath "$f.new" -Destination $f -Force
}
# The release's script in a new folder here, checked. Returns its path.
function Save-DeskRelease([int]$Release) {
    $d = Join-Path $script:DeskDir 'run'
    if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    $url = "https://github.com/$($script:DeskRepo)/releases/download/bootstrap-v$Release"
    $sums = Join-Path $d 'SHA256SUMS'
    $ps1 = Join-Path $d 'kit-bootstrap.ps1'
    Get-DeskWeb "$url/SHA256SUMS" $sums
    Get-DeskWeb "$url/kit-bootstrap.ps1" $ps1
    $m = [regex]::Match([IO.File]::ReadAllText($sums), '(?m)^([0-9a-f]{64})  kit-bootstrap\.ps1\r?$')
    if (-not $m.Success -or (Get-DeskSha256 $ps1) -ne $m.Groups[1].Value) {
        Remove-Item -LiteralPath $d -Recurse -Force
        throw "bootstrap-v$Release doesn't match its SHA256SUMS; nothing was changed"
    }
    return $ps1
}

# Returns the exit code: 0 all done, 1 at least one failed, 2 refused.
function Invoke-DeskUpdate([string]$Names) {
    $list = @($Names -split ',')
    foreach ($n in $list) { if ($n -cnotin $script:DeskKnown) { Write-Host "'$n' is not an update this helper knows; nothing was changed"; return 2 } }
    if (-not (Test-DeskAdmin)) { Write-Host 'this needs an administrator; nothing was changed'; return 2 }
    $lock = New-Object Threading.Mutex($false, 'Global\kit-desk-update')
    $mine = $false
    try { $mine = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $mine = $true }
    if (-not $mine) { Write-Host 'another update is running'; $lock.Dispose(); return 2 }
    $res = @{ Started = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'); Release = 0; Updates = @() }
    $failed = $false
    try {
        try {
            $new = Get-DeskNewest
            $have = Get-DeskInstalled
            $res.Release = $new
            if ($new -lt $have) { throw "the newest release is bootstrap-v$new, older than bootstrap-v$have, which was used here before; nothing was changed" }
            $ps1 = Save-DeskRelease $new
            Write-DeskJson 'installed.json' @{ Release = $new }
        } catch {
            foreach ($n in $list) { $res.Updates += @{ Name = $n; Ok = $false; Message = [string]$_.Exception.Message } }
            return 1
        }
        foreach ($n in ($list | Select-Object -Unique)) {
            try {
                $r = Invoke-DeskBootstrap $ps1 $n
                $last = @(([string]$r.Out) -split "`r?`n" | Where-Object { $_.Trim() })
                $text = if ($last.Count) { $last[-1].Trim() } else { '' }
                if ($text.Length -gt 600) { $text = $text.Substring(0, 600) }
                if ($r.Exit -ne 0) { $failed = $true }
                $res.Updates += @{ Name = $n; Ok = ($r.Exit -eq 0); Message = $text }
            } catch { $failed = $true; $res.Updates += @{ Name = $n; Ok = $false; Message = [string]$_.Exception.Message } }
        }
        Remove-Item -LiteralPath (Split-Path -Parent $ps1) -Recurse -Force -ErrorAction SilentlyContinue
        return [int]$failed
    } finally {
        Write-DeskJson 'result.json' $res
        $lock.ReleaseMutex(); $lock.Dispose()
    }
}

if ($MyInvocation.InvocationName -ne '.') { exit ([int]@(Invoke-DeskUpdate $Names)[-1]) }
'@
$script:KbData['hyperv/kit-usb-backup.ps1'] = @'
# The Hyper-V PC's USB stick backup (spec docs/superpowers/specs/2026-12-12-garage-usb-hyperv-design.md, 5 and 6).
# Two scheduled tasks run it as SYSTEM: -Mode nightly (03:30) and -Mode drill (Sunday 05:00). The Hyper-V paste copies
# it to C:\ProgramData\kit-backup and writes everything it reads there. Windows PowerShell 5.1.
#
# A night: take the lock, open the SSH tunnel to Garage (kit-backup@<vm>, forward to 10.43.0.39:3900 only), find the
# stick by its volume UniqueId, ask Garage with backup-reader, check the PC's disk, rclone sync the postgres and longhorn
# buckets into mirror\, make room on the stick (never below min_keep), restic backup mirror\, forget to keep_nights,
# check, and on every exit path write backup-status/hyperv.json (and the stick's status.json).
# A drill: restore the newest snapshot into drill\, compare it with the snapshot, copy it into drill-restore, compare
# again, restic check --read-data-subset=n/4, delete drill\, write backup-status/drill.json.
# Both then report on the GitHub issue in report_issue, when there is one.
# -Mode tunnel: open the tunnel and close it, exit 0 or 1 with ssh's reason; the paste runs it as SYSTEM.
#
# No secret is ever on a command line or in a file outside the protected ones: restic gets its password and rclone its
# keys through their own processes' environment (RESTIC_PASSWORD, RCLONE_CONFIG_<REMOTE>_*).
param(
    [ValidateSet('nightly', 'drill', 'tunnel')][string]$Mode,
    [string]$Root = 'C:\ProgramData\kit-backup',
    [switch]$NoRun
)

$ErrorActionPreference = 'Stop'

$script:KubRoot = $Root
$script:KubKeyNames = @('backup-reader', 'backup-status-writer', 'drill-writer')
$script:KubGiB = [long]1073741824
$script:KubDefaults = @{
    keep_nights = '14'; min_keep = '3'; alert_pct = '80'; read_data_parts = '4'
    reserve_min_bytes = [string](10 * $script:KubGiB); pc_reserve_bytes = [string](20 * $script:KubGiB)
    max_runtime = '3h'; cluster_ip = '10.43.0.39'; local_port = '13900'
    report_repo = 'JeffBasso/pcb-design-kit'; report_api = 'https://api.github.com'
}

# ---------- small helpers ----------
function Read-KubKv([string]$Path) {
    $h = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $h }
    foreach ($l in [IO.File]::ReadAllLines($Path)) { if ($l -match '^([A-Za-z0-9_.-]+)=(.*)$') { $h[$Matches[1]] = $Matches[2] } }
    return $h
}

function Write-KubKv([string]$Path, [hashtable]$Values) {
    $text = (@($Values.Keys | Sort-Object | ForEach-Object { "$_=$($Values[$_])" }) -join "`n") + "`n"
    [IO.File]::WriteAllText("$Path.new", $text)
    Move-Item -LiteralPath "$Path.new" -Destination $Path -Force
}

function Get-KubCfg([string]$Name) {
    if ($script:KubConfig.ContainsKey($Name) -and $script:KubConfig[$Name] -ne '') { return [string]$script:KubConfig[$Name] }
    return [string]$script:KubDefaults[$Name]
}

function Get-KubState([string]$Name) { $s = Read-KubKv (Join-Path $script:KubRoot 'state'); if ($s.ContainsKey($Name)) { return $s[$Name] } return '' }
function Set-KubState([string]$Name, [string]$Value) {
    $p = Join-Path $script:KubRoot 'state'; $s = Read-KubKv $p; $s[$Name] = $Value; Write-KubKv $p $s
}

function Write-KubLog([string]$Text) {
    $line = "$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) $Text"
    if ($script:KubLogFile) { Add-Content -LiteralPath $script:KubLogFile -Value $line -Encoding UTF8 }
    Write-Host $line   # never the pipeline: callers return values
}

function ConvertTo-KubSeconds([string]$Text) {
    if ($Text -match '^(\d+)h$') { return [int]$Matches[1] * 3600 }
    if ($Text -match '^(\d+)m$') { return [int]$Matches[1] * 60 }
    if ($Text -match '^(\d+)s?$') { return [int]$Matches[1] }
    throw "max_runtime $Text isn't 3h, 90m or 600s"
}

# Windows command-line quoting for one argument (CommandLineToArgvW rules).
function ConvertTo-KubArg([string]$Arg) {
    if ($Arg -ne '' -and $Arg -notmatch '[\s"]') { return $Arg }
    $bs = [char]92
    $out = '"'; $slashes = 0
    foreach ($c in $Arg.ToCharArray()) {
        if ($c -eq $bs) { $slashes++; continue }
        if ($c -eq '"') { $out += ([string]$bs * ($slashes * 2 + 1)) + '"'; $slashes = 0; continue }
        $out += ([string]$bs * $slashes) + $c; $slashes = 0
    }
    return $out + ([string]$bs * ($slashes * 2)) + '"'
}

function Format-KubWhy([string]$Text) {
    $t = (@($Text -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 3) -join ' '
    if ($t.Length -gt 400) { $t = $t.Substring(0, 400) }
    return $t
}

# ---------- seams (tests stand in for these) ----------
function Unprotect-KubFile([string]$Path) {
    Add-Type -AssemblyName System.Security
    $b = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($Path), $null,
        [Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Text.Encoding]::UTF8.GetString($b)
}

# Runs one program to the end or the run's deadline: @{ Exit; Out; Err }. Exit 124 = stopped at the deadline.
function Invoke-KubTool([string]$Exe, [string[]]$Arguments, [hashtable]$Env, [string]$InputText) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (@($Arguments | ForEach-Object { ConvertTo-KubArg $_ }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = [bool]$InputText
    if ($Env) { foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = [string]$Env[$k] } }
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    if ($InputText) { $p.StandardInput.Write($InputText); $p.StandardInput.Close() }
    $ms = [int][math]::Max(60000, ($script:KubDeadline - (Get-Date)).TotalMilliseconds)
    if (-not $p.WaitForExit($ms)) {
        try { $p.Kill() } catch { }
        $p.WaitForExit(30000) | Out-Null
        return @{ Exit = 124; Out = ''; Err = 'timed out' }
    }
    $p.WaitForExit()
    return @{ Exit = $p.ExitCode; Out = $o.Result; Err = $e.Result }
}

function Test-KubPort([int]$Port) {
    $c = New-Object Net.Sockets.TcpClient
    try { $c.Connect('127.0.0.1', $Port); return $true } catch { return $false } finally { $c.Close() }
}

function Start-KubTunnel {
    if ($env:KUB_NO_TUNNEL -eq '1') {
        if ($script:KubRoot -like "$env:ProgramData*") { throw 'KUB_NO_TUNNEL is only for tests, never under ProgramData' }
        return $null
    }
    $vm = Get-KubCfg 'vm_address'
    if (-not $vm) { throw 'no vm_address in config yet (run the Hyper-V paste)' }
    $port = [int](Get-KubCfg 'local_port')
    $errFile = Join-Path $script:KubRoot 'run\ssh.err'
    $a = @('-N', '-i', (Join-Path $script:KubRoot 'tunnel_ed25519'), '-o', 'BatchMode=yes', '-o', 'IdentitiesOnly=yes',
        '-o', 'StrictHostKeyChecking=yes', '-o', "UserKnownHostsFile=$(Join-Path $script:KubRoot 'known_hosts')",
        '-o', 'HostKeyAlias=kit-vm', '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30',
        '-o', 'ConnectTimeout=20', '-L', "127.0.0.1:${port}:$(Get-KubCfg 'cluster_ip'):3900", "kit-backup@$vm")
    $ssh = Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'
    $p = Start-Process -FilePath $ssh -ArgumentList (@($a | ForEach-Object { ConvertTo-KubArg $_ })) -WindowStyle Hidden `
        -RedirectStandardError $errFile -PassThru
    for ($i = 0; $i -lt 40; $i++) {
        if (Test-KubPort $port) { return $p }
        if ($p.HasExited) { break }
        Start-Sleep -Milliseconds 500
    }
    try { if (-not $p.HasExited) { $p.Kill() } } catch { }
    $err = ''; if (Test-Path -LiteralPath $errFile) { $err = [IO.File]::ReadAllText($errFile) }
    throw (Get-KubTunnelError $vm $err (Join-Path $script:KubRoot 'tunnel_ed25519'))
}

# ssh's stderr as the status's error. A key ssh ignores for its permissions says so, with the fix: Windows
# OpenSSH refuses a private key that any account but SYSTEM, Administrators or its owner can touch.
function Get-KubTunnelError([string]$Vm, [string]$SshErr, [string]$Key) {
    $why = Format-KubWhy $SshErr
    if ($SshErr -notmatch '(?i)bad permissions|UNPROTECTED PRIVATE KEY') { return "tunnel to kit-backup@$Vm failed: $why" }
    $who = ''
    if ($SshErr -match 'permissions for user: (.+?) \(S-1-') { $who = $Matches[1] -replace '\\\\', '\' }
    $hand = "icacls `"$Key`" /setowner `"NT AUTHORITY\SYSTEM`""
    if ($who) { $hand = "icacls `"$Key`" /remove:g `"$who`", then $hand" }
    $named = if ($who) { " ($who can touch it)" } else { '' }
    return ("tunnel key has bad permissions: ssh ignores $Key$named, since only SYSTEM and Administrators may. " +
        "Fix: run the Hyper-V paste again (its USB backup folder step repairs the key), or in an elevated PowerShell: $hand. ssh said: $why")
}

# -Mode tunnel: open the tunnel the nightly's way and close it. The paste runs this as SYSTEM to prove the key works.
function Invoke-KubTunnelCheck {
    $script:KubConfig = Read-KubKv (Join-Path $script:KubRoot 'config')
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $script:KubRoot 'run')
    $script:KubDeadline = (Get-Date).AddMinutes(16)
    try {
        $t = Start-KubTunnel
        Stop-KubTunnel $t
        Write-Host "tunnel ok: kit-backup@$(Get-KubCfg 'vm_address')"
        return 0
    } catch {
        Write-Host "tunnel failed: $($_.Exception.Message)"
        return 1
    }
}

function Stop-KubTunnel($Process) { if ($Process) { try { if (-not $Process.HasExited) { $Process.Kill() } } catch { } } }

# The stick: the volume with this UniqueId and a drive letter, or $null.
function Get-KubStick([string]$UniqueId) {
    $v = @(Get-Volume | Where-Object { $_.UniqueId -eq $UniqueId -and $_.DriveLetter })
    if (-not $v.Count) { return $null }
    return @{ Letter = [string]$v[0].DriveLetter; Label = $v[0].FileSystemLabel; FileSystem = $v[0].FileSystem
        Size = [long]$v[0].Size; Free = [long]$v[0].SizeRemaining }
}

function Get-KubPcFree { $d = (Split-Path -Qualifier $script:KubRoot).TrimEnd(':'); return [long](Get-Volume -DriveLetter $d).SizeRemaining }

function Get-KubDirBytes([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return [long]0 }
    $s = [long]0
    foreach ($f in @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force -ErrorAction SilentlyContinue)) { $s += $f.Length }
    return $s
}

function Wait-KubLock { Start-Sleep -Seconds 30 }

function Write-KubS3Status([string]$Key, [string]$Json) {
    $r = Invoke-KubRclone @('rcat', "backup_status_writer:backup-status/$Key") $Json
    if ($r.Exit -ne 0) { Write-KubLog "couldn't write backup-status/${Key}: $(Format-KubWhy $r.Err)" }
}

# ---------- restic and rclone ----------
function Get-KubSecrets {
    $pw = (Unprotect-KubFile (Join-Path $script:KubRoot 'restic-password')).Trim()
    $k = @{}
    foreach ($l in ((Unprotect-KubFile (Join-Path $script:KubRoot 'garage-keys')) -split "`r?`n")) {
        if ($l -match '^([a-z-]+)-(id|secret)=(.+)$') { $k["$($Matches[1])-$($Matches[2])"] = $Matches[3].Trim() }
    }
    foreach ($n in $script:KubKeyNames) {
        if (-not $k.ContainsKey("$n-id") -or -not $k.ContainsKey("$n-secret")) { throw "garage-keys has no $n (run the Hyper-V paste)" }
    }
    return @{ Password = $pw; Keys = $k }
}

function Get-KubToolEnv {
    $e = @{ RCLONE_CONFIG = (Join-Path $script:KubRoot 'rclone-empty.conf'); RESTIC_CACHE_DIR = (Join-Path $script:KubRoot 'cache\restic')
        RESTIC_PASSWORD = $script:KubSecrets.Password }
    if ($script:KubStick) { $e.RESTIC_REPOSITORY = "$($script:KubStick.Letter):\restic" }
    $port = Get-KubCfg 'local_port'
    foreach ($n in $script:KubKeyNames) {
        $r = 'RCLONE_CONFIG_' + ($n -replace '-', '_').ToUpper() + '_'
        $e["${r}TYPE"] = 's3'; $e["${r}PROVIDER"] = 'Other'; $e["${r}ENDPOINT"] = "http://127.0.0.1:$port"
        $e["${r}REGION"] = 'garage'; $e["${r}FORCE_PATH_STYLE"] = 'true'; $e["${r}NO_CHECK_BUCKET"] = 'true'
        $e["${r}ACCESS_KEY_ID"] = $script:KubSecrets.Keys["$n-id"]; $e["${r}SECRET_ACCESS_KEY"] = $script:KubSecrets.Keys["$n-secret"]
    }
    return $e
}

function Invoke-KubRestic([string[]]$Arguments) { return (Invoke-KubTool (Join-Path $script:KubRoot 'bin\restic.exe') $Arguments (Get-KubToolEnv) '') }
function Invoke-KubRclone([string[]]$Arguments, [string]$InputText = '') {
    return (Invoke-KubTool (Join-Path $script:KubRoot 'bin\rclone.exe') (@($Arguments) + @('--retries', '2', '--low-level-retries', '3')) (Get-KubToolEnv) $InputText)
}

function Get-KubWhy($Result, [string]$What) {
    if ($Result.Exit -eq 124) { return "${What}: timed out (the run's deadline)" }
    return "${What}: $(Format-KubWhy ([string]$Result.Err + ' ' + [string]$Result.Out))"
}

# @{ Count; Oldest; Newest; OldestId; NewestId }
function Get-KubSnapshots {
    $r = Invoke-KubRestic @('snapshots', '--tag', 'nightly', '--json')
    $s = @()
    # 5.1's ConvertFrom-Json emits a JSON array as one object: assign first, then enumerate.
    if ($r.Exit -eq 0 -and $r.Out.Trim()) { $all = ConvertFrom-Json $r.Out; $s = @($all | Where-Object { $_ } | Sort-Object time) }
    if (-not $s.Count) { return @{ Count = 0; Oldest = ''; Newest = ''; OldestId = ''; NewestId = '' } }
    return @{ Count = $s.Count; Oldest = [string]$s[0].time; Newest = [string]$s[-1].time; OldestId = [string]$s[0].id; NewestId = [string]$s[-1].id }
}

# The stick's reserve, as on Proxmox: reserve_min_bytes, at most a tenth of the stick, or twice a usual night's packed
# additions when that's larger.
function Get-KubReserve([long]$ReserveMin, [long]$LastAdded, [long]$StickSize) {
    $r = $ReserveMin
    if ($r -gt [long]($StickSize / 10)) { $r = [long]($StickSize / 10) }
    if (2 * $LastAdded -gt $r) { $r = 2 * $LastAdded }
    return $r
}

# Differences between two "<path> <size>" lists, at most three, for the error.
function Compare-KubListing([string[]]$Want, [string[]]$Have) {
    $d = @(Compare-Object -ReferenceObject @($Want | Sort-Object) -DifferenceObject @($Have | Sort-Object) -CaseSensitive)
    return @($d | Select-Object -First 3 | ForEach-Object { if ($_.SideIndicator -eq '<=') { "missing $($_.InputObject)" } else { "extra $($_.InputObject)" } })
}

function Get-KubFolderListing([string]$Path) {
    $base = (Resolve-Path -LiteralPath $Path).ProviderPath.TrimEnd('\') + '\'
    return @(Get-ChildItem -LiteralPath $Path -Recurse -File -Force | ForEach-Object { "$($_.FullName.Substring($base.Length).Replace('\', '/')) $($_.Length)" })
}

# restic's path for mirror\ inside a snapshot: C:\ProgramData\kit-backup\mirror -> /C/ProgramData/kit-backup/mirror
function Get-KubSnapshotPath { $m = Join-Path $script:KubRoot 'mirror'; return '/' + ($m -replace ':', '' -replace '\\', '/') }

function Update-KubStickSpace {
    $s = Get-KubStick (Get-KubCfg 'stick_id')
    if (-not $s) { return }
    $used = $s.Size - $s.Free
    $script:KubStatus.stick_used_bytes = $used; $script:KubStatus.stick_free_bytes = $s.Free
    $script:KubStatus.stick_used_pct = if ($s.Size -gt 0) { [long][math]::Round($used * 100.0 / $s.Size) } else { 0 }
}

# ---------- the night ----------
function Invoke-KubNightly {
    $st = $script:KubStatus
    $script:KubStick = Get-KubStick (Get-KubCfg 'stick_id')
    if (-not $script:KubStick) {
        $script:KubRun.Result = 'missing'; $script:KubRun.Error = "the stick (volume $(Get-KubCfg 'stick_id')) isn't plugged in"
        $m = Get-KubState 'missing_nights'; if (-not $m) { $m = '0' }
        $st.missing_nights = [long]$m + 1; Set-KubState 'missing_nights' ([string]$st.missing_nights)
        return
    }
    Set-KubState 'missing_nights' '0'; $st.missing_nights = 0
    $null = Invoke-KubRestic @('unlock')
    foreach ($b in 'postgres', 'longhorn') {
        $r = Invoke-KubRclone @('lsf', '--max-depth', '1', "backup_reader:$b")
        if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r "Garage refused backup-reader on $b"; return }
    }
    # The PC's disk: the mirror grows by what the buckets hold beyond it, and pc_reserve_bytes must stay free.
    $want = [long]0
    foreach ($b in 'postgres', 'longhorn') {
        $r = Invoke-KubRclone @('size', '--json', "backup_reader:$b")
        if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r "rclone size $b"; return }
        $want += [long](ConvertFrom-Json $r.Out).bytes
    }
    $grow = $want - (Get-KubDirBytes (Join-Path $script:KubRoot 'mirror'))
    if ($grow -lt 0) { $grow = 0 }
    $free = Get-KubPcFree
    if ($free - $grow -lt [long](Get-KubCfg 'pc_reserve_bytes')) {
        $script:KubRun.Error = "the PC's disk is full: $free bytes free, the mirror needs $grow more and $(Get-KubCfg 'pc_reserve_bytes') must stay free"
        return
    }
    foreach ($b in 'postgres', 'longhorn') {
        $r = Invoke-KubRclone @('sync', "backup_reader:$b", (Join-Path $script:KubRoot "mirror\$b"), '--fast-list')
        if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r "rclone sync $b"; return }
    }
    # Room on the stick before the backup, never below min_keep.
    $keep = Get-KubCfg 'keep_nights'; $minKeep = [int](Get-KubCfg 'min_keep')
    $added = Get-KubState 'last_added_bytes'; if (-not $added) { $added = '0' }
    $reserve = Get-KubReserve ([long](Get-KubCfg 'reserve_min_bytes')) ([long]$added) $script:KubStick.Size
    $snaps = Get-KubSnapshots
    $before = $snaps.Count
    while ($snaps.Count -gt 0) {
        $s = Get-KubStick (Get-KubCfg 'stick_id')
        if (-not $s) { $script:KubRun.Error = 'the stick went away during the run'; return }
        if ($s.Free -ge $reserve) { break }
        if ($snaps.Count -le $minKeep) {
            $script:KubRun.Result = 'no-space'
            $script:KubRun.Error = "$($s.Free) bytes free on the stick, $reserve needed, and only $($snaps.Count) snapshots left (never fewer than $minKeep)"
            Update-KubStickSpace; return
        }
        $r = Invoke-KubRestic @('forget', $snaps.OldestId, '--prune')
        if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r "restic forget $($snaps.OldestId)"; return }
        Write-KubLog "forgot snapshot $($snaps.OldestId) to make room"
        $snaps = Get-KubSnapshots
    }
    $r = Invoke-KubRestic @('backup', (Join-Path $script:KubRoot 'mirror'), '--tag', 'nightly', '--compression', 'auto', '--json')
    if ($r.Exit -eq 3) { $st.warning = "restic backup: some files couldn't be read: $(Format-KubWhy $r.Err)" }
    elseif ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r 'restic backup'; return }
    foreach ($l in ($r.Out -split "`r?`n")) {
        if ($l -notmatch '"message_type"\s*:\s*"summary"') { continue }
        $j = ConvertFrom-Json $l
        $st.snapshot_id = [string]$j.snapshot_id
        $a = 0; if ($j.PSObject.Properties['data_added_packed']) { $a = $j.data_added_packed } elseif ($j.PSObject.Properties['data_added']) { $a = $j.data_added }
        $st.added_bytes = [long]$a
    }
    if ($before -gt 0 -and $null -ne $st.added_bytes) { Set-KubState 'last_added_bytes' ([string]$st.added_bytes) }
    $r = Invoke-KubRestic @('forget', '--tag', 'nightly', '--keep-last', $keep, '--prune')
    if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r 'restic forget'; return }
    $r = Invoke-KubRestic @('check')
    if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r 'restic check'; return }
    $snaps = Get-KubSnapshots
    $st.snapshots_kept = $snaps.Count; $st.oldest_snapshot = $snaps.Oldest; $st.newest_snapshot = $snaps.Newest
    $st.repo_bytes = Get-KubDirBytes "$($script:KubStick.Letter):\restic"
    Update-KubStickSpace
    $script:KubRun.Result = 'ok'
}

# ---------- the drill ----------
function Invoke-KubDrill {
    $st = $script:KubStatus
    $script:KubStick = Get-KubStick (Get-KubCfg 'stick_id')
    if (-not $script:KubStick) { $script:KubRun.Result = 'missing'; $script:KubRun.Error = "the stick (volume $(Get-KubCfg 'stick_id')) isn't plugged in"; return }
    $null = Invoke-KubRestic @('unlock')
    $snaps = Get-KubSnapshots
    if (-not $snaps.Count) { $script:KubRun.Result = 'restore-failed'; $script:KubRun.Error = 'no nightly snapshot on the stick to restore'; return }
    $st.snapshot_id = $snaps.NewestId; $st.snapshot_time = $snaps.Newest
    $prefix = Get-KubSnapshotPath
    $r = Invoke-KubRestic @('ls', '--json', '--recursive', $snaps.NewestId, $prefix)
    if ($r.Exit -ne 0) { $script:KubRun.Result = 'restore-failed'; $script:KubRun.Error = Get-KubWhy $r 'restic ls'; return }
    $want = @()
    $bytes = [long]0
    foreach ($l in ($r.Out -split "`r?`n")) {
        if (-not $l.Trim()) { continue }
        $j = ConvertFrom-Json $l
        if (-not $j.PSObject.Properties['type'] -or $j.type -ne 'file') { continue }
        if (-not $j.path.StartsWith("$prefix/")) { continue }
        $want += "$($j.path.Substring($prefix.Length + 1)) $([long]$j.size)"; $bytes += [long]$j.size
    }
    $st.objects = $want.Count; $st.bytes = $bytes
    if ((Get-KubPcFree) - $bytes -lt [long](Get-KubCfg 'pc_reserve_bytes')) {
        $script:KubRun.Error = "the PC's disk is full: the drill needs $bytes bytes and $(Get-KubCfg 'pc_reserve_bytes') must stay free"; return
    }
    $scratch = Join-Path $script:KubRoot 'drill'
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $scratch
    $r = Invoke-KubRestic @('restore', "$($snaps.NewestId):$prefix", '--target', $scratch)
    if ($r.Exit -ne 0) { $script:KubRun.Result = 'restore-failed'; $script:KubRun.Error = Get-KubWhy $r 'restic restore'; return }
    $d = Compare-KubListing $want (Get-KubFolderListing $scratch)
    if ($d.Count) { $script:KubRun.Result = 'mismatch'; $script:KubRun.Error = "the restore doesn't match the snapshot: $($d -join '; ')"; return }
    $r = Invoke-KubRclone @('delete', 'drill_writer:drill-restore', '--rmdirs')
    if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r 'emptying drill-restore'; return }
    $r = Invoke-KubRclone @('copy', $scratch, 'drill_writer:drill-restore')
    if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r 'copying into drill-restore'; return }
    $r = Invoke-KubRclone @('lsjson', '-R', '--files-only', 'drill_writer:drill-restore')
    if ($r.Exit -ne 0) { $script:KubRun.Error = Get-KubWhy $r 'listing drill-restore'; return }
    $all = ConvertFrom-Json $r.Out
    $have = @($all | Where-Object { $_ } | ForEach-Object { "$($_.Path) $([long]$_.Size)" })
    $d = Compare-KubListing $want $have
    if ($d.Count) { $script:KubRun.Result = 'mismatch'; $script:KubRun.Error = "drill-restore doesn't match the snapshot: $($d -join '; ')"; return }
    $parts = [int](Get-KubCfg 'read_data_parts'); $part = Get-KubState 'read_part'; if (-not $part) { $part = '0' }
    $part = ([int]$part % $parts) + 1
    $r = Invoke-KubRestic @('check', "--read-data-subset=$part/$parts")
    if ($r.Exit -eq 124) { $script:KubRun.Error = Get-KubWhy $r 'restic check'; return }
    if ($r.Exit -ne 0) { $script:KubRun.Result = 'check-failed'; $script:KubRun.Error = Get-KubWhy $r "restic check --read-data-subset=$part/$parts"; return }
    Set-KubState 'read_part' ([string]$part)
    $script:KubRun.Result = 'ok'
}

# ---------- the run's report on GitHub ----------
# With report_issue in the config, every night and every drill posts one short comment on that issue, edited in place
# when the run is repeated the same day; three good nights in a row add the filled size table. The status objects and
# the cluster's alerts don't depend on it: a report that can't be posted is only logged.
function Get-KubToday { return (Get-Date).ToString('yyyy-MM-dd') }
function Wait-KubRetry { Start-Sleep -Seconds 30 }

function Invoke-KubGitHub([string]$Method, [string]$Path, $Body) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $a = @{ Uri = "$(Get-KubCfg 'report_api')$Path"; Method = $Method; UseBasicParsing = $true; TimeoutSec = 60; UserAgent = 'kit-usb-backup'
        Headers = @{ Authorization = "Bearer $script:KubReportToken"; Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' } }
    if ($Body) { $a.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Compress)); $a.ContentType = 'application/json; charset=utf-8' }
    return (Invoke-RestMethod @a)
}

# The comment that starts with $Head, or 0. $Since (a date) keeps the list short.
function Find-KubComment([string]$Head, [string]$Since) {
    $q = "/repos/$(Get-KubCfg 'report_repo')/issues/$(Get-KubCfg 'report_issue')/comments?per_page=100"
    if ($Since) { $q += "&since=${Since}T00:00:00Z" }
    for ($page = 1; $page -le 50; $page++) {
        $all = Invoke-KubGitHub 'Get' "$q&page=$page"
        $list = @($all | Where-Object { $_ })
        foreach ($c in $list) { if (([string]$c.body -replace "`r", '').StartsWith($Head)) { return [long]$c.id } }
        if ($list.Count -lt 100) { break }
    }
    return 0
}

# Posts the comment, or edits the one already there. Its first line keeps the kit's work queue from taking it, posted
# with the repository owner's token, as a reply to act on.
function Publish-KubComment([string]$Id, [string]$Text, [string]$Since) {
    $head = "<!-- pcb-claude -->`n<!-- kit-usb-report: hyperv $Id -->`n"
    $repo = "/repos/$(Get-KubCfg 'report_repo')/issues"
    $have = Find-KubComment $head $Since
    if ($have) { $null = Invoke-KubGitHub 'Patch' "$repo/comments/$have" @{ body = $head + $Text } }
    else { $null = Invoke-KubGitHub 'Post' "$repo/$(Get-KubCfg 'report_issue')/comments" @{ body = $head + $Text } }
}

# The last three nights, one per date, in the state file: "<date> <result> <repo_bytes> <added_bytes> <stick_used_pct>;..."
function Get-KubNights {
    foreach ($n in ((Get-KubState 'report_nights') -split ';')) {
        $f = @($n -split ' ')
        if ($f.Count -eq 5) { @{ Date = $f[0]; Result = $f[1]; Repo = $f[2]; Added = $f[3]; Pct = $f[4] } }
    }
}
function Add-KubNight([hashtable]$Night) {
    $all = @(@(Get-KubNights | Where-Object { $_.Date -ne $Night.Date }) + $Night | Sort-Object { $_.Date } | Select-Object -Last 3)
    Set-KubState 'report_nights' (@($all | ForEach-Object { "$($_.Date) $($_.Result) $($_.Repo) $($_.Added) $($_.Pct)" }) -join ';')
}
# Three good nights on three dates in a row.
function Test-KubProven([object[]]$Nights) {
    if ($Nights.Count -ne 3 -or @($Nights | Where-Object { $_.Result -ne 'ok' }).Count) { return $false }
    $d = @($Nights | ForEach-Object { [datetime]::ParseExact($_.Date, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) })
    return (($d[1] - $d[0]).TotalDays -eq 1 -and ($d[2] - $d[1]).TotalDays -eq 1)
}

function Send-KubReport([string]$Date) {
    $issue = Get-KubCfg 'report_issue'
    if ($issue -notmatch '^[1-9]\d*$') { return }
    $st = $script:KubStatus
    $n = @{ Date = $Date; Result = $script:KubRun.Result }
    if ($script:KubMode -eq 'drill') {
        # A drill only reads, so it adds nothing; the repository and the stick are measured here, not in drill.json.
        $what = 'weekly drill'; $n.Added = 0
        $s = Get-KubStick (Get-KubCfg 'stick_id')
        if ($s) { $n.Repo = Get-KubDirBytes "$($s.Letter):\restic"; if ($s.Size -gt 0) { $n.Pct = [long][math]::Round(($s.Size - $s.Free) * 100.0 / $s.Size) } }
    } else { $what = 'nightly copy'; $n.Repo = $st.repo_bytes; $n.Added = $st.added_bytes; $n.Pct = $st.stick_used_pct }
    foreach ($k in 'Repo', 'Added', 'Pct') { if ($null -eq $n[$k]) { $n[$k] = '-' } }
    if ($script:KubMode -ne 'drill') { Add-KubNight $n }
    $text = "**Hyper-V PC stick, $what, ${Date}: $($n.Result)**`nrepo_bytes $($n.Repo), added_bytes $($n.Added), stick_used_pct $($n.Pct)"
    if ($script:KubRun.Error) {
        $e = (([string]$script:KubRun.Error) -replace '\s+', ' ' -replace '`', "'").Trim()
        if ($e.Length -gt 1200) { $e = $e.Substring(0, 1200) }
        $text += "`nError: ``$e``"
    }
    $since = [datetime]::ParseExact($Date, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture).AddDays(-1).ToString('yyyy-MM-dd')
    $nights = @(Get-KubNights)
    for ($try = 1; $try -le 3; $try++) {
        try {
            $script:KubReportToken = (Unprotect-KubFile (Join-Path $script:KubRoot 'github-token')).Trim()
            Publish-KubComment "$script:KubMode $Date" $text $since
            if ($script:KubMode -ne 'drill' -and -not (Get-KubState 'report_proven') -and (Test-KubProven $nights)) {
                $t = "**Hyper-V PC stick: proven.** Three good nights in a row, reported by the job itself.`n`n| Night | Date | repo_bytes | added_bytes | stick_used_pct |`n|---|---|---|---|---|"
                for ($i = 0; $i -lt 3; $i++) { $t += "`n| $($i + 1) | $($nights[$i].Date) | $($nights[$i].Repo) | $($nights[$i].Added) | $($nights[$i].Pct) |" }
                Publish-KubComment 'proven' $t ''
                Set-KubState 'report_proven' $Date
            }
            Write-KubLog "reported on issue $issue"
            return
        } catch {
            if ($try -eq 3) { Write-KubLog "couldn't post the report on issue ${issue}: $($_.Exception.Message)" } else { Wait-KubRetry }
        } finally { $script:KubReportToken = $null }
    }
}

# ---------- the run ----------
function ConvertTo-KubJson($Status) {
    $o = [ordered]@{}
    foreach ($k in @($Status.Keys | Sort-Object)) { $o[$k] = $Status[$k] }
    return (ConvertTo-Json -InputObject $o -Compress)
}

function Write-KubStickStatus([string]$Json) {
    $s = Get-KubStick (Get-KubCfg 'stick_id')
    if (-not $s) { return }
    $f = "$($s.Letter):\status.json"
    $all = [ordered]@{}
    try {
        if (Test-Path -LiteralPath $f) { $old = ConvertFrom-Json ([IO.File]::ReadAllText($f)); foreach ($p in $old.PSObject.Properties) { $all[$p.Name] = $p.Value } }
    } catch { }
    $all[$script:KubMode] = ConvertFrom-Json $Json
    try { [IO.File]::WriteAllText("$f.new", (ConvertTo-Json -InputObject $all -Depth 4)); Move-Item -LiteralPath "$f.new" -Destination $f -Force }
    catch { Write-KubLog "couldn't write the stick's status.json: $($_.Exception.Message)" }
}

function Enter-KubLock {
    $p = Join-Path $script:KubRoot 'run.lock'
    while ($true) {
        try { return [IO.File]::Open($p, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] {
            if ((Get-Date) -ge $script:KubDeadline) { throw 'the other run held the lock until the deadline' }
            Write-KubLog 'the other run holds the lock; waiting'
            Wait-KubLock
        }
    }
}

function Invoke-KubRun([string]$RunMode) {
    $script:KubMode = $RunMode
    $script:KubConfig = Read-KubKv (Join-Path $script:KubRoot 'config')
    if (-not $script:KubConfig.ContainsKey('stick_id')) { throw "no $script:KubRoot\config with stick_id: run the Hyper-V paste first" }
    foreach ($d in 'run', 'log', 'cache', 'mirror') { $null = New-Item -ItemType Directory -Force -Path (Join-Path $script:KubRoot $d) }
    $empty = Join-Path $script:KubRoot 'rclone-empty.conf'; if (-not (Test-Path -LiteralPath $empty)) { [IO.File]::WriteAllText($empty, '') }
    $script:KubLogFile = Join-Path $script:KubRoot "log\$RunMode-$((Get-Date).ToString('yyyyMMdd-HHmmss')).log"
    @(Get-ChildItem -LiteralPath (Join-Path $script:KubRoot 'log') -Filter '*.log' | Sort-Object LastWriteTime -Descending | Select-Object -Skip 29) |
        Remove-Item -Force -ErrorAction SilentlyContinue
    $script:KubDeadline = (Get-Date).AddSeconds((ConvertTo-KubSeconds (Get-KubCfg 'max_runtime')) - 900)
    $script:KubRun = @{ Result = 'error'; Error = '' }
    $script:KubStatus = @{ host = 'hyperv' }
    $script:KubStick = $null
    $script:KubSecrets = $null
    $tunnel = $null; $lock = $null
    $today = Get-KubToday
    try {
        $lock = Enter-KubLock
        $script:KubSecrets = Get-KubSecrets
        $tunnel = Start-KubTunnel
        $script:KubTunnelUp = $true
        if ($RunMode -eq 'nightly') { Invoke-KubNightly } else { Invoke-KubDrill }
    } catch {
        if (-not $script:KubRun.Error) { $script:KubRun.Error = $_.Exception.Message }
    } finally {
        if ($RunMode -eq 'drill') {
            $scratch = Join-Path $script:KubRoot 'drill'
            if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
            $script:KubStatus.drill_result = $script:KubRun.Result
        } else { $script:KubStatus.result = $script:KubRun.Result }
        $script:KubStatus.error = if ($script:KubRun.Error) { $script:KubRun.Error } else { $null }
        $script:KubStatus.ran_at = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $json = ConvertTo-KubJson $script:KubStatus
        try { Write-KubStickStatus $json } catch { }
        if ($script:KubSecrets -and ($tunnel -or $env:KUB_NO_TUNNEL -eq '1')) {
            $key = if ($RunMode -eq 'drill') { 'drill.json' } else { 'hyperv.json' }
            try { Write-KubS3Status $key $json } catch { Write-KubLog "couldn't write the status: $($_.Exception.Message)" }
        } else { Write-KubLog 'no tunnel, so the status went only to the stick; the cluster reports the stale status' }
        Stop-KubTunnel $tunnel
        $script:KubSecrets = $null
        Write-KubLog "kit-usb-backup ${RunMode}: $json"
        try { $null = Send-KubReport $today } catch { Write-KubLog "couldn't make the report: $($_.Exception.Message)" }
        if ($lock) { $lock.Dispose() }
    }
    if ($script:KubRun.Result -eq 'ok') { return 0 } return 1
}

if (-not $NoRun) {
    if (-not $Mode) { Write-Error 'usage: kit-usb-backup.ps1 -Mode nightly|drill|tunnel'; exit 2 }
    $code = if ($Mode -eq 'tunnel') { Invoke-KubTunnelCheck } else { Invoke-KubRun $Mode }
    exit $code
}
'@
$script:KbData['hyperv/stick/RESTORE.md'] = @'
# KITBACKUP: getting the cluster's data back from this stick

This stick holds an encrypted restic repository (`restic/`) with up to 14 nightly copies of the cluster's
Garage buckets `postgres` (CloudNativePG's base backups and WAL) and `longhorn` (Longhorn's volume backups).
The Hyper-V PC writes it at 03:30 every night and test-restores the newest copy every Sunday at 05:00.

You need the **restic password**: 1Password, entry "Hyper-V PC, USB stick restic password" (also in the
Emergency Kit export). Without it nothing here can be read.

`status.json` says when the last copy and the last drill ran and how they went.

## On a Windows PC

1. Plug the stick in and open PowerShell in its folder (say `E:\`).
2. Restore the newest copy into a folder:

       powershell -ExecutionPolicy Bypass -File E:\restore.ps1 -Target C:\restore

   It asks for the password (hidden), lists the copies, and restores the newest into `C:\restore\postgres` and
   `C:\restore\longhorn`. `-Snapshot <id>` picks an older one from the list.
3. To put them straight back into a new cluster's Garage, add `-UploadTo http://<garage>:3900`. It asks for an
   access key and secret (hidden) with write access to the `postgres` and `longhorn` buckets.

## On Linux or a Mac

    bash /media/<you>/KITBACKUP/restore.sh --target ~/restore [--snapshot <id>] [--upload-to http://<garage>:3900]

## Then

Restore the cluster from those buckets the usual way: CloudNativePG's `bootstrap.recovery` from the `postgres`
bucket, and Longhorn's backup target pointed at the `longhorn` bucket (see the kit's `docs/features/garage.md`).

The programs are on the stick in `tools/`, each checked against `tools/SHA256SUMS`: restic and rclone for
Windows, Linux and macOS (Apple silicon and Intel). The scripts never put the password or a key on a command line.
'@
$script:KbData['hyperv/stick/restore.ps1'] = @'
# restore.ps1 - gets the cluster's Garage buckets back from this USB stick. See RESTORE.md.
#   powershell -ExecutionPolicy Bypass -File E:\restore.ps1 -Target C:\restore [-Snapshot <id>] [-UploadTo http://<garage>:3900]
# The restic password and any Garage key are asked for hidden and never put on a command line: the password goes to
# a temp file restic reads (deleted at the end), the key to rclone's environment (cleared at the end).
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Target,
    [string]$Snapshot = 'latest',
    [string]$Stick = $PSScriptRoot,
    [string]$UploadTo,
    [string]$ResticPath,
    [string]$RclonePath
)
$ErrorActionPreference = 'Stop'

function Get-StickTool([string]$Name, [string]$Given) {
    # restic.exe / rclone.exe: the one given, else the one on the stick (unzipped to a temp folder), else PATH.
    if ($Given) { return $Given }
    $zip = Get-ChildItem (Join-Path $Stick 'tools') -Filter "$Name*windows*amd64.zip" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($zip) {
        $dir = Join-Path $env:TEMP ('kit-tools-' + $Name)
        Expand-Archive -Path $zip.FullName -DestinationPath $dir -Force
        $exe = Get-ChildItem $dir -Recurse -Filter "$Name*.exe" | Select-Object -First 1
        if ($exe) { return $exe.FullName }
    }
    $cmd = Get-Command "$Name.exe" -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw "$Name not found: not on the stick (tools\) and not on PATH."
}
function ConvertFrom-Secure([securestring]$Secure) {
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
}

$repo = Join-Path $Stick 'restic'
if (-not (Test-Path (Join-Path $repo 'config'))) { throw "There's no restic repository on the stick at $repo." }
$restic = Get-StickTool 'restic' $ResticPath

$pwFile = Join-Path $env:TEMP ('kit-restic-' + [guid]::NewGuid().ToString('N'))
try {
    [IO.File]::WriteAllText($pwFile, (ConvertFrom-Secure (Read-Host -AsSecureString 'The stick''s restic password (1Password)')))
    $env:RESTIC_PASSWORD_FILE = $pwFile
    Write-Host 'The copies on the stick:'
    & $restic -r $repo snapshots --tag nightly
    if ($LASTEXITCODE) { throw "restic couldn't open the repository (wrong password?)." }
    New-Item -ItemType Directory -Path $Target -Force | Out-Null
    & $restic -r $repo restore "${Snapshot}:/C/ProgramData/kit-backup/mirror" --target $Target
    if ($LASTEXITCODE) { throw "restic restore failed (exit $LASTEXITCODE)." }
    Write-Host "Restored into $Target (postgres and longhorn)."
} finally {
    Remove-Item $pwFile -Force -ErrorAction SilentlyContinue
    Remove-Item Env:\RESTIC_PASSWORD_FILE -ErrorAction SilentlyContinue
}

if ($UploadTo) {
    $rclone = Get-StickTool 'rclone' $RclonePath
    $vars = @{
        RCLONE_CONFIG_GARAGE_TYPE = 's3'; RCLONE_CONFIG_GARAGE_PROVIDER = 'Other'; RCLONE_CONFIG_GARAGE_REGION = 'garage'
        RCLONE_CONFIG_GARAGE_FORCE_PATH_STYLE = 'true'; RCLONE_CONFIG_GARAGE_ENDPOINT = $UploadTo
        RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID = (ConvertFrom-Secure (Read-Host -AsSecureString 'Garage access key ID'))
        RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY = (ConvertFrom-Secure (Read-Host -AsSecureString 'Garage secret key'))
    }
    try {
        foreach ($k in $vars.Keys) { Set-Item "Env:\$k" $vars[$k] }
        foreach ($b in 'postgres', 'longhorn') {
            & $rclone copy (Join-Path $Target $b) "garage:$b" --progress
            if ($LASTEXITCODE) { throw "rclone couldn't copy $b to $UploadTo (exit $LASTEXITCODE)." }
        }
        Write-Host "Copied postgres and longhorn to $UploadTo."
    } finally {
        foreach ($k in $vars.Keys) { Remove-Item "Env:\$k" -ErrorAction SilentlyContinue }
    }
}
'@
$script:KbData['hyperv/stick/restore.sh'] = @'
#!/usr/bin/env bash
# restore.sh - gets the cluster's Garage buckets back from this USB stick on Linux or a Mac.
#   bash restore.sh --target DIR [--snapshot ID] [--upload-to http://<garage>:3900] [--restic PATH] [--rclone PATH]
# The password and any Garage key are read hidden and never put on a command line: the password goes to a temp file
# restic reads (deleted on exit), the key to rclone's environment. See RESTORE.md.
set -euo pipefail
STICK="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET=""; SNAPSHOT=latest; UPLOAD=""; RESTIC=""; RCLONE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target) TARGET="$2"; shift ;;
    --snapshot) SNAPSHOT="$2"; shift ;;
    --upload-to) UPLOAD="$2"; shift ;;
    --restic) RESTIC="$2"; shift ;;
    --rclone) RCLONE="$2"; shift ;;
    --stick) STICK="$2"; shift ;;
    *) echo "usage: bash restore.sh --target DIR [--snapshot ID] [--upload-to URL]" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$TARGET" ] || { echo "usage: bash restore.sh --target DIR [--snapshot ID] [--upload-to URL]" >&2; exit 2; }
REPO="$STICK/restic"
[ -f "$REPO/config" ] || { echo "There's no restic repository on the stick at $REPO." >&2; exit 1; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
chmod 700 "$WORK"

tool() { # name given: the one given, else the stick's for this OS (unpacked into WORK), else PATH
  local name="$1" given="$2" os arch f
  if [ -n "$given" ]; then printf '%s' "$given"; return; fi
  os="$(uname -s)"; arch="$(uname -m)"
  case "$os/$arch/$name" in
    Linux/x86_64/restic) f="$(ls "$STICK"/tools/restic_*_linux_amd64.bz2 2>/dev/null | head -n 1)" ;;
    Darwin/arm64/restic) f="$(ls "$STICK"/tools/restic_*_darwin_arm64.bz2 2>/dev/null | head -n 1)" ;;
    Darwin/x86_64/restic) f="$(ls "$STICK"/tools/restic_*_darwin_amd64.bz2 2>/dev/null | head -n 1)" ;;
    Linux/x86_64/rclone) f="$(ls "$STICK"/tools/rclone-*-linux-amd64.zip 2>/dev/null | head -n 1)" ;;
    Darwin/arm64/rclone) f="$(ls "$STICK"/tools/rclone-*-osx-arm64.zip 2>/dev/null | head -n 1)" ;;
    Darwin/x86_64/rclone) f="$(ls "$STICK"/tools/rclone-*-osx-amd64.zip 2>/dev/null | head -n 1)" ;;
    *) f="" ;;
  esac
  if [ -n "$f" ]; then
    case "$f" in
      *.bz2) bunzip2 -c "$f" > "$WORK/$name" ;;
      *.zip) unzip -p "$f" '*/rclone' > "$WORK/$name" ;;
    esac
    chmod 700 "$WORK/$name"; printf '%s' "$WORK/$name"; return
  fi
  command -v "$name" || { echo "$name not found: not on the stick (tools/) and not on PATH." >&2; exit 1; }
}
RESTIC="$(tool restic "$RESTIC")"

IFS= read -rsp "The stick's restic password (1Password): " pw; echo
( umask 077; printf '%s\n' "$pw" > "$WORK/pw" ); pw=""
export RESTIC_PASSWORD_FILE="$WORK/pw"
echo "The copies on the stick:"
"$RESTIC" -r "$REPO" snapshots --tag nightly
mkdir -p "$TARGET"
"$RESTIC" -r "$REPO" restore "$SNAPSHOT:/C/ProgramData/kit-backup/mirror" --target "$TARGET"
unset RESTIC_PASSWORD_FILE
echo "Restored into $TARGET (postgres and longhorn)."

if [ -n "$UPLOAD" ]; then
  RCLONE="$(tool rclone "$RCLONE")"
  IFS= read -rsp "Garage access key ID: " kid; echo
  IFS= read -rsp "Garage secret key: " ksec; echo
  export RCLONE_CONFIG_GARAGE_TYPE=s3 RCLONE_CONFIG_GARAGE_PROVIDER=Other RCLONE_CONFIG_GARAGE_REGION=garage \
    RCLONE_CONFIG_GARAGE_FORCE_PATH_STYLE=true RCLONE_CONFIG_GARAGE_ENDPOINT="$UPLOAD" \
    RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID="$kid" RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY="$ksec"
  kid=""; ksec=""
  for b in postgres longhorn; do "$RCLONE" copy "$TARGET/$b" "garage:$b"; done
  echo "Copied postgres and longhorn to $UPLOAD."
fi
'@
$script:KbData['pins.psd1'] = @'
# Versions and digests for every download the bootstrap makes. Change by PR only.
# Each pin: Url, Sha256 (64 hex, lower case) and Source (where the digest was read). Every value below was checked
# by downloading the file and hashing it, 2026-11-25. Constants only: build.ps1 embeds this file, and the
# bootstrap reads it through the parser, so nothing here runs.
@{
    K3sVersion   = 'v1.37.2+k3s1'      # deploy/images/pins.env K3S_VERSION
    UbuntuSerial = 'release-20261017'  # deploy/images/pins.env UBUNTU_SERIAL
    KubectlVersion = 'v1.37.2'
    McpVersion   = 'v0.1.3'
    FluxVersion  = 'v2.10.1'           # deploy/images/pins.env FLUX_VERSION
    CiliumVersion = 'v1.20.5'          # deploy/images/pins.env CILIUM_VERSION
    # GitHub's SSH host keys, for the temperament deploy key's known_hosts (no trust on first use). From
    # https://api.github.com/meta (ssh_keys), 2026-12-06.
    GitHubKnownHosts = @(
        'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl'
        'github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg='
        'github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk='
    )
    # v0.1.3 takes no runtime flags, only TOML through --config. The bootstrap's
    # k8s-<target>.toml sets exactly these keys, in this order.
    McpConfig    = @{
        Keys   = @('kubeconfig', 'cluster_provider_strategy')
        Source = 'github.com/containers/kubernetes-mcp-server docs/configuration-changes.md at v0.1.3: --kubeconfig is kubeconfig, --disable-multi-cluster is cluster_provider_strategy = "disabled"'
    }
    Pins         = @{
        # The cloud image: its hash is read from Ubuntu's SHA256SUMS for the serial at run time and must equal this.
        ubuntu = @{
            Url     = 'https://cloud-images.ubuntu.com/releases/noble/release-20261017/ubuntu-24.04-server-cloudimg-amd64.img'
            SumsUrl = 'https://cloud-images.ubuntu.com/releases/noble/release-20261017/SHA256SUMS'
            Sha256  = '04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94'
            Source  = 'cloud-images.ubuntu.com/releases/noble/release-20261017/SHA256SUMS'
        }
        k3s = @{
            Url    = 'https://github.com/k3s-io/k3s/releases/download/v1.37.2%2Bk3s1/k3s'
            Sha256 = '265b3ee6a3198ef14033c63ef46cbb32370d83795199fb6d1b01f21575eddbda'
            Source = 'deploy/images/pins.env K3S_SHA256; the release sha256sum-amd64.txt'
        }
        'k3s-install' = @{
            Url    = 'https://raw.githubusercontent.com/k3s-io/k3s/f6973cb850e9b245585363d15bde80904ac862fd/install.sh'
            Sha256 = 'ed01f89fd977bf20ac1516bbebf8370bf3ddbaa55dac8aba610956a4c78cc00b'
            Source = 'computed from install.sh at f6973cb, the commit of tag v1.37.2+k3s1 (no published digest)'
        }
        kubectl = @{
            Url    = 'https://dl.k8s.io/release/v1.37.2/bin/windows/amd64/kubectl.exe'
            Sha256 = '1691938f7de0e931969f9968c3601cf32d6b0d573573afb4ce471f3d28f51984'
            Source = 'dl.k8s.io/release/v1.37.2/bin/windows/amd64/kubectl.exe.sha256'
        }
        # qemu-img.exe and only the DLLs it needs, repackaged as a zip from QEMU for Windows' official installer.
        # Its files were checked byte for byte against that installer.
        'qemu-img' = @{
            Url    = 'https://github.com/fdcastel/qemu-img-windows-x64/releases/download/v10.0.0/qemu-img-windows-x64-v10.0.0.zip'
            Sha256 = 'f4480d045ead1eda30d775f711e83dac9f36cfe2183f193e775145f86763dd84'
            Source = 'GitHub release asset digest, github.com/fdcastel/qemu-img-windows-x64/releases/tag/v10.0.0; built from qemu.weilnetz.de/w64/2025/qemu-w64-setup-20250422.exe'
        }
        'kubernetes-mcp-server' = @{
            Url    = 'https://github.com/containers/kubernetes-mcp-server/releases/download/v0.1.3/kubernetes-mcp-server-windows-amd64.exe'
            Sha256 = '037f0d2dacfaabe8712aec445dc09a0a48cf98c1fb584fd5ea33f5f469e5d773'
            Source = 'GitHub release v0.1.3 asset digest (the release has no checksum file)'
        }
        # Flux's install manifest; the same bytes are vendored in public/continuo/infrastructure/flux/src/install.yaml.
        'flux-install' = @{
            Url    = 'https://github.com/fluxcd/flux2/releases/download/v2.10.1/install.yaml'
            Sha256 = '4db2fb9ce179622327d3a9a36a765bbfc0329fd50690e8d37da7dd0918b09392'
            Source = 'deploy/images/pins.env FLUX_INSTALL_SHA256; checked by downloading it, 2026-12-06'
        }
        # Cilium, the cluster's network: the chart rendered once into continuo (infrastructure/cilium, its values.yaml and
        # tests/render.sh). The paste puts it in the seed and the VM applies it. The tag is made at publish time, so the
        # Url is main and the hash is the pin; an upgrade changes the file and this pin in one PR.
        'cilium-install' = @{
            Url    = 'https://raw.githubusercontent.com/JeffBasso/continuo/main/infrastructure/cilium/src/install.yaml'
            Sha256 = 'b23892c50fe7ca59f48067467db3268891849b2ad532b01a2c70786c4fc12e34'
            Source = 'deploy/images/pins.env CILIUM_INSTALL_SHA256; Cilium 1.20.5 rendered in CI (cilium-ci.yml), vendored in public/continuo/infrastructure/cilium/src, 2026-12-10'
        }
        # The 1Password CLI, only for a paste with -Temperament. ExeSha256 is op.exe inside the zip.
        op = @{
            Url       = 'https://cache.agilebits.com/dist/1P/op2/pkg/v2.43.0/op_windows_amd64_v2.43.0.zip'
            Sha256    = 'f78e23d281b818f10420cc8380a0e8991f51e746f8e06e1f992ef9b296abc12b'
            ExeSha256 = '90a3f6b0f668691bc5b9d7750fdf5e885cafff729e6a5409b8f5bb6ed27fc5db'
            Source    = 'computed by downloading it, 2026-12-06 (1Password publishes no digest); op.exe is Authenticode-signed by AgileBits'
        }
        # The USB stick backups on the Hyper-V PC. The same versions and digests as the Proxmox host script's
        # (host/proxmox/claude-proxmox-setup.sh, kb_stick_tools and RESTIC_PIN_*/RCLONE_PIN_*); a test checks they match.
        # restic-windows and rclone-windows run the PC's nightly job; all eight go onto the stick's tools\.
        'restic-windows' = @{
            Url    = 'https://github.com/restic/restic/releases/download/v0.20.0/restic_0.20.0_windows_amd64.zip'
            Sha256 = 'bba9061c3dce081701ab353ec8cb73a78be73b71a538aad560f2d1067602b7fe'
            Source = 'host/proxmox/claude-proxmox-setup.sh kb_stick_tools'
        }
        'rclone-windows' = @{
            Url    = 'https://github.com/rclone/rclone/releases/download/v1.76.1/rclone-v1.76.1-windows-amd64.zip'
            Sha256 = 'dd427474e0cdb8bf1461c742340c893f153ec7bede92e5c1c80659248ec1dfa8'
            Source = 'host/proxmox/claude-proxmox-setup.sh kb_stick_tools'
        }
        'stick-restic-linux' = @{
            Url    = 'https://github.com/restic/restic/releases/download/v0.20.0/restic_0.20.0_linux_amd64.bz2'
            Sha256 = '0ccd9fa7885074a24603b051e01bf9bd8b5e45d6a1791e9d9887e9e9372107f7'
            Source = 'host/proxmox/claude-proxmox-setup.sh RESTIC_PIN_LINUX_SHA'
        }
        'stick-restic-darwin-arm64' = @{
            Url    = 'https://github.com/restic/restic/releases/download/v0.20.0/restic_0.20.0_darwin_arm64.bz2'
            Sha256 = '0962c515acd9fb6937a658e9d8505200f72a6a0c6a2d334c0290b8002377dfb7'
            Source = 'host/proxmox/claude-proxmox-setup.sh kb_stick_tools'
        }
        'stick-restic-darwin-amd64' = @{
            Url    = 'https://github.com/restic/restic/releases/download/v0.20.0/restic_0.20.0_darwin_amd64.bz2'
            Sha256 = '21f0070ef2bc6f3da2e33c070628e3e026e5237ba5fcddb1f9e0e8cabdd809d5'
            Source = 'host/proxmox/claude-proxmox-setup.sh kb_stick_tools'
        }
        'stick-rclone-linux' = @{
            Url    = 'https://github.com/rclone/rclone/releases/download/v1.76.1/rclone-v1.76.1-linux-amd64.zip'
            Sha256 = '76e009a1d5d9325eeec3f9e0f6140c48f7b06a8cc66cec4d8ce8f1024ffa6c31'
            Source = 'host/proxmox/claude-proxmox-setup.sh RCLONE_PIN_LINUX_SHA'
        }
        'stick-rclone-osx-arm64' = @{
            Url    = 'https://github.com/rclone/rclone/releases/download/v1.76.1/rclone-v1.76.1-osx-arm64.zip'
            Sha256 = 'f8a11796fca19cf93e8f2ea9975c63ce976b48975af3f3ccf734441479eac292'
            Source = 'host/proxmox/claude-proxmox-setup.sh kb_stick_tools'
        }
        'stick-rclone-osx-amd64' = @{
            Url    = 'https://github.com/rclone/rclone/releases/download/v1.76.1/rclone-v1.76.1-osx-amd64.zip'
            Sha256 = 'e87e6578a46f1f4fc6c47f06cc998b738c6ef4499ead8409f1a85fef63386213'
            Source = 'host/proxmox/claude-proxmox-setup.sh kb_stick_tools'
        }
    }
    ResticVersion = '0.20.0'
    RcloneVersion = '1.76.1'
}
'@

# ---- src/01-Output.ps1 ----
# Output, the log, secret scrubbing, the data files and the paths.
# Every line goes through Write-KbLine: the console, $script:KbLines (the run's own transcript) and the log, each
# with every registered secret replaced by ***.

$ProgressPreference = 'SilentlyContinue'   # 5.1's progress bar slows a large Invoke-WebRequest to a crawl
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }

if ($null -eq $script:KbLines) { $script:KbLines = New-Object System.Collections.Generic.List[string] }
if ($null -eq $script:KbSecrets) { $script:KbSecrets = New-Object System.Collections.Generic.List[string] }
if ($null -eq $script:KbLogPath) { $script:KbLogPath = '' }
if (-not $script:KbSourceRoot -and $PSScriptRoot) { $script:KbSourceRoot = Split-Path -Parent $PSScriptRoot }

# Every path the bootstrap uses, from the environment at the time of the call (tests point them at TestDrive).
function Get-KbPaths {
    $root = Join-Path $env:LOCALAPPDATA 'pcb-kit\bootstrap'
    return @{
        Root   = $root
        Cache  = Join-Path $root 'cache'
        State  = Join-Path $root 'state'
        Log    = Join-Path $root 'kit-bootstrap.log'
        Bin    = Join-Path $env:LOCALAPPDATA 'pcb-kit\bin'
        SshKey = Join-Path $env:USERPROFILE '.ssh\pcb-kit-bootstrap'
        Kube   = Join-Path $env:USERPROFILE '.kube'
        # The kit's own ssh_config and known_hosts, and the Hyper-V VMs' folders.
        SshConfig  = Join-Path $root 'ssh_config'
        KnownHosts = Join-Path $root 'known_hosts'
        VmRoot     = Join-Path $env:ProgramData 'pcb-kit\bootstrap\vms'
        # Disks that outlive their VM: Longhorn's. -Remove keeps a kept VM's; -Remove -RemoveData deletes it.
        Data       = Join-Path $env:ProgramData 'pcb-kit\bootstrap\data'
    }
}

function Register-KbSecret([string]$Value) {
    if ($Value -and -not $script:KbSecrets.Contains($Value)) { $script:KbSecrets.Add($Value) }
}

function Hide-KbSecret([string]$Text) {
    if (-not $Text) { return $Text }
    # Longest first, so a secret that contains another is hidden whole.
    foreach ($s in @($script:KbSecrets | Sort-Object Length -Descending)) {
        $Text = $Text.Replace($s, '***')
    }
    return $Text
}

function Write-KbLine([ValidateSet('ok', 'warn', 'fail', 'info')][string]$Kind, [string]$Text) {
    $glyph = switch ($Kind) { 'ok' { [string][char]0x2714 } 'warn' { '!' } 'fail' { [string][char]0x2716 } default { '-' } }
    $line = $glyph + ' ' + (Hide-KbSecret $Text)
    $script:KbLines.Add($line)
    $color = switch ($Kind) { 'ok' { 'Green' } 'warn' { 'Yellow' } 'fail' { 'Red' } default { 'Gray' } }
    Write-Host $line -ForegroundColor $color
    if ($script:KbLogPath) {
        try {
            $dir = Split-Path -Parent $script:KbLogPath
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $stamp = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ss')
            [IO.File]::AppendAllText($script:KbLogPath, "$stamp $line`r`n", (New-Object Text.UTF8Encoding $false))
        } catch { }
    }
}

# The text of a data file (defaults.psd1, pins.psd1, later cloud-init templates): embedded in the built file
# as $script:KbData, read from bootstrap\ when running from source.
function Get-KbDataText([string]$Name) {
    if ($script:KbData -and $script:KbData.ContainsKey($Name)) { return [string]$script:KbData[$Name] }
    if ($script:KbBuilt -or -not $script:KbSourceRoot) { throw "data file $Name is not in this build" }
    $p = Join-Path $script:KbSourceRoot ($Name -replace '/', '\')
    if ($Name -like 'collector/*') { $p = Join-Path (Split-Path -Parent $script:KbSourceRoot) ('public\continuo\infrastructure\collector\src\' + ($Name.Substring(10) -replace '/', '\')) }
    if (-not (Test-Path -LiteralPath $p)) { throw "data file $Name not found at $p" }
    return [IO.File]::ReadAllText($p)
}

# A .psd1's hashtable, through the parser: constants only, nothing in it runs (no Import-PowerShellDataFile).
function ConvertFrom-KbPsd1([string]$Text, [string]$Name = 'data') {
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
    if ($errors -and $errors.Count) { throw "$Name does not parse: $($errors[0].Message)" }
    $h = $ast.Find({ param($n) $n -is [Management.Automation.Language.HashtableAst] }, $false)
    if (-not $h) { throw "$Name holds no hashtable" }
    try { return $h.SafeGetValue() } catch { throw "$Name holds something other than constants: $($_.Exception.Message)" }
}

# ---- src/02-Steps.ps1 ----
# Check-first steps and the two-phase runner.
# A step's Check returns 'done', 'todo', or @{ State = 'unknown'|'pending'|'skipped'; Reason = '...' }. It only looks.
# skipped (for example: no Claude Desktop on this PC) prints a ! line with the reason, runs no Do and counts as done.
# Cluster phase, in order: unknown stops the run; a todo runs Do, then Check again, which must say done.
# -Extra: the cluster works without this step, so a problem in it counts as a failure but stops nothing.
# MCP phase, only after every cluster step is done: every step runs; unknown or pending counts as a failure,
# and the summary says MCP pending with the reason. Failed is the exit code.

if ($null -eq $script:KbTargets) { $script:KbTargets = @{} }

function New-KbStep {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('cluster', 'mcp')][string]$Phase,
        [Parameter(Mandatory)][scriptblock]$Check,
        [Parameter(Mandatory)][scriptblock]$Do,
        [switch]$Restart,
        [switch]$Extra
    )
    return [pscustomobject]@{ Name = $Name; Phase = $Phase; Check = $Check; Do = $Do; Restart = [bool]$Restart; Extra = [bool]$Extra }
}

function New-KbUnknown([string]$Reason) { return @{ State = 'unknown'; Reason = $Reason } }

# A Check's result as @{ State; Reason }. A Check that throws, or returns anything else, is unknown.
function Get-KbCheckState($Step) {
    try {
        $r = @(& $Step.Check)
    } catch {
        return @{ State = 'unknown'; Reason = (Hide-KbSecret $_.Exception.Message) }
    }
    $v = if ($r.Count -eq 1) { $r[0] } else { $null }
    if ($v -is [string] -and $v -in 'done', 'todo') { return @{ State = $v; Reason = '' } }
    if ($v -is [hashtable] -and $v.State -in 'unknown', 'pending', 'skipped') {
        $reason = if ($v.Reason) { [string]$v.Reason } else { "$($v.State), no reason given" }
        return @{ State = [string]$v.State; Reason = $reason }
    }
    return @{ State = 'unknown'; Reason = 'its check gave no done, todo or unknown' }
}

function Invoke-KbSteps {
    param([object[]]$Steps = @(), [switch]$WhatIf)
    $res = @{ Done = 0; Changed = 0; Failed = 0; Restart = $false; Cluster = 'not ready'; Mcp = 'pending'; McpReason = '' }
    $cluster = @($Steps | Where-Object { $_.Phase -eq 'cluster' })
    $mcp = @($Steps | Where-Object { $_.Phase -eq 'mcp' })

    $clusterOk = $true
    foreach ($s in $cluster) {
        $c = Get-KbCheckState $s
        if ($c.State -eq 'done') { Write-KbLine ok "$($s.Name): already done"; $res.Done++; continue }
        if ($c.State -eq 'skipped') { Write-KbLine warn "$($s.Name): $($c.Reason)"; $res.Done++; continue }
        if ($WhatIf) {
            $clusterOk = $false
            if ($c.State -eq 'todo') {
                $then = if ($s.Restart) { ' (then restart)' } else { '' }
                Write-KbLine info "$($s.Name): would run$then"
            } else { Write-KbLine warn "$($s.Name): $($c.Reason)" }
            continue
        }
        if ($c.State -ne 'todo') { Write-KbLine fail "$($s.Name): $($c.Reason)"; $res.Failed++; if ($s.Extra) { continue }; $clusterOk = $false; break }
        try {
            & $s.Do | Out-Null
        } catch {
            Write-KbLine fail "$($s.Name): $(Hide-KbSecret $_.Exception.Message)"; $res.Failed++; if ($s.Extra) { continue }; $clusterOk = $false; break
        }
        if ($s.Restart) {
            Write-KbLine ok "$($s.Name): done, a restart is needed to go on"
            $res.Changed++; $res.Restart = $true; $clusterOk = $false; break
        }
        $after = Get-KbCheckState $s
        if ($after.State -ne 'done') {
            $why = if ($after.Reason) { ": $($after.Reason)" } else { '' }
            Write-KbLine fail "$($s.Name): still $($after.State) after the change$why"; $res.Failed++; if ($s.Extra) { continue }; $clusterOk = $false; break
        }
        Write-KbLine ok "$($s.Name): done"
        $res.Changed++
    }
    if ($clusterOk -and $cluster.Count) { $res.Cluster = 'Ready' }

    $reasons = New-Object System.Collections.Generic.List[string]
    if ($res.Cluster -eq 'Ready' -or ($WhatIf -and -not $res.Failed)) {
        foreach ($s in $mcp) {
            $c = Get-KbCheckState $s
            if ($c.State -eq 'done') { Write-KbLine ok "$($s.Name): already done"; $res.Done++; continue }
            if ($c.State -eq 'skipped') { Write-KbLine warn "$($s.Name): $($c.Reason)"; $res.Done++; continue }
            if ($WhatIf) {
                if ($c.State -eq 'todo') { Write-KbLine info "$($s.Name): would run" } else { Write-KbLine warn "$($s.Name): $($c.Reason)" }
                $reasons.Add("$($s.Name) not run"); continue
            }
            if ($c.State -eq 'todo') {
                $err = ''
                try { & $s.Do | Out-Null } catch { $err = Hide-KbSecret $_.Exception.Message }
                if (-not $err) {
                    $after = Get-KbCheckState $s
                    if ($after.State -eq 'done') { Write-KbLine ok "$($s.Name): done"; $res.Changed++; continue }
                    $c = if ($after.State -eq 'todo') { @{ State = 'pending'; Reason = 'still todo after the change' } } else { $after }
                } else { $c = @{ State = 'pending'; Reason = $err } }
            }
            Write-KbLine fail "$($s.Name): $($c.Reason)"
            $res.Failed++; $reasons.Add($c.Reason)
        }
        if (-not $reasons.Count -and -not $WhatIf) { $res.Mcp = 'ok' }
    } else {
        $reasons.Add('the cluster is not ready')
    }
    if ($reasons.Count) { $res.McpReason = ($reasons -join '; ') }

    $mcpText = if ($res.Mcp -eq 'ok') { 'ok' } else { "pending ($($res.McpReason))" }
    $kind = if ($res.Failed) { 'fail' } elseif ($WhatIf -or $res.Restart) { 'info' } else { 'ok' }
    $what = if ($WhatIf) { 'WhatIf: ' } else { '' }
    Write-KbLine $kind ("{0}{1} already done, {2} changed, {3} failed; cluster: {4}; MCP: {5}" -f $what, $res.Done, $res.Changed, $res.Failed, $res.Cluster, $mcpText)
    return $res
}

# The dispatch table: each target file adds $script:KbTargets['<target>'] = { param($Config) <steps> }.
function Get-KbTargetSteps([string]$Target, [hashtable]$Config) {
    if (-not $script:KbTargets.ContainsKey($Target)) { return @() }
    return @(& $script:KbTargets[$Target] $Config)
}

# ---- src/03-Download.ps1 ----
# Config, pins and checked downloads.
# A download goes to <name>.part, is hashed, and only a matching file is moved into place. A mismatch deletes it
# and stops; a cached file with the right hash is used as is; anything else under the name is fetched again.

function Get-KbConfig([hashtable]$Overrides = @{}) {
    $c = ConvertFrom-KbPsd1 (Get-KbDataText 'defaults.psd1') 'defaults.psd1'
    foreach ($k in @($Overrides.Keys)) {
        $v = $Overrides[$k]
        if ($null -eq $v) { continue }
        $known = @($c.Keys | Where-Object { $_ -ieq $k })
        if (-not $known.Count) { throw "unknown setting $k (known: $((@($c.Keys) | Sort-Object) -join ', '))" }
        $c[$known[0]] = $v
    }
    return $c
}

function Get-KbPinData { return (ConvertFrom-KbPsd1 (Get-KbDataText 'pins.psd1') 'pins.psd1') }

function Get-KbPins { return (Get-KbPinData).Pins }

function Get-KbSha256([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($Path)
    try { return (-join ($sha.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') })) } finally { $fs.Dispose(); $sha.Dispose() }
}

# A URL for messages: scheme, host and path, never the query (a signed URL's query is a credential).
function Get-KbShownUrl([string]$Url) {
    try { $u = [Uri]$Url; return $u.GetLeftPart([UriPartial]::Path) } catch { return ($Url -split '\?')[0] }
}

# The one place the bootstrap touches the network, so tests can stand in for it.
function Invoke-KbWebRequest([string]$Url, [string]$OutFile) {
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $OutFile
}

function Save-KbDownload {
    param([Parameter(Mandatory)][hashtable]$Pin, [Parameter(Mandatory)][string]$Name, [string]$Directory)
    if (-not $Directory) { $Directory = (Get-KbPaths).Cache }
    if (-not (Test-Path -LiteralPath $Directory)) { New-Item -ItemType Directory -Force -Path $Directory | Out-Null }
    $want = ([string]$Pin.Sha256).ToLowerInvariant()
    if ($want -notmatch '^[0-9a-f]{64}$') { throw "${Name}: the pin has no sha256" }
    $final = Join-Path $Directory $Name
    $part = "$final.part"
    if (Test-Path -LiteralPath $final) {
        if ((Get-KbSha256 $final) -eq $want) { return $final }
        Remove-Item -LiteralPath $final -Force
    }
    if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }
    $shown = Get-KbShownUrl $Pin.Url
    try {
        Invoke-KbWebRequest -Url $Pin.Url -OutFile $part
    } catch {
        if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }
        $why = ([string]$_.Exception.Message).Replace([string]$Pin.Url, $shown)
        throw "${Name}: download from $shown failed: $why"
    }
    $got = Get-KbSha256 $part
    if ($got -ne $want) {
        Remove-Item -LiteralPath $part -Force
        throw "${Name}: sha256 mismatch from $shown (expected $want, got $got); the file was deleted"
    }
    Move-Item -LiteralPath $part -Destination $final -Force
    return $final
}

# Ubuntu's cloud image at the pinned serial: the serial's SHA256SUMS line for the image's name must equal the pin,
# and the download must match both.
function Get-KbUbuntuImage {
    $pin = (Get-KbPins).ubuntu
    $name = Split-Path -Leaf ([Uri]$pin.Url).AbsolutePath
    $cache = (Get-KbPaths).Cache
    if (-not (Test-Path -LiteralPath $cache)) { New-Item -ItemType Directory -Force -Path $cache | Out-Null }
    $sumsFile = Join-Path $cache 'ubuntu-SHA256SUMS'
    try { Invoke-KbWebRequest -Url $pin.SumsUrl -OutFile $sumsFile } catch { throw "Ubuntu SHA256SUMS: download from $(Get-KbShownUrl $pin.SumsUrl) failed: $($_.Exception.Message)" }
    $line = @([IO.File]::ReadAllLines($sumsFile) | Where-Object { $_ -match ('^([0-9a-fA-F]{64}) [ *]' + [regex]::Escape($name) + '$') })
    Remove-Item -LiteralPath $sumsFile -Force
    if (-not $line.Count) { throw "Ubuntu SHA256SUMS ($(Get-KbShownUrl $pin.SumsUrl)) has no line for $name" }
    $published = ($line[0].Substring(0, 64)).ToLowerInvariant()
    if ($published -ne ([string]$pin.Sha256).ToLowerInvariant()) {
        throw "Ubuntu SHA256SUMS says $published for $name, but the pin says $($pin.Sha256); nothing downloaded"
    }
    return (Save-KbDownload -Pin $pin -Name $name)
}

# ---- src/04-Local.ps1 ----
# Local helpers on the PC: the owner-only ACL, Credential
# Manager, the SSH key, the user PATH and KUBECONFIG, run records, and the GitHub sign-in hook.

# Inheritance off, every other rule gone, full control for the current user's SID only. .NET, not icacls, so the
# path never goes through a command line (a profile path can hold spaces or non-ASCII).
function Set-KbOwnerOnlyAcl([string]$Path) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $acl = New-Object Security.AccessControl.DirectorySecurity
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')
    } elseif (Test-Path -LiteralPath $Path -PathType Leaf) {
        $acl = New-Object Security.AccessControl.FileSecurity
        $rule = New-Object Security.AccessControl.FileSystemAccessRule($sid, 'FullControl', 'Allow')
    } else { throw "Set-KbOwnerOnlyAcl: $Path does not exist" }
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule($rule)
    if ($acl -is [Security.AccessControl.DirectorySecurity]) { [IO.Directory]::SetAccessControl($Path, $acl) } else { [IO.File]::SetAccessControl($Path, $acl) }
}

# $true when the folder gives $Sid an Allow rule with Modify on itself and, inherited, on every folder and file in it
# (the Hyper-V VMs' folder, so a run without UAC can remove a VM's files an elevated run made).
function Test-KbFolderModify([string]$Path, [string]$Sid) {
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return $false }
    $need = [Security.AccessControl.FileSystemRights]::Modify
    $inherit = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $rules = (Get-Acl -LiteralPath $Path).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])
    foreach ($r in $rules) {
        if ($r.IdentityReference.Value -ne $Sid -or $r.AccessControlType -ne 'Allow') { continue }
        if (($r.FileSystemRights -band $need) -ne $need -or ($r.InheritanceFlags -band $inherit) -ne $inherit) { continue }
        if ($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly) { continue }
        return $true
    }
    return $false
}

# ---- Credential Manager: generic credentials through CredWriteW / CredReadW (never cmdkey: it can't read a
# secret back, and it would put the secret on a command line).
function Initialize-KbCred {
    if ('KbCredNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
public static class KbCredNative {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL {
        public int Flags; public int Type; public string TargetName; public string Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public int CredentialBlobSize; public IntPtr CredentialBlob; public int Persist;
        public int AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
    }
    [DllImport("advapi32.dll", EntryPoint = "CredWriteW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredWrite(ref CREDENTIAL credential, int flags);
    [DllImport("advapi32.dll", EntryPoint = "CredReadW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredRead(string target, int type, int flags, out IntPtr credential);
    [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool CredDelete(string target, int type, int flags);
    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr buffer);
    private const int Generic = 1, LocalMachine = 2, NotFound = 1168;

    public static void Write(string target, byte[] blob) {
        CREDENTIAL c = new CREDENTIAL();
        c.Type = Generic; c.TargetName = target; c.UserName = "pcb-kit"; c.Persist = LocalMachine;
        c.CredentialBlobSize = blob.Length;
        c.CredentialBlob = Marshal.AllocHGlobal(Math.Max(blob.Length, 1));
        try {
            Marshal.Copy(blob, 0, c.CredentialBlob, blob.Length);
            if (!CredWrite(ref c, 0)) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
        } finally {
            Marshal.Copy(new byte[blob.Length], 0, c.CredentialBlob, blob.Length);
            Marshal.FreeHGlobal(c.CredentialBlob);
        }
    }
    public static byte[] Read(string target) {
        IntPtr p;
        if (!CredRead(target, Generic, 0, out p)) {
            int e = Marshal.GetLastWin32Error();
            if (e == NotFound) { return null; }
            throw new Win32Exception(e);
        }
        try {
            CREDENTIAL c = (CREDENTIAL)Marshal.PtrToStructure(p, typeof(CREDENTIAL));
            byte[] b = new byte[c.CredentialBlobSize];
            if (b.Length > 0) { Marshal.Copy(c.CredentialBlob, b, 0, b.Length); }
            return b;
        } finally { CredFree(p); }
    }
    public static void Delete(string target) {
        if (!CredDelete(target, Generic, 0)) {
            int e = Marshal.GetLastWin32Error();
            if (e != NotFound) { throw new Win32Exception(e); }
        }
    }
}
'@
}

function Invoke-KbCredWrite([string]$Target, [byte[]]$Blob) { Initialize-KbCred; [KbCredNative]::Write($Target, $Blob) }
function Invoke-KbCredRead([string]$Target) { Initialize-KbCred; return [KbCredNative]::Read($Target) }
function Invoke-KbCredDelete([string]$Target) { Initialize-KbCred; [KbCredNative]::Delete($Target) }

function Assert-KbCredTarget([string]$Target) {
    if ($Target -notmatch '^pcb-kit/[a-z0-9-]+/[A-Za-z0-9._-]+$') { throw "Credential Manager target $Target is not pcb-kit/<target>/<name>" }
}

function Set-KbSecret([string]$Target, [securestring]$Value) {
    Assert-KbCredTarget $Target
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Value)
    $blob = New-Object byte[] ($Value.Length * 2)
    try {
        [Runtime.InteropServices.Marshal]::Copy($bstr, $blob, 0, $blob.Length)
        Invoke-KbCredWrite -Target $Target -Blob $blob
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        [Array]::Clear($blob, 0, $blob.Length)
    }
}

function Get-KbSecret([string]$Target) {
    Assert-KbCredTarget $Target
    $blob = Invoke-KbCredRead -Target $Target
    if ($null -eq $blob) { return $null }
    $s = New-Object Security.SecureString
    try {
        for ($i = 0; $i + 1 -lt $blob.Length; $i += 2) { $s.AppendChar([char]([int]$blob[$i] -bor ([int]$blob[$i + 1] -shl 8))) }
    } finally { [Array]::Clear($blob, 0, $blob.Length) }
    $s.MakeReadOnly()
    return $s
}

# ---- The SSH key: ed25519 from the built-in ssh-keygen, no passphrase, owner-only.
function Invoke-KbSshKeygen([string]$Path) {
    # '""' is how 5.1 passes an empty argument (a bare "" is dropped): -N with an empty passphrase.
    & ssh-keygen.exe -q -t ed25519 -N '""' -C pcb-kit-bootstrap -f $Path
    if ($LASTEXITCODE) { throw "ssh-keygen failed (exit $LASTEXITCODE)" }
}

function New-KbSshKey {
    $priv = (Get-KbPaths).SshKey
    $pub = "$priv.pub"
    $made = $false
    if (-not ((Test-Path -LiteralPath $priv) -and (Test-Path -LiteralPath $pub))) {
        foreach ($p in $priv, $pub) { if (Test-Path -LiteralPath $p) { throw "SSH key: $p exists without its pair; move it away and run again" } }
        $dir = Split-Path -Parent $priv
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Invoke-KbSshKeygen -Path $priv
        $made = $true
    }
    if ($made) { Set-KbOwnerOnlyAcl -Path $priv }
    return @{ Private = $priv; PublicPath = $pub; Public = ([IO.File]::ReadAllText($pub)).Trim() }
}

# ---- The user's environment (wrapped so tests never touch the real one).
function Get-KbUserEnv([string]$Name) { return [Environment]::GetEnvironmentVariable($Name, 'User') }
function Set-KbUserEnv([string]$Name, [string]$Value) { [Environment]::SetEnvironmentVariable($Name, $Value, 'User') }

# Adds $Dir to the user PATH (and this process's) once; $true when it was added.
function Add-KbUserPath([string]$Dir) {
    $norm = { param($p) $p.Trim().TrimEnd('\') }
    $want = & $norm $Dir
    if (@(($env:Path -split ';') | Where-Object { $_ -and (& $norm $_) -ieq $want }).Count -eq 0) { $env:Path = ($env:Path.TrimEnd(';') + ';' + $want) }
    $cur = [string](Get-KbUserEnv -Name 'Path')
    $parts = @($cur -split ';' | Where-Object { $_ })
    if (@($parts | Where-Object { (& $norm $_) -ieq $want }).Count) { return $false }
    Set-KbUserEnv -Name 'Path' -Value ((@($parts) + $want) -join ';')
    return $true
}

# The user's KUBECONFIG: what was there (or ~/.kube/config when it was unset), then every pcb-kit-*.yaml.
# $true when it changed.
function Set-KbUserKubeconfig {
    $kube = (Get-KbPaths).Kube
    $ours = @()
    if (Test-Path -LiteralPath $kube) { $ours = @(Get-ChildItem -LiteralPath $kube -Filter 'pcb-kit-*.yaml' -File | Sort-Object Name | ForEach-Object FullName) }
    if (-not $ours.Count) { return $false }
    $cur = [string](Get-KbUserEnv -Name 'KUBECONFIG')
    if ($cur) {
        $keep = @($cur -split ';' | Where-Object { $_ -and -not ((Split-Path -Leaf $_) -like 'pcb-kit-*.yaml' -and (Split-Path -Parent $_) -ieq $kube) })
    } else {
        $default = Join-Path $kube 'config'
        $keep = @(if (Test-Path -LiteralPath $default) { $default })
    }
    $new = (@($keep) + $ours) -join ';'
    $env:KUBECONFIG = $new
    if ($new -eq $cur) { return $false }
    Set-KbUserEnv -Name 'KUBECONFIG' -Value $new
    return $true
}

# ---- Run records: what this install made, so it never touches anything else.
# { RunId; Target; Host; VmName; VmId; Created; HostChanges = @() } at state\<target>-<host>.json. A record with a
# RecordName (one per Proxmox VM, plus the host's) is state\<target>-<host>-<name>.json, or
# state\<target>-<host>.host.json for the name '.host'.
function New-KbRunId { return [guid]::NewGuid().ToString() }

function Get-KbRunRecordPath([string]$Target, [string]$HostName, [string]$Name = '') {
    $safe = $HostName -replace '[^A-Za-z0-9._-]', '_'
    if ($Name -eq '.host') { return (Join-Path (Get-KbPaths).State "$Target-$safe.host.json") }
    if ($Name) { return (Join-Path (Get-KbPaths).State ("$Target-$safe-" + ($Name -replace '[^A-Za-z0-9._-]', '_') + '.json')) }
    return (Join-Path (Get-KbPaths).State "$Target-$safe.json")
}

function ConvertTo-KbHashtable($Object) {
    if ($Object -is [Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $Object.PSObject.Properties) { $h[$p.Name] = ConvertTo-KbHashtable $p.Value }
        return $h
    }
    if ($Object -is [Array]) { return , @($Object | ForEach-Object { ConvertTo-KbHashtable $_ }) }
    return $Object
}

function Get-KbRunRecord([string]$Target, [string]$HostName, [string]$Name = '') {
    $p = Get-KbRunRecordPath $Target $HostName $Name
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try {
        $o = [IO.File]::ReadAllText($p) | ConvertFrom-Json
        if (-not $o -or -not $o.RunId -or -not $o.Target) { throw 'it has no RunId or Target' }
        $h = ConvertTo-KbHashtable $o
        $h.HostChanges = @($h.HostChanges | Where-Object { $null -ne $_ })
        return $h
    } catch {
        throw "run record $p is unreadable ($($_.Exception.Message)); it is left as it is"
    }
}

function Save-KbRunRecord([hashtable]$Record) {
    foreach ($k in 'RunId', 'Target', 'Host') { if (-not $Record[$k]) { throw "a run record needs $k" } }
    $p = Get-KbRunRecordPath $Record.Target $Record.Host ([string]$Record.RecordName)
    if (Test-Path -LiteralPath $p) { $null = Get-KbRunRecord $Record.Target $Record.Host ([string]$Record.RecordName) }   # throws on a corrupt one
    $dir = Split-Path -Parent $p
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $out = @{}
    foreach ($k in $Record.Keys) { $out[$k] = $Record[$k] }
    $out.HostChanges = @($Record.HostChanges | Where-Object { $null -ne $_ })
    $tmp = "$p.tmp"
    [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $out -Depth 6), (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath $tmp -Destination $p -Force
}

# ---- GitHub sign-in: the hook for the platform install (no step calls it in this phase).
function Invoke-KbGh([string[]]$ArgumentList, [switch]$Interactive) {
    $null = Get-Command gh -CommandType Application -ErrorAction Stop
    if ($Interactive) {
        & gh @ArgumentList
        return @{ Exit = $LASTEXITCODE; Out = '' }
    }
    $out = & gh @ArgumentList 2>&1 | Out-String
    return @{ Exit = $LASTEXITCODE; Out = $out }
}

function Connect-KbGitHub {
    try {
        if ((Invoke-KbGh -ArgumentList @('auth', 'status', '--hostname', 'github.com')).Exit -eq 0) { return 'done' }
        $null = Invoke-KbGh -ArgumentList @('auth', 'login', '--web', '--hostname', 'github.com', '--git-protocol', 'https') -Interactive
        if ((Invoke-KbGh -ArgumentList @('auth', 'status', '--hostname', 'github.com')).Exit -eq 0) { return 'done' }
        return 'todo'
    } catch {
        Write-KbLine warn "GitHub: gh could not run ($($_.Exception.Message))"
        return 'unknown'
    }
}

# ---- src/05-Elevate.ps1 ----
# Self-elevation and the resume-after-restart task.
# Not admin: the script starts itself again through one UAC prompt, with the same arguments, and waits for it.
# A step that needs a restart registers the one logon task kit-bootstrap-resume, which runs a copy of the script
# with the same arguments plus -Resume at the highest run level (so the resume asks no UAC of its own). The run
# that finishes deletes it. A cancelled UAC leaves the task as it is and says so once.

$script:KbResumeTask = 'kit-bootstrap-resume'
$script:KbParamOrder = @('Target', 'ProxmoxHost', 'ProxmoxIp', 'Name', 'Cpu', 'MemoryGiB', 'DiskGiB', 'LonghornDiskGiB', 'Throwaway', 'Temperament', 'Environment', 'Remove', 'RemoveData', 'Uninstall', 'WhatIf', 'Resume', 'CollectorOnly', 'CollectorPc', 'DeskUpdate')

function Test-KbAdmin {
    $p = New-Object Security.Principal.WindowsPrincipal ([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# The script's bound parameters as an argument list, in param() order: switches that are on, and values.
function ConvertTo-KbArgumentList([hashtable]$Bound) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($k in $script:KbParamOrder) {
        if (-not $Bound.ContainsKey($k)) { continue }
        $v = $Bound[$k]
        if ($v -is [Management.Automation.SwitchParameter] -or $v -is [bool]) {
            if ([bool]$v) { $out.Add("-$k") }
        } elseif ($null -ne $v -and "$v" -ne '') {
            $out.Add("-$k"); $out.Add([string]$v)
        }
    }
    return , $out.ToArray()
}

# One command line for powershell.exe: a token with a space or a quote is quoted, inner quotes escaped.
function Join-KbCommandLine([string[]]$Tokens) {
    $q = foreach ($t in $Tokens) {
        if ($t -eq '' -or $t -match '[\s"]') { '"' + ($t -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"' } else { $t }
    }
    return ($q -join ' ')
}

function Get-KbSelfCommandLine([string]$ScriptPath, [string[]]$ArgumentList) {
    return (Join-KbCommandLine (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath) + @($ArgumentList)))
}

# $true when this process should stop: the elevated copy ran (its exit code is in $script:KbElevatedExit),
# or UAC was cancelled (exit 1). $false when this process is already admin and carries on.
function Invoke-KbElevated([string[]]$ArgumentList) {
    if (Test-KbAdmin) { return $false }
    $log = $script:KbLogPath
    $from = if ($log -and (Test-Path -LiteralPath $log)) { (Get-Item -LiteralPath $log).Length } else { 0 }
    Write-Host '- Asking Windows for administrator rights (UAC)'   # console only: a cancel logs one line
    try {
        $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -PassThru -ArgumentList (Get-KbSelfCommandLine $script:KbScriptPath $ArgumentList)
    } catch {
        $e = $_.Exception
        while ($e -and -not ($e -is [ComponentModel.Win32Exception])) { $e = $e.InnerException }
        $script:KbElevatedExit = 1
        if ($e -and $e.NativeErrorCode -eq 1223) {
            $script:KbLines.Clear()
            if ($ArgumentList -contains '-Resume') {
                Write-KbLine fail "UAC was cancelled; the task $script:KbResumeTask stays and tries again at the next logon"
            } else {
                Write-KbLine fail 'UAC was cancelled; nothing was changed. Run the paste again to go on'
            }
        } else {
            Write-KbLine fail "Could not start the elevated run: $($_.Exception.Message)"
        }
        return $true
    }
    $script:KbElevatedExit = [int]$p.ExitCode
    # The elevated run had its own window: show what it logged here too.
    if ($log -and (Test-Path -LiteralPath $log)) {
        $bytes = [IO.File]::ReadAllBytes($log)
        if ($bytes.Length -gt $from) {
            $text = (New-Object Text.UTF8Encoding $false).GetString($bytes, [int]$from, [int]($bytes.Length - $from))
            foreach ($l in ($text -split "`r?`n")) { if ($l) { Write-Host ($l -replace '^\S+ ', '') } }
        }
    }
    return $true
}

function Register-KbResume([string[]]$ArgumentList) {
    $root = (Get-KbPaths).Root
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Force -Path $root | Out-Null }
    # A copy the restart can't lose (the paste's copy is in %TEMP%).
    $copy = Join-Path $root 'kit-bootstrap-resume.ps1'
    if ($script:KbScriptPath -ne $copy) { Copy-Item -LiteralPath $script:KbScriptPath -Destination $copy -Force }
    $list = @($ArgumentList | Where-Object { $_ -ne '-Resume' }) + '-Resume'
    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument (Get-KbSelfCommandLine $copy $list)
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $null = Register-ScheduledTask -TaskName $script:KbResumeTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force
}

function Unregister-KbResume {
    if (Get-ScheduledTask -TaskName $script:KbResumeTask -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $script:KbResumeTask -Confirm:$false
    }
}

# ---- src/06-Seed.ps1 ----
# The cloud-init NoCloud seed and its ISO.
# New-KbSeed renders user-data (from cloud-init/user-data.tmpl, with cloud-init/bootstrap.sh.tmpl inside it as
# base64), meta-data and, for Hyper-V, a static network-config. The token and the host's private key are
# registered as secrets first, so no log line can show them. New-KbSeedIso writes the three files to an
# owner-only ISO 9660 + Joliet image with volume CIDATA through IMAPI2 (built into Windows).

# {{KEY}} -> value. Every placeholder must have a value: a leftover one would reach the VM as text.
function Expand-KbTemplate([string]$Text, [hashtable]$Values, [string]$Name = 'template') {
    $out = $Text -replace "`r`n", "`n"
    foreach ($k in $Values.Keys) { $out = $out.Replace('{{' + $k + '}}', [string]$Values[$k]) }
    $left = [regex]::Matches($out, '\{\{([A-Z0-9_]+)\}\}') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique
    if (@($left).Count) { throw "${Name}: no value for $(@($left) -join ', ')" }
    return $out
}

# A value that goes inside a single-quoted shell word or a YAML scalar must not carry a quote or a newline.
function Assert-KbPlainValue([string]$Name, [string]$Value) {
    if ($Value -match "['`"\r\n\\]") { throw "$Name holds a quote, a backslash or a newline; it can't go in the seed" }
}

function New-KbSeed {
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$PublicKey,
        [Parameter(Mandatory)][string]$Token,
        [Parameter(Mandatory)][ValidateSet('hyperv', 'proxmox')][string]$Target,
        [Parameter(Mandatory)][hashtable]$HostKey,
        [Parameter(Mandatory)][string]$RunId
    )
    Register-KbSecret $Token
    Register-KbHostKeySecret $HostKey.Private
    $pins = Get-KbPinData
    $name = [string]$Config.Name
    foreach ($v in @{ Name = $name; PublicKey = $PublicKey; Token = $Token; HostKey = $HostKey.Public; RunId = $RunId }.GetEnumerator()) {
        Assert-KbPlainValue $v.Key $v.Value
    }
    if ($name -notmatch '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$') { throw "VM name $name is not a valid host name (lower-case letters, digits and -)" }

    $sh = Expand-KbTemplate -Name 'cloud-init/bootstrap.sh.tmpl' -Text (Get-KbDataText 'cloud-init/bootstrap.sh.tmpl') -Values @{
        NAME           = $name
        K3S_VERSION    = $pins.K3sVersion
        K3S_URL        = $pins.Pins.k3s.Url
        K3S_SHA256     = $pins.Pins.k3s.Sha256
        INSTALL_URL    = $pins.Pins['k3s-install'].Url
        INSTALL_SHA256 = $pins.Pins['k3s-install'].Sha256
        CILIUM_VERSION = $pins.CiliumVersion
    }
    $cilium = [IO.File]::ReadAllBytes((Get-KbCiliumManifest))

    # The API's address goes in the certificate: Hyper-V's static one, or Proxmox's -ProxmoxIp when it is set
    # (K3s adds a DHCP address by itself, spec 5.6).
    $san = if ($Target -eq 'hyperv') { [string]$Config.Address } else { [string]$Config.ProxmoxIp }
    $sanText = if ($san) { "      tls-san:`n        - $san`n" } else { '' }
    $priv = (($HostKey.Private -replace "`r`n", "`n").Trim() -split "`n" | ForEach-Object { '    ' + $_ }) -join "`n"
    $package = if ($Target -eq 'hyperv') { 'linux-cloud-tools-virtual' } else { 'qemu-guest-agent' }

    $user = Expand-KbTemplate -Name 'cloud-init/user-data.tmpl' -Text (Get-KbDataText 'cloud-init/user-data.tmpl') -Values @{
        NAME             = $name
        PUBLIC_KEY       = $PublicKey.Trim()
        HOST_KEY_PRIVATE = $priv
        HOST_KEY_PUBLIC  = $HostKey.Public.Trim()
        GUEST_PACKAGE    = $package
        TLS_SAN          = $sanText
        TOKEN            = $Token
        BOOTSTRAP_SH_B64 = [Convert]::ToBase64String((New-Object Text.UTF8Encoding $false).GetBytes($sh))
        CILIUM_GZ_B64    = ConvertTo-KbGzipBase64 $cilium
        CILIUM_SHA256    = Get-KbBytesSha256 $cilium
    }
    $seed = @{
        'user-data' = $user
        'meta-data' = "instance-id: kit-$RunId`nlocal-hostname: $name`n"
    }
    if ($Target -eq 'hyperv') {
        $dns = (@($Config.Dns) | ForEach-Object { [string]$_ }) -join ', '
        $seed['network-config'] = @(
            'version: 2'
            'ethernets:'
            '  kit0:'
            '    match:'
            '      driver: hv_netvsc'
            '    dhcp4: false'
            '    dhcp6: false'
            "    addresses: [$($Config.Address)/$($Config.PrefixLength)]"
            '    routes:'
            "      - to: default"
            "        via: $($Config.Gateway)"
            '    nameservers:'
            "      addresses: [$dns]"
        ) -join "`n"
        $seed['network-config'] += "`n"
    }
    return $seed
}

# The Cilium manifest the seed carries: the pinned download, hash-checked (and cached) by Save-KbDownload.
function Get-KbCiliumManifest {
    return (Save-KbDownload -Pin (Get-KbPins)['cilium-install'] -Name "cilium-install-$((Get-KbPinData).CiliumVersion).yaml")
}

function ConvertTo-KbGzipBase64([byte[]]$Bytes) {
    $ms = New-Object IO.MemoryStream
    $gz = New-Object IO.Compression.GZipStream $ms, ([IO.Compression.CompressionMode]::Compress)
    $gz.Write($Bytes, 0, $Bytes.Length)
    $gz.Dispose()
    return [Convert]::ToBase64String($ms.ToArray())
}

function Get-KbBytesSha256([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return (-join ($sha.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') })) } finally { $sha.Dispose() }
}

# Each line of a private key, and the whole key, so neither can reach a log.
function Register-KbHostKeySecret([string]$Private) {
    if (-not $Private) { return }
    Register-KbSecret $Private.Trim()
    foreach ($l in ($Private -split "`r?`n")) { if ($l -and $l -notmatch '^-----') { Register-KbSecret $l.Trim() } }
}

# The VM's SSH host key, made on the PC: ssh-keygen into an owner-only folder, read back, deleted.
function New-KbHostKey([string]$Name) {
    $root = (Get-KbPaths).Root
    $dir = Join-Path $root ('hostkey-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    try {
        Set-KbOwnerOnlyAcl -Path $dir
        $f = Join-Path $dir 'key'
        $r = Invoke-KbProcess -FilePath 'ssh-keygen.exe' -ArgumentList @('-q', '-t', 'ed25519', '-N', '', '-C', "$Name-host", '-f', $f)
        if ($r.Exit -ne 0) { throw "ssh-keygen failed for the VM's host key (exit $($r.Exit)): $($r.Err)" }
        $k = @{ Private = [IO.File]::ReadAllText($f).Trim(); Public = ([IO.File]::ReadAllText("$f.pub")).Trim() }
        Register-KbHostKeySecret $k.Private
        return $k
    } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

function Initialize-KbStreamWriter {
    if ('KbStreamWriter' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public static class KbStreamWriter {
    public static void Save(object stream, string path) {
        IStream s = (IStream)stream;
        byte[] buf = new byte[1 << 16];
        IntPtr read = Marshal.AllocHGlobal(4);
        try {
            using (FileStream fs = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None)) {
                while (true) {
                    s.Read(buf, buf.Length, read);
                    int n = Marshal.ReadInt32(read);
                    if (n <= 0) { break; }
                    fs.Write(buf, 0, n);
                }
            }
        } finally { Marshal.FreeHGlobal(read); }
    }
}
'@
}

# The seed ISO: the files, LF line ends, in a staging folder that is owner-only and deleted as soon as the image
# is written. The ISO itself is owner-only; Hyper-V grants the VM its own access when the DVD is attached.
function New-KbSeedIso {
    param([Parameter(Mandatory)][hashtable]$Files, [Parameter(Mandatory)][string]$Path)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $stage = Join-Path $dir ('seed-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $stage | Out-Null
    $img = $null
    try {
        Set-KbOwnerOnlyAcl -Path $stage
        foreach ($k in $Files.Keys) {
            [IO.File]::WriteAllText((Join-Path $stage $k), ([string]$Files[$k] -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
        }
        Initialize-KbStreamWriter
        $img = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
        $img.FileSystemsToCreate = 3    # ISO 9660 + Joliet: NoCloud reads the volume label and the long names
        $img.FreeMediaBlocks = 0
        $img.VolumeName = 'CIDATA'
        $img.Root.AddTree($stage, $false)
        $result = $img.CreateResultImage()
        $tmp = "$Path.partial"
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
        [IO.File]::WriteAllBytes($tmp, [byte[]]@())
        Set-KbOwnerOnlyAcl -Path $tmp
        [KbStreamWriter]::Save($result.ImageStream, $tmp)
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    } finally {
        if ($img) { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($img) }
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()
        Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---- src/07-Cluster.ps1 ----
# Native calls, SSH to the cluster VM, the wait for K3s and the kubeconfig.
# Every native tool runs through Invoke-KbProcess: one quoted command line, stdin given, stdout and stderr read,
# so a path with a space reaches the tool whole and 5.1 never turns a tool's stderr into an error record.
# ssh always runs with -F <the kit's ssh_config>: its own key, its own known_hosts with strict checking (the VM's
# host key comes from the seed, so there is no trust on first use), and never the user's ~/.ssh/config.
# Every native call starts through Start-KbStdioProcess, so its stdin is UTF-8 with no byte-order mark.

function Wait-KbSleep([int]$Seconds) { Start-Sleep -Seconds $Seconds }

# .NET Framework makes a child's stdin writer with the console's input encoding and flushes it at once, so on a
# UTF-8 console the child's first bytes are a byte-order mark, which a JSON-RPC server refuses and a remote shell
# reads as text. The input encoding is a UTF-8 without a BOM for the start only. Used by Invoke-KbProcess and by
# the MCP pod check (30-Mcp.ps1).
function Start-KbStdioProcess([Diagnostics.ProcessStartInfo]$StartInfo) {
    $old = $null
    try { $old = [Console]::InputEncoding; [Console]::InputEncoding = New-Object Text.UTF8Encoding $false } catch { $old = $null }
    try { return [Diagnostics.Process]::Start($StartInfo) }
    finally { if ($null -ne $old) { try { [Console]::InputEncoding = $old } catch { } } }
}

function Invoke-KbProcess {
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$ArgumentList = @(), [string]$InputText, [int]$TimeoutSec = 0)
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = Join-KbCommandLine @($ArgumentList)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object Text.UTF8Encoding $false
    $psi.StandardErrorEncoding = New-Object Text.UTF8Encoding $false
    $p = Start-KbStdioProcess $psi
    try {
        $out = $p.StandardOutput.ReadToEndAsync()
        $err = $p.StandardError.ReadToEndAsync()
        if ($InputText) { $p.StandardInput.Write($InputText) }
        $p.StandardInput.Close()
        if ($TimeoutSec -gt 0) {
            if (-not $p.WaitForExit($TimeoutSec * 1000)) {
                try { $p.Kill() } catch { }
                throw "$(Split-Path -Leaf $FilePath) did not finish in $TimeoutSec seconds"
            }
        }
        $p.WaitForExit()
        return @{ Exit = $p.ExitCode; Out = $out.Result; Err = $err.Result }
    } finally { $p.Dispose() }
}

# The kit's ssh_config, rewritten when it differs. Paths in quotes and with forward slashes, so a profile path
# with a space or non-ASCII reaches OpenSSH as one path. Owner-only: Windows OpenSSH refuses a config others can write.
function Write-KbSshConfig {
    $p = Get-KbPaths
    $q = { param($x) '"' + ($x -replace '\\', '/') + '"' }
    $text = @(
        '# Written by kit-bootstrap. Used only through ssh -F; the user''s own ~/.ssh/config is never read.'
        'Host *'
        "    IdentityFile $(& $q $p.SshKey)"
        '    IdentitiesOnly yes'
        "    UserKnownHostsFile $(& $q $p.KnownHosts)"
        '    GlobalKnownHostsFile none'
        '    StrictHostKeyChecking yes'
        '    BatchMode yes'
        '    ConnectTimeout 10'
        '    ServerAliveInterval 15'
        '    LogLevel ERROR'
    ) -join "`n"
    $text += "`n"
    if (-not (Test-Path -LiteralPath $p.Root)) { New-Item -ItemType Directory -Force -Path $p.Root | Out-Null }
    if ((Test-Path -LiteralPath $p.SshConfig) -and [IO.File]::ReadAllText($p.SshConfig) -eq $text) { return $p.SshConfig }
    [IO.File]::WriteAllText($p.SshConfig, $text, (New-Object Text.UTF8Encoding $false))
    Set-KbOwnerOnlyAcl -Path $p.SshConfig
    return $p.SshConfig
}

# ---- The kit's known_hosts: one line per host, "<host> <type> <key>", replaced, never duplicated.
function Get-KbKnownHostLines {
    $f = (Get-KbPaths).KnownHosts
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    return @([IO.File]::ReadAllLines($f) | Where-Object { $_.Trim() })
}

function Write-KbKnownHostLines([string[]]$Lines) {
    $f = (Get-KbPaths).KnownHosts
    $dir = Split-Path -Parent $f
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $text = if (@($Lines).Count) { (@($Lines) -join "`n") + "`n" } else { '' }
    [IO.File]::WriteAllText($f, $text, (New-Object Text.UTF8Encoding $false))
}

function ConvertTo-KbKnownHostLine([string]$HostName, [string]$PublicKey) {
    $parts = @($PublicKey.Trim() -split '\s+')
    if ($parts.Count -lt 2) { throw "host key for $HostName is not '<type> <key>'" }
    return "$HostName $($parts[0]) $($parts[1])"
}

function Set-KbKnownHost([string]$HostName, [string]$PublicKey) {
    $keep = @(Get-KbKnownHostLines | Where-Object { ($_ -split '\s+')[0] -ne $HostName })
    Write-KbKnownHostLines (@($keep) + (ConvertTo-KbKnownHostLine $HostName $PublicKey))
}

function Test-KbKnownHost([string]$HostName, [string]$PublicKey) {
    $want = ConvertTo-KbKnownHostLine $HostName $PublicKey
    return [bool](@(Get-KbKnownHostLines | Where-Object { $_ -eq $want }).Count)
}

function Test-KbKnownHostName([string]$HostName) {
    return [bool](@(Get-KbKnownHostLines | Where-Object { ($_ -split '\s+')[0] -eq $HostName }).Count)
}

function Remove-KbKnownHost([string]$HostName) {
    if (-not (Test-KbKnownHostName $HostName)) { return }
    Write-KbKnownHostLines @(Get-KbKnownHostLines | Where-Object { ($_ -split '\s+')[0] -ne $HostName })
}

# ---- SSH
function Invoke-KbSsh {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [string]$User = 'kit',
        [Parameter(Mandatory)][string]$Command,
        [string]$InputText,
        [switch]$Interactive,
        [string[]]$Options = @(),
        [int]$TimeoutSec = 120
    )
    $cfg = Write-KbSshConfig
    # -Options: -o values (HostKeyAlias for a Proxmox VM, accept-new for the host's first contact).
    $argv = @('-F', $cfg) + @(@($Options) | Where-Object { $_ } | ForEach-Object { '-o', $_ }) + @("$User@$HostName", $Command)
    if ($Interactive) {
        # OpenSSH's own prompt (a password, B1): the console is the user's, nothing is captured.
        $p = Start-Process -FilePath 'ssh.exe' -ArgumentList (Join-KbCommandLine (@('-o', 'BatchMode=no') + $argv)) -NoNewWindow -Wait -PassThru
        return @{ Exit = [int]$p.ExitCode; Out = ''; Err = '' }
    }
    $r = Invoke-KbProcess -FilePath 'ssh.exe' -ArgumentList $argv -InputText $InputText -TimeoutSec $TimeoutSec
    if ($r.Exit -eq 255 -and $r.Err -match 'HOST IDENTIFICATION HAS CHANGED|Host key verification failed') {
        throw "ssh to ${HostName}: its host key doesn't match the one in $((Get-KbPaths).KnownHosts); nothing was accepted"
    }
    return $r
}

# Waits for the VM's bootstrap.done or bootstrap.failed. SSH failing (the VM still booting) is a wait, not an error.
# A timeout prints the last 20 lines of cloud-init's output log, scrubbed.
function Wait-KbCluster {
    param([Parameter(Mandatory)][string]$HostName, [int]$TimeoutMin = 15, [string]$User = 'kit', [int]$PollSec = 10, [string[]]$Options = @())
    $probe = 'if [ -f /var/lib/kit/bootstrap.done ]; then echo done; elif [ -f /var/lib/kit/bootstrap.failed ]; then echo failed; cat /var/lib/kit/bootstrap.failed; else echo waiting; fi'
    $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMin)
    $last = ''
    while ($true) {
        try {
            $r = Invoke-KbSsh -HostName $HostName -User $User -Command $probe -Options $Options -TimeoutSec 60
            $lines = @(([string]$r.Out) -split "`r?`n" | Where-Object { $_ -ne '' })
            if ($r.Exit -eq 0 -and $lines.Count) {
                if ($lines[0] -eq 'done') { return @{ State = 'done'; Reason = '' } }
                if ($lines[0] -eq 'failed') {
                    $why = if ($lines.Count -gt 1) { ($lines[1..($lines.Count - 1)] -join '; ') } else { 'no reason written' }
                    return @{ State = 'failed'; Reason = (Hide-KbSecret $why) }
                }
                $last = 'cloud-init is still running'
            } else { $last = (([string]$r.Err).Trim() -split "`r?`n")[-1] }
        } catch {
            if ($_.Exception.Message -match 'host key') { throw }
            $last = $_.Exception.Message
        }
        if ([DateTime]::UtcNow -ge $deadline) { break }
        Wait-KbSleep $PollSec
    }
    Write-KbLine warn "$HostName was not ready after $TimeoutMin minutes (last: $(Hide-KbSecret $last)). The last lines of cloud-init's log:"
    try {
        $t = Invoke-KbSsh -HostName $HostName -User $User -Command 'sudo tail -n 20 /var/log/cloud-init-output.log' -Options $Options -TimeoutSec 60
        foreach ($l in (([string]$t.Out) -split "`r?`n")) { if ($l) { Write-KbLine info "  $l" } }
    } catch { Write-KbLine warn "  (could not read it: $(Hide-KbSecret $_.Exception.Message))" }
    return @{ State = 'timeout'; Reason = "the cluster was not ready after $TimeoutMin minutes" }
}

# ---- The kubeconfig
function Read-KbKubeconfig([string]$HostName, [string]$User = 'kit', [string[]]$Options = @()) {
    $r = Invoke-KbSsh -HostName $HostName -User $User -Command 'sudo cat /etc/rancher/k3s/k3s.yaml' -Options $Options -TimeoutSec 60
    if ($r.Exit -ne 0 -or -not $r.Out) { throw "could not read /etc/rancher/k3s/k3s.yaml on $HostName (exit $($r.Exit)): $(Hide-KbSecret ([string]$r.Err).Trim())" }
    return [string]$r.Out
}

# K3s's kubeconfig with server: pointed at the VM and every 'default' name (cluster, user, context) renamed to
# $Context, so KUBECONFIG can list several of them. The key and certificates are registered as secrets. Saved
# owner-only by SID: the ACL is set on the empty file before the credentials go in.
function Save-KbKubeconfig {
    param([Parameter(Mandatory)][string]$Raw, [Parameter(Mandatory)][string]$Server, [Parameter(Mandatory)][string]$Context, [Parameter(Mandatory)][string]$Path)
    $lines = foreach ($l in ($Raw -replace "`r`n", "`n").TrimEnd("`n") -split "`n") {
        if ($l -match '^(\s*)server:\s') { "$($Matches[1])server: $Server"; continue }
        if ($l -match '^(\s*-?\s*(?:name|cluster|user|current-context):\s*)default\s*$') { "$($Matches[1])$Context"; continue }
        if ($l -match '^\s*(client-key-data|client-certificate-data|token|password):\s*(\S+)') { Register-KbSecret $Matches[2] }
        $l
    }
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if (-not (Test-Path -LiteralPath $Path)) { [IO.File]::WriteAllBytes($Path, [byte[]]@()) }
    Set-KbOwnerOnlyAcl -Path $Path
    [IO.File]::WriteAllText($Path, ((@($lines) -join "`n") + "`n"), (New-Object Text.UTF8Encoding $false))
}

# The saved file points at $Server, names $Context and is owner-only.
function Test-KbKubeconfigFile([string]$Path, [string]$Server, [string]$Context) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $t = [IO.File]::ReadAllText($Path)
    if ($t -notmatch ('(?m)^\s*server: ' + [regex]::Escape($Server) + '\s*$')) { return $false }
    if ($t -notmatch ('(?m)^current-context: ' + [regex]::Escape($Context) + '\s*$')) { return $false }
    if ($t -match '(?m):\s*default\s*$') { return $false }
    $acl = Get-Acl -LiteralPath $Path
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $rules = @($acl.Access)
    if (-not $acl.AreAccessRulesProtected -or $rules.Count -ne 1) { return $false }
    return ($rules[0].IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq $me)
}

function Get-KbKubectlPath { return (Join-Path (Get-KbPaths).Bin 'kubectl.exe') }

# kubectl get nodes with that kubeconfig: Ready only when there is a node and every node has Ready=True.
function Test-KbKubeconfig {
    param([Parameter(Mandatory)][string]$Path)
    $r = Invoke-KbProcess -FilePath (Get-KbKubectlPath) -ArgumentList @('--kubeconfig', $Path, 'get', 'nodes', '-o', 'json', '--request-timeout=20s') -TimeoutSec 60
    if ($r.Exit -ne 0) { return @{ Ready = $false; Nodes = @(); Reason = "kubectl get nodes failed: $(Hide-KbSecret ([string]$r.Err).Trim())" } }
    try { $o = $r.Out | ConvertFrom-Json } catch { return @{ Ready = $false; Nodes = @(); Reason = 'kubectl gave no JSON' } }
    $nodes = @($o.items)
    $names = @($nodes | ForEach-Object { [string]$_.metadata.name })
    $notReady = @($nodes | Where-Object { -not @($_.status.conditions | Where-Object { $_.type -eq 'Ready' -and $_.status -eq 'True' }).Count } | ForEach-Object { [string]$_.metadata.name })
    if (-not $nodes.Count) { return @{ Ready = $false; Nodes = @(); Reason = 'the cluster has no nodes' } }
    if ($notReady.Count) { return @{ Ready = $false; Nodes = $names; Reason = "not Ready: $($notReady -join ', ')" } }
    return @{ Ready = $true; Nodes = $names; Reason = '' }
}

# 'done' once that kubeconfig's nodes are Ready. Right after a reboot the VM's network isn't up yet, then the API
# refuses or answers ServiceUnavailable for a while: those are waited out, up to $TimeoutMin. Anything else is unknown
# at once. With no network kubectl retries for longer than its time limit, so being stopped there is a wait too.
# -Server: the address may be new, and K3s serves its old certificate for a few seconds before it adds it.
function Wait-KbKubeconfigReady {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][int]$TimeoutMin, [string]$Server)
    $booting = 'actively refused|connection refused|unable to handle the request|ServiceUnavailable|TLS handshake timeout|i/o timeout|not Ready|no nodes' +
        '|A connection attempt failed|no route to host|unreachable (host|network)|context deadline exceeded|Client\.Timeout exceeded|did not finish in'
    if ($Server) {
        $addr = $Server -replace '^https://|:6443$', ''
        $booting += '|certificate is valid for .*, not ' + [regex]::Escape($addr) + '\b'
    }
    $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMin)
    while ($true) {
        try { $t = Test-KbKubeconfig -Path $Path }
        catch {
            if ($_.Exception.Message -notmatch 'did not finish in') { throw }
            $t = @{ Ready = $false; Reason = $_.Exception.Message }
        }
        if ($t.Ready) { return 'done' }
        if ([string]$t.Reason -notmatch $booting -or [DateTime]::UtcNow -ge $deadline) { return (New-KbUnknown "kubectl get nodes from this PC: $($t.Reason)") }
        Wait-KbSleep 10
    }
}

# ---- src/10-HyperV.ps1 ----
# The Hyper-V target: check-first steps from a raw Windows PC to a
# Ready single-node K3s VM on kit-nat, and -Remove. Ownership is the run record (state\hyperv-<PC>.json) plus the
# RunId in the VM's Notes: a VM, switch or NAT the record doesn't name is never changed.
# Steps read their settings from $script:KbHvConfig, which Get-KbHvSteps sets.

if ($null -eq $script:KbRemovers) { $script:KbRemovers = @{} }

# ---- What the PC has (each wrapped, so tests stand in for it)
function Get-KbHvEdition { return [string](Get-CimInstance -ClassName Win32_OperatingSystem).Caption }
function Get-KbHvVirtState {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem
    $cpu = @(Get-CimInstance -ClassName Win32_Processor)[0]
    return @{ HypervisorPresent = [bool]$cs.HypervisorPresent; FirmwareEnabled = [bool]$cpu.VirtualizationFirmwareEnabled }
}
function Get-KbFreeMemoryGiB { return [math]::Floor([double](Get-CimInstance -ClassName Win32_OperatingSystem).FreePhysicalMemory / 1MB) }
function Get-KbFreeDiskGiB([string]$Path) {
    $d = New-Object IO.DriveInfo ((Split-Path -Qualifier $Path) + '\')
    return [math]::Floor($d.AvailableFreeSpace / 1GB)
}
function Get-KbHvFeatureState {
    if (Test-KbAdmin) {
        $f = Get-WindowsOptionalFeature -Online -FeatureName 'Microsoft-Hyper-V' -ErrorAction Stop
        return [string]$f.State
    }
    # DISM needs elevation; Win32_OptionalFeature doesn't. It has no "pending" state, so an enabled feature
    # whose service isn't there yet is the restart still to come.
    $f = @(Get-CimInstance -ClassName Win32_OptionalFeature -Filter "Name='Microsoft-Hyper-V'" -ErrorAction Stop)[0]
    $vmms = [bool](Get-Service -Name 'vmms' -ErrorAction SilentlyContinue)
    return (ConvertFrom-KbHvInstallState -InstallState $(if ($f) { [int]$f.InstallState } else { 0 }) -VmmsPresent $vmms)
}
function ConvertFrom-KbHvInstallState([int]$InstallState, [bool]$VmmsPresent) {
    switch ($InstallState) {
        1 { if ($VmmsPresent) { return 'Enabled' } else { return 'EnablePending' } }
        2 { return 'Disabled' }
        default { return 'Unknown' }
    }
}

# ---- Hyper-V work without UAC. A run needs no administrator rights when this account's sign-in carries
# Hyper-V Administrators (S-1-5-32-578), it may change the VMs' folder (its own inherited Modify rule there), Hyper-V
# is on and kit-nat is already set up. Anything else asks for UAC as before.
$script:KbHvAdminsSid = 'S-1-5-32-578'
function Get-KbHvTokenSids { return @([Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object { $_.Value }) }
function Get-KbHvUserSid { return [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
function Test-KbHvRight { return (@(Get-KbHvTokenSids) -contains $script:KbHvAdminsSid) }

# '' when the run can go on without UAC, otherwise the first reason it can't.
function Get-KbHvNoAdminBlocker([hashtable]$Config) {
    if (-not (Test-KbHvRight)) { return 'this sign-in has no Hyper-V Administrators rights' }
    $root = (Get-KbPaths).VmRoot
    if (-not (Test-KbFolderModify -Path $root -Sid (Get-KbHvUserSid))) { return "this account has no Modify rights on $root" }
    $null = Set-KbHvConfig $Config
    try { $s = Get-KbHvFeatureState } catch { return "can't read Hyper-V's state" }
    if ($s -ne 'Enabled') { return "Hyper-V is $s" }
    if ((Test-KbHvNat) -ne 'done') { return "$($Config.Switch) isn't set up yet" }
    return ''
}
function Enable-KbHvFeature { $null = Enable-WindowsOptionalFeature -Online -All -FeatureName 'Microsoft-Hyper-V' -NoRestart -ErrorAction Stop }
function Test-KbPing([string]$Address) { return [bool](Test-Connection -ComputerName $Address -Count 2 -Quiet -ErrorAction SilentlyContinue) }
function Test-KbPinnedFile([string]$Path, [hashtable]$Pin) {
    return ((Test-Path -LiteralPath $Path -PathType Leaf) -and (Get-KbSha256 $Path) -eq ([string]$Pin.Sha256).ToLowerInvariant())
}
function Expand-KbZip([string]$Zip, [string]$Destination) { Expand-Archive -LiteralPath $Zip -DestinationPath $Destination -Force }

function ConvertFrom-KbSecureString([securestring]$Value) {
    $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Value)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b) }
}

# ---- Addresses
function ConvertTo-KbIpv4Number([string]$Ip) {
    $b = ([Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    return ([uint32]$b[0] * 16777216) + ([uint32]$b[1] * 65536) + ([uint32]$b[2] * 256) + [uint32]$b[3]
}
function Get-KbPrefixRange([string]$Prefix) {
    $ip, $len = $Prefix -split '/'
    $size = [math]::Pow(2, 32 - [int]$len)
    $start = [math]::Floor((ConvertTo-KbIpv4Number $ip) / $size) * $size
    return @{ Start = [double]$start; End = [double]($start + $size - 1) }
}
function Test-KbPrefixContains([string]$Outer, [string]$Inner) {
    $o = Get-KbPrefixRange $Outer; $i = Get-KbPrefixRange $Inner
    return ($o.Start -le $i.Start -and $o.End -ge $i.End)
}
function Test-KbPrefixOverlap([string]$A, [string]$B) {
    $x = Get-KbPrefixRange $A; $y = Get-KbPrefixRange $B
    return ($x.Start -le $y.End -and $y.Start -le $x.End)
}

# ---- The run's settings. A -Throwaway run is its own VM, kit-test-<Name> at ThrowawayAddress, with its own record,
# kubeconfig, token and MCP entry (slot hyperv-test), so it never reads or changes the kept VM's.
function Set-KbHvConfig([hashtable]$Config) {
    $c = @{}
    foreach ($k in $Config.Keys) { $c[$k] = $Config[$k] }
    $c.Throwaway = [bool]$Config.Throwaway
    # MemoryGiB is the Proxmox VM's size; a PC's VM is HyperVMemoryGiB unless -MemoryGiB was given.
    if (-not $Config.MemoryGiBGiven -and $Config.HyperVMemoryGiB) { $c.MemoryGiB = [int]$Config.HyperVMemoryGiB }
    if ($c.Throwaway) {
        $c.Name = 'kit-test-' + [string]$Config.Name
        $c.Address = [string]$Config.ThrowawayAddress
    }
    $script:KbHvConfig = $c
    return $c
}

# ---- The run record and the recorded VM
function Get-KbHvHostName { return [string]$env:COMPUTERNAME }
function Get-KbHvRecordName { if ($script:KbHvConfig.Throwaway) { return 'test' } else { return '' } }
function Get-KbHvRecord { return (Get-KbRunRecord 'hyperv' (Get-KbHvHostName) (Get-KbHvRecordName)) }

function Use-KbHvRecord {
    $c = $script:KbHvConfig
    $r = Get-KbHvRecord
    if ($r) {
        if ($r.VmName -and $r.VmName -ne $c.Name) { throw "this install already made VM $($r.VmName) on this PC; run with -Remove first to make $($c.Name)" }
        return $r
    }
    $r = @{ RunId = (New-KbRunId); Target = 'hyperv'; Host = (Get-KbHvHostName); VmName = [string]$c.Name; VmId = ''; Address = [string]$c.Address
        Created = [DateTime]::UtcNow.ToString('o'); HostChanges = @(); VmComplete = $false; Ready = $false }
    if ($c.Throwaway) { $r.RecordName = 'test'; $r.Throwaway = $true }
    Save-KbRunRecord $r
    return $r
}

function Get-KbHvMarker([hashtable]$Record) { return "kit-bootstrap run=$($Record.RunId)" }

# The VM the record names, if it still exists; $null otherwise.
function Get-KbHvRecordedVm([hashtable]$Record) {
    if (-not $Record -or -not $Record.VmId) { return $null }
    return @(Get-VM -Id $Record.VmId -ErrorAction SilentlyContinue)[0]
}

function Test-KbHvOwned($Vm, [hashtable]$Record) {
    return ($Vm -and $Record -and ([string]$Vm.Notes) -match ('(^|\s)' + [regex]::Escape((Get-KbHvMarker $Record)) + '(\s|$)'))
}

function Get-KbHvFiles {
    $c = $script:KbHvConfig
    $p = Get-KbPaths
    $dir = Join-Path $p.VmRoot $c.Name
    $serial = (Get-KbPinData).UbuntuSerial
    $slot = if ($c.Throwaway) { 'hyperv-test' } else { 'hyperv' }
    return @{
        Slot       = $slot
        Dir        = $dir
        Disk       = Join-Path $dir "$($c.Name).vhdx"
        NewDisk    = Join-Path $dir "$($c.Name).new.vhdx"
        Seed       = Join-Path $dir "$($c.Name)-seed.iso"
        Base       = Join-Path $p.Cache "ubuntu-$serial.vhdx"
        BaseRecord = Join-Path $p.Cache "ubuntu-$serial.vhdx.json"
        QemuDir    = Join-Path $p.Bin 'qemu-img'
        Qemu       = Join-Path $p.Bin 'qemu-img\qemu-img.exe'
        QemuPin    = Join-Path $p.Bin 'qemu-img\.pin'
        Kubectl    = Join-Path $p.Bin 'kubectl.exe'
        Kubeconfig = Join-Path $p.Kube "pcb-kit-$slot.yaml"
        Server     = "https://$($c.Address):6443"
        Context    = "pcb-kit-$slot"
        TokenName  = "pcb-kit/$slot/k3s-token"
    }
}

# ---- Step bodies
function Test-KbHvPreflight {
    $c = $script:KbHvConfig
    $ed = Get-KbHvEdition
    if ($ed -match '\bHome\b') { return (New-KbUnknown "$($ed -replace '^Microsoft\s+', '') has no Hyper-V: the bootstrap needs Windows 11 Pro, Enterprise or Education") }
    $v = Get-KbHvVirtState
    if (-not $v.HypervisorPresent -and -not $v.FirmwareEnabled) {
        return (New-KbUnknown 'virtualization is off in the firmware: turn on Intel VT-x (Intel Virtualization Technology) or AMD-V (SVM Mode) in the PC''s UEFI/BIOS setup, then run again')
    }
    if (-not (Get-KbHvRecordedVm (Get-KbHvRecord))) {
        $needRam = [int]$c.MemoryGiB + 4
        $ram = Get-KbFreeMemoryGiB
        if ($ram -lt $needRam) { return (New-KbUnknown "the VM needs $needRam GiB of free memory ($($c.MemoryGiB) for it, 4 for Windows); $ram GiB free") }
        $needDisk = [int]$c.DiskGiB + 4
        $disk = Get-KbFreeDiskGiB (Get-KbPaths).VmRoot
        if ($disk -lt $needDisk) { return (New-KbUnknown "the VM needs $needDisk GiB free on $(Split-Path -Qualifier (Get-KbPaths).VmRoot) ($($c.DiskGiB) for its disk, 4 for the image); $disk GiB free") }
    }
    return 'done'
}

function Test-KbHvFeature {
    try { $s = Get-KbHvFeatureState } catch { return (New-KbUnknown "can't read Hyper-V's state: $(([string]$_.Exception.Message).Trim())") }
    switch ($s) {
        'Enabled' { return 'done' }
        'Disabled' { return 'todo' }
        'EnablePending' { return (New-KbUnknown 'Hyper-V is turned on, but Windows has not restarted since: restart, then run again') }
        default { return (New-KbUnknown "Hyper-V's state is '$s'") }
    }
}

function Get-KbHvNatView {
    $c = $script:KbHvConfig
    $sw = @(Get-VMSwitch -Name $c.Switch -ErrorAction SilentlyContinue)[0]
    $alias = "vEthernet ($($c.Switch))"
    $ip = if ($sw) { @(Get-NetIPAddress -InterfaceAlias $alias -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -eq $c.Gateway })[0] } else { $null }
    $nats = @(Get-NetNat -ErrorAction SilentlyContinue)
    $over = @($nats | Where-Object { Test-KbPrefixOverlap $_.InternalIPInterfaceAddressPrefix $c.NatPrefix })
    $cover = @($over | Where-Object { Test-KbPrefixContains $_.InternalIPInterfaceAddressPrefix $c.NatPrefix })
    return @{ Switch = $sw; Ip = $ip; Alias = $alias; Nats = $nats; Overlap = $over; Cover = $cover }
}

# Reuse a kit-nat whose NetNat contains 10.47.0.0/24 (a wider one, such as a /23, does); create it only when there
# is no NetNat at all; anything else stops with nothing changed.
function Test-KbHvNat {
    $c = $script:KbHvConfig
    $v = Get-KbHvNatView
    $show = { param($n) "$($n.Name) ($($n.InternalIPInterfaceAddressPrefix))" }
    $bad = @($v.Overlap | Where-Object { $v.Cover -notcontains $_ })
    if ($bad.Count) { return (New-KbUnknown "NetNat $(& $show $bad[0]) overlaps $($c.NatPrefix) without containing it; nothing was changed") }
    if ($v.Cover.Count) {
        if ($v.Switch -and $v.Ip) { return 'done' }
        return (New-KbUnknown "NetNat $(& $show $v.Cover[0]) covers $($c.NatPrefix), but there is no switch $($c.Switch) with host address $($c.Gateway); nothing was changed")
    }
    if ($v.Nats.Count) { return (New-KbUnknown "NetNat $(& $show $v.Nats[0]) exists, and Windows runs only one NAT network reliably; nothing was changed") }
    if ($v.Switch) {
        $rec = Get-KbHvRecord
        if (-not ($rec -and @($rec.HostChanges | Where-Object { $_.Kind -eq 'kit-nat' }).Count)) {
            return (New-KbUnknown "a switch $($c.Switch) exists that this install did not make, with no NAT; nothing was changed")
        }
    }
    return 'todo'
}

function Set-KbHvNat {
    $c = $script:KbHvConfig
    $rec = Use-KbHvRecord
    if (-not @($rec.HostChanges | Where-Object { $_.Kind -eq 'kit-nat' }).Count) {
        $rec.HostChanges = @($rec.HostChanges) + @{ Kind = 'kit-nat'; Detail = "switch $($c.Switch), host address $($c.Gateway)/$($c.PrefixLength), NetNat $($c.NatPrefix)" }
        Save-KbRunRecord $rec
    }
    $v = Get-KbHvNatView
    if (-not $v.Switch) { $null = New-VMSwitch -Name $c.Switch -SwitchType Internal }
    if (-not $v.Ip) { $null = New-NetIPAddress -InterfaceAlias $v.Alias -IPAddress $c.Gateway -PrefixLength $c.PrefixLength }
    if (-not $v.Nats.Count) { $null = New-NetNat -Name $c.Switch -InternalIPInterfaceAddressPrefix $c.NatPrefix }
}

function Test-KbHvAddress {
    $c = $script:KbHvConfig
    $ours = Get-KbHvRecordedVm (Get-KbHvRecord)
    $oursId = if ($ours) { "$($ours.Id)" } else { '' }
    $holders = @(Get-VMNetworkAdapter -All -ErrorAction SilentlyContinue | Where-Object { $_.VMName -and "$($_.VMId)" -ne $oursId -and @($_.IPAddresses) -contains $c.Address })
    if ($holders.Count) { return (New-KbUnknown "$($c.Address) is held by VM $($holders[0].VMName); nothing was changed, and the bootstrap never picks another address by itself") }
    if (-not ($ours -and [string]$ours.State -eq 'Running') -and (Test-KbPing $c.Address)) {
        return (New-KbUnknown "something answers a ping at $($c.Address); nothing was changed, and the bootstrap never picks another address by itself")
    }
    return 'done'
}

function Test-KbQemuImg {
    $f = Get-KbHvFiles
    if (-not (Test-Path -LiteralPath $f.Qemu) -or -not (Test-Path -LiteralPath $f.QemuPin)) { return $false }
    return (([IO.File]::ReadAllText($f.QemuPin)).Trim() -eq ([string](Get-KbPins)['qemu-img'].Sha256).ToLowerInvariant())
}

# qemu-img must run before it is used: a missing DLL shows here, not halfway through a conversion.
function Assert-KbQemuImg {
    $f = Get-KbHvFiles
    if (-not (Test-KbQemuImg)) { throw "qemu-img: $($f.Qemu) is missing or not from the pinned zip" }
    $r = Invoke-KbProcess -FilePath $f.Qemu -ArgumentList @('--version') -TimeoutSec 60
    if ($r.Exit -ne 0) { throw "qemu-img: qemu-img.exe does not run (exit $($r.Exit)): $(([string]$r.Err).Trim())" }
}

function Install-KbQemuImg {
    $f = Get-KbHvFiles
    $pin = (Get-KbPins)['qemu-img']
    $zip = Save-KbDownload -Pin $pin -Name (Split-Path -Leaf ([Uri]$pin.Url).AbsolutePath)
    $stage = "$($f.QemuDir).new"
    foreach ($d in $stage, $f.QemuDir) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }
    Expand-KbZip -Zip $zip -Destination $stage
    Move-Item -LiteralPath $stage -Destination $f.QemuDir
    [IO.File]::WriteAllText($f.QemuPin, ([string]$pin.Sha256).ToLowerInvariant())
    Assert-KbQemuImg
}

function Test-KbHvBaseImage {
    $f = Get-KbHvFiles
    if (-not (Test-Path -LiteralPath $f.Base) -or -not (Test-Path -LiteralPath $f.BaseRecord)) { return 'todo' }
    try { $r = [IO.File]::ReadAllText($f.BaseRecord) | ConvertFrom-Json } catch { return 'todo' }
    if ([string]$r.Source -eq ([string](Get-KbPins).ubuntu.Sha256).ToLowerInvariant()) { return 'done' }
    return 'todo'
}

function New-KbHvBaseImage {
    $f = Get-KbHvFiles
    Assert-KbQemuImg
    $img = Get-KbUbuntuImage
    $part = "$($f.Base).part"
    if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part -Force }
    $r = Invoke-KbProcess -FilePath $f.Qemu -ArgumentList @('convert', '-O', 'vhdx', '-o', 'subformat=dynamic', $img, $part)
    if ($r.Exit -ne 0) {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        throw "qemu-img convert failed (exit $($r.Exit)): $(([string]$r.Err).Trim())"
    }
    Move-Item -LiteralPath $part -Destination $f.Base -Force
    $rec = @{ Source = ([string](Get-KbPins).ubuntu.Sha256).ToLowerInvariant(); Made = [DateTime]::UtcNow.ToString('o') }
    [IO.File]::WriteAllText($f.BaseRecord, (ConvertTo-Json -InputObject $rec), (New-Object Text.UTF8Encoding $false))
}

# A random K3s token into Credential Manager; -Name is the target (the Proxmox target passes its own).
function New-KbHvToken([string]$Name) {
    if (-not $Name) { $Name = (Get-KbHvFiles).TokenName }
    $bytes = New-Object byte[] 32
    $rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $s = New-Object Security.SecureString
    foreach ($ch in (-join ($bytes | ForEach-Object { $_.ToString('x2') })).ToCharArray()) { $s.AppendChar($ch) }
    [Array]::Clear($bytes, 0, $bytes.Length)
    $s.MakeReadOnly()
    Set-KbSecret -Target $Name -Value $s
}

function Test-KbHvSeed {
    $c = $script:KbHvConfig
    $f = Get-KbHvFiles
    $rec = Get-KbHvRecord
    if ($rec -and $rec.Ready) { return 'done' }
    if ((Test-Path -LiteralPath $f.Seed) -and (Test-KbKnownHostName $c.Address)) { return 'done' }
    return 'todo'
}

function New-KbHvSeed {
    $c = $script:KbHvConfig
    $f = Get-KbHvFiles
    $rec = Use-KbHvRecord
    $secret = Get-KbSecret $f.TokenName
    if (-not $secret) { throw "the K3s token is not in Credential Manager ($($f.TokenName))" }
    $token = ConvertFrom-KbSecureString $secret
    Register-KbSecret $token
    $hk = New-KbHostKey -Name $c.Name
    $seed = New-KbSeed -Config $c -PublicKey (New-KbSshKey).Public -Token $token -Target hyperv -HostKey $hk -RunId $rec.RunId
    New-KbSeedIso -Files $seed -Path $f.Seed
    Set-KbKnownHost -HostName $c.Address -PublicKey $hk.Public
}

function Test-KbHvVm {
    $c = $script:KbHvConfig
    $rec = Get-KbHvRecord
    if ($rec -and $rec.VmName -and $rec.VmName -ne $c.Name) { return (New-KbUnknown "this install already made VM $($rec.VmName) on this PC; run with -Remove first to make $($c.Name)") }
    $vm = Get-KbHvRecordedVm $rec
    if (-not $vm) {
        if (@(Get-VM -Name $c.Name -ErrorAction SilentlyContinue).Count) {
            return (New-KbUnknown "a VM named $($c.Name) exists that this install did not make (no run record names it); nothing was touched")
        }
        if ($rec -and $rec.VmId) { return (New-KbUnknown "the VM this install made ($($rec.VmId)) is gone; run with -Remove to clear its record, then run again") }
        return 'todo'
    }
    if (-not (Test-KbHvOwned $vm $rec)) { return (New-KbUnknown "VM $($vm.Name) ($($vm.Id)) does not carry this install's run id in its Notes; nothing was touched") }
    if (-not $rec.VmComplete) { return 'todo' }
    return 'done'
}

# Creates the VM, or finishes the recorded one: the Notes and the record come first, so an interrupted run is
# picked up by its RunId and never builds a second VM.
function New-KbHvVm {
    $c = $script:KbHvConfig
    $f = Get-KbHvFiles
    $rec = Use-KbHvRecord
    $vm = Get-KbHvRecordedVm $rec
    if (-not $vm) {
        if (-not (Test-Path -LiteralPath $f.Dir)) { New-Item -ItemType Directory -Force -Path $f.Dir | Out-Null }
        $vm = New-VM -Name $c.Name -Generation 2 -MemoryStartupBytes ([int64]$c.MemoryGiB * 1GB) -NoVHD -SwitchName $c.Switch -Path (Get-KbPaths).VmRoot
        Set-VM -VM $vm -Notes "$(Get-KbHvMarker $rec) - made by kit-bootstrap.ps1; -Remove deletes it"
        $rec.VmId = "$($vm.Id)"
        Save-KbRunRecord $rec
    }
    Set-VMProcessor -VM $vm -Count ([int]$c.Cpu)
    Set-VMMemory -VM $vm -DynamicMemoryEnabled $false -StartupBytes ([int64]$c.MemoryGiB * 1GB)
    Set-VM -VM $vm -CheckpointType Disabled -AutomaticCheckpointsEnabled $false -AutomaticStartAction Start -AutomaticStopAction ShutDown
    Set-VMFirmware -VM $vm -EnableSecureBoot On -SecureBootTemplate 'MicrosoftUEFICertificateAuthority'
    if (-not @(Get-VMHardDiskDrive -VM $vm).Count) {
        if (-not (Test-Path -LiteralPath $f.Disk)) {
            Copy-Item -LiteralPath $f.Base -Destination $f.NewDisk -Force
            Resize-VHD -Path $f.NewDisk -SizeBytes ([int64]$c.DiskGiB * 1GB)
            Move-Item -LiteralPath $f.NewDisk -Destination $f.Disk -Force
        }
        Add-VMHardDiskDrive -VM $vm -Path $f.Disk
    }
    if (-not $rec.Ready -and -not @(Get-VMDvdDrive -VM $vm | Where-Object { $_.Path -eq $f.Seed }).Count) {
        Add-VMDvdDrive -VM $vm -Path $f.Seed
    }
    Set-VMFirmware -VM $vm -FirstBootDevice (@(Get-VMHardDiskDrive -VM $vm)[0])
    $rec.VmComplete = $true
    Save-KbRunRecord $rec
}

function Test-KbHvRunning {
    $vm = Get-KbHvRecordedVm (Get-KbHvRecord)
    if (-not $vm) { return 'todo' }   # the VM step before this one makes it, or stops the run
    switch ([string]$vm.State) {
        'Running' { return 'done' }
        { $_ -in 'Off', 'Saved', 'Paused' } { return 'todo' }
        default { return (New-KbUnknown "VM $($vm.Name) is $($vm.State)") }
    }
}

function Wait-KbHvCluster {
    $c = $script:KbHvConfig
    $rec = Use-KbHvRecord
    $w = Wait-KbCluster -HostName $c.Address -TimeoutMin ([int]$c.WaitMinutes)
    if ($w.State -ne 'done') { throw $w.Reason }
    $rec.Ready = $true
    Save-KbRunRecord $rec
}

function Test-KbHvSeedGone {
    $f = Get-KbHvFiles
    $vm = Get-KbHvRecordedVm (Get-KbHvRecord)
    if ($vm -and @(Get-VMDvdDrive -VM $vm | Where-Object { $_.Path -eq $f.Seed }).Count) { return 'todo' }
    if (Test-Path -LiteralPath $f.Seed) { return 'todo' }
    return 'done'
}

function Remove-KbHvSeed {
    $f = Get-KbHvFiles
    $vm = Get-KbHvRecordedVm (Get-KbHvRecord)
    if ($vm) { foreach ($d in @(Get-VMDvdDrive -VM $vm | Where-Object { $_.Path -eq $f.Seed })) { Remove-VMDvdDrive -VMDvdDrive $d } }
    if (Test-Path -LiteralPath $f.Seed) { Remove-Item -LiteralPath $f.Seed -Force }
}

function Test-KbHvKubeconfig {
    $f = Get-KbHvFiles
    if (-not (Test-KbKubeconfigFile -Path $f.Kubeconfig -Server $f.Server -Context $f.Context)) { return 'todo' }
    return (Wait-KbKubeconfigReady -Path $f.Kubeconfig -TimeoutMin ([int]$script:KbHvConfig.WaitMinutes))
}

function Save-KbHvKubeconfig {
    $c = $script:KbHvConfig
    $f = Get-KbHvFiles
    $raw = Read-KbKubeconfig -HostName $c.Address
    Save-KbKubeconfig -Raw $raw -Server $f.Server -Context $f.Context -Path $f.Kubeconfig
}

function Test-KbHvUserEnv {
    $f = Get-KbHvFiles
    $bin = (Get-KbPaths).Bin.TrimEnd('\')
    $path = @(([string](Get-KbUserEnv -Name 'Path')) -split ';' | ForEach-Object { $_.Trim().TrimEnd('\') })
    $kube = @(([string](Get-KbUserEnv -Name 'KUBECONFIG')) -split ';' | ForEach-Object { $_.Trim() })
    if (($path -contains $bin) -and ($kube -contains $f.Kubeconfig)) { return 'done' }
    return 'todo'
}

function Set-KbHvUserEnv {
    $null = Add-KbUserPath -Dir (Get-KbPaths).Bin
    $null = Set-KbUserKubeconfig
}

# ---- The steps
function Get-KbHvSteps([hashtable]$Config) {
    $c = Set-KbHvConfig $Config
    return @(
        (New-KbStep -Name 'Preflight' -Phase cluster -Check { Test-KbHvPreflight } -Do { })
        (New-KbStep -Name 'Hyper-V' -Phase cluster -Restart -Check { Test-KbHvFeature } -Do { Enable-KbHvFeature })
        (New-KbStep -Name "Switch $($c.Switch)" -Phase cluster -Check { Test-KbHvNat } -Do { Set-KbHvNat })
        (New-KbStep -Name "Address $($c.Address)" -Phase cluster -Check { Test-KbHvAddress } -Do { })
        (New-KbStep -Name 'kubectl' -Phase cluster -Check { if (Test-KbPinnedFile -Path (Get-KbHvFiles).Kubectl -Pin (Get-KbPins).kubectl) { 'done' } else { 'todo' } } -Do { $null = Save-KbDownload -Pin (Get-KbPins).kubectl -Name 'kubectl.exe' -Directory (Get-KbPaths).Bin })
        (New-KbStep -Name 'qemu-img' -Phase cluster -Check { if (Test-KbQemuImg) { 'done' } else { 'todo' } } -Do { Install-KbQemuImg })
        (New-KbStep -Name 'Ubuntu image' -Phase cluster -Check { Test-KbHvBaseImage } -Do { New-KbHvBaseImage })
        (New-KbStep -Name 'SSH key' -Phase cluster -Check { $k = (Get-KbPaths).SshKey; if ((Test-Path -LiteralPath $k) -and (Test-Path -LiteralPath "$k.pub")) { 'done' } else { 'todo' } } -Do { $null = New-KbSshKey })
        (New-KbStep -Name 'K3s token' -Phase cluster -Check { if (Get-KbSecret (Get-KbHvFiles).TokenName) { 'done' } else { 'todo' } } -Do { New-KbHvToken })
        (New-KbStep -Name 'Seed' -Phase cluster -Check { Test-KbHvSeed } -Do { New-KbHvSeed })
        (New-KbStep -Name "VM $($c.Name)" -Phase cluster -Check { Test-KbHvVm } -Do { New-KbHvVm })
        (New-KbStep -Name 'VM running' -Phase cluster -Check { Test-KbHvRunning } -Do { Start-VM -VM (Get-KbHvRecordedVm (Get-KbHvRecord)) })
        (New-KbStep -Name 'K3s Ready' -Phase cluster -Check { $r = Get-KbHvRecord; if ($r -and $r.Ready) { 'done' } else { 'todo' } } -Do { Wait-KbHvCluster })
        (Get-KbLonghornSteps -Config $Config -Target hyperv -Part disk)
        (New-KbStep -Name 'Seed removed' -Phase cluster -Check { Test-KbHvSeedGone } -Do { Remove-KbHvSeed })
        (New-KbStep -Name 'Kubeconfig' -Phase cluster -Check { Test-KbHvKubeconfig } -Do { Save-KbHvKubeconfig })
        (New-KbStep -Name 'PATH and KUBECONFIG' -Phase cluster -Check { Test-KbHvUserEnv } -Do { Set-KbHvUserEnv })
    )
}

# -Remove: only the VM whose Notes carry the record's RunId, then its folder, its known_hosts line, the kubeconfig,
# the token and the record. kit-nat stays (other VMs may share it). Returns the exit code.
function Remove-KbHvRun([hashtable]$Config) {
    $Config = Set-KbHvConfig $Config
    $f = Get-KbHvFiles
    $rec = Get-KbHvRecord
    if (-not $rec) {
        # A kept VM removed earlier leaves its Longhorn disk; -Remove -RemoveData deletes that too.
        if ($Config.RemoveData) { Remove-KbHvLonghornDisk $Config }
        Write-KbLine ok 'hyperv: nothing to remove (no run record on this PC)'
        return 0
    }
    $vm = Get-KbHvRecordedVm $rec
    if ($vm -and -not (Test-KbHvOwned $vm $rec)) {
        Write-KbLine fail "VM $($vm.Name) ($($vm.Id)) does not carry this install's run id in its Notes; nothing was removed"
        return 1
    }
    $name = if ($rec.VmName) { $rec.VmName } else { $Config.Name }
    if ($vm) {
        if ([string]$vm.State -ne 'Off') { Stop-VM -VM $vm -TurnOff -Force }
        Remove-VM -VM $vm -Force
        Write-KbLine ok "VM $name removed"
    }
    $dir = Join-Path (Get-KbPaths).VmRoot $name
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force; Write-KbLine ok "$dir removed" }
    Remove-KbHvLonghornDisk $Config
    $addr = if ($rec.Address) { $rec.Address } else { $Config.Address }
    Remove-KbKnownHost -HostName $addr
    if (Test-Path -LiteralPath $f.Kubeconfig) { Remove-Item -LiteralPath $f.Kubeconfig -Force }
    $cur = [string](Get-KbUserEnv -Name 'KUBECONFIG')
    if ($cur) {
        $keep = @($cur -split ';' | Where-Object { $_ -and $_ -ne $f.Kubeconfig })
        if (($keep -join ';') -ne $cur) { Set-KbUserEnv -Name 'KUBECONFIG' -Value ($keep -join ';') }
    }
    Invoke-KbCredDelete -Target $f.TokenName
    Remove-KbMcp -Target $f.Slot -Kubeconfig $f.Kubeconfig
    Remove-Item -LiteralPath (Get-KbRunRecordPath 'hyperv' (Get-KbHvHostName) (Get-KbHvRecordName)) -Force
    Write-KbLine ok "hyperv: removed what this install made; kit-nat stays (other installs may share it)"
    return 0
}

# The cluster steps (Longhorn's disk among them, after K3s Ready), Cilium, Longhorn's node, Flux, the USB stick backups
# (41-UsbBackupHyperV.ps1) and the collector (42-Collector.ps1, the last cluster steps), then the MCP phase on this target's kubeconfig.
$script:KbTargets['hyperv'] = { param($Config) Get-KbHvSteps $Config; $k = (Get-KbHvFiles).Kubeconfig; Get-KbCiliumSteps -Config $Config -Kubeconfig $k; Get-KbLonghornSteps -Config $Config -Target hyperv -Part node; Get-KbFluxSteps -Config $Config -Kubeconfig $k; Get-KbUsbBackupHvSteps -Config $Config; Get-KbCollectorSteps -Config $Config -Target hyperv -Kubeconfig $k; Get-KbMcpSteps -Config $Config -Target (Get-KbHvFiles).Slot -Kubeconfig $k }
$script:KbRemovers['hyperv'] = { param($Config) $x = @(Remove-KbHvRun $Config)[-1]; if ($Config.Throwaway) { $x } else { Update-KbOtAfterRemove 'hyperv' $x } }
if ($null -eq $script:KbNoAdmin) { $script:KbNoAdmin = @{} }
$script:KbNoAdmin['hyperv'] = { param($Config) Get-KbHvNoAdminBlocker $Config }

# ---- src/20-Proxmox.ps1 ----
# The Proxmox target: check-first steps from a Proxmox VE host to a Ready
# single-node K3s VM on its bridge, -Remove and -Uninstall. Everything runs from the PC over the built-in OpenSSH
# as root@<host>, with the kit's own ssh_config and known_hosts; no admin on the PC.
# Ownership: one run record per VM, state\proxmox-<host>-<name>.json, plus one host record,
# state\proxmox-<host>.host.json, for the two host changes (the key line and snippets on local). A VM is only ever
# changed or deleted when its record, the kit-bootstrap tag, its name, run=<RunId> in its description and a VMID in
# the range all match.
# Steps read their settings from $script:KbPxConfig, which Get-KbPxSteps sets.

if ($null -eq $script:KbRemovers) { $script:KbRemovers = @{} }
if ($null -eq $script:KbUninstallers) { $script:KbUninstallers = @{} }

# ---- The run's settings: the host, and the VM's name (kit-test- in front for -Throwaway).
function Set-KbPxConfig([hashtable]$Config, [string]$ProxmoxHost) {
    if (-not $ProxmoxHost) { $ProxmoxHost = [string]$Config.ProxmoxHost }
    if ($ProxmoxHost -notmatch '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$') { throw "-ProxmoxHost '$ProxmoxHost' is not a host name or IPv4 address" }
    $c = @{}
    foreach ($k in $Config.Keys) { $c[$k] = $Config[$k] }
    $c.ProxmoxHost = $ProxmoxHost
    $c.Throwaway = [bool]$Config.Throwaway
    if ($c.Throwaway) { $c.Name = 'kit-test-' + [string]$Config.Name }
    $script:KbPxConfig = $c
    $script:KbPxNode = $null
    $script:KbPxStorage = $null
    return $c
}

# ---- SSH to root@<host>. Invoke-KbPxSsh is the one call tests stand in for.
function Invoke-KbPxSsh {
    param([Parameter(Mandatory)][string]$Command, [string]$InputText, [switch]$Interactive, [string[]]$Options = @(), [int]$TimeoutSec = 120)
    return (Invoke-KbSsh -HostName $script:KbPxConfig.ProxmoxHost -User root -Command $Command -InputText $InputText -Interactive:$Interactive -Options $Options -TimeoutSec $TimeoutSec)
}

# A host command that must work: the host must already be in the kit's known_hosts (the key step puts it there), and
# a non-zero exit throws with its error. -AllowFail returns the result instead.
function Invoke-KbPx {
    param([Parameter(Mandatory)][string]$Command, [string]$InputText, [switch]$AllowFail, [int]$TimeoutSec = 120)
    $h = $script:KbPxConfig.ProxmoxHost
    if (-not (Test-KbKnownHostName $h)) { throw "root@$h is not set up yet (the 'Key on $h' step does that first)" }
    $r = Invoke-KbPxSsh -Command $Command -InputText $InputText -TimeoutSec $TimeoutSec
    if ($AllowFail -or $r.Exit -eq 0) { return $r }
    $first = ($Command -split '\s+')[0..1] -join ' '
    throw "on ${h}: $first failed (exit $($r.Exit)): $(Hide-KbSecret (([string]$r.Err).Trim()))"
}

function ConvertFrom-KbPxJson([string]$Text, [string]$What) {
    try { $o = $Text | ConvertFrom-Json } catch { throw "${What}: the host gave no JSON" }
    return (ConvertTo-KbHashtable $o)
}

function Get-KbPxNode {
    if (-not $script:KbPxNode) { $script:KbPxNode = ([string](Invoke-KbPx -Command 'hostname').Out).Trim() }
    return $script:KbPxNode
}

function Assert-KbPxWord([string]$What, [string]$Value) {
    if ($Value -match "['`"\s\\]") { throw "$What '$Value' holds a quote, a backslash or a space" }
}

# ---- Slots: a kept run and a throwaway run each have their own kubeconfig, MCP entry and token on the PC, so the
# throwaway gate never overwrites a kept cluster's (B1 call; the plan's step file says why).
function Get-KbPxFiles {
    $c = $script:KbPxConfig
    $slot = if ($c.Throwaway) { 'proxmox-test' } else { 'proxmox' }
    $rec = Get-KbPxRecord
    $vmid = if ($rec -and $rec.VmId) { [string]$rec.VmId } else { '' }
    $addr = if ($rec -and $rec.Address) { [string]$rec.Address } else { '' }
    return @{
        Slot       = $slot
        Kubeconfig = Join-Path (Get-KbPaths).Kube "pcb-kit-$slot.yaml"
        Context    = "pcb-kit-$slot"
        TokenName  = "pcb-kit/$slot/k3s-token"
        Kubectl    = Join-Path (Get-KbPaths).Bin 'kubectl.exe'
        Alias      = if ($vmid) { "kit-vm-$vmid.$($c.ProxmoxHost)" } else { '' }
        Server     = if ($addr) { "https://${addr}:6443" } else { '' }
    }
}

# ---- Run records
function Get-KbPxRecord { return (Get-KbRunRecord 'proxmox' $script:KbPxConfig.ProxmoxHost $script:KbPxConfig.Name) }
function Get-KbPxHostRecord { return (Get-KbRunRecord 'proxmox' $script:KbPxConfig.ProxmoxHost '.host') }

# Every VM record on this PC (any host), each a hashtable.
function Get-KbPxVmRecords {
    $dir = (Get-KbPaths).State
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $out = foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter 'proxmox-*.json' -File | Where-Object { $_.Name -notlike '*.host.json' })) {
        try { $h = ConvertTo-KbHashtable ([IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json) } catch { throw "run record $($f.FullName) is unreadable; it is left as it is" }
        if ($h.Target -eq 'proxmox' -and $h.VmName) { $h }
    }
    return @($out)
}

function Use-KbPxRecord {
    $c = $script:KbPxConfig
    $r = Get-KbPxRecord
    if ($r) { return $r }
    foreach ($o in @(Get-KbPxVmRecords | Where-Object { $_.Role -ne 'longhorn-holder' })) {
        if ([bool]$o.Throwaway -eq [bool]$c.Throwaway -and -not ($o.Host -eq $c.ProxmoxHost -and $o.VmName -eq $c.Name)) {
            $how = if ($c.Throwaway) { '-Throwaway -Remove' } else { "-Name $(($o.VmName)) -Remove" }
            throw "this install already made VM $($o.VmName) on $($o.Host); run -Target proxmox -ProxmoxHost $($o.Host) $how first"
        }
    }
    $r = @{ RunId = (New-KbRunId); Target = 'proxmox'; Host = $c.ProxmoxHost; RecordName = $c.Name; VmName = $c.Name; VmId = ''
        Throwaway = [bool]$c.Throwaway; Address = ''; Created = [DateTime]::UtcNow.ToString('o'); HostChanges = @(); VmComplete = $false; Ready = $false }
    Save-KbRunRecord $r
    return $r
}

function Use-KbPxHostRecord {
    $r = Get-KbPxHostRecord
    if ($r) { return $r }
    $r = @{ RunId = (New-KbRunId); Target = 'proxmox'; Host = $script:KbPxConfig.ProxmoxHost; RecordName = '.host'
        Created = [DateTime]::UtcNow.ToString('o'); HostChanges = @() }
    Save-KbRunRecord $r
    return $r
}

function Add-KbPxHostChange([hashtable]$Change) {
    $r = Use-KbPxHostRecord
    $r.HostChanges = @($r.HostChanges | Where-Object { $_.Kind -ne $Change.Kind }) + $Change
    Save-KbRunRecord $r
}

# OpenSSH's SHA256 fingerprint of "<type> <base64> [comment]".
function Get-KbSshFingerprint([string]$PublicKey) {
    $parts = @($PublicKey.Trim() -split '\s+')
    if ($parts.Count -lt 2) { throw "'$PublicKey' is not '<type> <key>'" }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $h = $sha.ComputeHash([Convert]::FromBase64String($parts[1])) } finally { $sha.Dispose() }
    return ('SHA256:' + [Convert]::ToBase64String($h).TrimEnd('='))
}

# ---- Step 2: the key on root@<host> (spec 5.6 step 1)
function Test-KbPxKey {
    $h = $script:KbPxConfig.ProxmoxHost
    if (-not (Test-KbKnownHostName $h)) { return 'todo' }
    $r = Invoke-KbPxSsh -Command 'true' -TimeoutSec 60    # a changed host key throws, naming known_hosts
    if ($r.Exit -eq 0) { return 'done' }
    if ([string]$r.Err -match 'Permission denied') { return 'todo' }
    return (New-KbUnknown "ssh root@${h}: $((([string]$r.Err).Trim() -split "`r?`n")[-1])")
}

function Add-KbPxKey {
    $h = $script:KbPxConfig.ProxmoxHost
    $kh = (Get-KbPaths).KnownHosts
    $pub = (New-KbSshKey).Public
    Assert-KbPlainValue 'the public key' $pub
    if (-not (Test-KbKnownHostName $h)) {
        $r = Invoke-KbPxSsh -Command 'true' -Options @('StrictHostKeyChecking=accept-new') -TimeoutSec 60
        $line = @(Get-KbKnownHostLines | Where-Object { ($_ -split '\s+')[0] -eq $h })
        if (-not $line.Count) { throw "ssh root@${h}: no host key came back ($((([string]$r.Err).Trim() -split "`r?`n")[-1]))" }
        foreach ($l in $line) {
            $p = $l -split '\s+'
            Write-KbLine info "${h}'s host key is $($p[1]) $(Get-KbSshFingerprint "$($p[1]) $($p[2])"), now pinned in $kh"
        }
        if ($r.Exit -eq 0) { return }    # the key was already there
    }
    Write-KbLine info "root@$h doesn't know this PC's key yet. Type the host's root password at ssh's prompt below: it goes to ssh only, and the bootstrap never sees or keeps it."
    $add = "umask 077; mkdir -p /root/.ssh; touch /root/.ssh/authorized_keys; grep -qxF '$pub' /root/.ssh/authorized_keys || { [ -s /root/.ssh/authorized_keys ] && [ -n `"`$(tail -c1 /root/.ssh/authorized_keys)`" ] && echo >> /root/.ssh/authorized_keys; echo '$pub' >> /root/.ssh/authorized_keys; }"
    $i = Invoke-KbPxSsh -Command $add -Interactive
    if ($i.Exit -ne 0) { throw "ssh root@$h with the password ended with exit $($i.Exit); the key was not added" }
    $r = Invoke-KbPxSsh -Command 'true' -TimeoutSec 60
    if ($r.Exit -ne 0) { throw "root@$h still refuses the key after adding it: $((([string]$r.Err).Trim() -split "`r?`n")[-1])" }
    Add-KbPxHostChange @{ Kind = 'authorized_keys'; File = '/root/.ssh/authorized_keys'; Line = $pub; Fingerprint = (Get-KbSshFingerprint $pub) }
}

# ---- Step 3: preflight (spec 5.6 step 2)
function Get-KbPxStorage {
    if ($script:KbPxStorage) { return $script:KbPxStorage }
    $c = $script:KbPxConfig
    $list = @((ConvertFrom-KbPxJson ([string](Invoke-KbPx -Command "pvesh get /nodes/$(Get-KbPxNode)/storage --content images --output-format json").Out) 'storage list'))
    foreach ($want in @($c.ProxmoxStorage)) {
        $s = @($list | Where-Object { $_ -is [hashtable] -and $_.storage -eq $want -and [int]$_.active -eq 1 -and ([string]$_.content -split ',') -contains 'images' })
        if ($s.Count) { $script:KbPxStorage = $s[0]; return $s[0] }
    }
    return $null
}

function Test-KbPxPreflight {
    $c = $script:KbPxConfig
    $h = $c.ProxmoxHost
    $v = ([string](Invoke-KbPx -Command 'pveversion').Out).Trim()
    if ($v -notmatch 'pve-manager/(\d+)\.') { return (New-KbUnknown "pveversion on $h said '$v'; the bootstrap needs Proxmox VE 8 or 9") }
    if ([int]$Matches[1] -notin 8, 9) { return (New-KbUnknown "$h runs Proxmox VE $($v -replace '^pve-manager/([^/ ]+).*$', '$1'); the bootstrap needs VE 8 or 9") }
    $s = Get-KbPxStorage
    if (-not $s) { return (New-KbUnknown "$h has no active storage $(@($c.ProxmoxStorage) -join ' or ') holding VM images") }
    Assert-KbPxWord 'ProxmoxBridge' $c.ProxmoxBridge
    if ((Invoke-KbPx -Command "test -d /sys/class/net/$($c.ProxmoxBridge)" -AllowFail).Exit -ne 0) { return (New-KbUnknown "$h has no bridge $($c.ProxmoxBridge)") }
    $rec = Get-KbPxRecord
    if (-not ($rec -and $rec.VmId)) {
        $kb = [double](([string](Invoke-KbPx -Command "awk '/MemAvailable/ {print `$2}' /proc/meminfo").Out).Trim())
        $ram = [math]::Floor($kb / 1MB)
        if ($ram -lt [int]$c.MemoryGiB) { return (New-KbUnknown "the VM needs $($c.MemoryGiB) GiB of memory; $h has $ram GiB available") }
        $disk = [math]::Floor([double]$s.avail / 1GB)
        if ($disk -lt [int]$c.DiskGiB) { return (New-KbUnknown "the VM needs $($c.DiskGiB) GiB on $($s.storage); it has $disk GiB free") }
    }
    return 'done'
}

# ---- Step 4: snippets on local (the one host setting the bootstrap changes)
function Get-KbPxLocal {
    $r = Invoke-KbPx -Command 'pvesh get /storage/local --output-format json' -AllowFail
    if ($r.Exit -ne 0) { throw "$($script:KbPxConfig.ProxmoxHost) has no storage 'local'" }
    $l = ConvertFrom-KbPxJson ([string]$r.Out) 'storage local'
    if (-not $l.path) { throw "storage 'local' on $($script:KbPxConfig.ProxmoxHost) has no path" }
    return $l
}

function Test-KbPxSnippets {
    if ((([string](Get-KbPxLocal).content) -split ',') -contains 'snippets') { return 'done' }
    return 'todo'
}

function Add-KbPxSnippets {
    $l = Get-KbPxLocal
    $have = @(([string]$l.content -split ',') | Where-Object { $_ })
    if ($have -contains 'snippets') { return }
    Add-KbPxHostChange @{ Kind = 'snippets'; Storage = 'local'; Before = ($have -join ',') }
    $null = Invoke-KbPx -Command "pvesm set local --content $((@($have) + 'snippets') -join ',')"
    Write-KbLine info "added snippets to storage local's content on $($script:KbPxConfig.ProxmoxHost) (recorded; -Uninstall takes it out)"
}

# ---- Step 5: the image, fetched and checked on the host (spec 5.6 step 3)
function Get-KbPxImagePath {
    $pin = (Get-KbPins).ubuntu
    $name = Split-Path -Leaf ([Uri]$pin.Url).AbsolutePath
    return (([string](Get-KbPxLocal).path).TrimEnd('/') + "/template/kit/$name")
}

function Test-KbPxImage {
    $p = Get-KbPxImagePath
    $r = Invoke-KbPx -Command "sha256sum '$p'" -AllowFail -TimeoutSec 600
    if ($r.Exit -eq 0 -and ([string]$r.Out).Trim() -match '^([0-9a-f]{64})\s' -and $Matches[1] -eq ([string](Get-KbPins).ubuntu.Sha256).ToLowerInvariant()) { return 'done' }
    return 'todo'
}

function Save-KbPxImage {
    $pin = (Get-KbPins).ubuntu
    $want = ([string]$pin.Sha256).ToLowerInvariant()
    $p = Get-KbPxImagePath
    $dir = $p.Substring(0, $p.LastIndexOf('/'))
    $name = $p.Substring($p.LastIndexOf('/') + 1)
    $sh = @(
        'set -u'
        "cd '$dir' 2>/dev/null || { mkdir -p '$dir' && cd '$dir'; } || exit 2"
        "rm -f '$name.part' kit-SHA256SUMS"
        "curl -fsSL --retry 3 --connect-timeout 20 -o kit-SHA256SUMS '$($pin.SumsUrl)' || { echo 'SHA256SUMS: download failed' >&2; exit 3; }"
        "sum=`$(grep -E '^[0-9a-fA-F]{64} [ *]$([regex]::Escape($name))`$' kit-SHA256SUMS | cut -c1-64 | tr 'A-F' 'a-f')"
        'rm -f kit-SHA256SUMS'
        "[ `"`$sum`" = '$want' ] || { echo `"Ubuntu SHA256SUMS says '`$sum' for $name, the pin says $want; nothing downloaded`" >&2; exit 4; }"
        "curl -fsSL --retry 3 --connect-timeout 20 -o '$name.part' '$($pin.Url)' || { rm -f '$name.part'; echo 'the image download failed' >&2; exit 5; }"
        "echo '$want  $name.part' | sha256sum -c --status || { rm -f '$name.part'; echo 'sha256 mismatch on the image; the file was deleted' >&2; exit 6; }"
        "mv '$name.part' '$name'"
    ) -join "`n"
    $null = Invoke-KbPx -Command 'sh -s' -InputText ($sh + "`n") -TimeoutSec 3600
}

# ---- The cluster's VMs
function Get-KbPxResources {
    $o = (ConvertFrom-KbPxJson ([string](Invoke-KbPx -Command 'pvesh get /cluster/resources --type vm --output-format json').Out) 'cluster resources')
    return @(@($o) | Where-Object { $_ -is [hashtable] })
}

function Get-KbPxVmConfig([string]$Node, [int]$Vmid) {
    $r = Invoke-KbPx -Command "pvesh get /nodes/$Node/qemu/$Vmid/config --output-format json" -AllowFail
    if ($r.Exit -ne 0) { return $null }
    return (ConvertFrom-KbPxJson ([string]$r.Out) "VM $Vmid's config")
}

# '' when the VM is this record's; otherwise why not.
function Test-KbPxOwned($Cfg, [hashtable]$Record, [int]$Vmid) {
    $c = $script:KbPxConfig
    if ($Vmid -lt [int]$c.VmidMin -or $Vmid -gt [int]$c.VmidMax) { return "VMID $Vmid is outside $($c.VmidMin)-$($c.VmidMax)" }
    if (-not $Cfg) { return "VM $Vmid has no config" }
    if (@(([string]$Cfg.tags) -split '[;, ]+') -notcontains 'kit-bootstrap') { return "VM $Vmid has no kit-bootstrap tag" }
    if ([string]$Cfg.name -ne [string]$Record.VmName) { return "VM $Vmid is named '$($Cfg.name)', not $($Record.VmName)" }
    if ([string]$Cfg.description -notmatch ('(^|\s)run=' + [regex]::Escape([string]$Record.RunId) + '(\s|$)')) { return "VM $Vmid's description doesn't carry this install's run id" }
    return ''
}

function Get-KbPxFreeVmid {
    $c = $script:KbPxConfig
    $used = @(Get-KbPxResources | ForEach-Object { [int]$_.vmid })
    for ($i = [int]$c.VmidMin; $i -le [int]$c.VmidMax; $i++) { if ($used -notcontains $i) { return $i } }
    throw "every VMID in $($c.VmidMin)-$($c.VmidMax) is taken on $($c.ProxmoxHost); the bootstrap uses no other"
}

# ---- The seed as snippets on local, and the VM's network
function Get-KbPxSnippets([int]$Vmid) {
    $dir = ([string](Get-KbPxLocal).path).TrimEnd('/') + '/snippets'
    $s = @{ Dir = $dir }
    foreach ($k in 'user', 'network', 'meta') { $s[$k] = "$dir/kit-$Vmid-$k.yaml" }
    $s.Cicustom = (@('user', 'network', 'meta') | ForEach-Object { "$_=local:snippets/kit-$Vmid-$_.yaml" }) -join ','
    return $s
}

# -ProxmoxIp is Proxmox's own ipconfig0 form, <ip>/<prefix>,gw=<gateway>; $null for DHCP.
function ConvertFrom-KbPxIp([string]$Text) {
    if (-not $Text) { return $null }
    if ($Text -notmatch '^(\d{1,3}(\.\d{1,3}){3})/(\d{1,2}),gw=(\d{1,3}(\.\d{1,3}){3})$') { throw "-ProxmoxIp '$Text' is not <ip>/<prefix>,gw=<gateway> (for example 192.168.1.50/24,gw=192.168.1.1)" }
    foreach ($a in $Matches[1], $Matches[4]) { $null = [Net.IPAddress]::Parse($a) }
    if ([int]$Matches[3] -lt 1 -or [int]$Matches[3] -gt 32) { throw "-ProxmoxIp '$Text' has prefix /$($Matches[3])" }
    return @{ Ip = $Matches[1]; Prefix = [int]$Matches[3]; Gateway = $Matches[4] }
}

# Our own network-config (B1 call): match the virtio NIC by driver, not MAC, so a new MAC still gets a network once
# cloud-init is off; DHCP's client id is the MAC, so a new MAC gets a new lease.
function Get-KbPxNetworkConfig {
    $c = $script:KbPxConfig
    $ip = ConvertFrom-KbPxIp $c.ProxmoxIp
    $l = @('version: 2', 'ethernets:', '  kit0:', '    match:', '      driver: virtio_net', '    dhcp6: false')
    if ($ip) {
        $dns = (@($c.Dns) | ForEach-Object { [string]$_ }) -join ', '
        $l += @('    dhcp4: false', "    addresses: [$($ip.Ip)/$($ip.Prefix)]", '    routes:', '      - to: default', "        via: $($ip.Gateway)", '    nameservers:', "      addresses: [$dns]")
    } else {
        $l += @('    dhcp4: true', '    dhcp-identifier: mac')
    }
    return (($l -join "`n") + "`n")
}

function Get-KbPxIpconfig0 {
    $ip = ConvertFrom-KbPxIp $script:KbPxConfig.ProxmoxIp
    if ($ip) { return "ip=$($ip.Ip)/$($ip.Prefix),gw=$($ip.Gateway)" }
    return 'ip=dhcp'
}

function Get-KbPxNet0 {
    $c = $script:KbPxConfig
    Assert-KbPxWord 'ProxmoxBridge' $c.ProxmoxBridge
    $n = "virtio,bridge=$($c.ProxmoxBridge)"
    if ("$($c.ProxmoxVlan)") {
        $t = 0
        if (-not [int]::TryParse("$($c.ProxmoxVlan)", [ref]$t) -or $t -lt 1 -or $t -gt 4094) { throw "ProxmoxVlan '$($c.ProxmoxVlan)' is not a VLAN id (1-4094)" }
        $n += ",tag=$t"
    }
    return $n
}

function Test-KbPxSnippetFiles([int]$Vmid) {
    $s = Get-KbPxSnippets $Vmid
    foreach ($k in 'user', 'network', 'meta') { if ((Invoke-KbPx -Command "test -f '$($s[$k])'" -AllowFail).Exit -ne 0) { return $false } }
    return $true
}

# The three snippets, root-only (umask 077), their text on ssh's stdin, never on a command line. The VM's host key
# is pinned under its alias, so the address can change and a changed key is still refused.
function Write-KbPxSeed([hashtable]$Record) {
    $c = $script:KbPxConfig
    $f = Get-KbPxFiles
    $secret = Get-KbSecret $f.TokenName
    if (-not $secret) { throw "the K3s token is not in Credential Manager ($($f.TokenName))" }
    $token = ConvertFrom-KbSecureString $secret
    Register-KbSecret $token
    $ip = ConvertFrom-KbPxIp $c.ProxmoxIp
    $seedConfig = @{}
    foreach ($k in $c.Keys) { $seedConfig[$k] = $c[$k] }
    $seedConfig.ProxmoxIp = if ($ip) { $ip.Ip } else { '' }
    $hk = New-KbHostKey -Name $c.Name
    $seed = New-KbSeed -Config $seedConfig -PublicKey (New-KbSshKey).Public -Token $token -Target proxmox -HostKey $hk -RunId $Record.RunId
    $s = Get-KbPxSnippets ([int]$Record.VmId)
    $text = @{ user = $seed['user-data']; network = (Get-KbPxNetworkConfig); meta = $seed['meta-data'] }
    foreach ($k in 'user', 'network', 'meta') {
        $null = Invoke-KbPx -Command "umask 077; mkdir -p '$($s.Dir)'; cat > '$($s[$k])'" -InputText (([string]$text[$k]) -replace "`r`n", "`n")
    }
    Set-KbKnownHost -HostName $f.Alias -PublicKey $hk.Public
}

# ---- Step 7: the VM (spec 5.6 step 4)
function Test-KbPxVm {
    $c = $script:KbPxConfig
    $rec = Get-KbPxRecord
    $res = @(Get-KbPxResources)
    if ($rec -and $rec.VmId) {
        $r = @($res | Where-Object { [int]$_.vmid -eq [int]$rec.VmId })
        if (-not $r.Count) { return (New-KbUnknown "the VM this install made (VMID $($rec.VmId)) is gone from $($c.ProxmoxHost); run with -Remove to clear its record, then run again") }
        $why = Test-KbPxOwned (Get-KbPxVmConfig $r[0].node ([int]$rec.VmId)) $rec ([int]$rec.VmId)
        if ($why) { return (New-KbUnknown "$why; nothing was touched") }
        if ($rec.VmComplete) { return 'done' }
        return 'todo'
    }
    foreach ($n in @($res | Where-Object { [string]$_.name -eq $c.Name })) {
        $mine = $rec -and -not (Test-KbPxOwned (Get-KbPxVmConfig $n.node ([int]$n.vmid)) $rec ([int]$n.vmid))
        if (-not $mine) { return (New-KbUnknown "a VM named $($c.Name) exists on $($c.ProxmoxHost) (VMID $($n.vmid)) that this install did not make (no run record names it); nothing was touched") }
    }
    return 'todo'
}

function Get-KbPxSizeMiB([string]$Disk) {
    if ($Disk -notmatch '(^|,)size=(\d+(\.\d+)?)([KMGT])') { return 0 }
    $mult = @{ K = 1 / 1024; M = 1; G = 1024; T = 1048576 }[$Matches[4]]
    return [double]$Matches[2] * $mult
}

# Creates the VM, or finishes the recorded one. The record (with its RunId) exists before qm create, and the VMID is
# saved right after it, so an interrupted run is picked up by its VMID and never builds a second VM.
function New-KbPxVm {
    $c = $script:KbPxConfig
    $rec = Use-KbPxRecord
    Assert-KbPlainValue 'VM name' $c.Name
    $st = Get-KbPxStorage
    if (-not $st) { throw "no storage for the VM's disk on $($c.ProxmoxHost)" }
    $sname = [string]$st.storage
    if (-not $rec.VmId) {
        $adopt = @(Get-KbPxResources | Where-Object { [string]$_.name -eq $c.Name } | Where-Object { -not (Test-KbPxOwned (Get-KbPxVmConfig $_.node ([int]$_.vmid)) $rec ([int]$_.vmid)) })
        if ($adopt.Count) {
            $rec.VmId = [int]$adopt[0].vmid
        } else {
            $vmid = Get-KbPxFreeVmid
            $null = Invoke-KbPx -Command ("qm create $vmid --name $($c.Name) --tags kit-bootstrap --description run=$($rec.RunId) --ostype l26 " +
                "--cores $([int]$c.Cpu) --memory $([int]$c.MemoryGiB * 1024) --balloon 0 --net0 $(Get-KbPxNet0) --agent 1 --scsihw virtio-scsi-single")
            $rec.VmId = $vmid
        }
        Save-KbRunRecord $rec
    }
    $vmid = [int]$rec.VmId
    $cfg = Get-KbPxVmConfig (Get-KbPxNode) $vmid
    $why = Test-KbPxOwned $cfg $rec $vmid
    if ($why) { throw "$why; nothing was touched" }
    if (-not $rec.Ready -and (-not (Test-KbPxSnippetFiles $vmid) -or -not (Test-KbKnownHostName (Get-KbPxFiles).Alias))) { Write-KbPxSeed $rec }
    if (-not $cfg.scsi0) {
        $null = Invoke-KbPx -Command "qm set $vmid --scsi0 ${sname}:0,import-from=$(Get-KbPxImagePath),discard=on" -TimeoutSec 1800
        $cfg = Get-KbPxVmConfig (Get-KbPxNode) $vmid
    }
    if ((Get-KbPxSizeMiB ([string]$cfg.scsi0)) -lt [int]$c.DiskGiB * 1024) { $null = Invoke-KbPx -Command "qm disk resize $vmid scsi0 $([int]$c.DiskGiB)G" }
    if (-not $cfg.ide2) { $null = Invoke-KbPx -Command "qm set $vmid --ide2 ${sname}:cloudinit" }
    $s = Get-KbPxSnippets $vmid
    $null = Invoke-KbPx -Command "qm set $vmid --cicustom $($s.Cicustom) --ipconfig0 $(Get-KbPxIpconfig0) --boot order=scsi0"
    $rec.VmComplete = $true
    Save-KbRunRecord $rec
}

# ---- Steps 8 and 9: running, and the address (spec 5.6 step 5)
function Get-KbPxStatus([int]$Vmid) {
    $o = ([string](Invoke-KbPx -Command "qm status $Vmid").Out).Trim()
    if ($o -match '^status:\s*(\S+)') { return $Matches[1] }
    return $o
}

function Test-KbPxRunning {
    $rec = Get-KbPxRecord
    if (-not ($rec -and $rec.VmId)) { return 'todo' }
    $s = Get-KbPxStatus ([int]$rec.VmId)
    if ($s -eq 'running') { return 'done' }
    if ($s -eq 'stopped') { return 'todo' }
    return (New-KbUnknown "VM $($rec.VmId) is $s")
}

# The guest agent's IPv4 on the interface whose MAC is net0's; '' when the agent doesn't answer yet.
function Get-KbPxAddress([int]$Vmid) {
    $cfg = Get-KbPxVmConfig (Get-KbPxNode) $Vmid
    if (-not $cfg -or [string]$cfg.net0 -notmatch '=([0-9A-Fa-f]{2}(:[0-9A-Fa-f]{2}){5})') { return '' }
    $mac = $Matches[1].ToLowerInvariant()
    $r = Invoke-KbPx -Command "qm guest cmd $Vmid network-get-interfaces" -AllowFail -TimeoutSec 60
    if ($r.Exit -ne 0) { return '' }
    try { $ifs = @(([string]$r.Out | ConvertFrom-Json)) } catch { return '' }
    foreach ($i in $ifs) {
        if (([string]$i.'hardware-address').ToLowerInvariant() -ne $mac) { continue }
        foreach ($a in @($i.'ip-addresses')) {
            if ([string]$a.'ip-address-type' -eq 'ipv4' -and [string]$a.'ip-address' -notmatch '^(127|169\.254)\.') { return [string]$a.'ip-address' }
        }
    }
    return ''
}

function Get-KbPxWantedAddress([int]$Vmid) {
    $ip = ConvertFrom-KbPxIp $script:KbPxConfig.ProxmoxIp
    if ($ip) { return $ip.Ip }
    return (Get-KbPxAddress $Vmid)
}

function Test-KbPxAddressStep {
    $rec = Get-KbPxRecord
    if (-not ($rec -and $rec.VmId)) { return 'todo' }
    $a = Get-KbPxWantedAddress ([int]$rec.VmId)
    if ($a -and $a -eq [string]$rec.Address) { return 'done' }
    return 'todo'
}

function Set-KbPxAddress {
    $c = $script:KbPxConfig
    $rec = Use-KbPxRecord
    $deadline = [DateTime]::UtcNow.AddMinutes([int]$c.WaitMinutes)
    while (-not ($a = Get-KbPxWantedAddress ([int]$rec.VmId))) {
        if ([DateTime]::UtcNow -ge $deadline) { throw "VM $($rec.VmId)'s guest agent gave no IPv4 address in $($c.WaitMinutes) minutes" }
        Wait-KbSleep 5
    }
    if ($rec.Address -and $rec.Address -ne $a) { Write-KbLine info "VM $($c.Name)'s address changed from $($rec.Address) to $a" }
    $rec.Address = $a
    Save-KbRunRecord $rec
}

# ---- Steps 10 to 12: K3s Ready, the kubeconfig, PATH and KUBECONFIG
function Wait-KbPxCluster {
    $c = $script:KbPxConfig
    $rec = Use-KbPxRecord
    $w = Wait-KbCluster -HostName $rec.Address -TimeoutMin ([int]$c.WaitMinutes) -Options @("HostKeyAlias=$((Get-KbPxFiles).Alias)")
    if ($w.State -ne 'done') { throw $w.Reason }
    $rec.Ready = $true
    Save-KbRunRecord $rec
}

function Test-KbPxKubeconfig {
    $f = Get-KbPxFiles
    if (-not $f.Server -or -not (Test-KbKubeconfigFile -Path $f.Kubeconfig -Server $f.Server -Context $f.Context)) { return 'todo' }
    return (Wait-KbKubeconfigReady -Path $f.Kubeconfig -TimeoutMin ([int]$script:KbPxConfig.WaitMinutes) -Server $f.Server)
}

# A kubeconfig this run already saved only has its server: rewritten (an address change, spec 5.6); otherwise it is
# read from the VM.
function Save-KbPxKubeconfig {
    $f = Get-KbPxFiles
    $rec = Get-KbPxRecord
    if ((Test-Path -LiteralPath $f.Kubeconfig) -and (Test-KbKubeconfigFile -Path $f.Kubeconfig -Server (([regex]::Match([IO.File]::ReadAllText($f.Kubeconfig), '(?m)^\s*server:\s*(\S+)')).Groups[1].Value) -Context $f.Context)) {
        Save-KbKubeconfig -Raw ([IO.File]::ReadAllText($f.Kubeconfig)) -Server $f.Server -Context $f.Context -Path $f.Kubeconfig
        Write-KbLine info "$($f.Kubeconfig) now points at $($f.Server)"
        return
    }
    $raw = Read-KbKubeconfig -HostName $rec.Address -Options @("HostKeyAlias=$($f.Alias)")
    Save-KbKubeconfig -Raw $raw -Server $f.Server -Context $f.Context -Path $f.Kubeconfig
}

function Test-KbPxUserEnv {
    $f = Get-KbPxFiles
    $bin = (Get-KbPaths).Bin.TrimEnd('\')
    $path = @(([string](Get-KbUserEnv -Name 'Path')) -split ';' | ForEach-Object { $_.Trim().TrimEnd('\') })
    $kube = @(([string](Get-KbUserEnv -Name 'KUBECONFIG')) -split ';' | ForEach-Object { $_.Trim() })
    if (($path -contains $bin) -and ($kube -contains $f.Kubeconfig)) { return 'done' }
    return 'todo'
}

# ---- The steps
function Get-KbPxSteps([hashtable]$Config, [string]$ProxmoxHost) {
    $c = Set-KbPxConfig $Config $ProxmoxHost
    $h = $c.ProxmoxHost
    return @(
        (New-KbStep -Name 'SSH key' -Phase cluster -Check { $k = (Get-KbPaths).SshKey; if ((Test-Path -LiteralPath $k) -and (Test-Path -LiteralPath "$k.pub")) { 'done' } else { 'todo' } } -Do { $null = New-KbSshKey })
        (New-KbStep -Name "Key on $h" -Phase cluster -Check { Test-KbPxKey } -Do { Add-KbPxKey })
        (New-KbStep -Name "Preflight $h" -Phase cluster -Check { Test-KbPxPreflight } -Do { })
        (New-KbStep -Name 'Snippets on local' -Phase cluster -Check { Test-KbPxSnippets } -Do { Add-KbPxSnippets })
        (New-KbStep -Name "Ubuntu image on $h" -Phase cluster -Check { Test-KbPxImage } -Do { Save-KbPxImage })
        (New-KbStep -Name 'kubectl' -Phase cluster -Check { if (Test-KbPinnedFile -Path (Get-KbPxFiles).Kubectl -Pin (Get-KbPins).kubectl) { 'done' } else { 'todo' } } -Do { $null = Save-KbDownload -Pin (Get-KbPins).kubectl -Name 'kubectl.exe' -Directory (Get-KbPaths).Bin })
        (New-KbStep -Name 'K3s token' -Phase cluster -Check { if (Get-KbSecret (Get-KbPxFiles).TokenName) { 'done' } else { 'todo' } } -Do { New-KbHvToken -Name (Get-KbPxFiles).TokenName })
        (New-KbStep -Name "VM $($c.Name)" -Phase cluster -Check { Test-KbPxVm } -Do { New-KbPxVm })
        (New-KbStep -Name 'VM running' -Phase cluster -Check { Test-KbPxRunning } -Do { $null = Invoke-KbPx -Command "qm start $((Get-KbPxRecord).VmId)" })
        (New-KbStep -Name 'Address' -Phase cluster -Check { Test-KbPxAddressStep } -Do { Set-KbPxAddress })
        (New-KbStep -Name 'K3s Ready' -Phase cluster -Check { $r = Get-KbPxRecord; if ($r -and $r.Ready) { 'done' } else { 'todo' } } -Do { Wait-KbPxCluster })
        (Get-KbLonghornSteps -Config $Config -Target proxmox -Part disk)
        (New-KbStep -Name 'Kubeconfig' -Phase cluster -Check { Test-KbPxKubeconfig } -Do { Save-KbPxKubeconfig })
        (New-KbStep -Name 'PATH and KUBECONFIG' -Phase cluster -Check { Test-KbPxUserEnv } -Do { $null = Add-KbUserPath -Dir (Get-KbPaths).Bin; $null = Set-KbUserKubeconfig })
    )
}

# ---- -Remove: the VM this host's record names, kept or throwaway, only after the host shows
# its tag, name, RunId and range all match; then its snippets, and on the PC its known_hosts line, kubeconfig, token,
# MCP entries and the record. The host record stays. Returns the exit code.
function Remove-KbPxRun([hashtable]$Config) {
    $c = Set-KbPxConfig $Config ''
    $f = Get-KbPxFiles
    $rec = Get-KbPxRecord
    if (-not $rec) {
        # A kept VM removed earlier leaves its Longhorn disk's holder; -Remove -RemoveData deletes that too.
        if ($Config.RemoveData) { return (Remove-KbPxLonghornHolder $Config) }
        Write-KbLine ok "proxmox: nothing to remove (no run record for $($c.Name) on $($c.ProxmoxHost))"
        return 0
    }
    if ($rec.VmId) {
        $vmid = [int]$rec.VmId
        $r = @(Get-KbPxResources | Where-Object { [int]$_.vmid -eq $vmid })
        if ($r.Count) {
            $why = Test-KbPxOwned (Get-KbPxVmConfig $r[0].node $vmid) $rec $vmid
            if ($why) { Write-KbLine fail "$why; nothing was removed"; return 1 }
            if ((Get-KbPxStatus $vmid) -ne 'stopped') { $null = Invoke-KbPx -Command "qm stop $vmid" -TimeoutSec 300 }
            Disconnect-KbPxLonghornDisk -Vmid $vmid -Node $r[0].node
            $null = Invoke-KbPx -Command "qm destroy $vmid --purge" -TimeoutSec 600
            Write-KbLine ok "VM $($rec.VmName) ($vmid) removed from $($c.ProxmoxHost)"
        } else { Write-KbLine info "VM $($rec.VmName) ($vmid) is already gone from $($c.ProxmoxHost)" }
        $s = Get-KbPxSnippets $vmid
        $null = Invoke-KbPx -Command "rm -f '$($s.user)' '$($s.network)' '$($s.meta)'"
        Write-KbLine ok "its snippets removed"
        Remove-KbKnownHost -HostName $f.Alias
    }
    if (Test-Path -LiteralPath $f.Kubeconfig) { Remove-Item -LiteralPath $f.Kubeconfig -Force }
    $cur = [string](Get-KbUserEnv -Name 'KUBECONFIG')
    if ($cur) {
        $keep = @($cur -split ';' | Where-Object { $_ -and $_ -ne $f.Kubeconfig })
        if (($keep -join ';') -ne $cur) { Set-KbUserEnv -Name 'KUBECONFIG' -Value ($keep -join ';') }
    }
    Invoke-KbCredDelete -Target $f.TokenName
    Remove-KbMcp -Target $f.Slot -Kubeconfig $f.Kubeconfig
    Remove-Item -LiteralPath (Get-KbRunRecordPath 'proxmox' $c.ProxmoxHost $c.Name) -Force
    $held = Remove-KbPxLonghornHolder $Config
    Write-KbLine ok "proxmox: removed what this install made for $($c.Name); the host changes stay (-Uninstall reverts them)"
    return [int]$held
}

# ---- -Uninstall: refused while any VM record for the host remains. Otherwise snippets
# comes out of local's content (only if this install added it), then the exact key line, then the record.
function Uninstall-KbPxHostChanges([hashtable]$Config) {
    $c = Set-KbPxConfig $Config ''
    $h = $c.ProxmoxHost
    $vms = @(Get-KbPxVmRecords | Where-Object { $_.Host -eq $h })
    if ($vms.Count) {
        $names = ($vms | ForEach-Object { $_.VmName }) -join ', '
        $data = if (@($vms | Where-Object { $_.Role -eq 'longhorn-holder' }).Count) { ' (-Remove -RemoveData for a Longhorn disk''s holder, <name>-longhorn)' } else { '' }
        Write-KbLine fail "$h still has VMs this install made ($names): run -Remove for each first$data; nothing was changed"
        return 1
    }
    $rec = Get-KbPxHostRecord
    if (-not $rec) { Write-KbLine ok "proxmox: nothing to uninstall on $h (no host record)"; return 0 }
    if (Test-KbOtPxMade) { Remove-KbOtPxHost; $rec = Get-KbPxHostRecord }   # one a -Remove couldn't take off
    $snip = @($rec.HostChanges | Where-Object { $_.Kind -eq 'snippets' })
    if ($snip.Count) {
        $have = @(([string](Get-KbPxLocal).content -split ',') | Where-Object { $_ })
        if ($have -contains 'snippets') {
            $null = Invoke-KbPx -Command "pvesm set local --content $(@($have | Where-Object { $_ -ne 'snippets' }) -join ',')"
            Write-KbLine ok "snippets taken out of storage local's content on $h"
        }
    }
    foreach ($k in @($rec.HostChanges | Where-Object { $_.Kind -eq 'authorized_keys' })) {
        Assert-KbPlainValue 'the recorded key line' $k.Line
        $sh = @(
            'set -eu'
            'f=/root/.ssh/authorized_keys'
            '[ -f "$f" ] || exit 0'
            't=$(mktemp)'
            "grep -vxF -- '$($k.Line)' `"`$f`" > `"`$t`" || true"
            'cat "$t" > "$f"'
            'rm -f "$t"'
        ) -join "`n"
        $null = Invoke-KbPx -Command 'sh -s' -InputText ($sh + "`n")
        Write-KbLine ok "this PC's key ($($k.Fingerprint)) taken out of root@${h}'s authorized_keys"
    }
    Remove-KbKnownHost -HostName $h
    Remove-Item -LiteralPath (Get-KbRunRecordPath 'proxmox' $h '.host') -Force
    Write-KbLine ok "proxmox: $h is back as it was before this install"
    return 0
}

# The cluster steps (Longhorn's disk among them, after K3s Ready), Cilium, Longhorn's node, Flux, the USB stick backups'
# tunnel and the collector (42-Collector.ps1; the last cluster steps, kept VMs only), then the MCP phase on this slot's kubeconfig.
$script:KbTargets['proxmox'] = { param($Config) Get-KbPxSteps $Config ([string]$Config.ProxmoxHost); $f = Get-KbPxFiles; Get-KbCiliumSteps -Config $Config -Kubeconfig $f.Kubeconfig; Get-KbLonghornSteps -Config $Config -Target proxmox -Part node; Get-KbFluxSteps -Config $Config -Kubeconfig $f.Kubeconfig; Get-KbBackupTunnelSteps -Config $Config; Get-KbCollectorSteps -Config $Config -Target proxmox -Kubeconfig $f.Kubeconfig; Get-KbMcpSteps -Config $Config -Target $f.Slot -Kubeconfig $f.Kubeconfig }
$script:KbRemovers['proxmox'] = { param($Config) $x = @(Remove-KbPxRun $Config)[-1]; if ($Config.Throwaway) { $x } else { Update-KbOtAfterRemove 'proxmox' (Remove-KbOtPx $x) } }
$script:KbUninstallers['proxmox'] = { param($Config) Uninstall-KbPxHostChanges $Config }

# ---- src/30-Mcp.ps1 ----
# The Kubernetes MCP server and the two Claude clients. Every step is phase mcp:
# it runs once the cluster is Ready, and its pending or unknown counts as a failure but never undoes the cluster.
# - The pinned kubernetes-mcp-server v0.1.3 takes no runtime flags, only TOML: a file per
#   target, k8s-<target>.toml, names that target's kubeconfig and turns multi-cluster off. Both clients run
#   "<exe> --config <that file>".
# - Claude Code: claude from PATH, else %USERPROFILE%\.local\bin (question 3). Its entry is read from .claude.json and
#   written only by "claude mcp add --scope user"; a different entry is reported, never replaced.
# - Claude Desktop: every config folder found (none at all is skipped). A dated backup before each
#   write; an unreadable or invalid file, or keys that differ only in case, is left untouched.
# - JSON is read with .NET's JavaScriptSerializer, never ConvertFrom-Json: its dictionaries are case-sensitive, so
#   a case-only duplicate is seen and reported instead of failing the parse.

# ---- JSON
function Initialize-KbJson {
    if (-not ('System.Web.Script.Serialization.JavaScriptSerializer' -as [type])) { Add-Type -AssemblyName System.Web.Extensions }
}

# Objects come back as Dictionary[string,object], arrays as object[]. Throws on invalid JSON.
function ConvertFrom-KbJson([string]$Text) {
    Initialize-KbJson
    $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = [int]::MaxValue
    $js.RecursionLimit = 1000
    return , $js.DeserializeObject($Text)
}

function ConvertTo-KbJsonString([string]$s) {
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('"')
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '"' { [void]$sb.Append('\"') }
            '\' { [void]$sb.Append('\\') }
            "`n" { [void]$sb.Append('\n') }
            "`r" { [void]$sb.Append('\r') }
            "`t" { [void]$sb.Append('\t') }
            default {
                if ([int]$ch -lt 0x20) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) } else { [void]$sb.Append($ch) }
            }
        }
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

# JSON text, two-space indented (or one line with -Compress). Dictionaries keep their key order.
function ConvertTo-KbJson($Value, [switch]$Compress, [int]$Indent = 0) {
    $nl = if ($Compress) { '' } else { "`n" }
    $pad = if ($Compress) { '' } else { '  ' * ($Indent + 1) }
    $end = if ($Compress) { '' } else { '  ' * $Indent }
    $sep = if ($Compress) { ':' } else { ': ' }
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { return $(if ($Value) { 'true' } else { 'false' }) }
    if ($Value -is [string] -or $Value -is [char]) { return (ConvertTo-KbJsonString ([string]$Value)) }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [single]) {
        return ([IFormattable]$Value).ToString($null, [Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [Collections.IDictionary]) {
        if ($Value.Count -eq 0) { return '{}' }
        $parts = foreach ($k in @($Value.Keys)) { $pad + (ConvertTo-KbJsonString ([string]$k)) + $sep + (ConvertTo-KbJson $Value[$k] -Compress:$Compress -Indent ($Indent + 1)) }
        return '{' + $nl + (@($parts) -join (',' + $nl)) + $nl + $end + '}'
    }
    if ($Value -is [Collections.IEnumerable]) {
        $items = @($Value)
        if ($items.Count -eq 0) { return '[]' }
        $parts = foreach ($i in $items) { $pad + (ConvertTo-KbJson $i -Compress:$Compress -Indent ($Indent + 1)) }
        return '[' + $nl + (@($parts) -join (',' + $nl)) + $nl + $end + ']'
    }
    return (ConvertTo-KbJsonString ([string]$Value))
}

# The first key, anywhere in the document, that has a twin differing only in case; $null when there's none.
function Find-KbCaseDuplicateKey($Value) {
    if ($Value -is [Collections.IDictionary]) {
        $seen = @{}
        foreach ($k in @($Value.Keys)) {
            $low = ([string]$k).ToLowerInvariant()
            if ($seen.ContainsKey($low)) { return [string]$k }
            $seen[$low] = $true
            $d = Find-KbCaseDuplicateKey $Value[$k]
            if ($d) { return $d }
        }
    } elseif ($Value -is [Collections.IEnumerable] -and $Value -isnot [string]) {
        foreach ($i in @($Value)) { $d = Find-KbCaseDuplicateKey $i; if ($d) { return $d } }
    }
    return $null
}

# A JSON file as @{ State = 'missing'|'ok'|'bad'; Data; Reason }. Nothing is written.
function Read-KbJsonFile([string]$Path, [switch]$CheckCase) {
    if (-not (Test-Path -LiteralPath $Path)) { return @{ State = 'missing'; Data = $null; Reason = '' } }
    try { $text = [IO.File]::ReadAllText($Path) } catch {
        return @{ State = 'bad'; Data = $null; Reason = "$Path could not be read ($($_.Exception.Message)); nothing was written" }
    }
    if (-not $text.Trim()) { return @{ State = 'ok'; Data = (New-Object 'System.Collections.Generic.Dictionary[string,object]'); Reason = '' } }
    try { $data = ConvertFrom-KbJson $text } catch {
        return @{ State = 'bad'; Data = $null; Reason = "$Path is not valid JSON; it was left untouched" }
    }
    if ($data -isnot [Collections.IDictionary]) { return @{ State = 'bad'; Data = $null; Reason = "$Path is not a JSON object; it was left untouched" } }
    if ($CheckCase) {
        $dup = Find-KbCaseDuplicateKey $data
        if ($dup) { return @{ State = 'bad'; Data = $null; Reason = "$Path has keys that differ only in case ($dup); it was left untouched" } }
    }
    return @{ State = 'ok'; Data = $data; Reason = '' }
}

# UTF-8 without a BOM, through a temporary file, so a failed write never leaves half a config.
function Write-KbTextFile([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.kit-tmp"
    [IO.File]::WriteAllText($tmp, $Text, (New-Object Text.UTF8Encoding $false))
    if (Test-Path -LiteralPath $Path) { [IO.File]::Copy($tmp, $Path, $true); Remove-Item -LiteralPath $tmp -Force }
    else { Move-Item -LiteralPath $tmp -Destination $Path }
}

# ---- Files and the entry both clients get
function Get-KbMcpFiles([string]$Target, [string]$Kubeconfig) {
    $p = Get-KbPaths
    $name = "k8s-$Target"
    $exe = Join-Path $p.Bin 'kubernetes-mcp-server.exe'
    $toml = Join-Path $p.Root "mcp\$name.toml"
    return @{ Name = $name; Exe = $exe; Toml = $toml; Kubeconfig = $Kubeconfig; Args = @('--config', $toml) }
}

function Get-KbMcpTomlText([string]$Kubeconfig) {
    $esc = $Kubeconfig.Replace('\', '\\').Replace('"', '\"')
    return (@(
        '# Written by kit-bootstrap. kubernetes-mcp-server v0.1.3 reads its settings only from TOML:'
        '# this target''s kubeconfig and nothing else (multi-cluster off). A rerun rewrites it when it differs.'
        "kubeconfig = `"$esc`""
        'cluster_provider_strategy = "disabled"'
    ) -join "`n") + "`n"
}

# Same command (paths compared case-insensitively) and the same arguments in order.
function Test-KbSameEntry($Entry, [hashtable]$Files) {
    if ($Entry -isnot [Collections.IDictionary]) { return $false }
    if (-not ([string]$Entry['command'] -ieq $Files.Exe)) { return $false }
    $have = @($Entry['args'] | ForEach-Object { [string]$_ })
    if ($have.Count -ne $Files.Args.Count) { return $false }
    for ($i = 0; $i -lt $have.Count; $i++) { if ($have[$i] -ne $Files.Args[$i]) { return $false } }
    return $true
}

# The entry named $Name in a mcpServers dictionary: @{ State = 'absent'|'same'|'different'|'case'; Key; Command }.
function Get-KbEntryState($Servers, [hashtable]$Files) {
    if ($null -eq $Servers) { return @{ State = 'absent' } }
    if ($Servers.ContainsKey($Files.Name)) {
        $e = $Servers[$Files.Name]
        if (Test-KbSameEntry $e $Files) { return @{ State = 'same' } }
        $cmd = if ($e -is [Collections.IDictionary]) { [string]$e['command'] } else { '?' }
        return @{ State = 'different'; Command = $cmd }
    }
    $twin = @($Servers.Keys | Where-Object { [string]$_ -ieq $Files.Name })
    if ($twin.Count) { return @{ State = 'case'; Key = [string]$twin[0] } }
    return @{ State = 'absent' }
}

function New-KbPending([string]$Reason) { return @{ State = 'pending'; Reason = $Reason } }

# ---- Claude Code
function Get-KbClaudeOnPath {
    $c = @(Get-Command -Name 'claude' -CommandType Application -ErrorAction SilentlyContinue | Where-Object { $_.Source -like '*.exe' })
    if ($c.Count) { return [string]$c[0].Source }
    return $null
}

# claude.exe from PATH, else the native installer's %USERPROFILE%\.local\bin; $null when it's in neither.
function Find-KbClaude {
    $p = Get-KbClaudeOnPath
    if ($p) { return $p }
    $local = Join-Path $env:USERPROFILE '.local\bin\claude.exe'
    if (Test-Path -LiteralPath $local) { return $local }
    return $null
}

function Invoke-KbClaude([string[]]$ArgumentList) {
    $exe = Find-KbClaude
    if (-not $exe) { throw 'Claude Code (claude.exe) was not found' }
    return (Invoke-KbProcess -FilePath $exe -ArgumentList $ArgumentList -TimeoutSec 180)
}

function Get-KbClaudeCodeConfigPath {
    if ($env:CLAUDE_CONFIG_DIR) { return (Join-Path $env:CLAUDE_CONFIG_DIR '.claude.json') }
    return (Join-Path $env:USERPROFILE '.claude.json')
}

function Get-KbClaudeAddLine([hashtable]$Files) {
    return "claude mcp add --scope user $($Files.Name) -- `"$($Files.Exe)`" --config `"$($Files.Toml)`""
}

# The user-scope entry: @{ State = 'absent'|'same'|'different'|'case'|'bad'; ... }.
function Get-KbClaudeCodeEntry([hashtable]$Files) {
    $path = Get-KbClaudeCodeConfigPath
    $j = Read-KbJsonFile -Path $path
    if ($j.State -eq 'missing') { return @{ State = 'absent' } }
    if ($j.State -eq 'bad') { return @{ State = 'bad'; Reason = $j.Reason } }
    $servers = if ($j.Data.ContainsKey('mcpServers')) { $j.Data['mcpServers'] } else { $null }
    if ($null -ne $servers -and $servers -isnot [Collections.IDictionary]) { return @{ State = 'bad'; Reason = "$path has an mcpServers that is not an object" } }
    return (Get-KbEntryState $servers $Files)
}

function Test-KbClaudeCode([hashtable]$Files) {
    if (-not (Find-KbClaude)) {
        return (New-KbPending "Claude Code isn't on PATH or in %USERPROFILE%\.local\bin. Install it, then run: $(Get-KbClaudeAddLine $Files)")
    }
    $e = Get-KbClaudeCodeEntry $Files
    switch ($e.State) {
        'absent' { return 'todo' }
        'bad' { return (New-KbPending $e.Reason) }
        'case' { return (New-KbPending "Claude Code has $($e.Key), which differs from $($Files.Name) only in case; nothing was added") }
        'different' { return (New-KbPending "$($Files.Name) in Claude Code runs $($e.Command), not this install's server; it was left as it is. To use this one: claude mcp remove $($Files.Name) -s user, then run the bootstrap again") }
    }
    # The entry is checked in the config, not with claude mcp get: that says "Not checked (folder not trusted)" in a
    # folder Claude Code hasn't trusted. The pod check proves the server itself reaches the cluster.
    return 'done'
}

function Add-KbClaudeCode([hashtable]$Files) {
    $r = Invoke-KbClaude (@('mcp', 'add', '--scope', 'user', $Files.Name, '--', $Files.Exe) + $Files.Args)
    if ($r.Exit -ne 0) { throw "claude mcp add failed (exit $($r.Exit)): $(Hide-KbSecret (([string]$r.Err) + ([string]$r.Out)).Trim())" }
}

# ---- Claude Desktop
# Its config folders: classic %APPDATA%\Claude, the MSIX package's virtualized LocalCache\Roaming\Claude, and the
# current MSIX build's %LOCALAPPDATA%\Claude-Data\claude_<package id>. A folder holding a .user-data-left.* marker
# has had its data moved and is not read by Desktop, so it's skipped. One config file per folder found.
function Get-KbDesktopConfigPaths {
    $dirs = New-Object System.Collections.Generic.List[string]
    if ($env:APPDATA) { $dirs.Add((Join-Path $env:APPDATA 'Claude')) }
    if ($env:LOCALAPPDATA) {
        $pk = Join-Path $env:LOCALAPPDATA 'Packages'
        if (Test-Path -LiteralPath $pk) {
            foreach ($d in @(Get-ChildItem -LiteralPath $pk -Directory -Filter 'Claude_*' -ErrorAction SilentlyContinue)) { $dirs.Add((Join-Path $d.FullName 'LocalCache\Roaming\Claude')) }
        }
        $data = Join-Path $env:LOCALAPPDATA 'Claude-Data'
        if (Test-Path -LiteralPath $data) {
            foreach ($d in @(Get-ChildItem -LiteralPath $data -Directory -Filter 'claude_*' -ErrorAction SilentlyContinue)) { $dirs.Add($d.FullName) }
        }
    }
    $out = foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d -PathType Container)) { continue }
        if (@(Get-ChildItem -LiteralPath $d -Force -File -Filter '.user-data-left.*' -ErrorAction SilentlyContinue).Count) { continue }
        Join-Path $d 'claude_desktop_config.json'
    }
    return @($out)
}

function Get-KbClaudeProcessPaths { return @(Get-Process -Name 'claude' -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Path }) }

# Desktop, not Claude Code (both are claude.exe): the packaged app or the classic install's folder.
function Test-KbDesktopRunning {
    return [bool](@(Get-KbClaudeProcessPaths | Where-Object { $_ -match '\\WindowsApps\\Claude_|\\AnthropicClaude\\' }).Count)
}

function Get-KbDesktopLogPaths([string]$ConfigPath, [string]$Name) {
    $leaf = "mcp-server-$Name.log"
    $paths = @(Join-Path (Join-Path (Split-Path -Parent $ConfigPath) 'logs') $leaf)
    if ($env:LOCALAPPDATA) { $paths += (Join-Path $env:LOCALAPPDATA "Claude\Logs\$leaf") }
    return $paths
}

# Desktop has loaded the server since the config last changed: a log line stamped after that change shows a
# tools/list reply, either as JSON with "tools":[ or as a server message whose id= answers a tools/list request.
function Test-KbDesktopLoaded([string]$ConfigPath, [string]$Name) {
    $since = (Get-Item -LiteralPath $ConfigPath).LastWriteTimeUtc
    foreach ($log in (Get-KbDesktopLogPaths $ConfigPath $Name)) {
        if (-not (Test-Path -LiteralPath $log)) { continue }
        $ids = @{}
        # Desktop keeps the log open for writing; ReadAllLines refuses such a file, so share it.
        try {
            $fs = New-Object IO.FileStream($log, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try { $sr = New-Object IO.StreamReader($fs); $lines = @($sr.ReadToEnd() -split "`r?`n") } finally { $fs.Dispose() }
        } catch { continue }
        foreach ($l in $lines) {
            if ($l -notmatch '^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z)') { continue }
            $t = [DateTime]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
            if ($t -lt $since) { continue }
            if ($l -match '"tools"\s*:\s*\[') { return $true }
            if ($l -match 'method="tools/list"\s+id=(\S+)') { $ids[$Matches[1]] = $true; continue }
            if ($l -match 'Message from server.*\bid=(\S+)' -and $ids.ContainsKey($Matches[1])) { return $true }
        }
    }
    return $false
}

# One config's state: @{ State = 'todo'|'done'|'pending'; Reason; Data }.
function Get-KbDesktopState([string]$Path, [hashtable]$Files) {
    $j = Read-KbJsonFile -Path $Path -CheckCase
    if ($j.State -eq 'missing') { return @{ State = 'todo'; Data = $null } }
    if ($j.State -eq 'bad') { return @{ State = 'pending'; Reason = $j.Reason } }
    $servers = if ($j.Data.ContainsKey('mcpServers')) { $j.Data['mcpServers'] } else { $null }
    if ($null -ne $servers -and $servers -isnot [Collections.IDictionary]) { return @{ State = 'pending'; Reason = "$Path has an mcpServers that is not an object; it was left untouched" } }
    $e = Get-KbEntryState $servers $Files
    switch ($e.State) {
        'absent' { return @{ State = 'todo'; Data = $j.Data } }
        'case' { return @{ State = 'pending'; Reason = "$Path has $($e.Key), which differs from $($Files.Name) only in case; it was left untouched" } }
        'different' { return @{ State = 'pending'; Reason = "$($Files.Name) in $Path runs $($e.Command), not this install's server; it was left as it is" } }
    }
    # Config only: whether Desktop has loaded it is Invoke-KbDesktopReload's business, after the run.
    return @{ State = 'done' }
}

function Test-KbDesktop([hashtable]$Files) {
    $paths = @(Get-KbDesktopConfigPaths)
    if (-not $paths.Count) { return @{ State = 'skipped'; Reason = 'not installed, skipped' } }
    $states = @(foreach ($p in $paths) { Get-KbDesktopState $p $Files })
    $pending = @($states | Where-Object { $_.State -eq 'pending' } | ForEach-Object { $_.Reason })
    if ($pending.Count) { return (New-KbPending ($pending -join '; ')) }
    if (@($states | Where-Object { $_.State -eq 'todo' }).Count) { return 'todo' }
    return 'done'
}

function Save-KbDesktopBackup([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $bak = "$Path.$([DateTime]::Now.ToString('yyyyMMdd-HHmmss')).bak"
    Copy-Item -LiteralPath $Path -Destination $bak -Force
}

function Set-KbDesktop([hashtable]$Files) {
    foreach ($p in @(Get-KbDesktopConfigPaths)) {
        $s = Get-KbDesktopState $p $Files
        if ($s.State -ne 'todo') { continue }
        $doc = if ($null -ne $s.Data) { $s.Data } else { New-Object 'System.Collections.Generic.Dictionary[string,object]' }
        if (-not $doc.ContainsKey('mcpServers')) { $doc['mcpServers'] = New-Object 'System.Collections.Generic.Dictionary[string,object]' }
        $doc['mcpServers'][$Files.Name] = [ordered]@{ command = $Files.Exe; args = @($Files.Args) }
        Save-KbDesktopBackup $p
        Write-KbTextFile -Path $p -Text ((ConvertTo-KbJson $doc) + "`n")
        Write-KbLine info "$($Files.Name) added to $p"
    }
}

# ---- Claude Desktop reload: after a passing MCP phase, a running Desktop that hasn't loaded the server
# gets a countdown, then a restart unless n is typed. Nobody answering means restart.
# None of it changes the exit code: the pod check already proved the server reaches the cluster.

# Config files with this install's entry that Desktop hasn't loaded since they changed; -WhatIf adds the ones the
# run would write (todo).
function Get-KbDesktopUnloaded([hashtable]$Files, [switch]$WhatIf) {
    $out = foreach ($p in @(Get-KbDesktopConfigPaths)) {
        $s = Get-KbDesktopState $p $Files
        if ($s.State -eq 'done' -and -not (Test-KbDesktopLoaded $p $Files.Name)) { $p }
        elseif ($WhatIf -and $s.State -eq 'todo') { $p }
    }
    return @($out)
}

# Keys can be read: false when input is redirected (no one at a console to cancel).
function Test-KbKeyInput {
    try { return (-not [Console]::IsInputRedirected) } catch { return $false }
}

# One key without waiting, or $null. Enter comes back as "`r".
function Read-KbKey {
    if (-not [Console]::KeyAvailable) { return $null }
    $k = [Console]::ReadKey($true)
    if ($k.Key -eq [ConsoleKey]::Enter) { return "`r" }
    return [string]$k.KeyChar
}

# 'restart' or 'cancel'. Windows PowerShell 5.1's Read-Host has no timeout, so keys are polled every 250 ms.
function Wait-KbCountdown([string]$Name, [int]$Seconds) {
    if ($Seconds -le 0) { return 'restart' }
    Write-KbLine info "Restart Claude Desktop now to load ${Name}? Open Desktop chats and Code sessions will close. Restarting in $Seconds s (n cancels)"
    $keys = Test-KbKeyInput
    $ticks = $Seconds * 4
    try {
        for ($i = 0; $i -lt $ticks; $i++) {
            if ($keys) {
                $k = Read-KbKey
                if ($k -ceq 'n' -or $k -ceq 'N') { return 'cancel' }
                if ($k -eq "`r" -or $k -eq 'y') { return 'restart' }
            }
            if ($i % 4 -eq 0) { Write-Host -NoNewline ("`r  Restarting in {0} s (n cancels) " -f ($Seconds - $i / 4)) }
            Start-Sleep -Milliseconds 250
        }
    } finally { Write-Host '' }
    return 'restart'
}

function Get-KbDesktopProcesses {
    return @(Get-Process -Name 'claude' -ErrorAction SilentlyContinue | Where-Object { [string]$_.Path -match '\\WindowsApps\\Claude_|\\AnthropicClaude\\' })
}

# What explorer.exe opens to start Desktop again: the packaged app's shell:AppsFolder entry, or the classic
# install's claude.exe (its AnthropicClaude\claude.exe launcher when there is one).
function Get-KbDesktopLaunch([string]$ExePath) {
    if ($ExePath -match '\\WindowsApps\\Claude_') {
        $pkg = @(Get-AppxPackage -Name 'Claude' -ErrorAction Stop)[0]
        if (-not $pkg) { throw 'the Claude package was not found' }
        $apps = @((Get-AppxPackageManifest $pkg).Package.Applications.Application)
        $app = @($apps | Where-Object { $_.Id -eq 'Claude' }) + $apps | Select-Object -First 1
        return "shell:AppsFolder\$($pkg.PackageFamilyName)!$($app.Id)"
    }
    if ($ExePath -match '^(.*\\AnthropicClaude)\\') {
        $stub = Join-Path $Matches[1] 'claude.exe'
        if (Test-Path -LiteralPath $stub) { return $stub }
    }
    return $ExePath
}

# Through explorer.exe, so an elevated run (Hyper-V) doesn't start Desktop as admin.
function Start-KbDesktop([string]$Launch) {
    Start-Process -FilePath 'explorer.exe' -ArgumentList "`"$Launch`"" -ErrorAction Stop | Out-Null
}

# 'none' | 'cancelled' | 'loaded' | 'not loaded' | 'failed'.
function Invoke-KbDesktopReload([hashtable]$Files, [int]$Seconds = 30, [switch]$WhatIf) {
    $procs = @(Get-KbDesktopProcesses)
    if (-not $procs.Count) { return 'none' }
    if (-not @(Get-KbDesktopUnloaded $Files -WhatIf:$WhatIf).Count) { return 'none' }
    if ($WhatIf) { Write-KbLine info "Claude Desktop: would offer to restart it to load $($Files.Name)"; return 'none' }
    if ((Wait-KbCountdown -Name $Files.Name -Seconds $Seconds) -eq 'cancel') {
        Write-KbLine warn "$($Files.Name) is in Claude Desktop's config; it loads the next time Desktop starts."
        return 'cancelled'
    }
    try {
        $launch = Get-KbDesktopLaunch ([string]$procs[0].Path)
        Stop-Process -Id @($procs | ForEach-Object { $_.Id }) -Force -ErrorAction Stop
        for ($i = 0; $i -lt 40 -and @(Get-KbDesktopProcesses).Count; $i++) { Start-Sleep -Milliseconds 250 }
        if (@(Get-KbDesktopProcesses).Count) { throw 'Claude Desktop was still running 10 s after it was stopped' }
        Start-KbDesktop $launch
    } catch {
        Write-KbLine warn "Claude Desktop restart failed: $(Hide-KbSecret $_.Exception.Message)"
        return 'failed'
    }
    for ($i = 0; $i -lt 240; $i++) {
        if (-not @(Get-KbDesktopUnloaded $Files).Count) { Write-KbLine ok "Claude Desktop loaded $($Files.Name)"; return 'loaded' }
        Start-Sleep -Milliseconds 250
    }
    Write-KbLine warn "Claude Desktop restarted but hasn't loaded $($Files.Name) yet; check it in Desktop's settings"
    return 'not loaded'
}

# ---- The pod check over stdio
function Get-KbKubeSystemPods([string]$Kubeconfig) {
    $r = Invoke-KbProcess -FilePath (Join-Path (Get-KbPaths).Bin 'kubectl.exe') -ArgumentList @('--kubeconfig', $Kubeconfig, 'get', 'pods', '-n', 'kube-system', '-o', 'name', '--request-timeout=20s') -TimeoutSec 60
    if ($r.Exit -ne 0) { throw "kubectl get pods -n kube-system failed: $(Hide-KbSecret ([string]$r.Err).Trim())" }
    return @(([string]$r.Out) -split "`r?`n" | Where-Object { $_ } | ForEach-Object { ($_ -replace '^pod/', '').Trim() })
}

# The kubeconfig's keys, certificates and tokens are scrubbed from anything the server says.
function Register-KbKubeconfigSecrets([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    foreach ($l in [IO.File]::ReadAllLines($Path)) {
        if ($l -match '^\s*(client-key-data|client-certificate-data|token|password):\s*(\S+)') { Register-KbSecret $Matches[2] }
    }
}

# Starts the server with its TOML, then initialize, tools/list and pods_list_in_namespace on kube-system.
# Ok only when the reply names at least one pod that kubectl, with the same kubeconfig, lists in kube-system:
# that proves the server reached this kubeconfig's own cluster. -ArgumentList replaces "--config <file>" (tests).
function Test-KbMcp {
    param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string]$Kubeconfig, [string]$ConfigPath, [string[]]$ArgumentList, [int]$TimeoutSec = 60)
    if (-not $ArgumentList) { $ArgumentList = @('--config', $ConfigPath) }
    Register-KbKubeconfigSecrets $Kubeconfig
    $res = @{ Ok = $false; Tools = @(); Pods = @(); Reason = '' }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = Join-KbCommandLine @($ArgumentList)
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object Text.UTF8Encoding $false
    $psi.StandardErrorEncoding = New-Object Text.UTF8Encoding $false
    try { $p = Start-KbStdioProcess $psi } catch { $res.Reason = "the MCP server would not start: $(Hide-KbSecret $_.Exception.Message)"; return $res }
    $errTask = $p.StandardError.ReadToEndAsync()
    $in = New-Object IO.StreamWriter($p.StandardInput.BaseStream, (New-Object Text.UTF8Encoding $false))
    $in.AutoFlush = $true
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    $exited = {
        try { $null = $p.WaitForExit(3000) } catch { }
        $code = try { $p.ExitCode } catch { '?' }
        $err = if ($errTask.Wait(2000)) { [string]$errTask.Result } else { '' }
        $tail = @($err -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 5) -join ' / '
        $why = if ($tail) { ": $tail" } else { '' }
        "the MCP server exited early (exit $code)$why"
    }
    $send = { param($obj) $in.WriteLine((ConvertTo-KbJson $obj -Compress)) }
    $reply = {
        param([int]$Id)
        while ($true) {
            $left = [int]($deadline - [DateTime]::UtcNow).TotalMilliseconds
            if ($left -le 0) { throw 'kb-timeout' }
            $t = $p.StandardOutput.ReadLineAsync()
            if (-not $t.Wait($left)) { throw 'kb-timeout' }
            $line = $t.Result
            if ($null -eq $line) { throw 'kb-exited' }
            if (-not $line.Trim()) { continue }
            try { $m = ConvertFrom-KbJson $line } catch { continue }
            if ($m -is [Collections.IDictionary] -and $m.ContainsKey('id') -and "$($m['id'])" -eq "$Id") {
                if ($m.ContainsKey('error')) { throw ('kb-error ' + [string]$m['error']['message']) }
                return $m['result']
            }
        }
    }
    try {
        & $send ([ordered]@{ jsonrpc = '2.0'; id = 1; method = 'initialize'; params = [ordered]@{ protocolVersion = '2025-06-18'; capabilities = @{}; clientInfo = [ordered]@{ name = 'kit-bootstrap'; version = '1' } } })
        $null = & $reply 1
        & $send ([ordered]@{ jsonrpc = '2.0'; method = 'notifications/initialized' })
        & $send ([ordered]@{ jsonrpc = '2.0'; id = 2; method = 'tools/list'; params = @{} })
        $tl = & $reply 2
        $res.Tools = @($tl['tools'] | ForEach-Object { [string]$_['name'] })
        if ($res.Tools -notcontains 'pods_list_in_namespace') { $res.Reason = "the MCP server lists no pods_list_in_namespace tool (it has $($res.Tools.Count) tools)"; return $res }
        & $send ([ordered]@{ jsonrpc = '2.0'; id = 3; method = 'tools/call'; params = [ordered]@{ name = 'pods_list_in_namespace'; arguments = [ordered]@{ namespace = 'kube-system' } } })
        $call = & $reply 3
        $text = (@($call['content'] | Where-Object { $_ -is [Collections.IDictionary] -and $_['type'] -eq 'text' } | ForEach-Object { [string]$_['text'] }) -join "`n")
        if ($call.ContainsKey('isError') -and $call['isError']) { $res.Reason = "pods_list_in_namespace failed: $(Hide-KbSecret $text)"; return $res }
        $known = @(Get-KbKubeSystemPods $Kubeconfig)
        $res.Pods = @($known | Where-Object { $text -match ('(?<![\w.-])' + [regex]::Escape($_) + '(?![\w.-])') })
        if ($res.Pods.Count) { $res.Ok = $true }
        else { $res.Reason = "the MCP server's kube-system pod list has none of the $($known.Count) pods kubectl lists there with $Kubeconfig" }
    } catch {
        $msg = [string]$_.Exception.Message
        $res.Reason = if ($msg -eq 'kb-exited' -or $p.HasExited) { & $exited }
        elseif ($msg -eq 'kb-timeout') { "the MCP server did not answer in $TimeoutSec seconds" }
        elseif ($msg -like 'kb-error *') { "the MCP server answered with an error: $($msg.Substring(9))" }
        else { $msg }
        $res.Reason = Hide-KbSecret $res.Reason
    } finally {
        try { $in.Close() } catch { }
        try { if (-not $p.WaitForExit(5000)) { $p.Kill() } } catch { }
        $p.Dispose()
    }
    return $res
}

function Test-KbMcpPods([hashtable]$Files) {
    if (-not (Test-Path -LiteralPath $Files.Exe) -or -not (Test-Path -LiteralPath $Files.Toml)) { return (New-KbPending 'the MCP server or its TOML file is not in place yet') }
    $r = Test-KbMcp -Exe $Files.Exe -Kubeconfig $Files.Kubeconfig -ConfigPath $Files.Toml
    if ($r.Ok) { return 'done' }
    return (New-KbPending $r.Reason)
}

# ---- The telemetry MCP: the installed kit sets this PC's bridge to it up, by the same rules as the entries
# above. Without the kit on this PC there is no bridge, so there is no step. The kit's own program does the work.
function Get-KbTelemetryKit {
    $toml = Join-Path $env:LOCALAPPDATA 'build-kit\config.toml'
    if (-not (Test-Path -LiteralPath $toml)) { return $null }
    $m = [regex]::Match([IO.File]::ReadAllText($toml), '(?m)^root\s*=\s*("(?:[^"\\\r\n]|\\.)*")\s*$')
    if (-not $m.Success) { return $null }
    $kit = Join-Path ([string](ConvertFrom-KbJson "{`"root`": $($m.Groups[1].Value)}")['root']) 'tools\pcb-design-kit'
    if (Test-Path -LiteralPath (Join-Path $kit 'kit\telemetry_mcp\register.py')) { return $kit }
    return $null
}

function Get-KbUv { return [string]@(Get-Command -Name 'uv' -CommandType Application -ErrorAction SilentlyContinue)[0].Source }

function Invoke-KbTelemetry([switch]$Check) {
    $t = $script:KbTelemetry
    $uv = Get-KbUv
    if (-not $uv) { return (New-KbPending 'uv is not on PATH: run Update kit') }
    $a = @('run', '--locked', '--project', $t.Kit, 'python', '-P', '-m', 'kit.telemetry_mcp', 'register', '--env', $t.Environment, '--kubeconfig', $t.Kubeconfig)
    if ($Check) { $a += '--check' }
    $r = Invoke-KbProcess -FilePath $uv -ArgumentList $a -TimeoutSec 300
    $line = @(([string]$r.Out) -split "`r?`n" | Where-Object { $_.StartsWith('{') }) | Select-Object -Last 1
    if (-not $line) { return (New-KbPending "the kit's register command failed (exit $($r.Exit))") }
    $j = ConvertFrom-KbJson $line
    if ([string]$j['state'] -in 'done', 'todo') { return [string]$j['state'] }
    return @{ State = [string]$j['state']; Reason = [string]$j['reason'] }
}

function Set-KbTelemetry {
    $r = Invoke-KbTelemetry
    if ($r -is [hashtable]) { throw $r.Reason }
    if ($script:KbTelemetry.Environment -eq 'prod') { Write-KbLine info 'Claude Code has telemetry in its next session, and Claude Desktop the next time it starts' }
}

# ---- The steps
# One target per run, so the steps read its files from $script:KbMcp (no closures: a closure's scriptblock
# can't see the built file's script-scope functions).
function Test-KbMcpBinary {
    $f = $script:KbMcp
    $pin = (Get-KbPins).'kubernetes-mcp-server'
    if ((Test-Path -LiteralPath $f.Exe) -and (Get-KbSha256 $f.Exe) -eq ([string]$pin.Sha256).ToLowerInvariant()) { return 'done' }
    return 'todo'
}

function Test-KbMcpToml {
    $f = $script:KbMcp
    if ((Test-Path -LiteralPath $f.Toml) -and [IO.File]::ReadAllText($f.Toml) -eq (Get-KbMcpTomlText $f.Kubeconfig)) { return 'done' }
    return 'todo'
}

function Get-KbMcpSteps([hashtable]$Config, [string]$Target, [string]$Kubeconfig) {
    $script:KbMcp = Get-KbMcpFiles -Target $Target -Kubeconfig $Kubeconfig
    $n = $script:KbMcp.Name
    $kit = if ($Config.Throwaway) { $null } else { Get-KbTelemetryKit }
    $script:KbTelemetry = @{ Kit = $kit; Kubeconfig = $Kubeconfig; Environment = $(if ($Config.Environment) { [string]$Config.Environment } else { 'test' }) }
    return @(
        (New-KbStep -Name 'MCP server' -Phase mcp -Check { Test-KbMcpBinary } -Do { $null = Save-KbDownload -Pin (Get-KbPins).'kubernetes-mcp-server' -Name 'kubernetes-mcp-server.exe' -Directory (Get-KbPaths).Bin })
        (New-KbStep -Name "MCP config $n.toml" -Phase mcp -Check { Test-KbMcpToml } -Do { Write-KbTextFile -Path $script:KbMcp.Toml -Text (Get-KbMcpTomlText $script:KbMcp.Kubeconfig) })
        (New-KbStep -Name 'MCP pod check' -Phase mcp -Check { Test-KbMcpPods $script:KbMcp } -Do { })
        (New-KbStep -Name "Claude Code $n" -Phase mcp -Check { Test-KbClaudeCode $script:KbMcp } -Do { Add-KbClaudeCode $script:KbMcp })
        (New-KbStep -Name "Claude Desktop $n" -Phase mcp -Check { Test-KbDesktop $script:KbMcp } -Do { Set-KbDesktop $script:KbMcp })
        if ($kit) { New-KbStep -Name 'Telemetry MCP' -Phase mcp -Check { Invoke-KbTelemetry -Check } -Do { Set-KbTelemetry } }
    )
}

# -Remove: the TOML file, and each client's entry only while it still runs this install's command. The binary
# stays (the bin folder is shared, like kubectl).
function Remove-KbMcp([string]$Target, [string]$Kubeconfig) {
    $f = Get-KbMcpFiles -Target $Target -Kubeconfig $Kubeconfig
    if (Test-Path -LiteralPath $f.Toml) { Remove-Item -LiteralPath $f.Toml -Force; Write-KbLine ok "$($f.Toml) removed" }
    if (Find-KbClaude) {
        $e = Get-KbClaudeCodeEntry $f
        if ($e.State -eq 'same') {
            $r = Invoke-KbClaude @('mcp', 'remove', $f.Name, '-s', 'user')
            if ($r.Exit -eq 0) { Write-KbLine ok "$($f.Name) removed from Claude Code" } else { Write-KbLine warn "claude mcp remove $($f.Name) failed (exit $($r.Exit)); remove it by hand" }
        } elseif ($e.State -eq 'different') { Write-KbLine info "$($f.Name) in Claude Code runs another command; left as it is" }
    }
    foreach ($p in @(Get-KbDesktopConfigPaths)) {
        $j = Read-KbJsonFile -Path $p -CheckCase
        if ($j.State -ne 'ok' -or -not $j.Data.ContainsKey('mcpServers') -or $j.Data['mcpServers'] -isnot [Collections.IDictionary]) { continue }
        $servers = $j.Data['mcpServers']
        if (-not $servers.ContainsKey($f.Name)) { continue }
        if (-not (Test-KbSameEntry $servers[$f.Name] $f)) { Write-KbLine info "$($f.Name) in $p runs another command; left as it is"; continue }
        $null = $servers.Remove($f.Name)
        Save-KbDesktopBackup $p
        Write-KbTextFile -Path $p -Text ((ConvertTo-KbJson $j.Data) + "`n")
        Write-KbLine ok "$($f.Name) removed from $p"
    }
}

# ---- src/35-Cilium.ps1 ----
# Cilium, the cluster's network. The VM's own bootstrap.sh applies the manifest from the seed before the node
# can be Ready (K3s runs with no flannel and no kube-proxy); this step checks the network on every paste.
# - A Cilium DaemonSet that is there is never applied again, whatever its version: Flux may have upgraded it.
# - A cluster that still runs flannel is never converted: the step stops, says to rebuild it, and changes nothing.
# - Only a cluster with no network at all gets the pinned manifest from here.
# The step reads its state from $script:KbCilium (no closures: a closure can't see the built file's functions).

function Invoke-KbCiliumKubectl([string[]]$ArgumentList, [int]$TimeoutSec = 120) {
    return (Invoke-KbProcess -FilePath (Get-KbKubectlPath) -ArgumentList (@('--kubeconfig', $script:KbCilium.Kubeconfig) + @($ArgumentList)) -TimeoutSec $TimeoutSec)
}

# The DaemonSet kube-system/cilium as dictionaries, or $null when there is none.
function Get-KbCiliumDaemonSet {
    $r = Invoke-KbCiliumKubectl -ArgumentList @('get', 'daemonset', 'cilium', '-n', 'kube-system', '-o', 'json', '--request-timeout=20s') -TimeoutSec 60
    if ($r.Exit -ne 0) {
        if ([string]$r.Err -match 'NotFound|not found') { return $null }
        throw "kubectl get daemonset cilium: $(Hide-KbSecret ([string]$r.Err).Trim())"
    }
    return (ConvertFrom-KbJson ([string]$r.Out))
}

function Test-KbFlannelNode {
    $r = Invoke-KbCiliumKubectl -ArgumentList @('get', 'nodes', '-o', 'json', '--request-timeout=20s') -TimeoutSec 60
    if ($r.Exit -ne 0) { throw "kubectl get nodes: $(Hide-KbSecret ([string]$r.Err).Trim())" }
    $o = ConvertFrom-KbJson ([string]$r.Out)
    foreach ($n in @($o['items'])) {
        $a = $n['metadata']['annotations']
        if ($a -is [Collections.IDictionary] -and @($a.Keys | Where-Object { $_ -like 'flannel.alpha.coreos.com/*' }).Count) { return $true }
    }
    return $false
}

function Test-KbCiliumReady($Ds) {
    $want = [int](Get-KbField $Ds 'status', 'desiredNumberScheduled')
    return ($want -gt 0 -and [int](Get-KbField $Ds 'status', 'numberReady') -eq $want)
}

function Test-KbCilium {
    if (-not (Test-Path -LiteralPath $script:KbCilium.Kubeconfig)) { return 'todo' }
    $ds = Get-KbCiliumDaemonSet
    if ($null -ne $ds) {
        if (Test-KbCiliumReady $ds) { return 'done' }
        return 'todo'
    }
    if (Test-KbFlannelNode) { return (New-KbUnknown 'network: flannel; rebuild with -Remove, then rerun; nothing was changed') }
    return 'todo'
}

function Install-KbCilium {
    if ($null -eq (Get-KbCiliumDaemonSet)) {
        $r = Invoke-KbCiliumKubectl -ArgumentList @('apply', '--server-side', '--field-manager=kit-bootstrap', '-f', (Get-KbCiliumManifest)) -TimeoutSec 300
        if ($r.Exit -ne 0) { throw "kubectl apply of the Cilium manifest failed (exit $($r.Exit)): $(Hide-KbSecret ([string]$r.Err).Trim())" }
    }
    $sec = [Math]::Max(60, [int]$script:KbCilium.Config.WaitMinutes * 60)
    $r = Invoke-KbCiliumKubectl -ArgumentList @('-n', 'kube-system', 'rollout', 'status', 'ds/cilium', "--timeout=$($sec)s") -TimeoutSec ($sec + 60)
    if ($r.Exit -ne 0) { throw "Cilium was not Ready after $sec seconds: $(Hide-KbSecret (([string]$r.Err) + ([string]$r.Out)).Trim())" }
}

function Get-KbCiliumSteps([hashtable]$Config, [string]$Kubeconfig) {
    $script:KbCilium = @{ Config = $Config; Kubeconfig = $Kubeconfig }
    return @((New-KbStep -Name 'Cilium' -Phase cluster -Check { Test-KbCilium } -Do { Install-KbCilium }))
}

# ---- src/38-Longhorn.ps1 ----
# Longhorn's disk and node: after Cilium, before Flux, on both targets. The disk is the VM's second disk, kept
# outside the VM so a rebuild finds it again: on Hyper-V a VHDX under ProgramData\pcb-kit\bootstrap\data at SCSI 0:3;
# on Proxmox the volume of a never-started holder VM, <Name>-longhorn (tags kit-bootstrap,kit-data, its own run
# record), attached to the cluster VM as scsi1 with serial kit-longhorn, so destroying the cluster VM never deletes
# it. Inside the VM, cloud-init/longhorn-node.sh does the rest over SSH: it formats only a blank disk, mounts it at
# /var/lib/longhorn, installs open-iscsi and nfs-common, stops K3s managing local-storage.yaml and labels the node.
# Steps read their state from $script:KbLonghorn, which Get-KbLonghornSteps sets.

$script:KbLonghornSerial = 'kit-longhorn'

function Set-KbLonghornConfig([hashtable]$Config, [string]$Target) {
    $script:KbLonghorn = @{ Config = $Config; Target = $Target; State = $null }
}

function Get-KbLonghornGiB { return [int]$script:KbLonghorn.Config.LonghornDiskGiB }

# How the in-VM script finds the disk: Hyper-V can't give a disk a serial, so it is SCSI location 3 there.
function Get-KbLonghornSelector {
    if ($script:KbLonghorn.Target -eq 'hyperv') { return 'lun:3' }
    return "serial:$script:KbLonghornSerial"
}

function Test-KbLonghornThrowaway {
    if ($script:KbLonghorn.Target -eq 'hyperv') { return [bool]$script:KbHvConfig.Throwaway }
    return [bool]$script:KbPxConfig.Throwaway
}

# ---- The VM's side: the in-VM script on stdin, under sudo. Invoke-KbLonghornNode is the one call tests stand in for.
function Invoke-KbLonghornNode([string]$Command, [string[]]$Arguments = @(), [int]$TimeoutSec = 900) {
    $body = (Get-KbDataText 'cloud-init/longhorn-node.sh') -replace "`r`n", "`n"
    $line = ((@('sudo', 'bash', '-s', '--', $Command) + @($Arguments)) | Where-Object { $_ }) -join ' '
    if ($script:KbLonghorn.Target -eq 'hyperv') {
        return (Invoke-KbSsh -HostName $script:KbHvConfig.Address -Command $line -InputText $body -TimeoutSec $TimeoutSec)
    }
    return (Invoke-KbSsh -HostName (Get-KbPxRecord).Address -Command $line -InputText $body -Options @("HostKeyAlias=$((Get-KbPxFiles).Alias)") -TimeoutSec $TimeoutSec)
}

function Test-KbLonghornNodeUp {
    if ($script:KbLonghorn.Target -eq 'hyperv') { $r = Get-KbHvRecord; return [bool]($r -and $r.Ready) }
    $r = Get-KbPxRecord
    return [bool]($r -and $r.Ready -and $r.Address)
}

# The node's state as a hashtable, read once per run until a step changes something; $null before K3s is Ready.
function Get-KbLonghornState {
    if ($script:KbLonghorn.State) { return $script:KbLonghorn.State }
    if (-not (Test-KbLonghornNodeUp)) { return $null }
    $r = Invoke-KbLonghornNode -Command 'state' -Arguments @(Get-KbLonghornSelector) -TimeoutSec 120
    if ($r.Exit -ne 0) { throw "reading the Longhorn disk's state on the VM failed (exit $($r.Exit)): $(([string]$r.Err).Trim())" }
    $h = @{}
    foreach ($l in (([string]$r.Out) -split "`r?`n")) { if ($l -match '^([a-z]+)=(.*)$') { $h[$Matches[1]] = $Matches[2] } }
    $script:KbLonghorn.State = $h
    return $h
}

# A change on the VM; the script's one-line refusal (exit 3) or error becomes the step's failure.
function Invoke-KbLonghornChange([string]$Command, [string[]]$Arguments = @()) {
    $script:KbLonghorn.State = $null
    $r = Invoke-KbLonghornNode -Command $Command -Arguments $Arguments
    if ($r.Exit -ne 0) {
        $why = ([string]$r.Err).Trim()
        if (-not $why) { $why = "the VM's longhorn-node.sh $Command failed (exit $($r.Exit))" }
        throw $why
    }
    foreach ($l in (([string]$r.Out) -split "`r?`n")) { if ($l.Trim()) { Write-KbLine info $l.Trim() } }
    return $r
}

# ---- The disk. Each target's Get- returns @{ Exists; SizeGiB; Attached; Problem; FreeGiB; Where }.
function Get-KbLonghornDisk {
    if ($script:KbLonghorn.Target -eq 'hyperv') { return (Get-KbHvLonghornDisk) }
    return (Get-KbPxLonghornDisk)
}

function Test-KbLonghornDisk {
    $want = Get-KbLonghornGiB
    $d = Get-KbLonghornDisk
    if ($d.Problem) { return (New-KbUnknown $d.Problem) }
    if (-not $d.Exists) {
        if ($d.FreeGiB -lt $want) { return (New-KbUnknown "the Longhorn disk needs $want GiB on $($d.Where); it has $($d.FreeGiB) GiB free. Free some, or run with a smaller -LonghornDiskGiB") }
        return 'todo'
    }
    if ($d.SizeGiB -gt $want) {
        return (New-KbUnknown "the Longhorn disk is $($d.SizeGiB) GiB and LonghornDiskGiB is $want; the bootstrap never shrinks it. Run with -LonghornDiskGiB $($d.SizeGiB) or more; nothing was changed")
    }
    if ($d.SizeGiB -lt $want -or -not $d.Attached) { return 'todo' }
    return 'done'
}

function Add-KbLonghornDisk {
    $grew = if ($script:KbLonghorn.Target -eq 'hyperv') { Add-KbHvLonghornDisk } else { Add-KbPxLonghornDisk }
    $script:KbLonghorn.State = $null
    if ($grew) {
        $s = Get-KbLonghornState
        if ($s -and $s.fs -eq 'ext4') { $null = Invoke-KbLonghornChange 'grow' @(Get-KbLonghornSelector) }
    }
}

function Get-KbLonghornKeepText {
    if (Test-KbLonghornThrowaway) { return '-Remove deletes it with the throwaway' }
    return 'a rebuild reattaches it; -Remove keeps it, -Remove -RemoveData deletes it'
}

# ---- Hyper-V. The cmdlets sit in the seams below, one each.
function Get-KbHvVhdSize([string]$Path) { return [int64](Get-VHD -Path $Path).Size }
function New-KbHvVhd([string]$Path, [int64]$SizeBytes) { $null = New-VHD -Path $Path -SizeBytes $SizeBytes -Dynamic }
function Resize-KbHvVhd([string]$Path, [int64]$SizeBytes) { Resize-VHD -Path $Path -SizeBytes $SizeBytes }
function Get-KbHvScsiSlot($Vm) { return @(Get-VMHardDiskDrive -VM $Vm -ControllerType SCSI -ControllerNumber 0 -ControllerLocation 3)[0] }
function Add-KbHvScsiDisk($Vm, [string]$Path) { Add-VMHardDiskDrive -VM $Vm -ControllerType SCSI -ControllerNumber 0 -ControllerLocation 3 -Path $Path }

function Get-KbHvLonghornPath { return (Join-Path (Get-KbPaths).Data "$($script:KbHvConfig.Name)-longhorn.vhdx") }

function Get-KbHvLonghornDisk {
    $p = Get-KbHvLonghornPath
    $d = @{ Exists = (Test-Path -LiteralPath $p); SizeGiB = 0; Attached = $false; Problem = ''; FreeGiB = 0; Where = (Split-Path -Qualifier $p) }
    if ($d.Exists) { $d.SizeGiB = [int][math]::Floor((Get-KbHvVhdSize $p) / 1GB) } else { $d.FreeGiB = Get-KbFreeDiskGiB $p }
    $vm = Get-KbHvRecordedVm (Get-KbHvRecord)
    if ($vm) {
        $slot = Get-KbHvScsiSlot $vm
        if ($slot -and [string]$slot.Path -ieq $p) { $d.Attached = $true }
        elseif ($slot) { $d.Problem = "VM $($vm.Name)'s SCSI 0:3, where the Longhorn disk goes, holds $($slot.Path); nothing was changed" }
    }
    return $d
}

function Add-KbHvLonghornDisk {
    $p = Get-KbHvLonghornPath
    $want = [int64](Get-KbLonghornGiB) * 1GB
    $vm = Get-KbHvRecordedVm (Get-KbHvRecord)
    if (-not $vm) { throw "VM $($script:KbHvConfig.Name) isn't there; the VM step makes it first" }
    $grew = $false
    if (-not (Test-Path -LiteralPath $p)) {
        $dir = Split-Path -Parent $p
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        New-KbHvVhd -Path $p -SizeBytes $want
        Write-KbLine info "made the Longhorn disk $p ($(Get-KbLonghornGiB) GiB, dynamic); $(Get-KbLonghornKeepText)"
    } elseif ((Get-KbHvVhdSize $p) -lt $want) {
        Resize-KbHvVhd -Path $p -SizeBytes $want
        Write-KbLine info "the Longhorn disk grew to $(Get-KbLonghornGiB) GiB"
        $grew = $true
    }
    if (-not (Get-KbHvScsiSlot $vm)) { Add-KbHvScsiDisk -Vm $vm -Path $p }
    return $grew
}

# -Remove's part: a throwaway's disk, or a kept one with -RemoveData, is deleted; a kept one otherwise stays.
function Remove-KbHvLonghornDisk([hashtable]$Config) {
    $p = Get-KbHvLonghornPath
    if (-not (Test-Path -LiteralPath $p)) { return }
    if ($script:KbHvConfig.Throwaway -or $Config.RemoveData) {
        Remove-Item -LiteralPath $p -Force
        Write-KbLine ok "the Longhorn disk $p removed"
    } else {
        Write-KbLine info "the Longhorn disk $p stays, with its volumes; a rerun reattaches it. -Remove -RemoveData deletes it"
    }
}

# ---- Proxmox: the holder VM and its record.
function Get-KbPxLonghornName { return "$($script:KbPxConfig.Name)-longhorn" }
function Get-KbPxLonghornRecord { return (Get-KbRunRecord 'proxmox' $script:KbPxConfig.ProxmoxHost (Get-KbPxLonghornName)) }
function Get-KbPxVolume([string]$Disk) { return (($Disk -split ',')[0]) }

# The data storage for the disk: the first active one of ProxmoxDataStorage that holds images. local-zfs and any
# storage on rpool (the host's boot pool) are refused. @{ Storage; Problem }.
function Get-KbPxDataStorage {
    $c = $script:KbPxConfig
    $h = $c.ProxmoxHost
    $list = @((ConvertFrom-KbPxJson ([string](Invoke-KbPx -Command "pvesh get /nodes/$(Get-KbPxNode)/storage --content images --output-format json").Out) 'storage list'))
    foreach ($want in @($c.ProxmoxDataStorage)) {
        Assert-KbPxWord 'ProxmoxDataStorage' $want
        if ($want -eq 'local-zfs') { return @{ Problem = "ProxmoxDataStorage local-zfs is the host's boot pool; Longhorn's disk goes on a data pool. Set ProxmoxDataStorage to one; nothing was changed" } }
        $s = @($list | Where-Object { $_ -is [hashtable] -and $_.storage -eq $want -and [int]$_.active -eq 1 -and ([string]$_.content -split ',') -contains 'images' })
        if (-not $s.Count) { continue }
        $cfg = ConvertFrom-KbPxJson ([string](Invoke-KbPx -Command "pvesh get /storage/$want --output-format json").Out) "storage $want"
        if ([string]$cfg.pool -match '^rpool(/|$)') { return @{ Problem = "storage $want on $h is on rpool ($($cfg.pool)), the host's boot pool; Longhorn's disk goes on a data pool; nothing was changed" } }
        return @{ Storage = $s[0]; Problem = '' }
    }
    return @{ Problem = "$h has no active storage $(@($c.ProxmoxDataStorage) -join ' or ') holding VM images for the Longhorn disk; add one, or set ProxmoxDataStorage; nothing was changed" }
}

function Get-KbPxLonghornDisk {
    $c = $script:KbPxConfig
    $h = $c.ProxmoxHost
    $name = Get-KbPxLonghornName
    $d = @{ Exists = $false; SizeGiB = 0; Attached = $false; Problem = ''; FreeGiB = 0; Where = ''; Volume = '' }
    $hrec = Get-KbPxLonghornRecord
    $res = @(Get-KbPxResources)
    if ($hrec -and $hrec.VmId) {
        $r = @($res | Where-Object { [int]$_.vmid -eq [int]$hrec.VmId })
        if (-not $r.Count) { $d.Problem = "the Longhorn disk's holder VM $name ($($hrec.VmId)) is gone from $h, and its volume with it; run with -Remove -RemoveData to clear its record, then run again"; return $d }
        $hcfg = Get-KbPxVmConfig $r[0].node ([int]$hrec.VmId)
        $why = Test-KbPxOwned $hcfg $hrec ([int]$hrec.VmId)
        if ($why) { $d.Problem = "$why; nothing was touched"; return $d }
        if ($hcfg.scsi0) { $d.Exists = $true; $d.Volume = Get-KbPxVolume ([string]$hcfg.scsi0); $d.SizeGiB = [int][math]::Floor((Get-KbPxSizeMiB ([string]$hcfg.scsi0)) / 1024) }
    } else {
        foreach ($n in @($res | Where-Object { [string]$_.name -eq $name })) {
            $d.Problem = "a VM named $name exists on $h (VMID $($n.vmid)) that this install did not make (no run record names it); nothing was touched"
            return $d
        }
    }
    if (-not $d.Exists) {
        $s = Get-KbPxDataStorage
        if ($s.Problem) { $d.Problem = $s.Problem; return $d }
        $d.FreeGiB = [int][math]::Floor([double]$s.Storage.avail / 1GB)
        $d.Where = "storage $($s.Storage.storage) on $h"
    }
    $rec = Get-KbPxRecord
    if ($rec -and $rec.VmId) {
        $cfg = Get-KbPxVmConfig (Get-KbPxNode) ([int]$rec.VmId)
        if ($cfg -and $cfg.scsi1) {
            $vol = Get-KbPxVolume ([string]$cfg.scsi1)
            if ($d.Exists -and $vol -eq $d.Volume) {
                $d.Attached = $true
                # A grow goes through the cluster VM, so its size is the one to read.
                $d.SizeGiB = [int][math]::Floor((Get-KbPxSizeMiB ([string]$cfg.scsi1)) / 1024)
            } else { $d.Problem = "VM $($c.Name)'s scsi1, where the Longhorn disk goes, holds $vol; nothing was changed" }
        }
    }
    return $d
}

function Add-KbPxLonghornDisk {
    $c = $script:KbPxConfig
    $rec = Get-KbPxRecord
    if (-not ($rec -and $rec.VmId)) { throw "VM $($c.Name) isn't there; the VM step makes it first" }
    $vmid = [int]$rec.VmId
    $want = Get-KbLonghornGiB
    $name = Get-KbPxLonghornName
    $hrec = Get-KbPxLonghornRecord
    if (-not $hrec) {
        # The record comes before qm create, so an interrupted run finds its holder and never makes a second one.
        $hrec = @{ RunId = (New-KbRunId); Target = 'proxmox'; Host = $c.ProxmoxHost; RecordName = $name; VmName = $name; VmId = ''
            Role = 'longhorn-holder'; For = $c.Name; Throwaway = [bool]$c.Throwaway; Created = [DateTime]::UtcNow.ToString('o'); HostChanges = @() }
        Save-KbRunRecord $hrec
    }
    if (-not $hrec.VmId) {
        $hv = Get-KbPxFreeVmid
        $null = Invoke-KbPx -Command "qm create $hv --name $name --tags kit-bootstrap,kit-data --description run=$($hrec.RunId) --onboot 0"
        $hrec.VmId = $hv
        Save-KbRunRecord $hrec
    }
    $hv = [int]$hrec.VmId
    $hcfg = Get-KbPxVmConfig (Get-KbPxNode) $hv
    $why = Test-KbPxOwned $hcfg $hrec $hv
    if ($why) { throw "$why; nothing was touched" }
    if (-not $hcfg.scsi0) {
        $s = Get-KbPxDataStorage
        if ($s.Problem) { throw $s.Problem }
        $null = Invoke-KbPx -Command "qm set $hv --scsi0 $($s.Storage.storage):$want,serial=$script:KbLonghornSerial,discard=on" -TimeoutSec 600
        Write-KbLine info "made the Longhorn disk on $($s.Storage.storage) ($want GiB), held by VM $name ($hv), which never starts; $(Get-KbLonghornKeepText)"
        $hcfg = Get-KbPxVmConfig (Get-KbPxNode) $hv
    }
    $vol = Get-KbPxVolume ([string]$hcfg.scsi0)
    $cfg = Get-KbPxVmConfig (Get-KbPxNode) $vmid
    $grew = $false
    if (-not $cfg.scsi1) {
        $null = Invoke-KbPx -Command "qm set $vmid --scsi1 $vol,serial=$script:KbLonghornSerial,discard=on"
        $cfg = Get-KbPxVmConfig (Get-KbPxNode) $vmid
    }
    if ((Get-KbPxSizeMiB ([string]$cfg.scsi1)) -lt $want * 1024) {
        # Through the running VM, so the guest sees the new size; then the holder's config is brought up to date.
        $null = Invoke-KbPx -Command "qm disk resize $vmid scsi1 ${want}G" -TimeoutSec 600
        $null = Invoke-KbPx -Command "qm rescan --vmid $hv" -TimeoutSec 300
        Write-KbLine info "the Longhorn disk grew to $want GiB"
        $grew = $true
    }
    return $grew
}

# -Remove's part, before the cluster VM goes: scsi1 is unlinked (never --force) so the destroy can't touch it.
function Disconnect-KbPxLonghornDisk([int]$Vmid, [string]$Node) {
    $cfg = Get-KbPxVmConfig $Node $Vmid
    if ($cfg -and ([string]$cfg.scsi1) -match "serial=$script:KbLonghornSerial") { $null = Invoke-KbPx -Command "qm disk unlink $Vmid --idlist scsi1" }
}

# -Remove's other part: a throwaway's holder, or a kept one with -RemoveData, is destroyed with its record; a kept
# one otherwise stays. Returns the exit code.
function Remove-KbPxLonghornHolder([hashtable]$Config) {
    $c = $script:KbPxConfig
    $hrec = Get-KbPxLonghornRecord
    if (-not $hrec) { return 0 }
    $name = $hrec.VmName
    if (-not ($c.Throwaway -or $Config.RemoveData)) {
        Write-KbLine info "the Longhorn disk stays, held by VM $name ($($hrec.VmId)) on $($c.ProxmoxHost), with its volumes; a rerun reattaches it. -Remove -RemoveData deletes it"
        return 0
    }
    if ($hrec.VmId) {
        $hv = [int]$hrec.VmId
        $r = @(Get-KbPxResources | Where-Object { [int]$_.vmid -eq $hv })
        if ($r.Count) {
            $why = Test-KbPxOwned (Get-KbPxVmConfig $r[0].node $hv) $hrec $hv
            if ($why) { Write-KbLine fail "$why; the Longhorn disk was not removed"; return 1 }
            $null = Invoke-KbPx -Command "qm destroy $hv --purge" -TimeoutSec 600
            Write-KbLine ok "the Longhorn disk and its holder VM $name ($hv) removed from $($c.ProxmoxHost)"
        }
    }
    Remove-Item -LiteralPath (Get-KbRunRecordPath 'proxmox' $c.ProxmoxHost $name) -Force
    return 0
}

# ---- The node
function Test-KbLonghornMount {
    $s = Get-KbLonghornState
    if (-not $s) { return 'todo' }
    if ($s.marker -eq 'wrong') { return (New-KbUnknown "the disk marker /var/lib/longhorn/.kit-longhorn-disk names another filesystem than the one mounted there (uuid $($s.uuid)); the disk isn't the one this install made. Nothing was changed") }
    if ($s.mounted -eq 'yes' -and $s.marker -eq 'ok' -and $s.fstab -eq 'yes' -and $s.dropin -eq 'yes') { return 'done' }
    return 'todo'
}

function Test-KbLonghornPackages {
    $s = Get-KbLonghornState
    if ($s -and $s.packages -eq 'yes' -and $s.iscsid -eq 'yes' -and $s.multipath -eq 'yes') { return 'done' }
    return 'todo'
}

function Test-KbLonghornSkip {
    $s = Get-KbLonghornState
    if ($s -and $s.skip -eq 'yes') { return 'done' }
    return 'todo'
}

# K3s makes its local-path objects soon after it starts; the .skip file waits for them, so they stay.
function Set-KbLonghornSkip {
    $deadline = [DateTime]::UtcNow.AddMinutes([int]$script:KbLonghorn.Config.WaitMinutes)
    while ($true) {
        $script:KbLonghorn.State = $null
        $r = Invoke-KbLonghornNode -Command 'skip'
        if ($r.Exit -eq 0) { return }
        if ($r.Exit -ne 3 -or [DateTime]::UtcNow -ge $deadline) { throw ([string]$r.Err).Trim() }
        Wait-KbSleep 5
    }
}

function Test-KbLonghornLabel {
    $s = Get-KbLonghornState
    if ($s -and $s.labelled -eq 'yes') { return 'done' }
    return 'todo'
}

# -Part disk: the disk, its mount and the packages, which need only SSH, so each target runs them right after K3s
# Ready: a VM that booted without its disk (K3s waits for the mount) is reported, or mended, there, before the steps
# that need the API. -Part node: local-path and the node label, which need the API, after Cilium. Both by default.
function Get-KbLonghornSteps([hashtable]$Config, [string]$Target, [ValidateSet('all', 'disk', 'node')][string]$Part = 'all') {
    Set-KbLonghornConfig $Config $Target
    $disk = @(
        (New-KbStep -Name 'Longhorn disk' -Phase cluster -Check { Test-KbLonghornDisk } -Do { Add-KbLonghornDisk })
        (New-KbStep -Name 'Longhorn mount' -Phase cluster -Check { Test-KbLonghornMount } -Do { $null = Invoke-KbLonghornChange 'prepare' @(Get-KbLonghornSelector) })
        (New-KbStep -Name 'Longhorn packages' -Phase cluster -Check { Test-KbLonghornPackages } -Do { $null = Invoke-KbLonghornChange 'packages' })
    )
    $node = @(
        (New-KbStep -Name 'Longhorn local-path' -Phase cluster -Check { Test-KbLonghornSkip } -Do { Set-KbLonghornSkip })
        (New-KbStep -Name 'Longhorn node label' -Phase cluster -Check { Test-KbLonghornLabel } -Do { $null = Invoke-KbLonghornChange 'label' })
    )
    switch ($Part) {
        'disk' { return $disk }
        'node' { return $node }
        default { return @($disk + $node) }
    }
}

# ---- src/39-BackupTunnel.ps1 ----
# The USB stick backups' tunnel: kept VMs only, after Flux, on every paste. These three steps are Proxmox's; the
# Hyper-V PC's own steps (41-UsbBackupHyperV.ps1) reuse the tunnel user step with Set-KbBackupConfig -Target
# hyperv. The Proxmox
# host's usb-backup step (host/proxmox/claude-proxmox-setup.sh) makes /etc/kit-backup with the tunnel's SSH key; this
# step then
#   1. puts the kit-backup user on the VM: cloud-init/backup-tunnel.sh over the bootstrap's SSH, under sudo, with the
#      host's public key and garage-s3's fixed clusterIP (forward to that one port, nothing else, no shell);
#   2. tells the host where the VM is: /etc/kit-backup/vm, its VMID, address and the SSH host key the bootstrap pinned;
#   3. copies the host's alert token (/etc/kit-backup/github-token, pasted there by hand) into Secret
#      garage/backup-alerts, for the cluster's stick alerts.
# Before the host step has run, every step is skipped with the reason and the paste still passes. Secrets travel only
# on stdin and are registered, so no line shows them. The host's Garage keys are pasted by hand until they come from SOPS.

$script:KbBackupClusterIp = '10.43.0.39'

# Target proxmox (this file's three steps) or hyperv (41-UsbBackupHyperV.ps1 reuses the tunnel user step: the key is the
# PC's own C:\ProgramData\kit-backup\tunnel_ed25519.pub and the VM is reached at its fixed address).
function Set-KbBackupConfig([hashtable]$Config, [string]$Target = 'proxmox') { $script:KbBackup = @{ Config = $Config; Target = $Target } }
function Test-KbBackupHv { return ($script:KbBackup -and $script:KbBackup.Target -eq 'hyperv') }

# ---- Seams the tests stand in for.
# A file under /etc/kit-backup on the host, or $null when it isn't there.
function Get-KbBackupHostFile([string]$Name) {
    if ($Name -notmatch '^[a-z0-9_.-]+$') { throw "bad host file name $Name" }
    $f = "/etc/kit-backup/$Name"
    $r = Invoke-KbPx -AllowFail -Command "if [ -f $f ]; then cat $f; else echo kit-backup-missing >&2; exit 3; fi"
    if ($r.Exit -eq 3 -and [string]$r.Err -match 'kit-backup-missing') { return $null }
    if ($r.Exit -ne 0) { throw "reading $f on $($script:KbPxConfig.ProxmoxHost) failed (exit $($r.Exit)): $(Hide-KbSecret ([string]$r.Err).Trim())" }
    return [string]$r.Out
}

function Invoke-KbBackupTunnelNode([string]$Command, [string[]]$Arguments = @()) {
    $body = (Get-KbDataText 'cloud-init/backup-tunnel.sh') -replace "`r`n", "`n"
    $line = ((@('sudo', 'bash', '-s', '--', $Command) + @($Arguments)) | Where-Object { $_ }) -join ' '
    if (Test-KbBackupHv) { return (Invoke-KbSsh -HostName $script:KbHvConfig.Address -Command $line -InputText $body -TimeoutSec 300) }
    return (Invoke-KbSsh -HostName (Get-KbPxRecord).Address -Command $line -InputText $body -Options @("HostKeyAlias=$((Get-KbPxFiles).Alias)") -TimeoutSec 300)
}

function Invoke-KbBackupKubectl([string[]]$ArgumentList, [string]$InputText) {
    return (Invoke-KbProcess -FilePath (Get-KbKubectlPath) -ArgumentList (@('--kubeconfig', (Get-KbPxFiles).Kubeconfig) + @($ArgumentList)) -InputText $InputText -TimeoutSec 120)
}

# ---- The tunnel key, from the host: @{ Type; Key } or $null.
function Get-KbBackupTunnelKey {
    if (Test-KbBackupHv) {
        $f = Join-Path (Get-KbUsbRoot) 'tunnel_ed25519.pub'
        $t = if (Test-Path -LiteralPath $f) { [IO.File]::ReadAllText($f) } else { $null }
        $where = $f
    } else {
        $t = Get-KbBackupHostFile 'tunnel_ed25519.pub'
        $where = "/etc/kit-backup/tunnel_ed25519.pub on $($script:KbPxConfig.ProxmoxHost)"
    }
    if (-not $t) { return $null }
    $p = @($t.Trim() -split '\s+')
    if ($p.Count -lt 2 -or $p[0] -ne 'ssh-ed25519' -or $p[1] -notmatch '^[A-Za-z0-9+/]+=*$') {
        throw "$where isn't an ssh-ed25519 public key"
    }
    return @{ Type = $p[0]; Key = $p[1] }
}

function New-KbBackupNotYet {
    if (Test-KbBackupHv) { return @{ State = 'skipped'; Reason = 'no tunnel key in C:\ProgramData\kit-backup yet: the USB backup folder step makes it' } }
    return @{ State = 'skipped'; Reason = "no USB stick backups on $($script:KbPxConfig.ProxmoxHost) yet: run the host script's usb-backup step first" }
}

# ---- Step 1: the kit-backup user on the VM.
function Get-KbBackupTunnelArgs([hashtable]$Key) { return @($script:KbBackupClusterIp, $Key.Type, $Key.Key) }

function Test-KbBackupTunnelUser {
    $k = Get-KbBackupTunnelKey
    if (-not $k) { return (New-KbBackupNotYet) }
    $r = Invoke-KbBackupTunnelNode -Command 'state' -Arguments (Get-KbBackupTunnelArgs $k)
    if ($r.Exit -ne 0) { return (New-KbUnknown "reading the VM's kit-backup user failed (exit $($r.Exit)): $(([string]$r.Err).Trim())") }
    $s = @{}
    foreach ($l in (([string]$r.Out) -split "`r?`n")) { if ($l -match '^([a-z]+)=(.*)$') { $s[$Matches[1]] = $Matches[2] } }
    if ($s.user -eq 'yes' -and $s.keys -eq 'ok' -and $s.sshd -eq 'ok') { return 'done' }
    return 'todo'
}

function Set-KbBackupTunnelUser {
    $k = Get-KbBackupTunnelKey
    $r = Invoke-KbBackupTunnelNode -Command 'apply' -Arguments (Get-KbBackupTunnelArgs $k)
    if ($r.Exit -ne 0) {
        $why = ([string]$r.Err).Trim()
        if (-not $why) { $why = "the VM's backup-tunnel.sh apply failed (exit $($r.Exit))" }
        throw $why
    }
    foreach ($l in (([string]$r.Out) -split "`r?`n")) { if ($l.Trim()) { Write-KbLine info $l.Trim() } }
}

# ---- Step 2: /etc/kit-backup/vm on the host.
function Get-KbBackupVmText {
    $rec = Get-KbPxRecord
    $alias = (Get-KbPxFiles).Alias
    $line = @(Get-KbKnownHostLines | Where-Object { ($_ -split '\s+')[0] -eq $alias })
    if (-not $line.Count) { throw "the VM's host key isn't in the bootstrap's known_hosts ($alias)" }
    $p = @($line[0] -split '\s+')
    return "vmid=$([int]$rec.VmId)`naddress=$([string]$rec.Address)`nhostkey=$($p[1]) $($p[2])`n"
}

function Write-KbBackupHostFile([string]$Name, [string]$Text) {
    $null = Invoke-KbPx -Command "umask 077 && cat > /etc/kit-backup/$Name.new && mv /etc/kit-backup/$Name.new /etc/kit-backup/$Name" -InputText $Text
}

function Test-KbBackupVmFile {
    if (-not (Get-KbBackupTunnelKey)) { return (New-KbBackupNotYet) }
    $have = Get-KbBackupHostFile 'vm'
    if ($have -and (($have -replace "`r`n", "`n") -eq (Get-KbBackupVmText))) { return 'done' }
    return 'todo'
}

# ---- Step 3: the alert token, host to cluster.
function Get-KbBackupHostToken {
    $t = Get-KbBackupHostFile 'github-token'
    if (-not $t -or -not $t.Trim()) { return $null }
    $t = $t.Trim()
    Register-KbSecret $t
    return $t
}

# The label the alert issues get: alert_label= in the host's /etc/kit-backup/config (none: the issues get no label).
function Get-KbBackupHostLabel {
    $c = Get-KbBackupHostFile 'config'
    if (-not $c) { return '' }
    $l = ''
    foreach ($line in ($c -split "`r?`n")) { if ($line -match '^alert_label=(.*)$') { $l = $Matches[1].Trim() } }
    if ($l -notmatch '^[A-Za-z0-9 _.-]{0,50}$') { throw "alert_label in the host's /etc/kit-backup/config isn't a plain label: $l" }
    return $l
}

function Test-KbBackupToken {
    if (-not (Get-KbBackupTunnelKey)) { return (New-KbBackupNotYet) }
    $t = Get-KbBackupHostToken
    if (-not $t) { return @{ State = 'skipped'; Reason = "no alert token on $($script:KbPxConfig.ProxmoxHost) yet: the host script's usb-backup step asks for it" } }
    $ns = Invoke-KbBackupKubectl -ArgumentList @('get', 'namespace', 'garage', '-o', 'name', '--request-timeout=20s')
    if ($ns.Exit -ne 0) {
        if ([string]$ns.Err -match 'NotFound|not found') { return @{ State = 'skipped'; Reason = 'Flux hasn''t made the garage namespace yet; the next paste copies the alert token' } }
        return (New-KbUnknown "kubectl get namespace garage: $(Hide-KbSecret ([string]$ns.Err).Trim())")
    }
    $r = Invoke-KbBackupKubectl -ArgumentList @('get', 'secret', 'backup-alerts', '-n', 'garage', '-o', 'jsonpath={.data.token} {.data.label}', '--request-timeout=20s')
    if ($r.Exit -ne 0) {
        if ([string]$r.Err -match 'NotFound|not found') { return 'todo' }
        return (New-KbUnknown "kubectl get secret backup-alerts: $(Hide-KbSecret ([string]$r.Err).Trim())")
    }
    $parts = @(([string]$r.Out).Trim() -split ' ') + @('', '')
    $have = @(foreach ($p in $parts[0..1]) { try { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) } catch { '' } })
    if ($have[0] -eq $t -and $have[1] -eq (Get-KbBackupHostLabel)) { return 'done' }
    return 'todo'
}

function Set-KbBackupToken {
    $t = Get-KbBackupHostToken
    if ($t -match '["\\\r\n]') { throw 'the alert token on the host holds a quote, a backslash or a newline' }
    $yaml = @(
        'apiVersion: v1'
        'kind: Secret'
        'metadata:'
        '  name: backup-alerts'
        '  namespace: garage'
        '  labels:'
        '    app.kubernetes.io/managed-by: kit-bootstrap'
        'type: Opaque'
        'stringData:'
        "  token: `"$t`""
        "  label: `"$(Get-KbBackupHostLabel)`""
    ) -join "`n"
    $r = Invoke-KbBackupKubectl -ArgumentList @('apply', '-f', '-') -InputText ($yaml + "`n")
    if ($r.Exit -ne 0) { throw "kubectl apply of Secret garage/backup-alerts failed: $(Hide-KbSecret ([string]$r.Err).Trim())" }
    Write-KbLine info 'copied the alert token into Secret garage/backup-alerts'
}

function Get-KbBackupTunnelSteps([hashtable]$Config) {
    Set-KbBackupConfig $Config
    if ($Config.Throwaway) { return @() }
    return @(
        (New-KbStep -Name 'Backup tunnel user' -Phase cluster -Check { Test-KbBackupTunnelUser } -Do { Set-KbBackupTunnelUser })
        (New-KbStep -Name 'Backup VM on the host' -Phase cluster -Check { Test-KbBackupVmFile } -Do { Write-KbBackupHostFile 'vm' (Get-KbBackupVmText) })
        (New-KbStep -Name 'Backup alert token' -Phase cluster -Check { Test-KbBackupToken } -Do { Set-KbBackupToken })
    )
}

# ---- src/40-Flux.ps1 ----
# Flux, the last cluster-phase step. The PC applies Flux's pinned install.yaml with kubectl, then the source
# objects, so the cluster never writes to Git. Without -Temperament Flux watches the public continuo base; with it,
# the private temperament repo's clusters/<env> folder, read with a read-only deploy key and decrypted with that
# environment's age key, both read from 1Password with a pinned op.
# - A rerun never reapplies install.yaml over a Flux that is there: Git may have upgraded it.
# - A cluster that watches another repo or folder is never repointed; the run fails and says how to move it.
# - Tokens and keys live only in memory and in the child's environment; every one is registered for scrubbing. The
#   test token comes from OP_SERVICE_ACCOUNT_TOKEN or Credential Manager or one prompt; the prod token never comes
#   from the environment. A check never prompts.
# The steps read their state from $script:KbFlux (no closures: a closure can't see the built file's functions).

function Read-KbSecureHost([string]$Prompt) { return (Read-Host -Prompt $Prompt -AsSecureString) }

function New-KbSecure([string]$Text) {
    $s = New-Object Security.SecureString
    foreach ($c in $Text.ToCharArray()) { $s.AppendChar($c) }
    $s.MakeReadOnly()
    return $s
}

function ConvertTo-KbBase64([string]$Text) { return [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text)) }

# ---- kubectl
function Invoke-KbKubectl([string[]]$ArgumentList, [string]$InputText, [int]$TimeoutSec = 120) {
    return (Invoke-KbProcess -FilePath (Get-KbKubectlPath) -ArgumentList (@('--kubeconfig', $script:KbFlux.Kubeconfig) + @($ArgumentList)) -InputText $InputText -TimeoutSec $TimeoutSec)
}

# The object as dictionaries, or $null when it (or its kind, before Flux's CRDs exist) isn't there.
function Get-KbKubeObject([string]$Kind, [string]$Name, [string]$Namespace = 'flux-system') {
    $a = @('get', $Kind)
    if ($Name) { $a += $Name }
    $a += @('-n', $Namespace, '-o', 'json', '--request-timeout=20s')
    $r = Invoke-KbKubectl -ArgumentList $a -TimeoutSec 60
    if ($r.Exit -ne 0) {
        if ([string]$r.Err -match 'NotFound|not found|doesn''t have a resource type') { return $null }
        throw "kubectl get $Kind $Name -n ${Namespace}: $(Hide-KbSecret ([string]$r.Err).Trim())"
    }
    return (ConvertFrom-KbJson ([string]$r.Out))
}

function Get-KbField($Object, [string[]]$Path) {
    $o = $Object
    foreach ($p in $Path) {
        if ($o -is [Collections.IDictionary] -and ([Collections.IDictionary]$o).Contains($p)) { $o = $o[$p] } else { return $null }
    }
    return $o
}

function Get-KbCondition($Object, [string]$Type) {
    return @(@(Get-KbField $Object 'status', 'conditions') | Where-Object { $_ -is [Collections.IDictionary] -and $_['type'] -eq $Type })[0]
}

function Test-KbConditionTrue($Object, [string]$Type) {
    $c = Get-KbCondition $Object $Type
    return ($null -ne $c -and [string]$c['status'] -eq 'True')
}

function Invoke-KbKubeApply([string]$Json, [string]$What) {
    $r = Invoke-KbKubectl -ArgumentList @('apply', '--server-side', '--field-manager=kit-bootstrap', '-f', '-') -InputText $Json
    if ($r.Exit -ne 0) { throw "kubectl apply of ${What} failed (exit $($r.Exit)): $(Hide-KbSecret ([string]$r.Err).Trim())" }
}

function Test-KbFluxCluster { return (Test-Path -LiteralPath $script:KbFlux.Kubeconfig) }

# ---- What the cluster watches
function Get-KbFluxSource([hashtable]$Config) {
    if ($Config.Temperament) {
        return @{
            # The user and host are joined here: publish.sh's private-data scan reads user@host as an email address.
            Repo = 'continuo-temperament'; Url = ('ssh://git' + '@github.com/' + $Config.Temperament + '.git')
            Path = "./clusters/$($Config.Environment)"; SecretRef = 'continuo-temperament-ssh'; Decrypt = $true
        }
    }
    return @{ Repo = 'continuo'; Url = [string]$Config.ContinuoUrl; Path = './infrastructure/flux/standalone'; SecretRef = ''; Decrypt = $false }
}

# ---- Step: Flux
function Get-KbFluxDeploys {
    $d = Get-KbKubeObject -Kind 'deploy'
    if ($null -eq $d) { return @() }
    return @(@(Get-KbField $d 'items') | Where-Object { $_ -is [Collections.IDictionary] })
}

function Test-KbFluxInstalled {
    if (-not (Test-KbFluxCluster)) { return 'todo' }
    $d = @(Get-KbFluxDeploys)
    if (-not $d.Count) { return 'todo' }
    if (@($d | Where-Object { -not (Test-KbConditionTrue $_ 'Available') }).Count) { return 'todo' }
    return 'done'
}

# install.yaml only onto a cluster with no Flux; a Flux that is there (perhaps upgraded by Git) is only waited for.
function Install-KbFlux {
    if (-not @(Get-KbFluxDeploys).Count) {
        $pin = (Get-KbPins).'flux-install'
        $file = Save-KbDownload -Pin $pin -Name "flux-install-$((Get-KbPinData).FluxVersion).yaml"
        $r = Invoke-KbKubectl -ArgumentList @('apply', '--server-side', '--force-conflicts', '-f', $file) -TimeoutSec 300
        if ($r.Exit -ne 0) { throw "kubectl apply of Flux's install.yaml failed (exit $($r.Exit)): $(Hide-KbSecret ([string]$r.Err).Trim())" }
    }
    $sec = [Math]::Max(60, [int]$script:KbFlux.Config.WaitMinutes * 60)
    $r = Invoke-KbKubectl -ArgumentList @('wait', '--for=condition=Available', 'deploy', '--all', '-n', 'flux-system', "--timeout=$($sec)s") -TimeoutSec ($sec + 60)
    if ($r.Exit -ne 0) { throw "Flux's controllers were not Available after $sec seconds: $(Hide-KbSecret ([string]$r.Err).Trim())" }
}

# ---- Step: 1Password CLI
function Get-KbOpPath { return (Join-Path (Get-KbPaths).Bin 'op.exe') }
function Test-KbOpExe { return (Test-Path -LiteralPath (Get-KbOpPath)) }

function Test-KbOpCli {
    $exe = Get-KbOpPath
    if ((Test-Path -LiteralPath $exe) -and (Get-KbSha256 $exe) -eq ([string](Get-KbPins).op.ExeSha256).ToLowerInvariant()) { return 'done' }
    return 'todo'
}

function Install-KbOpCli {
    $pin = (Get-KbPins).op
    $zip = Save-KbDownload -Pin $pin -Name (Split-Path -Leaf ([Uri]$pin.Url).AbsolutePath)
    $stage = Join-Path (Get-KbPaths).Cache 'op-new'
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    try {
        Expand-KbZip -Zip $zip -Destination $stage
        $exe = Join-Path $stage 'op.exe'
        if (-not (Test-Path -LiteralPath $exe)) { throw "op: the pinned zip holds no op.exe" }
        $got = Get-KbSha256 $exe
        if ($got -ne ([string]$pin.ExeSha256).ToLowerInvariant()) { throw "op: op.exe in the zip hashes $got, not the pinned $($pin.ExeSha256)" }
        $bin = (Get-KbPaths).Bin
        if (-not (Test-Path -LiteralPath $bin)) { New-Item -ItemType Directory -Force -Path $bin | Out-Null }
        Copy-Item -LiteralPath $exe -Destination (Get-KbOpPath) -Force
    } finally {
        if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
    }
}

# ---- 1Password
function Get-KbOpToken([ValidateSet('test', 'prod')][string]$Environment, [switch]$NoPrompt) {
    $target = "pcb-kit/continuo/op-$Environment-token"
    $t = $null
    if ($Environment -eq 'test' -and $env:OP_SERVICE_ACCOUNT_TOKEN) { $t = New-KbSecure $env:OP_SERVICE_ACCOUNT_TOKEN }
    if (-not $t) { $t = Get-KbSecret $target }
    if (-not $t) {
        if ($NoPrompt) { return $null }
        $t = Read-KbSecureHost "1Password service account token for the continuo-$Environment vault (read-only; kept encrypted in Credential Manager as $target)"
        if (-not $t -or $t.Length -eq 0) { throw "no 1Password token for continuo-$Environment was given" }
        Set-KbSecret -Target $target -Value $t
    }
    Register-KbSecret (ConvertFrom-KbSecureString $t)
    return $t
}

# op with the token only in its own environment, put back afterwards.
function Invoke-KbOp([string[]]$ArgumentList, [securestring]$Token) {
    $old = $env:OP_SERVICE_ACCOUNT_TOKEN
    try {
        $env:OP_SERVICE_ACCOUNT_TOKEN = ConvertFrom-KbSecureString $Token
        return (Invoke-KbProcess -FilePath (Get-KbOpPath) -ArgumentList $ArgumentList -TimeoutSec 120)
    } finally { $env:OP_SERVICE_ACCOUNT_TOKEN = $old }
}

function Read-KbOpItem([string]$Ref, [securestring]$Token) {
    $r = Invoke-KbOp -ArgumentList @('read', $Ref) -Token $Token
    if ($r.Exit -ne 0) { throw "op read $Ref failed (exit $($r.Exit)): $(Hide-KbSecret (([string]$r.Err) + ([string]$r.Out)).Trim())" }
    $v = ([string]$r.Out).TrimEnd("`r", "`n")
    if (-not $v) { throw "op read $Ref gave nothing" }
    Register-KbSecret $v
    foreach ($l in ($v -split "`r?`n")) { if ($l.Length -ge 8 -and $l -notlike '-----*') { Register-KbSecret $l } }
    return $v
}

# The deploy key (continuo-test) and the environment's age key; $null when -NoPrompt finds no token.
function Read-KbFluxKeys([hashtable]$Config, [switch]$NoPrompt) {
    $test = Get-KbOpToken -Environment test -NoPrompt:$NoPrompt
    if (-not $test) { return $null }
    $prod = $null
    if ($Config.Environment -eq 'prod') {
        $prod = Get-KbOpToken -Environment prod -NoPrompt:$NoPrompt
        if (-not $prod) { return $null }
    }
    $id = Read-KbOpItem 'op://continuo-test/flux-deploy-key/private key?ssh-format=openssh' $test
    $age = if ($prod) { Read-KbOpItem 'op://continuo-prod/flux-age-prod/password' $prod } else { Read-KbOpItem 'op://continuo-test/flux-age-test/password' $test }
    return @{ Identity = "$id`n"; AgeKey = $age }
}

# ---- Step: Flux keys
function Get-KbFluxSecretData([hashtable]$Keys) {
    $kh = (@((Get-KbPinData).GitHubKnownHosts) -join "`n") + "`n"
    $d = @{ Identity = (ConvertTo-KbBase64 $Keys.Identity); KnownHosts = (ConvertTo-KbBase64 $kh); Age = (ConvertTo-KbBase64 $Keys.AgeKey) }
    Register-KbSecret $d.Identity
    Register-KbSecret $d.Age
    return $d
}

function Test-KbFluxKeys {
    if (-not (Test-KbFluxCluster)) { return 'todo' }
    $ssh = Get-KbKubeObject -Kind 'secret' -Name $script:KbFlux.Source.SecretRef
    $age = Get-KbKubeObject -Kind 'secret' -Name 'sops-age'
    if ($null -eq $ssh -or $null -eq $age) { return 'todo' }
    if (-not (Test-KbOpExe)) { return 'todo' }
    $keys = Read-KbFluxKeys -Config $script:KbFlux.Config -NoPrompt
    if ($null -eq $keys) { return 'todo' }
    $d = Get-KbFluxSecretData $keys
    if ((Get-KbField $ssh 'data', 'identity') -ne $d.Identity) { return 'todo' }
    if ((Get-KbField $ssh 'data', 'known_hosts') -ne $d.KnownHosts) { return 'todo' }
    if ((Get-KbField $age 'data', 'age.agekey') -ne $d.Age) { return 'todo' }
    return 'done'
}

function Set-KbFluxKeys {
    $d = Get-KbFluxSecretData (Read-KbFluxKeys -Config $script:KbFlux.Config)
    $meta = { param($n) [ordered]@{ name = $n; namespace = 'flux-system' } }
    $list = [ordered]@{
        apiVersion = 'v1'; kind = 'List'
        items      = @(
            [ordered]@{ apiVersion = 'v1'; kind = 'Secret'; metadata = (& $meta $script:KbFlux.Source.SecretRef); type = 'Opaque'; data = [ordered]@{ identity = $d.Identity; known_hosts = $d.KnownHosts } }
            [ordered]@{ apiVersion = 'v1'; kind = 'Secret'; metadata = (& $meta 'sops-age'); type = 'Opaque'; data = [ordered]@{ 'age.agekey' = $d.Age } }
        )
    }
    Invoke-KbKubeApply -Json (ConvertTo-KbJson $list -Compress) -What 'the Flux key secrets'
}

# ---- Step: Flux source
function Get-KbFluxSourceJson([hashtable]$Source) {
    $git = [ordered]@{ interval = '1m'; url = $Source.Url; ref = [ordered]@{ branch = 'main' } }
    if ($Source.SecretRef) { $git.secretRef = [ordered]@{ name = $Source.SecretRef } }
    $ks = [ordered]@{ interval = '10m'; path = $Source.Path; prune = $true; sourceRef = [ordered]@{ kind = 'GitRepository'; name = $Source.Repo } }
    if ($Source.Decrypt) { $ks.decryption = [ordered]@{ provider = 'sops'; secretRef = [ordered]@{ name = 'sops-age' } } }
    $list = [ordered]@{
        apiVersion = 'v1'; kind = 'List'
        items      = @(
            [ordered]@{ apiVersion = 'source.toolkit.fluxcd.io/v1'; kind = 'GitRepository'; metadata = [ordered]@{ name = $Source.Repo; namespace = 'flux-system' }; spec = $git }
            [ordered]@{ apiVersion = 'kustomize.toolkit.fluxcd.io/v1'; kind = 'Kustomization'; metadata = [ordered]@{ name = 'cluster'; namespace = 'flux-system' }; spec = $ks }
        )
    }
    return (ConvertTo-KbJson $list -Compress)
}

function Test-KbFluxSource {
    if (-not (Test-KbFluxCluster)) { return 'todo' }
    $want = $script:KbFlux.Source
    $k = Get-KbKubeObject -Kind 'kustomization' -Name 'cluster'
    if ($null -eq $k) { return 'todo' }
    $path = [string](Get-KbField $k 'spec', 'path')
    $src = [string](Get-KbField $k 'spec', 'sourceRef', 'name')
    $g = if ($src) { Get-KbKubeObject -Kind 'gitrepository' -Name $src } else { $null }
    $url = if ($g) { [string](Get-KbField $g 'spec', 'url') } else { "a missing GitRepository $src" }
    if ($src -eq $want.Repo -and $url -eq $want.Url -and $path -eq $want.Path) { return 'done' }
    return (New-KbUnknown "this cluster watches $url at $path, not $($want.Url) at $($want.Path); nothing was changed. To move it on purpose, see 'Moving a cluster' in continuo's infrastructure/flux/README.md")
}

function Set-KbFluxSource { Invoke-KbKubeApply -Json (Get-KbFluxSourceJson $script:KbFlux.Source) -What 'the Flux source' }

# ---- Step: Flux synced
function Test-KbFluxSynced {
    if (-not (Test-KbFluxCluster)) { return 'todo' }
    $k = Get-KbKubeObject -Kind 'kustomization' -Name 'cluster'
    if ($null -eq $k -or -not (Test-KbConditionTrue $k 'Ready')) { return 'todo' }
    $g = Get-KbKubeObject -Kind 'gitrepository' -Name ([string](Get-KbField $k 'spec', 'sourceRef', 'name'))
    $rev = [string](Get-KbField $g 'status', 'artifact', 'revision')
    if (-not $rev -or [string](Get-KbField $k 'status', 'lastAppliedRevision') -ne $rev) { return 'todo' }
    $h = Get-KbKubeObject -Kind 'deploy' -Name 'hello' -Namespace 'hello'
    if ($null -eq $h -or -not (Test-KbConditionTrue $h 'Available')) { return 'todo' }
    # The policy engine, where this revision has it: an older pinned revision (prod before its promotion) has neither.
    foreach ($n in $script:KbFluxOptional) {
        $o = Get-KbKubeObject -Kind 'kustomization' -Name $n
        if ($null -ne $o -and -not (Test-KbConditionTrue $o 'Ready')) { return 'todo' }
    }
    return 'done'
}

# Kustomizations 'Flux synced' waits for only when the applied revision has them.
$script:KbFluxOptional = @('kyverno', 'kyverno-policies')

# What Flux says about each source and Kustomization, for a failure.
function Get-KbFluxStatusText {
    $out = foreach ($o in @(
            @('gitrepository', $script:KbFlux.Source.Repo), @('gitrepository', 'continuo'),
            @('kustomization', 'cluster'), @('kustomization', 'flux'), @('kustomization', 'cilium'), @('kustomization', 'hello'),
            @('kustomization', 'longhorn-crds'), @('kustomization', 'longhorn'), @('kustomization', 'longhorn-jobs'),
            @('kustomization', 'kyverno'), @('kustomization', 'kyverno-policies'))) {
        try { $x = Get-KbKubeObject -Kind $o[0] -Name $o[1] } catch { $x = $null }
        if ($null -eq $x) { continue }
        $c = Get-KbCondition $x 'Ready'
        $msg = if ($c) { "$($c['status']), $($c['message'])" } else { 'no status yet' }
        "$($o[0]) $($o[1]): $msg"
    }
    $u = @($out | Select-Object -Unique)
    if (-not $u.Count) { return 'Flux reports nothing yet' }
    return ($u -join '; ')
}

function Wait-KbFluxSynced {
    $min = [int]$script:KbFlux.Config.WaitMinutes
    $deadline = [DateTime]::UtcNow.AddMinutes($min)
    while ($true) {
        if ((Test-KbFluxSynced) -eq 'done') { return }
        if ([DateTime]::UtcNow -ge $deadline) { break }
        Wait-KbSleep 10
    }
    throw "not synced after $min minutes ($(Get-KbFluxStatusText))"
}

# ---- The steps
function Get-KbFluxSteps([hashtable]$Config, [string]$Kubeconfig) {
    $script:KbFlux = @{ Config = $Config; Kubeconfig = $Kubeconfig; Source = (Get-KbFluxSource $Config) }
    $steps = @((New-KbStep -Name 'Flux' -Phase cluster -Check { Test-KbFluxInstalled } -Do { Install-KbFlux }))
    if ($Config.Temperament) {
        $steps += (New-KbStep -Name '1Password CLI' -Phase cluster -Check { Test-KbOpCli } -Do { Install-KbOpCli })
        $steps += (New-KbStep -Name 'Flux keys' -Phase cluster -Check { Test-KbFluxKeys } -Do { Set-KbFluxKeys })
    }
    $steps += (New-KbStep -Name 'Flux source' -Phase cluster -Check { Test-KbFluxSource } -Do { Set-KbFluxSource })
    $steps += (New-KbStep -Name 'Flux synced' -Phase cluster -Check { Test-KbFluxSynced } -Do { Wait-KbFluxSynced })
    return $steps
}

# ---- src/41-UsbBackupHyperV.ps1 ----
# The USB stick backups on the Hyper-V PC (spec docs/superpowers/specs/2026-12-12-garage-usb-hyperv-design.md,
# section 4): kept VMs only, after Flux, on every paste. Asked once; every step reads first, so a rerun changes nothing.
#   USB backup answer    ask "Set up the USB stick backups on this PC? (y/n)" once, kept in the run record (UsbBackup);
#                        -UsbBackup asks again
#   USB backup tools     restic and rclone for Windows into C:\ProgramData\kit-backup\bin, checked by sha256
#   USB backup folder    the folder (SYSTEM and Administrators only), its config, the tunnel's SSH key; every secret
#                        file owned by SYSTEM with its own such ACL, repaired on a rerun, and the key read as SYSTEM
#   USB backup password  the restic password, shown once for 1Password and the Emergency Kit, then DPAPI-protected
#   USB stick            pick the stick (exFAT, KITBACKUP; never formatted), restic init, the restore files and tools
#   Backup tunnel user   the VM's forward-only kit-backup user (39-BackupTunnel.ps1, with the PC's own key)
#   Backup VM on the PC  the VM's address and pinned host key for the nightly job's tunnel
#   Backup Garage keys   backup-reader, backup-status-writer and drill-writer from Secret garage/garage-keys
#   Backup alert token   the GitHub token (Credential Manager) into Secret garage/backup-alerts, host hyperv, with the
#                        issues' label from -AlertLabel (kept in the config as alert_label); and, protected, into the
#                        folder, for the job's own reports on issue -ReportIssue (kept as report_issue)
#   USB backup tasks     the job script and the two SYSTEM tasks, \pcb-kit\KitUsbBackup and \pcb-kit\KitUsbDrill
#   USB backup tunnel    the job's -Mode tunnel run as SYSTEM: the nightly's tunnel, proven on every paste
# The job itself is bootstrap\hyperv\kit-usb-backup.ps1. No secret is ever on a command line or in the log.

$script:KbUsbKeyNames = @('backup-reader', 'backup-status-writer', 'drill-writer')
$script:KbUsbTokenTarget = 'pcb-kit/backup/alert-token'
$script:KbUsbTasks = @(
    @{ Name = 'KitUsbBackup'; Mode = 'nightly'; Trigger = 'daily 03:30' }
    @{ Name = 'KitUsbDrill'; Mode = 'drill'; Trigger = 'Sunday 05:00' }
)
$script:KbUsbStickFiles = @('RESTORE.md', 'restore.ps1', 'restore.sh')
$script:KbUsbSecretFiles = @('tunnel_ed25519', 'restic-password', 'garage-keys', 'github-token')

function Set-KbUsbConfig([hashtable]$Config) { $script:KbUsb = @{ Config = $Config; AskedNow = $false } }

# ---- Seams the tests stand in for.
function Get-KbUsbRoot { return (Join-Path $env:ProgramData 'kit-backup') }
# Volumes with a drive letter on a USB disk: @{ Letter; Label; FileSystem; Size; UniqueId }.
function Get-KbUsbVolumes {
    $out = @()
    foreach ($v in @(Get-Volume | Where-Object { $_.DriveLetter })) {
        $disk = Get-Partition -DriveLetter $v.DriveLetter -ErrorAction SilentlyContinue | Get-Disk -ErrorAction SilentlyContinue
        if (-not $disk -or [string]$disk.BusType -ne 'USB') { continue }
        $out += @{ Letter = [string]$v.DriveLetter; Label = [string]$v.FileSystemLabel; FileSystem = [string]$v.FileSystem; Size = [long]$v.Size; UniqueId = [string]$v.UniqueId }
    }
    return $out
}
function Protect-KbUsbFile([string]$Path, [string]$Text) {
    Add-Type -AssemblyName System.Security
    $b = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Text), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    [IO.File]::WriteAllBytes("$Path.new", $b)
    Move-Item -LiteralPath "$Path.new" -Destination $Path -Force
}
function Unprotect-KbUsbFile([string]$Path) {
    Add-Type -AssemblyName System.Security
    $b = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($Path), $null, [Security.Cryptography.DataProtectionScope]::LocalMachine)
    return [Text.Encoding]::UTF8.GetString($b)
}
function Set-KbUsbAcl([string]$Path) { Set-Acl -LiteralPath $Path -AclObject (New-KbUsbAcl) }
function Test-KbUsbAcl([string]$Path) { return (Test-KbUsbAclObject (Get-Acl -LiteralPath $Path)) }
# A secret file's own ACL. Only the DACL is written through .NET (it persists just the sections changed); the
# owner goes to SYSTEM through icacls, which an elevated paste can always do.
function Set-KbUsbFileAcl([string]$Path) {
    $acl = [IO.File]::GetAccessControl($Path)
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($r in @($acl.GetAccessRules($true, $false, [Security.Principal.SecurityIdentifier]))) { $null = $acl.RemoveAccessRuleSpecific($r) }
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', 'Allow')))
    }
    [IO.File]::SetAccessControl($Path, $acl)
    if ([IO.File]::GetAccessControl($Path).GetOwner([Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-18') {
        $o = & icacls.exe $Path /setowner '*S-1-5-18' /Q 2>&1 | Out-String
        if ($LASTEXITCODE) { throw "icacls couldn't make SYSTEM the owner of ${Path}: $($o.Trim())" }
    }
}
function Test-KbUsbFileAcl([string]$Path) { return (Test-KbUsbFileAclObject ([IO.File]::GetAccessControl($Path))) }
# Runs one program as SYSTEM, the nightly task's account, through a one-shot task: @{ Exit; Out } (stdout and stderr).
function Invoke-KbUsbAsSystem([string]$Exe, [string[]]$ArgumentList) {
    $run = Join-Path (Get-KbUsbRoot) 'run'
    if (-not (Test-Path -LiteralPath $run)) { New-Item -ItemType Directory -Force -Path $run | Out-Null }
    $out = Join-Path $run 'as-system.out'
    if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force }
    $line = (@(@($Exe) + @($ArgumentList) | ForEach-Object { '"' + $_ + '"' }) -join ' ') + " > `"$out`" 2>&1"
    $tp = '\pcb-kit\'; $tn = 'KitUsbAsSystem'
    $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\cmd.exe') -Argument "/d /c `"$line`""
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    $null = Register-ScheduledTask -TaskPath $tp -TaskName $tn -Action $action -Principal $principal -Settings $settings -Force
    try {
        Start-ScheduledTask -TaskPath $tp -TaskName $tn
        $until = (Get-Date).AddMinutes(3)
        do {
            Start-Sleep -Milliseconds 500
            $state = [string](Get-ScheduledTask -TaskPath $tp -TaskName $tn).State
            $rc = [long](Get-ScheduledTaskInfo -TaskPath $tp -TaskName $tn).LastTaskResult
        } while (($state -eq 'Running' -or $state -eq 'Queued' -or $rc -in 267009, 267011) -and (Get-Date) -lt $until)
        if ($state -eq 'Running' -or $rc -in 267009, 267011) { throw "$([IO.Path]::GetFileName($Exe)) as SYSTEM didn't finish in 3 minutes" }
        $text = if (Test-Path -LiteralPath $out) { [IO.File]::ReadAllText($out) } else { '' }
        return @{ Exit = $rc; Out = $text }
    } finally {
        Unregister-ScheduledTask -TaskPath $tp -TaskName $tn -Confirm:$false -ErrorAction SilentlyContinue
        if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force -ErrorAction SilentlyContinue }
    }
}
function Invoke-KbUsbKubectl([string[]]$ArgumentList, [string]$InputText) {
    return (Invoke-KbProcess -FilePath (Get-KbKubectlPath) -ArgumentList (@('--kubeconfig', (Get-KbHvFiles).Kubeconfig) + @($ArgumentList)) -InputText $InputText -TimeoutSec 120)
}
function Invoke-KbUsbRestic([string[]]$ArgumentList, [hashtable]$Env) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path (Get-KbUsbRoot) 'bin\restic.exe'
    $psi.Arguments = $ArgumentList -join ' '
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = [string]$Env[$k] }
    $p = [Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    return @{ Exit = $p.ExitCode; Out = $o.Result; Err = $e.Result }
}
function Get-KbUsbTask([string]$Name) { return (Get-ScheduledTask -TaskPath '\pcb-kit\' -TaskName $Name -ErrorAction SilentlyContinue) }
function Register-KbUsbTask([hashtable]$Task, [string]$Description) {
    $script = Join-Path (Get-KbUsbRoot) 'kit-usb-backup.ps1'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`" -Mode $($Task.Mode)"
    $trigger = if ($Task.Mode -eq 'nightly') { New-ScheduledTaskTrigger -Daily -At '03:30' } else { New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At '05:00' }
    $settings = New-ScheduledTaskSettingsSet -WakeToRun -StartWhenAvailable -ExecutionTimeLimit (New-TimeSpan -Hours 3) -MultipleInstances IgnoreNew
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
    $null = Register-ScheduledTask -TaskPath '\pcb-kit\' -TaskName $Task.Name -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description $Description -Force
}

# ---- The folder's ACL: inheritance off, full control for SYSTEM and Administrators only.
function New-KbUsbAcl {
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    $admins = New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'
    $acl.SetOwner($admins)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid),
                    'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    }
    return $acl
}
function Test-KbUsbAclObject($Acl) {
    if (-not $Acl.AreAccessRulesProtected) { return $false }
    $rules = @($Acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    $sids = @($rules | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique)
    if (($sids -join ',') -ne 'S-1-5-18,S-1-5-32-544') { return $false }
    foreach ($r in $rules) { if ($r.AccessControlType -ne 'Allow' -or $r.FileSystemRights -ne 'FullControl') { return $false } }
    return $true
}
# A secret file's ACL: the folder's, with SYSTEM the owner. Windows OpenSSH ignores a private key that any
# other account can touch, and ssh-keygen leaves the user who ran the paste on it.
function New-KbUsbFileAcl {
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-18'))
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', 'Allow')))
    }
    return $acl
}
function Test-KbUsbFileAclObject($Acl) {
    $owner = $Acl.GetOwner([Security.Principal.SecurityIdentifier])
    if (-not $owner -or $owner.Value -ne 'S-1-5-18') { return $false }
    return (Test-KbUsbAclObject $Acl)
}

# ---- The answer and the gate every later step checks first.
# The answer is the run record's UsbBackup, yes or no; -Remove forgets it with the record.
function Get-KbUsbAnswer {
    $r = Get-KbHvRecord
    if (-not $r) { return '' }
    return [string]$r.UsbBackup
}
function Get-KbUsbGate {
    $a = Get-KbUsbAnswer
    # The folder is open only to SYSTEM and Administrators, and a paste set up for Hyper-V work without UAC runs
    # unelevated: then skip, never fail, so the rest of the paste (the MCP phase) still runs.
    if ($a -eq 'yes' -and -not (Test-KbAdmin)) { return @{ State = 'skipped'; Reason = 'the USB stick backups need the paste run as administrator; this run was not elevated, so they were left as they are' } }
    if ($a -eq 'yes') { return $null }
    if ($a -eq 'no') { return @{ State = 'skipped'; Reason = 'you said no to USB stick backups on this PC; run the paste with -UsbBackup to set them up' } }
    return @{ State = 'skipped'; Reason = 'USB stick backups not set up: run the paste at the keyboard to answer' }
}
function Test-KbUsbAnswer {
    if ($script:KbUsb.AskedNow) { return 'done' }
    $a = Get-KbUsbAnswer
    if ($a -and -not $script:KbUsb.Config.UsbBackup) { return 'done' }
    if (-not (Test-KbKeyInput)) { return @{ State = 'skipped'; Reason = 'USB stick backups: no one at the keyboard to answer, so nothing was set up' } }
    return 'todo'
}
function Set-KbUsbAnswer {
    $r = ([string](Read-KbHost 'Set up the USB stick backups on this PC: a nightly encrypted copy of Garage to the stick? (y/n)')).Trim()
    $a = if ($r -match '^(y|yes)$') { 'yes' } else { 'no' }
    $rec = Get-KbHvRecord
    if (-not $rec) { throw 'this PC has no Hyper-V run record yet, so the answer has nowhere to go' }
    $rec.UsbBackup = $a
    Save-KbRunRecord $rec
    $script:KbUsb.AskedNow = $true
    Write-KbLine info "USB stick backups: $a"
}

# ---- Config: key=value, defaults filled in, values the paste owns overwritten.
function Read-KbUsbKv([string]$Path) {
    $h = @{}
    if (Test-Path -LiteralPath $Path) { foreach ($l in [IO.File]::ReadAllLines($Path)) { if ($l -match '^([A-Za-z0-9_.-]+)=(.*)$') { $h[$Matches[1]] = $Matches[2] } } }
    return $h
}
function Write-KbUsbKv([string]$Path, [hashtable]$Values) {
    $t = (@($Values.Keys | Sort-Object | ForEach-Object { "$_=$($Values[$_])" }) -join "`n") + "`n"
    [IO.File]::WriteAllText("$Path.new", $t)
    Move-Item -LiteralPath "$Path.new" -Destination $Path -Force
}
function Get-KbUsbConfigPath { return (Join-Path (Get-KbUsbRoot) 'config') }
function Get-KbUsbDefaults {
    $g = [long]1073741824
    return @{ keep_nights = '14'; min_keep = '3'; alert_pct = '80'; read_data_parts = '4'; reserve_min_bytes = [string](10 * $g)
        pc_reserve_bytes = [string](20 * $g); max_runtime = '3h'; cluster_ip = $script:KbBackupClusterIp; local_port = '13900' }
}

# ---- Step: tools.
function Get-KbUsbToolPins {
    $p = Get-KbPins
    return @{ restic = $p['restic-windows']; rclone = $p['rclone-windows'] }
}
function Get-KbUsbToolsText { $p = Get-KbUsbToolPins; return "restic=$($p.restic.Sha256)`nrclone=$($p.rclone.Sha256)`n" }
function Test-KbUsbTools {
    $g = Get-KbUsbGate; if ($g) { return $g }
    $bin = Join-Path (Get-KbUsbRoot) 'bin'
    foreach ($f in 'restic.exe', 'rclone.exe', 'versions') { if (-not (Test-Path -LiteralPath (Join-Path $bin $f))) { return 'todo' } }
    if ([IO.File]::ReadAllText((Join-Path $bin 'versions')) -ne (Get-KbUsbToolsText)) { return 'todo' }
    return 'done'
}
function Set-KbUsbTools {
    $root = Get-KbUsbRoot
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Force -Path $root | Out-Null; Set-KbUsbAcl $root }
    $bin = Join-Path $root 'bin'
    if (-not (Test-Path -LiteralPath $bin)) { New-Item -ItemType Directory -Force -Path $bin | Out-Null }
    $pins = Get-KbUsbToolPins
    foreach ($tool in 'restic', 'rclone') {
        $pin = $pins[$tool]
        $zip = Save-KbDownload -Pin $pin -Name ([IO.Path]::GetFileName(([Uri]$pin.Url).AbsolutePath))
        $tmp = Join-Path (Get-KbPaths).Cache "$tool-unzip"
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
        Expand-KbZip $zip $tmp
        $exe = @(Get-ChildItem -LiteralPath $tmp -Recurse -File -Filter "$tool*.exe")
        if ($exe.Count -ne 1) { throw "$tool's zip holds $($exe.Count) $tool*.exe files, not one" }
        Copy-Item -LiteralPath $exe[0].FullName -Destination (Join-Path $bin "$tool.exe") -Force
        Remove-Item -LiteralPath $tmp -Recurse -Force
    }
    [IO.File]::WriteAllText((Join-Path $bin 'versions'), (Get-KbUsbToolsText))
    Write-KbLine info "restic $((Get-KbPinData).ResticVersion) and rclone $((Get-KbPinData).RcloneVersion) are in $bin"
}

# ---- Step: folder, config and tunnel key.
function Test-KbUsbFolder {
    $g = Get-KbUsbGate; if ($g) { return $g }
    $root = Get-KbUsbRoot
    if (-not (Test-Path -LiteralPath $root) -or -not (Test-KbUsbAcl $root)) { return 'todo' }
    foreach ($f in 'tunnel_ed25519', 'tunnel_ed25519.pub') { if (-not (Test-Path -LiteralPath (Join-Path $root $f))) { return 'todo' } }
    foreach ($f in $script:KbUsbSecretFiles) {
        $p = Join-Path $root $f
        if ((Test-Path -LiteralPath $p) -and -not (Test-KbUsbFileAcl $p)) { return 'todo' }
    }
    $c = Read-KbUsbKv (Get-KbUsbConfigPath)
    foreach ($k in (Get-KbUsbDefaults).Keys) { if (-not $c.ContainsKey($k)) { return 'todo' } }
    return 'done'
}
function Set-KbUsbFolder {
    $root = Get-KbUsbRoot
    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Force -Path $root | Out-Null }
    Set-KbUsbAcl $root
    $key = Join-Path $root 'tunnel_ed25519'
    $made = $false
    if (-not (Test-Path -LiteralPath $key)) {
        foreach ($p in $key, "$key.pub") { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } }
        Invoke-KbUsbSshKeygen $key
        $made = $true
        Write-KbLine info "made the tunnel's SSH key ($key.pub)"
    }
    foreach ($f in $script:KbUsbSecretFiles) {
        $p = Join-Path $root $f
        if (-not (Test-Path -LiteralPath $p) -or (Test-KbUsbFileAcl $p)) { continue }
        Set-KbUsbFileAcl $p
        if ($made -and $p -eq $key) { Write-KbLine info "locked the tunnel's SSH key to SYSTEM and Administrators" }
        else { Write-KbLine info "repaired the permissions on ${f}: it let in more than SYSTEM and Administrators; now SYSTEM owns it and only they can open it" }
    }
    Assert-KbUsbKeyAsSystem $key
    $c = Read-KbUsbKv (Get-KbUsbConfigPath)
    $d = Get-KbUsbDefaults
    foreach ($k in $d.Keys) { if (-not $c.ContainsKey($k)) { $c[$k] = $d[$k] } }
    Write-KbUsbKv (Get-KbUsbConfigPath) $c
}
# The key the way the nightly task sees it: ssh-keygen -y as SYSTEM loads it through the same permission check ssh
# makes, and needs no VM, so it works before the tunnel user exists.
function Assert-KbUsbKeyAsSystem([string]$Key) {
    $r = Invoke-KbUsbAsSystem (Join-Path $env:SystemRoot 'System32\OpenSSH\ssh-keygen.exe') @('-y', '-f', $Key)
    $want = @(([IO.File]::ReadAllText("$Key.pub")).Trim() -split '\s+')[0..1] -join ' '
    $have = @(([string]$r.Out).Trim() -split '\s+' | Select-Object -First 2) -join ' '
    if ($r.Exit -eq 0 -and $have -eq $want) { return }
    $why = (@(([string]$r.Out) -split "`r?`n" | Where-Object { $_.Trim() }) -join ' ').Trim()
    if ($why.Length -gt 400) { $why = $why.Substring(0, 400) }
    throw "SYSTEM, the account the nightly task runs as, can't use the tunnel key $Key (ssh-keygen -y exit $($r.Exit)): $why"
}
function Invoke-KbUsbSshKeygen([string]$Path) {
    & ssh-keygen.exe -q -t ed25519 -N '""' -C kit-usb-backup@hyperv -f $Path
    if ($LASTEXITCODE) { throw "ssh-keygen failed (exit $LASTEXITCODE)" }
}

# ---- Step: the restic password.
function Get-KbUsbPasswordPath { return (Join-Path (Get-KbUsbRoot) 'restic-password') }
function Test-KbUsbPassword {
    $g = Get-KbUsbGate; if ($g) { return $g }
    if (Test-Path -LiteralPath (Get-KbUsbPasswordPath)) { return 'done' }
    if (-not (Test-KbKeyInput)) { return @{ State = 'skipped'; Reason = 'the restic password is shown once and needs you at the keyboard; run the paste there' } }
    return 'todo'
}
function New-KbUsbPassword {
    $b = New-Object byte[] 32
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($b) } finally { $rng.Dispose() }
    return [Convert]::ToBase64String($b)
}
# Straight to the console: never Write-KbLine, which keeps a log.
function Show-KbUsbSecretBox([string]$Secret) {
    $lines = @(
        'The USB stick''s restic password. It is shown this once.'
        'Save it now in 1Password, entry "Hyper-V PC, USB stick restic password",'
        'and in the Emergency Kit. Without it nothing on the stick can be read.'
        ''
        "    $Secret"
    )
    $w = ($lines | Measure-Object Length -Maximum).Maximum + 2
    Write-Host ('+' + ('-' * $w) + '+') -ForegroundColor Yellow
    foreach ($l in $lines) { Write-Host ('| ' + $l.PadRight($w - 1) + '|') -ForegroundColor Yellow }
    Write-Host ('+' + ('-' * $w) + '+') -ForegroundColor Yellow
}
function Set-KbUsbPassword {
    $pw = New-KbUsbPassword
    Show-KbUsbSecretBox $pw
    Register-KbSecret $pw
    $r = ([string](Read-KbHost 'Type stored once it is in 1Password and the Emergency Kit')).Trim()
    if ($r -ne 'stored') { throw "the restic password wasn't saved (you typed '$r', not stored); the next paste makes a new one" }
    Protect-KbUsbFile (Get-KbUsbPasswordPath) $pw
    Set-KbUsbFileAcl (Get-KbUsbPasswordPath)
    Write-KbLine info 'the restic password is saved, protected, for the nightly job'
}

# ---- Step: the stick.
function Get-KbUsbStickVolume {
    $id = (Read-KbUsbKv (Get-KbUsbConfigPath))['stick_id']
    if (-not $id) { return $null }
    return @(Get-KbUsbVolumes | Where-Object { $_.UniqueId -eq $id })[0]
}
# A path on the stick: a seam, since the tests have no drive letter to give it.
function Get-KbUsbStickPath([string]$Letter, [string]$Rel) { return ("${Letter}:\" + $Rel) }
function Test-KbUsbStickFormat($Volume) { return ($Volume.FileSystem -eq 'exFAT' -and $Volume.Label -eq 'KITBACKUP') }
function Get-KbUsbStickTools {
    $p = Get-KbPins
    return @(foreach ($n in @(@('restic-windows', 'rclone-windows') + @($p.Keys | Where-Object { $_ -like 'stick-*' } | Sort-Object))) { $p[$n] })
}
function Test-KbUsbStickFiles([string]$Letter) {
    foreach ($f in $script:KbUsbStickFiles) {
        $p = Get-KbUsbStickPath $Letter $f
        if (-not (Test-Path -LiteralPath $p)) { return $false }
        if ([IO.File]::ReadAllText($p) -ne ((Get-KbDataText "hyperv/stick/$f") -replace "`r`n", "`n")) { return $false }
    }
    foreach ($t in (Get-KbUsbStickTools)) {
        $p = Get-KbUsbStickPath $Letter ("tools\" + [IO.Path]::GetFileName(([Uri]$t.Url).AbsolutePath))
        if (-not (Test-Path -LiteralPath $p) -or (Get-KbSha256 $p) -ne $t.Sha256) { return $false }
    }
    return $true
}
function Test-KbUsbStick {
    $g = Get-KbUsbGate; if ($g) { return $g }
    $id = (Read-KbUsbKv (Get-KbUsbConfigPath))['stick_id']
    if (-not $id) {
        if (-not (Test-KbKeyInput)) { return @{ State = 'skipped'; Reason = 'picking the stick needs you at the keyboard; run the paste there' } }
        return 'todo'
    }
    $v = Get-KbUsbStickVolume
    if (-not $v) { return @{ State = 'skipped'; Reason = "the stick ($id) isn't plugged in; the nightly copy reports it, and the next paste with it in refreshes it" } }
    if (-not (Test-Path -LiteralPath (Get-KbUsbStickPath $v.Letter 'restic\config'))) { return 'todo' }
    if (-not (Test-KbUsbStickFiles $v.Letter)) { return 'todo' }
    return 'done'
}
function Select-KbUsbStick {
    $vols = @(Get-KbUsbVolumes)
    if (-not $vols.Count) { throw 'no USB drive with a drive letter is plugged in; plug the stick in and run the paste again' }
    Write-KbLine info 'USB drives:'
    for ($i = 0; $i -lt $vols.Count; $i++) {
        $v = $vols[$i]
        Write-KbLine info ("  {0}. {1}: {2} ({3}, {4:N0} GB)" -f ($i + 1), $v.Letter, $v.Label, $v.FileSystem, ($v.Size / 1e9))
    }
    $r = ([string](Read-KbHost "Which is the backup stick? (1-$($vols.Count))")).Trim()
    $n = 0
    if (-not [int]::TryParse($r, [ref]$n) -or $n -lt 1 -or $n -gt $vols.Count) { throw "'$r' isn't one of 1 to $($vols.Count); nothing was changed" }
    return $vols[$n - 1]
}
function Set-KbUsbStick {
    $c = Read-KbUsbKv (Get-KbUsbConfigPath)
    $v = if ($c['stick_id']) { Get-KbUsbStickVolume } else { Select-KbUsbStick }
    if (-not (Test-KbUsbStickFormat $v)) {
        throw ("$($v.Letter): is $($v.FileSystem) labelled '$($v.Label)', not exFAT labelled KITBACKUP. Nothing was changed, and this never formats. " +
            "If the stick holds nothing you need, format it yourself in an elevated PowerShell, then run the paste again: " +
            "Format-Volume -DriveLetter $($v.Letter) -FileSystem exFAT -NewFileSystemLabel KITBACKUP")
    }
    if ($c['stick_id'] -ne $v.UniqueId) { $c['stick_id'] = $v.UniqueId; Write-KbUsbKv (Get-KbUsbConfigPath) $c; Write-KbLine info "the stick is $($v.Letter): ($($v.UniqueId))" }
    if (-not (Test-Path -LiteralPath (Get-KbUsbStickPath $v.Letter 'restic\config'))) {
        $pw = (Unprotect-KbUsbFile (Get-KbUsbPasswordPath)).Trim()
        Register-KbSecret $pw
        $r = Invoke-KbUsbRestic @('init', '--repository-version', '2') @{ RESTIC_PASSWORD = $pw; RESTIC_REPOSITORY = "$($v.Letter):\restic" }
        if ($r.Exit -ne 0) { throw "restic init on $($v.Letter):\restic failed: $(Hide-KbSecret ([string]$r.Err).Trim())" }
        Write-KbLine info "made the restic repository on $($v.Letter):\restic"
    }
    foreach ($f in $script:KbUsbStickFiles) { [IO.File]::WriteAllText((Get-KbUsbStickPath $v.Letter $f), ((Get-KbDataText "hyperv/stick/$f") -replace "`r`n", "`n")) }
    $tools = Get-KbUsbStickPath $v.Letter 'tools'
    if (-not (Test-Path -LiteralPath $tools)) { New-Item -ItemType Directory -Force -Path $tools | Out-Null }
    $sums = @()
    foreach ($t in (Get-KbUsbStickTools)) {
        $name = [IO.Path]::GetFileName(([Uri]$t.Url).AbsolutePath)
        $null = Save-KbDownload -Pin $t -Name $name -Directory $tools
        $sums += "$($t.Sha256)  $name"
    }
    [IO.File]::WriteAllText("$tools\SHA256SUMS", (($sums -join "`n") + "`n"))
    Write-KbLine info "the stick holds RESTORE.md, restore.ps1, restore.sh and restic and rclone for Windows, Linux and macOS"
}

# ---- Step: the VM's address and host key for the tunnel.
function Get-KbUsbKnownHostsText {
    $addr = [string]$script:KbHvConfig.Address
    $line = @(Get-KbKnownHostLines | Where-Object { ($_ -split '\s+')[0] -eq $addr })
    if (-not $line.Count) { throw "the VM's host key isn't in the bootstrap's known_hosts ($addr)" }
    $p = @($line[0] -split '\s+')
    return "kit-vm $($p[1]) $($p[2])`n"
}
function Test-KbUsbVm {
    $g = Get-KbUsbGate; if ($g) { return $g }
    $c = Read-KbUsbKv (Get-KbUsbConfigPath)
    $kh = Join-Path (Get-KbUsbRoot) 'known_hosts'
    if ($c['vm_address'] -ne [string]$script:KbHvConfig.Address -or -not (Test-Path -LiteralPath $kh)) { return 'todo' }
    if ([IO.File]::ReadAllText($kh) -ne (Get-KbUsbKnownHostsText)) { return 'todo' }
    return 'done'
}
function Set-KbUsbVm {
    [IO.File]::WriteAllText((Join-Path (Get-KbUsbRoot) 'known_hosts'), (Get-KbUsbKnownHostsText))
    $c = Read-KbUsbKv (Get-KbUsbConfigPath); $c['vm_address'] = [string]$script:KbHvConfig.Address; Write-KbUsbKv (Get-KbUsbConfigPath) $c
    Write-KbLine info "the nightly job's tunnel goes to kit-backup@$($script:KbHvConfig.Address), its host key pinned"
}

# ---- Step: Garage's three host keys, from the cluster.
function Get-KbUsbGarageKeysText {
    $ns = Invoke-KbUsbKubectl -ArgumentList @('get', 'namespace', 'garage', '-o', 'name', '--request-timeout=20s')
    if ($ns.Exit -ne 0) {
        if ([string]$ns.Err -match 'NotFound|not found') { return @{ State = 'skipped'; Reason = 'Flux hasn''t made the garage namespace yet; the next paste copies the keys' } }
        return (New-KbUnknown "kubectl get namespace garage: $(Hide-KbSecret ([string]$ns.Err).Trim())")
    }
    $r = Invoke-KbUsbKubectl -ArgumentList @('get', 'secret', 'garage-keys', '-n', 'garage', '-o', 'json', '--request-timeout=20s')
    if ($r.Exit -ne 0) {
        if ([string]$r.Err -match 'NotFound|not found') { return @{ State = 'skipped'; Reason = 'Secret garage/garage-keys isn''t there yet; the next paste copies the keys' } }
        return (New-KbUnknown "kubectl get secret garage-keys: $(Hide-KbSecret ([string]$r.Err).Trim())")
    }
    $data = (ConvertFrom-Json $r.Out).data
    $lines = @()
    foreach ($k in $script:KbUsbKeyNames) {
        foreach ($part in 'id', 'secret') {
            $p = $data.PSObject.Properties["$k-$part"]
            if (-not $p) { return (New-KbUnknown "Secret garage/garage-keys has no $k-$part") }
            $v = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$p.Value)).Trim()
            Register-KbSecret $v
            $lines += "$k-$part=$v"
        }
    }
    return (($lines -join "`n") + "`n")
}
function Test-KbUsbGarageKeys {
    $g = Get-KbUsbGate; if ($g) { return $g }
    $want = Get-KbUsbGarageKeysText
    if ($want -isnot [string]) { return $want }
    $f = Join-Path (Get-KbUsbRoot) 'garage-keys'
    if (-not (Test-Path -LiteralPath $f)) { return 'todo' }
    $have = try { Unprotect-KbUsbFile $f } catch { '' }
    if ($have -ne $want) { return 'todo' }
    return 'done'
}
function Set-KbUsbGarageKeys {
    $want = Get-KbUsbGarageKeysText
    if ($want -isnot [string]) { throw "the Garage keys can't be read: $($want.Reason)" }
    Protect-KbUsbFile (Join-Path (Get-KbUsbRoot) 'garage-keys') $want
    Set-KbUsbFileAcl (Join-Path (Get-KbUsbRoot) 'garage-keys')
    Write-KbLine info "copied backup-reader, backup-status-writer and drill-writer from Secret garage/garage-keys, protected"
}

# ---- Step: the alert token into the cluster, with host hyperv and the issues' label.
# The label is -AlertLabel, kept as alert_label in the PC's config so a later paste needs it no more (the Proxmox
# host's config holds its own the same way). This file is public, so it names no label itself; none means no label.
function Get-KbUsbLabel {
    $l = [string]$script:KbUsb.Config.AlertLabel
    if (-not $l) { $l = [string](Read-KbUsbKv (Get-KbUsbConfigPath))['alert_label'] }
    $l = $l.Trim()
    if ($l -notmatch '^[A-Za-z0-9 _.-]{0,50}$') { throw "the alert label isn't a plain label: $l" }
    return $l
}
# The issue every night and drill reports on: -ReportIssue, kept as report_issue the same way; 0 stops the reports.
function Get-KbUsbReportIssue {
    $n = [string]$script:KbUsb.Config.ReportIssue
    if (-not $n) { $n = [string](Read-KbUsbKv (Get-KbUsbConfigPath))['report_issue'] }
    return $n.Trim()
}
function Get-KbUsbTokenPath { return (Join-Path (Get-KbUsbRoot) 'github-token') }
function Get-KbUsbToken {
    $s = Get-KbSecret $script:KbUsbTokenTarget
    if ($null -eq $s) { return $null }
    $t = (ConvertFrom-KbSecureString $s).Trim()
    if (-not $t) { return $null }
    Register-KbSecret $t
    return $t
}
function Test-KbUsbToken {
    $g = Get-KbUsbGate; if ($g) { return $g }
    $ns = Invoke-KbUsbKubectl -ArgumentList @('get', 'namespace', 'garage', '-o', 'name', '--request-timeout=20s')
    if ($ns.Exit -ne 0) {
        if ([string]$ns.Err -match 'NotFound|not found') { return @{ State = 'skipped'; Reason = 'Flux hasn''t made the garage namespace yet; the next paste copies the alert token' } }
        return (New-KbUnknown "kubectl get namespace garage: $(Hide-KbSecret ([string]$ns.Err).Trim())")
    }
    $t = Get-KbUsbToken
    if (-not $t) {
        if (-not (Test-KbKeyInput)) { return @{ State = 'skipped'; Reason = "no alert token in Credential Manager ($script:KbUsbTokenTarget) yet; run the paste at the keyboard to paste it" } }
        return 'todo'
    }
    if (-not (Test-Path -LiteralPath (Get-KbUsbTokenPath))) { return 'todo' }
    $kept = try { Unprotect-KbUsbFile (Get-KbUsbTokenPath) } catch { '' }
    if ($kept -ne $t -or [string](Read-KbUsbKv (Get-KbUsbConfigPath))['report_issue'] -ne (Get-KbUsbReportIssue)) { return 'todo' }
    $r = Invoke-KbUsbKubectl -ArgumentList @('get', 'secret', 'backup-alerts', '-n', 'garage', '-o', 'jsonpath={.data.token} {.data.label} {.data.host}', '--request-timeout=20s')
    if ($r.Exit -ne 0) {
        if ([string]$r.Err -match 'NotFound|not found') { return 'todo' }
        return (New-KbUnknown "kubectl get secret backup-alerts: $(Hide-KbSecret ([string]$r.Err).Trim())")
    }
    $parts = @(([string]$r.Out).Trim() -split ' ') + @('', '', '')
    $have = @(foreach ($p in $parts[0..2]) { try { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($p)) } catch { '' } })
    $label = Get-KbUsbLabel
    if ($have[0] -eq $t -and $have[1] -eq $label -and $have[2] -eq 'hyperv' -and [string](Read-KbUsbKv (Get-KbUsbConfigPath))['alert_label'] -eq $label) { return 'done' }
    return 'todo'
}
function Set-KbUsbToken {
    $t = Get-KbUsbToken
    if (-not $t) {
        $s = Read-KbSecureHost 'The stick alerts'' GitHub token (Issues read and write on JeffBasso/pcb-design-kit; kept encrypted in Credential Manager)'
        $t = (ConvertFrom-KbSecureString $s).Trim()
        if (-not $t) { throw 'no token pasted; the next paste asks again' }
        Register-KbSecret $t
        Set-KbSecret -Target $script:KbUsbTokenTarget -Value $s
    }
    if ($t -match '["\\\r\n]') { throw 'the alert token holds a quote, a backslash or a newline' }
    $label = Get-KbUsbLabel
    $yaml = @(
        'apiVersion: v1'
        'kind: Secret'
        'metadata:'
        '  name: backup-alerts'
        '  namespace: garage'
        '  labels:'
        '    app.kubernetes.io/managed-by: kit-bootstrap'
        'type: Opaque'
        'stringData:'
        "  token: `"$t`""
        "  label: `"$label`""
        '  host: "hyperv"'
    ) -join "`n"
    $r = Invoke-KbUsbKubectl -ArgumentList @('apply', '-f', '-') -InputText ($yaml + "`n")
    if ($r.Exit -ne 0) { throw "kubectl apply of Secret garage/backup-alerts failed: $(Hide-KbSecret ([string]$r.Err).Trim())" }
    $c = Read-KbUsbKv (Get-KbUsbConfigPath)
    $issue = Get-KbUsbReportIssue
    if ([string]$c['alert_label'] -ne $label -or [string]$c['report_issue'] -ne $issue) { $c['alert_label'] = $label; $c['report_issue'] = $issue; Write-KbUsbKv (Get-KbUsbConfigPath) $c }
    Protect-KbUsbFile (Get-KbUsbTokenPath) $t
    Set-KbUsbFileAcl (Get-KbUsbTokenPath)
    $what = if ($label) { "label $label" } else { 'no label: run the paste once with -AlertLabel <label> to give the issues one' }
    Write-KbLine info "copied the alert token into Secret garage/backup-alerts (host hyperv, $what)"
    if ($issue -match '^0*$') { Write-KbLine info 'the nights and drills report on no issue: run the paste once with -ReportIssue <number> to have them post there' }
    else { Write-KbLine info "every night and drill reports on issue $issue (the token is kept protected for the job; -ReportIssue 0 stops it)" }
}

# ---- Step: the job script and the two tasks.
function Get-KbUsbJobText { return ((Get-KbDataText 'hyperv/kit-usb-backup.ps1') -replace "`r?`n", "`r`n") }
function Get-KbUsbTaskDescription {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $h = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes((Get-KbUsbJobText))) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
    return "pcb-kit USB stick backup: C:\ProgramData\kit-backup\kit-usb-backup.ps1 sha256=$h settings=v1"
}
function Test-KbUsbTasks {
    $g = Get-KbUsbGate; if ($g) { return $g }
    $f = Join-Path (Get-KbUsbRoot) 'kit-usb-backup.ps1'
    if (-not (Test-Path -LiteralPath $f) -or [IO.File]::ReadAllText($f) -ne (Get-KbUsbJobText)) { return 'todo' }
    $want = Get-KbUsbTaskDescription
    foreach ($t in $script:KbUsbTasks) {
        $have = Get-KbUsbTask $t.Name
        if (-not $have -or [string]$have.Description -ne $want) { return 'todo' }
    }
    return 'done'
}
function Set-KbUsbTasks {
    [IO.File]::WriteAllText((Join-Path (Get-KbUsbRoot) 'kit-usb-backup.ps1'), (Get-KbUsbJobText), (New-Object Text.UTF8Encoding $true))
    $d = Get-KbUsbTaskDescription
    foreach ($t in $script:KbUsbTasks) {
        Register-KbUsbTask $t $d
        Write-KbLine info "task \pcb-kit\$($t.Name): $($t.Trigger), as SYSTEM, wakes the PC, runs late after a missed start"
    }
}

# ---- Step: the nightly's tunnel, opened by the installed job as SYSTEM, the way the task opens it.
# Checked on every paste; nothing to change here when it fails, so the step fails with ssh's own reason.
function Test-KbUsbTunnel {
    $g = Get-KbUsbGate; if ($g) { return $g }
    $job = Join-Path (Get-KbUsbRoot) 'kit-usb-backup.ps1'
    if (-not (Test-Path -LiteralPath $job)) { return (New-KbUnknown 'the nightly job isn''t installed yet (the USB backup tasks step installs it)') }
    $r = Invoke-KbUsbAsSystem (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $job, '-Mode', 'tunnel')
    if ($r.Exit -eq 0) { return 'done' }
    $why = (@(([string]$r.Out) -split "`r?`n" | Where-Object { $_.Trim() }) -join ' ').Trim()
    return (New-KbUnknown "the nightly's tunnel fails when SYSTEM opens it, as the task does (exit $($r.Exit)): $why")
}

function Get-KbUsbBackupHvSteps([hashtable]$Config) {
    Set-KbUsbConfig $Config
    Set-KbBackupConfig $Config 'hyperv'
    if ($Config.Throwaway) { return @() }
    return @(
        (New-KbStep -Name 'USB backup answer' -Phase cluster -Check { Test-KbUsbAnswer } -Do { Set-KbUsbAnswer })
        (New-KbStep -Name 'USB backup tools' -Phase cluster -Check { Test-KbUsbTools } -Do { Set-KbUsbTools })
        (New-KbStep -Name 'USB backup folder' -Phase cluster -Check { Test-KbUsbFolder } -Do { Set-KbUsbFolder })
        (New-KbStep -Name 'USB backup password' -Phase cluster -Check { Test-KbUsbPassword } -Do { Set-KbUsbPassword })
        (New-KbStep -Name 'USB stick' -Phase cluster -Check { Test-KbUsbStick } -Do { Set-KbUsbStick })
        (New-KbStep -Name 'Backup tunnel user' -Phase cluster -Check { $g = Get-KbUsbGate; if ($g) { $g } else { Test-KbBackupTunnelUser } } -Do { Set-KbBackupTunnelUser })
        (New-KbStep -Name 'Backup VM on the PC' -Phase cluster -Check { Test-KbUsbVm } -Do { Set-KbUsbVm })
        (New-KbStep -Name 'Backup Garage keys' -Phase cluster -Check { Test-KbUsbGarageKeys } -Do { Set-KbUsbGarageKeys })
        (New-KbStep -Name 'Backup alert token' -Phase cluster -Check { Test-KbUsbToken } -Do { Set-KbUsbToken })
        (New-KbStep -Name 'USB backup tasks' -Phase cluster -Check { Test-KbUsbTasks } -Do { Set-KbUsbTasks })
        (New-KbStep -Name 'USB backup tunnel' -Phase cluster -Check { Test-KbUsbTunnel } -Do { throw (Test-KbUsbTunnel).Reason })
    )
}

# ---- src/42-Collector.ps1 ----
# The collector (docs/features/collector.md): what both hosts share. After Flux, kept VMs only, on every
# paste. One step per machine: this PC (43-CollectorWindows.ps1) and, for -Target proxmox, the Proxmox host
# (44-CollectorProxmox.ps1). Both run the same program and the same config files, the component's src folder in this build.
#
# What a collector sends and where:
#   host stream      the host's own activity, always to the cluster on that host
#   desktop stream   what programs on this PC send to the intake on 127.0.0.1, to the cluster Get-KbOtDestination picks
# A cluster takes part when its /otlp route is open to a range and it has the Secret observability/otlp-senders (keys host and desktop: one token per sender)
# and the authority's certificate, ca.crt in kube-system/observability-ca. A cluster without them is left alone.
#
# state\collector.json holds the clusters this PC installed and the desktop stream's choice: { Clusters; Desktop; For;
# Ports }. Desktop can be changed by hand to the other cluster's name; it stays until the set of clusters changes.

$script:KbOtName = 'kit-otelcol'

function Reset-KbOt { $script:KbOt = @{ Views = @{}; Replayed = $false; Did = @{}; Said = @{} } }
if ($null -eq $script:KbOt) { Reset-KbOt }

# ---- The program's pins and the config files, from this build.
function Get-KbOtPins { return (ConvertFrom-KbJson (Get-KbDataText 'collector/pins.json')) }

# The files the collector starts with, in order. The same rule as file_list() in kit/collector/generate.py.
function Get-KbOtConfigNames([string]$HostKind, [bool]$Desktop, [string[]]$Names) {
    $out = @('base.yaml')
    if ($HostKind) { $out += @('host.yaml', "host-$HostKind.yaml") }
    if ($Desktop) {
        $s = [string[]]@($Names | Where-Object { $_ -like 'sender-*' })
        [Array]::Sort($s, [StringComparer]::Ordinal)
        $out += @('desktop.yaml') + $s
    }
    $out += if ($HostKind -and $Desktop) { 'with-both.yaml' } elseif ($HostKind) { 'with-host.yaml' } else { 'with-desktop.yaml' }
    return $out
}

# Every config file of this build: @{ Files = @{ name = text }; Hash }. The hash names the folder they are put in.
function Get-KbOtConfigFiles {
    $files = @{}
    $sum = New-Object Text.StringBuilder
    foreach ($l in ((Get-KbDataText 'collector/SHA256SUMS') -split "`r?`n")) {
        if ($l -notmatch '^([0-9a-f]{64})  config/([A-Za-z0-9._-]+\.yaml)$') { continue }
        $want = $Matches[1]; $name = $Matches[2]
        $t = ((Get-KbDataText "collector/config/$name") -replace "`r`n", "`n").TrimEnd("`n") + "`n"
        if ((Get-KbOtTextHash $t) -ne $want) { throw "the collector's $name in this build doesn't match its SHA256SUMS" }
        $files[$name] = $t
        $null = $sum.Append($l + "`n")
    }
    if (-not $files.Count) { throw "this build has no config files for the collector" }
    return @{ Files = $files; Hash = (Get-KbOtTextHash $sum.ToString()).Substring(0, 12) }
}

function Get-KbOtTextHash([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return (-join ($sha.ComputeHash((New-Object Text.UTF8Encoding $false).GetBytes($Text)) | ForEach-Object { $_.ToString('x2') })) } finally { $sha.Dispose() }
}

# ---- The PC's list of clusters and the desktop stream's choice.
function Get-KbOtStatePath { return (Join-Path (Get-KbPaths).State 'collector.json') }
function Get-KbOtState {
    $p = Get-KbOtStatePath
    $s = @{}
    if (Test-Path -LiteralPath $p) {
        try { $s = ConvertTo-KbHashtable ([IO.File]::ReadAllText($p) | ConvertFrom-Json) } catch { throw "$p is unreadable ($($_.Exception.Message)); it is left as it is" }
        if ($s -isnot [hashtable]) { throw "$p isn't a list of settings; it is left as it is" }
    }
    if ($s.Clusters -isnot [hashtable]) { $s.Clusters = @{} }
    foreach ($k in 'Desktop', 'For') { $s[$k] = [string]$s[$k] }
    $ports = @{ Grpc = 4317; Http = 4318; Metrics = 8888 }
    if ($s.Ports -is [hashtable]) { foreach ($k in @($ports.Keys)) { if ([int]$s.Ports[$k] -gt 0) { $ports[$k] = [int]$s.Ports[$k] } } }
    $s.Ports = $ports
    return $s
}
function Save-KbOtState([hashtable]$State) {
    $p = Get-KbOtStatePath
    $dir = Split-Path -Parent $p
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Write-KbTextFile $p (ConvertTo-KbJson $State)
}

# ---- What a cluster says. One kubectl call per object and run.
function Invoke-KbOtKubectl([string]$Kubeconfig, [string[]]$ArgumentList) {
    $exe = Get-KbKubectlPath
    if (-not (Test-KbAdmin)) { return (Invoke-KbProcess -FilePath $exe -ArgumentList (@('--kubeconfig', $Kubeconfig) + $ArgumentList) -TimeoutSec 60) }
    # kubectl and the kubeconfig are in the person's own folders, and a kubeconfig can name a program to run. An
    # administrator's run uses copies no one else can change: the pinned kubectl, and the address and keys alone.
    $d = New-KbOtPrivateDir
    try {
        $mine = Join-Path $d 'kubectl.exe'
        Copy-Item -LiteralPath $exe -Destination $mine
        if (-not (Test-KbPinnedFile -Path $mine -Pin (Get-KbPins).kubectl)) { throw "$exe isn't the pinned kubectl; rerun the whole paste" }
        $cfg = Join-Path $d 'config'
        [IO.File]::WriteAllText($cfg, (Get-KbOtPlainKubeconfig ([IO.File]::ReadAllText($Kubeconfig))), (New-Object Text.UTF8Encoding $false))
        return (Invoke-KbProcess -FilePath $mine -ArgumentList (@('--kubeconfig', $cfg, '--cache-dir', (Join-Path $d 'cache')) + $ArgumentList) -TimeoutSec 60)
    } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
}
# A kubeconfig with the address, the authority and the keys of the one K3s made, and nothing else of it.
function Get-KbOtPlainKubeconfig([string]$Text) {
    $l = @('apiVersion: v1', 'kind: Config', 'current-context: default', 'contexts:', '- name: default', '  context: {cluster: default, user: default}', 'clusters:', '- name: default', '  cluster:')
    foreach ($k in 'server', 'certificate-authority-data', 'client-certificate-data', 'client-key-data') {
        $m = [regex]::Match($Text, "(?m)^\s*${k}:\s*`"?([A-Za-z0-9+/=:._\[\]-]+)`"?\s*$")
        if (-not $m.Success) { throw "its kubeconfig has no plain $k" }
        if ($k -eq 'client-certificate-data') { $l += 'users:', '- name: default', '  user:' }
        $l += "    ${k}: `"$($m.Groups[1].Value)`""
    }
    return (($l -join "`n") + "`n")
}
function Get-KbOtSecret([string]$Kubeconfig, [string]$Namespace, [string]$Name) {
    $r = Invoke-KbOtKubectl $Kubeconfig @('get', 'secret', $Name, '-n', $Namespace, '-o', 'json', '--request-timeout=20s')
    if ($r.Exit -ne 0) {
        if ([string]$r.Err -match 'NotFound|not found') { return $null }
        throw "kubectl get secret $Name -n ${Namespace}: $(Hide-KbSecret ([string]$r.Err).Trim())"
    }
    $out = @{}
    $data = Get-KbField (ConvertFrom-KbJson ([string]$r.Out)) @('data')
    if ($data) { foreach ($k in @($data.Keys)) { $out[[string]$k] = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string]$data[$k])) } }
    return $out
}

# Why nothing outside gets into the cluster, or '' when a range of senders does. A cluster with no private repo has the
# tokens and the route, for no address but its own (OTLP_SENDERS_RANGE).
function Get-KbOtClosed([string]$Kubeconfig) {
    $r = Invoke-KbOtKubectl $Kubeconfig @('get', 'middleware.traefik.io', 'otlp-range', '-n', 'observability', '-o', 'json', '--request-timeout=20s')
    if ($r.Exit -ne 0) {
        if ([string]$r.Err -match "NotFound|not found|doesn't have a resource type") { return "it has no route for data from outside yet (the Flux Kustomization observability-otlp)" }
        throw "kubectl get middleware otlp-range -n observability: $(Hide-KbSecret ([string]$r.Err).Trim())"
    }
    $ranges = @(Get-KbField (ConvertFrom-KbJson ([string]$r.Out)) @('spec', 'ipAllowList', 'sourceRange')) | Where-Object { $_ -and [string]$_ -notmatch '^(127\.|::1(/|$))' }
    if (@($ranges).Count) { return '' }
    return "it lets no address outside it send telemetry (OTLP_SENDERS_RANGE isn't set)"
}

# @{ State = on|none|off; Reason; Endpoint; Ca; Tokens = @{ host; desktop } }. off: it didn't answer, so nothing that
# is set up for it is changed.
function Get-KbOtView([string]$Name, [string]$Kubeconfig) {
    if ($script:KbOt.Views.ContainsKey($Name)) { return $script:KbOt.Views[$Name] }
    $v = @{ State = 'off'; Reason = ''; Endpoint = ''; Ca = ''; Tokens = @{} }
    try {
        if (-not (Test-Path -LiteralPath $Kubeconfig)) { throw "its kubeconfig $Kubeconfig isn't there" }
        $m = [regex]::Match([IO.File]::ReadAllText($Kubeconfig), '(?m)^\s*server:\s*"?https://(\[[0-9A-Fa-f:]+\]|[A-Za-z0-9.-]+)(:\d+)?/?"?\s*$')
        if (-not $m.Success) { throw "its kubeconfig $Kubeconfig names no server" }
        $v.Endpoint = "https://$($m.Groups[1].Value)/otlp"
        $s = Get-KbOtSecret $Kubeconfig 'observability' 'otlp-senders'
        $ca = if ($s) { Get-KbOtSecret $Kubeconfig 'kube-system' 'observability-ca' } else { $null }
        if (-not $s) { $v.State = 'none'; $v.Reason = "it has no telemetry stack that takes data from outside yet (no Secret observability/otlp-senders)" }
        elseif (-not $ca -or [string]$ca['ca.crt'] -notmatch '(?s)^\s*-----BEGIN CERTIFICATE-----.+-----END CERTIFICATE-----\s*$') { $v.State = 'none'; $v.Reason = "its telemetry authority isn't ready yet (no ca.crt in Secret kube-system/observability-ca)" }
        elseif ($closed = Get-KbOtClosed $Kubeconfig) { $v.State = 'none'; $v.Reason = $closed }
        else {
            foreach ($k in 'host', 'desktop') {
                $t = ([string]$s[$k]).Trim()
                if (-not $t) { continue }
                Register-KbSecret $t
                if ($t -notmatch '^[\x21-\x7e]{16,512}$') { throw "the token $k in Secret observability/otlp-senders isn't 16 to 512 plain characters" }
                $v.Tokens[$k] = $t
            }
            $v.Ca = ([string]$ca['ca.crt']).Trim() + "`n"
            $v.State = 'on'
        }
    } catch { $v.State = 'off'; $v.Reason = Hide-KbSecret $_.Exception.Message }
    $script:KbOt.Views[$Name] = $v
    return $v
}

# ---- Where the desktop stream goes (spec 7.7). $Clusters: @{ Name; Environment }. Current is the choice made for the
# set of clusters $For. Ask: nobody decided for this set yet, and the rule doesn't either.
function Get-KbOtSetKey([hashtable[]]$Clusters) { return ((@($Clusters | ForEach-Object { "$($_.Name)=$($_.Environment)" }) | Sort-Object) -join ',') }
function Get-KbOtDestination([hashtable[]]$Clusters = @(), [string]$Current = '', [string]$For = '') {
    $c = @($Clusters | Where-Object { $_ })
    if (-not $c.Count) { return @{ Target = ''; Ask = $false } }
    $names = @($c | ForEach-Object { [string]$_.Name })
    if ($Current -in $names -and $For -eq (Get-KbOtSetKey $c)) { return @{ Target = $Current; Ask = $false } }
    if ($c.Count -eq 1) { return @{ Target = $names[0]; Ask = $false } }
    $prod = @($c | Where-Object { $_.Environment -eq 'prod' })
    if ($prod.Count -eq 1) { return @{ Target = [string]$prod[0].Name; Ask = $false } }
    $keep = if ($Current -in $names) { $Current } else { $names[0] }
    return @{ Target = $keep; Ask = $true }
}

# The kit is on this PC: its installer writes this file. Without it nothing here sends, so there is no desktop stream.
function Test-KbOtKit { return (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'build-kit\config.toml')) }

# The machine's role, which every agent record carries in place of the PC's name: machine_role at the top level of the
# kit's config.toml, desk without it. What it refuses is never shown: it can be the PC's name.
function Get-KbOtRole {
    $p = Join-Path $env:LOCALAPPDATA 'build-kit\config.toml'
    if (-not (Test-Path -LiteralPath $p)) { return 'desk' }
    foreach ($l in ([IO.File]::ReadAllText($p) -split "`r?`n")) {
        if ($l -match '^\s*\[') { break }   # the first table: the top level ends here
        if ($l -cnotmatch '^\s*(?:machine_role|"machine_role"|''machine_role'')\s*=(.*)$') { continue }
        $role = if ($Matches[1] -cmatch '^\s*(["''])([a-z0-9-]{1,32})\1\s*(?:#.*)?$') { $Matches[2] } else { '' }
        if (-not $role -or $role -eq $env:COMPUTERNAME) { throw "machine_role in $p has to be 1 to 32 lower-case letters, digits and hyphens, in quotes, and not this PC's name; correct it and run this again" }
        return $role
    }
    return 'desk'
}

# The clusters that take the desktop stream. One that is off counts: it's only not answering now.
function Get-KbOtDesktopClusters([hashtable]$State) {
    $out = @()
    if (-not (Test-KbOtKit)) { return , $out }
    foreach ($n in @($State.Clusters.Keys | Sort-Object)) {
        $v = Get-KbOtView $n ([string]$State.Clusters[$n].Kubeconfig)
        if (($v.State -eq 'none' -and $State.Desktop -ne $n) -or ($v.State -eq 'on' -and -not $v.Tokens.desktop)) { continue }
        $out += @{ Name = $n; Environment = [string]$State.Clusters[$n].Environment }
    }
    return , $out
}

# The state file as it should be for this paste's cluster (only looks; the question is asked in Set-KbOtState).
# -Forget: the cluster is being removed.
function Get-KbOtNextState([string]$Cluster, [string]$Environment, [string]$Kubeconfig, [switch]$Forget) {
    $s = Get-KbOtState
    $known = @{}
    foreach ($n in $s.Clusters.Keys) { $known[$n] = $s.Clusters[$n] }
    if ($Cluster) {
        if ($Forget) { $known.Remove($Cluster) }
        # Only -Remove forgets a cluster: one whose stack isn't there now may be a rebuilt one.
        elseif ($known.ContainsKey($Cluster) -or (Get-KbOtView $Cluster $Kubeconfig).State -ne 'none') { $known[$Cluster] = @{ Environment = $Environment; Kubeconfig = $Kubeconfig } }
    }
    $next = @{ Clusters = $known; Desktop = $s.Desktop; For = $s.For; Ports = $s.Ports }
    $list = Get-KbOtDesktopClusters $next
    $d = Get-KbOtDestination -Clusters $list -Current $s.Desktop -For $s.For
    $next.Ask = $d.Ask
    $next.Choices = @($list | ForEach-Object { $_.Name })
    $next.Desktop = $d.Target
    if (-not $d.Ask) { $next.For = Get-KbOtSetKey $list }
    $next.Key = Get-KbOtSetKey $list
    return $next
}
function Test-KbOtSameState([hashtable]$Next) {
    $s = Get-KbOtState
    if ($Next.Ask -and (Test-KbKeyInput)) { return $false }
    if ($s.Desktop -ne $Next.Desktop -or $s.For -ne $Next.For -or $s.Clusters.Count -ne $Next.Clusters.Count) { return $false }
    foreach ($n in $Next.Clusters.Keys) {
        $a = $s.Clusters[$n]; $b = $Next.Clusters[$n]
        if (-not $a -or [string]$a.Environment -ne [string]$b.Environment -or [string]$a.Kubeconfig -ne [string]$b.Kubeconfig) { return $false }
    }
    return $true
}
function Set-KbOtState([hashtable]$Next) {
    $was = (Get-KbOtState).Desktop
    if ($Next.Ask -and (Test-KbKeyInput)) {
        $other = @($Next.Choices | Where-Object { $_ -ne $Next.Desktop })[0]
        $r = ([string](Read-KbHost "This PC has two clusters. Where should what its programs send go: $($Next.Desktop) or ${other}? (Enter: $($Next.Desktop))")).Trim()
        if ($r) {
            if ($r -notin $Next.Choices) { throw "'$r' isn't one of $($Next.Choices -join ' and '); nothing was changed" }
            $Next.Desktop = @($Next.Choices | Where-Object { $_ -eq $r })[0]
        }
        $Next.For = $Next.Key
    }
    Save-KbOtState @{ Clusters = $Next.Clusters; Desktop = $Next.Desktop; For = $Next.For; Ports = $Next.Ports }
    if ($Next.Desktop -and $was -and $was -ne $Next.Desktop) { Write-KbLine info "what this PC's programs send now goes to the $($Next.Desktop) cluster (it went to $was; what is already there stays there)" }
}

# ---- A stream's settings: @{ Cluster; Endpoint; Mark; Ca; Token }, or @{ Cluster; Keep = $true } when its cluster is off
# and it is already set up, or has no telemetry stack now: what waits here is kept until one is back. The mark tells a changed token or authority apart without showing either.
function Get-KbOtStream([string]$Cluster, [string]$Token, [hashtable]$State, $Have) {
    if (-not $Cluster) { return $null }
    $v = Get-KbOtView $Cluster ([string]$State.Clusters[$Cluster].Kubeconfig)
    if ($v.State -eq 'none' -and $Have -and $Have.Cluster -eq $Cluster) { return @{ Cluster = $Cluster; Endpoint = [string]$Have.Endpoint; Mark = [string]$Have.Mark; Keep = $true } }
    if ($v.State -eq 'off') {
        if ($Have -and $Have.Cluster -eq $Cluster) { return @{ Cluster = $Cluster; Endpoint = [string]$Have.Endpoint; Mark = [string]$Have.Mark; Keep = $true } }
        if ($script:KbOt.Said[$Cluster]) { return $null }
        $script:KbOt.Said[$Cluster] = $true
        Write-KbLine warn "the $Cluster cluster didn't answer ($($v.Reason)), so nothing is sent to it yet; rerun the paste when it's up"
        return $null
    }
    if ($v.State -ne 'on' -or -not $v.Tokens[$Token]) { return $null }
    return @{ Cluster = $Cluster; Endpoint = "$($v.Endpoint)/$Token"; Ca = $v.Ca; Token = $v.Tokens[$Token]; Mark = (Get-KbOtTextHash "$($v.Tokens[$Token])`n$($v.Ca)").Substring(0, 8) }
}

# Two installs' streams, as text that is equal when they are.
function Get-KbOtStreamsKey($Streams) {
    return (@(foreach ($k in 'host', 'desktop') { if ($Streams -and $Streams[$k]) { "$k>$($Streams[$k].Cluster)>$($Streams[$k].Endpoint)>$($Streams[$k].Mark)" } }) -join ' ')
}

# $true when version $A is newer than $B.
function Test-KbOtNewer([string]$A, [string]$B) {
    try { return ([version]$A -gt [version]$B) } catch { return $false }
}

# ---- The steps of a target. A throwaway has none: it never gets a host stream or the desktop stream.
function Get-KbCollectorSteps([hashtable]$Config, [string]$Target, [string]$Kubeconfig) {
    if ($Config.Throwaway) { return @() }
    Reset-KbOt
    $script:KbOt.Config = $Config
    $script:KbOt.Target = $Target
    $script:KbOt.Kubeconfig = $Kubeconfig
    $steps = @(New-KbStep -Name 'Collector on this PC' -Phase cluster -Extra -Check { Test-KbOtPc } -Do { Set-KbOtPc })
    if ($Target -eq 'proxmox') { $steps += New-KbStep -Name "Collector on $($Config.ProxmoxHost)" -Phase cluster -Extra -Check { Test-KbOtPx } -Do { Set-KbOtPx } }
    return $steps
}

# ---- src/43-CollectorWindows.ps1 ----
# The collector on this PC: the Windows service kit-otelcol, run by WinSW under its own virtual account.
#   %ProgramFiles%\kit\otelcol           the program, one folder per version; the config files, one folder per content;
#                                        WinSW as kit-otelcol.exe with its kit-otelcol.xml; installed.json (what is set
#                                        up). No secrets. Administrators write, anyone reads
#   %ProgramData%\kit\otelcol            SYSTEM and Administrators only, and the service:
#     keys                               reads: each stream's token and authority, and intake.key (the person's account too)
#     data                               changes: positions, queues, and what a cluster refused
#     logs                               changes: what the program and WinSW log
# An update is put back when it doesn't come up. The work needs an administrator: a run without those rights starts this
# script again with -CollectorPc, through one Windows prompt. No token is ever on a command line, in a config or logged.

# ---- Seams the tests stand in for.
function Get-KbOtPaths {
    $bin = Join-Path $env:ProgramFiles 'kit\otelcol'
    $root = Join-Path $env:ProgramData 'kit\otelcol'
    return @{ Bin = $bin; Config = (Join-Path $bin 'config'); Installed = (Join-Path $bin 'installed.json'); Root = $root
        Keys = (Join-Path $root 'keys'); Data = (Join-Path $root 'data'); Logs = (Join-Path $root 'logs')
        Wrapper = (Join-Path $bin "$($script:KbOtName).exe"); Xml = (Join-Path $bin "$($script:KbOtName).xml"); Transcripts = (Join-Path $env:ProgramData 'kit\jea-transcripts') }
}
# A new folder only SYSTEM and Administrators can open, made that way from the start. The caller removes it.
function New-KbOtPrivateDir {
    $d = Join-Path ([Environment]::GetFolderPath('Windows')) ('Temp\kit-' + [guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($d, (New-KbOtAcl 'root'))
    return $d
}
# Windows makes a service's SID from its name, so its account can be given access before the service is there.
function Get-KbOtSid {
    $sha = [Security.Cryptography.SHA1]::Create()
    try { $h = $sha.ComputeHash([Text.Encoding]::Unicode.GetBytes($script:KbOtName.ToUpperInvariant())) } finally { $sha.Dispose() }
    return 'S-1-5-80-' + ((0, 4, 8, 12, 16 | ForEach-Object { [BitConverter]::ToUInt32($h, $_) }) -join '-')
}
# The service's state, or '' when there is no such service.
function Get-KbOtService { $s = Get-Service -Name $script:KbOtName -ErrorAction SilentlyContinue; if ($s) { return [string]$s.Status }; return '' }
# WinSW reads its settings from the .xml next to it at every start, so only the first install touches Windows' services.
function Install-KbOtService {
    $n = $script:KbOtName
    # WinSW may unpack parts of itself in the temporary folder, and the person's own is theirs to write.
    $d = New-KbOtPrivateDir
    $was = @{}
    foreach ($k in 'TEMP', 'TMP', 'DOTNET_BUNDLE_EXTRACT_BASE_DIR') { $was[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $d) }
    try { $r = Invoke-KbProcess -FilePath (Get-KbOtPaths).Wrapper -ArgumentList @('install') -TimeoutSec 60 }
    finally {
        foreach ($k in $was.Keys) { [Environment]::SetEnvironmentVariable($k, $was[$k]) }
        Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($r.Exit -ne 0) { throw "WinSW could not install the service (exit $($r.Exit)): $(([string]$r.Out + [string]$r.Err).Trim())" }
    # A virtual account has no password, which WinSW's own setting asks for.
    $r = Invoke-KbProcess -FilePath (Join-Path $env:SystemRoot 'System32\sc.exe') -ArgumentList @('config', $n, 'obj=', "NT SERVICE\$n") -TimeoutSec 60
    if ($r.Exit -ne 0) {
        Remove-KbOtService   # never left behind as LocalSystem
        throw "the service could not get its own account (sc.exe exit $($r.Exit)): $(([string]$r.Out).Trim())"
    }
}
function Start-KbOtService { Start-Service -Name $script:KbOtName -ErrorAction Stop }
function Stop-KbOtService {
    $s = Get-Service -Name $script:KbOtName -ErrorAction SilentlyContinue
    if (-not $s -or [string]$s.Status -eq 'Stopped') { return }
    Stop-Service -Name $script:KbOtName -Force -ErrorAction Stop
    $s.WaitForStatus('Stopped', [TimeSpan]::FromSeconds(60))
}
function Remove-KbOtService {
    Stop-KbOtService
    if (-not (Get-Service -Name $script:KbOtName -ErrorAction SilentlyContinue)) { return }
    $r = Invoke-KbProcess -FilePath (Join-Path $env:SystemRoot 'System32\sc.exe') -ArgumentList @('delete', $script:KbOtName) -TimeoutSec 60
    if ($r.Exit -ne 0) { throw "the service could not be removed (sc.exe exit $($r.Exit)): $(([string]$r.Out).Trim())" }
}
function Expand-KbOtProgram([string]$Archive, [string]$Destination) {
    $r = Invoke-KbProcess -FilePath (Join-Path $env:SystemRoot 'System32\tar.exe') -ArgumentList @('-xzf', $Archive, '-C', $Destination, 'otelcol-contrib.exe') -TimeoutSec 600
    if ($r.Exit -ne 0) { throw "unpacking the collector failed (exit $($r.Exit)): $(([string]$r.Err).Trim())" }
}
# The collector's own numbers as text, or '' when it doesn't answer.
function Get-KbOtMetrics([int]$Port) {
    try { return [string](Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 -Uri "http://127.0.0.1:$Port/metrics").Content } catch { return '' }
}
# The last error the program logged since $Since, for the message when it doesn't come up.
function Get-KbOtLastError([DateTime]$Since) {
    $f = Join-Path (Get-KbOtPaths).Logs "$($script:KbOtName).err.log"
    if (-not (Test-Path -LiteralPath $f) -or (Get-Item -LiteralPath $f).LastWriteTimeUtc -lt $Since) { return '' }
    $t = ''   # the last error and the lines after it, which have the reason
    foreach ($l in @(Get-Content -LiteralPath $f -Tail 60)) { if ($l -match "^Error:|`terror`t") { $t = $l } elseif ($t) { $t += " $l" } }
    $t = ($t -replace '\s+', ' ').Trim()
    if (-not $t) { return '' }
    if ($t.Length -gt 400) { $t = $t.Substring(0, 400) }
    return (Hide-KbSecret $t)
}
# The same straight to a cluster, with a stream's own token and authority: the installed ones, or $New (@{ Token; Ca }) before
# they are installed. Returns the HTTP status it answered.
function Send-KbOtDirect([string]$Stream, [string]$Endpoint, [string]$Json, [hashtable]$New) {
    $keys = (Get-KbOtPaths).Keys
    $d = New-KbOtPrivateDir
    try {
        $ca = Join-Path $keys "$Stream-ca.crt"
        if ($New) { $ca = Join-Path $d 'ca.crt'; [IO.File]::WriteAllText($ca, $New.Ca) }
        $token = if ($New) { [string]$New.Token } else { [IO.File]::ReadAllText((Join-Path $keys "$Stream.token")) }
        [IO.File]::WriteAllText((Join-Path $d 'header'), "Authorization: Bearer $($token.Trim())`n")
        [IO.File]::WriteAllText((Join-Path $d 'record'), $Json)
        # -q: no settings file of the person's. A private authority has no list of withdrawn certificates to ask for.
        $r = Invoke-KbProcess -FilePath ([Environment]::SystemDirectory + '\curl.exe') -TimeoutSec 40 -ArgumentList @('-q', '-s', '-S', '-o', 'NUL', '-w', '%{http_code}', '--noproxy', '*', '--max-time', '20', '--ssl-no-revoke'
            '--cacert', $ca, '-H', "@$(Join-Path $d 'header')", '-H', 'Content-Type: application/json', '--data-binary', "@$(Join-Path $d 'record')", "$Endpoint/v1/logs")
        return (([string]$r.Out).Trim() + $(if (([string]$r.Err).Trim()) { " ($(([string]$r.Err).Trim()))" }))
    } finally { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
}
function Send-KbOtRecord([int]$Port, [string]$Key, [string]$Json) {
    $null = Invoke-WebRequest -UseBasicParsing -TimeoutSec 20 -Method Post -Uri "http://127.0.0.1:$Port/v1/logs" -ContentType 'application/json' -Headers @{ Authorization = "Bearer $Key" } -Body $Json
}

# ---- Access. $Kind: root (SYSTEM and Administrators), keys (+ the service reads), data and logs (+ the service changes), intake
# (a file: + the service and the person's account read).
function New-KbOtAcl([string]$Kind, [string]$UserSid) {
    $file = $Kind -eq 'intake'
    $acl = if ($file) { New-Object Security.AccessControl.FileSecurity } else { New-Object Security.AccessControl.DirectorySecurity }
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'))
    $who = @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'))
    switch ($Kind) {
        'keys' { $who += , @((Get-KbOtSid), 'ReadAndExecute') }
        { $_ -in 'data', 'logs' } { $who += , @((Get-KbOtSid), 'Modify') }
        'intake' { $who += , @((Get-KbOtSid), 'Read'); if ($UserSid) { $who += , @($UserSid, 'Read') } }
    }
    $inherit = if ($file) { 'None' } else { 'ContainerInherit,ObjectInherit' }
    foreach ($w in $who) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $w[0]), $w[1], $inherit, 'None', 'Allow')))
    }
    return $acl
}
# The person's account may see the names and sizes of what a cluster refused, not read it: so a paste knows there is some.
function Set-KbOtRefusedAccess([string]$Path) {
    $acl = [IO.Directory]::GetAccessControl($Path, [Security.AccessControl.AccessControlSections]::Access)
    $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier (Get-KbHvUserSid)), 'ListDirectory, ReadAttributes', 'None', 'None', 'Allow')))
    [IO.Directory]::SetAccessControl($Path, $acl)
}
function Set-KbOtAcl([string]$Path, [string]$Kind, [string]$UserSid) { Set-Acl -LiteralPath $Path -AclObject (New-KbOtAcl $Kind $UserSid) }
function Get-KbOtOwner([string]$Path) { return (Get-Acl -LiteralPath $Path).GetOwner([Security.Principal.SecurityIdentifier]).Value }

# The transcript folder's one extra entry: the service reads and lists. KitHvBootstrap.psm1 knows it. -Remove takes it out.
function Set-KbOtTranscriptAccess([string]$Path, [switch]$Remove) {
    $sid = New-Object Security.Principal.SecurityIdentifier (Get-KbOtSid)
    $acl = [IO.Directory]::GetAccessControl($Path, [Security.AccessControl.AccessControlSections]::Access)
    $acl.PurgeAccessRules($sid)
    if (-not $Remove) { $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($sid, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))) }
    [IO.Directory]::SetAccessControl($Path, $acl)
}

# ---- What is set up: @{ Version; Config; Streams; Role; Transcripts; Ports; Tested } or $null.
function Get-KbOtInstalled {
    $p = (Get-KbOtPaths).Installed
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { $h = ConvertTo-KbHashtable ([IO.File]::ReadAllText($p) | ConvertFrom-Json) } catch { return $null }
    if ($h -isnot [hashtable] -or -not $h.Version) { return $null }
    if ($h.Streams -isnot [hashtable]) { $h.Streams = @{} }
    return $h
}
function Save-KbOtInstalled([hashtable]$Record) {
    $s = @{}
    foreach ($k in $Record.Streams.Keys) { if ($Record.Streams[$k]) { $s[$k] = @{ Cluster = $Record.Streams[$k].Cluster; Endpoint = $Record.Streams[$k].Endpoint; Mark = $Record.Streams[$k].Mark } } }
    $Record.Streams = $s
    Write-KbTextFile (Get-KbOtPaths).Installed (ConvertTo-KbJson $Record)
}

# What this PC should have: @{ Version; Config; Files; Streams; Role; Ports }. -Update: the streams and the role it has
# now, so no cluster is asked and no file of the person's is read (the update icon). The role is the desktop stream's
# alone, so without one its setting isn't read and a bad one stops nothing.
function Get-KbOtWanted([hashtable]$State, [switch]$Update) {
    $have = Get-KbOtInstalled
    $cfg = Get-KbOtConfigFiles
    $w = @{ Version = [string](Get-KbOtPins)['version']; Config = $cfg.Hash; Files = $cfg.Files; Streams = @{}; Role = 'desk'; Ports = $State.Ports }
    if ($Update) {
        if (-not $have) { throw 'the collector is not set up on this PC; run the paste' }
        $w.Ports = $have.Ports
        if ($have.Role) { $w.Role = [string]$have.Role }
        $w.Update = $true
        foreach ($k in $have.Streams.Keys) { $s = $have.Streams[$k].Clone(); $s.Keep = $true; $w.Streams[$k] = $s }
    } else {
        $old = if ($have) { $have.Streams } else { @{} }
        $h = Get-KbOtStream $(if ($State.Clusters.hyperv) { 'hyperv' } else { '' }) 'host' $State $old['host']
        $d = Get-KbOtStream $State.Desktop 'desktop' $State $old['desktop']
        if ($h) { $w.Streams.host = $h }
        if ($d) { $w.Streams.desktop = $d; $w.Role = Get-KbOtRole }
    }
    # Never back to an older program: an older paste leaves a newer collector, with its own config, as it is.
    if ($have -and (Test-KbOtNewer $have.Version $w.Version)) {
        if ($Update) { throw "the collector on this PC is $($have.Version), newer than this release's $($w.Version); nothing was changed" }
        $w.Version = $have.Version; $w.Config = $have.Config; $w.Files = $null
    }
    return $w
}
# The role is in it only when it isn't desk: the key an older install saved (Tested) has none, and is still right.
function Get-KbOtKey($Record) {
    $p = $Record.Ports
    $role = if ($Record.Role -and $Record.Role -ne 'desk') { " role>$($Record.Role)" } else { '' }
    return "$($Record.Version) $($Record.Config) $($p.Grpc)/$($p.Http)/$($p.Metrics) $(Get-KbOtStreamsKey $Record.Streams)$role"
}

# '' when everything on this PC is as wanted, else the first thing that isn't.
function Get-KbOtPcDiff([hashtable]$Wanted) {
    $have = Get-KbOtInstalled
    $svc = Get-KbOtService
    if (-not $Wanted.Streams.Count) { if ($have -or $svc) { return 'nothing on this PC sends any more' } else { return '' } }
    if (-not $have -or -not $svc) { return 'not set up yet' }
    if ($have.Version -ne $Wanted.Version) { return "version $($have.Version), and $($Wanted.Version) is due" }
    if ((Get-KbOtKey $have) -ne (Get-KbOtKey $Wanted)) { return 'its settings changed' }
    if ($svc -ne 'Running') { return "the service is $svc" }
    if ($Wanted.Streams.host -and -not $have.Transcripts -and (Test-Path -LiteralPath (Get-KbOtPaths).Transcripts)) { return "it can't read the transcript folder yet" }
    if ([string]$have.Tested -ne (Get-KbOtKey $Wanted)) { return 'its test record has not arrived yet' }
    if (-not $script:KbOt.Replayed -and (Test-KbOtRefused $have.Ports.Metrics)) { return 'the cluster refused records, which can be sent again' }
    return ''
}

# How many log records an exporter sent since the collector started.
function Get-KbOtSent([string]$Exporter, [int]$Port) {
    $n = 0
    foreach ($l in ((Get-KbOtMetrics $Port) -split "`n")) {
        if ($l -match '^otelcol_exporter_sent_log_records(_total)?\{' -and $l -match ('exporter="' + [regex]::Escape($Exporter) + '"') -and $l -match '\}\s+([0-9.eE+]+)\s*$') { $n += [double]$Matches[1] }
    }
    return $n
}

# Refused records wait here: counted since the program started, or left in their file from before that.
function Test-KbOtRefused([int]$Port) {
    if ((Get-KbOtSent 'file/refused' $Port) -gt 0) { return $true }
    $d = Join-Path (Get-KbOtPaths).Data 'refused'
    try { return [bool]@((New-Object IO.DirectoryInfo $d).GetFiles('host*.json') | Where-Object { $_.Length -gt 0 }).Count } catch { return $false }
}

# ---- The step.
function Get-KbOtPcNext {
    $c = $script:KbOt.Config
    return (Get-KbOtNextState -Cluster ([string]$script:KbOt.Target) -Environment ([string]$c.Environment) -Kubeconfig ([string]$script:KbOt.Kubeconfig))
}
function Test-KbOtPc {
    if (-not (Test-Path -LiteralPath ([string]$script:KbOt.Kubeconfig))) { return 'todo' }   # -WhatIf before there is a cluster
    $v = Get-KbOtView $script:KbOt.Target $script:KbOt.Kubeconfig
    if ($v.State -eq 'off') { return (New-KbUnknown "couldn't ask the cluster about its telemetry stack: $($v.Reason)") }
    $next = Get-KbOtPcNext
    $same = Test-KbOtSameState $next
    $diff = Get-KbOtPcDiff (Get-KbOtWanted $next)
    if ($same -and -not $diff) {
        if ($v.State -eq 'none' -and -not $script:KbOt.Did.Pc) { return @{ State = 'skipped'; Reason = "$(if ($next.Clusters.ContainsKey([string]$script:KbOt.Target)) { 'left as it is' } else { 'left out' }): $($v.Reason)" } }
        return 'done'
    }
    if ($diff -and -not (Test-KbAdmin) -and -not (Test-KbKeyInput)) {
        return @{ State = 'skipped'; Reason = "$diff; it needs an administrator, and nobody is at the keyboard to say yes to Windows. Run the paste there" }
    }
    return 'todo'
}
function Set-KbOtPc {
    Set-KbOtState (Get-KbOtPcNext)
    Invoke-KbOtPcApply
    $script:KbOt.Did.Pc = $true
}
# The PC as state\collector.json says: here when this run is an administrator's, else in a child run.
function Invoke-KbOtPcApply {
    $w = Get-KbOtWanted (Get-KbOtState)
    $diff = Get-KbOtPcDiff $w
    if (-not $diff) { return }
    if (Test-KbAdmin) { Install-KbOtPc $w; return }
    if (-not (Test-KbKeyInput)) { throw "$diff; it needs an administrator, and nobody is at the keyboard to say yes to Windows" }
    Write-KbLine info "the collector on this PC: $diff"
    $null = Invoke-KbElevated @('-Target', 'hyperv', '-CollectorPc')
    if ($script:KbElevatedExit) { throw 'the part that needs an administrator did not finish (the lines above say why)' }
}

# -CollectorPc: the administrator's part alone. Returns the exit code.
function Invoke-KbOtPcRun([switch]$Update) {
    Reset-KbOt
    # An update is given nothing from the person's own folders.
    $w = if ($Update) { Get-KbOtWanted @{ Ports = @{} } -Update } else { Get-KbOtWanted (Get-KbOtState) }
    $diff = Get-KbOtPcDiff $w
    if (-not $diff) { Write-KbLine ok 'the collector on this PC: already done'; return 0 }
    Install-KbOtPc $w
    Write-KbLine ok $(if ($w.Streams.Count) { "the collector on this PC: $($w.Version) is running" } else { 'the collector is off this PC' })
    return 0
}

# After a cluster was removed: its streams stop or move. A problem here never fails the removal.
function Update-KbOtAfterRemove([string]$Cluster, [int]$Exit) {
    if ($Exit -ne 0) { return $Exit }
    try {
        Reset-KbOt
        if (-not (Get-KbOtState).Clusters.ContainsKey($Cluster)) { return $Exit }
        Set-KbOtState (Get-KbOtNextState -Cluster $Cluster -Forget)
        Invoke-KbOtPcApply
        Write-KbLine ok "the collector on this PC no longer sends to the $Cluster cluster"
    } catch { Write-KbLine warn "the collector on this PC still has the $Cluster cluster's settings: $(Hide-KbSecret $_.Exception.Message). Rerun the paste for the cluster that is left, or -Target hyperv -CollectorPc" }
    return $Exit
}

# ---- The administrator's work.
function Install-KbOtPc([hashtable]$Wanted) {
    $p = Get-KbOtPaths
    if (-not $Wanted.Streams.Count) { Uninstall-KbOtPc; return }
    Wait-KbOtTokens $Wanted
    $have = Get-KbOtInstalled
    Add-KbDeskHelper   # later versions come through the desktop icon (45-DeskUpdate.ps1)
    Save-KbOtProgram $Wanted
    Set-KbOtFolders
    $reads = $false
    if ($Wanted.Streams.host -and (Test-Path -LiteralPath $p.Transcripts)) { Set-KbOtTranscriptAccess $p.Transcripts; $reads = $true }
    elseif ($Wanted.Streams.host) { Write-KbLine info "there are no Hyper-V transcripts yet ($($p.Transcripts)); they are sent once the Claude extension's Hyper-V setup has run" }

    $was = Get-KbOtService
    $old = if ($was) { [IO.File]::ReadAllText($p.Xml) } else { '' }
    $begun = [DateTime]::UtcNow
    $oldKeys = Join-Path $p.Root 'keys.old'   # in the protected folder, until the new one is up
    if (Test-Path -LiteralPath $oldKeys) { Remove-Item -LiteralPath $oldKeys -Recurse -Force }
    New-Item -ItemType Directory -Path $oldKeys | Out-Null
    Get-KbOtStreamKeys $p.Keys | Copy-Item -Destination $oldKeys
    $kept = ''
    try {
        Stop-KbOtService
        Move-KbOtRefused $p.Data
        Set-KbOtKeys $Wanted
        $kept = Set-KbOtWrapper
        Write-KbTextFile $p.Xml (Get-KbOtXml $Wanted)
        if (-not $was) { Install-KbOtService }
        Start-KbOtService
        Wait-KbOtUp $Wanted.Ports.Metrics
    } catch {
        $why = Hide-KbSecret $_.Exception.Message
        $log = Get-KbOtLastError $begun
        if ($log) { $why = "$why. It logged: $log" }
        try { Stop-KbOtService } catch { }
        if (-not $was) { throw "the collector did not start: $why" }
        if ($kept) { Copy-Item -LiteralPath $kept -Destination $p.Wrapper -Force }
        Write-KbTextFile $p.Xml $old
        Get-KbOtStreamKeys $p.Keys | Remove-Item -Force
        Get-KbOtStreamKeys $oldKeys | Copy-Item -Destination $p.Keys
        try {
            Start-KbOtService
            Wait-KbOtUp $(if ($have) { $have.Ports.Metrics } else { $Wanted.Ports.Metrics })
        } catch { throw "the collector did not start with its new version or settings ($why), and the one before does not run either: $(Hide-KbSecret $_.Exception.Message)" }
        throw "the collector did not start with its new version or settings, so the one before runs again: $why"
    } finally { Remove-Item -LiteralPath $oldKeys -Recurse -Force -ErrorAction SilentlyContinue }
    $rec = @{ Version = $Wanted.Version; Config = $Wanted.Config; Streams = $Wanted.Streams; Role = $Wanted.Role; Ports = $Wanted.Ports; Transcripts = $reads; Tested = ''
        Installed = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') }
    $key = Get-KbOtKey $Wanted
    Save-KbOtInstalled $rec
    $script:KbOt.Replayed = $true
    Remove-KbOtOld $Wanted
    if ($have -and $have.Version -ne $Wanted.Version) { Write-KbLine info "the collector went from $($have.Version) to $($Wanted.Version)" }
    # A stream whose cluster doesn't answer now, and that the paste left as it was, isn't tried.
    if ($Wanted.Streams.host -and ($Wanted.Update -or -not $Wanted.Streams.host.Keep)) { Test-KbOtHostArrives $Wanted }
    if ($Wanted.Streams.desktop -and ($Wanted.Update -or -not $Wanted.Streams.desktop.Keep)) { Test-KbOtArrives $Wanted }
    $rec.Tested = $key
    Save-KbOtInstalled $rec
}

# The program of this version and the config files of this content, next to the ones in use.
function Save-KbOtProgram([hashtable]$Wanted) {
    $p = Get-KbOtPaths
    $dir = Join-Path $p.Bin $Wanted.Version
    $exe = Join-Path $dir 'otelcol-contrib.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        $new = "$dir.new"
        if (Test-Path -LiteralPath $new) { Remove-Item -LiteralPath $new -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $new | Out-Null
        $tar = Copy-KbOtPinned (Get-KbOtPins)['windows'] $new 'otelcol.tar.gz'
        Expand-KbOtProgram $tar $new
        Remove-Item -LiteralPath $tar -Force
        if (-not (Test-Path -LiteralPath (Join-Path $new 'otelcol-contrib.exe'))) { throw 'the collector''s download has no otelcol-contrib.exe' }
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
        Move-Item -LiteralPath $new -Destination $dir
        Write-KbLine info "the collector $($Wanted.Version) is in $dir"
    }
    if (-not $Wanted.Files) { return }
    $cfg = Join-Path $p.Config $Wanted.Config
    New-Item -ItemType Directory -Force -Path $cfg | Out-Null
    foreach ($n in $Wanted.Files.Keys) { [IO.File]::WriteAllText((Join-Path $cfg $n), $Wanted.Files[$n], (New-Object Text.UTF8Encoding $false)) }
}

# A pinned file, downloaded into the protected folder $Dir and checked there: the usual download folder is the person's own.
function Copy-KbOtPinned($Pin, [string]$Dir, [string]$As) {
    $name = [IO.Path]::GetFileName(([Uri][string]$Pin['url']).AbsolutePath)
    $got = Save-KbDownload -Pin @{ Url = [string]$Pin['url']; Sha256 = [string]$Pin['sha256'] } -Name $name -Directory $Dir
    $to = Join-Path $Dir $As
    Move-Item -LiteralPath $got -Destination $to -Force
    return $to
}
# WinSW in its place, with the service stopped. Returns a copy of the one it replaced, or ''.
function Set-KbOtWrapper {
    $p = Get-KbOtPaths
    $pin = (Get-KbOtPins)['winsw']
    $there = Test-Path -LiteralPath $p.Wrapper
    if ($there -and (Get-KbSha256 $p.Wrapper) -eq [string]$pin['sha256']) { return '' }
    $new = Copy-KbOtPinned $pin $p.Bin 'kit-otelcol.new'
    $old = ''
    if ($there) { $old = Join-Path $p.Bin 'kit-otelcol.old'; Copy-Item -LiteralPath $p.Wrapper -Destination $old -Force }
    Move-Item -LiteralPath $new -Destination $p.Wrapper -Force
    return $old
}

function Set-KbOtFolders {
    $p = Get-KbOtPaths
    # The folder above is shared with the transcripts. Whoever owns it could put another folder in this one's place.
    $up = Split-Path -Parent $p.Root
    if (-not (Test-Path -LiteralPath $up)) { New-Item -ItemType Directory -Force -Path $up | Out-Null }
    elseif ((Get-KbOtOwner $up) -notin 'S-1-5-32-544', 'S-1-5-18') { throw "$up was made by another account, which could change what is in it; look at it, give it to the Administrators group and run this again" }
    if (Test-Path -LiteralPath $p.Root) {
        # Anyone can make a folder in ProgramData. One that isn't an administrator's, or points elsewhere, isn't ours.
        if ((Get-Item -LiteralPath $p.Root -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "$($p.Root) is a link to another place; look at it, remove it and run this again" }
        if ((Get-KbOtOwner $p.Root) -notin 'S-1-5-32-544', 'S-1-5-18') { throw "$($p.Root) was made by another account; look at what is in it, remove it and run this again" }
    } else { New-Item -ItemType Directory -Force -Path $p.Root | Out-Null }
    Set-KbOtAcl $p.Root 'root'
    foreach ($k in 'keys', 'data', 'logs') {
        $d = $p[$k]
        if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
        Set-KbOtAcl $d $k
    }
    $r = Join-Path $p.Data 'refused'
    if (-not (Test-Path -LiteralPath $r)) { New-Item -ItemType Directory -Force -Path $r | Out-Null }
    Set-KbOtRefusedAccess $r
    # Its access list gets one more entry, so it has to be the folder the Hyper-V setup made.
    if (Test-Path -LiteralPath $p.Transcripts) {
        if (((Get-Item -LiteralPath $p.Transcripts -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -or (Get-KbOtOwner $p.Transcripts) -notin 'S-1-5-32-544', 'S-1-5-18') { throw "$($p.Transcripts) is a link or was made by another account; look at it and run this again" }
    }
}
# Each stream's token and authority in a folder: not the intake's key, which stays.
function Get-KbOtStreamKeys([string]$Dir) { return @(Get-ChildItem -LiteralPath $Dir -File | Where-Object { $_.Name -match '^(host|desktop)(\.token|-ca\.crt)$' }) }

# A secret goes next to its file and is then moved over it, so the service never reads half of one.
function Write-KbOtKey([string]$Name, [string]$Text) {
    $f = Join-Path (Get-KbOtPaths).Keys $Name
    [IO.File]::WriteAllText("$f.new", $Text, (New-Object Text.UTF8Encoding $false))
    Move-Item -LiteralPath "$f.new" -Destination $f -Force
}
function Set-KbOtKeys([hashtable]$Wanted) {
    $keys = (Get-KbOtPaths).Keys
    foreach ($k in 'host', 'desktop') {
        $s = $Wanted.Streams[$k]
        if (-not $s) { foreach ($f in "$k.token", "$k-ca.crt") { $x = Join-Path $keys $f; if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Force } }; continue }
        if ($s.Keep) { if (-not (Test-Path -LiteralPath (Join-Path $keys "$k.token"))) { throw "the $($s.Cluster) cluster is off and its token isn't on this PC any more; rerun the paste when it's up" }; continue }
        Write-KbOtKey "$k.token" $s.Token
        Write-KbOtKey "$k-ca.crt" $s.Ca
    }
    $intake = Join-Path $keys 'intake.key'
    if ($Wanted.Streams.desktop) {
        if (-not (Test-Path -LiteralPath $intake)) {
            $b = New-Object byte[] 32
            $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
            try { $rng.GetBytes($b) } finally { $rng.Dispose() }
            Write-KbOtKey 'intake.key' (-join ($b | ForEach-Object { $_.ToString('x2') }))
        }
        Set-KbOtAcl $intake 'intake' (Get-KbHvUserSid)
    }
}

# What a cluster refused is sent again: the collector reads refused\replay-*.json once. Ones older than a week are read.
function Move-KbOtRefused([string]$Data) {
    $dir = Join-Path $Data 'refused'
    if (-not (Test-Path -LiteralPath $dir)) { return }
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter 'replay-*.json' | Where-Object { $_.LastWriteTimeUtc -lt [DateTime]::UtcNow.AddDays(-7) })) { Remove-Item -LiteralPath $f.FullName -Force }
    $i = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter 'host*.json' | Where-Object { $_.Length -gt 0 })) {
        $i++
        $to = Join-Path $dir ("replay-{0}-{1}.json" -f [DateTime]::UtcNow.ToString('yyyyMMddHHmmss'), $i)
        Move-Item -LiteralPath $f.FullName -Destination $to
        [IO.File]::SetLastWriteTimeUtc($to, [DateTime]::UtcNow)
    }
    if ($i) { Write-KbLine info 'records the cluster refused before are sent again' }
}

function Get-KbOtArguments([hashtable]$Wanted) {
    $cfg = Join-Path (Get-KbOtPaths).Config $Wanted.Config
    $all = @(Get-ChildItem -LiteralPath $cfg -File -Filter '*.yaml' | ForEach-Object { $_.Name })
    $kind = if ($Wanted.Streams.host) { 'hyperv' } else { '' }
    $t = @("--feature-gates=$((Get-KbOtPins)['feature_gates'])")
    foreach ($n in (Get-KbOtConfigNames $kind ([bool]$Wanted.Streams.desktop) $all)) { $t += "--config=$(Join-Path $cfg $n)" }
    return (Join-KbCommandLine $t)
}
function Get-KbOtXml([hashtable]$Wanted) {
    $p = Get-KbOtPaths
    $x = { param($t) [Security.SecurityElement]::Escape([string]$t) }
    $l = @('<service>', "  <id>$($script:KbOtName)</id>", '  <name>PCB Kit telemetry collector</name>'
        '  <description>Sends what the kit does on this PC to the kit''s own cluster: names of actions, never values.</description>'
        "  <executable>$(& $x (Join-Path $p.Bin "$($Wanted.Version)\otelcol-contrib.exe"))</executable>"
        "  <arguments>$(& $x (Get-KbOtArguments $Wanted))</arguments>")
    foreach ($e in (Get-KbOtEnvironment $Wanted)) { $n, $v = $e -split '=', 2; $l += "  <env name=`"$(& $x $n)`" value=`"$(& $x $v)`" />" }
    $l += @("  <logpath>$(& $x $p.Logs)</logpath>", '  <log mode="roll-by-size"><sizeThreshold>5120</sizeThreshold><keepFiles>3</keepFiles></log>'
        '  <startmode>Automatic</startmode>', '  <onfailure action="restart" delay="5 sec" />', '  <onfailure action="restart" delay="30 sec" />'
        '  <onfailure action="restart" delay="60 sec" />', '  <resetfailure>1 hour</resetfailure>', '  <stoptimeout>30 sec</stoptimeout>', '</service>')
    return (($l -join "`r`n") + "`r`n")
}
function Get-KbOtEnvironment([hashtable]$Wanted) {
    $p = Get-KbOtPaths
    $slash = { param($x) $x.Replace('\', '/') }
    $e = @("KIT_OTEL_DATA=$(& $slash $p.Data)", "KIT_OTEL_KEYS=$(& $slash $p.Keys)", "KIT_OTEL_METRICS_PORT=$($Wanted.Ports.Metrics)", 'GOMEMLIMIT=200MiB', 'NO_WINDOWS_SERVICE=1')
    if ($Wanted.Streams.host) { $e += @('KIT_OTEL_HOST_KIND=hyperv', "KIT_OTEL_HOST_ENDPOINT=$($Wanted.Streams.host.Endpoint)", "KIT_OTEL_HOST_FILES=$(& $slash $p.Transcripts)") }
    if ($Wanted.Streams.desktop) { $e += @("KIT_OTEL_DESKTOP_ENDPOINT=$($Wanted.Streams.desktop.Endpoint)", "KIT_OTEL_GRPC_PORT=$($Wanted.Ports.Grpc)", "KIT_OTEL_HTTP_PORT=$($Wanted.Ports.Http)", "KIT_OTEL_MACHINE_ROLE=$($Wanted.Role)") }
    return $e
}

# Up: it answers with its numbers three times in a row, so one that starts and then stops doesn't count.
function Wait-KbOtUp([int]$Port) {
    $ok = 0
    for ($i = 0; $i -lt 60; $i++) {
        if ((Get-KbOtMetrics $Port) -match 'otelcol_process_uptime') { $ok++; if ($ok -ge 3) { return } } else { $ok = 0 }
        Wait-KbSleep 1
    }
    throw "it didn't answer on 127.0.0.1:$Port within a minute"
}

function New-KbOtTestRecord([string]$Run) {
    $ns = ([long]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalMilliseconds).ToString() + '000000'
    return ('{"resourceLogs":[{"resource":{"attributes":[{"key":"service.name","value":{"stringValue":"kit-collector-test"}}]},"scopeLogs":[{"logRecords":[{"timeUnixNano":"' + $ns +
        '","body":{"stringValue":"collector.test"},"attributes":[{"key":"kit.test.run","value":{"stringValue":"' + $Run + '"}},{"key":"kit.test.kind","value":{"stringValue":"install"}}]}]}]}]}')
}
# The cluster's collector has a new token a minute or two after its Secret, and answers 401 until then. So before anything here
# changes, a test record goes to each cluster with its new token, and a 401 is asked again for about four minutes: the
# collector that runs keeps the token that works, and none of its records are refused. Any other answer is for the install's own test.
function Wait-KbOtTokens([hashtable]$Wanted) {
    $tries = 24
    foreach ($k in 'host', 'desktop') {
        $s = $Wanted.Streams[$k]
        if (-not $s -or $s.Keep) { continue }
        $told = $false
        while ((Send-KbOtDirect $k $s.Endpoint (New-KbOtTestRecord ([guid]::NewGuid().ToString())) @{ Token = $s.Token; Ca = $s.Ca }) -eq '401') {
            if ($tries -le 0) { throw "the $($s.Cluster) cluster refuses the token for the $k stream, also after four minutes ($($s.Endpoint) answered 401). Nothing was changed" }
            if (-not $told) { Write-KbLine info "the $($s.Cluster) cluster doesn't know the token for the $k stream yet; asking again for up to four minutes"; $told = $true }
            $tries--
            Wait-KbSleep 10
        }
    }
}
# The host stream's way: its address, certificate and token work from here. The collector reads that stream from files,
# so this record goes straight to the cluster.
function Test-KbOtHostArrives([hashtable]$Wanted) {
    $s = $Wanted.Streams.host
    $run = [guid]::NewGuid().ToString()
    $said = Send-KbOtDirect 'host' $s.Endpoint (New-KbOtTestRecord $run)
    if ($said -ne '200') { throw "the collector runs, but the $($s.Cluster) cluster didn't take its test record for the host stream ($($s.Endpoint) answered $(Hide-KbSecret $said))" }
    Write-KbLine info "the $($s.Cluster) cluster took the host stream's test record $run"
}
# One record of the kit's own through the intake, and the cluster's yes to it.
function Test-KbOtArrives([hashtable]$Wanted) {
    $key = ([IO.File]::ReadAllText((Join-Path (Get-KbOtPaths).Keys 'intake.key'))).Trim()
    Register-KbSecret $key
    $begun = [DateTime]::UtcNow
    $before = Get-KbOtSent 'otlp_http/desktop' $Wanted.Ports.Metrics
    $run = [guid]::NewGuid().ToString()
    Send-KbOtRecord $Wanted.Ports.Http $key (New-KbOtTestRecord $run)
    for ($i = 0; $i -lt 30; $i++) {
        if ((Get-KbOtSent 'otlp_http/desktop' $Wanted.Ports.Metrics) -gt $before) { Write-KbLine info "the $($Wanted.Streams.desktop.Cluster) cluster took the test record $run"; return }
        Wait-KbSleep 1
    }
    $log = Get-KbOtLastError $begun
    throw "the collector runs, but the $($Wanted.Streams.desktop.Cluster) cluster didn't take its test record within 30 seconds ($($Wanted.Streams.desktop.Endpoint))$(if ($log) { ". It logged: $log" })"
}

# The versions and configs that aren't used any more.
function Remove-KbOtOld([hashtable]$Wanted) {
    $p = Get-KbOtPaths
    foreach ($d in @(Get-ChildItem -LiteralPath $p.Bin -Directory | Where-Object { $_.Name -match '^\d+\.\d+\.\d+(\.new)?$' -and $_.Name -ne $Wanted.Version })) { Remove-Item -LiteralPath $d.FullName -Recurse -Force }
    foreach ($d in @(Get-ChildItem -LiteralPath $p.Config -Directory | Where-Object { $_.Name -ne $Wanted.Config })) { Remove-Item -LiteralPath $d.FullName -Recurse -Force }
}

function Uninstall-KbOtPc {
    $p = Get-KbOtPaths
    Remove-KbOtService
    if (Test-Path -LiteralPath $p.Transcripts) { Set-KbOtTranscriptAccess $p.Transcripts -Remove }
    Remove-KbDeskHelper
    foreach ($d in $p.Root, $p.Bin) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }
    Write-KbLine info 'the collector, its service and its files are off this PC (the Hyper-V transcripts stay)'
}

# ---- src/44-CollectorProxmox.ps1 ----
# The collector on the Proxmox host: a systemd service under its own account, kit-otelcol, set up by the
# component's install-linux.sh. The script and its files go over the paste's SSH connection on standard input, into a
# root-only folder in memory that is gone when it ends, so no token is in a command or left in a temporary file.
# The host record (state\proxmox-<host>.host.json) has a 'collector' entry while it is there: -Remove takes it off.

function Get-KbOtPxText([string]$Name) { return (((Get-KbDataText "collector/$Name") -replace "`r`n", "`n").TrimEnd("`n") + "`n") }

# Runs install-linux.sh on the host. $Files: name = text, next to the script.
function Invoke-KbOtPxScript([ValidateSet('status', 'install', 'remove')][string]$Verb, [hashtable]$Files = @{}, [int]$TimeoutSec = 120) {
    $mark = 'KIT_' + [guid]::NewGuid().ToString('N')
    $all = @{ 'install-linux.sh' = (Get-KbOtPxText 'install-linux.sh') }
    foreach ($k in $Files.Keys) { $all[$k] = $Files[$k] }
    $l = @('set -eu', 'umask 077', 'd=$(mktemp -d /run/kit-otelcol.XXXXXX)', 'trap ''rm -rf "$d"'' EXIT', 'mkdir "$d/config"')
    foreach ($n in @($all.Keys | Sort-Object)) {
        if ($n -notmatch '^(config/)?[A-Za-z0-9][A-Za-z0-9._-]*$') { throw "'$n' is not a file name for the host" }
        $l += "cat > `"`$d/$n`" <<'$mark'"
        $l += $all[$n].TrimEnd("`n")
        $l += $mark
    }
    $l += "sh `"`$d/install-linux.sh`" $Verb `"`$d`" < /dev/null"
    return (Invoke-KbPx -Command 'sh -s' -InputText (($l -join "`n") + "`n") -TimeoutSec $TimeoutSec)
}

# What is set up on the host, or $null.
function Get-KbOtPxInstalled {
    $h = @{}
    foreach ($l in (([string](Invoke-KbOtPxScript 'status').Out) -split "`r?`n")) { if ($l -match '^([a-z]+)=(.*)$') { $h[$Matches[1]] = $Matches[2].Trim() } }
    if (-not $h.version) { return $null }
    return $h
}
function Test-KbOtPxMade {
    $r = Get-KbPxHostRecord
    return [bool]($r -and @($r.HostChanges | Where-Object { $_.Kind -eq 'collector' }).Count)
}

# @{ Version; Config; Files; Stream; Port }. An older paste keeps a newer collector, with its own config.
function Get-KbOtPxWanted($Have) {
    $s = Get-KbOtStream 'proxmox' 'host' @{ Clusters = @{ proxmox = @{ Kubeconfig = [string]$script:KbOt.Kubeconfig } } } $null
    if (-not $s) { return $null }
    $cfg = Get-KbOtConfigFiles
    $w = @{ Version = [string](Get-KbOtPins)['version']; Config = $cfg.Hash; Files = $cfg.Files; Stream = $s; Port = 8888 }
    if ($Have -and (Test-KbOtNewer $Have.version $w.Version)) { $w.Newer = $true }
    return $w
}
# '' when the host is as wanted, else the first thing that isn't.
function Get-KbOtPxDiff([hashtable]$Wanted, $Have) {
    if (-not $Have) { return 'not set up yet' }
    if ($Wanted.Newer) { if ($Have.endpoint -ne $Wanted.Stream.Endpoint -or $Have.mark -ne $Wanted.Stream.Mark) { return 'newer' }; return '' }
    if ($Have.version -ne $Wanted.Version) { return "version $($Have.version), and $($Wanted.Version) is due" }
    if ($Have.config -ne $Wanted.Config -or $Have.endpoint -ne $Wanted.Stream.Endpoint -or $Have.mark -ne $Wanted.Stream.Mark) { return 'its settings changed' }
    if ($Have.service -ne 'active') { return "the service is $($Have.service)" }
    if ($Have.tested -ne 'yes') { return 'its test record has not arrived yet' }
    if ([int]$Have.refused -gt 0 -and -not $script:KbOt.PxReplayed) { return 'the cluster refused records, which can be sent again' }
    return ''
}

function Test-KbOtPx {
    if (-not (Test-Path -LiteralPath ([string]$script:KbOt.Kubeconfig))) { return 'todo' }   # -WhatIf before there is a cluster
    $v = Get-KbOtView 'proxmox' $script:KbOt.Kubeconfig
    if ($v.State -eq 'off') { return (New-KbUnknown "couldn't ask the cluster about its telemetry stack: $($v.Reason)") }
    if ($v.State -eq 'none' -and (Test-KbOtPxMade)) { return @{ State = 'skipped'; Reason = "left as it is: $($v.Reason)" } }
    if ($v.State -ne 'on' -or -not $v.Tokens.host) {
        if (Test-KbOtPxMade) { return 'todo' }
        if ($script:KbOt.Did.Px) { return 'done' }
        return @{ State = 'skipped'; Reason = "left out: $(if ($v.Reason) { $v.Reason } else { 'the cluster has no token for a host' })" }
    }
    $have = Get-KbOtPxInstalled
    $diff = Get-KbOtPxDiff (Get-KbOtPxWanted $have) $have
    if ($diff -eq 'newer') { return (New-KbUnknown "the collector there is $($have.version), newer than this paste's, and the cluster's token or address changed: rerun the newest paste") }
    if (-not $diff -and -not (Test-KbOtPxMade)) { return 'todo' }   # another PC set it up: this one's record has to know
    if ($diff) { return 'todo' }
    Write-KbLine info "the collector there: $($have.sent) records sent since it started, $($have.refused) refused, $($have.queue) bytes waiting"
    return 'done'
}
function Set-KbOtPx {
    $have = Get-KbOtPxInstalled
    $w = Get-KbOtPxWanted $have
    if (-not $w) { Remove-KbOtPxHost; $script:KbOt.Did.Px = $true; return }
    if (-not $have -or (Get-KbOtPxDiff $w $have)) {
        # In the record first: an install that stops half way is still taken off by -Remove.
        Add-KbPxHostChange @{ Kind = 'collector'; Version = ''; Config = '' }
        $pin = (Get-KbOtPins)['linux']
        $names = Get-KbOtConfigNames 'proxmox' $false @($w.Files.Keys)
        $files = @{
            'settings' = (@("version=$($w.Version)", "url=$($pin['url'])", "sha256=$($pin['sha256'])", "config=$($w.Config)", "configs=$($names -join ' ')"
                    "gates=$((Get-KbOtPins)['feature_gates'])", 'kind=proxmox', 'files=/var/log', "endpoint=$($w.Stream.Endpoint)", "mark=$($w.Stream.Mark)", "port=$($w.Port)") -join "`n") + "`n"
            'host.token' = $w.Stream.Token; 'host-ca.crt' = $w.Stream.Ca; 'kit-otelcol.service' = (Get-KbOtPxText 'kit-otelcol.service')
        }
        foreach ($n in $names) { $files["config/$n"] = $w.Files[$n] }
        $r = Invoke-KbOtPxScript 'install' $files -TimeoutSec 1800   # its download may take 15 minutes, and its wait for a new token 5
        $script:KbOt.PxReplayed = $true
        foreach ($l in (([string]$r.Out) -split "`r?`n")) { if ($l.Trim()) { Write-KbLine info $l.Trim() } }
        $have = @{ version = $w.Version; config = $w.Config }
    }
    Add-KbPxHostChange @{ Kind = 'collector'; Version = $have.version; Config = $have.config }
}

function Remove-KbOtPxHost {
    $r = Invoke-KbOtPxScript 'remove'
    $rec = Get-KbPxHostRecord
    $rec.HostChanges = @($rec.HostChanges | Where-Object { $_.Kind -ne 'collector' })
    Save-KbRunRecord $rec
    Write-KbLine info (([string]$r.Out).Trim())
}
# After -Remove took the VM out: the host's collector goes too. A problem here never fails the removal.
function Remove-KbOtPx([int]$Exit) {
    if ($Exit -ne 0 -or -not (Test-KbOtPxMade)) { return $Exit }
    try { Remove-KbOtPxHost; Write-KbLine ok "the collector is off $($script:KbPxConfig.ProxmoxHost)" }
    catch { Write-KbLine warn "the collector is still on $($script:KbPxConfig.ProxmoxHost): $(Hide-KbSecret $_.Exception.Message). -Uninstall takes it off" }
    return $Exit
}

# ---- src/45-DeskUpdate.ps1 ----
# The paste's side of the desktop icon "Kit updates waiting" (docs/features/desk-updates.md): it puts the
# administrator's helper, bootstrap\desk\kit-desk-update.ps1, in %ProgramFiles%\kit\desk, and runs one update by name
# when that helper starts this script with -DeskUpdate. The helper runs a published release, never the person's files.

function Get-KbDeskDir { return (Join-Path $env:ProgramFiles 'kit\desk') }
function Get-KbDeskHelperText { return ((((Get-KbDataText 'desk/kit-desk-update.ps1') -replace "`r`n", "`n").TrimEnd("`n") + "`n") -replace "`n", "`r`n") }
function Install-KbDeskHelper {
    $d = Get-KbDeskDir
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    $f = Join-Path $d 'kit-desk-update.ps1'
    Write-KbTextFile "$f.new" (Get-KbDeskHelperText)
    Move-Item -LiteralPath "$f.new" -Destination $f -Force
}

# The first install brings the helper. A paste never replaces one that is there: it could be an older paste.
function Add-KbDeskHelper { if (-not (Test-Path -LiteralPath (Join-Path (Get-KbDeskDir) 'kit-desk-update.ps1'))) { Install-KbDeskHelper } }
function Remove-KbDeskHelper { $d = Get-KbDeskDir; if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }

# -DeskUpdate <name>. Returns the exit code.
function Invoke-KbDeskUpdate([string]$Name) {
    if (-not (Test-KbAdmin)) { Write-KbLine fail '-DeskUpdate is for the update helper, which runs as an administrator; nothing was changed'; return 1 }
    if ($Name -eq 'helper') { Install-KbDeskHelper; Write-KbLine ok 'the update helper is current'; return 0 }
    return [int]@(Invoke-KbOtPcRun -Update)[-1]
}

# ---- src/99-Main.ps1 ----
# The run, from the script's bound parameters to its exit code. build.ps1 ends
# the built file with the call; from source, tests call Invoke-KbMain directly. A3 and B1 add their targets to
# $script:KbTargets; until then a real run of a target with no steps fails, and -WhatIf only says so.

function Read-KbHost([string]$Prompt) { return (Read-Host $Prompt) }

function Invoke-KbMain([hashtable]$Bound = @{}) {
    try {
        $script:KbBound = $Bound
        if (-not $script:KbLogPath) {
            # The update helper's run is an administrator's that nobody watches: nothing of it goes in the person's own folders.
            $script:KbLogPath = if ($Bound['DeskUpdate'] -and (Test-KbAdmin)) { Join-Path (Get-KbDeskDir) 'update.log' } else { (Get-KbPaths).Log }
        }
        $target = [string]$Bound['Target']
        $whatIf = [bool]$Bound['WhatIf']
        $mode = if ($whatIf) { 'WhatIf' } else { 'run' }
        $rest = @((ConvertTo-KbArgumentList $Bound) | Where-Object { $_ -ne '-WhatIf' })
        if ($rest.Count -ge 2 -and $rest[0] -eq '-Target') { $rest = @($rest | Select-Object -Skip 2) }
        $extra = if ($rest.Count) { ' ' + ($rest -join ' ') } else { '' }
        Write-KbLine info "kit-bootstrap: Target=$target Mode=$mode$extra"

        if (-not $target) { Write-KbLine fail 'Say which target: -Target hyperv or -Target proxmox'; return 1 }
        if ($target -eq 'proxmox' -and -not $Bound['ProxmoxHost']) { Write-KbLine fail '-Target proxmox needs -ProxmoxHost <name or IP>'; return 1 }
        # Flux: the temperament repo and its environment folder. A throwaway is always test, so it can never
        # be given prod's keys.
        $temperament = [string]$Bound['Temperament']
        $environment = if ($Bound['Environment']) { [string]$Bound['Environment'] } else { 'test' }
        if ($temperament -and $temperament -notmatch '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$') { Write-KbLine fail "-Temperament must be <owner>/<name> of a GitHub repo, not '$temperament'; nothing was changed"; return 1 }
        if ($Bound['RemoveData'] -and -not $Bound['Remove']) { Write-KbLine fail '-RemoveData goes with -Remove (it deletes the Longhorn disk a kept VM leaves); nothing was changed'; return 1 }
        if ($Bound['Throwaway'] -and $environment -eq 'prod') { Write-KbLine fail '-Throwaway -Environment prod: a throwaway is always test; nothing was changed'; return 1 }

        $over = @{}
        foreach ($k in 'Name', 'Cpu', 'MemoryGiB', 'DiskGiB', 'LonghornDiskGiB', 'ProxmoxIp') { if ($Bound.ContainsKey($k)) { $over[$k] = $Bound[$k] } }
        $config = Get-KbConfig $over
        # The Proxmox target's host and -Throwaway ride in the config; on both targets a throwaway is its own VM.
        $config.ProxmoxHost = [string]$Bound['ProxmoxHost']
        $config.Throwaway = [bool]$Bound['Throwaway']
        $config.MemoryGiBGiven = $Bound.ContainsKey('MemoryGiB')
        $config.Temperament = $temperament
        $config.Environment = $environment
        $config.RemoveData = [bool]$Bound['RemoveData']
        $config.UsbBackup = [bool]$Bound['UsbBackup']   # Hyper-V: ask the USB stick backup question again
        $config.AlertLabel = [string]$Bound['AlertLabel']   # Hyper-V: the stick alert issues' label, kept once given
        if ($config.AlertLabel -notmatch '^[A-Za-z0-9 _.-]{0,50}$') { Write-KbLine fail "-AlertLabel must be a plain label (letters, digits, space, _ . -), not '$($config.AlertLabel)'; nothing was changed"; return 1 }
        $config.ReportIssue = [string]$Bound['ReportIssue']   # Hyper-V: the issue the stick's runs report on, kept once given; 0 stops it
        if ($config.ReportIssue -notmatch '^[0-9]{0,9}$') { Write-KbLine fail "-ReportIssue must be an issue's number (0 stops the reports), not '$($config.ReportIssue)'; nothing was changed"; return 1 }

        # The update helper's run (45-DeskUpdate.ps1), and the collector's own (42-Collector.ps1): the administrator's part on this PC, or a target's collector steps.
        if ($Bound['DeskUpdate']) { return [int]@(Invoke-KbDeskUpdate ([string]$Bound['DeskUpdate']))[-1] }
        if ($Bound['CollectorPc']) {
            if ($whatIf) { Write-KbLine info '-CollectorPc would set up the collector on this PC as state\collector.json says'; return 0 }
            if (Invoke-KbElevated (ConvertTo-KbArgumentList $Bound)) { return [int]$script:KbElevatedExit }
            return [int]@(Invoke-KbOtPcRun)[-1]
        }
        if ($Bound['CollectorOnly']) {
            if ($config.Throwaway) { Write-KbLine fail '-CollectorOnly: a throwaway cluster has no collector; nothing was changed'; return 1 }
            $known = (Get-KbOtState).Clusters[$target]
            if ($known -and -not $Bound['Environment']) { $config.Environment = [string]$known.Environment }
            if ($target -eq 'hyperv') { $null = Set-KbHvConfig $config; $f = Get-KbHvFiles } else { $null = Set-KbPxConfig $config ''; $f = Get-KbPxFiles }
            return [int](Invoke-KbSteps -Steps @(Get-KbCollectorSteps -Config $config -Target $target -Kubeconfig $f.Kubeconfig) -WhatIf:$whatIf).Failed
        }

        # Hyper-V needs admin, unless the target says this PC is set up for its work without it; the Proxmox
        # target runs over SSH as the user. -WhatIf only looks.
        if ($target -eq 'hyperv' -and -not $whatIf) {
            $blocker = $null   # stays $null when already admin: Invoke-KbElevated then carries on here
            if (-not (Test-KbAdmin)) {
                $blocker = 'this build has no check for it'
                if ($script:KbNoAdmin -and $script:KbNoAdmin.ContainsKey($target)) {
                    try { $blocker = [string]@(& $script:KbNoAdmin[$target] $config)[-1] } catch { $blocker = "the check failed: $($_.Exception.Message)" }
                }
                if ($blocker) { Write-KbLine info "${target}: administrator rights needed ($blocker)" }
                else { Write-KbLine info "${target}: Hyper-V rights and kit-nat are in place, so no UAC" }
            }
            if ($blocker -ne '') {
                if (Invoke-KbElevated (ConvertTo-KbArgumentList $Bound)) { return [int]$script:KbElevatedExit }
            }
        }

        # -Uninstall: the target's uninstaller reverts only the host changes its record lists.
        if ($Bound['Uninstall']) {
            if ($null -eq $script:KbUninstallers -or -not $script:KbUninstallers.ContainsKey($target)) { Write-KbLine fail "${target}: -Uninstall is for -Target proxmox (it reverts the host changes); nothing was changed"; return 1 }
            if ($whatIf) { Write-KbLine info "${target}: -Uninstall would revert the host changes this install's host record lists"; return 0 }
            return [int]@(& $script:KbUninstallers[$target] $config)[-1]
        }

        # -Remove: the target's remover deletes only what this install's run record names.
        if ($Bound['Remove']) {
            if ($null -eq $script:KbRemovers -or -not $script:KbRemovers.ContainsKey($target)) { Write-KbLine fail "${target}: this build can't remove yet; nothing was changed"; return 1 }
            if ($whatIf) { Write-KbLine info "${target}: -Remove would delete what this install's run record names"; return 0 }
            return [int]@(& $script:KbRemovers[$target] $config)[-1]
        }

        $steps = @(Get-KbTargetSteps $target $config)
        if (-not $steps.Count) {
            if ($whatIf) { Write-KbLine warn "${target}: this build has no steps for it yet"; return 0 }
            Write-KbLine fail "${target}: this build has no steps for it yet; nothing was changed"
            return 1
        }

        $r = Invoke-KbSteps -Steps $steps -WhatIf:$whatIf
        if ($r.Restart) {
            Register-KbResume (ConvertTo-KbArgumentList $Bound)
            Write-KbLine info 'Windows needs a restart. The bootstrap carries on by itself after you sign in again.'
            $ans = Read-KbHost 'Restart now? (Y/n)'
            if ($ans -notmatch '^\s*[nN]') { Restart-Computer -Force }
            else { Write-KbLine warn 'Not restarted. Restart when you are ready; the run carries on after you sign in.' }
            return [int]$r.Failed
        }
        if ($Bound['Resume'] -and -not $whatIf) { Unregister-KbResume }
        # Claude Desktop loads k8s-<target> only when it starts: offer the restart once the MCP phase passed.
        # It never changes the exit code.
        if ($script:KbMcp -and ($r.Mcp -eq 'ok' -or ($whatIf -and -not $r.Failed))) {
            try { $null = Invoke-KbDesktopReload -Files $script:KbMcp -Seconds ([int]$config.DesktopRestartSeconds) -WhatIf:$whatIf }
            catch { Write-KbLine warn "Claude Desktop restart: $(Hide-KbSecret $_.Exception.Message)" }
        }
        return [int]$r.Failed
    } catch {
        Write-KbLine fail "kit-bootstrap stopped: $(Hide-KbSecret $_.Exception.Message)"
        return 1
    }
}

# ---- the run ----
$script:KbScriptPath = $PSCommandPath
$kbBound = @{}
foreach ($kbKey in $PSBoundParameters.Keys) { $kbBound[$kbKey] = $PSBoundParameters[$kbKey] }
$kbExit = @(Invoke-KbMain -Bound $kbBound)
exit ([int]$kbExit[-1])
