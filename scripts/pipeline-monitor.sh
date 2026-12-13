#!/bin/bash
# pipeline-monitor.sh - Monitor media pipeline health and alert on issues
#
# Checks for:
# 1. Prowlarr indexers disabled (nCore, etc.)
# 2. Sonarr/Radarr queue items stuck for 2+ hours
# 3. Primary media mount health (media directories accessible)
# 4. Sonarr/Radarr connection to Transmission
# 5. Jellyfin library empty (potential mount issue)
# 6. YouTube (Pinchflat-NGX) downloads over YOUTUBE_MAX_GB, or the media SSD
#    below MEDIA_MIN_FREE_GB free (Pinchflat-NGX has no profile-level retention)
#
# Sends a single consolidated email if any issues are found.
# Uses a state file to avoid repeated alerts for the same issue.
# Run every 30 minutes via cron.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/curl-secrets.sh"
ENV_FILE="${SCRIPT_DIR}/../.env"
if [ ! -f "$ENV_FILE" ]; then
    ENV_FILE="/config/.env"
fi
if [ ! -f "$ENV_FILE" ]; then
    echo "ERROR: .env file not found" >&2
    exit 1
fi
set -a
source "$ENV_FILE"
set +a

STATE_FILE="/var/tmp/pipeline-monitor.state"
ALERT_MESSAGES=""
ISSUES=0

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

alert() {
    local msg="$1"
    ALERT_MESSAGES="${ALERT_MESSAGES}• ${msg}
"
    ISSUES=$((ISSUES + 1))
}

send_email() {
    local subject="$1"
    local body="$2"

    if [ -z "${SMTP_SERVER:-}" ] || [ -z "${SMTP_FROM:-}" ]; then
        log "WARN: No SMTP config — cannot send email alert"
        return 1
    fi

    local to="${ADMIN_EMAIL:-${SMTP_FROM}}"

    # `|| send_rc=1` on the curl itself, not a separate `$?` check after:
    # under set -e, a bare failing command aborts the script immediately,
    # so a transient SMTP failure would kill pipeline-monitor.sh right here
    # before the if/else below ever ran - silently skipping both the WARN
    # log and (for callers checking this) the STATE_FILE update.
    local send_rc=0
    curl -sf --url "smtp://$SMTP_SERVER:${SMTP_PORT:-587}" \
        --login-options "AUTH=LOGIN" \
        --mail-from "$SMTP_FROM" \
        --mail-rcpt "$to" \
        --user "${SMTP_USER}:${SMTP_PASSWORD}" \
        -T - <<EOF || send_rc=1
From: ${SERVER_NAME:-Media Server} <$SMTP_FROM>
To: $to
Subject: $subject
Content-Type: text/plain; charset=utf-8

$body
EOF

    if [ "$send_rc" -eq 0 ]; then
        log "Email sent: $subject"
    else
        log "WARN: Failed to send email"
        return 1
    fi
}

# --- Check 1: Prowlarr disabled indexers ---
check_prowlarr_indexers() {
    log "Checking Prowlarr indexer status..."

    local status
    status=$(curl -sf -H "X-Api-Key: $PROWLARR_API_KEY" \
        "http://prowlarr:9696/api/v1/indexerstatus" 2>/dev/null) || {
        alert "Prowlarr unreachable — cannot check indexer status"
        return
    }

    local disabled_count
    disabled_count=$(echo "$status" | jq 'length')

    if [ "$disabled_count" -gt 0 ]; then
        local indexers
        indexers=$(curl -sf -H "X-Api-Key: $PROWLARR_API_KEY" \
            "http://prowlarr:9696/api/v1/indexer" 2>/dev/null) || return

        local names=""
        for i in $(seq 0 $((disabled_count - 1))); do
            local idx_id
            idx_id=$(echo "$status" | jq -r ".[$i].indexerId")
            local disabled_till
            disabled_till=$(echo "$status" | jq -r ".[$i].disabledTill")
            local name
            name=$(echo "$indexers" | jq -r ".[] | select(.id == $idx_id) | .name")
            names="${names}${name} (disabled till ${disabled_till}), "
        done
        names="${names%, }"
        alert "Prowlarr indexers disabled: ${names}"
    fi

    log "Prowlarr: ${disabled_count} indexer(s) disabled"
}

