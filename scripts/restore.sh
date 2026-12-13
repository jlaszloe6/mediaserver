#!/bin/bash
# restore.sh - Restore service configs from a NAS backup
#
# Designed to run on the HOST (not inside a container), since during a
# disaster recovery the containers are likely down.
#
# Usage:
#   ./scripts/restore.sh --list              List available backups
#   ./scripts/restore.sh                     Restore latest backup
#   ./scripts/restore.sh backup-XXX.tar.gz   Restore specific backup
#   ./scripts/restore.sh --dry-run           Show what would be restored
#   ./scripts/restore.sh --force             Overwrite existing .env
#   ./scripts/restore.sh --allow-unverified  Allow an encrypted backup with no .hmac sidecar

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

DRY_RUN=false
FORCE=false
ALLOW_UNVERIFIED=false
TARGET_BACKUP=""

for arg in "$@"; do
    case "$arg" in
        --list) LIST_MODE=true ;;
        --dry-run) DRY_RUN=true ;;
        --force) FORCE=true ;;
        --allow-unverified) ALLOW_UNVERIFIED=true ;;
        --help|-h) HELP=true ;;
        backup-*) TARGET_BACKUP="$arg" ;;
    esac
done

if [ "${HELP:-false}" = true ]; then
    echo "Usage: $0 [OPTIONS] [backup-YYYYMMDD-HHMMSS.tar.gz]"
    echo ""
    echo "Options:"
    echo "  --list               List available backups"
    echo "  --dry-run            Show what would be restored without making changes"
    echo "  --force              Overwrite existing .env file"
    echo "  --allow-unverified   Allow an encrypted backup with no .hmac sidecar"
    echo "                       (only backups made before backup.sh started writing"
    echo "                       sidecars should ever need this)"
    echo "  --help               Show this help"
    echo ""
    echo "If no backup file is specified, restores the latest backup."
    exit 0
fi

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

# --- Find backup directory ---

# Try loading .env for BACKUP_DIR/MEDIA_ROOT
if [ -f "$PROJECT_DIR/.env" ]; then
    set -a
    source "$PROJECT_DIR/.env"
    set +a
fi

BACKUP_DIR="${BACKUP_DIR:-${BACKUP_HOST_DIR:-${MEDIA_ROOT:-/mnt/mediaserver}/backups}}"

if [ ! -d "$BACKUP_DIR" ]; then
    echo "ERROR: Backup directory not found: $BACKUP_DIR" >&2
    echo "Make sure BACKUP_HOST_DIR (or its backing storage, e.g. the NAS) is mounted" >&2
    exit 1
fi

# --- List mode ---

if [ "${LIST_MODE:-false}" = true ]; then
    echo "Available backups in $BACKUP_DIR:"
    echo ""
    if ls "$BACKUP_DIR"/backup-*.tar.gz* 2>/dev/null | grep -qv '\.hmac$'; then
        ls -lht "$BACKUP_DIR"/backup-*.tar.gz* | grep -v '\.hmac$' | awk '{printf "  %-44s %s\n", $NF, $5}'
        echo ""
        total=$(ls "$BACKUP_DIR"/backup-*.tar.gz* | grep -cv '\.hmac$')
        total_size=$(du -sh "$BACKUP_DIR" 2>/dev/null | cut -f1)
        echo "$total backup(s), $total_size total"
    else
        echo "  (none)"
    fi
    exit 0
fi

# --- Select backup ---

if [ -n "$TARGET_BACKUP" ]; then
    BACKUP_FILE="$BACKUP_DIR/$TARGET_BACKUP"
    if [ ! -f "$BACKUP_FILE" ] || [[ "$BACKUP_FILE" == *.hmac ]]; then
        echo "ERROR: Backup not found: $BACKUP_FILE" >&2
        echo "Run '$0 --list' to see available backups" >&2
        exit 1
    fi
