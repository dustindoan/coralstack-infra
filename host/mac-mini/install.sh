#!/usr/bin/env bash
# Install the CoralStack agents on the MAC MINI (the inference host).
#
# Run this ON the mini, as your normal user (NOT root — these are user
# LaunchAgents and the Ollama app is user-owned), from a checkout of this repo:
#   bash host/mac-mini/install.sh
#
# Optionally upgrade the Ollama app to the version pinned in versions.env:
#   bash host/mac-mini/install.sh --upgrade-ollama
#
# Idempotent: re-running upgrades the scripts and agents in place and leaves an
# existing ~/.coralstack/ollama.env alone. See docs/MAC_MINI.md.
set -euo pipefail

log()  { printf '\033[1;36m[mini-install]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[mini-install]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[mini-install]\033[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -ne 0 ]] || die "do NOT run as root — these are user LaunchAgents and /Applications/Ollama.app is user-owned"
[[ "$(uname -s)" == Darwin ]] || die "this installs launchd agents; it only makes sense on the Mac mini"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "$HERE/ollama-reconcile.sh" ]] || die "can't find ollama-reconcile.sh — run this from the repo checkout"
# The downloader, the launchd and admin-API helpers. Shared with the reconcile,
# omlx-upgrade.sh and omlx-promote.sh; none of its functions exit, so every
# call below that must not fail says `|| die`.
# shellcheck source=mini-lib.sh
. "$HERE/mini-lib.sh"

UPGRADE=0
INSTALL_OMLX=0
FETCH_MODELS=0
APPLY_SETTINGS=0
CUTOVER=0
for arg in "$@"; do
	case "$arg" in
		--upgrade-ollama) UPGRADE=1 ;;
		--install-omlx)   INSTALL_OMLX=1 ;;
		--fetch-omlx-models) FETCH_MODELS=1; (( APPLY_SETTINGS )) || APPLY_SETTINGS=2 ;;
		--apply-omlx-settings) APPLY_SETTINGS=1 ;;
		--cutover)        CUTOVER=1 ;;
		*) die "unknown argument: $arg (expected --upgrade-ollama, --install-omlx, --fetch-omlx-models, --apply-omlx-settings or --cutover)" ;;
	esac
done

AGENTS="$HOME/Library/LaunchAgents"
STATE="$HOME/.coralstack"
mkdir -p "$AGENTS" "$STATE" "$STATE/logs"      # LaunchAgents may not exist on a fresh Mac

# Which runtime is declared to be serving. Read once, used in several places.
PRIMARY="$(sed -n 's/^MINI_PRIMARY_RUNTIME=//p' "$HERE/versions.env" | tr -d '"' | head -1)"
PRIMARY="${PRIMARY:-ollama}"
[[ "$PRIMARY" == omlx || "$PRIMARY" == ollama ]] \
	|| die "MINI_PRIMARY_RUNTIME is '$PRIMARY' — expected omlx or ollama"

# The chunked downloader lives in mini-lib.sh, with the measurements behind it.
# It matters more for oMLX than it ever did for Ollama: the DMG is ~380 MiB and
# a model is tens of GB, against Ollama's 188 MB.
#
# ─── Stopping and starting Ollama ────────────────────────────────────────────
# `pkill` IS NOT A DURABLE STOP, which the first cutover discovered the hard
# way: Ollama came straight back with PPID 1. The Mac app registers itself
# through SMAppService, which shows up as the launchd service
# `com.ollama.ollama` in the GUI domain, and launchd respawns it. That is the
# same Login Item machinery com.ollama.host.sh already guards a boot race
# against — here it is the thing that undoes the stop.
#
# WORSE, AND THE REASON THIS MATTERS BEYOND TIDINESS: with the login item left
# enabled, a reboot starts Ollama alongside oMLX. 48 GB does not hold both, and
# "alternating between two conversations works after a reboot" is one of the
# acceptance criteria — so the reboot case would have been the one that failed,
# confusingly, long after the cutover looked fine.
#
# `launchctl disable` persists across reboots, which is exactly the property
# wanted here, and start_ollama re-enables it so a rollback is symmetric.
OLLAMA_SVC="com.ollama.ollama"

