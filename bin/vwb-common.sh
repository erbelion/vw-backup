# shellcheck shell=sh
# Shared helpers & config for vw-backup scripts. Sourced, not executed.

set -eu

log() { printf '[%s] [vw-backup] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

require() {
  for _v in "$@"; do
    eval "_val=\${$_v:-}"
    [ -n "$_val" ] || die "missing required env var: $_v"
  done
}

# ---- config -----------------------------------------------------------------

DATA_DIR="${DATA_DIR:-/data}"
WORK_ROOT="${WORK_ROOT:-/tmp}"
BACKUP_EXCLUDE="${BACKUP_EXCLUDE-icon_cache tmp}"

KEEP_DAILY="${KEEP_DAILY:-7}"
KEEP_WEEKLY="${KEEP_WEEKLY:-4}"
KEEP_MONTHLY="${KEEP_MONTHLY:-6}"
KEEP_YEARLY="${KEEP_YEARLY:-0}"

INSTANCE="${INSTANCE:-vaultwarden}"
S3_PROVIDER="${S3_PROVIDER:-Other}"
S3_PREFIX="${S3_PREFIX:-}"

check_instance() {
  case "$INSTANCE" in
    *[!A-Za-z0-9._-]*) die "INSTANCE may only contain A-Z a-z 0-9 . _ -" ;;
  esac
}

check_int() {
  for _v in "$@"; do
    eval "_val=\${$_v}"
    case "$_val" in ''|*[!0-9]*) die "$_v must be a non-negative integer, got '$_val'" ;; esac
  done
}

# ---- remote -----------------------------------------------------------------

# Configure rclone remote "vwb" purely via env (no config file, no secrets on argv).
setup_remote() {
  require S3_ENDPOINT S3_BUCKET S3_ACCESS_KEY S3_SECRET_KEY
  check_instance
  export RCLONE_CONFIG_VWB_TYPE=s3
  export RCLONE_CONFIG_VWB_PROVIDER="$S3_PROVIDER"
  export RCLONE_CONFIG_VWB_ENDPOINT="$S3_ENDPOINT"
  export RCLONE_CONFIG_VWB_ACCESS_KEY_ID="$S3_ACCESS_KEY"
  export RCLONE_CONFIG_VWB_SECRET_ACCESS_KEY="$S3_SECRET_KEY"
  export RCLONE_CONFIG_VWB_ACL=private
  export RCLONE_CONFIG_VWB_NO_CHECK_BUCKET=true
  if [ -n "${S3_REGION:-}" ]; then export RCLONE_CONFIG_VWB_REGION="$S3_REGION"; fi

  _prefix="${S3_PREFIX#/}"; _prefix="${_prefix%/}"
  if [ -n "$_prefix" ]; then
    REMOTE="vwb:${S3_BUCKET}/${_prefix}/${INSTANCE}"
  else
    REMOTE="vwb:${S3_BUCKET}/${INSTANCE}"
  fi
  export REMOTE
}

rc() { rclone --config "$RCLONE_CONFIG" -q "$@"; }

# Backup object names: vw-<instance>-YYYYMMDDTHHMMSSZ.tar.gz[.gpg|.age]
backup_name() { printf 'vw-%s-%s.tar.gz%s' "$INSTANCE" "$1" "$2"; }

backup_regex() { printf '^vw-%s-[0-9]{8}T[0-9]{6}Z\\.tar\\.gz(\\.gpg|\\.age)?$' "$(printf '%s' "$INSTANCE" | sed 's/\./\\./g')"; }

# List only our own backup files (exact pattern), newest first.
list_backups() {
  rc lsf --files-only "$REMOTE" 2>/dev/null | grep -E "$(backup_regex)" | sort -r || true
}

# Extract timestamp YYYYMMDDTHHMMSSZ (16 chars) from a backup name.
name_ts() { _n="${1#"vw-${INSTANCE}-"}"; printf '%.16s' "$_n"; }