# --- Check 2: Stuck queue items ---
check_stuck_queue() {
    local service_name="$1"
    local base_url="$2"
    local api_key="$3"

    log "Checking ${service_name} queue..."

    local queue
    queue=$(curl -sf -H "X-Api-Key: $api_key" \
        "${base_url}/api/v3/queue?page=1&pageSize=100" 2>/dev/null) || {
        alert "${service_name} unreachable — cannot check queue"
        return
    }

    local records
    records=$(echo "$queue" | jq '.records // []')
    local count
    count=$(echo "$records" | jq 'length')

    for i in $(seq 0 $((count - 1))); do
        local title status
        title=$(echo "$records" | jq -r ".[$i].title")
        status=$(echo "$records" | jq -r ".[$i].trackedDownloadStatus")

        if [ "$status" = "warning" ] || [ "$status" = "error" ]; then
            local msgs
            msgs=$(echo "$records" | jq -r ".[$i].statusMessages[]?.messages[]? // empty" 2>/dev/null)
            alert "${service_name} queue issue: ${title} (${status}) ${msgs}"
        fi
    done

    check_zero_progress "$service_name" "$records" "$count"
}

# --- Zero-progress detection, debounced against our own observations ---
#
# Sonarr/Radarr's `.added` (when the release was grabbed) is not the same
# as when the download client actually started transferring it - a release
# that spent 2+ hours queued behind other downloads (e.g. Transmission's
# download-queue-size limit) would otherwise get flagged "stuck" the
# instant its grab time crosses the threshold, even if it just started a
# second ago. Also requires the download client's own `.status` to be
# "downloading" (not "queued"/"paused") in addition to Sonarr/Radarr's
# `.trackedDownloadState` - matches queue-cleanup.sh's identical fix for
# the same underlying signal (see its "Downloads sitting at literally 0%"
# comment for the full reasoning).
#
# Age is tracked per-service in a state file keyed by downloadId (the
# torrent hash), recording when WE first observed the item at 0% with a
# confirmed active download state - only alerts once that's held true for
# 2+ hours of our own 30-min-interval observations, regardless of how long
# it sat queued before that.
check_zero_progress() {
    local service_name="$1"
    local records="$2"
    local count="$3"

    local state_suffix
    state_suffix=$(echo "$service_name" | tr -c '[:alnum:]' '_')
    local state_file="/var/tmp/pipeline-monitor-zero-progress-${state_suffix}.state"
    # chmod 666 (not just touch): this script and queue-cleanup.sh both run
    # from the same cron container, and a manual test invocation (e.g.
    # `docker exec` defaults to root) must not leave a root-owned file that
    # blocks the real cron job (running as the unprivileged `cronjob` user)
    # from writing to it later under set -e.
    touch "$state_file" 2>/dev/null || true
    chmod 666 "$state_file" 2>/dev/null || true

    local now_epoch
    now_epoch=$(date +%s)
    local stuck_threshold=7200  # 2 hours

    local new_state=""
    for i in $(seq 0 $((count - 1))); do
        local client_status tracked_state tracked_status
        client_status=$(echo "$records" | jq -r ".[$i].status")
        tracked_state=$(echo "$records" | jq -r ".[$i].trackedDownloadState")
        tracked_status=$(echo "$records" | jq -r ".[$i].trackedDownloadStatus")

        # Items already alerted above (warning/error) are excluded here too -
        # a disk-space or client-side warning item that also happens to be
        # at 0% would otherwise get a second, misleading "stuck download"
        # alert alongside its specific warning message.
        if [ "$client_status" != "downloading" ] || [ "$tracked_state" != "downloading" ] \
            || [ "$tracked_status" = "warning" ] || [ "$tracked_status" = "error" ]; then
            continue
        fi

        local sizeleft size
        sizeleft=$(echo "$records" | jq -r ".[$i].sizeleft")
        size=$(echo "$records" | jq -r ".[$i].size")

        if [ "$sizeleft" != "$size" ]; then
            continue
        fi

        local title download_id
        title=$(echo "$records" | jq -r ".[$i].title")
        download_id=$(echo "$records" | jq -r ".[$i].downloadId // empty")

        if [ -z "$download_id" ]; then
            continue
        fi

        # `|| first_seen=""`: a bare failed command substitution aborts the
        # script under set -e - guards a missing/unreadable state file the
        # same way queue-cleanup.sh's identical lookup does.
        local first_seen
        first_seen=$(awk -v id="$download_id" '$1 == id { print $2 }' "$state_file" 2>/dev/null) || first_seen=""

        if [ -z "$first_seen" ]; then
            new_state="${new_state}${download_id} ${now_epoch}
"
            continue
        fi

        new_state="${new_state}${download_id} ${first_seen}
"

        local age=$((now_epoch - first_seen))
        if [ "$age" -gt "$stuck_threshold" ]; then
            # Static "2h" text, not the actual elapsed hours: main()'s
            # top-level dedup hashes ALERT_MESSAGES to suppress repeat
            # emails for an unchanged issue - an ever-growing hour count
            # here would change the hash (and re-send) every single hour
            # this same download stays stuck, defeating that dedup entirely.
            alert "${service_name} stuck download (0% after 2h): ${title}"
        fi
    done

    printf '%s' "$new_state" > "$state_file"
}

