#!/usr/bin/env bash
# Install one version of oMLX on the Mac mini, test it, and roll back if it fails.
#
#   bash omlx-upgrade.sh <version>        e.g. 0.8.6rc1
#
# Called by the daily reconcile when the pin on GitHub main moves (that is how
# oMLX upgrades apply themselves — docs/MINI_UPGRADES.md), and by
# `install.sh --install-omlx`. It does not decide WHEN; the reconcile waits for
# the server to be idle before calling it.
#
# WHAT IT CHECKS BEFORE ANYTHING CHANGES — any failure here exits 1 with the
# running server untouched:
#   - the DMG's code signature, and that its signer is OMLX_TEAM_ID from the
#     versions.env BESIDE THIS SCRIPT. That copy is the one a human reviewed and
#     installed; the version may come from GitHub main, the signer never does.
#     A pin that moved to a build signed by anyone else is refused.
#   - that the bundle says it is the version asked for;
#   - that omlx-cli still accepts every flag omlx-serve.sh passes. A renamed
#     flag would otherwise become a 30-second KeepAlive crash loop.
#
# THEN: the new bundle replaces the old, which is kept as oMLX.app.previous,
# and the server restarts. It must answer /v1/models within 3 minutes and, if
# the house model `coral` was being served before, give a one-token reply from
# it within 5. If either fails, the previous bundle goes back and the server
# restarts on it.
#
# EXIT STATUS — the reconcile reports each differently:
#   0  oMLX is now at <version> (including: it already was)
#   1  nothing changed: a download, signature, version or flag check failed
#   2  the new version failed its checks; the previous one is back and serving
#   3  the new version failed AND the previous one did not come back up.
#      Nothing is serving the household's chat.
#
# TEST SWITCH: OMLX_UPGRADE_FAIL_SMOKE=1 treats the post-upgrade check as
# failed after running it, which is how the rollback path is exercised without
# waiting for a broken release.
#
# Downgrades are not a feature. Given an older version it installs it, because
# a reverted pin should not need a special case, and nothing more.
set -uo pipefail

log()  { printf '[omlx-upgrade] %s\n' "$*"; }
warn() { printf '[omlx-upgrade] %s\n' "$*" >&2; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=mini-lib.sh
. "$HERE/mini-lib.sh"

want="${1:-}"
# The version lands in a URL, and on the automatic path it came from the
# network. Anything that is not plainly a version is refused before it is used.
[[ "$want" =~ ^[0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.]*$ ]] \
	|| { warn "usage: omlx-upgrade.sh <version>   ('$want' is not a version)"; exit 1; }

STATE="${OMLX_STATE_DIR:-$HOME/.coralstack}"
APP="$STATE/oMLX.app"
PREV="$STATE/oMLX.app.previous"
TMP="$STATE/downloads"
LABEL=com.coralstack.omlx
UID_="$(id -u)"

if [[ -f "$STATE/omlx.env" ]]; then
	OMLX_API_KEY="$(sed -n 's/^OMLX_API_KEY=//p' "$STATE/omlx.env" | head -1)"
	port="$(sed -n 's/^OMLX_PORT=//p' "$STATE/omlx.env" | head -1)"
	OMLX_PORT="${port:-8000}"
fi

want_team="$(sed -n 's/^OMLX_TEAM_ID=//p' "$HERE/versions.env" 2>/dev/null | tr -d '"' | head -1)"
[[ -n "$want_team" ]] || { warn "no OMLX_TEAM_ID in $HERE/versions.env — refusing to install a bundle with no signer to check"; exit 1; }

have="$(defaults read "$APP/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo none)"
if [[ "$have" == "$want" ]]; then
	log "oMLX already at $want — nothing to do"
	exit 0
fi

# ONE AT A TIME. The 06:35 reconcile and a person running install.sh at the
# same moment would otherwise swap bundles under each other.
LOCK="$STATE/.omlx-upgrade.lock"
mkdir "$LOCK" 2>/dev/null || { warn "another upgrade holds $LOCK — if none is running, remove it"; exit 1; }
trap 'rmdir "$LOCK" 2>/dev/null' EXIT

log "oMLX $have → $want"
mkdir -p "$TMP"
staged="$TMP/oMLX.app"
rm -rf "$staged"

# ─── Fetch and verify. Nothing outside $TMP changes in this section. ─────────
# Upstream ships one DMG per macOS generation and they are NOT interchangeable.
if (( $(sw_vers -productVersion | cut -d. -f1) >= 26 )); then
	dmg="oMLX-${want}-macos26-27.dmg"
else
	dmg="oMLX-${want}-macos15-sequoia.dmg"
fi
url="https://github.com/jundot/omlx/releases/download/v${want}/${dmg}"
log "downloading $url"
fetch_chunked "$url" "$TMP/$dmg" || { warn "download failed; nothing changed"; exit 1; }

mnt="$TMP/omlx-mnt"
mkdir -p "$mnt"
hdiutil attach "$TMP/$dmg" -nobrowse -readonly -mountpoint "$mnt" >/dev/null \
	|| { warn "could not mount $dmg (corrupt? it has been deleted, so the next run fetches it again)"; rm -f "$TMP/$dmg"; exit 1; }
copied=0
[[ -d "$mnt/oMLX.app" ]] && ditto "$mnt/oMLX.app" "$staged" && copied=1
hdiutil detach "$mnt" >/dev/null 2>&1 && rmdir "$mnt" 2>/dev/null
(( copied )) || { warn "no oMLX.app could be copied out of $dmg; nothing changed"; exit 1; }

