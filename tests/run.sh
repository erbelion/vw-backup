#!/usr/bin/env bash
# End-to-end tests for vw-backup. Needs only Docker.
#
#   ./tests/run.sh            # build image + run all tests
#   KEEP=1 ./tests/run.sh     # keep the temp dir for inspection
#
# Spins up a real S3 server (Silo, open-source MinIO fork), fake vaultwarden data
# with an open SQLite connection holding rows that exist ONLY in the WAL, and runs
# backup / restore / prune / failure scenarios for every encryption mode.
#
# Scripts passed to containers via `sh -c '...'` are single-quoted on purpose.
# shellcheck disable=SC2016
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"

SILO_IMAGE="${SILO_IMAGE:-docker.io/pgsty/silo:RELEASE.2026-11-12T00-00-00Z}"
IMAGE="vw-backup:test"
ID="vwbt$$"
NET="$ID"; S3C="$ID-s3"; WRITER="$ID-writer"; DAEMON="$ID-daemon"
UG="$(id -u):$(id -g)"
S3_KEY="testkey"; S3_SECRET="testsecret123"; BUCKET="bkt"; INST="test"

mkdir -p "$ROOT/tests/.tmp"
T="$(mktemp -d "$ROOT/tests/.tmp/run.XXXXXX")"
DATA="$T/data"; KEYS="$T/keys"
mkdir -p "$DATA" "$KEYS"

PASS=0; FAIL=0; FAILED=()

cleanup() {
  docker rm -f -v "$S3C" "$WRITER" "$DAEMON" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  if [ "${KEEP:-0}" = 1 ]; then echo "kept: $T"; else rm -rf "$T"; fi
}
trap cleanup EXIT

c_ok()    { printf '\033[32m  ok\033[0m   %s\n' "$1"; PASS=$((PASS + 1)); }
c_fail()  { printf '\033[31m  FAIL\033[0m %s\n' "$1"; FAIL=$((FAIL + 1)); FAILED+=("$1"); }
section() { printf '\n\033[1m== %s\033[0m\n' "$1"; }

# check "<description>" <command...>     passes if the command succeeds
check()  { local d="$1"; shift; if "$@" >"$T/last.log" 2>&1; then c_ok "$d"; else c_fail "$d"; tail -5 "$T/last.log" | sed 's/^/        /'; fi; }
# refute "<description>" <command...>    passes if the command fails
refute() { local d="$1"; shift; if "$@" >"$T/last.log" 2>&1; then c_fail "$d (expected failure)"; tail -5 "$T/last.log" | sed 's/^/        /'; else c_ok "$d"; fi; }

# vwb [docker args...] -- [command...]   run the image with the common S3 config
vwb() {
  local args=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do args+=("$1"); shift; done
  shift
  docker run --rm --network "$NET" -u "$UG" \
    -v "$DATA:/data" -v "$KEYS:/keys:ro" \
    -e INSTANCE="$INST" -e S3_PROVIDER=Minio -e S3_ENDPOINT="http://$S3C:9000" -e S3_BUCKET="$BUCKET" \
    -e S3_ACCESS_KEY="$S3_KEY" -e S3_SECRET_KEY="$S3_SECRET" \
    "${args[@]}" "$IMAGE" "$@"
}

# direct S3 access for assertions: `s3 <rclone args>` or `ENTRY=sh s3 -c '...'` (remote is "s:")
s3() {
  docker run --rm --network "$NET" -u "$UG" -v "$T:/t" \
    -e RCLONE_CONFIG_S_TYPE=s3 -e RCLONE_CONFIG_S_PROVIDER=Minio -e RCLONE_CONFIG_S_ENDPOINT="http://$S3C:9000" \
    -e RCLONE_CONFIG_S_ACCESS_KEY_ID="$S3_KEY" -e RCLONE_CONFIG_S_SECRET_ACCESS_KEY="$S3_SECRET" \
    --entrypoint "${ENTRY:-rclone}" "$IMAGE" "$@"
}

