#!/bin/bash
# VM-side test orchestrator. Runs as the unprivileged user INSIDE the test VM.
# Invoked by test/vm/run.sh over ssh; can also be run manually on the VM:
#
#   bash ~/paxmod/test/vm/vm_test.sh [--tabs N] [--drag] [--keep-browser] [--update-nightly]
#
set -uo pipefail

# refuse to run anywhere but the provisioned test VM (this script kills
# processes and wipes directories -- never let it loose on a workstation)
if [[ ! -f /opt/paxtest/ff_binary ]]; then
    echo "[vm_test] refusing to run: /opt/paxtest/ff_binary missing (not the test VM?)" >&2
    exit 3
fi

REPO=~/paxmod
OUT=~/pxm-out
DISPLAY_NUM=:99
FF=$(cat /opt/paxtest/ff_binary)
PY=/opt/paxtest/venv/bin/python

TABS=12 DRAG=0 KEEP=0 UPDATE=0 GROUPS=0
while [[ $# -gt 0 ]]; do case "$1" in
    --tabs) TABS=$2; shift 2;;
    --drag) DRAG=1; shift;;
    --keep-browser) KEEP=1; shift;;
    --update-nightly) UPDATE=1; shift;;
    --groups) GROUPS=1; shift;;
    *) echo "unknown flag: $1" >&2; exit 2;;
esac; done

log() { echo "[vm_test] $*"; }

if ((UPDATE)); then
    if command -v firefox-nightly &>/dev/null; then
        log "updating firefox-nightly (apt)"
        sudo apt-get update -qq && sudo apt-get install -y -qq --only-upgrade firefox-nightly
    elif [[ -x /opt/firefox-nightly/firefox ]]; then
        log "updating firefox-nightly (tarball)"
        sudo bash -c 'wget -qO /tmp/ff-nightly.tar "https://download.mozilla.org/?product=firefox-nightly-latest-ssl&os=linux64&lang=en-US" \
            && rm -rf /opt/firefox-nightly && mkdir -p /opt/firefox-nightly \
            && tar -xaf /tmp/ff-nightly.tar -C /opt/firefox-nightly --strip-components=1 \
            && rm -f /tmp/ff-nightly.tar'
    fi
fi

pkill -f 'firefox.*-marionette' 2>/dev/null
sleep 1
rm -rf "$OUT"
mkdir -p "$OUT"
PROFILE=$(mktemp -d /tmp/pxm-prof.XXXXXX)
cp "$REPO/test/vm/user.js" "$PROFILE/"
if ((GROUPS)); then
    # later user_pref wins: override the committed default
    echo 'user_pref("browser.tabs.groups.enabled", true);' >> "$PROFILE/user.js"
    log "tab groups ENABLED for this run"
fi
log "profile: $PROFILE"

# --- build the xpi (an xpi is just a zip of src/) ------------------------------
(cd "$REPO/src" && zip -qr "$OUT/paxmod.xpi" . -x '*.template')
log "xpi built: $(du -h "$OUT/paxmod.xpi" | cut -f1)"

# --- display stack: Xvfb + openbox (WM needed for resize/drag) + x11vnc --------
export DISPLAY=$DISPLAY_NUM
if ! pgrep -x Xvfb >/dev/null; then
    setsid Xvfb $DISPLAY_NUM -screen 0 1600x900x24 &>/dev/null &
    sleep 1
fi
pgrep -x openbox >/dev/null || { setsid openbox &>/dev/null & sleep 0.5; }
pgrep -x x11vnc >/dev/null || x11vnc -display $DISPLAY_NUM -forever -shared -nopw -quiet -bg &>/dev/null

# --- favicon test server -------------------------------------------------------
pkill -f favicon_server.py 2>/dev/null
setsid python3 "$REPO/test/vm/favicon_server.py" 8017 &>"$OUT/favicon_server.log" &
sleep 0.5

FFPID=""
launch_ff() {
    local phase=$1
    setsid env MOZ_ENABLE_WAYLAND=0 DISPLAY=$DISPLAY_NUM "$FF" \
        --no-remote --new-instance --profile "$PROFILE" \
        -marionette --remote-allow-system-access \
        --width 1600 --height 900 \
        &> "$OUT/firefox-phase${phase}.log" &
    FFPID=$!
    log "firefox launched (phase $phase, pid $FFPID)"
}

kill_ff() {
    [[ -n "$FFPID" ]] && kill "$FFPID" 2>/dev/null
    pkill -f 'firefox.*-marionette' 2>/dev/null
    sleep 2
}

finish() {
    local rc=$1
    import -window root "$OUT/root-x11.png" 2>/dev/null || true
    grep -ah 'Paxmod' "$OUT"/firefox-*.log > "$OUT/paxmod-warnings.txt" 2>/dev/null || true
    # Any Paxmod console warning is a defect: fail the run so it cannot be
    # normalised into "expected noise".
    if [[ -s "$OUT/paxmod-warnings.txt" ]]; then
        log "FAIL: paxmod emitted $(wc -l < "$OUT/paxmod-warnings.txt") warning(s):"
        sed 's/^/[vm_test]   /' "$OUT/paxmod-warnings.txt"
        [[ "$rc" -eq 0 ]] && rc=1
    fi
    if ((KEEP)); then
        log "keeping browser up for interactive inspection (VNC :5900)"
    else
        kill_ff
    fi
    log "done rc=$rc"
    exit "$rc"
}

# --- phase 1: install + configure ---------------------------------------------
launch_ff 1
"$PY" "$REPO/test/vm/driver.py" --phase 1 --xpi "$OUT/paxmod.xpi" --out "$OUT" \
    --settings "$REPO/test/vm/desired-settings.json" --tabs "$TABS"
rc=$?
if [[ $rc -ne 75 ]]; then
    log "phase 1 failed (rc=$rc)"
    finish "$rc"
fi
kill_ff

# --- phase 2: restart + assert -------------------------------------------------
EXTRA=()
((DRAG)) && EXTRA+=(--drag)
((GROUPS)) && EXTRA+=(--groups)
launch_ff 2
"$PY" "$REPO/test/vm/driver.py" --phase 2 --xpi "$OUT/paxmod.xpi" --out "$OUT" \
    --settings "$REPO/test/vm/desired-settings.json" --tabs "$TABS" "${EXTRA[@]}"
rc=$?
finish "$rc"