# ---- encryption -------------------------------------------------------------
#
# ENCRYPTION=pubkey      (recommended) encrypt to public key(s); nothing on the server can decrypt.
#                        Either inline:  ENCRYPTION_PUBKEY="age1...[,age1...]"   (age / ssh keys)
#                        or a file:      ENCRYPTION_PUBKEY_FILE=/keys/backup.pub (default path)
#                        File type is auto-detected:
#                          age1... / ssh-ed25519 / ssh-rsa lines  -> age  -> .tar.gz.age
#                          OpenPGP key (armored or binary)        -> gpg  -> .tar.gz.gpg
# ENCRYPTION=passphrase  gpg symmetric AES256, passphrase from
#                        ENCRYPTION_PASSPHRASE or ENCRYPTION_PASSPHRASE_FILE  -> .tar.gz.gpg
# ENCRYPTION=none        plain .tar.gz (not recommended)

ENCRYPTION_PUBKEY_FILE="${ENCRYPTION_PUBKEY_FILE:-/keys/backup.pub}"

# Sets ENC_KIND (none|gpg-sym|gpg-pub|age) and ENC_EXT. Validates config.
setup_encryption() {
  require ENCRYPTION
  case "$ENCRYPTION" in
    none)
      ENC_KIND=none; ENC_EXT="" ;;
    passphrase)
      if [ -n "${ENCRYPTION_PASSPHRASE_FILE:-}" ]; then
        [ -r "$ENCRYPTION_PASSPHRASE_FILE" ] || die "cannot read ENCRYPTION_PASSPHRASE_FILE: $ENCRYPTION_PASSPHRASE_FILE"
        [ -s "$ENCRYPTION_PASSPHRASE_FILE" ] || die "ENCRYPTION_PASSPHRASE_FILE is empty"
      else
        require ENCRYPTION_PASSPHRASE
      fi
      ENC_KIND=gpg-sym; ENC_EXT=".gpg" ;;
    pubkey)
      if [ -n "${ENCRYPTION_PUBKEY:-}" ]; then
        # inline recipients (comma or newline separated) -> recipients file
        ENCRYPTION_PUBKEY_FILE="$WORK_ROOT/vw-backup.recipients"
        printf '%s\n' "$ENCRYPTION_PUBKEY" | tr ',' '\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' \
          >"$ENCRYPTION_PUBKEY_FILE" || true
        grep -qE '^(age1|ssh-(ed25519|rsa) )' "$ENCRYPTION_PUBKEY_FILE" \
          || die "ENCRYPTION_PUBKEY must contain age (age1...) or ssh public keys; use ENCRYPTION_PUBKEY_FILE for OpenPGP"
        export ENCRYPTION_PUBKEY_FILE
      fi
      [ -r "$ENCRYPTION_PUBKEY_FILE" ] || die "cannot read ENCRYPTION_PUBKEY_FILE: $ENCRYPTION_PUBKEY_FILE (mount your public key there or set ENCRYPTION_PUBKEY)"
      if grep -qE '^(age1|ssh-(ed25519|rsa) )' "$ENCRYPTION_PUBKEY_FILE"; then
        ENC_KIND=age; ENC_EXT=".age"
      else
        _h="$(mktemp -d "$WORK_ROOT/vwg.XXXXXX")"
        if gpg --batch --homedir "$_h" --show-keys --with-colons "$ENCRYPTION_PUBKEY_FILE" 2>/dev/null | grep -q '^pub:'; then
          ENC_KIND=gpg-pub; ENC_EXT=".gpg"
        fi
        gpg_cleanup "$_h"
        [ -n "${ENC_KIND:-}" ] || die "ENCRYPTION_PUBKEY_FILE is neither an OpenPGP public key nor age/ssh recipients"
      fi ;;
    *)
      die "ENCRYPTION must be one of: none, passphrase, pubkey (got '$ENCRYPTION')" ;;
  esac
  export ENC_KIND ENC_EXT
}

