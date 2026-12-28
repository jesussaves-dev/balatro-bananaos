#!/bin/sh
# Short hardware qualification soak for the BananaOS Store package.
# Deploys build/store-package/*.tar.gz to the device, copies the player's
# Balatro.exe in, launches once (first-launch on-device build), then runs a
# 120s dual-screen soak with rumble OFF and collects UDP diag telemetry.
#
# Usage: BANANA_HOST=root@192.168.1.229 ./scripts/hardware-soak.sh [seconds]
# Requires: ssh/scp to the device, the Store tarball built, and the player's
# Balatro.exe at ~/.local/share/Steam/steamapps/common/Balatro/Balatro.exe
# (or override with BALATRO_EXE=/path). NEVER enables rumble.
set -eu

ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
HOST="${BANANA_HOST:-root@banana.local}"
SECS="${1:-120}"
EXE="${BALATRO_EXE:-/home/tom/.local/share/Steam/steamapps/common/Balatro/Balatro.exe}"
PKG="$(ls "$ROOT"/build/store-package/balatro-banana-*-bananaos-aarch64.tar.gz \
    | sort | tail -1)"
die() { echo "ERROR: $*" >&2; exit 1; }

[ -n "$PKG" ] && [ -f "$PKG" ] || die "no Store tarball; run ./scripts/build-store-package.sh"
[ -f "$EXE" ] || die "purchased Balatro.exe not found at $EXE"
command -v ssh >/dev/null && command -v scp >/dev/null || die "ssh/scp required"

APP="/data/store/apps/balatrobanana"
echo "==> Deploying $(basename "$PKG") to $HOST:$APP"
ssh "$HOST" "mkdir -p $APP"
scp "$PKG" "$HOST:/tmp/balatro-store-pkg.tar.gz"
ssh "$HOST" "tar -xzf /tmp/balatro-store-pkg.tar.gz -C /data/store/apps \
    && test -x $APP/bin/love-banana && test -x $APP/launch.sh" \
    || die "deploy failed (wrong layout?)"
scp "$EXE" "$HOST:$APP/Balatro.exe"

echo "==> First launch: on-device build from purchased Balatro.exe (rumble off)"
ssh "$HOST" "cd $APP && BANANA_RUMBLE=off timeout 300 ./launch.sh --version \
    >/dev/null 2>&1 || true"
ssh "$HOST" "test -f $APP/balatro-banana.love && ls -la $APP/balatro-banana.love" \
    || die "balatro-banana.love not built on device; check device-side log"

OUT="$ROOT/out/hardware-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
# banana-ui owns DRM master; a game launched over SSH cannot present until
# the UI hands the screens over (it does this itself for tiles it launches).
# Stop it for the soak and ALWAYS restart it afterwards.
trap 'ssh "$HOST" "pidof banana-ui >/dev/null 2>&1 || { nohup banana-ui-session >/dev/null 2>&1 & }" 2>/dev/null || true' EXIT
echo "==> Stopping banana-ui (DRM master) for the soak"
ssh "$HOST" "kill \$(pidof banana-ui) 2>/dev/null; sleep 2; pidof banana-ui || true"
echo "==> ${SECS}s dual soak with UDP diag -> $OUT"
python3 "$ROOT/tools/live-diag-host.py" --bind 0.0.0.0 --port 55110 \
    --out "$OUT/diag.jsonl" --duration "$((SECS + 30))" > "$OUT/collector.log" 2>&1 &
COLLECTOR=$!
sleep 1
HOSTIP="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9][0-9.]*\).*/\1/p')"
[ -n "$HOSTIP" ] || HOSTIP="$(hostname -i 2>/dev/null | awk '{print $1}')"
[ -n "$HOSTIP" ] || die "could not determine host LAN IP for UDP diag"
ssh "$HOST" "cd $APP && BANANA_RUMBLE=off BANANA_DISPLAY_MODE=dual \
    BANANA_DIAG=1 BANANA_DIAG_MODE=soak BANANA_DIAG_SEED=BANANA1 \
    BANANA_DIAG_QUIT_AFTER=$SECS BANANA_DIAG_HOST=$HOSTIP:55110 \
    timeout $((SECS + 60)) ./launch.sh" > "$OUT/device-run.log" 2>&1 || true
wait "$COLLECTOR" 2>/dev/null || true
echo "==> Restarting banana-ui"
ssh "$HOST" "nohup banana-ui-session >/dev/null 2>&1 & sleep 1; pidof banana-ui" || true
echo "==> diag packets: $(wc -l < "$OUT/diag.jsonl" 2>/dev/null || echo 0)"
echo "==> device log tail:"
tail -5 "$OUT/device-run.log" || true
echo "==> Manual checks still required: physical touch both panels, speaker"
echo "    audio from banana-ui launch, D-pad/Nintendo ABXY, lid suspend/resume,"
echo "    headphone/BT, 30min human play, RG DS (non-Plus) unit."
