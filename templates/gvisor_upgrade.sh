#!/bin/sh
# Upgrades (or downgrades) runsc on one node to the newest build of a gVisor release date. The System
# Upgrade Controller runs it as the job of the gvisor plan, one node at a time, after cordoning the
# node, and runs the node's own shell through nsenter, so apt and runsc are the node's. The plan's
# version is the release date followed by a rollout number (20261207-r2); the number only makes each
# rollout a new one for the controller. A non-zero exit leaves the node cordoned and stops the
# rollout before the next node.
set -eu

GVISOR_CHANNEL="${SYSTEM_UPGRADE_PLAN_LATEST_VERSION%%-*}"
GVISOR_REPOSITORY="https://storage.googleapis.com/gvisor/releases"
GVISOR_KEYRING="/usr/share/keyrings/gvisor-archive-keyring.gpg"
GVISOR_SOURCE="/etc/apt/sources.list.d/gvisor.list"

# A node set up before gVisor was enabled (an external node the install skipped) has no runsc to
# upgrade, and its containerd has no runtime for it either.
if ! command -v runsc >/dev/null 2>&1; then
  echo "runsc is not installed on this node, so there is nothing to upgrade"
  exit 0
fi

# Checked before the apt source is switched: a source naming a channel that does not exist makes
# every later apt-get update on the node fail.
GVISOR_RELEASE_STATUS=$(curl --proto '=https' --proto-redir '=https' -s -o /dev/null -w '%{http_code}' "$GVISOR_REPOSITORY/dists/$GVISOR_CHANNEL/Release" || true)

if [ "$GVISOR_RELEASE_STATUS" = "404" ]; then
  echo "ERROR: the gVisor apt channel $GVISOR_CHANNEL does not exist; check addons.gvisor.version"
  exit 1
elif [ "$GVISOR_RELEASE_STATUS" != "200" ]; then
  echo "ERROR: the node could not reach the gVisor repository (the channel's Release file answered HTTP status $GVISOR_RELEASE_STATUS, 000 meaning no answer)"
  exit 1
fi

# The signing key is refreshed only when a complete new copy was downloaded and converted, so a
# failed download keeps the key the node already has.
GVISOR_KEY=$(mktemp)
if curl --proto '=https' --proto-redir '=https' -fsSL -o "$GVISOR_KEY" https://gvisor.dev/archive.key &&
  gpg --batch --yes --dearmor -o "$GVISOR_KEY.gpg" "$GVISOR_KEY" &&
  mv "$GVISOR_KEY.gpg" "$GVISOR_KEYRING"; then
  :
else
  echo "Could not refresh the gVisor signing key, keeping the one on the node"
fi
rm -f "$GVISOR_KEY" "$GVISOR_KEY.gpg"

echo "deb [arch=$(dpkg --print-architecture) signed-by=$GVISOR_KEYRING] $GVISOR_REPOSITORY $GVISOR_CHANNEL main" > "$GVISOR_SOURCE"

# Only the gVisor source is refreshed: another repository that is down must not stop the upgrade.
apt-get -o DPkg::Lock::Timeout=300 -o Dir::Etc::sourcelist="$GVISOR_SOURCE" -o Dir::Etc::sourceparts=- -o APT::Get::List-Cleanup=0 update

# Debian and Ubuntu ship an older runsc of their own, so the build is read from the gVisor channel
# alone and installed by version. --allow-downgrades lets a move to an earlier release take effect.
GVISOR_BUILD=$(apt-cache madison runsc | awk -v channel="$GVISOR_CHANNEL" '$5 ~ /storage\.googleapis\.com\/gvisor\/releases/ && $6 == (channel "/main") { print $3; exit }')

if [ -z "$GVISOR_BUILD" ]; then
  echo "ERROR: the gVisor apt channel $GVISOR_CHANNEL lists no runsc build; see the apt-get update output above"
  exit 1
fi

echo "Installing runsc $GVISOR_BUILD on a node that has $(runsc --version 2>/dev/null | head -n 1)"
DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y --allow-downgrades "runsc=$GVISOR_BUILD"
runsc --version | head -n 1

# Starts one sandbox with the new runsc. Pods that already run keep the build they started with.
if ! runsc --network=none do /bin/true; then
  echo "ERROR: runsc $GVISOR_BUILD failed its check (runsc do /bin/true), so this node stays cordoned"
  exit 1
fi

echo "runsc $GVISOR_BUILD passed its check"
