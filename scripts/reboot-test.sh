#!/bin/bash
# reboot-test.sh - Verify stack health after reboot/shutdown/start
#
# Checks that all services came back up correctly:
# - Primary media mount (local SSD) is accessible
# - All containers are running
# - Each service responds to health checks (via Docker healthcheck status)
# - SQLite databases are accessible
# - Cron is scheduling jobs
#
# Run on the HOST after a reboot:
#   ./scripts/reboot-test.sh
#   ./scripts/reboot-test.sh --wait 90   (wait 90s for services to start, default 60)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WAIT_SECS=60
PASSED=0
FAILED=0
WARNED=0

for arg in "$@"; do
    case "$arg" in
        --wait)  shift; WAIT_SECS="${1:-60}" ;;
        [0-9]*) WAIT_SECS="$arg" ;;
    esac
done

# Colors
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
NC='\033[0m'

pass() {
    echo -e "  ${GREEN}PASS${NC}  $*"
    PASSED=$((PASSED + 1))
}

fail() {
    echo -e "  ${RED}FAIL${NC}  $*"
    FAILED=$((FAILED + 1))
}

warn_check() {
    echo -e "  ${YELLOW}WARN${NC}  $*"
    WARNED=$((WARNED + 1))
}

# Load .env
if [ -f "$PROJECT_DIR/.env" ]; then
    set -a
    source "$PROJECT_DIR/.env"
    set +a
else
    echo "WARNING: .env not found at $PROJECT_DIR/.env"
fi

MEDIA_ROOT="${MEDIA_ROOT:-/mnt/mediaserver-ssd}"
SERVER_IP="${SERVER_IP:-127.0.0.1}"

echo "=== Reboot Health Check ==="
echo "Waiting ${WAIT_SECS}s for services to start..."
sleep "$WAIT_SECS"
echo ""

# --- 1. Primary media mount (SSD) ---

echo "[Primary Media Mount (SSD)]"
if mountpoint -q "$MEDIA_ROOT" 2>/dev/null; then
    pass "Primary media mount mounted at $MEDIA_ROOT"
    if ls "$MEDIA_ROOT/media" >/dev/null 2>&1; then
        pass "Primary media mount is readable"
    else
        fail "Primary media mount mounted but not readable"
    fi
else
    fail "Primary media mount not mounted at $MEDIA_ROOT"
fi
echo ""

# --- 2. Docker ---

echo "[Docker]"
if docker info >/dev/null 2>&1; then
    pass "Docker daemon is running"
else
    fail "Docker daemon is not running"
    echo ""
    echo "Cannot continue without Docker. Exiting."
    exit 1
fi
echo ""

# --- 3. Container status ---

echo "[Containers]"
EXPECTED_CONTAINERS="jellyfin transmission sonarr radarr prowlarr bazarr lidarr navidrome audiobookshelf pinchflat-ngx seerr caddy duckdns statuspage cron ebook-pipeline"

for container in $EXPECTED_CONTAINERS; do
    # `status=$(cmd) || status=fallback`, NOT `status=$(cmd || echo fallback)`:
    # the latter merges stdout from BOTH commands into one capture, so any
    # stray bytes docker inspect writes to stdout before failing (some
    # versions emit a leading blank line ahead of a template-parsing error)
    # get prepended to the fallback text instead of being discarded.
    status=$(docker inspect --format='{{.State.Status}}' "$container" 2>/dev/null) || status="not found"
    if [ "$status" = "running" ]; then
        pass "$container"
    else
        fail "$container ($status)"
    fi
done
echo ""

# --- 4. Service health checks (via Docker healthcheck status) ---

echo "[Service Health]"

check_docker_health() {
    local name="$1"
    local container="$2"
    local health
    # See the container-status loop above for why the fallback must be
    # outside the command substitution: `.State.Health.Status` on a
    # container with no healthcheck is a nil-pointer template error, and
    # some Docker versions write a stray leading blank line to stdout
    # before that error - merged into a `$(cmd || echo x)` capture, that
    # blank line makes $health become "\nno healthcheck" instead of the
    # clean "no healthcheck" string, so it fails the elif's exact match
    # below and this and ebook-pipeline's checks land in the `else fail`
    # branch on every run.
    health=$(docker inspect --format='{{.State.Health.Status}}' "$container" 2>/dev/null) || health="no healthcheck"
    if [ "$health" = "healthy" ]; then
        pass "$name ($container)"
    elif [ "$health" = "no healthcheck" ]; then
        # Container has no healthcheck defined — check if running
        local status
        status=$(docker inspect --format='{{.State.Status}}' "$container" 2>/dev/null) || status="not found"
        if [ "$status" = "running" ]; then
            warn_check "$name ($container) — running but no healthcheck defined"
        else
            fail "$name ($container) — $status"
        fi
    else
        fail "$name ($container) — $health"
    fi
}