remote_files()  { s3 lsf -q --files-only "s:$BUCKET/$INST" 2>/dev/null; }
latest_file()   { remote_files | grep '^vw-' | sort | tail -1; }
count_backups() { remote_files | grep -c '^vw-'; }
fresh_dir()     { mktemp -d "$T/dir.XXXXXX"; }

latest_ext_is() { local f; f="$(latest_file)"; [[ "$f" == *"$1" ]] && [[ "$f" != *"$1".* ]]; }

# restore latest into a fresh dir and verify contents, incl. the WAL-only rows
restore_ok() {
  local out users; out="$(fresh_dir)"
  vwb -v "$out:/restore" "$@" -- restore latest || return 1
  users="$(vwb -v "$out:/restore" -- sqlite3 /restore/db.sqlite3 'select count(*) from users')"
  [ "$users" = 5 ] || { echo "expected 5 users (incl. WAL-only rows), got $users"; return 1; }
  local f
  for f in attachments/abc/file.bin rsa_key.pem config.json db_20260515_152725.sqlite3; do
    [ -f "$out/$f" ] || { echo "missing file: $f"; return 1; }
  done
  for f in icon_cache tmp db.sqlite3-wal db.sqlite3-shm; do
    [ ! -e "$out/$f" ] || { echo "excluded file present: $f"; return 1; }
  done
}
restore_into_fresh() { vwb -v "$(fresh_dir):/restore" "$@" -- restore latest; }

encrypted_to() {
  local packets
  # shellcheck disable=SC2209  # ENTRY is a string, not a command
  packets="$(ENTRY=sh s3 -c 'rclone -q cat "s:$0/$1" >/tmp/f && h=$(mktemp -d) && gpg --batch --homedir "$h" --list-packets /tmp/f 2>&1; true' \
    "$BUCKET/$INST" "$(latest_file)")"
  grep -qE "(keyid|ID) $1" <<<"$packets"
}

prune_keeps()  { local n="$1"; shift; vwb "$@" -- prune && [ "$(count_backups)" -eq "$n" ]; }
dry_run_noop() { local n; n="$(count_backups)"; vwb -- prune --dry-run && [ "$(count_backups)" -eq "$n" ]; }

# ---------------------------------------------------------------------------
section "setup"
echo "  building image..."
docker build -q -t "$IMAGE" "$ROOT" >/dev/null || { echo "build failed"; exit 1; }
docker network create "$NET" >/dev/null
echo "  starting silo..."
docker run -d --name "$S3C" --network "$NET" -e MINIO_ROOT_USER="$S3_KEY" -e MINIO_ROOT_PASSWORD="$S3_SECRET" \
  "$SILO_IMAGE" server /data >/dev/null || { echo "could not start silo"; exit 1; }
for _ in $(seq 1 60); do
  docker exec "$S3C" mcli alias set s http://127.0.0.1:9000 "$S3_KEY" "$S3_SECRET" >/dev/null 2>&1 && break
  sleep 1
done
docker exec "$S3C" mcli mb -q "s/$BUCKET" >/dev/null || { echo "could not create bucket"; exit 1; }

# fake vaultwarden data dir
docker run --rm -u "$UG" -v "$DATA:/data" --entrypoint sh "$IMAGE" -c '
  set -e
  sqlite3 /data/db.sqlite3 "PRAGMA journal_mode=WAL; CREATE TABLE users(id); CREATE TABLE ciphers(id);
    INSERT INTO users VALUES (1),(2);
    WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM c WHERE x<500) INSERT INTO ciphers SELECT x FROM c;" >/dev/null
  mkdir -p /data/attachments/abc /data/sends /data/icon_cache /data/tmp
  echo secret >/data/attachments/abc/file.bin; echo rsa >/data/rsa_key.pem; echo "{}" >/data/config.json
  echo ico >/data/icon_cache/x.png; echo tmp >/data/tmp/t
  cp /data/db.sqlite3 /data/db_20260515_152725.sqlite3'
# open connection holding 3 more users ONLY in the WAL (like a running vaultwarden)
docker run -d --name "$WRITER" -u "$UG" -v "$DATA:/data" --entrypoint sh "$IMAGE" -c \
  '(echo "PRAGMA wal_autocheckpoint=0; INSERT INTO users VALUES (3),(4),(5);"; sleep 3600) | sqlite3 /data/db.sqlite3' >/dev/null

