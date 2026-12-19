#!/bin/bash
# sync-fleet.sh -- THE way code reaches the fleet (2026-09-22): commit +
# push to GitHub first, then run this. Never hand-scp files onto a host --
# that's what left every puppet's git state stale and blocked `git pull`
# until the 2026-09-22 cleanup (see project_mcbrain).
#
# For MP and every STRINGS puppet (P1-P4 + QUAD + HIDEF): `git pull
# --ff-only` every app repo installed under /opt (plus STRINGS itself on
# puppets), then restart only what actually needs it:
#   - puppets: the currently assigned app, via STRINGS's /restart, only if
#     that specific app changed -- an installed-but-idle app still gets
#     pulled so it's ready next time it's assigned. If STRINGS itself
#     changed, the strings service is restarted instead (which relaunches
#     the assigned app anyway).
#   - MP: SCRUTE itself, using the safe kill-and-let-relaunch procedure
#     from project_health_monitor's restart-hazard note (kill only the
#     real python3 process, never the whole console-attach chain). MP's
#     other apps only ever run as one-off LOCAL launches from SCRUTE, so
#     they're pulled but never restarted.
#
# Any repo that's dirty, diverged, or fails to pull is reported loudly as
# DRIFT and left alone -- fix it by hand (never by scp), then re-run.
# Per-machine files (settings.ini, state.json) are gitignored, so they
# never count as drift.
#
# Must run from a machine with the fleet's SSH aliases (mp, p1-p4,
# quad) -- in practice the Windows workstation; QUAD itself
# has no SSH access to the puppets.
#
# Usage: ./sync-fleet.sh
set -uo pipefail

APP_NAMES="bars loudness bebop channel38 channel18 tvdinner joanjett weatherstar spacetruckin airmetal thunderstruck identify"

# Apps that live in another app's repo: assigned app -> its /opt repo. A
# pull of that repo restarts the app too.
declare -A APP_REPO=(
    [exitrow]=airmetal
)

# curl needs a real IP -- SSH aliases only resolve for `ssh` itself. Every
# host has a DHCP reservation in the Deco app; if one shows as unreachable,
# re-check its IP there.
declare -A PUPPET_IPS=(
    [p1]=192.168.68.72
    [p2]=192.168.68.69
    [p3]=192.168.68.65
    [p4]=192.168.68.70
    [quad]=192.168.68.71
    [hidef]=192.168.68.59
)
PUPPETS="p1 p2 p3 p4 quad hidef"

# Bail early rather than fail host by host: without the aliases, ssh -G
# just echoes the bare name back as the hostname.
for h in mp $PUPPETS; do
    if [ "$(ssh -G "$h" 2>/dev/null | awk '/^hostname /{print $2}')" = "$h" ]; then
        echo "sync-fleet.sh: no SSH alias for \"$h\" on $(hostname) -- run this from the" >&2
        echo "Windows workstation:  bash <(ssh mp cat /opt/scrutinizer/sync-fleet.sh)" >&2
        exit 2
    fi
done

DRIFT=0
# The first python that actually runs -- on Windows, `python3` can be the
# Microsoft Store stub, which exists but only prints an install hint.
PY=""
for c in python3 python; do
    if "$c" -c "" 2>/dev/null; then PY=$(command -v "$c"); break; fi
done

# Returns 0 if the repo was updated, 2 if unchanged, 1 if it isn't a git
# repo, 3 on drift (dirty/diverged/pull failed -- reported, not touched).
sync_repo() {
    local host="$1" dir="$2" name
    name=$(basename "$dir")
    if ! ssh "$host" "test -d '$dir/.git'"; then
        echo "  $name: not a git repo, skipped"
        return 1
    fi
    local dirty untracked before after out
    # Untracked files can't block a fast-forward pull, so they're only
    # noted -- tracked-file changes are real drift.
    untracked=$(ssh "$host" "git -C '$dir' ls-files --others --exclude-standard")
    if [ -n "$untracked" ]; then
        echo "  $name: note -- untracked: $(echo $untracked)"
    fi
    dirty=$(ssh "$host" "git -C '$dir' status --porcelain --untracked-files=no")
    if [ -n "$dirty" ]; then
        echo "  $name: DRIFT -- local changes, not pulling:"
        echo "$dirty" | sed 's/^/      /'
        DRIFT=1
        return 3
    fi
    before=$(ssh "$host" "git -C '$dir' rev-parse HEAD")
    if ! out=$(ssh "$host" "git -C '$dir' pull -q --ff-only" 2>&1); then
        echo "  $name: DRIFT -- pull failed: $out"
        DRIFT=1
        return 3
    fi
    after=$(ssh "$host" "git -C '$dir' rev-parse HEAD")
    if [ "$before" != "$after" ]; then
        echo "  $name: ${before:0:7} -> ${after:0:7} (updated)"
        return 0
    fi
    echo "  $name: up to date"
    return 2
}

