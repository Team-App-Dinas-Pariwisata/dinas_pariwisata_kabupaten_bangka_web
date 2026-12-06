#!/usr/bin/env bash
# One-time hardening + setup for the Si Parik VM (Ubuntu 24.04 on Proxmox).
# Safe to re-run. Run from the repo checkout on the VM:
#
#   sudo ADMIN_USER=srv-adm PUSH_KEYS_FILE=/tmp/push_keys.pub \
#        EXTEND_ROOT_GB=40 bash deploy/server/bootstrap.sh
#
# Variables:
#   ADMIN_USER          your login user (must already have an SSH key in authorized_keys)
#   PUSH_KEYS_FILE      public SSH keys (one per line) of people allowed to
#                       `git push` to production. Re-run to update the list.
#   EXTEND_ROOT_GB      grow the root LV by this many GB (0 = skip). The VG has ~74 GB free.
#   SSH_ALLOW_FROM      optional CIDR(s), space-separated, allowed to reach SSH
#                       (e.g. office IP). Empty = SSH open to all, rate-limited.
set -Eeuo pipefail

ADMIN_USER="${ADMIN_USER:-srv-adm}"
DEPLOY_USER=deploy
PUSH_KEYS_FILE="${PUSH_KEYS_FILE:-}"
EXTEND_ROOT_GB="${EXTEND_ROOT_GB:-0}"
SSH_ALLOW_FROM="${SSH_ALLOW_FROM:-}"
HERE="$(cd "$(dirname "$0")" && pwd)"
FILES="$HERE/files"
ROOT=/srv/siparik

log() { printf '\n==> %s\n' "$*"; }
[[ $EUID -eq 0 ]] || { echo "run as root (sudo)"; exit 1; }
id "$ADMIN_USER" >/dev/null 2>&1 || { echo "user $ADMIN_USER does not exist"; exit 1; }

# Refuse to lock ourselves out: key-only SSH needs a working key for the admin.
ADMIN_HOME="$(getent passwd "$ADMIN_USER" | cut -d: -f6)"
if ! grep -qE '^(ssh-|ecdsa-|sk-)' "$ADMIN_HOME/.ssh/authorized_keys" 2>/dev/null; then
  echo "No SSH key in $ADMIN_HOME/.ssh/authorized_keys."
  echo "From your Mac run: ssh-copy-id $ADMIN_USER@<vm-ip>   then re-run this script."
  exit 1
fi

log "Base packages and updates"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get -y -q full-upgrade
apt-get -y -q install qemu-guest-agent ufw fail2ban unattended-upgrades apt-listchanges \
  needrestart ca-certificates curl gnupg jq rsync zstd rclone htop iotop ncdu git
systemctl enable --now qemu-guest-agent || true   # needs "QEMU Guest Agent" enabled in Proxmox
systemctl enable --now fstrim.timer

log "Time zone (host only; containers stay UTC)"
timedatectl set-timezone Asia/Jakarta
timedatectl set-ntp true

if [[ "$EXTEND_ROOT_GB" -gt 0 ]]; then
  log "Growing root LV by ${EXTEND_ROOT_GB}G"
  vfree_gb="$(vgs --noheadings --units g -o vg_free ubuntu-vg | tr -dc '0-9.' | cut -d. -f1)"
  if [[ "$vfree_gb" -ge "$EXTEND_ROOT_GB" ]]; then
    lvextend -r -L "+${EXTEND_ROOT_GB}G" /dev/ubuntu-vg/ubuntu-lv
  else
    echo "only ${vfree_gb}G free in ubuntu-vg, skipping"
  fi
fi

log "Kernel / network tuning"
modprobe tcp_bbr && echo tcp_bbr >/etc/modules-load.d/bbr.conf
install -m 0644 "$FILES/99-siparik.conf" /etc/sysctl.d/99-siparik.conf
sysctl --system >/dev/null

log "journald limits"
install -d /etc/systemd/journald.conf.d
install -m 0644 "$FILES/journald-siparik.conf" /etc/systemd/journald.conf.d/10-siparik.conf
systemctl restart systemd-journald

log "Unattended security upgrades"
install -m 0644 "$FILES/52-siparik-unattended" /etc/apt/apt.conf.d/52siparik-unattended
cat >/etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
systemctl enable --now unattended-upgrades

log "Docker Engine (official repo)"
if ! command -v docker >/dev/null; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    >/etc/apt/sources.list.d/docker.list
  apt-get update -q
  apt-get -y -q install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
fi
install -d /etc/docker
install -m 0644 "$FILES/daemon.json" /etc/docker/daemon.json
systemctl enable docker
systemctl restart docker

