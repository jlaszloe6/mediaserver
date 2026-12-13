import os

# General
ALLOWED_EMAILS = [e.strip().lower() for e in os.environ.get("ALLOWED_EMAILS", "").split(",") if e.strip()]
BASE_URL = os.environ.get("BASE_URL", "http://localhost:8080")
DB_PATH = os.environ.get("DB_PATH", "/app/data/statuspage.db")
SERVER_NAME = os.environ.get("SERVER_NAME", "Media Server")

# API endpoints (Docker service names for bridge network)
SONARR_URL = "http://sonarr:8989"
SONARR_KEY = os.environ.get("SONARR_API_KEY", "")
RADARR_URL = "http://radarr:7878"
RADARR_KEY = os.environ.get("RADARR_API_KEY", "")
JELLYFIN_URL = "http://jellyfin:8096"
JELLYFIN_API_KEY = os.environ.get("JELLYFIN_API_KEY", "")
JELLYFIN_EXTERNAL_URL = os.environ.get("JELLYFIN_EXTERNAL_URL", "")
TRANSMISSION_URL = "http://transmission:9091/transmission/rpc"
PROWLARR_URL = "http://prowlarr:9696"
PROWLARR_KEY = os.environ.get("PROWLARR_API_KEY", "")
SEERR_URL = "http://seerr:5055"
SEERR_API_KEY = os.environ.get("SEERR_API_KEY", "")
BAZARR_URL = "http://bazarr:6767"
LIDARR_URL = "http://lidarr:8686"
NAVIDROME_URL = "http://navidrome:4533"
AUDIOBOOKSHELF_URL = "http://audiobookshelf:13378"
PINCHFLAT_URL = "http://pinchflat-ngx:8945"
AUDIOBOOKSHELF_KEY = os.environ.get("AUDIOBOOKSHELF_API_KEY", "")

# Cloudflare Turnstile
TURNSTILE_SITE_KEY = os.environ.get("TURNSTILE_SITE_KEY", "")
TURNSTILE_SECRET_KEY = os.environ.get("TURNSTILE_SECRET_KEY", "")
# Fail closed if Turnstile isn't configured, unless explicitly opted out (e.g.
# for local dev without Cloudflare credentials). Defaults to required.
REQUIRE_TURNSTILE = os.environ.get("REQUIRE_TURNSTILE", "true").strip().lower() != "false"

# SMTP
SMTP_SERVER = os.environ.get("SMTP_SERVER", "smtp-relay.brevo.com")
SMTP_PORT = int(os.environ.get("SMTP_PORT", "587"))
SMTP_USER = os.environ.get("SMTP_USER", "")
SMTP_PASSWORD = os.environ.get("SMTP_PASSWORD", "")
SMTP_FROM = os.environ.get("SMTP_FROM", "")

# Rate limiting (stored in SQLite login_tokens table)
RATE_LIMIT_MAX = 3
RATE_LIMIT_WINDOW = 600  # 10 minutes

ADMIN_EMAIL = os.environ.get("ADMIN_EMAIL", "").strip().lower() or (ALLOWED_EMAILS[0] if ALLOWED_EMAILS else "")

API_TIMEOUT = 3
HNR_HOURS = 72  # nCore H&R policy

# Fixed in-container mount point for ebook-pipeline.sh's watch folder (see
# docker-compose.yml's statuspage volumes) - dropping a .torrent here is
# picked up by the ebook-pipeline container's own cron (every 5 min), which
# adds it to Transmission, converts it to epub, and imports it into
# Audiobookshelf. Not derived from MEDIA_ROOT: statuspage never sees that
# variable, same as cron's fixed /mnt/mediaserver label.
WATCH_EBOOKS_DIR = "/watch-ebooks"