stop_ollama() {
	local uid; uid="$(id -u)"
	log "Stopping Ollama and disabling its login item ($OLLAMA_SVC)"

	# DISABLE, THEN KILL. DO NOT `bootout`.
	#
	# `bootout` on this service is what kept reviving Ollama — five cutover
	# runs in a row, each time ~2 seconds to ~40 seconds after the kill, with
	# PPID 1 and --fast-startup, while `launchctl print-disabled` insisted the
	# service was disabled. Booting out a service launchd is keeping alive
	# gets it relaunched once, and the `disable` override does not prevent
	# that; reordering disable before bootout made no difference.
	#
	# Isolated by hand on 2026-10-16: `disable` + `pkill`, with NO bootout,
	# stayed down through 60s of watching. The bootout is simply not needed —
	# `disable` stops launchd starting it again, including after a reboot, and
	# the kill handles the instance that is already up.
	launchctl disable "gui/$uid/$OLLAMA_SVC" 2>/dev/null || true

	# AppleScript quit needs GUI permission and hangs headless — signals only.
	local attempt
	for attempt in 1 2; do
		pkill -if 'Ollama.app' 2>/dev/null || true
		pkill -ix ollama 2>/dev/null || true
		sleep 3
		pgrep -x ollama >/dev/null 2>&1 || return 0
		warn "ollama still running after attempt $attempt — retrying"
	done

	# Not a `die`: the caller decides. --cutover treats it as fatal because
	# two resident runtimes do not fit; --upgrade-ollama does not care as much.
	warn "ollama is STILL running after disable+bootout+2 kills."
	warn "  Check: launchctl print-disabled gui/$uid | grep ollama"
	return 1
}

# load_agent (mini-lib.sh) replaces a launchd agent without racing its
# shutdown; see the comment there for the cutover it once broke.

start_ollama() {
	log "Re-enabling and starting Ollama"
	launchctl enable "gui/$(id -u)/$OLLAMA_SVC" 2>/dev/null || true
	open -a Ollama 2>/dev/null || warn "could not launch Ollama.app"
	sleep 5
}

# Is oMLX actually answering? Used both by --cutover and before the closing
# reconcile, because launchd having accepted the job is not the same thing.
# Reads the key here rather than once at the top: omlx.env may not exist
# until the block that writes it, further down.
omlx_ready() {
	OMLX_API_KEY="$(sed -n 's/^OMLX_API_KEY=//p' "$STATE/omlx.env" 2>/dev/null | head -1)"
	local port; port="$(sed -n 's/^OMLX_PORT=//p' "$STATE/omlx.env" 2>/dev/null | head -1)"
	OMLX_PORT="${port:-8000}"
	omlx_wait_ready 180
}