# --- Check 3: primary media mount health ---
check_primary_mount() {
    log "Checking primary media mount..."

    local media_root="${MEDIA_ROOT:-/mnt/mediaserver-ssd}"
    # Inside cron container, media is at /mnt/mediaserver (bind-mounted from
    # the host's MEDIA_ROOT, which is the local SSD - not NFS)
    local check_path="/mnt/mediaserver/media"

    if [ ! -d "$check_path" ]; then
        alert "Primary media mount missing: ${check_path} does not exist"
        return
    fi

    # Check if we can list the directory (hangs if the mount is stale)
    local result
    result=$(timeout 5 ls "$check_path" 2>&1) || {
        alert "Primary media mount stale or unresponsive: ${check_path}"
        return
    }

    log "Primary media mount OK"
}

# --- Check 4: Download client connectivity ---
check_download_client() {
    log "Checking Transmission connectivity..."

    local resp
    resp=$(curl -sf -o /dev/null -w "%{http_code}" \
        "http://transmission:9091/transmission/web/" 2>/dev/null) || resp="000"

    if [ "$resp" = "000" ]; then
        alert "Transmission unreachable from cron container"
    else
        log "Transmission reachable (HTTP ${resp})"
    fi
}

# --- Check 5: Jellyfin library sanity ---
check_jellyfin_library() {
    log "Checking Jellyfin library..."

    local items
    items=$(curl -sf -H "X-Emby-Token: $JELLYFIN_API_KEY" \
        "http://jellyfin:8096/Items/Counts" 2>/dev/null) || {
        alert "Jellyfin unreachable — cannot check library"
        return
    }

    local movie_count series_count
    movie_count=$(echo "$items" | jq '.MovieCount // 0')
    series_count=$(echo "$items" | jq '.SeriesCount // 0')

    if [ "$movie_count" -eq 0 ] && [ "$series_count" -eq 0 ]; then
        alert "Jellyfin library is empty — possible mount issue"
    fi

    log "Jellyfin library: ${movie_count} movies, ${series_count} series"
}