log "Deploy user (git push target)"
id "$DEPLOY_USER" >/dev/null 2>&1 || useradd --system --create-home --shell /usr/bin/git-shell "$DEPLOY_USER"
grep -qx /usr/bin/git-shell /etc/shells || echo /usr/bin/git-shell >>/etc/shells
# git-shell: SSH logins can only run git push/fetch, never a shell.
usermod -s /usr/bin/git-shell -aG docker "$DEPLOY_USER"
passwd -l "$DEPLOY_USER" >/dev/null
install -d -m 0700 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "/home/$DEPLOY_USER/.ssh"
if [[ -n "$PUSH_KEYS_FILE" ]]; then
  # `restrict` = no pty, no port/agent/X11 forwarding; git over SSH needs none of them.
  grep -E '^(ssh-|ecdsa-|sk-)' "$PUSH_KEYS_FILE" | sed 's/^/restrict /' >"/home/$DEPLOY_USER/.ssh/authorized_keys"
  chown "$DEPLOY_USER:$DEPLOY_USER" "/home/$DEPLOY_USER/.ssh/authorized_keys"
  chmod 0600 "/home/$DEPLOY_USER/.ssh/authorized_keys"
  echo "push access: $(wc -l <"/home/$DEPLOY_USER/.ssh/authorized_keys") key(s)"
else
  echo "PUSH_KEYS_FILE not set; nobody can push yet (re-run with it)."
fi

log "App directory $ROOT"
install -d -m 0755 -o root -g root "$ROOT" "$ROOT/bin"
install -d -m 0750 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$ROOT/state" "$ROOT/backups" "$ROOT/mysql" "$ROOT/migrations" "$ROOT/build"
# deploy owns the app dir (it syncs compose/Caddy/migrations into it on every
# release). Scripts in bin/ are root-owned. Membership in the docker group is
# root-equivalent anyway, so the real boundary is the forced-command SSH key.
chown "$DEPLOY_USER:$DEPLOY_USER" "$ROOT"
install -m 0755 -o root -g root "$HERE"/bin/*.sh "$ROOT/bin/"
log "Bare git repo $ROOT/repo.git"
if [[ ! -d "$ROOT/repo.git" ]]; then
  sudo -u "$DEPLOY_USER" git init --quiet --bare --initial-branch=main "$ROOT/repo.git"
fi
# History on the server can't be rewritten or deleted by a push.
sudo -u "$DEPLOY_USER" git --git-dir="$ROOT/repo.git" config receive.denyNonFastForwards true
sudo -u "$DEPLOY_USER" git --git-dir="$ROOT/repo.git" config receive.denyDeletes true
sudo -u "$DEPLOY_USER" git --git-dir="$ROOT/repo.git" config receive.fsckObjects true
install -m 0755 -o root -g root "$HERE/hooks/post-receive" "$ROOT/repo.git/hooks/post-receive"

if [[ ! -f "$ROOT/.env" ]]; then
  install -m 0600 -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$HERE/env.production.example" "$ROOT/.env"
  echo "Created $ROOT/.env from template; fill it in before the first deploy."
fi

log "Timers: nightly DB backup, weekly Docker cleanup"
for u in siparik-backup.service siparik-backup.timer docker-prune.service docker-prune.timer; do
  install -m 0644 "$FILES/$u" "/etc/systemd/system/$u"
done
systemctl daemon-reload
systemctl enable --now siparik-backup.timer docker-prune.timer

log "Firewall (UFW)"
ufw --force reset >/dev/null
ufw default deny incoming
ufw default allow outgoing
if [[ -n "$SSH_ALLOW_FROM" ]]; then
  for cidr in $SSH_ALLOW_FROM; do ufw allow from "$cidr" to any port 22 proto tcp comment 'ssh'; done
else
  ufw limit 22/tcp comment 'ssh (rate limited)'
fi
ufw allow 80/tcp comment 'http (ACME + redirect)'
ufw allow 443/tcp comment 'https'
ufw allow 443/udp comment 'http3'
ufw --force enable
# Note: Docker-published ports bypass UFW. Only Caddy publishes ports (80/443);
# MySQL and the app are on internal Docker networks and are never published.

log "fail2ban"
install -m 0644 "$FILES/jail.local" /etc/fail2ban/jail.d/siparik.local
systemctl enable fail2ban
systemctl restart fail2ban

log "SSH hardening"
sed "s/__ADMIN_USER__/$ADMIN_USER/g" "$FILES/sshd-siparik.conf" >/etc/ssh/sshd_config.d/10-siparik.conf
chmod 0644 /etc/ssh/sshd_config.d/10-siparik.conf
sshd -t
systemctl restart ssh

log "Done"
cat <<EOF
Next:
  1. Keep this SSH session open and test a NEW login: ssh $ADMIN_USER@<vm-ip>
  2. Edit $ROOT/.env  (sudo -u $DEPLOY_USER nano $ROOT/.env)
  3. On your machine: git remote add production $DEPLOY_USER@<vm-ip>:$ROOT/repo.git
  4. Follow the first-deploy steps in deploy/README.md.
EOF