# ─── Optional: upgrade the Ollama app to the pinned version ──────────────────
# Deliberately NOT part of the daily reconcile. This replaces an application
# bundle on a running host; the timer reports the skew and a human runs this.
if (( UPGRADE )); then
	want="$(sed -n 's/^OLLAMA_VERSION=//p' "$HERE/versions.env" | tr -d '"' | head -1)"
	[[ -n "$want" ]] || die "no OLLAMA_VERSION in versions.env"
	# MATCH THE VERSION LINE. With the server stopped — now its normal state as
	# the rollback runtime — `ollama --version` prints a "could not connect"
	# warning first, and `awk '{print $NF}'` over every line returned that
	# warning's last word glued to the version. It never equalled the pin, so
	# this re-downloaded and reinstalled 188 MB on every single run.
	have="$(/usr/local/bin/ollama --version 2>/dev/null | sed -n 's/.*version is //p' | head -1)"
	have="${have:-none}"

	if [[ "$have" == "$want" ]]; then
		log "Ollama already at $want — nothing to do"
	else
		log "Upgrading Ollama $have → $want"
		# NOT mktemp -d: `curl -C -` can only resume if the partial file is still
		# there next run, and a temp dir wiped on EXIT defeats that. This cache
		# survives a failed attempt so a re-run picks up where it stopped.
		tmp="$STATE/downloads"
		mkdir -p "$tmp"
		rm -rf "$tmp/unpacked"
		url="https://github.com/ollama/ollama/releases/download/v${want}/Ollama-darwin.zip"

		log "Downloading $url (chunked)"
		fetch_chunked "$url" "$tmp/Ollama.zip" || die "download failed — re-run to resume"

		ditto -x -k "$tmp/Ollama.zip" "$tmp/unpacked" || die "unzip failed (archive corrupt? delete it and re-run)"
		[[ -d "$tmp/unpacked/Ollama.app" ]] || die "no Ollama.app in the downloaded archive"

		# Verify the signature BEFORE putting it in /Applications. A tampered or
		# truncated download must not become the binary that answers on 0.0.0.0.
		log "Verifying code signature"
		codesign --verify --deep --strict "$tmp/unpacked/Ollama.app" \
			|| die "code signature verification FAILED — refusing to install"
		team="$(codesign -dv --verbose=4 "$tmp/unpacked/Ollama.app" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
		log "Signed by TeamIdentifier=$team"

		got="$(defaults read "$tmp/unpacked/Ollama.app/Contents/Info" CFBundleShortVersionString 2>/dev/null || echo unknown)"
		[[ "$got" == "$want" ]] || die "archive claims version $got, expected $want — refusing to install"

		# The durable stop, not a bare pkill: launchd respawns this app from
		# its SMAppService login item, which would both fight the bundle
		# replacement below and — if oMLX is the primary — bring Ollama back
		# up alongside it. start_ollama re-enables the login item, and is
		# called below only when Ollama is the runtime that serves.
		stop_ollama || true   # upgrade can proceed; the bundle swap just needs it down-ish

		log "Replacing /Applications/Ollama.app"
		rm -rf /Applications/Ollama.app
		ditto "$tmp/unpacked/Ollama.app" /Applications/Ollama.app || die "install failed — reinstall from ollama.com"

		# ONLY RESTART IT IF IT IS THE RUNTIME THAT SERVES. Upgrading the
		# rollback runtime must not bring it back up alongside oMLX: that is
		# 18 GB of weights landing on top of oMLX's ~25 GB on a 48 GB box, and
		# the upgrade is otherwise a perfectly reasonable thing to do while
		# oMLX is serving.
		if [[ "$PRIMARY" == ollama ]]; then
			start_ollama
			log "Now: $(/usr/local/bin/ollama --version 2>&1 | tail -1)"
		else
			log "Upgraded the bundle and left Ollama STOPPED and its login item"
			log "  disabled — $PRIMARY is the primary runtime."
		fi

		# Only now is the resume cache dead weight — 190MB of it.
		rm -rf "$tmp/Ollama.zip" "$tmp/unpacked"
	fi
fi

# ─── Optional: install oMLX from its signed DMG ──────────────────────────────
# UNLIKE THE OLLAMA UPGRADE ABOVE, the daily timer does this too: oMLX upgrades
# apply themselves when the pin on GitHub main moves (docs/MINI_UPGRADES.md).
#
# THE BUNDLE DOES NOT GO IN /Applications, on purpose. It contains a GUI app
# with an in-app updater — the exact mechanism that left Ollama three minor
# versions behind on this headless box and then applied an update nobody asked
# for. launchd runs `omlx-cli`, a different executable in the same bundle with
# zero update-check symbols in it (measured 2026-10-16: 0, against 6 in the GUI
# binary). Keeping the bundle out of /Applications means the GUI binary cannot
# be reached by a double-click or a Login Item, so "we never launch the app" is
# a property of the install rather than a convention someone has to remember.
# The reconcile reports a copy appearing in /Applications as a finding.
#
# The work is omlx-upgrade.sh's, the same script the daily reconcile runs when
# the pin on GitHub main moves: download, signature and signer, flag check,
# swap keeping oMLX.app.previous, restart, a one-token reply from `coral`, and
# a rollback if that fails. This is the manual way in, and it installs the pin
# in the versions.env beside this script — the reviewed copy.
if (( INSTALL_OMLX )); then
	want="$(sed -n 's/^OMLX_VERSION=//p' "$HERE/versions.env" | tr -d '"' | head -1)"
	[[ -n "$want" ]] || die "no OMLX_VERSION in versions.env"
	set +e
	OMLX_STATE_DIR="$STATE" bash "$HERE/omlx-upgrade.sh" "$want"
	rc=$?
	set -e
	case $rc in
		# A person asked for this version, so a failure the reconcile recorded
		# for it no longer stands: clear it, and the daily run may try again.
		0) rm -f "$STATE/omlx-upgrade-failed" ;;
		1) die "oMLX $want was not installed; the running version is untouched (see above)" ;;
		2) die "oMLX $want failed its checks and was rolled back (see above)" ;;
		*) die "oMLX $want failed and the rollback did not come up — NOTHING IS SERVING. See $STATE/logs/omlx.log" ;;
	esac