describe_encryption() {
  case "$ENC_KIND" in
    none)    echo "NONE (backups are NOT encrypted)" ;;
    gpg-sym) echo "gpg symmetric AES256 (passphrase)" ;;
    gpg-pub) echo "gpg public key $(gpg_key_ids)" ;;
    age)     echo "age, recipients: $(grep -E '^(age1|ssh-)' "$ENCRYPTION_PUBKEY_FILE" | awk '{ k = ($1 ~ /^ssh-/) ? $1 " " substr($2, length($2) - 7) : substr($1, 1, 12) "..." substr($1, length($1) - 5); printf "%s%s", sep, k; sep = ", " }')" ;;
  esac
}

gpg_key_ids() {
  _h="$(mktemp -d "$WORK_ROOT/vwg.XXXXXX")"
  gpg --batch --homedir "$_h" --show-keys --with-colons "$ENCRYPTION_PUBKEY_FILE" 2>/dev/null \
    | awk -F: '$1=="pub"{printf "%s ", $5} $1=="uid"{printf "<%s> ", $10}'
  gpg_cleanup "$_h"
}

gpg_cleanup() {
  gpgconf --homedir "$1" --kill all >/dev/null 2>&1 || true
  rm -rf "$1"
}

# Writes the passphrase into a 0600 file inside $1, prints its path.
passphrase_file() {
  if [ -n "${ENCRYPTION_PASSPHRASE_FILE:-}" ]; then
    printf '%s' "$ENCRYPTION_PASSPHRASE_FILE"
  else
    (umask 077; printf '%s' "$ENCRYPTION_PASSPHRASE" >"$1/.pass")
    printf '%s' "$1/.pass"
  fi
}

# encrypt_file <in> <out> <scratch-dir>
encrypt_file() {
  _in="$1"; _out="$2"; _tmp="$3"
  case "$ENC_KIND" in
    none)
      cp "$_in" "$_out" ;;
    gpg-sym)
      _h="$_tmp/gnupg"; mkdir -m 700 "$_h"
      gpg --batch --yes --quiet --homedir "$_h" --pinentry-mode loopback \
        --passphrase-file "$(passphrase_file "$_tmp")" \
        --symmetric --cipher-algo AES256 --s2k-digest-algo SHA512 \
        --s2k-mode 3 --s2k-count 65011712 --compress-algo none \
        -o "$_out" "$_in"
      gpg_cleanup "$_h"; rm -f "$_tmp/.pass" ;;
    gpg-pub)
      _h="$_tmp/gnupg"; mkdir -m 700 "$_h"
      gpg --batch --yes --quiet --homedir "$_h" --trust-model always \
        --recipient-file "$ENCRYPTION_PUBKEY_FILE" --compress-algo none \
        --encrypt -o "$_out" "$_in"
      gpg_cleanup "$_h" ;;
    age)
      age -R "$ENCRYPTION_PUBKEY_FILE" -o "$_out" "$_in" ;;
  esac
}

# ---- monitoring ---------------------------------------------------------------
#
# HEARTBEAT_URL (optional) receives a heartbeat after every backup run. The service is detected from the URL:
#   .../api/push/<token>          Uptime Kuma push monitor: ?status=up|down&msg=...&ping=<ms>
#                                 (any query string copied from Kuma is replaced)
#   hc-ping.com/..., .../ping/... Healthchecks.io (or self-hosted): GET <url>/start,
#                                 then POST <url> or <url>/fail with the end of the log as body
#   .../api/v1/heartbeat/...      Better Stack: POST <url> or <url>/fail with the log
#   anything else                 generic heartbeat: GET <url> on success only; a failed or
#                                 missing backup is noticed by the missing heartbeat
# A failing heartbeat only logs a warning; it never fails the backup.

HEARTBEAT_URL="${HEARTBEAT_URL:-}"

