#!/bin/sh
# No args  -> validate config, (optionally) back up once, then run on SCHEDULE.
# With args -> run that command instead (backup | prune | list | restore | sh ...).
. /usr/local/bin/vwb-common.sh

if [ "$#" -gt 0 ]; then
  exec "$@"
fi

SCHEDULE="${SCHEDULE:-30 3 * * *}"
RUN_ON_START="${RUN_ON_START:-false}"

# fail fast on bad config instead of at 03:30
setup_encryption
check_int KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY KEEP_YEARLY
setup_remote
check_heartbeat_url
[ -d "$DATA_DIR" ] || die "DATA_DIR $DATA_DIR does not exist (mount the vaultwarden data dir there)"

# encryption self-test, so a broken key/passphrase setup fails at startup
_t="$(mktemp -d "$WORK_ROOT/vwt.XXXXXX")"
echo test >"$_t/in"
encrypt_file "$_t/in" "$_t/out" "$_t" || { gpg_cleanup "$_t"; die "encryption self-test failed"; }
gpg_cleanup "$_t"

CRONTAB="$WORK_ROOT/vw-backup.crontab"
printf '%s /usr/local/bin/backup\n' "$SCHEDULE" >"$CRONTAB"
supercronic -test "$CRONTAB" >/dev/null 2>&1 || die "invalid SCHEDULE: '$SCHEDULE'"

log "instance=$INSTANCE remote=$REMOTE schedule='$SCHEDULE' TZ=$TZ"
log "encryption: $(describe_encryption)"
log "monitoring: $(describe_heartbeat)"
log "retention daily=$KEEP_DAILY weekly=$KEEP_WEEKLY monthly=$KEEP_MONTHLY yearly=$KEEP_YEARLY"

if [ "$RUN_ON_START" = "true" ]; then
  /usr/local/bin/backup || log "initial backup FAILED"
fi

exec supercronic -no-reap -passthrough-logs "$CRONTAB"