check_docker_health "Jellyfin"       "jellyfin"
check_docker_health "Sonarr"         "sonarr"
check_docker_health "Radarr"         "radarr"
check_docker_health "Prowlarr"       "prowlarr"
check_docker_health "Bazarr"         "bazarr"
check_docker_health "Lidarr"         "lidarr"
check_docker_health "Navidrome"      "navidrome"
check_docker_health "Audiobookshelf" "audiobookshelf"
check_docker_health "Pinchflat-NGX"  "pinchflat-ngx"
check_docker_health "Transmission"   "transmission"
check_docker_health "Seerr"          "seerr"
check_docker_health "Caddy"          "caddy"
check_docker_health "Status Page"    "statuspage"
# cron and ebook-pipeline have no Docker healthcheck defined - check_docker_health
# already handles that gracefully (warns if running, fails if not) via its
# "no healthcheck" branch
check_docker_health "Cron"           "cron"
check_docker_health "Ebook Pipeline" "ebook-pipeline"
echo ""

# --- 5. DNS ---

echo "[DNS]"
if nslookup "${CADDY_DOMAIN_STATUS:-status.example.com}" >/dev/null 2>&1; then
    pass "DuckDNS domain resolving"
else
    warn_check "DuckDNS domain not resolving"
fi
echo ""

# --- 6. SQLite databases ---

echo "[SQLite Databases]"

check_sqlite() {
    local name="$1"
    local container="$2"
    local db_path="$3"
    if docker exec "$container" sqlite3 "$db_path" "SELECT 1;" >/dev/null 2>&1; then
        pass "$name"
    else
        # Fallback: container may not have sqlite3
        if docker exec "$container" test -f "$db_path" 2>/dev/null; then
            warn_check "$name (file exists, sqlite3 not available to verify)"
        else
            fail "$name (database file missing)"
        fi
    fi
}

check_sqlite "Sonarr"   "sonarr"   "/config/sonarr.db"
check_sqlite "Radarr"   "radarr"   "/config/radarr.db"
check_sqlite "Prowlarr" "prowlarr" "/config/prowlarr.db"

# Jellyfin SQLite — check from host
if [ -f "$PROJECT_DIR/config/jellyfin/data/data/jellyfin.db" ]; then
    if sqlite3 "$PROJECT_DIR/config/jellyfin/data/data/jellyfin.db" "SELECT 1;" >/dev/null 2>&1; then
        pass "Jellyfin"
    else
        fail "Jellyfin (database corrupt)"
    fi
else
    fail "Jellyfin (database missing)"
fi

# Statuspage — check from host
if [ -f "$PROJECT_DIR/config/statuspage/statuspage.db" ]; then
    if sqlite3 "$PROJECT_DIR/config/statuspage/statuspage.db" "SELECT 1;" >/dev/null 2>&1; then
        pass "Status Page"
    else
        fail "Status Page (database corrupt)"
    fi
else
    fail "Status Page (database missing)"
fi
echo ""

# --- 7. Cron ---

echo "[Cron Jobs]"
# Read the crontab exactly once and reuse that same content for both the
# reachability check and the count - the original two-call version
# (`docker exec ... >/dev/null` to check, then a second separate
# `docker exec ...` to capture) could see the first call succeed and the
# second transiently fail, which `|| true` would then silently report as
# "no scheduled jobs" instead of the more accurate "Cannot read cron
# jobs". Using the capture itself as the if-condition is exempt from
# set -e (an if-condition, one of the standard exemptions) and preserves
# the exact same branching as before with no redundant second read.
#
# `-u cronjob` is required: every job lives in /etc/crontabs/cronjob
# (cron/Dockerfile). A bare `crontab -l` runs as root inside the
# container and reads root's crontab instead, which only holds Alpine's
# five default `run-parts /etc/periodic/...` lines - so this check used
# to report "5 scheduled job(s)" and pass even with no real jobs at all.
if crontab_content=$(docker exec cron crontab -l -u cronjob 2>/dev/null); then
    # `grep -c` prints the count correctly even on zero matches, but still
    # exits 1 in that case (its normal "no match" status, not a real
    # failure) - `|| echo 0` looked like a safe fallback but actually
    # fires *in addition to* that already-correct "0" output, since
    # set -e only cares about the pipe's own exit status, not whether
    # grep already wrote valid output. Verified directly: that produced
    # job_count="0\n0" (two lines) on an empty crontab, which then broke
    # the numeric `-gt` comparison below with a stray "integer expression
    # expected" error. `|| true` neutralizes the same exit status without
    # adding any extra output, since grep's own count is already correct.
    job_count=$(printf '%s\n' "$crontab_content" | grep -c '^[^#]' || true)
    if [ "$job_count" -gt 0 ]; then
        pass "Cron has $job_count scheduled job(s)"
    else
        fail "Cron has no scheduled jobs"
    fi