# --- Check 6: YouTube downloads size + media SSD free space ---
# Pinchflat-NGX has no profile-level retention (cleanup is a per-source
# cutoff), so a followed channel without one can grow without bound. Alert text deliberately omits
# the current numbers: the dedupe below hashes ALERT_MESSAGES, and a value
# that changes every run would re-send the same alert every 30 minutes.
check_youtube_storage() {
    log "Checking YouTube downloads and media free space..."

    local youtube_dir="${YOUTUBE_DIR:-/mnt/mediaserver/media/youtube}"
    local media_mount="${MEDIA_MOUNT:-/mnt/mediaserver}"
    local max_gb="${YOUTUBE_MAX_GB:-100}" min_free_gb="${MEDIA_MIN_FREE_GB:-50}"

    if ! [[ "$max_gb" =~ ^[0-9]+$ ]] || ! [[ "$min_free_gb" =~ ^[0-9]+$ ]]; then
        alert "YOUTUBE_MAX_GB / MEDIA_MIN_FREE_GB in .env must be whole numbers of GB"
        return
    fi

    if [ -d "$youtube_dir" ]; then
        local used_kb
        used_kb=$(timeout 60 du -sk "$youtube_dir" 2>/dev/null | cut -f1) || used_kb=""
        if [[ "$used_kb" =~ ^[0-9]+$ ]]; then
            log "YouTube downloads: $((used_kb / 1048576)) GB (limit ${max_gb} GB)"
            if [ "$used_kb" -gt $((max_gb * 1048576)) ]; then
                alert "YouTube downloads (Pinchflat-NGX) exceed the ${max_gb} GB limit - prune channels or raise YOUTUBE_MAX_GB"
            fi
        else
            alert "Cannot measure YouTube downloads size: ${youtube_dir}"
        fi
    else
        log "YouTube downloads directory not present yet (${youtube_dir}) - skipping size check"
    fi

    local free_kb
    free_kb=$(df -Pk "$media_mount" 2>/dev/null | awk 'NR==2 {print $4}') || free_kb=""
    if [[ "$free_kb" =~ ^[0-9]+$ ]]; then
        log "Media SSD free: $((free_kb / 1048576)) GB (minimum ${min_free_gb} GB)"
        if [ "$free_kb" -lt $((min_free_gb * 1048576)) ]; then
            alert "Media SSD free space is below ${min_free_gb} GB"
        fi
    else
        alert "Cannot read free space of ${media_mount}"
    fi
}

# --- Main ---
log "=== Pipeline health check ==="

check_primary_mount
check_prowlarr_indexers
check_stuck_queue "Sonarr" "http://sonarr:8989" "$SONARR_API_KEY"
check_stuck_queue "Radarr" "http://radarr:7878" "$RADARR_API_KEY"
check_download_client
check_jellyfin_library
check_youtube_storage

if [ "$ISSUES" -gt 0 ]; then
    log "Found ${ISSUES} issue(s)"

    # Deduplicate: only alert if issues changed since last run
    current_hash=$(echo "$ALERT_MESSAGES" | md5sum | cut -d' ' -f1)
    previous_hash=""
    if [ -f "$STATE_FILE" ]; then
        previous_hash=$(cat "$STATE_FILE" 2>/dev/null || true)
    fi

    if [ "$current_hash" != "$previous_hash" ]; then
        # Only mark this alert as delivered (STATE_FILE) if send_email
        # actually succeeded - otherwise a transient SMTP failure would get
        # silently recorded as sent and never retried until the issue text
        # itself changes. `if send_email ...; then` is exempt from set -e
        # regardless of send_email's exit status, since command conditions
        # in an if statement are never subject to errexit.
        if send_email \
            "[${SERVER_NAME:-Media Server}] Pipeline Alert: ${ISSUES} issue(s)" \
            "Pipeline health check found ${ISSUES} issue(s):

${ALERT_MESSAGES}
Checked at: $(date '+%Y-%m-%d %H:%M:%S %Z')

This is an automated alert from the media server pipeline monitor."; then
            echo "$current_hash" > "$STATE_FILE"
            log "Alert email sent"
        else
            log "Alert email NOT sent — will retry next run"
        fi
    else
        log "Same issues as last run — skipping duplicate alert"
    fi
else
    log "All checks passed"
    # Clear state file when healthy
    rm -f "$STATE_FILE"
fi

log "=== Done ==="
