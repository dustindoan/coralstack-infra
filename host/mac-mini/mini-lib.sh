# CoralStack Mac mini — shared helpers. SOURCED, never run.
#
# Used by install.sh, ollama-reconcile.sh, omlx-upgrade.sh and omlx-promote.sh.
#
# THE CONTRACT:
#   - The sourcing script defines log() and warn(). Nothing here prints any
#     other way.
#   - Nothing here exits. Every function returns non-zero and says why; the
#     caller decides whether that is fatal. That is what lets the daily
#     reconcile share the downloader and the admin-API calls with install.sh:
#     a failed download must not end the reconcile before it has pushed its
#     report, which is what a `die` in here would do.
#   - The oMLX calls read OMLX_API_KEY and OMLX_PORT (default 8000) from the
#     environment. The key is never printed, and is passed to curl in a header
#     on stdin so it never appears in `ps`.
#
# What it exposes:
#   fetch_chunked URL FILE           resumable download, ranged requests
#   load_agent LABEL PLIST           replace a launchd agent without racing it
#   omlx_get PATH / omlx_put PATH JSON / omlx_post PATH
#                                    the admin API (Bearer = OMLX_API_KEY)
#   omlx_wait_ready SECONDS          until /v1/models answers
#   omlx_wait_idle SECONDS           until nothing is running, waiting or loading
#   omlx_smoke MODEL SECONDS         a one-token reply from MODEL
#   omlx_declared FILE               omlx-models.txt as repo<TAB>rev<TAB>settings-json
#   omlx_model_id MODELS-JSON PATH   the server's id for the model at PATH
#   omlx_apply_declared FILE MODEL-DIR   give each declared model its settings

OMLX_PORT="${OMLX_PORT:-8000}"

# ─── The chunked downloader ──────────────────────────────────────────────────
# CHUNKED, BECAUSE A SINGLE LONG STREAM DOES NOT SURVIVE THIS PATH. Measured
# from the mini, same interface, back to back:
#   speed.cloudflare.com, one stream ....... 5.1  MB/s
#   GitHub asset, one long stream .......... 0.35 MB/s, stalls dead
#   GitHub asset, 8MB ranged request ....... 5.5  MB/s
# So neither the link nor the CDN is slow — sustained single connections to it
# degrade and then wedge. Short ranged requests do not.
#
# This also fixes resume, which `curl -C -` could NOT do here: each retry
# re-requests the github.com URL, gets a FRESH signed redirect to
# release-assets.githubusercontent.com, and that new URL answers 200 rather than
# 206 — so curl truncated the output file to zero and started over, every time,
# forever. Fetching explicit ranges sidesteps the whole problem: each chunk
# follows its own redirect, and progress lands in .part on disk.
#
# fetch_chunked <url> <final-path>
fetch_chunked() {
	local url="$1" final="$2"
	local part="${final}.part"
	local CHUNK=8000000
	local total start stop code got

	total="$(curl -fsIL -m 30 "$url" | tr -d '\r' | awk 'tolower($1)=="content-length:"{n=$2} END{print n}')"
	[[ "$total" =~ ^[0-9]+$ ]] || { warn "could not determine the size of $url (content-length missing)"; return 1; }

	# Already complete? Makes this idempotent per FILE, so an interrupted
	# multi-file fetch re-run costs only the unfinished file.
	if [[ -f "$final" ]] && (( $(stat -f %z "$final" 2>/dev/null || echo 0) == total )); then
		log "already have $(basename "$final") ($((total / 1000000)) MB)"
		return 0
	fi

	start=0
	[[ -f "$part" ]] && start="$(stat -f %z "$part" 2>/dev/null || echo 0)"
	(( start > total )) && { rm -f "$part"; start=0; }   # stale/corrupt partial
	(( start > 0 )) && log "resuming at $((start / 1000000))MB"

	while (( start < total )); do
		stop=$(( start + CHUNK - 1 ))
		(( stop >= total )) && stop=$(( total - 1 ))

		# Require 206. A 200 here means the server ignored the Range and is
		# sending the WHOLE file, which appended to .part would silently produce
		# a corrupt archive that still unpacks far enough to look plausible.
		code="$(curl -fL -s -m 120 --retry 5 --retry-all-errors --retry-delay 2 \
			-r "${start}-${stop}" -o "${part}.chunk" -w '%{http_code}' "$url" || echo 000)"
		[[ "$code" == 206 ]] || { warn "chunk at byte $start returned HTTP $code (expected 206) — re-run to resume"; return 1; }

		got="$(stat -f %z "${part}.chunk" 2>/dev/null || echo 0)"
		(( got == stop - start + 1 )) \
			|| { warn "chunk at byte $start was $got bytes, expected $(( stop - start + 1 )) — re-run to resume"; return 1; }

		cat "${part}.chunk" >> "$part"
		rm -f "${part}.chunk"
		start=$(( start + got ))
		# Progress only for a person watching. Under launchd this is a log
		# file, and a carriage-return progress bar there is a wall of noise.
		[[ -t 1 ]] && printf '\r  %s / %s MB' "$((start / 1000000))" "$((total / 1000000))"
	done
	[[ -t 1 ]] && echo

	got="$(stat -f %z "$part" 2>/dev/null || echo 0)"
	(( got == total )) || { warn "assembled $got bytes, expected $total — re-run to resume"; return 1; }
	mv "$part" "$final"
}

