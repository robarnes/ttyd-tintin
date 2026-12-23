#!/bin/bash
# Weekly rebuild/smoke-test/redeploy of tintin-web, run by tintin-patch.timer.
# Pulls the repo, rebuilds the image with a fresh base-image layer, smoke-tests
# the candidate standalone before touching the live container, and skips the
# swap (up to MAX_SKIPS times in a row) while a player session is active.
set -euo pipefail

REPO_DIR="${REPO_DIR:-/opt/tintin-web}"
LOG_FILE="${LOG_FILE:-$REPO_DIR/logs/patch.log}"
STATE_DIR="${STATE_DIR:-/var/lib/tintin-patch}"
SKIP_COUNT_FILE="$STATE_DIR/skip_count"
MAX_SKIPS=3
SMOKE_PORT=18080

mkdir -p "$STATE_DIR" "$(dirname "$LOG_FILE")"

log() {
    echo "$(date -Iseconds) $1" | tee -a "$LOG_FILE"
}

cd "$REPO_DIR"
log "PULL: fetching latest repo state"
git pull --ff-only >> "$LOG_FILE" 2>&1

skips=$(cat "$SKIP_COUNT_FILE" 2>/dev/null || echo 0)
active=$(docker compose exec -T tintin pgrep -f 'tt\+\+' 2>/dev/null | wc -l) || active=0

if [ "$active" -gt 0 ] && [ "$skips" -lt "$MAX_SKIPS" ]; then
    skips=$((skips + 1))
    echo "$skips" > "$SKIP_COUNT_FILE"
    log "SKIP: $active active session(s), skip $skips/$MAX_SKIPS"
    exit 0
fi
echo 0 > "$SKIP_COUNT_FILE"

# Tag the current (good, running) image as "previous" BEFORE building, since the
# build below overwrites the "latest" tag with the new candidate.
docker tag tintin-web:latest tintin-web:previous 2>/dev/null || true

log "BUILD: rebuilding image with --pull"
if ! docker compose build --pull tintin >> "$LOG_FILE" 2>&1; then
    log "FAIL: build failed, leaving running container untouched"
    exit 1
fi

log "SMOKE: starting candidate standalone on port $SMOKE_PORT"
# No command override here: this must run the image's real CMD so the smoke
# test actually exercises the real startup path, not a stand-in command.
CID=$(docker run -d --rm -p "$SMOKE_PORT:80" tintin-web:latest)
sleep 3
if curl -fs "http://127.0.0.1:$SMOKE_PORT/" > /dev/null; then
    log "SMOKE: passed"
    docker stop "$CID" >/dev/null 2>&1 || true
else
    log "FAIL: smoke test failed, discarding candidate, leaving running container untouched"
    docker stop "$CID" >/dev/null 2>&1 || true
    docker tag tintin-web:previous tintin-web:latest 2>/dev/null || true
    exit 1
fi

log "DEPLOY: swapping in the new image"
docker compose up -d --no-deps tintin >> "$LOG_FILE" 2>&1

log "DONE: patch-and-redeploy completed successfully"
