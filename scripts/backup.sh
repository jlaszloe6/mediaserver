#!/bin/bash
# backup.sh - Daily backup of all service configs and .env to NAS
#
# Creates a compressed tarball containing:
# - All service config directories
# - SQLite database safe snapshots (via sqlite3 .backup on mounted configs)
# - The .env file
# - A manifest listing what was backed up
#
# Rotates old backups based on BACKUP_RETENTION_DAYS.
# Run via cron daily at 2:30 AM.

DRY_RUN=false
for arg in "$@"; do
    case "$arg" in
        --dry-run) DRY_RUN=true ;;
    esac
done

set -euo pipefail

# Load .env
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="$SCRIPT_DIR/../.env"
if [ ! -f "$ENV_FILE" ]; then
    echo "ERROR: .env file not found at $ENV_FILE" >&2
    exit 1
fi
set -a
source "$ENV_FILE"
set +a

BACKUP_DIR="${BACKUP_DIR:-${BACKUP_HOST_DIR:-${MEDIA_ROOT}/backups}}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-14}"
BACKUP_ENCRYPTION_KEY="${BACKUP_ENCRYPTION_KEY:-}"
TIMESTAMP="$(date '+%Y%m%d-%H%M%S')"
STAGING="/tmp/backup-$TIMESTAMP"
WARNINGS=0

# Both the staging dir and the plaintext pre-encryption tarball contain
# secrets (.env, SSH deploy keys) — clean them up on any exit, including a
# crash partway through (e.g. openssl missing/failing), not just success.
# KEY_TMPFILE (used below to derive the HMAC subkey without ever putting
# BACKUP_ENCRYPTION_KEY on a process's argv) gets the same treatment.
KEY_TMPFILE=""
cleanup_backup_tmp() {
    rm -rf "$STAGING" "$STAGING.tar.gz" "$STAGING.tar-err"
    [ -n "$KEY_TMPFILE" ] && rm -f "$KEY_TMPFILE"
}
trap cleanup_backup_tmp EXIT

# Backups contain .env, API keys, SMTP credentials, and SSH deploy keys —
# encryption is mandatory, not optional. See CLAUDE.md / .env.example.
if [ -z "$BACKUP_ENCRYPTION_KEY" ] && [ "$DRY_RUN" = false ]; then
    echo "ERROR: BACKUP_ENCRYPTION_KEY not set. Backups contain secrets (.env, API keys, SSH deploy keys) and must not be written unencrypted." >&2
    echo "Set BACKUP_ENCRYPTION_KEY in .env before running backup.sh." >&2
    exit 1
fi

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

warn() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARNING: $*" >&2
    WARNINGS=$((WARNINGS + 1))
}

# --- Pre-flight checks ---

if [ ! -d "/config/all-configs" ]; then
    echo "ERROR: /config/all-configs not mounted (run inside cron container)" >&2
    exit 1
fi

mkdir -p "$BACKUP_DIR"

