#!/usr/bin/env bash
# CoralStack Mac mini reconcile — is the mini running what the repo says?
#
# WHY THIS EXISTS: the mini was the one host outside the deploy model. Renovate
# watched every container image on the NUC and nothing at all here, so Ollama
# sat three minor versions behind from June until a model pull failed on
# 2026-09-03. The Mac app asks a human to click "Restart to update" in the menu
# bar and this box is headless with auto-login, so its updater had stalled on a
# download nobody would ever accept.
#
# It is not reliably stuck, though, and that is worse: on 2026-09-16 it applied
# an update unattended, taking the box to 0.34.1 against a pin of 0.33.3. The
# pin therefore binds in NEITHER direction, which is why this script reports
# version skew and a staged-but-unapplied update as two findings, not one.
# See docs/MAC_MINI.md.
#
# FIVE QUESTIONS, because they fail differently:
#   1. RUNTIME    — is Ollama reachable at all?
#   2. STAGED     — is there a downloaded update sitting unapplied, waiting for
#                   a menu-bar click this headless box never gets?
#   3. VERSION    — does the running app match the pin in versions.env?
#   4. ENV        — did the LaunchAgent's OLLAMA_* vars reach the RUNNING
#                   process? The Login Item can win the boot race and start an
#                   env-less Ollama that binds loopback only. It looks perfectly
#                   healthy from the mini and is invisible to Open WebUI.
#   5. MODELS     — declared in models.txt vs actually pulled.
#
# 2 and 3 are deliberately separate findings. They are the two directions the
# same pin fails in, and they have different remedies — see the block below.
#
# WHAT IT WILL AND WON'T DO ON ITS OWN. The mini is the one host where a bad
# update costs nothing (HARDWARE_FAILURE.md: "AI chat only ... nothing else
# depends on it"), so pulling models is automatic here in a way it never is on
# the NUC. Rewriting an executable and deleting data are not:
#   --apply        pull declared-but-missing Ollama models, and bring oMLX to
#                  the version pinned on GitHub main.     ← what the timer runs
#   (default)      report only; change nothing.
#   --prune        remove undeclared models. MANUAL ONLY — a 17 GB re-pull is a
#                  slow mistake to undo, and "undeclared" can just mean someone
#                  is mid-experiment and hasn't committed yet.
#   Upgrading Ollama itself is never done here. It replaces /Applications/
#   Ollama.app; a human runs `install.sh --upgrade-ollama`.
#
# oMLX IS THE EXCEPTION, decided 2026-12-08 (docs/MINI_UPGRADES.md): its
# upgrades apply themselves. Renovate merges a new pin after a week's wait, and
# the next morning this installs it — only when the server is idle, only a
# build signed by the pinned developer, and with a one-token reply from the
# house model `coral` as the test. A version that fails is rolled back and not
# tried again until the pin moves. omlx-upgrade.sh does the work.
#
# It also reports which model answers to `coral` and whether the repo pins it,
# and whether each declared model runs with its declared settings. Model
# changes stay with a person: see omlx-promote.sh.
#
# ALERTING: pushes up/down + a one-line reason to an Uptime Kuma push monitor,
# same contract as services/smart/smart-check.sh and services/drift/
# drift-check.sh (MONITORING.md). Exits non-zero on any finding so a manual run
# reports through its exit status too.
#
# Kuma notifies on state CHANGES, so the monitor's `resend_interval` decides
# whether a standing finding is ever mentioned twice. It was 0 — one alert,
# then silence — which is how a version skew found on 2026-09-17 went 28 days
# unnoticed. It is now 7 (≈ weekly, since this runs daily) in
# services/autokuma/monitors/ollama-mac-mini.toml.template. Keep the reason
# text short: Kuma truncates the push at 400 characters, and findings join.

# NOT `set -e`: findings are information to collect and report in one push, not
# a reason to abort partway and leave the monitor with no answer.
set -uo pipefail

log()  { printf '[ollama-reconcile] %s\n' "$*"; }
warn() { printf '[ollama-reconcile] %s\n' "$*" >&2; }

APPLY=0
PRUNE=0
for arg in "$@"; do
	case "$arg" in
		--apply)       APPLY=1 ;;
		--report-only) APPLY=0 ;;
		--prune)       PRUNE=1 ;;
		*) warn "unknown argument: $arg (expected --apply, --report-only, --prune)"; exit 1 ;;
	esac
done

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=mini-lib.sh
. "$HERE/mini-lib.sh"