# keys: gpg (unprotected + passphrase-protected), age, passphrase file, garbage
docker run --rm -u "$UG" -v "$KEYS:/k" --entrypoint sh "$IMAGE" -c '
  set -e
  gen() { # $1 name, $2 key passphrase
    export GNUPGHOME="$(mktemp -d)"
    gpg --batch -q --pinentry-mode loopback --passphrase "$2" --quick-gen-key "$1 <$1@test>" ed25519 cert never
    fpr="$(gpg --list-keys --with-colons | awk -F: "/^fpr/{print \$10; exit}")"
    gpg --batch -q --pinentry-mode loopback --passphrase "$2" --quick-add-key "$fpr" cv25519 encr never
    gpg --armor --export >"/k/$1.asc"
    gpg --batch --pinentry-mode loopback --passphrase "$2" --armor --export-secret-keys >"/k/$1-secret.asc"
    gpgconf --kill all
  }
  gen gpg ""; gen gpgprot keypass
  age-keygen -o /k/age.key 2>/dev/null; age-keygen -y /k/age.key >/k/age.pub
  age-keygen -o /k/age2.key 2>/dev/null; age-keygen -y /k/age2.key >/k/age2.pub
  cp /k/age.pub /k/backup.pub
  printf "file-passphrase" >/k/pass.txt
  echo "not a key" >/k/garbage.txt' >"$T/keys.log" 2>&1 || { cat "$T/keys.log"; echo "key setup failed"; exit 1; }
[ -f "$ROOT/keys/backup.asc" ] && cp "$ROOT/keys/backup.asc" "$KEYS/real.asc"
[ -f "$ROOT/keys/backup.pub" ] && cp "$ROOT/keys/backup.pub" "$KEYS/real.pub"
AGE_PUB="$(cat "$KEYS/age.pub")"; AGE2_PUB="$(cat "$KEYS/age2.pub")"
sleep 1
check "fake data has rows only in WAL (db.sqlite3-wal exists)" test -s "$DATA/db.sqlite3-wal"

# ---------------------------------------------------------------------------
section "ENCRYPTION=none"
check  "backup"                              vwb -e ENCRYPTION=none -- backup
check  "file is .tar.gz"                     latest_ext_is .tar.gz
check  "restore (WAL rows, files, excludes)" restore_ok

# ---------------------------------------------------------------------------
section "ENCRYPTION=passphrase"
check  "backup (env passphrase)"             vwb -e ENCRYPTION=passphrase -e ENCRYPTION_PASSPHRASE=hunter2 -- backup
check  "file is .tar.gz.gpg"                 latest_ext_is .tar.gz.gpg
check  "restore with right passphrase"       restore_ok -e ENCRYPTION_PASSPHRASE=hunter2
refute "restore with wrong passphrase"       restore_into_fresh -e ENCRYPTION_PASSPHRASE=wrong
refute "restore without passphrase"          restore_into_fresh
check  "backup (passphrase file)"            vwb -e ENCRYPTION=passphrase -e ENCRYPTION_PASSPHRASE_FILE=/keys/pass.txt -- backup
check  "restore with passphrase file"        restore_ok -e ENCRYPTION_PASSPHRASE_FILE=/keys/pass.txt
refute "missing passphrase is rejected"      vwb -e ENCRYPTION=passphrase -- backup

# ---------------------------------------------------------------------------
section "ENCRYPTION=pubkey (gpg)"
check  "backup"                              vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY_FILE=/keys/gpg.asc -- backup
check  "file is .tar.gz.gpg"                 latest_ext_is .tar.gz.gpg
check  "restore with secret key"             restore_ok -e DECRYPTION_KEY_FILE=/keys/gpg-secret.asc
refute "restore without secret key"          restore_into_fresh
refute "restore with wrong secret key"       restore_into_fresh -e DECRYPTION_KEY_FILE=/keys/gpgprot-secret.asc -e ENCRYPTION_PASSPHRASE=keypass
check  "backup (passphrase-protected key)"   vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY_FILE=/keys/gpgprot.asc -- backup
check  "restore with protected key + passphrase" restore_ok -e DECRYPTION_KEY_FILE=/keys/gpgprot-secret.asc -e ENCRYPTION_PASSPHRASE=keypass
refute "restore with protected key, no passphrase" restore_into_fresh -e DECRYPTION_KEY_FILE=/keys/gpgprot-secret.asc

