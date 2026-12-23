# Si Parik — production deployment (Proxmox VM)

Target: `siparik-bangka`, Ubuntu 24.04 KVM guest on Proxmox, 8 vCPU (Xeon Silver 4310), 8 GB RAM,
150 GB disk, public IP `103.89.34.76/28`.

```
Internet ──► Caddy :80/:443 (auto HTTPS, HTTP/3) ──► app (Next.js standalone :3000) ──► db (MySQL 8.4)
                 edge network                                      backend network (internal, no internet)
```

- Only Caddy publishes ports. MySQL and the app are never reachable from outside.
- Deploys are a `git push` to a bare repo on the VM (`/srv/siparik/repo.git`). A push to `main` triggers
  a hook that builds an image for that commit **on the VM** (`siparik/app:<sha>`) and deploys it. No GitHub
  secrets, registry or repo admin rights needed. GitHub stays the place where code is reviewed and merged.
- The push user (`deploy`) has `git-shell` as its login shell: SSH keys in its list can push and fetch, nothing else.
- The image carries its own `compose.yaml`, `Caddyfile`, MySQL config and SQL migrations, so config
  and code always ship together and roll back together.
- Each deploy: build → DB backup → migrations → start new app → health check through Caddy →
  automatic rollback to the previous image if the check fails. Build and deploy output streams back to your
  `git push`; if your connection drops the release keeps going and logs to `/srv/siparik/state/`.

## Files

| Path | Where it ends up | Purpose |
|---|---|---|
| `Dockerfile`, `.dockerignore` | image | multi-stage build, non-root, `tini`, healthcheck |
| `.github/workflows/ci.yml` | GitHub (optional) | lint, typecheck, audit, Docker build on PRs; no secrets |
| `app/api/health/route.ts` | app | `GET /api/health` → 200 ok / 503 when DB is down |
| `deploy/compose.yaml` | `/srv/siparik/compose.yaml` | caddy + app + db, resource limits, read-only app FS |
| `deploy/Caddyfile` | `/srv/siparik/Caddyfile` | TLS, compression, 15 MB body cap, www redirect |
| `deploy/mysql/conf.d/siparik.cnf` | `/srv/siparik/mysql/conf.d/` | InnoDB sizing for this VM |
| `deploy/server/bootstrap.sh` | run once | OS hardening, Docker, firewall, users, timers |
| `deploy/server/hooks/post-receive` | `/srv/siparik/repo.git/hooks/` | starts a release on push to `main` |
| `deploy/server/bin/*.sh` | `/srv/siparik/bin/` | release (build), deploy, migrate, backup |
| `deploy/server/env.production.example` | `/srv/siparik/.env` | all production settings |

## 1. Proxmox host settings

Run on the Proxmox node (replace `<vmid>` and `<storage>`). Most need a VM **shutdown/start**, not a reboot
from inside the guest. Keep the existing MAC address.

```bash
qm config <vmid>                                    # look first

qm set <vmid> --agent enabled=1,fstrim_cloned_disks=1   # guest agent: clean shutdown, fs-freeze backups
qm set <vmid> --balloon 0                           # fixed 8 GB; ballooning fights MySQL's buffer pool
qm set <vmid> --cpu host                            # keep AVX-512/AES-NI (single node; use x86-64-v4 if you live-migrate)
qm set <vmid> --scsihw virtio-scsi-single
qm set <vmid> --scsi0 <storage>:vm-<vmid>-disk-0,iothread=1,discard=on,ssd=1   # same disk, new options
qm set <vmid> --net0 virtio=BC:24:11:D1:B8:EA,bridge=vmbr0,queues=4,firewall=1
qm set <vmid> --delete audio0 --tablet 0            # no sound card / USB tablet on a server
qm set <vmid> --onboot 1 --protection 1             # autostart; block accidental deletion
```

After restart, check inside the VM: `lsblk --discard` shows non-zero DISC-GRAN, `cat /sys/block/sda/queue/rotational` prints `0`,
`systemctl status qemu-guest-agent` is active.