else
    # Exclude .hmac sidecar files — they sort newest (written right after
    # their backup) and would otherwise be picked as "the latest backup".
    # `|| true`: if every file present is a .hmac sidecar (e.g. orphaned
    # after manual cleanup), grep -v finds nothing to output and exits 1;
    # under this script's pipefail that would abort via errexit before the
    # -z check below gets a chance to print its own "no backups" message.
    BACKUP_FILE="$(ls -t "$BACKUP_DIR"/backup-*.tar.gz* 2>/dev/null | grep -v '\.hmac$' | head -1 || true)"
    if [ -z "$BACKUP_FILE" ]; then
        echo "ERROR: No backups found in $BACKUP_DIR" >&2
        exit 1
    fi
fi

BACKUP_NAME="$(basename "$BACKUP_FILE")"
BACKUP_SIZE="$(du -sh "$BACKUP_FILE" | cut -f1)"

log "Selected backup: $BACKUP_NAME ($BACKUP_SIZE)"

# --- Decrypt if needed ---
# Encrypted backups (backup-*.tar.gz.enc) are the norm since backup.sh made
# encryption mandatory. Older plaintext backup-*.tar.gz files (from before
# that change) are still supported for restore.

RESTORE_TMPDIR=""
cleanup_restore_tmpdir() {
    [ -n "$RESTORE_TMPDIR" ] && rm -rf "$RESTORE_TMPDIR"
}
trap cleanup_restore_tmpdir EXIT

TAR_FILE="$BACKUP_FILE"
if [[ "$BACKUP_FILE" == *.enc ]]; then
    if [ -z "${BACKUP_ENCRYPTION_KEY:-}" ]; then
        echo "ERROR: $BACKUP_NAME is encrypted but BACKUP_ENCRYPTION_KEY is not set in .env" >&2
        exit 1
    fi

    RESTORE_TMPDIR="$(mktemp -d)"
    chmod 700 "$RESTORE_TMPDIR"

    # Verify the HMAC sidecar (if present) before touching the ciphertext at
    # all - this is the only thing standing between a tampered/corrupted
    # backup and CBC silently decrypting it to garbage (or, via bit-flipping,
    # attacker-influenced plaintext). Older backups predate this sidecar and
    # have no way to be verified - proceed with a warning rather than
    # refusing to restore backups made before this feature existed.
    #
    # Same HKDF-Extract-style derivation as backup.sh: a fixed public label
    # plays HMAC's "key" role and BACKUP_ENCRYPTION_KEY plays the "message"
    # role, read from a 600-permission temp file rather than passed as a
    # CLI argument - keeps the master secret out of `ps`/`/proc/<pid>/cmdline`.
    # The derived MAC_KEY still has to go on argv for the tag comparison
    # itself (openssl's dgst has no argv-free way to supply an HMAC key),
    # a much smaller residual since it can only forge this integrity check,
    # not decrypt anything or recover the master key.
    HMAC_FILE="$BACKUP_FILE.hmac"
    if [ -f "$HMAC_FILE" ]; then
        KEY_TMPFILE="$RESTORE_TMPDIR/key"
        printf '%s' "$BACKUP_ENCRYPTION_KEY" > "$KEY_TMPFILE"
        MAC_KEY="$(openssl dgst -sha256 -hmac 'mediaserver-backup-hmac-v1' "$KEY_TMPFILE" | awk '{print $NF}')"
        rm -f "$KEY_TMPFILE"
        ACTUAL_HMAC="$(openssl dgst -sha256 -hmac "$MAC_KEY" "$BACKUP_FILE" | awk '{print $NF}')"
        EXPECTED_HMAC="$(cat "$HMAC_FILE")"
        if [ "$ACTUAL_HMAC" != "$EXPECTED_HMAC" ]; then
            echo "ERROR: HMAC verification failed for $BACKUP_NAME — the backup is corrupted or has been tampered with." >&2
            echo "Refusing to restore. If BACKUP_ENCRYPTION_KEY was recently rotated, this is expected — restore with the key used to create this specific backup." >&2
            exit 1
        fi
        log "HMAC verified — backup is intact and authentic"
    elif [ "$ALLOW_UNVERIFIED" = true ]; then
        log "WARNING: no .hmac sidecar found for $BACKUP_NAME — proceeding unverified (--allow-unverified was passed)"
    else
        # Fail closed by default: a missing sidecar could mean a genuinely
        # legacy backup (made before backup.sh started writing them), but it
        # could just as easily mean someone with write access to the backup
        # directory stripped it to force this exact fallback path and bypass
        # integrity checking entirely. Require an explicit, deliberate
        # override rather than silently downgrading to unverified.
        echo "ERROR: $BACKUP_NAME is encrypted but has no .hmac integrity sidecar." >&2
        echo "This is expected only for backups made before backup.sh started writing sidecars." >&2
        echo "If you're sure this backup is legitimate, re-run with --allow-unverified." >&2
        exit 1
    fi

    TAR_FILE="$RESTORE_TMPDIR/decrypted.tar.gz"
    if ! openssl enc -d -aes-256-cbc -pbkdf2 -in "$BACKUP_FILE" -out "$TAR_FILE" -pass env:BACKUP_ENCRYPTION_KEY 2>/dev/null; then
        echo "ERROR: Decryption failed — check BACKUP_ENCRYPTION_KEY matches the key used to create this backup" >&2
        exit 1
    fi
    log "Decrypted $BACKUP_NAME"