if [ -f "$KEYS/real.asc" ]; then
  section "ENCRYPTION=pubkey (keys/backup.asc)"
  check "backup"                             vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY_FILE=/keys/real.asc -- backup
  REAL_SUB="$(vwb -- sh -c 'h=$(mktemp -d); gpg --batch --homedir $h --show-keys --with-colons /keys/real.asc 2>/dev/null' \
    | awk -F: '$1=="sub" && $12 ~ /e/ {print $5}' | head -1)"
  if [ -n "$REAL_SUB" ]; then
    check "encrypted to its encryption subkey ($REAL_SUB)" encrypted_to "$REAL_SUB"
  fi
fi

# ---------------------------------------------------------------------------
section "ENCRYPTION=pubkey (age)"
check  "backup (inline ENCRYPTION_PUBKEY)"   vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY="$AGE_PUB" -- backup
check  "file is .tar.gz.age"                 latest_ext_is .tar.gz.age
check  "restore with age identity"           restore_ok -e DECRYPTION_KEY_FILE=/keys/age.key
refute "restore without identity"            restore_into_fresh
refute "restore with another age identity"   restore_into_fresh -e DECRYPTION_KEY_FILE=/keys/age2.key
check  "backup (two inline recipients)"      vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY=" $AGE_PUB , $AGE2_PUB " -- backup
check  "restore with first identity"         restore_ok -e DECRYPTION_KEY_FILE=/keys/age.key
check  "restore with second identity"        restore_ok -e DECRYPTION_KEY_FILE=/keys/age2.key
check  "backup (default file /keys/backup.pub)" vwb -e ENCRYPTION=pubkey -- backup
check  "restore"                             restore_ok -e DECRYPTION_KEY_FILE=/keys/age.key
check  "backup (ENCRYPTION_PUBKEY_FILE)"     vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY_FILE=/keys/age2.pub -- backup
check  "restore"                             restore_ok -e DECRYPTION_KEY_FILE=/keys/age2.key
refute "inline OpenPGP key is rejected"      vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY="$(cat "$KEYS/gpg.asc")" -- backup
refute "inline garbage is rejected"          vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY=nope -- backup
refute "invalid age key fails self-test"     vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY=age1invalid --
if [ -f "$KEYS/real.pub" ]; then
  check "backup with keys/backup.pub"        vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY_FILE=/keys/real.pub -- backup
fi

# ---------------------------------------------------------------------------
section "config validation"
refute "ENCRYPTION unset"                    vwb -- backup
refute "ENCRYPTION=bogus"                    vwb -e ENCRYPTION=bogus -- backup
refute "pubkey file missing"                 vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY_FILE=/keys/nope.asc -- backup
refute "pubkey file is garbage"              vwb -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY_FILE=/keys/garbage.txt -- backup
refute "invalid SCHEDULE (daemon)"           vwb -e ENCRYPTION=none -e SCHEDULE=nope --
refute "invalid INSTANCE"                    vwb -e ENCRYPTION=none -e INSTANCE='a/b' -- backup
refute "non-numeric KEEP_DAILY"              vwb -e ENCRYPTION=none -e KEEP_DAILY=x -- prune

# ---------------------------------------------------------------------------
section "failures never delete anything"
before="$(count_backups)"
refute "backup with wrong S3 secret"         vwb -e ENCRYPTION=none -e S3_SECRET_KEY=wrong -- backup
check  "no backups deleted ($before)"        test "$(count_backups)" -eq "$before"
refute "backup with no database"             vwb -v "$(fresh_dir):/data" -e ENCRYPTION=none -- backup
out="$(fresh_dir)"; echo x >"$out/existing"
refute "restore into non-empty dir"          vwb -v "$out:/restore" -- restore latest