if [ "$DRY_RUN" = true ]; then
    log "DRY RUN — no files will be created"
    log "Backup target: $BACKUP_DIR/backup-$TIMESTAMP.tar.gz"
    log "Retention: $BACKUP_RETENTION_DAYS days"
    log ""
    log "Config directories to back up:"
    ls -1d /config/all-configs/*/ 2>/dev/null | sed 's|/config/all-configs/||;s|/$||' | while read -r dir; do
        echo "  - $dir"
    done
    log ""
    log "SQLite snapshots (via mounted configs):"
    for svc in sonarr radarr prowlarr jellyfin pinchflat-ngx; do
        echo "  - $svc"
    done
    echo "  - statuspage (direct, via cron sqlite3)"
    log ""
    log "Backups on NAS:"
    if ls "$BACKUP_DIR"/backup-*.tar.gz* 2>/dev/null | grep -qv '\.hmac$'; then
        ls -lh "$BACKUP_DIR"/backup-*.tar.gz* 2>/dev/null | grep -v '\.hmac$' | awk '{print "  " $NF " (" $5 ")"}'
        stale=$(find "$BACKUP_DIR" -name "backup-*.tar.gz*" ! -name '*.hmac' -mtime +"$BACKUP_RETENTION_DAYS" 2>/dev/null | wc -l)
        log "Would delete $stale backup(s) older than $BACKUP_RETENTION_DAYS days"
    else
        log "  (none)"
    fi
    exit 0
fi

# --- Create staging directory ---

mkdir -p "$STAGING"
MANIFEST="$STAGING/manifest.txt"
echo "Backup: $TIMESTAMP" > "$MANIFEST"
echo "Host: $(hostname)" >> "$MANIFEST"
echo "" >> "$MANIFEST"

log "Starting backup to $BACKUP_DIR/backup-$TIMESTAMP.tar.gz"

# --- SQLite safe snapshots ---

log "Creating SQLite safe snapshots..."

# Use sqlite3 directly on mounted config files (no docker exec needed)
SQLITE_SERVICES="sonarr:sonarr.db radarr:radarr.db prowlarr:prowlarr.db"

for entry in $SQLITE_SERVICES; do
    svc="${entry%%:*}"
    db="${entry##*:}"
    backup_name="${svc}.db.backup"
    db_path="/config/all-configs/${svc}/${db}"

    if [ -f "$db_path" ]; then
        if sqlite3 "$db_path" ".backup '$STAGING/$backup_name'" 2>/dev/null; then
            log "  $svc: sqlite3 .backup OK"
            echo "sqlite_backup: $svc OK" >> "$MANIFEST"
        else
            warn "$svc: sqlite3 .backup failed, falling back to file copy"
            cp "$db_path" "$STAGING/$backup_name" 2>/dev/null || warn "$svc: file copy also failed"
            echo "sqlite_backup: $svc FALLBACK (file copy)" >> "$MANIFEST"
        fi
    else
        warn "$svc: database not found at $db_path"
        echo "sqlite_backup: $svc SKIPPED" >> "$MANIFEST"
    fi
done

# Jellyfin — DB is at a different path inside linuxserver image
JELLYFIN_DB="/config/all-configs/jellyfin/data/data/jellyfin.db"
if [ -f "$JELLYFIN_DB" ]; then
    if sqlite3 "$JELLYFIN_DB" ".backup '$STAGING/jellyfin.db.backup'" 2>/dev/null; then
        log "  jellyfin: sqlite3 .backup OK"
        echo "sqlite_backup: jellyfin OK" >> "$MANIFEST"
    else
        warn "jellyfin: sqlite3 .backup failed, falling back to file copy"
        cp "$JELLYFIN_DB" "$STAGING/jellyfin.db.backup"
        echo "sqlite_backup: jellyfin FALLBACK (file copy)" >> "$MANIFEST"
    fi
else
    warn "jellyfin: database not found"
    echo "sqlite_backup: jellyfin SKIPPED" >> "$MANIFEST"
fi

# Pinchflat-NGX — SQLite in WAL mode, so a plain tar of the live file alone
# could be inconsistent; .secret_key_base next to it rides along in the tar
PINCHFLAT_DB="/config/all-configs/pinchflat-ngx/db/pinchflat.db"
if [ -f "$PINCHFLAT_DB" ]; then
    if sqlite3 "$PINCHFLAT_DB" ".backup '$STAGING/pinchflat-ngx.db.backup'" 2>/dev/null; then
        log "  pinchflat-ngx: sqlite3 .backup OK"
        echo "sqlite_backup: pinchflat-ngx OK" >> "$MANIFEST"
    else
        warn "pinchflat-ngx: sqlite3 .backup failed, falling back to file copy"
        cp "$PINCHFLAT_DB" "$STAGING/pinchflat-ngx.db.backup"
        echo "sqlite_backup: pinchflat-ngx FALLBACK (file copy)" >> "$MANIFEST"
    fi
else
    warn "pinchflat-ngx: database not found"
    echo "sqlite_backup: pinchflat-ngx SKIPPED" >> "$MANIFEST"
fi

# Statuspage — cron container has direct mount + sqlite3
if [ -f "/config/statuspage/statuspage.db" ]; then
    if sqlite3 /config/statuspage/statuspage.db ".backup '$STAGING/statuspage.db.backup'" 2>/dev/null; then
        log "  statuspage: sqlite3 .backup OK"
        echo "sqlite_backup: statuspage OK" >> "$MANIFEST"
    else
        warn "statuspage: sqlite3 .backup failed, falling back to file copy"
        cp /config/statuspage/statuspage.db "$STAGING/statuspage.db.backup"
        echo "sqlite_backup: statuspage FALLBACK (file copy)" >> "$MANIFEST"
    fi
else
    warn "statuspage: database not found"
    echo "sqlite_backup: statuspage SKIPPED" >> "$MANIFEST"
fi

# --- Tar config directories ---

log "Archiving config directories..."

# caddy/data/caddy (TLS certs/keys, ACME account, local PKI) is excluded:
# Caddy runs as root and writes these 0600, so the cronjob user could only
# ever read the older files - every run warned "tar had warnings" and the
# archived TLS state was a partial, inconsistent mix anyway. It's
# regenerable: on restore Caddy re-issues all certs via DNS-01 on its own.
# caddy/data/geolite2 is still archived (readable, and saves a download).
#
# tar's stderr goes to a sibling file (not into $STAGING, which gets
# archived itself below) and its first lines are logged, so a future
# warning says what actually failed instead of just that something did.
if ! tar -cf "$STAGING/configs.tar" \
    -C /config/all-configs \
    --exclude='jellyfin/data/transcodes' \
    --exclude='jellyfin/cache' \
    --exclude='caddy/data/caddy' \
    --exclude='*.db.backup' \
    . 2>"$STAGING.tar-err"; then
    warn "tar had warnings ($(wc -l < "$STAGING.tar-err") line(s)), first ones: $(head -3 "$STAGING.tar-err" | tr '\n' ';')"
fi
rm -f "$STAGING.tar-err"

log "  configs.tar: $(du -sh "$STAGING/configs.tar" | cut -f1)"

# --- Copy .env ---

cp /config/.env "$STAGING/.env"
log "  .env: copied"
echo "" >> "$MANIFEST"
echo "env_file: included" >> "$MANIFEST"

# --- Copy SSH deploy keys ---

if [ -d "/config/ssh-keys" ]; then
    mkdir -p "$STAGING/ssh-keys"
    cp /config/ssh-keys/id_deploy_* "$STAGING/ssh-keys/" 2>/dev/null && \
        log "  ssh-keys: copied" || warn "ssh-keys: no deploy keys found"
    echo "ssh_keys: included" >> "$MANIFEST"
fi

# --- List backed up directories ---

echo "" >> "$MANIFEST"
echo "Config directories:" >> "$MANIFEST"
ls -1d /config/all-configs/*/ 2>/dev/null | sed 's|/config/all-configs/||;s|/$||' | while read -r dir; do
    echo "  $dir" >> "$MANIFEST"