fi

# ─── Optional: fetch the declared oMLX models from Hugging Face ──────────────
# WHY THIS IS A FLAG AND NOT PART OF THE DAILY RECONCILE, when `ollama pull` IS
# automatic there. MAC_MINI.md's risk inversion says model pulls are additive,
# reversible and cheap on this host, and that still holds — but `ollama pull` is
# one resumable, self-verifying command, while this is a multi-file ranged
# download whose provenance we have to establish ourselves. The downloader
# lives here, a human is present for 15 GB, and the reconcile reports what is
# missing. Documented as a divergence in docs/MAC_MINI.md rather than a silent
# exception.
#
# THE SIDECAR IS THE POINT. oMLX's --model-dir layout records no revision, so a
# directory on disk cannot say which conversion it holds. Writing
# .coralstack-revision next to the model is what makes the pin in
# omlx-models.txt verifiable afterwards, and an unpinned conversion is the
# regression that is hardest to see from a chat window: the numerics of a
# quantisation can change under a rewritten branch with no version to bump.
if (( FETCH_MODELS )); then
	[[ -r "$HERE/omlx-models.txt" ]] || die "no omlx-models.txt beside this script"
	command -v jq >/dev/null 2>&1 || die "jq is needed to read the Hugging Face file list (it ships at /usr/bin/jq on macOS)"

	model_dir="$(sed -n 's/^OMLX_MODEL_DIR=//p' "$STATE/omlx.env" 2>/dev/null | tr -d '"' | head -1)"
	model_dir="${model_dir:-$HOME/.omlx/models}"

	declared="$(omlx_declared "$HERE/omlx-models.txt")" || die "omlx-models.txt has a line that cannot be read (above)"
	while IFS=$'\t' read -r repo rev _settings; do
		[[ -z "$repo" ]] && continue

		log "Fetching $repo at $rev"
		meta="$(curl -fsS -m 60 "https://huggingface.co/api/models/${repo}/revision/${rev}")" \
			|| die "could not read $repo at revision $rev from Hugging Face"
		# Resolve the short pin to the full commit, so the sidecar records
		# something unambiguous even when the file says 7 characters.
		full_rev="$(jq -r '.sha' <<<"$meta")"
		[[ -n "$full_rev" && "$full_rev" != null ]] || die "no .sha for $repo at $rev"

		dest="$model_dir/$repo"
		mkdir -p "$dest"
		while IFS= read -r f; do
			[[ -z "$f" ]] && continue
			mkdir -p "$dest/$(dirname "$f")"
			fetch_chunked \
				"https://huggingface.co/${repo}/resolve/${full_rev}/${f}" \
				"$dest/$f" || die "download of $f failed — re-run to resume"
		done < <(jq -r '.siblings[].rfilename' <<<"$meta")

		# Written LAST, so an interrupted fetch leaves no sidecar and the
		# reconcile reports an unverifiable model rather than a complete one.
		printf '%s\n' "$full_rev" > "$dest/.coralstack-revision"
		log "$repo complete at $full_rev"
	done <<<"$declared"
fi