# ---------------------------------------------------------------------------
section "retention (grandfather-father-son)"
# reset to 400 days of fake daily backups (mixed extensions) + a same-day duplicate
# + foreign files that must never be touched
s3 purge -q "s:$BUCKET/$INST"
mkdir -p "$T/fake/$INST" "$T/fake/other"
base="$(date -u -d '2026-12-05 03:30' +%s)"
exts=("" ".gpg" ".age")
for i in $(seq 1 400); do
  ts="$(date -u -d "@$((base - i * 86400))" +%Y%m%dT%H%M%SZ)"
  echo x >"$T/fake/$INST/vw-$INST-$ts.tar.gz${exts[$((i % 3))]}"
done
echo x >"$T/fake/$INST/vw-$INST-20261205T010000Z.tar.gz.gpg"
echo x >"$T/fake/$INST/vw-$INST-20261205T225055Z.tar.gz"
echo x >"$T/fake/$INST/notes.txt"
echo x >"$T/fake/other/vw-other-20200101T000000Z.tar.gz"
s3 copy -q --transfers 32 /t/fake "s:$BUCKET"

# which days survive is what matters; extensions are mixed on purpose
expected="20260731 20260831 20260930 20261031 20261115 20261122 20261129
20261130 20261201 20261202 20261203 20261204 20261205T225055Z"
kept_days() { remote_files | grep '^vw-' \
  | sed -E 's/^vw-test-([0-9]{8})T033000Z.*/\1/; s/^vw-test-(20261205T225055Z).*/\1/' | sort; }

check  "dry-run deletes nothing"             dry_run_noop
check  "prune (defaults 7/4/6)"              vwb -- prune
check  "kept exactly the expected 13 backups" diff <(kept_days) <(tr ' ' '\n' <<<"$expected" | sort)
check  "foreign file untouched"              grep -qx notes.txt <(remote_files)
check  "other instance untouched"            grep -q vw-other <(s3 lsf -q "s:$BUCKET/other")
check  "KEEP_DAILY=2 WEEKLY=0 MONTHLY=0 keeps 2" prune_keeps 2 -e KEEP_DAILY=2 -e KEEP_WEEKLY=0 -e KEEP_MONTHLY=0
check  "all zero still keeps the newest"     prune_keeps 1 -e KEEP_DAILY=0 -e KEEP_WEEKLY=0 -e KEEP_MONTHLY=0
check  "list shows the newest"               grep -q 20261205T225055Z <(vwb -- list)

# ---------------------------------------------------------------------------
section "daemon mode"
docker run -d --name "$DAEMON" --network "$NET" -u "$UG" -v "$DATA:/data" -v "$KEYS:/keys:ro" \
  -e INSTANCE="$INST" -e S3_PROVIDER=Minio -e S3_ENDPOINT="http://$S3C:9000" -e S3_BUCKET="$BUCKET" \
  -e S3_ACCESS_KEY="$S3_KEY" -e S3_SECRET_KEY="$S3_SECRET" \
  -e ENCRYPTION=pubkey -e ENCRYPTION_PUBKEY="$AGE_PUB" \
  -e RUN_ON_START=true -e SCHEDULE='*/2 * * * * * *' "$IMAGE" >/dev/null
for _ in $(seq 1 30); do [ "$(docker logs "$DAEMON" 2>&1 | grep -c '\] done')" -ge 2 ] && break; sleep 1; done
logs="$(docker logs "$DAEMON" 2>&1)"
check  "logs encryption mode at startup"     grep -q 'encryption: age, recipients: age1' <<<"$logs"
check  "RUN_ON_START + scheduled run both succeeded" test "$(grep -c '\] done' <<<"$logs")" -ge 2
refute "no errors in logs"                   grep -qiE 'error|failed' <<<"$logs"
docker rm -f "$DAEMON" >/dev/null

# ---------------------------------------------------------------------------
printf '\n\033[1m%d passed, %d failed\033[0m\n' "$PASS" "$FAIL"
for f in "${FAILED[@]}"; do printf '  - %s\n' "$f"; done
[ "$FAIL" -eq 0 ]