installed_apps_on() {
    local host="$1" present
    present=$(ssh "$host" "ls /opt 2>/dev/null")
    for app in $APP_NAMES; do
        echo "$present" | grep -qx "$app" && echo "$app"
    done
}

echo "=== MP ==="
sync_repo mp /opt/scrutinizer
if [ $? -eq 0 ]; then
    echo "  scrutinizer changed -- restarting SCRUTE"
    pid=$(ssh mp "pgrep -f '^python3 /opt/scrutinizer/scrutinizer\\.py\$'" || true)
    if [ -n "$pid" ]; then
        ssh mp "sudo kill -TERM $pid"
        sleep 3
    fi
    # No getty auto-respawn is common -- relaunch if nothing came back.
    # stdin from /dev/null, NOT /dev/tty1 (see project_health_monitor's
    # corrected-fallback note: /dev/tty1 there loses KD_GRAPHICS).
    if ! ssh mp "pgrep -f '^python3 /opt/scrutinizer/scrutinizer\\.py\$'" > /dev/null; then
        ssh mp "setsid -f /usr/local/bin/scrutinizer > /tmp/scrutinizer.log 2>&1 < /dev/null"
    fi
fi
for app in $(installed_apps_on mp); do
    sync_repo mp "/opt/$app"
done

for p in $PUPPETS; do
    echo "=== $p ==="
    ip="${PUPPET_IPS[$p]}"
    status=$(curl -s --max-time 3 "http://$ip:8420/status" 2>/dev/null)
    if [ -z "$status" ]; then
        echo "  STRINGS unreachable at $ip, skipping"
        DRIFT=1
        continue
    fi
    current_app=$(echo "$status" | "$PY" -c "import sys,json; print(json.load(sys.stdin).get('app') or '')" 2>/dev/null)
    current_repo="$current_app"
    if [ -n "$current_app" ] && [ -n "${APP_REPO[$current_app]+x}" ]; then
        current_repo="${APP_REPO[$current_app]}"
    fi

    sync_repo "$p" /opt/strings
    strings_changed=$?
    app_changed=false
    changed_repos=" "
    for app in $(installed_apps_on "$p"); do
        sync_repo "$p" "/opt/$app"
        if [ $? -eq 0 ]; then
            changed_repos="$changed_repos$app "
            [ "$app" = "$current_repo" ] && app_changed=true
        fi
    done

    if [ $strings_changed -eq 0 ]; then
        echo "  STRINGS changed -- restarting the strings service (relaunches $current_app)"
        ssh "$p" "sudo systemctl restart strings"
    elif [ "$app_changed" = true ]; then
        echo "  assigned app ($current_app) changed -- restarting via STRINGS"
        curl -s --max-time 5 -X POST -H "Content-Type: application/json" \
            -d "{\"app\":\"$current_app\"}" "http://$ip:8420/restart" > /dev/null
    fi

    # SPLITTER Pi (2026-11-28): the second HDMI port is its own STRINGS on
    # 8421 (strings-1.service) -- see github.com/LawtonBarnes/splitter.
    if ssh "$p" "test -d /opt/splitter/.git" 2>/dev/null; then
        sync_repo "$p" /opt/splitter
        if [ $? -eq 0 ]; then
            echo "  SPLITTER changed -- restarting it"
            ssh "$p" "sudo systemctl restart splitter"
        fi
        s1=$(curl -s --max-time 3 "http://$ip:8421/status" 2>/dev/null)
        app1=$(echo "$s1" | "$PY" -c "import sys,json; print(json.load(sys.stdin).get('app') or '')" 2>/dev/null)
        repo1="$app1"
        if [ -n "$app1" ] && [ -n "${APP_REPO[$app1]+x}" ]; then
            repo1="${APP_REPO[$app1]}"
        fi
        if [ $strings_changed -eq 0 ]; then
            echo "  STRINGS changed -- restarting strings-1 (relaunches ${app1:-nothing})"
            ssh "$p" "sudo systemctl restart strings-1"
        elif [ -n "$app1" ] && [[ "$changed_repos" == *" $repo1 "* ]]; then
            echo "  screen 1 app ($app1) changed -- restarting via STRINGS :8421"
            curl -s --max-time 5 -X POST -H "Content-Type: application/json"                 -d "{\"app\":\"$app1\"}" "http://$ip:8421/restart" > /dev/null
        fi
    fi
done

if [ $DRIFT -ne 0 ]; then
    echo "=== sync finished WITH DRIFT/ERRORS -- see above ==="
    exit 1
fi
echo "=== sync complete, fleet clean ==="