# Config file is optional — the script must run straight from a repo checkout
# with no install, which is how you test it before touching the box.
ENV_FILE="${OLLAMA_RECONCILE_ENV:-$HERE/ollama.env}"
if [[ -f "$ENV_FILE" ]]; then
	# shellcheck disable=SC1090
	set -a; . "$ENV_FILE"; set +a
fi

# oMLX's own config, for the API key the health check needs and any path
# overrides. A separate file because it holds a different secret with a
# different blast radius, and because the two runtimes are installed and
# rolled back independently.
OMLX_ENV_FILE="${OMLX_RECONCILE_ENV:-$(dirname "$ENV_FILE")/omlx.env}"
if [[ -f "$OMLX_ENV_FILE" ]]; then
	# shellcheck disable=SC1090
	set -a; . "$OMLX_ENV_FILE"; set +a
fi

MODELS_FILE="${OLLAMA_MODELS_FILE:-$HERE/models.txt}"
OMLX_MODELS_FILE="${OMLX_MODELS_FILE:-$HERE/omlx-models.txt}"
VERSIONS_FILE="${OLLAMA_VERSIONS_FILE:-$HERE/versions.env}"
LABEL="${OLLAMA_HOST_LABEL:-mac-mini}"

# WHICH RUNTIME IS SUPPOSED TO BE SERVING, and the reason this script has to
# know. 48 GB cannot hold both runtimes' weights and caches, so exactly one
# serves and the other sits installed as the rollback. Without this, the
# stopped one reports "installed but not responding" every single morning — a
# finding that can never be cleared, which is the one-shot-alerting bug of
# 2026-09-17 wearing a different hat (MAC_MINI.md, "Why neither detection layer
# reached a human"). So each runtime is judged against whether it is MEANT to
# be answering, and a second runtime holding weights resident is itself the
# finding, because that is the memory-thrash case.
PRIMARY="$(sed -n 's/^MINI_PRIMARY_RUNTIME=//p' "$VERSIONS_FILE" 2>/dev/null | tr -d '"' | head -1)"
PRIMARY="${PRIMARY:-ollama}"

OMLX_APP="${OMLX_APP:-$HOME/.coralstack/oMLX.app}"
OMLX_STATE="$(dirname "$OMLX_APP")"
OMLX_PORT="${OMLX_PORT:-8000}"

# Where the oMLX pin is read from: main, as merged, not the copy install.sh
# left beside this script. Public repo, so no credentials. OMLX_AUTO_UPGRADE=0
# in omlx.env turns the automatic upgrade off and leaves the skew a finding.
OMLX_PIN_URL="${OMLX_PIN_URL:-https://raw.githubusercontent.com/dustindoan/coralstack-infra/main/host/mac-mini/versions.env}"
OMLX_AUTO_UPGRADE="${OMLX_AUTO_UPGRADE:-1}"

# The Mac app's CLI. Not on a non-interactive SSH PATH, which is its own small
# trap: `ssh mini ollama list` fails with "command not found" on a box where
# Ollama is running perfectly.
OLLAMA_BIN="${OLLAMA_BIN:-}"
if [[ -z "$OLLAMA_BIN" ]]; then
	for candidate in /usr/local/bin/ollama /opt/homebrew/bin/ollama \
	                 /Applications/Ollama.app/Contents/Resources/ollama; do
		[[ -x "$candidate" ]] && { OLLAMA_BIN="$candidate"; break; }
	done
fi

FINDINGS=()
# Things this run REPAIRED or CHANGED, and things worth knowing that need no
# one to act today. They belong in the report so they are visible, but they
# are not findings: a self-healing condition must not hold the monitor down,
# or it becomes permanent red and stops meaning anything.
NOTES=()
PULLED=()
CORAL=""   # which model answers to `coral`, for the summary line

# ─── 1. Runtime ──────────────────────────────────────────────────────────────
# PRESENT (the binary exists) and LIVE (the server answers) are now separate.
# They used to be one flag, which meant a stopped Ollama skipped the version
# check too — and the version pin is a property of the installed binary, not of
# a running server. With Ollama demoted to the rollback runtime that would have
# silently stopped checking the thing this host's whole history is about.
#
# LIVENESS IS PROBED OVER HTTP, NOT WITH THE CLI, AND THAT IS NOT A STYLE
# CHOICE. `ollama list` against a stopped server does not fail — the CLI
# LAUNCHES THE MAC APP to satisfy the request. This script runs at the end of
# every install.sh, so the reconcile was resurrecting the runtime the cutover
# had just stopped, six runs in a row (2026-10-16). It looked like launchd or
# the login item because the revived process has PPID 1 and arrives via
# runningboardd — which is what the CLI's own launch looks like.
#
# Both runtimes do not fit in 48 GB, so a monitoring script that starts a
# 18 GB runtime as a side effect of checking on it is worse than no check.
# curl cannot do that.
OLLAMA_LIVE=0
if [[ -z "$OLLAMA_BIN" ]]; then
	FINDINGS+=("no ollama binary found — is the Mac app installed?")
