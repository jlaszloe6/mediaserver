#!/bin/bash
# init-setup.sh - Automated initial configuration of the media server stack
#
# Configures Prowlarr, Sonarr, Radarr, Transmission, and Jellyfin via their
# APIs after first boot. Reads/writes credentials in .env.
#
# Prerequisites:
#   - docker compose up -d (all containers running)
#   - Jellyfin setup wizard completed via browser
#
# Note: This script must run inside the cron container (on the mediaserver
# bridge network), since it calls other services by Docker service name
# (http://sonarr:8989, etc.) - those hostnames don't resolve on the host.
#
# Usage: docker exec cron /scripts/init-setup.sh [--dry-run]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/curl-secrets.sh"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
ENV_FILE="$PROJECT_DIR/.env"
CONFIG_DIR="$PROJECT_DIR/config/all-configs"

ERRORS=0
DRY_RUN=false

# Load all .env variables into the environment
if [ ! -f "$ENV_FILE" ]; then
    echo -e '\033[0;31m[ERR ]\033[0m .env file not found. Copy .env.example and fill in values.'
    exit 1
fi
set -a
source "$ENV_FILE"
set +a

# --- Helpers ---

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# All four write to stderr, not stdout: get_api_key() below is called via
# command substitution ($(get_api_key ...)), and log_err's own message text
# was previously getting silently captured as the "key" on a lookup
# failure - non-empty, so it slipped past the -z emptiness check entirely
# instead of the script catching a genuinely missing/unreadable config.xml.
log_info()  { echo -e "${BLUE}[INFO]${NC} $*" >&2; }
log_ok()    { echo -e "${GREEN}[ OK ]${NC} $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_err()   { echo -e "${RED}[ERR ]${NC} $*" >&2; ERRORS=$((ERRORS + 1)); }

# env_set() below is called from inside get_api_key(), which in turn is
# always invoked via command substitution ($(get_api_key ...)) - that runs
# in a subshell, so a plain variable assignment inside env_set() would be
# lost the moment that subshell exits. Recording write failures to a file
# instead is what actually survives back to the rest of this script.
ENV_WRITE_FAILED_FILE="$(mktemp)"
trap 'rm -f "$ENV_WRITE_FAILED_FILE"' EXIT

env_set() {
    local key="$1" value="$2"
    # Delegates to env-set.sh, which edits $ENV_FILE's existing inode in
    # place (truncate + write) instead of writing a temp file and mv-ing it
    # over the original path. A rename swaps in a new inode, which strands
    # any container that already has .env bind-mounted at the old one —
    # see issue #85.
    #
    # When this script runs inside the cron container (the documented,
    # required way - see the top of this file), .env is bind-mounted
    # read-only there by design (secret-hardening work in #89), so this
    # write always fails there. That's a no-op today only because the
    # three auto-populated keys are typically already correct in .env from
    # an earlier run; collect the failure instead of letting env-set.sh's
    # raw "Read-only file system" error leak out three times, and surface
    # one clear, actionable note with the real values at the end instead.
    if ! ENV_FILE="$ENV_FILE" "$SCRIPT_DIR/env-set.sh" "$key=$value" 2>/dev/null; then
        echo "${key}=${value}" >> "$ENV_WRITE_FAILED_FILE"
    fi
}

read_xml_key() {
    local file="$1" key="$2"
    grep -oP "(?<=<$key>)[^<]+" "$file" 2>/dev/null
}

wait_for_service() {
    local name="$1" url="$2" api_key="${3:-}"
    local max_attempts=30 attempt=0
    local headers=()
    [ -n "$api_key" ] && headers=(-H "X-Api-Key: $api_key")

    log_info "Waiting for $name..."
    while [ $attempt -lt $max_attempts ]; do
        if curl -sf -o /dev/null --max-time 3 "${headers[@]}" "$url" 2>/dev/null; then
            log_ok "$name is ready"
            return 0
        fi
        # Transmission returns 409 with session ID — that's fine
        if [ "$name" = "Transmission" ]; then
            local code
            # `|| code="000"`: a transport-level curl failure (connection
            # refused - the normal state right after `docker compose up -d`,
            # before Transmission starts listening, which is exactly what
            # this retry loop exists to tolerate) must not raise a bare
            # command-substitution failure here, or it aborts this whole
            # script under set -e instead of letting the loop below retry
            # like it's designed to. No -f here deliberately - Transmission
            # returning HTTP 409 (no session yet) on a fresh request is a
            # *successful*, meaningful response this check needs to see,
            # not a curl-level failure, so transport failure and an HTTP
            # status must stay distinguishable.
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$url" 2>/dev/null) || code="000"
            if [ "$code" = "409" ]; then
                log_ok "$name is ready"
                return 0
            fi
        fi
        attempt=$((attempt + 1))
        sleep 2
    done
    log_err "$name did not become ready after $((max_attempts * 2))s"
    return 1
}

api_call() {
    local method="$1" url="$2" api_key="$3" data="${4:-}"
    # --connect-timeout/--max-time bound this helper, used by ~15 POST/PUT
    # call sites throughout this script - without them, a stalled
    # connection would hang the whole (manual, foreground) setup run
    # indefinitely. Deliberately no retry here: POST/PUT against these
    # APIs (creating indexers, notifications, etc.) aren't guaranteed
    # idempotent, so blindly retrying a timeout could create a duplicate
    # instead of correctly reporting a failure for the human running this
    # to see and act on.
    local args=(-s --connect-timeout 5 --max-time 30 -w '\n%{http_code}' -X "$method" -H "X-Api-Key: $api_key" -H "Content-Type: application/json")
    [ -n "$data" ] && args+=(-d "$data")
    curl "${args[@]}" "$url"
}

parse_response() {
    local result="$1"
    RESP_CODE=$(echo "$result" | tail -1)
    RESP_BODY=$(echo "$result" | sed '$d')
}

# fetch_existing(url, api_key, description) - shared GET helper for the
# "does X already exist?" checks throughout this script. Reuses api_call()
# (GET is just -X GET with no body, which it already supports unchanged)
# and parse_response(), so it inherits api_call's --connect-timeout/
# --max-time for free instead of every call site needing its own bare,
# unbounded `curl -sf ...`.
#
# Echoes the response body on a 2xx status (including a legitimately empty
# body/`[]` - that's just "nothing configured yet", not a failure) and
# returns 0. On any other outcome it logs a clear error via log_err
# (which also increments the script's ERRORS counter) and returns 1 -
# callers combine this with `|| exit 1` (top-level) or `|| return 1`
# (inside a function) so a fetch failure is never silently treated as "the
# resource doesn't exist yet" and doesn't risk creating a duplicate.
#
# RESP_CODE is "000" specifically when curl itself failed to get any HTTP
# response at all (connection refused, DNS failure, timeout) - api_call's
# curl has no -f, so a real HTTP error status (401, 500, ...) always shows
# up as that actual code instead. The error message distinguishes the two
# rather than reporting "000" as if it were a real HTTP response.
fetch_existing() {
    local url="$1" api_key="$2" description="$3"
    parse_response "$(api_call GET "$url" "$api_key")"
    local code="${RESP_CODE:-000}"
    if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
        echo "$RESP_BODY"
        return 0
    fi
    if [ "$code" = "000" ]; then
        log_err "Failed to fetch $description (connection/transport error or timeout)"
    else
        log_err "Failed to fetch $description (HTTP $code)"
    fi
    return 1
}

# --- Parse arguments ---

for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
        -h|--help)
            echo "Usage: init-setup.sh [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --dry-run   Show what would be configured without making changes"
            echo "  -h, --help  Show this help message"
            exit 0
            ;;
        *) echo "Unknown option: $arg"; exit 1 ;;
    esac
