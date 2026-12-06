# alpine:3.23 pinned by digest — bump deliberately
FROM alpine:3.23@sha256:469c9ea410b9215eaee7976ba6c0639039b444be8e5d638f7abbada189971eb2

RUN apk add --no-cache \
      age \
      ca-certificates \
      gpg \
      gpg-agent \
      gpgconf \
      rclone \
      sqlite \
      supercronic \
      tar \
      tini \
      tzdata

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY bin/ /usr/local/bin/
RUN chmod 0755 /usr/local/bin/entrypoint.sh /usr/local/bin/backup /usr/local/bin/prune \
      /usr/local/bin/list /usr/local/bin/restore \
 && chmod 0644 /usr/local/bin/vwb-common.sh

# Container is meant to run as the same uid:gid as vaultwarden (e.g. user: 1000:1000),
# so HOME / caches must point somewhere writable for any uid.
ENV HOME=/tmp \
    XDG_CACHE_HOME=/tmp/.cache \
    RCLONE_CONFIG=/tmp/rclone.conf \
    TZ=UTC \
    DATA_DIR=/data

# tini as PID 1 reaps zombies, so supercronic can run without its own (~10 MB) reaper process
ENTRYPOINT ["/sbin/tini", "--", "/usr/local/bin/entrypoint.sh"]