Backups at the hypervisor: schedule a daily `vzdump` in **snapshot** mode (to Proxmox Backup Server if you have one),
keep e.g. 7 daily + 4 weekly. Optionally enable the Proxmox firewall for the VM with the same rules as UFW
(22 from your admin IPs, 80, 443) as a second layer.

Leave SeaBIOS / q35 as they are; switching to UEFI would need a reinstall and gains nothing here.

## 2. One-time VM setup

Collect the public SSH keys of everyone allowed to deploy into one file (one key per line). Anyone on this list
can put code into production, so keep it short.

```bash
# on your Mac
ssh-copy-id srv-adm@103.89.34.76            # if your own key isn't on the VM yet
cat ~/.ssh/id_ed25519.pub > push_keys.pub   # append teammates' .pub lines as needed
scp push_keys.pub srv-adm@103.89.34.76:/tmp/push_keys.pub
```

On the VM:

```bash
git clone https://github.com/Team-App-Dinas-Pariwisata/dinas_pariwisata_kabupaten_bangka_web ~/siparik-src
cd ~/siparik-src
sudo ADMIN_USER=srv-adm PUSH_KEYS_FILE=/tmp/push_keys.pub EXTEND_ROOT_GB=40 \
     SSH_ALLOW_FROM="" bash deploy/server/bootstrap.sh
```

`EXTEND_ROOT_GB=40` grows `/` from 74 GB to 114 GB and leaves ~34 GB in the volume group for LVM snapshots
before risky upgrades. Set `SSH_ALLOW_FROM` to your office/VPN IPs if they are static (everyone who pushes needs SSH
too); otherwise SSH stays open, key-only and rate-limited. To add or remove pushers later, edit the keys file and re-run
bootstrap.

What bootstrap does: full upgrade; qemu-guest-agent; Asia/Jakarta host time; BBR + fq and kernel hardening sysctls;
swappiness 10; journald capped at 1 GB; unattended security upgrades with reboot at 03:30 if needed; Docker CE with log
rotation, `live-restore`, `no-new-privileges`; `deploy` user (locked password, `git-shell` only); UFW (22 limited, 80,
443 tcp/udp); bare git repo with a deploy hook (no force-push, no branch deletion); fail2ban for SSH; key-only SSH with no root login; nightly DB backup timer (02:00) and weekly image cleanup.

**Keep your current SSH session open** and confirm a fresh `ssh srv-adm@103.89.34.76` works before logging out.

Then fill in secrets:

```bash
sudo -u deploy nano /srv/siparik/.env        # every CHANGE_ME, SITE_DOMAIN, ACME_EMAIL, NEXT_PUBLIC_* values
openssl rand -base64 48 | tr -d '/+=' | cut -c1-48   # for each password/secret
```

DNS: point `siparik.bangka.go.id` (and `www.` if used) A record at `103.89.34.76` before the first deploy, so Caddy can get
a Let's Encrypt certificate. No AAAA record: the VM has no public IPv6.

## 3. Your machine

```bash
cd dinas_pariwisata_kabupaten_bangka_web
git remote add production deploy@103.89.34.76:/srv/siparik/repo.git
git fetch origin && git push production origin/main:main     # deploy what's merged on GitHub
```

Push `origin/main` rather than your local `main`, so production only ever runs code that is on GitHub. Pushes to
other branches are stored but not deployed. A failed deploy doesn't reject the push (the commit is already stored);
the app is rolled back automatically, and you fix and push again.

Optional: if the repo owner merges `.github/workflows/ci.yml`, GitHub runs lint, typecheck, `npm audit` and a Docker
build on every PR. It needs no secrets or settings.

## 4. First deploy (with data)

The first push builds the image, but the database must be filled before the app goes live.

1. Upload the code without deploying (any branch other than `main` is stored only):
   ```bash
   git push production origin/main:refs/heads/staging
   ```
2. On the VM, build that commit and start only the database:
   ```bash
   sudo -u deploy /srv/siparik/bin/release.sh --build-only staging
   SHA=$(sudo -u deploy git --git-dir=/srv/siparik/repo.git rev-parse staging)
   sudo -u deploy /srv/siparik/bin/deploy.sh prepare $SHA
   ```