done

# --- Sanity checks ---

echo ""
echo "=== Media Server Init Setup ==="
echo ""

# --- Section 1: Read API keys from config.xml files ---

log_info "Reading API keys from service configs..."

get_api_key() {
    local service="$1"
    local config_path="$CONFIG_DIR/$service/config.xml"
    local env_var="${2:-}"
    local key
    if [ ! -f "$config_path" ]; then
        log_err "$service config.xml not found at $config_path — is the container running?"
        return 1
    fi
    key=$(read_xml_key "$config_path" "ApiKey")
    if [ -z "$key" ]; then
        log_err "Could not read ApiKey from $config_path"
        return 1
    fi
    echo "$key"
    # Write to .env if env_var specified
    if [ -n "$env_var" ]; then
        env_set "$env_var" "$key"
    fi
}

PROWLARR_KEY=$(get_api_key "prowlarr" "PROWLARR_API_KEY") || true
SONARR_KEY=$(get_api_key "sonarr" "SONARR_API_KEY") || true
RADARR_KEY=$(get_api_key "radarr" "RADARR_API_KEY") || true

if [ -z "$PROWLARR_KEY" ] || [ -z "$SONARR_KEY" ] || [ -z "$RADARR_KEY" ]; then
    log_err "Missing API keys. Ensure all services have started at least once."
    exit 1
fi

log_ok "API keys loaded (Prowlarr, Sonarr, Radarr)"

if [ -s "$ENV_WRITE_FAILED_FILE" ]; then
    log_warn "Could not write the following to .env (read-only in this container) - add manually if not already present:"
    while IFS= read -r line; do
        log_warn "  $line"
    done < "$ENV_WRITE_FAILED_FILE"
fi

# --- Section 2: Wait for services ---

echo ""
wait_for_service "Jellyfin"     "http://jellyfin:8096/health"
wait_for_service "Prowlarr"     "http://prowlarr:9696/api/v1/health"     "$PROWLARR_KEY"
wait_for_service "Sonarr"       "http://sonarr:8989/api/v3/health"       "$SONARR_KEY"
wait_for_service "Radarr"       "http://radarr:7878/api/v3/health"       "$RADARR_KEY"
wait_for_service "Transmission" "http://transmission:9091/transmission/rpc"

# --- Section 3: Configure Prowlarr ---

echo ""
log_info "=== Configuring Prowlarr ==="

# 3a: Add indexers
existing_indexers=$(fetch_existing "http://prowlarr:9696/api/v1/indexer" "$PROWLARR_KEY" "Prowlarr indexers") || exit 1

add_indexer() {
    local def_name="$1" base_url="$2" tags="$3" extra_fields="${4:-}"

    # Check if already exists
    local exists
    exists=$(echo "$existing_indexers" | jq -r ".[] | select(.definitionName == \"$def_name\") | .id")
    if [ -n "$exists" ]; then
        log_ok "Indexer '$def_name' already configured"
        return 0
    fi

    local fields
    fields=$(cat <<FEOF
[
    {"name": "definitionFile", "value": "$def_name"},
    {"name": "baseUrl", "value": "$base_url"},
    {"name": "torrentBaseSettings.preferMagnetUrl", "value": true}
    $extra_fields
]
FEOF
)

    local payload
    payload=$(cat <<IEOF
{
  "name": "$def_name",
  "definitionName": "$def_name",
  "enable": true,
  "redirect": false,
  "priority": 25,
  "appProfileId": 1,
  "implementation": "Cardigann",
  "configContract": "CardigannSettings",
  "tags": $tags,
  "fields": $fields
}
IEOF
)

    if $DRY_RUN; then
        log_info "[DRY RUN] Would add indexer '$def_name'"
        return 0
    fi

    parse_response "$(api_call POST "http://prowlarr:9696/api/v1/indexer" "$PROWLARR_KEY" "$payload")"
    if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
        log_ok "Added indexer '$def_name'"
    else
        log_err "Failed to add indexer '$def_name' (HTTP $RESP_CODE): $RESP_BODY"
    fi
}

NO_TAGS="[]"

add_indexer "yts"           "https://yts.mx/"                "$NO_TAGS"
add_indexer "thepiratebay"  "https://thepiratebay.org/"      "$NO_TAGS"
add_indexer "limetorrents"  "https://www.limetorrents.lol/"  "$NO_TAGS"