# ─── Optional: give the declared models their declared settings ──────────────
# omlx-models.txt carries each model's settings on its line: the alias it
# answers to (`coral`), and the ones that change how it loads — remote code,
# speculative decoding, SSD offload. They live in the server's own
# model_settings.json, which nothing else reconciles, so a fresh box or a
# re-downloaded model would otherwise come up as a different model with the
# same name. Run by --fetch-omlx-models after a fetch, or alone.
#
# ONLY WHAT DIFFERS IS SENT, and a person runs it: a load-time change unloads
# the model, and the server refuses its requests until it has (409 "unload is
# pending"). The reconcile reports drift and leaves the fixing to this.
if (( APPLY_SETTINGS )); then
	[[ -r "$STATE/omlx.env" ]] || die "no $STATE/omlx.env — run install.sh once first"
	OMLX_API_KEY="$(sed -n 's/^OMLX_API_KEY=//p' "$STATE/omlx.env" | head -1)"
	port="$(sed -n 's/^OMLX_PORT=//p' "$STATE/omlx.env" | head -1)"
	OMLX_PORT="${port:-8000}"
	model_dir="$(sed -n 's/^OMLX_MODEL_DIR=//p' "$STATE/omlx.env" | tr -d '"' | head -1)"
	model_dir="${model_dir:-$HOME/.omlx/models}"
	if omlx_apply_declared "$HERE/omlx-models.txt" "$model_dir"; then
		:
	elif (( APPLY_SETTINGS == 2 )); then
		# Implied by a fetch, on what may be a fresh box whose server this
		# script has not started yet. Not a reason to stop the install.
		warn "the declared settings were not applied — once oMLX is serving, run: bash $HERE/install.sh --apply-omlx-settings"
	else
		die "not every declared setting could be applied (above)"
	fi
fi

# ─── The Ollama environment agent ────────────────────────────────────────────
# The FILES are always installed, so a rollback has them ready. Whether the
# AGENT runs depends on which runtime serves, and that distinction is
# load-bearing rather than tidiness.
#
# This agent exists only to hand the Ollama GUI app five env vars and to
# self-heal if the Login Item won the boot race. With Ollama stopped, the first
# job is meaningless and the second is actively harmful: the self-heal's job is
# to start Ollama, so leaving it loaded while oMLX serves means a stray
# invocation can resurrect the runtime the cutover just stopped — which is what
# happened on 2026-10-16, seconds after the first cutover, via `open -a
# Ollama`. Both runtimes do not fit in 48 GB.
log "Installing the Ollama env LaunchAgent files"
install -m 0755 "$HERE/com.ollama.host.sh" "$AGENTS/com.ollama.host.sh"
sed "s|__HOME__|$HOME|g" "$HERE/com.ollama.host.plist.template" > "$AGENTS/com.ollama.host.plist"

# `launchctl load` no longer runs RunAtLoad reliably on modern macOS; bootstrap
# into the GUI domain instead. bootout first so a re-run replaces cleanly.
if [[ "$PRIMARY" == ollama ]]; then
	load_agent com.ollama.host "$AGENTS/com.ollama.host.plist" || die "the Ollama env agent is not loaded"
	launchctl kickstart -k "gui/$(id -u)/com.ollama.host"  # simulate a fresh login
else
	launchctl bootout "gui/$(id -u)/com.ollama.host" 2>/dev/null || true
	log "  left UNLOADED — $PRIMARY serves, so Ollama needs no env and must not be revived"
fi

# ─── The reconcile agent ─────────────────────────────────────────────────────
log "Installing the reconcile script, the oMLX tools and the declared state"
install -m 0755 "$HERE/ollama-reconcile.sh" "$STATE/ollama-reconcile.sh"
# The reconcile runs omlx-upgrade.sh when the pin moves; both source the lib.
# omlx-promote.sh is the person's tool at the end of a model trial.
install -m 0644 "$HERE/mini-lib.sh"         "$STATE/mini-lib.sh"
install -m 0755 "$HERE/omlx-upgrade.sh"     "$STATE/omlx-upgrade.sh"
install -m 0755 "$HERE/omlx-promote.sh"     "$STATE/omlx-promote.sh"
install -m 0644 "$HERE/models.txt"          "$STATE/models.txt"
install -m 0644 "$HERE/omlx-models.txt"     "$STATE/omlx-models.txt"
install -m 0644 "$HERE/versions.env"        "$STATE/versions.env"

if [[ -f "$STATE/ollama.env" ]]; then
	log "$STATE/ollama.env exists — leaving it alone"
