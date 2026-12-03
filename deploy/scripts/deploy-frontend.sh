#!/usr/bin/env bash
# deploy-frontend.sh <release-id> <artifact-bucket>
#
# Runs ON the app EC2 instance (Jenkins triggers it through AWS SSM).
# Downloads the built frontend from S3, unpacks it into a new release folder,
# and switches /var/www/bolorder/current to it in one atomic rename.
# Nginx serves the static files directly; no restart is needed.

set -euo pipefail

RELEASE="${1:?usage: deploy-frontend.sh <release-id> <artifact-bucket>}"
BUCKET="${2:?usage: deploy-frontend.sh <release-id> <artifact-bucket>}"
BASE=/var/www/bolorder
DEST="$BASE/releases/$RELEASE"
TMP="$(mktemp /tmp/frontend-XXXXXX.tar.gz)"
trap 'rm -f "$TMP"' EXIT

if [ -d "$DEST" ]; then
  echo "Release ${RELEASE} already unpacked, reusing it"
else
  echo "Downloading s3://${BUCKET}/frontend/${RELEASE}.tar.gz"
  aws s3 cp "s3://${BUCKET}/frontend/${RELEASE}.tar.gz" "$TMP"
  mkdir -p "$DEST"
  tar -xzf "$TMP" -C "$DEST"
fi

if [ ! -f "$DEST/index.html" ]; then
  echo "index.html missing from release ${RELEASE}; refusing to switch"
  exit 1
fi

# Atomic switch: create the new symlink beside the old one, then rename over it
ln -sfn "$DEST" "$BASE/current.new"
mv -Tf "$BASE/current.new" "$BASE/current"

# Keep the 5 most recent releases for quick rollback
ls -1dt "$BASE"/releases/*/ 2>/dev/null | tail -n +6 | xargs -r rm -rf

echo "Frontend release ${RELEASE} is live"