# ─── Replacing a launchd agent without racing it ─────────────────────────────
# `launchctl bootstrap` straight after `bootout` fails with "Bootstrap failed:
# 5: Input/output error" while the old job is still unloading — and a graceful
# shutdown is not instant, so this is likely rather than rare for a server.
#
# That is how the third cutover attempt ended with NOTHING running: the bootout
# succeeded, the bootstrap silently failed, the readiness wait correctly found
# no server, and the fail-back fired. The bug was not the race, it was ignoring
# bootstrap's exit status and calling it bootstrapped.
#
# load_agent <label> <plist>
load_agent() {
	local label="$1" plist="$2" uid i; uid="$(id -u)"
	launchctl bootout "gui/$uid/$label" 2>/dev/null || true
	for i in $(seq 1 30); do
		launchctl print "gui/$uid/$label" >/dev/null 2>&1 || break
		sleep 1
	done
	if launchctl print "gui/$uid/$label" >/dev/null 2>&1; then
		warn "$label is still loaded after 30s of bootout — check launchctl print gui/$uid/$label"
		return 1
	fi
	launchctl bootstrap "gui/$uid" "$plist" \
		|| { warn "launchctl bootstrap of $label failed — the agent is NOT running"; return 1; }
}

# ─── The oMLX admin API ──────────────────────────────────────────────────────
# The key goes in through a header read from stdin (`-H @-`), not `-H "..."`:
# an argument is visible to every local user in `ps` for as long as the
# request runs, and some of these requests wait minutes for a model to load.
_omlx_curl() {  # max-seconds curl-args...
	local max="$1"; shift
	printf 'Authorization: Bearer %s\n' "${OMLX_API_KEY:-}" \
		| curl -sS --fail-with-body -m "$max" -H @- "$@" 2>/dev/null
}
# --fail-with-body, not -f: a refused change comes back as a 4xx whose body
# says why ("alias already used by model X"), and -f throws that away.

omlx_get() { _omlx_curl 15 "http://127.0.0.1:${OMLX_PORT}$1"; }

omlx_put() {  # path json
	_omlx_curl 30 -X PUT -H 'Content-Type: application/json' --data "$2" "http://127.0.0.1:${OMLX_PORT}$1"
}

omlx_post() {  # path — the admin actions here take no body; 2 minutes for a rescan
	_omlx_curl 120 -X POST "http://127.0.0.1:${OMLX_PORT}$1"
}

# omlx_wait_ready <seconds>
omlx_wait_ready() {
	local deadline=$(( SECONDS + $1 ))
	while (( SECONDS < deadline )); do
		_omlx_curl 5 -o /dev/null "http://127.0.0.1:${OMLX_PORT}/v1/models" && return 0
		sleep 3
	done
	return 1
}

