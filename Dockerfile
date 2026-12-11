FROM alpine:3.25

# required environment variables
#   AWS_ACCESS_KEY_ID
#   AWS_SECRET_ACCESS_KEY
#   RESTIC_REPOSITORY_<directory>
#   RESTIC_PASSWORD_<directory>

# optional environment variables
#   PUSH_URL
#   RESTIC_EXCLUDE
#   RESTIC_EXCLUDE_<directory>
#   RESTIC_KEEP_WITHIN_<directory>
#   RESTIC_KEEP_WITHIN_HOURLY_<directory>
#   RESTIC_KEEP_WITHIN_DAILY_<directory>

ENV HEALTH_TIMEOUT=5 \
    HEALTH_FLAG=.health \
    HEALTH_ERRORS=.health_errors \
    IDEMPOTENCE_FLAG=.restic_repo \
    INTERVAL=-1 \
    RESTIC_KEEP_WITHIN=1d \
    RESTIC_KEEP_WITHIN_HOURLY=7d \
    RESTIC_KEEP_WITHIN_DAILY=90d \
    RESTIC_COMPRESSION=max

RUN set -x \
 && apk upgrade --no-cache \
 && apk add --no-cache \
    ca-certificates \
    curl \
    jq \
    restic \
    tini

COPY scripts /usr/local/bin/

WORKDIR /data

ENTRYPOINT ["/sbin/tini", "--"]

CMD ["run-root.sh"]

HEALTHCHECK --interval=30s --timeout=1s --retries=9 CMD run-health.sh || exit 1