else
	install -m 0600 "$HERE/ollama.env.example" "$STATE/ollama.env"
	log "Wrote $STATE/ollama.env from the example — EDIT IT NOW:"
	log "  HEALTHCHECK_URL must be the Uptime Kuma push URL, or you get no alerts."
	log "  It is the PUBLIC https://status.<domain>/api/push/<token> form, printed"
	log "  as step 6 of setup.sh on the apps VM (OLLAMA_MINI_PUSH_TOKEN)."
fi

# ─── The oMLX serve agent ────────────────────────────────────────────────────
# Installed whether or not oMLX is the declared primary, so a rollback in
# either direction is one line in versions.env plus a re-run — never a
# re-install under pressure.
log "Installing the oMLX serve wrapper and its config"
install -m 0755 "$HERE/omlx-serve.sh" "$STATE/omlx-serve.sh"

if [[ -f "$STATE/omlx.env" ]]; then
	# LEAVE THE VALUES ALONE, BUT ADD KEYS THAT ARE MISSING.
	#
	# "Leaving it alone" wholesale is how a new setting silently never reaches
	# the box: on 2026-10-17 two keys added to omlx.env.example were invisible
	# here, a `sed` to set them matched nothing, and the experiment they were
	# for appeared to fail for an unrelated reason. The secret and any local
	# overrides must survive a re-run — but a key the repo has learned about
	# since the last install should arrive with it.
	log "$STATE/omlx.env exists — keeping its values, adding any missing keys"
	added=0
	while IFS= read -r line; do
		[[ "$line" =~ ^[A-Z_]+= ]] || continue
		key="${line%%=*}"
		grep -q "^${key}=" "$STATE/omlx.env" && continue
		printf '%s\n' "$line" >> "$STATE/omlx.env"
		log "  added $key"
		added=$((added + 1))
	done < "$HERE/omlx.env.example"
	(( added )) && log "  $added new key(s) appended with their example defaults"
else
	install -m 0600 "$HERE/omlx.env.example" "$STATE/omlx.env"
	# Generate the key here rather than making a human invent one. oMLX will
	# not bind a non-loopback host without it, so an empty value is not a
	# degraded install, it is a server that refuses to start.
	key="$(openssl rand -hex 32)"
	sed -i '' "s|^OMLX_API_KEY=.*|OMLX_API_KEY=$key|" "$STATE/omlx.env"
	log "Wrote $STATE/omlx.env with a freshly generated API key."
	log "  THIS VALUE IS PRINTED ONCE. It has to reach two other places by hand:"
	log "    - services/open-webui/.env on the apps VM, as OMLX_API_KEY"
	log "    - the Perennial client's own config, in its own repo"
	log "  OMLX_API_KEY=$key"
fi

sed "s|__HOME__|$HOME|g" "$HERE/com.coralstack.omlx.plist.template" \
	> "$AGENTS/com.coralstack.omlx.plist"

log "Installing the reconcile LaunchAgent (daily 06:35)"
sed "s|__HOME__|$HOME|g" "$HERE/com.coralstack.ollama-reconcile.plist.template" \
	> "$AGENTS/com.coralstack.ollama-reconcile.plist"
load_agent com.coralstack.ollama-reconcile "$AGENTS/com.coralstack.ollama-reconcile.plist" || die "the reconcile agent is not loaded"

# ─── Which runtime actually serves ───────────────────────────────────────────
# ONE RULE GOVERNS THIS WHOLE BLOCK: nothing here stops Ollama without being
# asked to. The mini is serving the household's chat, and 48 GB cannot hold
# both runtimes' weights and caches, so the switch is a deliberate act with a
# flag of its own rather than a side effect of running the installer.
omlx_installed=0
[[ -x "$STATE/oMLX.app/Contents/MacOS/omlx-cli" ]] && omlx_installed=1