fi

# Sanity-check the archive itself before trusting it with a live restore:
# catches truncation/corruption (or a wrong key that decrypted to noise
# without openssl itself erroring) that HMAC verification wouldn't have
# caught on an unverified legacy backup, and that would otherwise only
# surface mid-restore after containers are already stopped.
if ! tar -tzf "$TAR_FILE" >/dev/null 2>&1; then
    echo "ERROR: $BACKUP_NAME is not a valid tar.gz archive (wrong key, corruption, or truncated file)" >&2
    exit 1
fi
# pipefail is disabled for this check only: grep -q exits as soon as it
# finds a match, which sends SIGPIPE to tar while it's still listing later
# entries - under pipefail that makes the pipeline report failure even
# though the manifest genuinely was found. Using the pipeline as an `if`
# condition (rather than a bare statement) also keeps a real "not found"
# from tripping errexit before this script gets to print its own message.
set +o pipefail
if tar -tzf "$TAR_FILE" | grep -q '^\(\./\)\?manifest\.txt$'; then
    manifest_found=true
else
    manifest_found=false
fi
set -o pipefail
if [ "$manifest_found" = false ]; then
    echo "ERROR: $BACKUP_NAME has no manifest.txt — does not look like a backup produced by backup.sh" >&2
    exit 1
fi
log "Archive contents verified (valid tar.gz, manifest present)"

# --- Dry run ---

if [ "$DRY_RUN" = true ]; then
    log "DRY RUN — no changes will be made"
    echo ""
    log "Would restore from: $BACKUP_FILE"
    log "Project directory: $PROJECT_DIR"
    echo ""
    log "Archive contents:"
    # `|| true`: head closes its input after 50 lines for any archive with
    # more entries than that (the normal case), which sends tar SIGPIPE -
    # under this script's `pipefail`, that would otherwise abort the whole
    # dry-run via errexit even though nothing actually went wrong.
    tar -tzf "$TAR_FILE" | head -50 || true
    echo ""

    # Check manifest
    STAGING="/tmp/restore-preview-$$"
    mkdir -p "$STAGING"
    tar -xzf "$TAR_FILE" -C "$STAGING" manifest.txt 2>/dev/null || true
    if [ -f "$STAGING/manifest.txt" ]; then
        log "Manifest:"
        cat "$STAGING/manifest.txt"
    fi
    rm -rf "$STAGING"

    echo ""
    if [ -f "$PROJECT_DIR/.env" ] && [ "$FORCE" != true ]; then
        log ".env exists — would NOT overwrite (use --force to overwrite)"
    else
        log ".env would be restored"
    fi
    log "Would stop all containers, extract configs, restore SQLite backups, start containers"
    exit 0