elif curl -fsS -m 3 -o /dev/null "http://127.0.0.1:11434/api/tags" 2>/dev/null; then
	OLLAMA_LIVE=1
elif [[ "$PRIMARY" == ollama ]]; then
	FINDINGS+=("ollama is installed but not responding — the menu-bar app is probably not running (needs an auto-logged-in GUI session)")
else
	# Expected: it is the rollback runtime and deliberately stopped.
	NOTES+=("ollama stopped (primary is $PRIMARY)")
fi

# A stopped Ollama is expected; one still HOLDING WEIGHTS is not. `ollama ps`
# lists resident models, so this distinguishes "running and idle", which costs
# nothing, from "holding 18-33 GB", which is what collides with oMLX on a 48 GB
# box. This is the check that catches a half-finished cutover.
if (( OLLAMA_LIVE )) && [[ "$PRIMARY" != ollama ]]; then
	if [[ -n "$("$OLLAMA_BIN" ps 2>/dev/null | awk 'NR>1 && NF {print}')" ]]; then
		FINDINGS+=("ollama still holds a model resident while $PRIMARY is primary — both runtimes cannot fit in 48 GB; run install.sh --cutover")
	fi
fi

# ─── 2. A staged update nobody will ever click "Restart to update" on ────────
# Deliberately OUTSIDE the block below: this is a filesystem fact and stays
# true, and worth reporting, even when the server is not answering.
#
# The Mac app updates itself by downloading in the background and then asking a
# human to click "Restart to update" in the menu bar. This box is headless with
# auto-login, so the download just sits in the cache. Measured 2026-10-14: a
# 197 MB Ollama-darwin.zip, downloaded 2026-10-13 19:53, still waiting.
#
# WHY THIS IS NOT THE SAME FINDING AS VERSION SKEW. The box drifts in BOTH
# directions, and the pin binds in neither:
#   • skew   — what is installed disagrees with versions.env, in either
#              direction. Remedy: install.sh --upgrade-ollama, or move the pin.
#   • staged — an unrequested version is already on disk, ready to apply.
#              Remedy: apply it deliberately, or delete the slot.
# The updater is not merely stuck here, which would at least be predictable.
# It has also succeeded unattended: the ollama cache directory was last written
# 2026-09-16 11:48 and the app is now 0.34.1 against a pin of 0.33.3 — the day
# before monitor #12 went red. A reconcile that only reported skew could tell
# you the box had moved, but never that it was ABOUT to. See docs/MAC_MINI.md.
#
# SWEEP, NOT A FINDING — changed 2026-10-15 after measuring the recurrence.
# This started out as detection only, on the assumption that a staged zip was a
# one-off. It is not. The app uses Squirrel.framework (Electron's auto-updater),
# which has no preference to switch off, and it re-downloaded 213 MB within an
# hour of the directory being emptied by hand. A finding that can never be
# cleared holds the monitor permanently red, which is just the one-shot
# alerting bug wearing a different hat.
#
# So: delete it, and say so in the report. Nothing is lost — install.sh
# --upgrade-ollama fetches the PINNED version from GitHub Releases and never
# reads this cache, so the staged copy has no use on this box. And the "a newer
# version exists" signal is Renovate's job, which is the division of
# responsibility docs/MAC_MINI.md intends. Set OLLAMA_KEEP_STAGED=1 to inspect
# one instead of sweeping it.
ollama_home="${HOME:-$(cd ~ 2>/dev/null && pwd)}"
UPDATES_DIR="${OLLAMA_UPDATES_DIR:-$ollama_home/Library/Caches/ollama/updates}"
if [[ -d "$UPDATES_DIR" ]]; then
	# The payload lives one level down, under a content-hash directory.
	staged="$(find "$UPDATES_DIR" -maxdepth 3 -type f -name '*.zip' 2>/dev/null | head -1)"
	if [[ -n "$staged" ]]; then
		# The zip is named Ollama-darwin.zip and its parent is a hash, so the
		# staged VERSION is not knowable without unpacking 197 MB. Report what
		# is cheap and certain: how big, and how long it has been waiting.
		staged_mb="$(( $(stat -f %z "$staged" 2>/dev/null || echo 0) / 1048576 ))"
		staged_on="$(stat -f %Sm -t '%Y-%m-%d' "$staged" 2>/dev/null)"
		if [[ "${OLLAMA_KEEP_STAGED:-0}" == 1 ]]; then
			NOTES+=("staged update kept on request: ${staged_mb} MB from ${staged_on}")
		elif rm -rf "$UPDATES_DIR"/* 2>/dev/null; then
			NOTES+=("swept an unappliable staged update (${staged_mb} MB, ${staged_on})")
		else
			FINDINGS+=("could not sweep the staged update at $UPDATES_DIR — check permissions")
		fi
	fi
fi

if [[ -n "$OLLAMA_BIN" ]]; then

	# ─── 3. Version vs the pin ───────────────────────────────────────────
	# Needs the BINARY, not a live server, which is why this sits outside the
	# OLLAMA_LIVE guard below.
	if [[ -r "$VERSIONS_FILE" ]]; then
		want="$(sed -n 's/^OLLAMA_VERSION=//p' "$VERSIONS_FILE" | tr -d '"' | head -1)"
		# "ollama version is 0.30.10" -> 0.30.10
		#
		# READ THE VERSION FROM THE BUNDLE WHEN THE SERVER IS DOWN, for the
		# same reason liveness is probed with curl above: invoking the CLI on
		# a stopped Ollama launches the app. Info.plist is the same source
		# install.sh asserts against after an upgrade, and it needs nothing
		# running at all.
		#
		# When the server IS live, prefer the CLI, since that reports the
		# version actually answering rather than what is on disk — the two
		# differ exactly when a bundle has been replaced under a running
		# process, which is a state worth being able to see.
		if (( OLLAMA_LIVE )); then
			# MATCH THE VERSION LINE, don't take the last field of line 1:
			# `ollama --version` can print a warning line first, and the old
			# `awk '{print $NF}' | head -1` read that warning's last word as
			# the version and reported a skew against every pin.
			have="$("$OLLAMA_BIN" --version 2>/dev/null | sed -n 's/.*version is //p' | head -1)"
		else
			have="$(defaults read /Applications/Ollama.app/Contents/Info CFBundleShortVersionString 2>/dev/null)"
		fi
		if [[ -n "$want" && -n "$have" && "$want" != "$have" ]]; then
			# Not "its own updater cannot apply this": it did, unattended, on
			# 2026-09-16 — which is how $have came to be AHEAD of the pin.
			# Both directions land here, so name both remedies.
			FINDINGS+=("ollama $have, repo pins $want — run install.sh --upgrade-ollama, or move the pin if the box advanced itself")
		fi
	else
		FINDINGS+=("no versions.env at $VERSIONS_FILE — cannot check the ollama version pin")
	fi

	# ─── 4. Did the LaunchAgent env reach the running process? ───────────
	# The launchd domain having the vars is NOT enough: the process must have
	# been spawned after they were set. This is the check that catches the
	# Login-Item race in production rather than at install time.
	#
	# Note that oMLX needs no equivalent: its flags are arguments in a plist
	# we own, not environment variables injected into a GUI app that a Login
	# Item might have started first. The race this check exists for cannot
	# happen there.
	pid=""
	(( OLLAMA_LIVE )) && pid="$(pgrep -x ollama 2>/dev/null | head -1)"
	if [[ -n "$pid" ]]; then
		procenv="$(ps eww -p "$pid" 2>/dev/null | tr ' ' '\n')"
		missing=""
		for var in OLLAMA_HOST OLLAMA_FLASH_ATTENTION OLLAMA_KV_CACHE_TYPE OLLAMA_KEEP_ALIVE OLLAMA_NUM_PARALLEL; do
			grep -q "^${var}=" <<<"$procenv" || missing="${missing}${missing:+,}${var}"
		done
		if [[ -n "$missing" ]]; then
			FINDINGS+=("running ollama is missing env: $missing — the Login Item likely won the boot race; Open WebUI may see a loopback-only server. Restart: pkill -if Ollama.app; pkill -ix ollama; sleep 2; open -a Ollama")
		fi
	fi

	# ─── 5. Declared vs actual models ────────────────────────────────────
	# `ollama list` talks to the server, so this is unanswerable while Ollama
	# is the stopped rollback runtime. Say so once rather than reporting four
	# models as missing — they are on disk, nothing is asking.
	if (( ! OLLAMA_LIVE )); then
		NOTES+=("ollama model set unchecked while stopped")
	elif [[ ! -r "$MODELS_FILE" ]]; then
		FINDINGS+=("no models.txt at $MODELS_FILE — cannot reconcile the model set")
	else
		# `ollama list` first column, minus the header row.
		actual="$("$OLLAMA_BIN" list 2>/dev/null | awk 'NR>1 && NF {print $1}')"

		declared=""
		while IFS= read -r line; do
			line="${line%%#*}"                       # strip comments
			line="$(echo "$line" | tr -d '[:space:]')"
			[[ -n "$line" ]] && declared="${declared}${line}"$'\n'
		done < "$MODELS_FILE"

		# Missing: declared but not pulled.
		while IFS= read -r model; do
			[[ -z "$model" ]] && continue
			if ! grep -qxF "$model" <<<"$actual"; then
				if (( APPLY )); then
					log "pulling $model"
					if "$OLLAMA_BIN" pull "$model" 2>&1 | tail -3; then
						# `ollama pull` exits 0 even when it refuses — the
						# 0.30.10 client printed "Please download the latest
						# version" and exited clean. Verify by re-listing
						# rather than trusting the exit status.
						if "$OLLAMA_BIN" list 2>/dev/null | awk 'NR>1 && NF {print $1}' | grep -qxF "$model"; then
							PULLED+=("$model")
						else
							FINDINGS+=("pull of $model reported success but the model is not present — usually means the ollama client is too old for it")
						fi
					else
						FINDINGS+=("failed to pull $model")
					fi
				else
					FINDINGS+=("declared but not pulled: $model")
				fi
			fi
		done <<<"$declared"

		# Undeclared: pulled but not in the repo. Reported, never auto-removed.
		while IFS= read -r model; do
			[[ -z "$model" ]] && continue
			if ! grep -qxF "$model" <<<"$declared"; then
				if (( PRUNE )); then
					log "removing undeclared $model"
					"$OLLAMA_BIN" rm "$model" >/dev/null 2>&1 \
						|| FINDINGS+=("failed to remove $model")
				else
					FINDINGS+=("on the box but not in models.txt: $model (add it, or remove with --prune)")
				fi
			fi
		done <<<"$actual"
	fi
fi

# ─── 6-11. oMLX ──────────────────────────────────────────────────────────────
# Checked whether or not it is the primary, because an installed-but-idle oMLX
# still has a version pin to honour and a bundle that must not have wandered
# into /Applications. Only the "is it answering" check is conditional.
OMLX_MODEL_DIR="${OMLX_MODEL_DIR:-$HOME/.omlx/models}"
OMLX_SSD_CACHE_DIR="${OMLX_SSD_CACHE_DIR:-$HOME/.omlx/cache}"
OMLX_CLI="$OMLX_APP/Contents/MacOS/omlx-cli"

# 6. THE BUNDLE MUST NOT BE IN /Applications. This is the structural half of
# the no-self-update design: the GUI binary is the only part of the bundle with
# update-check code in it, and keeping the bundle out of the place macOS
# launches things from is what stops it ever running. A copy appearing there
# means someone installed oMLX the ordinary way, and the Ollama updater story
# is back. Reported no matter which runtime is primary.
if [[ -d /Applications/oMLX.app ]]; then
	FINDINGS+=("/Applications/oMLX.app exists — the GUI app self-updates; this repo installs the bundle to $OMLX_APP and runs omlx-cli only")
fi

if [[ ! -x "$OMLX_CLI" ]]; then
	if [[ "$PRIMARY" == omlx ]]; then
		FINDINGS+=("oMLX is the declared primary but is not installed at $OMLX_APP — run install.sh --install-omlx")
	fi
else
	# 7. Version vs the pin — and with --apply, the upgrade.
	#
	# THE PIN COMES FROM GITHUB MAIN. That is the whole mechanism by which oMLX
	# upgrades apply themselves: Renovate moves OMLX_VERSION on main, and this
	# notices the next morning. ONLY THE VERSION comes from the network. The
	# signer the build must carry comes from the reviewed copy beside
	# omlx-upgrade.sh, so a pin pointed at anyone else's build is refused
	# there. If GitHub does not answer, the local copy is the pin for today.
	have_omlx="$(defaults read "$OMLX_APP/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo unknown)"
	want_omlx="$(sed -n 's/^OMLX_VERSION=//p' "$VERSIONS_FILE" 2>/dev/null | tr -d '"' | head -1)"
	if [[ "$OMLX_AUTO_UPGRADE" == 1 ]]; then
		main_pin="$(curl -fsS -m 15 "$OMLX_PIN_URL" 2>/dev/null | sed -n 's/^OMLX_VERSION=//p' | tr -d '"[:space:]' | head -1)"
		if [[ "$main_pin" =~ ^[0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.]*$ ]]; then
			want_omlx="$main_pin"
		else
			NOTES+=("could not read the oMLX pin from GitHub, so compared with the installed copy")
		fi
	fi

	# A VERSION THAT FAILED IS NOT TRIED AGAIN until the pin moves past it.
	# Each attempt restarts the server and takes chat down for a minute or
	# two; a broken release retried every morning would do that daily.
	# `install.sh --install-omlx` is the manual retry, and clears this.
	failed_mark="$OMLX_STATE/omlx-upgrade-failed"
	failed=""
	[[ -r "$failed_mark" ]] && failed="$(head -1 "$failed_mark")"   # "<version> <date>"

	if [[ -n "$want_omlx" && "$have_omlx" != "$want_omlx" ]]; then
		# Waiting for idle only means something when there is a server to be
		# busy. One that is down has no requests to interrupt.
		agent_up=0
		launchctl print "gui/$(id -u)/com.coralstack.omlx" >/dev/null 2>&1 \
			&& omlx_get /v1/models >/dev/null && agent_up=1
		if (( ! APPLY )) || [[ "$OMLX_AUTO_UPGRADE" != 1 ]]; then
			FINDINGS+=("oMLX $have_omlx, repo pins $want_omlx — run install.sh --install-omlx")
		elif [[ "${failed%% *}" == "$want_omlx" ]]; then
			FINDINGS+=("oMLX $want_omlx failed its checks on ${failed#* } and was rolled back; staying on $have_omlx (retry: install.sh --install-omlx)")
		elif (( agent_up )) && ! omlx_wait_idle 900; then
			# Not a finding: nothing is wrong, the household is using it.
			NOTES+=("oMLX $want_omlx is pinned but the server stayed busy for 15 minutes; trying again tomorrow")
		else
			log "upgrading oMLX $have_omlx → $want_omlx"
			errf="$(mktemp)"
			OMLX_STATE_DIR="$OMLX_STATE" bash "$HERE/omlx-upgrade.sh" "$want_omlx" 2>"$errf"
			rc=$?
			cat "$errf" >&2
			why="$(tail -1 "$errf" | sed 's/^\[omlx-upgrade\] //' | cut -c1-120)"
			rm -f "$errf"
			case $rc in
				0)	NOTES+=("upgraded oMLX $have_omlx → $want_omlx")
					rm -f "$failed_mark"
					have_omlx="$want_omlx" ;;
				1)	# Usually a download that did not finish: tomorrow's run resumes it.
					FINDINGS+=("oMLX $want_omlx was not installed ($why); still on $have_omlx, retrying tomorrow") ;;
				2)	printf '%s %s\n' "$want_omlx" "$(date +%F)" > "$failed_mark"
					FINDINGS+=("oMLX $want_omlx failed its checks once installed and was rolled back to $have_omlx") ;;
				*)	FINDINGS+=("oMLX $want_omlx failed AND the rollback to $have_omlx did not come up — NOTHING IS SERVING; see ~/.coralstack/logs/omlx.log") ;;
			esac
		fi
	fi

	# 8. Is it answering? Only when it is meant to be.
	if [[ "$PRIMARY" == omlx ]]; then
		if ! launchctl print "gui/$(id -u)/com.coralstack.omlx" >/dev/null 2>&1; then
			FINDINGS+=("the oMLX LaunchAgent is not loaded — run install.sh (or --cutover if ollama still holds a model)")
		elif ! curl -fsS -m 10 -o /dev/null \
			-H "Authorization: Bearer ${OMLX_API_KEY:-}" \
			"http://127.0.0.1:${OMLX_PORT}/v1/models" 2>/dev/null; then
			# One finding, two likely causes, both named: the agent is loaded
			# so launchd thinks it is running, which means either the process
			# is crash-looping on a bad flag or the key does not match.
			FINDINGS+=("oMLX agent loaded but /v1/models did not answer on :$OMLX_PORT — check ~/.coralstack/logs/omlx.log for a crash loop, and that OMLX_API_KEY matches")
		fi
	fi

	# 9. Did anything turn the authentication off? `--host 0.0.0.0` is only
	# safe because oMLX refuses a non-loopback bind without a key, and that
	# refusal has an off switch in settings.json which the app can write. This
	# is the one setting worth reading declared-vs-actual, because flipping it
	# turns a keyed server on the LAN into an open one.
	settings="$HOME/.omlx/settings.json"
	if [[ -r "$settings" ]] && command -v jq >/dev/null 2>&1; then
		if [[ "$(jq -r '.auth.allow_unauthenticated_inference // false' "$settings" 2>/dev/null)" == true ]]; then
			FINDINGS+=("oMLX settings.json has auth.allow_unauthenticated_inference=true — the LAN bind is unauthenticated")
		fi
	fi

	# 10. Declared models, and whether we know WHICH conversion is on disk.
	#
	# REPORT-ONLY, UNLIKE THE OLLAMA MODEL SET, and that is a deliberate
	# divergence from the risk inversion in MAC_MINI.md. An `ollama pull` is
	# one resumable, self-verifying command, so letting the timer run it costs
	# nothing. Fetching a pinned Hugging Face revision is a multi-file ranged
	# download whose integrity and provenance we have to establish ourselves,
	# and the downloader lives in install.sh where a human is present for 15 GB.
	# So: `install.sh --fetch-omlx-models` is the verb, and this only notices.
	declared=""
	if [[ -r "$OMLX_MODELS_FILE" ]]; then
		declared="$(omlx_declared "$OMLX_MODELS_FILE")" \
			|| FINDINGS+=("a line in omlx-models.txt cannot be read — see the reconcile log")
		while IFS=$'\t' read -r repo rev _settings; do
			[[ -z "$repo" ]] && continue
			dir="$OMLX_MODEL_DIR/$repo"
			if [[ ! -d "$dir" ]]; then
				FINDINGS+=("declared but not downloaded: $repo — run install.sh --fetch-omlx-models")
			elif [[ ! -r "$dir/.coralstack-revision" ]]; then
				# The server's own layout records no revision, so the fetcher
				# writes one. A model with no sidecar came from somewhere else
				# and its numerics are unknown — which is the regression that
				# is hardest to see from a chat window.
				FINDINGS+=("$repo is on disk with no recorded revision — re-fetch it so the pin can be verified")
			else
				on_disk="$(tr -d '[:space:]' < "$dir/.coralstack-revision")"
				[[ "$on_disk" == "$rev"* || "$rev" == "$on_disk"* ]] \
					|| FINDINGS+=("$repo is at revision $on_disk, repo pins $rev")
			fi
		done <<<"$declared"
	elif [[ "$PRIMARY" == omlx ]]; then
		FINDINGS+=("no omlx-models.txt at $OMLX_MODELS_FILE — cannot reconcile the model set")
	fi

	# 10b. Settings, and the two names. Only with a server to ask.
	if [[ "$PRIMARY" == omlx ]] && live="$(omlx_get /admin/api/models)"; then
		# DECLARED SETTINGS ARE REPORTED, NEVER FIXED HERE. Changing a load-time
		# setting unloads the model, and the server refuses its requests until
		# it has (409 "unload is pending", seen 2026-12-08). That is a person's
		# call, made with install.sh --apply-omlx-settings. The alias is left
		# out of this comparison: which model answers to `coral` is reported
		# below in its own terms.
		while IFS=$'\t' read -r repo rev want_settings; do
			[[ -z "$repo" ]] && continue
			id="$(omlx_model_id "$live" "$OMLX_MODEL_DIR/$repo")"
			[[ -n "$id" ]] || continue   # not on disk, reported above
			drift="$(jq -r --argjson w "$want_settings" --arg id "$id" '
				([.models[] | select(.id == $id)][0].settings) as $h
				| $w | del(.model_alias) | to_entries
				| map(select($h[.key] != .value) | "\(.key) is \($h[.key]), not \(.value)")
				| join(", ")' <<<"$live" 2>/dev/null)"
			[[ -z "$drift" ]] \
				|| FINDINGS+=("$id: $drift — run install.sh --apply-omlx-settings")
		done <<<"$declared"

		# WHICH MODEL IS `coral`. The gateway routes that name and members see
		# only that name, so no model answering to it means no chat at all.
		# One that answers but is not the declared one is the middle of a
		# trial, or the end of one nobody has committed yet: worth saying,
		# not worth an alert.
		declared_coral=""
		while IFS=$'\t' read -r repo rev s; do
			[[ "$(jq -r '.model_alias // empty' <<<"$s" 2>/dev/null)" == coral ]] && declared_coral="$repo"
		done <<<"$declared"
		named() { jq -r --arg a "$1" '[.models[] | select(.settings.model_alias == $a) | .model_path][0] // empty' <<<"$live"; }
		coral_path="$(named coral)"
		trial_path="$(named coral-trial)"
		if [[ -z "$coral_path" ]]; then
			FINDINGS+=("no model answers to coral, so members have no chat model — give the house model that alias in the oMLX dashboard")
		else
			coral_repo="${coral_path#"$OMLX_MODEL_DIR"/}"
			coral_rev="$(tr -d '[:space:]' < "$coral_path/.coralstack-revision" 2>/dev/null)"
			CORAL="coral = ${coral_repo##*/}${coral_rev:+@${coral_rev:0:7}}"
			[[ "$coral_repo" == "$declared_coral" ]] \
				|| NOTES+=("coral is $coral_repo, not the model omlx-models.txt names — commit it with omlx-promote.sh coral, or move the alias back")
		fi
		[[ -n "$trial_path" ]] && CORAL="${CORAL:+$CORAL, }on trial: ${trial_path##*/}"
	fi

	# 11. The SSD cache against its declared cap. New kind of finding for this
	# host: the cache is the feature, and it is also the only thing here that
	# grows without bound if the cap is ever lost. ~6.4 GB per 46k-token
	# conversation, so a cap that silently reverted to `auto` (50% of free
	# disk) would be ~400 GB on this box before anything complained.
	if [[ -d "$OMLX_SSD_CACHE_DIR" ]]; then
		cache_gb=$(( $(du -sk "$OMLX_SSD_CACHE_DIR" 2>/dev/null | awk '{print $1}' || echo 0) / 1048576 ))
		# Assumes the cap is written in GB, which is the only unit this repo
		# ever sets it in. A cap in MB would parse as a wildly larger number
		# and quietly disable this check.
		cap_gb="$(echo "${OMLX_SSD_CACHE_MAX_SIZE:-40GB}" | tr -dc '0-9')"
		if [[ -n "$cap_gb" ]] && (( cache_gb > cap_gb )); then
			FINDINGS+=("oMLX SSD cache is ${cache_gb} GB against a ${cap_gb} GB cap — the cap is not being enforced")
		fi
		# Headroom relative to the declared cap, not a fixed number: the floor
		# has to move when the cap does, or it reports nothing useful on a box
		# sized differently from this one.
		free_gb=$(( $(df -k "$OMLX_SSD_CACHE_DIR" | awk 'NR==2 {print $4}') / 1048576 ))
		if [[ -n "$cap_gb" ]] && (( free_gb < cap_gb + 10 )); then
			FINDINGS+=("${free_gb} GB free where the cache may grow to ${cap_gb} GB")
		fi
	fi