# Knaben uses a different implementation
knaben_exists=$(echo "$existing_indexers" | jq -r '.[] | select(.definitionName == "Knaben") | .id')
if [ -z "$knaben_exists" ]; then
    knaben_payload=$(cat <<KEOF
{
  "name": "Knaben",
  "definitionName": "Knaben",
  "enable": true,
  "redirect": false,
  "priority": 25,
  "appProfileId": 1,
  "implementation": "Knaben",
  "configContract": "NoAuthTorrentBaseSettings",
  "tags": [],
  "fields": [
    {"name": "baseUrl", "value": "https://knaben.eu/"},
    {"name": "torrentBaseSettings.preferMagnetUrl", "value": true}
  ]
}
KEOF
)
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add indexer 'Knaben'"
    else
        parse_response "$(api_call POST "http://prowlarr:9696/api/v1/indexer" "$PROWLARR_KEY" "$knaben_payload")"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added indexer 'Knaben'"
        else
            log_err "Failed to add indexer 'Knaben' (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Indexer 'Knaben' already configured"
fi

# 3b: Add Sonarr as application
existing_apps=$(fetch_existing "http://prowlarr:9696/api/v1/applications" "$PROWLARR_KEY" "Prowlarr applications") || exit 1
sonarr_app_exists=$(echo "$existing_apps" | jq -r '.[] | select(.name == "Sonarr") | .id')

if [ -z "$sonarr_app_exists" ]; then
    sonarr_app_payload=$(cat <<SEOF
{
  "syncLevel": "fullSync",
  "name": "Sonarr",
  "implementation": "Sonarr",
  "configContract": "SonarrSettings",
  "fields": [
    {"name": "prowlarrUrl", "value": "http://prowlarr:9696"},
    {"name": "baseUrl", "value": "http://sonarr:8989"},
    {"name": "apiKey", "value": "$SONARR_KEY"},
    {"name": "syncCategories", "value": [5000,5010,5020,5030,5040,5045,5050,5060,5070,5080]},
    {"name": "animeSyncCategories", "value": [5070]}
  ],
  "tags": []
}
SEOF
)
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add Sonarr application"
    else
        parse_response "$(api_call POST "http://prowlarr:9696/api/v1/applications" "$PROWLARR_KEY" "$sonarr_app_payload")"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added Sonarr as Prowlarr application"
        else
            log_err "Failed to add Sonarr application (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Sonarr application already configured in Prowlarr"
fi

# 3c: Add Radarr as application
radarr_app_exists=$(echo "$existing_apps" | jq -r '.[] | select(.name == "Radarr") | .id')

if [ -z "$radarr_app_exists" ]; then
    radarr_app_payload=$(cat <<REOF
{
  "syncLevel": "fullSync",
  "name": "Radarr",
  "implementation": "Radarr",
  "configContract": "RadarrSettings",
  "fields": [
    {"name": "prowlarrUrl", "value": "http://prowlarr:9696"},
    {"name": "baseUrl", "value": "http://radarr:7878"},
    {"name": "apiKey", "value": "$RADARR_KEY"},
    {"name": "syncCategories", "value": [2000,2010,2020,2030,2040,2045,2050,2060,2070,2080,2090]}
  ],
  "tags": []
}
REOF
)
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add Radarr application"
    else
        parse_response "$(api_call POST "http://prowlarr:9696/api/v1/applications" "$PROWLARR_KEY" "$radarr_app_payload")"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added Radarr as Prowlarr application"
        else
            log_err "Failed to add Radarr application (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Radarr application already configured in Prowlarr"
fi

# 3d: Trigger ApplicationIndexerSync
if ! $DRY_RUN; then
    parse_response "$(api_call POST "http://prowlarr:9696/api/v1/command" "$PROWLARR_KEY" '{"name":"ApplicationIndexerSync"}')"
    if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
        log_ok "Triggered Prowlarr → Sonarr/Radarr indexer sync"
    else
        log_err "Failed to trigger indexer sync (HTTP $RESP_CODE)"
    fi
fi

# --- Section 4: Custom formats and quality profiles ---

echo ""
log_info "=== Configuring Quality Profiles ==="