heartbeat_kind() {
  case "$HEARTBEAT_URL" in
    '') echo none ;;
    */api/push/*) echo uptime-kuma ;;
    *://hc-ping.com/*|*/ping/*) echo healthchecks ;;
    */api/v1/heartbeat/*) echo betterstack ;;
    *) echo generic ;;
  esac
}

check_heartbeat_url() {
  case "$HEARTBEAT_URL" in
    ''|http://*|https://*) ;;
    *) die "HEARTBEAT_URL must start with http:// or https://" ;;
  esac
}

# shows only the host, the rest of the URL is a secret token
describe_heartbeat() {
  if [ -z "$HEARTBEAT_URL" ]; then echo "disabled (set HEARTBEAT_URL to get alerts)"; return; fi
  echo "$(heartbeat_kind) at $(printf '%s' "$HEARTBEAT_URL" | sed -E 's#^[a-zA-Z]+://([^/?]+).*#\1#')"
}

# percent-encode everything except A-Z a-z 0-9 - . _ ~
urlencode() {
  printf '%s' "$1" | od -An -v -tx1 | awk '
    BEGIN { s = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
            for (i = 32; i < 127; i++) { c = sprintf("%c", i); if (index(s, c)) keep[sprintf("%02x", i)] = c } }
    { for (i = 1; i <= NF; i++) printf "%s", (($i in keep) ? keep[$i] : "%" toupper($i)) }'
}

# send_heartbeat start|success|fail "<message>" [<log file>] [<duration ms>]
send_heartbeat() {
  [ -n "$HEARTBEAT_URL" ] || return 0
  _path="${HEARTBEAT_URL%%\?*}"; _path="${_path%/}"
  _query=""; case "$HEARTBEAT_URL" in *\?*) _query="?${HEARTBEAT_URL#*\?}" ;; esac
  _url=""; _post=false
  case "$(heartbeat_kind):$1" in
    uptime-kuma:start|betterstack:start|generic:start|generic:fail) return 0 ;;
    uptime-kuma:success) _url="$_path?status=up&msg=$(urlencode "$2")&ping=${4:-}" ;;
    uptime-kuma:fail)    _url="$_path?status=down&msg=$(urlencode "$2")&ping=${4:-}" ;;
    healthchecks:start)  _url="$_path/start$_query" ;;
    *:success)           _url="$HEARTBEAT_URL"; [ "$(heartbeat_kind)" = generic ] || _post=true ;;
    *:fail)              _url="$_path/fail$_query"; _post=true ;;
  esac
  _body=""
  if [ "$_post" = true ]; then
    _body="$(mktemp "$WORK_ROOT/vwp.XXXXXX")"
    { printf '%s\n\n' "$2"; [ -n "${3:-}" ] && tail -n 100 "$3"; } >"$_body" 2>/dev/null || true
  fi
  _ok=false
  for _try in 1 2 3; do
    if [ -n "$_body" ]; then
      wget -q -T 10 -O /dev/null --post-file "$_body" "$_url" 2>/dev/null && { _ok=true; break; }
    else
      wget -q -T 10 -O /dev/null "$_url" 2>/dev/null && { _ok=true; break; }
    fi
    [ "$_try" -lt 3 ] && sleep 3
  done
  [ -n "$_body" ] && rm -f "$_body"
  [ "$_ok" = true ] || log "WARNING: heartbeat ($1) to $(describe_heartbeat) failed"
  return 0
}

# run_monitored <command...>: run it with output captured, then report success/failure
run_monitored() {
  check_heartbeat_url
  _log="$(mktemp "$WORK_ROOT/vwl.XXXXXX")"
  _t0="$(date +%s)"
  send_heartbeat start "backup started"
  { VWB_INNER=1 "$@" 2>&1 && echo 0 >"$_log.rc" || echo "$?" >"$_log.rc"; } | tee "$_log" >&2
  _rc="$(cat "$_log.rc" 2>/dev/null || echo 1)"
  _ms=$(( ($(date +%s) - _t0) * 1000 ))
  if [ "$_rc" = 0 ]; then
    _msg="$(grep -o 'uploaded .*' "$_log" | tail -n 1 || true)"
    send_heartbeat success "OK${_msg:+: ${_msg#uploaded }}" "$_log" "$_ms"
  else
    _msg="$(grep 'ERROR: ' "$_log" | tail -n 1 | sed 's/.*ERROR: //' || true)"
    send_heartbeat fail "${_msg:-backup failed with exit code $_rc}" "$_log" "$_ms"
  fi
  rm -f "$_log" "$_log.rc"
  return "$_rc"
}
