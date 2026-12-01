#!/bin/bash
set -euo pipefail   # Fail fast — any error exits immediately instead of silently continuing

# ─── Install Docker CE ────────────────────────────────────────────────────────
# AL2023's $releasever resolves to "2023.12.XXXXXXXX" which breaks the Docker CE
# RHEL repo URL (Docker CDN has no such path → 404). We write the repo file manually
# with the version hardcoded to "9" (AL2023 is RHEL 9 compatible) to bypass this.
cat > /etc/yum.repos.d/docker-ce.repo << 'EOF'
[docker-ce-stable]
name=Docker CE Stable - $basearch
baseurl=https://download.docker.com/linux/rhel/9/$basearch/stable
enabled=1
gpgcheck=1
gpgkey=https://download.docker.com/linux/rhel/gpg
EOF

dnf install -y docker-ce docker-ce-cli containerd.io --allowerasing

# Docker log rotation. With the observability stack removed, `docker logs` is
# the only log source on this host, and Docker's default json-file driver never
# rotates -- an unbounded log would eventually fill the root disk. Written
# BEFORE Docker starts so every container created below inherits it.
mkdir -p /etc/docker
cat > /etc/docker/daemon.json << 'DOCKEREOF'
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  }
}
DOCKEREOF

systemctl enable docker
systemctl start docker

# Block until Docker daemon is actually ready to accept commands.
# The old "sleep 3" was a guess — this is deterministic.
timeout 60 bash -c 'until docker info >/dev/null 2>&1; do sleep 2; done' || {
    echo "ERROR: Docker daemon failed to start within 60 seconds" >&2
    exit 1
}

# ─── 1. Authenticate with ECR ─────────────────────────────────────────────────
aws ecr get-login-password --region ap-southeast-1 | \
    docker login --username AWS --password-stdin ${ecr_url}

# ─── 2. Fetch sensitive credentials from SSM ──────────────────────────────────
export AWS_DEFAULT_REGION="ap-southeast-1"

ADMIN_APP_KEY=$(aws ssm get-parameter \
    --name "/shalotrack/prod/admin/app_key" \
    --with-decryption --query "Parameter.Value" --output text)

ADMIN_DB_PASSWORD=$(aws ssm get-parameter \
    --name "/shalotrack/prod/admin/db_password" \
    --with-decryption --query "Parameter.Value" --output text)

ADMIN_DB_USERNAME=$(aws ssm get-parameter \
    --name "/shalotrack/prod/admin/db_username" \
    --query "Parameter.Value" --output text)

ADMIN_SYNC_KEY=$(aws ssm get-parameter \
    --name "/shalotrack/prod/admin/sync_key" \
    --with-decryption --query "Parameter.Value" --output text)

# Google Maps key is now fetched from SSM — NOT hardcoded in this file.
# Before deploying, create this parameter:
#   aws ssm put-parameter --name "/shalotrack/prod/admin/google_maps_api_key" \
#       --value "YOUR_KEY" --type SecureString --region ap-southeast-1
GOOGLE_MAPS_KEY=$(aws ssm get-parameter \
    --name "/shalotrack/prod/admin/google_maps_api_key" \
    --with-decryption --query "Parameter.Value" --output text)

# SECURITY (2026-10-24): shared secret the gateway's Command API now requires
# on every request (relay_off/server/apn can command a physical vehicle relay
# or redirect a device -- it used to accept these with no auth at all from
# anywhere in the VPC). This Admin box calls the gateway directly in several
# places (DashboardController, SnapshotDashboardMetrics, DeviceCommandController)
# -- every one of those calls must send this as X-Command-Api-Key. Same value
# as /shalotrack/prod/gateway/command_api_key and
# /shalotrack/prod/api/gateway_command_api_key -- all three must match.
# set -euo pipefail above already aborts this script if the SSM call itself
# fails; this explicit check also catches the parameter existing but empty.
GATEWAY_COMMAND_API_KEY=$(aws ssm get-parameter \
    --name "/shalotrack/prod/admin/gateway_command_api_key" \
    --with-decryption --query "Parameter.Value" --output text)
if [ -z "$GATEWAY_COMMAND_API_KEY" ]; then
    echo "FATAL: /shalotrack/prod/admin/gateway_command_api_key is missing or empty in SSM." >&2
    echo "FATAL: Aborting -- every gateway call this app makes will be rejected (401) without it." >&2
    exit 1
fi