# BEFORE the quarantine flag is cleared, and before anything is installed. A
# tampered or truncated download must not become the binary on 0.0.0.0.
codesign --verify --deep --strict "$staged" 2>/dev/null \
	|| { warn "code signature verification FAILED for $want — refusing to install"; exit 1; }
team="$(codesign -dv --verbose=4 "$staged" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
[[ "$team" == "$want_team" ]] \
	|| { warn "$want is signed by TeamIdentifier=$team, expected $want_team — refusing to install"; exit 1; }
got="$(defaults read "$staged/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo unknown)"
[[ "$got" == "$want" ]] || { warn "the image claims version $got, expected $want — refusing to install"; exit 1; }
log "signature good, signer matches the pin ($team), bundle is $got"

cli="$staged/Contents/MacOS/omlx-cli"
[[ -x "$cli" ]] || { warn "no omlx-cli in the $want bundle"; exit 1; }
xattr -dr com.apple.quarantine "$staged" 2>/dev/null || true

# THE FLAGS ARE PART OF THE CONTRACT. Mirrors exactly what omlx-serve.sh
# passes; keep the two in step. A flag checked here but not passed is noise,
# one passed but not checked is the crash loop this exists to prevent.
help="$("$cli" serve --help 2>&1 || true)"
grep -q -- '--model-dir' <<<"$help" || { warn "could not read a flag list from 'omlx-cli serve --help' in $want"; exit 1; }
for flag in --host --port --model-dir --paged-ssd-cache-dir \
            --paged-ssd-cache-max-size --hot-cache-max-size \
            --memory-guard --memory-guard-gb --max-concurrent-requests
do
	grep -q -- "$flag" <<<"$help" \
		|| { warn "omlx-cli $want does not accept $flag — omlx-serve.sh needs updating first"; exit 1; }
done
log "every flag omlx-serve.sh passes is accepted"

# ─── What to test afterwards ─────────────────────────────────────────────────
# Asked BEFORE the swap. If `coral` is not being served now, failing the
# upgrade for not serving it afterwards would blame the new version for a
# problem it did not cause — so then the check is only that the server answers.
agent_loaded=0
launchctl print "gui/$UID_/$LABEL" >/dev/null 2>&1 && agent_loaded=1
smoke_model=""
if (( agent_loaded )) && omlx_get /v1/models | jq -e '.data[]? | select(.id == "coral")' >/dev/null 2>&1; then
	smoke_model=coral
fi

# A NEW PROCESS, not just an answer. Straight after `kickstart -k` the old
# server can still be answering on its way down, and a ready check that it
# passes proves nothing about the new bundle. /health reports the pid.
server_pid() { curl -fsS -m 5 "http://127.0.0.1:${OMLX_PORT}/health" 2>/dev/null | jq -r '.pid // empty' 2>/dev/null; }
restart() {
	local old i
	old="$(server_pid)"
	launchctl kickstart -k "gui/$UID_/$LABEL" 2>/dev/null \
		|| { warn "launchctl kickstart of $LABEL failed"; return 1; }
	local now
	for i in $(seq 1 60); do
		sleep 3
		now="$(server_pid)"
		[[ -n "$now" && "$now" != "$old" ]] && return 0
	done
	warn "no new server process answered /health within three minutes of the restart"
	return 1
}

# ─── Swap ────────────────────────────────────────────────────────────────────
# Renames on one volume, so each is atomic and the server's path is never
# half-written. The running process keeps its open files until it is killed.
rm -rf "$PREV"
[[ -d "$APP" ]] && mv "$APP" "$PREV"
mv "$staged" "$APP"
rm -f "$TMP/$dmg"

if (( ! agent_loaded )); then
	log "installed $want. The oMLX agent is not loaded, so nothing was restarted or tested."
	exit 0
fi

log "restarting the server on $want"
ok=0
if restart && omlx_wait_ready 180; then
	if [[ -z "$smoke_model" ]]; then
		log "answering; \`coral\` was not being served before, so no reply was asked of it"
		ok=1
	elif omlx_smoke "$smoke_model" 300; then
		log "answering, and \`$smoke_model\` replied"
		ok=1
	else
		warn "the server answers but \`$smoke_model\` gave no reply within 5 minutes"
	fi
else
	warn "$want did not answer /v1/models within 3 minutes"
fi

if [[ "${OMLX_UPGRADE_FAIL_SMOKE:-0}" == 1 ]]; then
	warn "OMLX_UPGRADE_FAIL_SMOKE=1 — treating the check as failed to exercise the rollback"
	ok=0
fi

if (( ok )); then
	log "oMLX is now $want (the previous bundle is kept at $PREV)"
	exit 0
fi

# ─── Roll back ───────────────────────────────────────────────────────────────
warn "last lines of the server log:"
tail -8 "$STATE/logs/omlx.log" 2>/dev/null | sed 's/^/    /' >&2
if [[ ! -d "$PREV" ]]; then
	warn "no previous bundle to go back to — nothing is serving"
	exit 3
fi
warn "rolling back to $have"
rm -rf "$TMP/oMLX.app.failed"
mv "$APP" "$TMP/oMLX.app.failed"
mv "$PREV" "$APP"
if restart && omlx_wait_ready 180; then
	rm -rf "$TMP/oMLX.app.failed"
	warn "rolled back: $have is serving again"
	exit 2
fi
warn "the rollback to $have did not answer within 3 minutes either — nothing is serving. See $STATE/logs/omlx.log"
exit 3