else
    fail "Cannot read cron jobs"
fi
echo ""

# --- 8. Caddy TLS ---

echo "[Caddy TLS]"
if [ -n "${CADDY_DOMAIN_JELLYFIN:-}" ]; then
    cert_check=$(echo | openssl s_client -connect "$SERVER_IP:443" -servername "$CADDY_DOMAIN_JELLYFIN" 2>/dev/null | openssl x509 -noout -dates 2>/dev/null || echo "")
    if [ -n "$cert_check" ]; then
        expiry=$(echo "$cert_check" | grep notAfter | cut -d= -f2)
        pass "TLS cert valid (expires: $expiry)"
    else
        warn_check "Could not verify TLS cert (Caddy may still be obtaining it)"
    fi
else
    warn_check "CADDY_DOMAIN_JELLYFIN not set, skipping TLS check"
fi
echo ""

# --- 9. Backups ---

# A non-matching glob makes `ls` exit non-zero (its own error goes to the
# now-suppressed stderr) - under pipefail that propagates through the
# pipe despite `wc -l` itself succeeding, and since this was previously a
# bare top-level assignment (not an if-condition), set -e would otherwise
# kill the whole script right here on a legitimately empty backup dir
# (e.g. before the first daily backup.sh run has ever completed).
#
# Not `ls ... | wc -l || echo 0`: verified directly that shape has the
# same latent bug as job_count's original `grep -c ... || echo 0` above -
# `wc -l` still prints a correct "0" even though the pipe's overall exit
# status is non-zero (from `ls`, under pipefail), so `|| echo 0` fires
# *in addition to* that already-correct output, producing "0\n0" and
# breaking the numeric comparison below. `nullglob` + an array sidesteps
# the whole class of pipe/exit-status ambiguity: a non-matching glob just
# expands to zero array elements, no external command or pipe involved,
# so there's nothing to fail. Pulled into its own function so it can be
# extracted and tested in isolation, same technique used elsewhere in
# this repo for scripts with no sourcing guard.
count_encrypted_backups() {
    local dir="$1"
    local -a matches
    shopt -s nullglob
    matches=("$dir"/backup-*.tar.gz.enc)
    shopt -u nullglob
    echo "${#matches[@]}"
}

# Re-globbing separately for the "latest" lookup (the original `ls -t
# "$BACKUP_DIR"/backup-*.tar.gz.enc | head -1`) reopens the exact same
# non-matching-glob failure mode this whole fix is about, just on a
# narrower trigger (files removed between the count above and this call,
# rather than the directory simply starting empty) - `ls` on zero matches
# still fails the same way regardless of why there are zero matches now.
# Reuses the same nullglob + array approach as count_encrypted_backups()
# so a non-matching glob here degrades to an empty result instead of a
# failure, and finds the newest file by mtime directly rather than
# piping `ls -t` into `head -1`.
latest_encrypted_backup() {
    local dir="$1"
    local -a matches
    local f latest="" latest_mtime=-1 mtime
    shopt -s nullglob
    matches=("$dir"/backup-*.tar.gz.enc)
    shopt -u nullglob
    for f in "${matches[@]}"; do
        mtime=$(stat -c %Y "$f" 2>/dev/null) || continue
        if [ "$mtime" -gt "$latest_mtime" ]; then
            latest_mtime="$mtime"
            latest="$f"
        fi
    done
    echo "$latest"
}

echo "[Backups]"
BACKUP_DIR="${BACKUP_DIR:-${BACKUP_HOST_DIR:-${MEDIA_ROOT}/backups}}"
if [ -d "$BACKUP_DIR" ]; then
    backup_count=$(count_encrypted_backups "$BACKUP_DIR")
    if [ "$backup_count" -gt 0 ]; then
        latest=$(latest_encrypted_backup "$BACKUP_DIR")
        latest_name=$(basename "$latest")
        pass "$backup_count backup(s) in $BACKUP_DIR (latest: $latest_name)"
    else
        warn_check "Backup directory exists but no backups found"
    fi
else
    warn_check "Backup directory not found ($BACKUP_DIR)"
fi
echo ""

# --- Summary ---

echo "=== Summary ==="
TOTAL=$((PASSED + FAILED + WARNED))
echo -e "  ${GREEN}$PASSED passed${NC}, ${RED}$FAILED failed${NC}, ${YELLOW}$WARNED warnings${NC} (out of $TOTAL checks)"
echo ""

if [ "$FAILED" -gt 0 ]; then
    echo "Some checks failed. Review the output above."
    exit 1
else
    echo "All critical checks passed."
    exit 0
fi