fi

# ─── Report ──────────────────────────────────────────────────────────────────
if [[ ${#FINDINGS[@]} -eq 0 ]]; then
	STATUS=OK
	extra=""
	if [[ ${#PULLED[@]} -gt 0 ]]; then
		joined="$(printf '%s, ' "${PULLED[@]}")"
		extra=" (pulled ${joined%, })"
	fi
	# NAME THE RUNTIME THAT SERVES. This used to read "ollama in sync with the
	# repo" unconditionally, which after the cutover was actively misleading:
	# the green alert said "ollama" while oMLX held the model and Ollama was
	# deliberately stopped. This line is what lands on a phone, so it should
	# say which runtime the box is actually running.
	# And for oMLX, its version and which model is the house model — the two
	# things that now change without anyone running a command.
	serving="$PRIMARY serving"
	[[ "$PRIMARY" == omlx ]] && serving="omlx ${have_omlx:-?} serving${CORAL:+ ($CORAL)}"
	SUMMARY="$LABEL: $serving, in sync with the repo${extra}"
else
	STATUS=DRIFT
	# Join on "; " explicitly. `IFS='; '` + ${FINDINGS[*]} would join on only the
	# FIRST character of IFS and read as "...pins 0.33.3;on the box but".
	joined="$(printf '%s; ' "${FINDINGS[@]}")"
	SUMMARY="$LABEL: ${joined%; }"
fi

# Repairs are appended to either outcome. They never change STATUS.
if [[ ${#NOTES[@]} -gt 0 ]]; then
	notes_joined="$(printf '%s; ' "${NOTES[@]}")"
	SUMMARY="$SUMMARY — ${notes_joined%; }"
fi

if [[ -n "${HEALTHCHECK_URL:-}" ]]; then
	push_status=up
	[[ "$STATUS" == OK ]] || push_status=down
	if curl -fsS -m 10 --retry 3 -G "$HEALTHCHECK_URL" \
		--data-urlencode "status=$push_status" \
		--data-urlencode "msg=${SUMMARY:0:400}" >/dev/null 2>&1; then
		log "pushed status=$push_status to healthcheck"
	else
		warn "healthcheck push failed (the reconcile itself completed: $STATUS)"
	fi
fi

log "$SUMMARY"
[[ "$STATUS" == OK ]] || exit 1
exit 0