# Does Ollama hold a model RESIDENT? That is the question that matters: a
# running-but-idle Ollama costs nothing, one holding 18-33 GB is what collides
# with oMLX.
#
# REACHABILITY IS PROBED WITH curl, NOT THE CLI, FOR THE SAME REASON THE
# RECONCILE DOES IT THAT WAY. `ollama ps` against a stopped server does not
# fail — the CLI launches the Mac app to satisfy the request. That defect was
# fixed in ollama-reconcile.sh and left sitting here, so install.sh itself
# revived Ollama on every run while reporting that it had stopped it. Found by
# checking the box's state after a run rather than trusting the output.
ollama_resident=0
if curl -fsS -m 3 -o /dev/null "http://127.0.0.1:11434/api/tags" 2>/dev/null; then
	# Only now is the CLI safe: something is already answering on 11434.
	[[ -n "$(/usr/local/bin/ollama ps 2>/dev/null | awk 'NR>1 && NF {print}')" ]] && ollama_resident=1
fi

if [[ "$PRIMARY" == omlx ]]; then
	if (( ! omlx_installed )); then
		log "versions.env declares oMLX primary, but oMLX is not installed yet."
		log "  Run: bash $HERE/install.sh --install-omlx"
	elif (( CUTOVER )); then
		log "CUTOVER: stopping Ollama and starting oMLX"
		# Fatal here, unlike in the upgrade path: starting oMLX on top of a
		# live Ollama is the 48 GB collision this whole design exists to
		# prevent, so refuse rather than create it.
		stop_ollama || die "refusing to start oMLX while Ollama is still running — both runtimes do not fit in 48 GB"

		if ! load_agent com.coralstack.omlx "$AGENTS/com.coralstack.omlx.plist"; then
			start_ollama
			die "cutover aborted: the oMLX agent did not load. Ollama restored."
		fi

		# WAIT FOR IT TO ACTUALLY SERVE, AND FAIL BACK IF IT DOES NOT.
		# The first version of this reported success the moment launchd
		# accepted the job, which is not the same thing at all: on
		# 2026-10-16 it printed "oMLX agent bootstrapped" over a KeepAlive
		# crash loop caused by one bad flag value, and left the box with
		# nothing serving the household. A cutover that cannot verify the
		# new server is not a cutover, it is an outage with a success
		# message.
		key="$(sed -n 's/^OMLX_API_KEY=//p' "$STATE/omlx.env" | head -1)"
		port="$(sed -n 's/^OMLX_PORT=//p' "$STATE/omlx.env" | head -1)"
		port="${port:-8000}"
		log "Waiting for oMLX to answer on :$port (up to 180s)"
		ready=0; omlx_ready && ready=1

		if (( ready )); then
			# CHECK OLLAMA AGAIN, AFTER oMLX IS UP. The relaunches that
			# plagued this cutover all landed AFTER stop_ollama had returned
			# clean — anywhere from 2 to 40 seconds later — so a single check
			# inside stop_ollama cannot prove it stayed down. By here, between
			# the readiness poll and the model scan, enough time has passed
			# for a late relaunch to have shown itself.
			if pgrep -x ollama >/dev/null 2>&1; then
				warn "Ollama came back up AFTER being stopped — killing it again"
				pkill -if 'Ollama.app' 2>/dev/null || true
				pkill -ix ollama 2>/dev/null || true
				sleep 3
				pgrep -x ollama >/dev/null 2>&1 \
					&& warn "it is STILL up; oMLX is serving but the box is one chat request away from loading both models" \
					|| log "  (second kill took; Ollama is down)"
			fi
			log "oMLX is serving on :$port. Ollama is stopped and its login item"
			log "  is disabled, so a reboot will not bring it back alongside oMLX."
			log "  Rollback: MINI_PRIMARY_RUNTIME=ollama in versions.env plus a re-run."
		else
			warn "oMLX did NOT come up within 180s. Failing back to Ollama."
			warn "Last 15 lines of $STATE/logs/omlx.log:"
			tail -15 "$STATE/logs/omlx.log" 2>&1 | sed 's/^/    /' >&2
			launchctl bootout "gui/$(id -u)/com.coralstack.omlx" 2>/dev/null || true
			start_ollama
			die "cutover aborted; Ollama restored. Fix the above, then re-run --cutover."
		fi
	elif (( ollama_resident )); then
		# Deliberately NOT starting oMLX here. Whether oMLX preloads the models
		# it finds in --model-dir at startup is unverified, and if it does, that
		# is 15.45 GB landing on top of Ollama's resident 18-33 GB on a 48 GB
		# box that is currently answering the household. Not worth finding out
		# by accident.
		log "Ollama still holds a model resident, so oMLX was NOT started."
		log "  The agent is installed and ready. To complete the cutover:"
		log "    bash $HERE/install.sh --cutover"
	elif launchctl print "gui/$(id -u)/com.coralstack.omlx" >/dev/null 2>&1 \
		&& curl -fsS -m 5 -o /dev/null \
			-H "Authorization: Bearer $(sed -n 's/^OMLX_API_KEY=//p' "$STATE/omlx.env" 2>/dev/null | head -1)" \
			"http://127.0.0.1:8000/v1/models" 2>/dev/null; then
		# ALREADY SERVING — LEAVE IT ALONE. A plain install.sh run used to
		# bootout and re-bootstrap the live server, which dropped in-flight
		# requests and, worse, meant the reconcile at the end of this script
		# ran against a server still starting up and reported a false "did not
		# answer" finding. Reinstalling scripts is not a reason to restart a
		# healthy inference server.
		log "oMLX is already serving — leaving it running"
	else
		log "Nothing resident in Ollama — starting the oMLX agent"
		load_agent com.coralstack.omlx "$AGENTS/com.coralstack.omlx.plist" || die "the oMLX agent is not loaded"
		omlx_ready || warn "oMLX did not answer within 180s — see $STATE/logs/omlx.log"
	fi