setup_quality_profile() {
    local url="$1" key="$2" svc="$3"

    # Check if custom formats already exist
    local existing_cf
    existing_cf=$(fetch_existing "$url/api/v3/customformat" "$key" "$svc custom formats") || return 1
    if echo "$existing_cf" | jq -e '.[] | select(.name == "Hungarian + Original")' > /dev/null 2>&1; then
        log_ok "$svc custom formats already configured"
    else
        if $DRY_RUN; then
            log_info "[DRY RUN] Would create custom formats in $svc"
        else
            local cf_specs='[
                {"name":"Hungarian + Original","specifications":[{"name":"Hungarian Audio","implementation":"LanguageSpecification","fields":[{"name":"value","value":22}],"negate":false,"required":true},{"name":"English Audio","implementation":"LanguageSpecification","fields":[{"name":"value","value":1}],"negate":false,"required":true}]},
                {"name":"English SRT Subs","specifications":[{"name":"English Sub","implementation":"LanguageSpecification","fields":[{"name":"value","value":1}],"negate":false,"required":true}]},
                {"name":"Hungarian Only","specifications":[{"name":"Hungarian Audio","implementation":"LanguageSpecification","fields":[{"name":"value","value":22}],"negate":false,"required":true},{"name":"No English","implementation":"LanguageSpecification","fields":[{"name":"value","value":1}],"negate":true,"required":true}]},
                {"name":"4K","specifications":[{"name":"4K Resolution","implementation":"ResolutionSpecification","fields":[{"name":"value","value":2160}],"negate":false,"required":true}]}
            ]'
            local cf
            for cf in $(echo "$cf_specs" | jq -c '.[]'); do
                local cfname
                cfname=$(echo "$cf" | jq -r '.name')
                parse_response "$(api_call POST "$url/api/v3/customformat" "$key" "$cf")"
                if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
                    log_ok "$svc: Created custom format '$cfname'"
                else
                    log_err "$svc: Failed to create '$cfname' (HTTP $RESP_CODE)"
                fi
            done
        fi
    fi

    # Update HD-1080p profile to HD-1080p Max with custom format scores
    local profile_name profile_json_for_name
    profile_json_for_name=$(fetch_existing "$url/api/v3/qualityprofile/4" "$key" "$svc quality profile") || return 1
    profile_name=$(echo "$profile_json_for_name" | jq -r '.name')
    if [ "$profile_name" = "HD-1080p Max" ]; then
        log_ok "$svc quality profile 'HD-1080p Max' already configured"
    else
        if $DRY_RUN; then
            log_info "[DRY RUN] Would update $svc quality profile to HD-1080p Max"
        else
            local formats
            formats=$(fetch_existing "$url/api/v3/customformat" "$key" "$svc custom formats") || return 1
            local ho es honly fk
            ho=$(echo "$formats" | jq -r '.[] | select(.name=="Hungarian + Original") | .id')
            es=$(echo "$formats" | jq -r '.[] | select(.name=="English SRT Subs") | .id')
            honly=$(echo "$formats" | jq -r '.[] | select(.name=="Hungarian Only") | .id')
            fk=$(echo "$formats" | jq -r '.[] | select(.name=="4K") | .id')

            local profile updated
            profile=$(fetch_existing "$url/api/v3/qualityprofile/4" "$key" "$svc quality profile") || return 1
            updated=$(echo "$profile" | jq \
                --argjson ho "$ho" --argjson es "$es" --argjson honly "$honly" --argjson fk "$fk" \
                '.name = "HD-1080p Max" | .upgradeAllowed = true | .formatItems = [
                    {format: $ho, name: "Hungarian + Original", score: 150},
                    {format: $es, name: "English SRT Subs", score: 100},
                    {format: $honly, name: "Hungarian Only", score: -50},
                    {format: $fk, name: "4K", score: -200}
                ]')

            parse_response "$(api_call PUT "$url/api/v3/qualityprofile/4" "$key" "$updated")"
            if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "202" ]; then
                log_ok "$svc: Updated quality profile to 'HD-1080p Max'"
            else
                log_err "$svc: Failed to update quality profile (HTTP $RESP_CODE)"
            fi
        fi
    fi
}

setup_quality_profile "http://sonarr:8989" "$SONARR_KEY" "Sonarr"
setup_quality_profile "http://radarr:7878" "$RADARR_KEY" "Radarr"

# --- Section 5: Configure Sonarr ---

echo ""
log_info "=== Configuring Sonarr ==="

# Root folder
existing_roots=$(fetch_existing "http://sonarr:8989/api/v3/rootfolder" "$SONARR_KEY" "Sonarr root folders") || exit 1
sonarr_root_exists=$(echo "$existing_roots" | jq -r '.[] | select(.path == "/data/media/tv") | .id')

if [ -z "$sonarr_root_exists" ]; then
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add Sonarr root folder /data/media/tv"
    else
        parse_response "$(api_call POST "http://sonarr:8989/api/v3/rootfolder" "$SONARR_KEY" '{"path":"/data/media/tv"}')"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added Sonarr root folder /data/media/tv"
        else
            log_err "Failed to add Sonarr root folder (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Sonarr root folder /data/media/tv already configured"
fi

# Guest root folder
sonarr_guest_root=$(echo "$existing_roots" | jq -r '.[] | select(.path == "/data/media/tv-guests") | .id')
if [ -z "$sonarr_guest_root" ]; then
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add Sonarr guest root folder /data/media/tv-guests"
    else
        parse_response "$(api_call POST "http://sonarr:8989/api/v3/rootfolder" "$SONARR_KEY" '{"path":"/data/media/tv-guests"}')"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added Sonarr guest root folder /data/media/tv-guests"
        else
            log_err "Failed to add Sonarr guest root folder (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Sonarr guest root folder /data/media/tv-guests already configured"
fi

# Download client
existing_dl=$(fetch_existing "http://sonarr:8989/api/v3/downloadclient" "$SONARR_KEY" "Sonarr download clients") || exit 1
sonarr_dl_exists=$(echo "$existing_dl" | jq -r '.[] | select(.name == "Transmission") | .id')

if [ -z "$sonarr_dl_exists" ]; then
    sonarr_dl_payload=$(cat <<SDEOF
{
  "enable": true,
  "protocol": "torrent",
  "priority": 1,
  "removeCompletedDownloads": false,
  "removeFailedDownloads": false,
  "name": "Transmission",
  "implementation": "Transmission",
  "configContract": "TransmissionSettings",
  "fields": [
    {"name": "host", "value": "transmission"},
    {"name": "port", "value": 9091},
    {"name": "useSsl", "value": false},
    {"name": "urlBase", "value": "/transmission/rpc"},
    {"name": "tvCategory", "value": "tv-sonarr"},
    {"name": "recentTvPriority", "value": 0},
    {"name": "olderTvPriority", "value": 0},
    {"name": "addPaused", "value": false}
  ],
  "tags": []
}
SDEOF
)
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add Transmission download client to Sonarr"
    else
        parse_response "$(api_call POST "http://sonarr:8989/api/v3/downloadclient" "$SONARR_KEY" "$sonarr_dl_payload")"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added Transmission as Sonarr download client"
        else
            log_err "Failed to add Transmission to Sonarr (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Transmission already configured in Sonarr"
fi

# --- Section 6: Configure Radarr ---

echo ""
log_info "=== Configuring Radarr ==="

# Root folder
existing_roots=$(fetch_existing "http://radarr:7878/api/v3/rootfolder" "$RADARR_KEY" "Radarr root folders") || exit 1
radarr_root_exists=$(echo "$existing_roots" | jq -r '.[] | select(.path == "/data/media/movies") | .id')