# IDLE means no request running or queued, and no model part-way through
# loading. An upgrade restarts the server, so anything in flight would be cut
# off mid-reply — and a load in progress is a request about to arrive.
omlx_idle() {
	local a
	a="$(omlx_get /admin/api/activity)" || return 1
	jq -e '.active_models
		| (.total_active_requests // 0) == 0
		  and (.total_waiting_requests // 0) == 0
		  and ([.models[]? | select(.is_loading)] | length) == 0' <<<"$a" >/dev/null 2>&1
}

# omlx_wait_idle <seconds> — polls every 30s.
omlx_wait_idle() {
	local deadline=$(( SECONDS + $1 ))
	while :; do
		omlx_idle && return 0
		(( SECONDS + 30 < deadline )) || return 1
		sleep 30
	done
}

# omlx_smoke <model> <seconds> — one token, which is enough to prove the model
# loads and the engine generates. Long enough a timeout for a cold load: the
# house model is ~21 GB coming off the SSD after a restart.
omlx_smoke() {
	local body
	body="$(jq -cn --arg m "$1" '{model:$m, max_tokens:1, messages:[{role:"user", content:"Reply with OK."}]}')"
	_omlx_curl "$2" -H 'Content-Type: application/json' --data "$body" \
		"http://127.0.0.1:${OMLX_PORT}/v1/chat/completions" \
		| jq -e '.choices | length > 0' >/dev/null 2>&1
}

# ─── The declared model set ──────────────────────────────────────────────────
# omlx-models.txt, one model per line:
#   <org>/<name>@<revision>  [setting=value ...]
# A value is read as JSON when it parses as JSON (true, false, numbers, null)
# and as a string otherwise, so `model_alias=coral` and `mtp_enabled=true`
# both mean what they look like.
#
# omlx_declared <file> — prints repo<TAB>rev<TAB>settings-json per model, and
# returns 1 (after printing the good lines) if any line is malformed.
omlx_declared() {
	local line spec settings bad=0 tok
	while IFS= read -r line; do
		line="${line%%#*}"
		read -r spec settings <<<"$line"
		[[ -z "$spec" ]] && continue
		if [[ "$spec" != *@* ]]; then
			warn "no @revision in '$spec' — pin a revision, never a branch"
			bad=1; continue
		fi
		for tok in $settings; do
			[[ "$tok" =~ ^[a-z0-9_]+=[^[:space:]]+$ ]] || { warn "'$tok' in the $spec line is not setting=value"; bad=1; continue 2; }
		done
		# shellcheck disable=SC2086 # word-splitting the settings is the point
		printf '%s\t%s\t%s\n' "${spec%@*}" "${spec#*@}" \
			"$(jq -cn '$ARGS.positional
				| map(capture("^(?<k>[^=]+)=(?<v>.*)$") | {(.k): (.v as $v | try ($v | fromjson) catch $v)})
				| add // {}' --args $settings)"
	done < "$1"
	return "$bad"
}

# omlx_model_id <models-json> <model-path> — the server names a model by its
# folder, not by its repo, so match on the path it was loaded from.
omlx_model_id() {
	jq -r --arg p "$2" '[.models[]? | select(.model_path == $p) | .id][0] // empty' <<<"$1"
}

# omlx_apply_declared <omlx-models.txt> <model-dir> — sends each declared model
# the settings on its line that differ from what it runs with. Returns 1 if
# any line could not be read or any change was refused.
#
# ONLY WHAT DIFFERS IS SENT, and only a person calls this: a load-time change
# unloads the model, and the server refuses its requests until it has (409
# "unload is pending"). The reconcile reports drift and leaves the fixing here.
omlx_apply_declared() {
	local declared live repo want_settings id diff out rc=0
	declared="$(omlx_declared "$1")" || rc=1
	live="$(omlx_get /admin/api/models)" || { warn "the oMLX admin API did not answer — is oMLX serving?"; return 1; }

	# A model fetched a moment ago is not one the server knows yet. Ask it to
	# look again once, rather than reporting it missing.
	while IFS=$'\t' read -r repo _ _; do
		[[ -n "$repo" && -d "$2/$repo" && -z "$(omlx_model_id "$live" "$2/$repo")" ]] || continue
		log "oMLX does not know $repo yet — asking it to rescan its model folder"
		omlx_post /admin/api/reload >/dev/null || warn "the rescan request failed"
		live="$(omlx_get /admin/api/models)" || { warn "the oMLX admin API stopped answering"; return 1; }
		break
	done <<<"$declared"

	while IFS=$'\t' read -r repo _ want_settings; do
		[[ -z "$repo" ]] && continue
		id="$(omlx_model_id "$live" "$2/$repo")"
		if [[ -z "$id" ]]; then
			warn "$repo is not on the box — fetch it first (install.sh --fetch-omlx-models)"
			continue
		fi
		diff="$(jq -c --argjson w "$want_settings" --arg id "$id" '
			([.models[] | select(.id == $id)][0].settings) as $h
			| $w | with_entries(select($h[.key] != .value))' <<<"$live")"
		if [[ "$diff" == "{}" ]]; then
			log "$id already has its declared settings"
			continue
		fi
		log "$id: setting $diff"
		if out="$(omlx_put "/admin/api/models/$id/settings" "$diff")"; then
			log "  done. If that changed how it loads, it unloads now and the next request reloads it."
		else
			# The usual cause: the alias is already another model's. oMLX
			# allows one model per alias, so it has to come off that one first.
			warn "  refused${out:+: $out}. If an alias is taken, clear it on the other model in the dashboard and re-run."
			rc=1
		fi
	done <<<"$declared"
	return "$rc"
}