# Bank slips (payment documents) are stored in a PRIVATE Supabase Storage bucket, not inside the container
# (a container refresh or instance replacement would delete them). Create these four parameters once:
#   aws ssm put-parameter --name "/shalotrack/prod/admin/slips_storage_key"      --type SecureString --value "..."
#   aws ssm put-parameter --name "/shalotrack/prod/admin/slips_storage_secret"   --type SecureString --value "..."
#   aws ssm put-parameter --name "/shalotrack/prod/admin/slips_storage_bucket"   --type String --value "<bucket name>"
#   aws ssm put-parameter --name "/shalotrack/prod/admin/slips_storage_endpoint" --type String \
#       --value "https://<admin-project-ref>.storage.supabase.co/storage/v1/s3"
# A missing parameter must NOT stop the whole ERP from booting, so it falls back to the local folder and says so
# loudly: slips saved that way are lost at the next refresh, so fix the parameters straight away.
SLIPS_KEY=$(aws ssm get-parameter --name "/shalotrack/prod/admin/slips_storage_key" \
    --with-decryption --query "Parameter.Value" --output text 2>/dev/null || true)
SLIPS_SECRET=$(aws ssm get-parameter --name "/shalotrack/prod/admin/slips_storage_secret" \
    --with-decryption --query "Parameter.Value" --output text 2>/dev/null || true)
SLIPS_BUCKET=$(aws ssm get-parameter --name "/shalotrack/prod/admin/slips_storage_bucket" \
    --query "Parameter.Value" --output text 2>/dev/null || true)
SLIPS_ENDPOINT=$(aws ssm get-parameter --name "/shalotrack/prod/admin/slips_storage_endpoint" \
    --query "Parameter.Value" --output text 2>/dev/null || true)
SLIPS_DRIVER="supabase"
if [ -z "$SLIPS_KEY" ] || [ -z "$SLIPS_SECRET" ] || [ -z "$SLIPS_BUCKET" ] || [ -z "$SLIPS_ENDPOINT" ]; then
    echo "ERROR: one of the /shalotrack/prod/admin/slips_storage_* parameters is missing or empty in SSM." >&2
    echo "ERROR: bank slips will be stored INSIDE THE CONTAINER and lost at the next refresh. Fix SSM and refresh." >&2
    SLIPS_DRIVER="local"
fi

# ─── 3. Start admin application container ─────────────────────────────────────
docker run -d \
    --restart always \
    --name shalotrack-admin \
    -p 80:80 \
    -e APP_NAME="Laravel" \
    -e APP_ENV="production" \
    -e APP_DEBUG="false" \
    -e APP_KEY="$ADMIN_APP_KEY" \
    -e APP_URL="https://erp.shalotrack.com" \
    -e SHALOTRACK_API_BASE_URL="https://api.shalotrack.com" \
    -e GOOGLE_MAPS_API_KEY="$GOOGLE_MAPS_KEY" \
    -e SHALOTRACK_SYNC_KEY="$ADMIN_SYNC_KEY" \
    -e GATEWAY_COMMAND_API_KEY="$GATEWAY_COMMAND_API_KEY" \
    -e LOG_CHANNEL="stack" \
    -e LOG_LEVEL="error" \
    -e DB_CONNECTION="pgsql" \
    -e DB_HOST="${db_host}" \
    -e DB_PORT="${db_port}" \
    -e DB_DATABASE="${db_database}" \
    -e DB_USERNAME="$ADMIN_DB_USERNAME" \
    -e DB_SSLMODE="require" \
    -e DB_PASSWORD="$ADMIN_DB_PASSWORD" \
    -e SESSION_DRIVER="file" \
    -e SESSION_LIFETIME="120" \
    -e SESSION_ENCRYPT="false" \
    -e SESSION_PATH="/" \
    -e SESSION_DOMAIN=".shalotrack.com" \
    -e RUN_SCHEDULER="1" \
    -e SESSION_SECURE_COOKIE="true" \
    -e TRUSTED_PROXIES="10.0.0.0/16" \
    -e BANK_SLIPS_DRIVER="$SLIPS_DRIVER" \
    -e SUPABASE_STORAGE_KEY="$SLIPS_KEY" \
    -e SUPABASE_STORAGE_SECRET="$SLIPS_SECRET" \
    -e SUPABASE_STORAGE_BUCKET="$SLIPS_BUCKET" \
    -e SUPABASE_STORAGE_ENDPOINT="$SLIPS_ENDPOINT" \
    -e SUPABASE_STORAGE_REGION="ap-southeast-1" \
    ${ecr_url}:latest

# Block until the Laravel health endpoint responds 200.
# This ensures the ALB only sees the instance as ready when the app is actually up.
timeout 120 bash -c \
    'until docker exec shalotrack-admin curl -sf http://localhost/up >/dev/null 2>&1; do sleep 3; done' || {
    echo "WARNING: Admin container did not pass health check within 120 seconds — check logs below:"
    docker logs shalotrack-admin --tail 100
}