if [ -z "$radarr_root_exists" ]; then
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add Radarr root folder /data/media/movies"
    else
        parse_response "$(api_call POST "http://radarr:7878/api/v3/rootfolder" "$RADARR_KEY" '{"path":"/data/media/movies"}')"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added Radarr root folder /data/media/movies"
        else
            log_err "Failed to add Radarr root folder (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Radarr root folder /data/media/movies already configured"
fi

# Guest root folder
radarr_guest_root=$(echo "$existing_roots" | jq -r '.[] | select(.path == "/data/media/movies-guests") | .id')
if [ -z "$radarr_guest_root" ]; then
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add Radarr guest root folder /data/media/movies-guests"
    else
        parse_response "$(api_call POST "http://radarr:7878/api/v3/rootfolder" "$RADARR_KEY" '{"path":"/data/media/movies-guests"}')"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added Radarr guest root folder /data/media/movies-guests"
        else
            log_err "Failed to add Radarr guest root folder (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Radarr guest root folder /data/media/movies-guests already configured"
fi

# Download client
existing_dl=$(fetch_existing "http://radarr:7878/api/v3/downloadclient" "$RADARR_KEY" "Radarr download clients") || exit 1
radarr_dl_exists=$(echo "$existing_dl" | jq -r '.[] | select(.name == "Transmission") | .id')

if [ -z "$radarr_dl_exists" ]; then
    radarr_dl_payload=$(cat <<RDEOF
{
  "enable": true,
  "protocol": "torrent",
  "priority": 1,
  "removeCompletedDownloads": false,
  "removeFailedDownloads": false,
  "name": "Transmission",
  "implementation": "Transmission",
  "configContract": "TransmissionSettings",
  "fields": [
    {"name": "host", "value": "transmission"},
    {"name": "port", "value": 9091},
    {"name": "useSsl", "value": false},
    {"name": "urlBase", "value": "/transmission/rpc"},
    {"name": "movieCategory", "value": "radarr"},
    {"name": "recentMoviePriority", "value": 0},
    {"name": "olderMoviePriority", "value": 0},
    {"name": "addPaused", "value": false}
  ],
  "tags": []
}
RDEOF
)
    if $DRY_RUN; then
        log_info "[DRY RUN] Would add Transmission download client to Radarr"
    else
        parse_response "$(api_call POST "http://radarr:7878/api/v3/downloadclient" "$RADARR_KEY" "$radarr_dl_payload")"
        if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
            log_ok "Added Transmission as Radarr download client"
        else
            log_err "Failed to add Transmission to Radarr (HTTP $RESP_CODE): $RESP_BODY"
        fi
    fi
else
    log_ok "Transmission already configured in Radarr"
fi

# --- Section 7: Configure Transmission seed limits ---

echo ""
log_info "=== Configuring Transmission ==="

if $DRY_RUN; then
    log_info "[DRY RUN] Would set seed ratio=2.0, idle seeding limit=disabled (per-indexer seed times used instead)"