else
	# Declared primary is Ollama. If the oMLX agent is loaded, this run IS the
	# rollback, so take it down — that is the whole point of the flag flip.
	if launchctl print "gui/$(id -u)/com.coralstack.omlx" >/dev/null 2>&1; then
		log "versions.env declares Ollama primary — stopping the oMLX agent"
		launchctl bootout "gui/$(id -u)/com.coralstack.omlx" 2>/dev/null || true
	fi
	# A rollback has to UNDO the disable, or Ollama stays down across reboots
	# and the box serves nothing at all — the one failure worse than either
	# runtime being wrong.
	if ! pgrep -x ollama >/dev/null 2>&1; then
		start_ollama
	fi
	(( omlx_installed )) && log "oMLX stays installed as the forward path; nothing serving from it."
fi

# ─── First run: REPORT ONLY ──────────────────────────────────────────────────
# Not --apply. A declared model set can be tens of GB and an installer should
# never start that unannounced; the daily job will, or you can now.
# WAIT FOR THE SERVER FIRST. The reconcile asks whether oMLX is answering, so
# running it against a server that is still starting manufactures a finding and
# pushes a spurious `down` to the monitor — which is exactly the kind of
# cry-wolf this host has already paid for once.
if [[ "$PRIMARY" == omlx ]] && launchctl print "gui/$(id -u)/com.coralstack.omlx" >/dev/null 2>&1; then
	omlx_ready || warn "oMLX still not answering; the reconcile below will say so"
fi

log "Running the reconcile once in report-only mode"
set +e
OLLAMA_RECONCILE_ENV="$STATE/ollama.env" bash "$STATE/ollama-reconcile.sh"
set -e

cat <<DONE

Installed. Verify:
  launchctl print gui/$(id -u)/com.coralstack.ollama-reconcile | head -20
  tail -f $STATE/logs/ollama-reconcile.log

The report above lists what's out of sync. To act on it:
  bash $STATE/ollama-reconcile.sh --apply      # fetch declared-but-missing models
  bash $HERE/install.sh --upgrade-ollama       # upgrade Ollama to the pinned version
  bash $HERE/install.sh --install-omlx         # install oMLX now (the timer does it too)
  bash $HERE/install.sh --fetch-omlx-models    # download the declared models, apply their settings
  bash $HERE/install.sh --apply-omlx-settings  # only apply the declared settings
  bash $STATE/omlx-promote.sh coral            # end of a model trial: the line to commit

Declared primary runtime: $PRIMARY (MINI_PRIMARY_RUNTIME in versions.env).
  bash $HERE/install.sh --cutover              # stop Ollama, start oMLX

Nothing in this script stops Ollama except --cutover, and the box only ever
serves from one runtime at a time — 48 GB does not hold both. Rollback is one
line in versions.env plus a re-run. See docs/MAC_MINI.md.
DONE