fi

# --- Confirmation ---

echo ""
echo "This will:"
echo "  1. Stop all containers (docker compose down)"
echo "  2. Replace ./config/ with backup contents"
echo "  3. Restore SQLite database backups"
if [ ! -f "$PROJECT_DIR/.env" ] || [ "$FORCE" = true ]; then
    echo "  4. Restore .env file"
fi
echo "  5. Start all containers"
echo ""
read -rp "Continue? [y/N] " confirm
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    log "Aborted"
    exit 0
fi

# --- Stop containers ---

log "Stopping containers..."
cd "$PROJECT_DIR"
docker compose down 2>/dev/null || log "docker compose down failed (containers may already be stopped)"

# --- Extract backup ---

STAGING="/tmp/restore-$$"
mkdir -p "$STAGING"

log "Extracting backup..."
tar -xzf "$TAR_FILE" -C "$STAGING"

# Show manifest if present
if [ -f "$STAGING/manifest.txt" ]; then
    log "Backup manifest:"
    cat "$STAGING/manifest.txt" | sed 's/^/  /'
    echo ""
fi

# --- Restore configs ---

log "Restoring config directories..."
mkdir -p "$PROJECT_DIR/config"
tar -xf "$STAGING/configs.tar" -C "$PROJECT_DIR/config"

# --- Restore .env ---

if [ ! -f "$PROJECT_DIR/.env" ] || [ "$FORCE" = true ]; then
    if [ -f "$STAGING/.env" ]; then
        cp "$STAGING/.env" "$PROJECT_DIR/.env"
        log "Restored .env"
    fi
else
    log "Skipping .env (already exists, use --force to overwrite)"
fi

# --- Restore SQLite backups ---

log "Restoring SQLite databases..."

# Mapping: backup_file -> config_path/db_name
restore_db() {
    local backup_file="$1"
    local target="$2"
    local name="$3"

    if [ -f "$STAGING/$backup_file" ]; then
        target_dir="$(dirname "$PROJECT_DIR/config/$target")"
        mkdir -p "$target_dir"
        cp "$STAGING/$backup_file" "$PROJECT_DIR/config/$target"
        log "  $name: restored"
    fi
}

restore_db "sonarr.db.backup"       "sonarr/sonarr.db"           "sonarr"
restore_db "radarr.db.backup"       "radarr/radarr.db"           "radarr"
restore_db "prowlarr.db.backup"     "prowlarr/prowlarr.db"       "prowlarr"
restore_db "jellyfin.db.backup"     "jellyfin/data/data/jellyfin.db"  "jellyfin"
restore_db "statuspage.db.backup"   "statuspage/statuspage.db"   "statuspage"
restore_db "pinchflat-ngx.db.backup" "pinchflat-ngx/db/pinchflat.db" "pinchflat-ngx"

# --- Restore SSH deploy keys ---

if [ -d "$STAGING/ssh-keys" ]; then
    mkdir -p "$PROJECT_DIR/.ssh"
    cp "$STAGING/ssh-keys/"* "$PROJECT_DIR/.ssh/"
    chmod 700 "$PROJECT_DIR/.ssh"
    chmod 600 "$PROJECT_DIR/.ssh/id_deploy_"* 2>/dev/null
    log "Restored SSH deploy keys"
fi

# --- Clean up WAL/SHM journals ---

log "Cleaning stale SQLite journals..."
find "$PROJECT_DIR/config" -name "*.db-wal" -delete 2>/dev/null || true
find "$PROJECT_DIR/config" -name "*.db-shm" -delete 2>/dev/null || true

# --- Cleanup staging ---

rm -rf "$STAGING"

# --- Start containers ---

log "Starting containers..."
cd "$PROJECT_DIR"
docker compose up -d

log "Restore complete from $BACKUP_NAME"
log "Check service health: docker compose ps"