else
    # `|| SESSION_ID=""`: this doesn't fit fetch_existing's "GET a JSON
    # resource" shape (it extracts a raw response header, not a body), but
    # needs the same guard - a transport failure here would otherwise abort
    # the script under set -e instead of falling through to the existing
    # "Could not get Transmission session ID" handling below. Timeouts
    # added too, matching api_call's bounds for consistency.
    SESSION_ID=$(curl -si --connect-timeout 5 --max-time 30 http://transmission:9091/transmission/rpc 2>/dev/null | grep -i 'X-Transmission-Session-Id:' | head -1 | awk '{print $2}' | tr -cd 'a-zA-Z0-9') || SESSION_ID=""
    if [ -n "$SESSION_ID" ]; then
        # Same guard as above: without `|| result=""`, a transport failure
        # here would abort under set -e instead of reaching the existing
        # HTTP-status check below (which already correctly handles a
        # non-200 code, including the empty/"000" case this produces).
        result=$(curl -s --connect-timeout 5 --max-time 30 -w '\n%{http_code}' -X POST http://transmission:9091/transmission/rpc \
            -H "X-Transmission-Session-Id: $SESSION_ID" \
            -H "Content-Type: application/json" \
            -d '{"method":"session-set","arguments":{"seedRatioLimited":true,"seedRatioLimit":2.0,"idle-seeding-limit-enabled":false}}') || result=""
        code=$(echo "$result" | tail -1)
        if [ "$code" = "200" ]; then
            log_ok "Set Transmission seed limits (ratio=2.0, idle seeding limit=disabled)"
        else
            log_err "Failed to set Transmission seed limits (HTTP $code)"
        fi
    else
        log_err "Could not get Transmission session ID"
    fi
fi

# --- Section 8: Email notifications ---

echo ""
log_info "=== Configuring Email Notifications ==="

SMTP_SERVER="${SMTP_SERVER:-}"
SMTP_PORT="${SMTP_PORT:-}"
SMTP_USER="${SMTP_USER:-}"
SMTP_PASSWORD="${SMTP_PASSWORD:-}"
SMTP_FROM="${SMTP_FROM:-}"
SMTP_TO="${SMTP_TO:-}"
SEERR_SENDER_NAME="${SEERR_SENDER_NAME:-}"

if [ -z "$SMTP_USER" ] || [ -z "$SMTP_PASSWORD" ] || [ -z "$SMTP_FROM" ]; then
    log_warn "SMTP credentials not set in .env — skipping email notifications"
    log_warn "Set SMTP_USER, SMTP_PASSWORD, and SMTP_FROM in .env and re-run"
else
    SMTP_SERVER="${SMTP_SERVER:-smtp-relay.brevo.com}"
    SMTP_PORT="${SMTP_PORT:-587}"
    SEERR_SENDER_NAME="${SEERR_SENDER_NAME:-Media Server}"

    # Build recipient array for Sonarr/Radarr (JSON array of strings)
    SMTP_TO_JSON=$(echo "$SMTP_TO" | tr ',' '\n' | sed 's/^ *//;s/ *$//' | jq -R . | jq -s .)

    # Sonarr email notification
    existing_notif=$(fetch_existing "http://sonarr:8989/api/v3/notification" "$SONARR_KEY" "Sonarr notifications") || exit 1
    sonarr_email_exists=$(echo "$existing_notif" | jq -r '.[] | select(.name == "Email") | .id')

    if [ -z "$sonarr_email_exists" ]; then
        sonarr_email_payload=$(jq -n \
            --arg server "$SMTP_SERVER" \
            --argjson port "$SMTP_PORT" \
            --arg user "$SMTP_USER" \
            --arg pass "$SMTP_PASSWORD" \
            --arg from "${SERVER_NAME:-Media Server} <$SMTP_FROM>" \
            --argjson to "$SMTP_TO_JSON" \
            '{
                name: "Email",
                implementation: "Email",
                configContract: "EmailSettings",
                onGrab: false,
                onImportComplete: true,
                onUpgrade: true,
                onHealthIssue: true,
                fields: [
                    {name: "server", value: $server},
                    {name: "port", value: $port},
                    {name: "useEncryption", value: 0},
                    {name: "username", value: $user},
                    {name: "password", value: $pass},
                    {name: "from", value: $from},
                    {name: "to", value: $to}
                ]
            }')
        if $DRY_RUN; then
            log_info "[DRY RUN] Would add email notification to Sonarr"
        else
            parse_response "$(api_call POST "http://sonarr:8989/api/v3/notification" "$SONARR_KEY" "$sonarr_email_payload")"
            if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
                log_ok "Added email notification to Sonarr"
            else
                log_err "Failed to add email notification to Sonarr (HTTP $RESP_CODE): $RESP_BODY"
            fi
        fi
    else
        log_ok "Email notification already configured in Sonarr"
    fi

    # Radarr email notification
    existing_notif=$(fetch_existing "http://radarr:7878/api/v3/notification" "$RADARR_KEY" "Radarr notifications") || exit 1
    radarr_email_exists=$(echo "$existing_notif" | jq -r '.[] | select(.name == "Email") | .id')

    if [ -z "$radarr_email_exists" ]; then
        radarr_email_payload=$(jq -n \
            --arg server "$SMTP_SERVER" \
            --argjson port "$SMTP_PORT" \
            --arg user "$SMTP_USER" \
            --arg pass "$SMTP_PASSWORD" \
            --arg from "${SERVER_NAME:-Media Server} <$SMTP_FROM>" \
            --argjson to "$SMTP_TO_JSON" \
            '{
                name: "Email",
                implementation: "Email",
                configContract: "EmailSettings",
                onGrab: false,
                onImportComplete: true,
                onUpgrade: true,
                onHealthIssue: true,
                fields: [
                    {name: "server", value: $server},
                    {name: "port", value: $port},
                    {name: "useEncryption", value: 0},
                    {name: "username", value: $user},
                    {name: "password", value: $pass},
                    {name: "from", value: $from},
                    {name: "to", value: $to}
                ]
            }')
        if $DRY_RUN; then
            log_info "[DRY RUN] Would add email notification to Radarr"
        else
            parse_response "$(api_call POST "http://radarr:7878/api/v3/notification" "$RADARR_KEY" "$radarr_email_payload")"
            if [ "$RESP_CODE" = "200" ] || [ "$RESP_CODE" = "201" ]; then
                log_ok "Added email notification to Radarr"
            else
                log_err "Failed to add email notification to Radarr (HTTP $RESP_CODE): $RESP_BODY"
            fi
        fi
    else
        log_ok "Email notification already configured in Radarr"
    fi

    # Seerr email notification
    if [ -z "${SEERR_API_KEY:-}" ]; then
        log_warn "SEERR_API_KEY not set in .env — skipping Seerr email notification config"
    else
        seerr_settings=$(fetch_existing "http://seerr:5055/api/v1/settings/notifications/email" "$SEERR_API_KEY" "Seerr email notification settings") || exit 1
        seerr_email_enabled=$(echo "$seerr_settings" | jq -r '.enabled // false' 2>/dev/null)

        if [ "$seerr_email_enabled" = "true" ]; then
            log_ok "Email notification already configured in Seerr"
        else
            seerr_email_payload=$(jq -n \
                --arg from "$SMTP_FROM" \
                --arg host "$SMTP_SERVER" \
                --argjson port "$SMTP_PORT" \
                --arg sender "$SEERR_SENDER_NAME" \
                --arg user "$SMTP_USER" \
                --arg pass "$SMTP_PASSWORD" \
                '{
                    enabled: true,
                    embedPoster: true,
                    options: {
                        userEmailRequired: true,
                        emailFrom: $from,
                        smtpHost: $host,
                        smtpPort: $port,
                        secure: false,
                        ignoreTls: false,
                        requireTls: false,
                        allowSelfSigned: false,
                        senderName: $sender,
                        authUser: $user,
                        authPass: $pass
                    },
                    types: 4062
                }')
            if $DRY_RUN; then
                log_info "[DRY RUN] Would configure email notification in Seerr"
            else
                seerr_result=$(curl -s -w '\n%{http_code}' -X POST \
                    "http://seerr:5055/api/v1/settings/notifications/email" \
                    -H "X-Api-Key: $SEERR_API_KEY" \
                    -H "Content-Type: application/json" \
                    -d "$seerr_email_payload")
                seerr_code=$(echo "$seerr_result" | tail -1)
                if [ "$seerr_code" = "200" ] || [ "$seerr_code" = "201" ]; then
                    log_ok "Configured email notification in Seerr"
                else
                    log_err "Failed to configure Seerr email (HTTP $seerr_code)"
                fi
            fi
        fi
    fi
fi

# --- Section 9: Enable Radarr/Sonarr sync in Seerr ---
# Required for media availability status in Seerr's UI - unrelated to SMTP,
# so this must not be nested inside the email-notifications block above (it
# used to be, which meant a deployment without SMTP configured never got
# this enabled at all).

echo ""
if [ -z "${SEERR_API_KEY:-}" ]; then
    log_warn "SEERR_API_KEY not set in .env — skipping Seerr Radarr/Sonarr sync config"
else
    log_info "Enabling Radarr/Sonarr sync in Seerr..."
    SEERR_URL="http://seerr:5055"
    RADARR_FIELDS='["name","hostname","port","apiKey","useSsl","activeProfileId","activeProfileName","activeDirectory","is4k","minimumAvailability","isDefault","externalUrl","syncEnabled","preventSearch"]'
    SONARR_FIELDS='["name","hostname","port","apiKey","useSsl","activeProfileId","activeProfileName","activeDirectory","activeLanguageProfileId","is4k","isDefault","externalUrl","syncEnabled","preventSearch","enableSeasonFolders"]'

    for svc in radarr sonarr; do
        configs=$(curl -sf -H "X-Api-Key: $SEERR_API_KEY" "$SEERR_URL/api/v1/settings/$svc" 2>/dev/null) || continue
        if [ "$svc" = "radarr" ]; then FIELDS="$RADARR_FIELDS"; else FIELDS="$SONARR_FIELDS"; fi

        echo "$configs" | jq -c '.[]' | while read -r cfg; do
            cfg_id=$(echo "$cfg" | jq -r '.id')
            cfg_name=$(echo "$cfg" | jq -r '.name')
            sync=$(echo "$cfg" | jq -r '.syncEnabled')
            if [ "$sync" != "true" ]; then
                payload=$(echo "$cfg" | jq --argjson fields "$FIELDS" '[to_entries[] | select(.key as $k | $fields | index($k))] | from_entries | .syncEnabled = true')
                if $DRY_RUN; then
                    log_info "[DRY RUN] Would enable sync for $svc '$cfg_name'"
                else
                    resp_code=$(curl -s -o /dev/null -w '%{http_code}' -X PUT \
                        "$SEERR_URL/api/v1/settings/$svc/$cfg_id" \
                        -H "X-Api-Key: $SEERR_API_KEY" \
                        -H "Content-Type: application/json" -d "$payload")
                    if [ "$resp_code" = "200" ]; then
                        log_ok "Enabled sync for $svc '$cfg_name'"
                    else
                        log_err "Failed to enable sync for $svc '$cfg_name' (HTTP $resp_code)"
                    fi
                fi
            else
                log_ok "Sync already enabled for $svc '$cfg_name'"
            fi
        done
    done
fi

# --- Section 10: Guest media directories and Jellyfin guest libraries ---

echo ""
log_info "=== Setting up guest media directories ==="

MEDIA_ROOT="${MEDIA_ROOT:-/mnt/mediaserver}"
for dir in "$MEDIA_ROOT/media/movies-guests" "$MEDIA_ROOT/media/tv-guests" "$MEDIA_ROOT/media/youtube"; do
    if [ ! -d "$dir" ]; then
        if $DRY_RUN; then
            log_info "[DRY RUN] Would create $dir"
        else
            mkdir -p "$dir" && log_ok "Created $dir" || log_err "Failed to create $dir"
        fi
    else
        log_ok "$dir already exists"
    fi
done

# Jellyfin refuses to scan a library root that is completely empty ("Library
# folder ... is inaccessible or empty, skipping" - a guard against wiping a
# library when its disk isn't mounted). Deleting the last YouTube channel in
# Pinchflat-NGX would otherwise leave its stale items in Jellyfin forever.
# A hidden marker on the media disk keeps /youtube non-empty and still keeps
# that guard working: with the disk unmounted the marker is gone too.
if [ ! -e "$MEDIA_ROOT/media/youtube/.keep" ]; then
    if $DRY_RUN; then
        log_info "[DRY RUN] Would create $MEDIA_ROOT/media/youtube/.keep"
    else
        : > "$MEDIA_ROOT/media/youtube/.keep" && log_ok "Created $MEDIA_ROOT/media/youtube/.keep" \
            || log_err "Failed to create $MEDIA_ROOT/media/youtube/.keep"
    fi
fi

# Create Jellyfin guest libraries (requires JELLYFIN_API_KEY)
JELLYFIN_KEY="${JELLYFIN_API_KEY:-}"
JELLYFIN_URL="http://jellyfin:8096"

if [ -n "$JELLYFIN_KEY" ]; then
    log_info "=== Configuring Jellyfin guest libraries ==="
    JHEADERS="-H X-Emby-Token:$JELLYFIN_KEY"
    existing_libs=$(curl -sf $JHEADERS "$JELLYFIN_URL/Library/VirtualFolders" 2>/dev/null || echo "[]")

    # Guest Movies library
    if ! echo "$existing_libs" | jq -e '.[] | select(.Name=="Guest Movies")' >/dev/null 2>&1; then
        if $DRY_RUN; then
            log_info "[DRY RUN] Would create Jellyfin 'Guest Movies' library"
        else
            resp_code=$(curl -s -o /dev/null -w '%{http_code}' -X POST $JHEADERS \
                "$JELLYFIN_URL/Library/VirtualFolders?name=Guest+Movies&collectionType=movies&refreshLibrary=false" \
                -H "Content-Type: application/json" -d '{}')
            if [ "$resp_code" = "200" ] || [ "$resp_code" = "204" ]; then
                # Add path separately (PathInfos in creation body is ignored by Jellyfin)
                curl -s -o /dev/null -X POST $JHEADERS \
                    "$JELLYFIN_URL/Library/VirtualFolders/Paths?refreshLibrary=false" \
                    -H "Content-Type: application/json" \
                    -d '{"Name":"Guest Movies","PathInfo":{"Path":"/movies-guests"}}'
                log_ok "Created Jellyfin 'Guest Movies' library (/movies-guests)"
            else
                log_err "Failed to create Guest Movies library (HTTP $resp_code)"
            fi
        fi
    else
        log_ok "Jellyfin 'Guest Movies' library already exists"
    fi

    # Guest TV Shows library
    if ! echo "$existing_libs" | jq -e '.[] | select(.Name=="Guest TV Shows")' >/dev/null 2>&1; then
        if $DRY_RUN; then
            log_info "[DRY RUN] Would create Jellyfin 'Guest TV Shows' library"
        else
            resp_code=$(curl -s -o /dev/null -w '%{http_code}' -X POST $JHEADERS \
                "$JELLYFIN_URL/Library/VirtualFolders?name=Guest+TV+Shows&collectionType=tvshows&refreshLibrary=false" \
                -H "Content-Type: application/json" -d '{}')
            if [ "$resp_code" = "200" ] || [ "$resp_code" = "204" ]; then
                curl -s -o /dev/null -X POST $JHEADERS \
                    "$JELLYFIN_URL/Library/VirtualFolders/Paths?refreshLibrary=false" \
                    -H "Content-Type: application/json" \
                    -d '{"Name":"Guest TV Shows","PathInfo":{"Path":"/tv-guests"}}'
                log_ok "Created Jellyfin 'Guest TV Shows' library (/tv-guests)"
            else
                log_err "Failed to create Guest TV Shows library (HTTP $resp_code)"
            fi
        fi
    else
        log_ok "Jellyfin 'Guest TV Shows' library already exists"
    fi

    # YouTube library (Pinchflat-NGX downloads, mounted read-only at /youtube).
    # Metadata comes only from the NFO/images Pinchflat-NGX writes next to each
    # video: internet fetchers are disabled for every type, or Jellyfin would
    # match channel names against TVDB/TMDB and relabel them as unrelated
    # shows. Guests never see it - their users have EnableAllFolders=false
    # with an explicit EnabledFolders list. The directory itself is created
    # (and chowned to PUID:PGID) by the pinchflat-ngx container on start.
    if ! echo "$existing_libs" | jq -e '.[] | select(.Name=="YouTube")' >/dev/null 2>&1; then
        if $DRY_RUN; then
            log_info "[DRY RUN] Would create Jellyfin 'YouTube' library"
        else
            resp_code=$(curl -s -o /dev/null -w '%{http_code}' -X POST $JHEADERS \
                "$JELLYFIN_URL/Library/VirtualFolders?name=YouTube&collectionType=tvshows&refreshLibrary=false" \
                -H "Content-Type: application/json" \
                -d '{"LibraryOptions":{"EnableInternetProviders":false,"SaveLocalMetadata":false,"EnableRealtimeMonitor":false,"EnableTrickplayImageExtraction":false,"ExtractTrickplayImagesDuringLibraryScan":false,"TypeOptions":[{"Type":"Series","MetadataFetchers":[],"ImageFetchers":[]},{"Type":"Season","MetadataFetchers":[],"ImageFetchers":[]},{"Type":"Episode","MetadataFetchers":[],"ImageFetchers":[]}]}}')
            if [ "$resp_code" = "200" ] || [ "$resp_code" = "204" ]; then
                curl -s -o /dev/null -X POST $JHEADERS \
                    "$JELLYFIN_URL/Library/VirtualFolders/Paths?refreshLibrary=false" \
                    -H "Content-Type: application/json" \
                    -d '{"Name":"YouTube","PathInfo":{"Path":"/youtube"}}'
                log_ok "Created Jellyfin 'YouTube' library (/youtube, NFO-only metadata)"
            else
                log_err "Failed to create YouTube library (HTTP $resp_code)"
            fi
        fi
    else
        log_ok "Jellyfin 'YouTube' library already exists"
    fi

    # Custom CSS (scripts/jellyfin-custom.css): clamps long episode overviews
    # in list views. Only written while Jellyfin has no custom CSS at all, so a
    # re-run never overwrites CSS someone changed in the dashboard.
    CSS_FILE="$SCRIPT_DIR/jellyfin-custom.css"
    branding=$(curl -sf $JHEADERS "$JELLYFIN_URL/System/Configuration/branding" 2>/dev/null || echo "")
    if [ -z "$branding" ]; then
        log_err "Failed to read Jellyfin branding config"
    elif [ ! -r "$CSS_FILE" ]; then
        log_err "Custom CSS file not found: $CSS_FILE"
    else
        current_css=$(jq -r '.CustomCss // ""' <<< "$branding")
        if [ "$current_css" = "$(cat "$CSS_FILE")" ]; then
            log_ok "Jellyfin custom CSS already up to date"
        elif [ -n "$current_css" ]; then
            log_warn "Jellyfin already has different custom CSS — leaving it; compare with $CSS_FILE by hand"
        elif $DRY_RUN; then
            log_info "[DRY RUN] Would set Jellyfin custom CSS from $CSS_FILE"
        else
            resp_code=$(jq --rawfile css "$CSS_FILE" '.CustomCss = $css' <<< "$branding" \
                | curl -s -o /dev/null -w '%{http_code}' -X POST $JHEADERS \
                    "$JELLYFIN_URL/System/Configuration/branding" \
                    -H "Content-Type: application/json" --data-binary @-) || true
            if [ "$resp_code" = "200" ] || [ "$resp_code" = "204" ]; then
                log_ok "Set Jellyfin custom CSS (clamped episode overviews)"
            else
                log_err "Failed to set Jellyfin custom CSS (HTTP $resp_code)"
            fi
        fi
    fi
else
    log_warn "JELLYFIN_API_KEY not set — skipping guest/YouTube library creation and custom CSS"
fi

# --- Section 11: Summary ---

echo ""
echo "=== Setup Summary ==="
echo ""

if [ $ERRORS -gt 0 ]; then
    log_warn "Completed with $ERRORS error(s) — review messages above"
else
    log_ok "All automated steps completed successfully"
fi

echo ""
echo "Remaining manual steps:"
echo "  1. Jellyfin: Complete setup wizard at http://jellyfin:8096 (via browser)"
echo "  2. Seerr: Complete setup wizard at http://seerr:5055"
echo "  3. Seerr guest users: Automatically configured via status page invite flow"
echo ""

exit $ERRORS