3. Import the data. Take a fresh dump from the current production database (not the old `database/dinpar.sql`):
   ```bash
   # on the old server:  mysqldump --single-transaction --set-gtid-purged=OFF --routines --triggers \
   #                       --databases dinas_pariwisata | zstd > siparik.sql.zst
   cd /srv/siparik
   zstd -dc /tmp/siparik.sql.zst | sudo -u deploy docker compose exec -T db \
     sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot'
   ```
4. Migrations: if the dump already has the tables from `database/migrations/` run
   `sudo -u deploy /srv/siparik/bin/migrate.sh --baseline`; otherwise `migrate.sh`. Check with `migrate.sh --status`.
5. Go live: `git push production origin/main:main` from your machine. The image already exists, so it skips the build.

## 5. Day-to-day

```bash
cd /srv/siparik
sudo -u deploy /srv/siparik/bin/deploy.sh status       # running containers, current/previous sha
sudo -u deploy /srv/siparik/bin/deploy.sh rollback     # previous image (migrations are NOT reverted)
sudo -u deploy /srv/siparik/bin/release.sh main         # redeploy the pushed main (add --rebuild to force a build)
ls -t /srv/siparik/state/release-*.log | head -3        # recent release logs
sudo -u deploy docker compose logs -f --tail 100 app
sudo -u deploy docker compose exec db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot dinas_pariwisata'
sudo -u deploy /srv/siparik/bin/backup-db.sh manual     # ad-hoc backup → /srv/siparik/backups
```

Restore a backup:

```bash
zstd -dc /srv/siparik/backups/siparik-YYYYMMDD-HHMMSS-daily.sql.zst | sudo -u deploy docker compose exec -T db \
  sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot'
```

Off-site copies: create `/srv/siparik/rclone.conf` (an R2 remote works; use a separate bucket and a token scoped to it),
set `RCLONE_REMOTE=r2:siparik-backups` in `.env`. Local backups alone die with the VM.

Migrations: add a new dated file in `database/migrations/`; never edit one that has run (the runner warns on checksum
changes). Because rollback doesn't undo SQL, make changes backward-compatible: add columns/tables first, remove old ones
in a later release.

Changing server-side scripts, the hook or OS config: `git pull` in `~/siparik-src` and re-run `bootstrap.sh`
(idempotent). Those files are not updated by a push, on purpose: a push can't change how pushes are handled.

Changing `NEXT_PUBLIC_*` in `.env` needs a rebuild: `sudo -u deploy /srv/siparik/bin/release.sh --rebuild main`.
Other `.env` changes need only `cd /srv/siparik && sudo -u deploy docker compose up -d app`.
MySQL config changes ship with the image but only take effect after `docker compose restart db` in a quiet window.

Monitoring: point an external uptime check (UptimeRobot, Uptime Kuma on another host) at
`https://siparik.bangka.go.id/api/health`; it returns 503 when the database is unreachable.

## 6. Services outside this repo

`NLP_API_URL` (Python chatbot service) and `WA_SERVICE_URL` (whatsapp-web.js service) point to code that isn't in this
repository. Best: containerize them and add them to `compose.yaml` on the `edge` network, then use
`http://nlp:8000` / `http://whatsapp:3001`. If they run directly on the VM instead, bind them to `172.17.0.1` (or
`0.0.0.0`), use `http://host.docker.internal:<port>`, and allow only the Docker range:
`sudo ufw allow from 172.16.0.0/12 to any port 8000,3001 proto tcp`.

## Resource budget (8 GB)

| | limit | notes |
|---|---|---|
| MySQL | 3 GB | 1 GB buffer pool; data is < 50 MB today |
| App | 2 GB, 4 CPUs | Node heap capped at 1.5 GB |
| Caddy | 256 MB | |
| OS, page cache, Docker | ~2.7 GB | + 4 GB swap file as a safety net |
| `next build` during a release | ~2–3 GB, briefly | runs at low CPU priority; the live app keeps serving |
