#!/usr/bin/env bash
# Upgrade the Bank of the Family database from the Postgres 16 volume to Postgres 19.
#
# A Postgres major-version data directory can't simply be opened by a newer server, so this does a
# dump/restore:
#   1. stops the app and db containers (no writes during the upgrade)
#   2. starts a throwaway postgres:16 container on the OLD volume and takes a pg_dump of `botf`
#   3. starts the (new, Postgres 19) `db` service on its NEW empty volume and restores the dump
#   4. checks row counts and balance totals match, then starts the app again
#
# The old volume is never modified, so rolling back is just pointing compose back at it
# (see docs/deploy.md section 6.1).
#
# Usage (from the repository root, with the updated deploy/docker-compose.yml checked out):
#   deploy/upgrade-postgres.sh
#
# Env overrides:
#   COMPOSE_FILE_PATH  compose file (default: deploy/docker-compose.yml)
#   OLD_VOLUME         Postgres 16 volume (default: <compose project>_botf-pgdata)
#   BACKUP_DIR         where the dump is written (default: backups)
#   OLD_IMAGE          image that can read the old volume (default: postgres:16-alpine)
set -euo pipefail

COMPOSE_FILE_PATH="${COMPOSE_FILE_PATH:-deploy/docker-compose.yml}"
BACKUP_DIR="${BACKUP_DIR:-backups}"
OLD_IMAGE="${OLD_IMAGE:-postgres:16-alpine}"
DB_USER=botf
DB_NAME=botf
TMP_CONTAINER="botf-pg16-upgrade-$$"

compose() { docker compose -f "$COMPOSE_FILE_PATH" "$@"; }
log() { printf '\n==> %s\n' "$*"; }
die() {
  printf '\nERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() { docker rm -f "$TMP_CONTAINER" >/dev/null 2>&1 || true; }
trap cleanup EXIT

wait_ready() { # $1 = command prefix that runs inside the container
  for _ in $(seq 1 60); do
    if "$@" pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; then return 0; fi
    sleep 1
  done
  die "Postgres did not become ready in 60s"
}

# Row counts plus ledger totals. Matching before/after means the ledger came across intact.
STATS_SQL="SELECT
  (SELECT count(*) FROM accounts) AS accounts,
  (SELECT count(*) FROM transactions) AS transactions,
  (SELECT count(*) FROM users) AS users,
  (SELECT coalesce(sum(balance_minor), 0) FROM accounts) AS balance_total,
  (SELECT coalesce(sum(amount_minor), 0) FROM transactions) AS ledger_total;"

[ -f "$COMPOSE_FILE_PATH" ] || die "compose file not found: $COMPOSE_FILE_PATH (run from the repo root)"
compose config --images | grep -q 'postgres:19' ||
  die "$COMPOSE_FILE_PATH doesn't use postgres:19 yet; pull the updated repo first"

PROJECT="$(compose config --format json | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])' 2>/dev/null ||
  compose config | sed -n 's/^name: //p' | head -n1)"
[ -n "$PROJECT" ] || die "couldn't work out the compose project name"
OLD_VOLUME="${OLD_VOLUME:-${PROJECT}_botf-pgdata}"
NEW_VOLUME="${PROJECT}_botf-pgdata19"

docker volume inspect "$OLD_VOLUME" >/dev/null 2>&1 ||
  die "old volume '$OLD_VOLUME' not found (set OLD_VOLUME=...; 'docker volume ls' lists them)"
if docker volume inspect "$NEW_VOLUME" >/dev/null 2>&1; then
  die "new volume '$NEW_VOLUME' already exists. If it's a failed earlier attempt, remove it with
  docker compose -f $COMPOSE_FILE_PATH down && docker volume rm $NEW_VOLUME
and re-run. (The old volume '$OLD_VOLUME' is untouched.)"
fi

log "Stopping app and db"
compose stop app db

log "Starting $OLD_IMAGE on $OLD_VOLUME (read-only use)"
docker run -d --name "$TMP_CONTAINER" -v "$OLD_VOLUME:/var/lib/postgresql/data" "$OLD_IMAGE" >/dev/null
wait_ready docker exec "$TMP_CONTAINER"

mkdir -p "$BACKUP_DIR"
DUMP="$BACKUP_DIR/botf-pg16-$(date +%Y%m%d-%H%M%S).dump"
log "Dumping $DB_NAME to $DUMP"
docker exec "$TMP_CONTAINER" pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc >"$DUMP"
[ -s "$DUMP" ] || die "dump is empty: $DUMP"
BEFORE="$(docker exec "$TMP_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -At -c "$STATS_SQL")"
echo "before: $BEFORE  (accounts|transactions|users|balance_total|ledger_total)"
docker rm -f "$TMP_CONTAINER" >/dev/null

log "Starting Postgres 19 on new volume $NEW_VOLUME"
compose up -d db
wait_ready compose exec -T db

log "Restoring dump"
compose exec -T db pg_restore -U "$DB_USER" -d "$DB_NAME" --no-owner --exit-on-error <"$DUMP"
compose exec -T db psql -U "$DB_USER" -d "$DB_NAME" -q -c 'ANALYZE;'

AFTER="$(compose exec -T db psql -U "$DB_USER" -d "$DB_NAME" -At -c "$STATS_SQL")"
echo "after:  $AFTER"
[ "$BEFORE" = "$AFTER" ] || die "row counts or totals differ, NOT starting the app.
Investigate, or roll back as described in docs/deploy.md section 6.1."

log "Starting app"
compose up -d app

cat <<EOF

Done. Postgres 19 is running on volume '$NEW_VOLUME'.
  Dump kept at:   $DUMP
  Old volume:     $OLD_VOLUME (untouched, your rollback copy)

Once you're happy everything works, remove the old volume:
  docker volume rm $OLD_VOLUME
EOF
