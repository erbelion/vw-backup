# 🔐📦 vw-backup

A small sidecar container that backs up a [Vaultwarden](https://github.com/dani-garcia/vaultwarden)
data directory to any S3-compatible storage (Silo/MinIO, AWS S3, Cloudflare R2, Backblaze B2,
DigitalOcean Spaces, ...), encrypted with your [age](https://age-encryption.org) **public key** so that nothing on the
server can decrypt the backups.

- consistent SQLite snapshot while Vaultwarden is running (`VACUUM INTO`, includes WAL data)
- encryption: age public key (recommended), SSH key, OpenPGP key, passphrase, or none
- grandfather-father-son retention that **never deletes anything when backups are failing**
- heartbeat to Uptime Kuma, Healthchecks.io, Better Stack or any URL after every run
- one image for many instances; each instance gets its own prefix in the bucket
- small: ~5 MiB RAM when idle; Alpine + sqlite, gpg, age, rclone, supercronic and a few hundred lines of plain shell you can read in one sitting

## How it works

Once a day (default `30 3 * * *` UTC):

1. copy the data dir, except `db.sqlite3*`, `icon_cache/` and `tmp/`
2. snapshot the database with `VACUUM INTO` and check it with `PRAGMA integrity_check`
3. create a `tar.gz` and verify it can be read back
4. encrypt it (see [Encryption](#encryption))
5. upload to `s3://BUCKET/[S3_PREFIX/]INSTANCE/vw-INSTANCE-YYYYMMDDTHHMMSSZ.tar.gz[.gpg|.age]`
   and verify the object size
6. **only after a verified upload**, apply retention
7. report the result to `HEARTBEAT_URL`, if set (see [Monitoring](#monitoring))

If any step fails, nothing is deleted. Retention counts backups, not days, so a week of
failed backups does not cost you a week of old ones.

## Quick start

Copy [`compose.yaml`](compose.yaml): vaultwarden + vw-backup, nothing else.
Already running vaultwarden? Add only the `vw-backup` service to your compose file.

```sh
age-keygen -o backup.key        # private key: keep it OFFLINE, not on the server
# put the printed age1... key and your bucket into compose.yaml,
# S3_ACCESS_KEY / S3_SECRET_KEY into .env
docker compose up -d
docker compose exec vw-backup backup   # first backup now
docker compose exec vw-backup list
```

Then test a restore (see [Restore](#restore)).

Two rules for the `vw-backup` service:

- **Same data directory, not read-only.** SQLite in WAL mode needs to write the `-shm` file even for reads.
- **Same user as Vaultwarden.** Otherwise SQLite side files can end up owned by the wrong user and Vaultwarden can no longer open its database.

### Local demo

[`compose.dev.yaml`](compose.dev.yaml) is a self-contained playground with its own S3 server
([Silo](https://github.com/pgsty/silo), an open-source MinIO fork):

```sh
cp .env.example .env            # set S3_SECRET_KEY and ENCRYPTION_PUBKEY=age1...
docker compose -f compose.dev.yaml up -d --build   # vaultwarden on 127.0.0.1:8080, Silo console on 127.0.0.1:9001
```

## Encryption

### age (recommended)

```sh
sudo apt install age                       # Debian/Ubuntu; or a release binary from GitHub
age-keygen -o backup.key                   # prints "Public key: age1..."
```

Put the `age1...` public key into `ENCRYPTION=pubkey` + `ENCRYPTION_PUBKEY=age1...`.
Several recipients (e.g. your key + an emergency key) are comma separated; any of them can decrypt.
SSH public keys (`ssh-ed25519 ...`, `ssh-rsa ...`) work too.

**Keep `backup.key` offline and in at least two places** (e.g. USB stick + paper or a second password
manager). Do not store it only in the Vaultwarden you are backing up. You can protect the key file itself
with a passphrase: `age -p -o backup.key.age backup.key`.

### All modes

| `ENCRYPTION` | Output | Configuration |
|---|---|---|
| `pubkey` | `.tar.gz.age` | `ENCRYPTION_PUBKEY=age1...[,age1...]` inline, **or** a file at `ENCRYPTION_PUBKEY_FILE` (default `/keys/backup.pub`) with age/SSH keys, one per line |
| `pubkey` | `.tar.gz.gpg` | `ENCRYPTION_PUBKEY_FILE` pointing to an OpenPGP public key (armored or binary); detected automatically, encrypted with gpg |
| `passphrase` | `.tar.gz.gpg` | gpg symmetric AES-256, `ENCRYPTION_PASSPHRASE` or `ENCRYPTION_PASSPHRASE_FILE`. The passphrase lives on the server, so anyone with access to the server can decrypt the backups. |
| `none` | `.tar.gz` | Not encrypted. For testing only. |

OpenPGP keys are multi-line, which `.env` files and deployment UIs handle badly, so they are only
accepted as a file.

The encryption setup is tested when the container starts, so a broken key fails right away instead of at 03:30.

## Retention

Walking from newest to oldest, a backup is kept if it is the newest one in a day / ISO week / month / year
that still has quota left. The newest backup is always kept.

Defaults: `KEEP_DAILY=7 KEEP_WEEKLY=4 KEEP_MONTHLY=6 KEEP_YEARLY=0`. That covers the last 7 days,
about 4 weeks back and about 6 months back. The periods overlap, so in practice this is about 13 files.

Only files named exactly `vw-<INSTANCE>-<timestamp>.tar.gz[.gpg|.age]` in that instance's prefix are ever
deleted, so several instances can share a bucket.

## Monitoring

Set `HEARTBEAT_URL` and every backup run reports to your monitoring. Configure the monitor to alert when
no heartbeat arrives for ~25 hours (daily schedule + 1 h grace): that also catches a dead container,
a dead server or a stopped schedule, which the container itself could never report.

The service is detected from the URL:

| `HEARTBEAT_URL` | Service | Success | Failure |
|---|---|---|---|
| `https://kuma.example.com/api/push/<token>` | Uptime Kuma (Push monitor) | `?status=up&msg=OK: <file> (<size>)` | `?status=down&msg=<error>`, alert right away |
| `https://hc-ping.com/<uuid>`, `https://hc.example.com/ping/<uuid>` | Healthchecks.io / self-hosted | `POST <url>` with the log (plus `/start` before the run, so run time is measured) | `POST <url>/fail` with the log |
| `https://uptime.betterstack.com/api/v1/heartbeat/<token>` | Better Stack | `POST <url>` with the log | `POST <url>/fail` with the log |
| anything else | generic heartbeat (Cronitor, Dead Man's Snitch, Gatus, webhooks...) | `GET <url>` | nothing; noticed by the missing heartbeat |

For Uptime Kuma, paste the push URL as shown by Kuma; its `?status=up&msg=OK&ping=` part is replaced.
Monitor settings: type **Push**, heartbeat interval **90000** seconds (25 h), retries **0**.

For Healthchecks.io: schedule `30 3 * * *` (same as `SCHEDULE`), time zone UTC, grace time 1 hour.

Heartbeats are retried 3 times; a failing one only logs a warning and never fails the backup. The URL is a
secret and is never logged (only the host). Run `docker compose exec vw-backup backup` once to check
that the heartbeat arrives.

## Configuration

| Variable | Default | Description |
|---|---|---|
| `INSTANCE` | `vaultwarden` | instance name, used as bucket prefix (`A-Za-z0-9._-`) |
| `S3_ENDPOINT` | **required** | e.g. `http://silo:9000`, `s3.eu-central-1.amazonaws.com` |
| `S3_BUCKET` | **required** | bucket name (must exist) |
| `S3_ACCESS_KEY` / `S3_SECRET_KEY` | **required** | credentials |
| `S3_PROVIDER` | `Other` | rclone provider: `Minio` (also Silo), `AWS`, `Cloudflare`, `DigitalOcean`, ... |
| `S3_REGION` | – | region, if your provider needs one |
| `S3_PREFIX` | – | extra prefix before `INSTANCE` |
| `ENCRYPTION` | **required** | `pubkey`, `passphrase` or `none` |
| `ENCRYPTION_PUBKEY` | – | inline age/SSH public key(s) for `pubkey`, comma separated |
| `ENCRYPTION_PUBKEY_FILE` | `/keys/backup.pub` | public key file for `pubkey` (age/SSH lines or OpenPGP), used when `ENCRYPTION_PUBKEY` is empty |
| `ENCRYPTION_PASSPHRASE` / `ENCRYPTION_PASSPHRASE_FILE` | – | for `passphrase` |
| `SCHEDULE` | `30 3 * * *` | cron expression (a 7-field form with seconds and year also works) |
| `TZ` | `UTC` | time zone for `SCHEDULE`; file names are always UTC |
| `RUN_ON_START` | `false` | also back up right after the container starts |
| `HEARTBEAT_URL` | – | heartbeat URL, see [Monitoring](#monitoring) |
| `KEEP_DAILY` / `KEEP_WEEKLY` / `KEEP_MONTHLY` / `KEEP_YEARLY` | `7` / `4` / `6` / `0` | retention |
| `PRUNE` | `true` | `false` = never delete anything (e.g. bucket lifecycle rules do it) |
| `BACKUP_EXCLUDE` | `icon_cache tmp` | space-separated paths relative to the data dir |
| `DATA_DIR` | `/data` | where the Vaultwarden data is mounted |
| `DB_FILE` | `db.sqlite3` | database file name |

See [`.env.example`](.env.example) for a commented template.

## Commands

```sh
docker exec vw-backup backup            # back up now
docker exec vw-backup list              # list this instance's backups
docker exec vw-backup prune --dry-run   # show what retention would delete
docker exec vw-backup restore ...       # see below
```

## Restore

### Without this image

```sh
mkdir restored
# age
age -d -i backup.key vw-vaultwarden-XXXX.tar.gz.age | tar -xz -C restored/
# OpenPGP or passphrase (uses your normal gpg keyring / smartcard)
gpg -d vw-vaultwarden-XXXX.tar.gz.gpg | tar -xz -C restored/
```

### With this image (on any machine with Docker)

```sh
mkdir restored
docker run --rm \
  -e S3_ENDPOINT=... -e S3_BUCKET=... -e S3_ACCESS_KEY=... -e S3_SECRET_KEY=... \
  -e DECRYPTION_KEY_FILE=/secret/backup.key \
  -v "$PWD/backup.key:/secret/backup.key:ro" \
  -v "$PWD/restored:/restore" \
  ghcr.io/erbelion/vw-backup:0 restore latest     # or a file name from `list`, or a local file path
```

- age backups: `DECRYPTION_KEY_FILE` = age identity file (`backup.key`, or an SSH private key)
- gpg public-key backups: `DECRYPTION_KEY_FILE` = exported secret key (`gpg --export-secret-keys --armor`), plus `ENCRYPTION_PASSPHRASE` if it is protected
- gpg passphrase backups: just `ENCRYPTION_PASSPHRASE`

`restore` only unpacks into an **empty** directory, runs `integrity_check` and prints user/item counts.
It never touches live data.

### Putting the restored data in place

1. stop Vaultwarden
2. move the current data dir aside (keep it until you are sure)
3. copy the restored files in and fix ownership (e.g. `chown -R 1000:1000`)
4. make sure there is **no** old `db.sqlite3-wal` / `db.sqlite3-shm` next to the restored database
5. start Vaultwarden and log in

**Test a restore right after setting this up, and again from time to time.**
A backup you have never restored is only a hope.

## Hardening tips

- Use a dedicated S3 user limited to the backup bucket.
- If your provider supports it, enable versioning / Object Lock and give the key **no delete permission**.
  Then use `PRUNE=false` and do retention with lifecycle rules, so a compromised server cannot erase your backups.
- Monitor it: alert when no new backup has appeared for more than ~26 hours.

## Development

```sh
./tests/run.sh          # needs only Docker; builds the image, starts Silo, runs ~60 checks
```

CI (GitHub Actions) runs shellcheck and the end-to-end tests, then builds `ghcr.io/<owner>/vw-backup` for amd64 and arm64:
a push to `main` publishes `edge`, a tag `v1.2.3` publishes `1.2.3`, `1.2` and `1`.

## License

[MIT](LICENSE)