done

echo "" >> "$MANIFEST"
echo "Warnings: $WARNINGS" >> "$MANIFEST"

# --- Compress + encrypt ---
# The plaintext tarball is built outside $BACKUP_DIR and never written there —
# only the encrypted .enc file lands in the backup destination.

log "Compressing..."
PLAINTEXT_TAR="$STAGING.tar.gz"
tar -czf "$PLAINTEXT_TAR" -C "$STAGING" .

BACKUP_FILE="$BACKUP_DIR/backup-$TIMESTAMP.tar.gz.enc"
log "Encrypting..."
openssl enc -aes-256-cbc -salt -pbkdf2 -in "$PLAINTEXT_TAR" -out "$BACKUP_FILE" -pass env:BACKUP_ENCRYPTION_KEY
log "  Encrypted with AES-256-CBC"

# Encrypt-then-MAC: CBC alone has no integrity check, so a tampered or
# corrupted ciphertext would decrypt silently to garbage (or, via CBC
# bit-flipping, attacker-influenced plaintext) with nothing catching it at
# restore time. openssl enc's own AEAD modes (e.g. -aes-256-gcm) don't
# reliably surface/verify the auth tag across the openssl versions in play
# here (host vs. this Alpine-based cron container), so this authenticates
# the ciphertext separately instead.
#
# The MAC key is derived from BACKUP_ENCRYPTION_KEY via an HKDF-Extract-
# style step: a fixed public label plays HMAC's "key" role and the real
# secret plays the "message" role (read from a 600-permission temp file via
# openssl's file argument, never as a CLI argument) - openssl's dgst/mac
# commands have no argv-free way to supply a value that's actually acting
# as the HMAC key, so this is what keeps BACKUP_ENCRYPTION_KEY itself off
# argv (and thus out of `ps`/`/proc/<pid>/cmdline`). The derived MAC_KEY
# below still has to be passed via argv for the actual tag computation -
# a much smaller residual, since it can only be used to forge this
# integrity check, not to decrypt anything or recover the master key.
KEY_TMPFILE="$(mktemp)"
chmod 600 "$KEY_TMPFILE"
printf '%s' "$BACKUP_ENCRYPTION_KEY" > "$KEY_TMPFILE"
MAC_KEY="$(openssl dgst -sha256 -hmac 'mediaserver-backup-hmac-v1' "$KEY_TMPFILE" | awk '{print $NF}')"
rm -f "$KEY_TMPFILE"
KEY_TMPFILE=""
openssl dgst -sha256 -hmac "$MAC_KEY" "$BACKUP_FILE" | awk '{print $NF}' > "$BACKUP_FILE.hmac"
log "  HMAC-SHA256 sidecar written for integrity verification"

BACKUP_SIZE="$(du -sh "$BACKUP_FILE" | cut -f1)"
log "  $(basename "$BACKUP_FILE"): $BACKUP_SIZE"

# Staging dir and plaintext tarball are removed by the EXIT trap above.

# --- Rotation ---

deleted=0
while IFS= read -r old_backup; do
    rm -f "$old_backup"
    deleted=$((deleted + 1))
done < <(find "$BACKUP_DIR" -name "backup-*.tar.gz*" -mtime +"$BACKUP_RETENTION_DAYS" 2>/dev/null)

remaining=$(ls "$BACKUP_DIR"/backup-*.tar.gz* 2>/dev/null | grep -v '\.hmac$' | wc -l)
total_size=$(du -sh "$BACKUP_DIR" 2>/dev/null | cut -f1)

log "Rotation: deleted $deleted old backup(s), $remaining remaining ($total_size total)"
log "Backup complete ($WARNINGS warning(s))"
