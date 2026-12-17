#!/usr/bin/env bash
# CoralStack first-run bootstrap.
#
# Idempotent: safe to re-run. Generates per-service secrets if missing,
# creates data directories, and brings the stack up.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_ROOT"

# ─── Pinned upstream versions ────────────────────────────────────────────────
# Ente images are digest-pinned directly in services/ente/docker-compose.yml
# (Renovate opens bump PRs). All other service images are pinned in their own
# compose files. This var is the one tag setup.sh injects itself.
JELLYFIN_SSO_VERSION=4.0.0.4

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[1;31mxx\033[0m  %s\n' "$*" >&2; exit 1; }

# ─── Prereqs ─────────────────────────────────────────────────────────────────
# Auto-install missing userland tools on Debian/Ubuntu. Docker itself is out of
# scope — too many install paths (get.docker.com, distro repo, Docker Desktop).
ensure_pkg() {
	local cmd="$1" pkg="${2:-$1}"
	command -v "$cmd" >/dev/null && return 0
	if command -v apt-get >/dev/null; then
		log "Installing $pkg (provides $cmd)"
		sudo apt-get update -qq
		sudo apt-get install -y "$pkg"
	else
		die "$cmd not found, and no apt-get available. Install $pkg manually."
	fi
}

ensure_pkg curl
ensure_pkg unzip
ensure_pkg openssl
# envsubst (used to render services/ente/museum.yaml from its template) ships
# in gettext-base on Debian/Ubuntu, gettext on Fedora/Arch.
ensure_pkg envsubst gettext-base
# jq parses Pocket ID's API responses when reconciling OIDC clients.
ensure_pkg jq

command -v docker >/dev/null || die "docker not found. Install Docker Engine first: curl -fsSL https://get.docker.com | sudo sh"
docker compose version >/dev/null 2>&1 || die "docker compose v2 not found (bundled with modern Docker Engine)."

# ─── Root .env ───────────────────────────────────────────────────────────────
if [[ ! -f .env ]]; then
	log "Creating .env from .env.example — edit it before continuing."
	cp .env.example .env
	warn "Set COMMUNITY, BASE_DOMAIN, STORAGE_PATH in .env, then re-run ./setup.sh"
	exit 0
fi

# shellcheck disable=SC1091
set -a; source .env; set +a

: "${BASE_DOMAIN:?BASE_DOMAIN is not set in .env}"
: "${STORAGE_PATH:?STORAGE_PATH is not set in .env}"
: "${ACME_EMAIL:?ACME_EMAIL is not set in .env (required for Lets Encrypt)}"
: "${CF_API_TOKEN:?CF_API_TOKEN is not set in .env (required for Cloudflare DNS-01 ACME)}"
: "${DATA_PATH:=./data}"

# Resolve DATA_PATH to absolute so every compose file (root + included) gets
# the same mount paths. Docker compose's `include:` resolves relative paths
# relative to the INCLUDED file's directory, not the project root — so a
# DATA_PATH of "./data" means different dirs in root vs service compose
# files. Absolute paths sidestep the ambiguity entirely.
if [[ "$DATA_PATH" != /* ]]; then
	ABS_DATA_PATH="$REPO_ROOT/${DATA_PATH#./}"
	# Normalize to a real path (handles .., symlinks, double slashes)
	mkdir -p "$ABS_DATA_PATH"
	ABS_DATA_PATH="$(cd "$ABS_DATA_PATH" && pwd)"
	log "Resolved DATA_PATH → $ABS_DATA_PATH (was: $DATA_PATH)"
	# Write the absolute path back to .env so future setup.sh runs AND
	# `docker compose` invocations both see the same resolved value.
	if grep -q '^DATA_PATH=' .env; then
		sed -i.bak "s|^DATA_PATH=.*|DATA_PATH=$ABS_DATA_PATH|" .env && rm -f .env.bak
	else
		printf '\nDATA_PATH=%s\n' "$ABS_DATA_PATH" >> .env
	fi
	DATA_PATH="$ABS_DATA_PATH"
else
	ABS_DATA_PATH="$DATA_PATH"
fi

# Backup repository path. Defaults to a local repo under DATA_PATH (which
# backup.sh excludes from the snapshot so it never captures itself). Same
# host as the data, so it's a working/testable repo — NOT real durability;
# docs/BACKUPS.md covers pointing it offsite. Resolve to absolute and persist,
# same as DATA_PATH, so compose and future runs agree.
: "${BACKUP_REPO_PATH:=}"
if [[ -z "$BACKUP_REPO_PATH" ]]; then
	BACKUP_REPO_PATH="$DATA_PATH/backup/repo"
elif [[ "$BACKUP_REPO_PATH" != /* ]]; then
	BACKUP_REPO_PATH="$REPO_ROOT/${BACKUP_REPO_PATH#./}"
fi
if grep -q '^BACKUP_REPO_PATH=' .env; then
	sed -i.bak "s|^BACKUP_REPO_PATH=.*|BACKUP_REPO_PATH=$BACKUP_REPO_PATH|" .env && rm -f .env.bak
else
	printf '\nBACKUP_REPO_PATH=%s\n' "$BACKUP_REPO_PATH" >> .env
fi

[[ -d "$STORAGE_PATH" ]] || warn "STORAGE_PATH ($STORAGE_PATH) doesn't exist yet — create it before starting services that need it."

# ─── Data dirs ───────────────────────────────────────────────────────────────
log "Creating data directories under $DATA_PATH"
mkdir -p \
	"$DATA_PATH/caddy/data" "$DATA_PATH/caddy/config" \
	"$DATA_PATH/pocket-id" \
	"$DATA_PATH/vaultwarden" \
	"$DATA_PATH/jellyfin/config" "$DATA_PATH/jellyfin/cache" \
	"$DATA_PATH/dispatcharr" \
	"$DATA_PATH/sonarr" \
	"$DATA_PATH/radarr" \
	"$DATA_PATH/prowlarr" \
	"$DATA_PATH/qbittorrent" \
	"$DATA_PATH/portainer" \
	"$DATA_PATH/ente/postgres" "$DATA_PATH/ente/museum-data" \
	"$DATA_PATH/open-webui" \
	"$DATA_PATH/new-api" \
	"$DATA_PATH/uptime-kuma" \
	"$DATA_PATH/radicale/collections" \
	"$DATA_PATH/latchkey" \
	"$DATA_PATH/backup/staging" "$DATA_PATH/backup/cache" \
	"$BACKUP_REPO_PATH"

# The VPN config each Gluetun reads: the downloaded .ovpn, with an address its hostname lists in place of
# the hostname. An address that is still listed is kept. services/vpn-watch moves it if it dies.
mkdir -p "$DATA_PATH/vpn/arr-vpn" "$DATA_PATH/vpn/dispatcharr-vpn"
for vpn in arr dispatcharr; do
	[[ -f "services/$vpn/expressvpn.ovpn" ]] || continue
	sh services/vpn-watch/watch.sh render "services/$vpn/expressvpn.ovpn" "$DATA_PATH/vpn/$vpn-vpn" \
		|| warn "VPN: could not write the config for $vpn-vpn, so that tunnel may not start"
done

# Ente photo blobs land on STORAGE_PATH (USB-attached storage), not DATA_PATH
# (root FS). Pre-create the bucket dir if STORAGE_PATH is mounted; if it isn't,
# the compose's ${STORAGE_PATH:?...} guard will fail fast with a clear error.
if [[ -d "$STORAGE_PATH" ]]; then
	mkdir -p "$STORAGE_PATH/ente-minio"
	# The *arr-managed root. shows/ and movies/ are the libraries Jellyfin
	# mounts read-only; downloads/ is the landing area the download client
	# writes into. All live under media/ so the *arr stack mounts that single
	# directory and hardlinks between them (see services/arr).
	mkdir -p "$STORAGE_PATH/media/shows" "$STORAGE_PATH/media/movies" "$STORAGE_PATH/media/downloads"
fi

# ─── Per-service secrets ─────────────────────────────────────────────────────
# Copy .env.example → .env for any service that doesn't have one yet, then
# fill in blank secrets. Each service's secret generation is opt-in below.

init_service_env() {
	local svc="$1"
	local path="services/$svc/.env"
	local example="services/$svc/.env.example"
	[[ -f "$example" ]] || return 0
	if [[ ! -f "$path" ]]; then
		log "Initializing services/$svc/.env"
		cp "$example" "$path"
	fi
}

# Fill a blank KEY= line in a file with a generated value. No-op if already set.
#
# If the key is ABSENT entirely, append it. That case is not hypothetical: an
# existing deployment's .env was copied from the .env.example as it stood on
# the day it was created, so any key added to the example LATER never reaches
# it — init_service_env only copies when the file is missing. Without this,
# every future token silently skips every existing box, and the failure is
# quiet: setup.sh reports success and the service comes up unwired. That is
# exactly what DRIFT_PUSH_TOKEN did on 2026-08-30.
fill_secret() {
	local file="$1" key="$2" value="$3"
	if grep -qE "^${key}=$" "$file"; then
		# Use a temp file to avoid sed portability issues between GNU/BSD.
		awk -v k="$key" -v v="$value" '
			$0 ~ "^" k "=$" { print k "=" v; next }
			{ print }
		' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
		log "Generated $key in $file"
	elif ! grep -qE "^${key}=" "$file"; then
		printf '%s=%s\n' "$key" "$value" >> "$file"
		log "Added missing $key to $file (new since this .env was created)"
	fi
}

# Unconditionally set KEY=value in a file (used for paths derived from root
# .env, which should always stay in sync). Creates the line if missing.
set_value() {
	local file="$1" key="$2" value="$3"
	if grep -qE "^${key}=" "$file"; then
		awk -v k="$key" -v v="$value" '
			$0 ~ "^" k "=" { print k "=" v; next }
			{ print }
		' "$file" > "$file.tmp" && mv "$file.tmp" "$file"
	else
		echo "${key}=${value}" >> "$file"
	fi
}

gen_hex()    { openssl rand -hex 32; }
gen_base64() { openssl rand -base64 48 | tr -d '\n'; }

# ─── Declarative OIDC clients ────────────────────────────────────────────────
# Reconcile services/pocket-id/clients/*.client against Pocket ID's REST API.
# See services/pocket-id/clients/_README.md for why this is a function and not
# a container: the API lets the CALLER choose both the client id and the client
# secret, so nothing is captured from a one-time response and nothing is read
# back. That is what makes `fill_secret` sufficient here.
#
# Reachability: pocket-id does not publish to the LAN, and setup.sh runs on the
# host rather than inside the compose network, so services/pocket-id/docker-
# compose.yml binds 127.0.0.1:1411 — the same loopback-only shape Homepage uses.
POCKET_ID_API="http://127.0.0.1:1411"

pid_api() {  # method path [json]
	local method="$1" path="$2" body="${3:-}"
	if [[ -n "$body" ]]; then
		curl -sS -m 20 -X "$method" "$POCKET_ID_API$path" \
			-H "X-API-KEY: $POCKET_ID_API_KEY" \
			-H 'Content-Type: application/json' -d "$body"
	else
		curl -sS -m 20 -X "$method" "$POCKET_ID_API$path" \
			-H "X-API-KEY: $POCKET_ID_API_KEY"
	fi
}

register_oidc_client() (          # subshell: the declaration's vars stay local
	decl="$1"
	# shellcheck disable=SC1090
	. "$decl"

	# Skip a client whose service is not in the compose include list. Matrix is
	# declared before it is deployed, and its .env does not exist until then.
	if [[ -n "${REQUIRES_SERVICE:-}" ]] &&
	   ! grep -qE "^[[:space:]]*-[[:space:]]*services/${REQUIRES_SERVICE}/" docker-compose.yml; then
		return 0
	fi
	[[ -f "$TARGET_ENV" ]] || { warn "OIDC: $TARGET_ENV missing — skipping $CLIENT_NAME"; return 0; }

	callbacks="$(printf '%s' "$CALLBACK_URLS" | envsubst '$BASE_DOMAIN')"
	# CALLBACK_URLS is comma-separated in the declaration, a JSON array in the API.
	cb_json="$(printf '%s' "$callbacks" | jq -R 'split(",") | map(gsub("^\\s+|\\s+$";""))')"

	code="$(curl -sS -m 20 -o /dev/null -w '%{http_code}' \
		-H "X-API-KEY: $POCKET_ID_API_KEY" "$POCKET_ID_API/api/oidc/clients/$CLIENT_ID")"

	case "$code" in
		200)
			# Keep the callback list in sync. A declaration whose callback cannot be
			# corrected is only half declarative — and it bit immediately: fixing the
			# Matrix provider ULID moves the callback, and without this the client
			# would keep the old one and login would fail with nothing obviously wrong.
			have_cb="$(pid_api GET "/api/oidc/clients/$CLIENT_ID" | jq -r '[.callbackURLs[]?] | sort | join(",")')"
			want_cb="$(printf '%s' "$cb_json" | jq -r 'sort | join(",")')"
			if [[ "$have_cb" != "$want_cb" ]]; then
				if pid_api PUT "/api/oidc/clients/$CLIENT_ID" \
					"$(jq -n --arg n "$CLIENT_NAME" --argjson cb "$cb_json" --argjson pkce "${PKCE:-false}" --argjson grp "${GROUP_RESTRICTED:-false}" \
					'{name:$n, callbackURLs:$cb, pkceEnabled:$pkce, isGroupRestricted:$grp}')" >/dev/null 2>&1; then
					log "OIDC: $CLIENT_NAME callbacks [$have_cb] -> [$want_cb]"
				else
					warn "OIDC: $CLIENT_NAME callbacks differ and could not be updated"
				fi
			fi
			;;
		404)
			log "OIDC: creating client $CLIENT_NAME ($CLIENT_ID)"
			payload="$(jq -n \
				--arg id "$CLIENT_ID" --arg name "$CLIENT_NAME" \
				--argjson cb "$cb_json" \
				--argjson pkce "${PKCE:-false}" \
				--argjson grp "${GROUP_RESTRICTED:-false}" \
				'{id:$id, name:$name, callbackURLs:$cb, pkceEnabled:$pkce, isGroupRestricted:$grp}')"
			if ! pid_api POST /api/oidc/clients "$payload" | jq -e '.id' >/dev/null 2>&1; then
				warn "OIDC: creating $CLIENT_NAME failed — left for the admin UI"
				return 0
			fi
			;;
		401|403) warn "OIDC: POCKET_ID_API_KEY rejected (HTTP $code) — skipping all clients"; return 1 ;;
		*)       warn "OIDC: Pocket ID returned HTTP $code for $CLIENT_NAME — skipping"; return 0 ;;
	esac

	# Only mint a secret when the consuming .env has none. An existing secret is
	# never rotated: that would break a running service, and Pocket ID cannot
	# return an existing secret's value anyway, so we could not put it back.
	if grep -qE "^${SECRET_KEY}=.+" "$TARGET_ENV"; then
		return 0
	fi
	# Allowed groups, before the secret: a group-restricted client with no groups
	# allowed authenticates nobody, so a newly created client is useless until
	# this runs. Resolved by NAME so the declarations stay readable; a missing
	# group is a WARNING and never an auto-create, because a typo would silently
	# produce an empty group and a client that looks configured and admits no one.
	if [[ -n "${ALLOWED_GROUPS:-}" ]]; then
		groups_json="$(pid_api GET /api/user-groups)"
		want_ids=(); missing=()
		for g in ${ALLOWED_GROUPS//,/ }; do
			gid="$(printf '%s' "$groups_json" | jq -r --arg n "$g" '(.data // .)[] | select(.name==$n) | .id' | head -1)"
			if [[ -n "$gid" && "$gid" != null ]]; then want_ids+=("$gid"); else missing+=("$g"); fi
		done
		(( ${#missing[@]} )) && warn "OIDC: $CLIENT_NAME — no such group(s): ${missing[*]} (create them first, see ONBOARDING.md §0.5)"
		if (( ${#want_ids[@]} )); then
			# Only PUT when the set actually differs, so a steady state is silent.
			have="$(pid_api GET "/api/oidc/clients/$CLIENT_ID" | jq -r '[.allowedUserGroups[]?.name] | sort | join(",")')"
			want="$(printf '%s\n' ${ALLOWED_GROUPS//,/ } | sort | paste -sd, -)"
			if [[ "$have" != "$want" ]]; then
				ids_json="$(printf '%s\n' "${want_ids[@]}" | jq -R . | jq -s '{userGroupIds: .}')"
				if pid_api PUT "/api/oidc/clients/$CLIENT_ID/allowed-user-groups" "$ids_json" >/dev/null 2>&1; then
					log "OIDC: $CLIENT_NAME allowed groups [$have] -> [$want]"
				else
					warn "OIDC: $CLIENT_NAME — could not set allowed groups; it will admit nobody until fixed in the admin UI"
				fi
			fi
		fi
	fi

	secret="$(gen_hex)"
	if pid_api POST "/api/oidc/clients/$CLIENT_ID/secrets" \
			"$(jq -n --arg s "$secret" '{secret:$s}')" | jq -e '.' >/dev/null 2>&1; then
		fill_secret "$TARGET_ENV" "$ID_KEY"     "$CLIENT_ID"
		fill_secret "$TARGET_ENV" "$SECRET_KEY" "$secret"
		log "OIDC: wired $CLIENT_NAME into $TARGET_ENV"
	else
		warn "OIDC: could not set a secret for $CLIENT_NAME — $TARGET_ENV left blank"
	fi
)

init_service_env pocket-id
init_service_env vaultwarden
init_service_env ente
init_service_env open-webui
init_service_env dispatcharr
init_service_env homepage
init_service_env admin-gate
init_service_env jellyfin
init_service_env backup
init_service_env smart
init_service_env matrix
init_service_env autokuma
init_service_env drift
init_service_env new-api
init_service_env verbatim
init_service_env latchkey

fill_secret services/pocket-id/.env   ENCRYPTION_KEY      "$(gen_hex)"
fill_secret services/vaultwarden/.env ADMIN_TOKEN         "$(gen_base64)"
fill_secret services/open-webui/.env  WEBUI_SECRET_KEY      "$(gen_hex)"
fill_secret services/new-api/.env     SESSION_SECRET        "$(gen_hex)"
fill_secret services/new-api/.env     CRYPTO_SECRET         "$(gen_hex)"
fill_secret services/new-api/.env     NEW_API_ROOT_PASSWORD "$(gen_hex)"
fill_secret services/verbatim/.env    VERBATIM_API_KEY      "$(gen_hex)"
fill_secret services/homepage/.env    HOMEPAGE_AUTH_SECRET  "$(gen_hex)"
fill_secret services/latchkey/.env    LATCHKEY_SESSION_SECRET "$(gen_hex)"
fill_secret services/latchkey/.env    LATCHKEY_SCIM_TOKEN   "$(gen_hex)"
# oauth2-proxy takes exactly 16, 24 or 32 bytes, as URL-safe base64.
fill_secret services/admin-gate/.env  OAUTH2_PROXY_COOKIE_SECRET "$(openssl rand -base64 32 | tr '+/' '-_')"

# Homepage's committed config references {{HOMEPAGE_VAR_BASE_DOMAIN}} for the
# member-facing links; keep it in sync with the root .env. The Jellyfin and
# qBittorrent keys are filled in once the stack is up (below). The *arr keys
# stay blank until someone fills them in; they're optional (a blank key just
# means a link + status dot instead of a live widget).
[[ -f services/homepage/.env ]] && set_value services/homepage/.env HOMEPAGE_VAR_BASE_DOMAIN "$BASE_DOMAIN"

# ─── AutoKuma: monitoring config as code ─────────────────────────────────────
# Uptime Kuma stores its monitor set only in its own DB and v2 removed the JSON
# export/import, so AutoKuma reconciles it from declarative files instead.
#
# Push tokens are generated HERE rather than copied out of Kuma's UI, because
# AutoKuma can pin them. That inverts the usual dance — instead of "create the
# monitor, copy its generated token, paste it into the .env", the token is
# known first and both ends are wired from it. AutoKuma enforces exactly 32
# alphanumeric characters; `openssl rand -hex 16` fits, and a malformed token
# is NOT a loud failure (the monitor is skipped with a WARN each sync cycle),
# so don't hand-edit these into something shorter.
gen_push_token() { openssl rand -hex 16; }

if [[ -f services/autokuma/.env ]]; then
	fill_secret services/autokuma/.env BACKUP_PUSH_TOKEN     "$(gen_push_token)"
	fill_secret services/autokuma/.env SMART_APPS_PUSH_TOKEN "$(gen_push_token)"
	fill_secret services/autokuma/.env SMART_HOST_PUSH_TOKEN "$(gen_push_token)"
	fill_secret services/autokuma/.env DRIFT_PUSH_TOKEN       "$(gen_push_token)"
	fill_secret services/autokuma/.env OLLAMA_MINI_PUSH_TOKEN "$(gen_push_token)"

	# shellcheck disable=SC1091
	set -a; source services/autokuma/.env; set +a

	# Wire the SAME tokens into the services that post the heartbeats. The
	# container-side ones use Kuma's internal name; the Proxmox host is not on
	# the coralstack docker network, so its URL has to be the public one (it
	# hairpins back through eero) and is printed at the end for the host
	# installer rather than written to a file here.
	# Fill only when blank, and say something when it differs. HEALTHCHECK_URL
	# is deliberately pluggable (healthchecks.io, a co-op member's box — see
	# services/backup/.env.example), so an admin who pointed it somewhere on
	# purpose must not have it silently rewritten on the next setup.sh run.
	wire_healthcheck() {
		local file="$1" token="$2" label="$3"
		[[ -f "$file" && -n "$token" ]] || return 0
		local want="http://uptime-kuma:3001/api/push/${token}"
		local have
		have="$(grep -E '^HEALTHCHECK_URL=' "$file" | head -1 | cut -d= -f2-)"
		if [[ -z "$have" ]]; then
			set_value "$file" HEALTHCHECK_URL "$want"
			log "Wired $label dead-man's-switch → Uptime Kuma push monitor"
		elif [[ "$have" != "$want" ]]; then
			warn "$file already has a HEALTHCHECK_URL pointing elsewhere — leaving it alone."
			warn "    To use the AutoKuma-managed monitor instead, set it to: $want"
		fi
	}
	wire_healthcheck services/backup/.env "${BACKUP_PUSH_TOKEN:-}"     "backup"
	wire_healthcheck services/smart/.env  "${SMART_APPS_PUSH_TOKEN:-}" "SMART (apps VM)"
	wire_healthcheck services/drift/.env  "${DRIFT_PUSH_TOKEN:-}"      "deploy drift"

	# Render the monitor definitions into the directory AutoKuma mounts.
	# Plain .toml files are copied; .toml.template files get substituted.
	# Re-rendered on every run so edits to the repo's definitions actually
	# reach the box — these are declarative and owned by the repo, unlike
	# ente/museum.yaml which carries runtime state and is rendered once.
	autokuma_out="$DATA_PATH/autokuma/monitors"
	mkdir -p "$autokuma_out" "$DATA_PATH/autokuma/data"
	# The shared front door's address, from PROXY_PROTOCOL_FROM. Only a single
	# address can be probed, so a range or an unset value renders no monitor.
	FRONT_DOOR_HOST="${PROXY_PROTOCOL_FROM:-}"
	FRONT_DOOR_HOST="${FRONT_DOOR_HOST%/32}"
	[[ "$FRONT_DOOR_HOST" =~ ^[0-9]+(\.[0-9]+){3}$ ]] || FRONT_DOOR_HOST=""
	export FRONT_DOOR_HOST
	rendered=0
	for f in services/autokuma/monitors/*.toml; do
		[[ -e "$f" ]] || continue
		cp "$f" "$autokuma_out/$(basename "$f")"
		rendered=$((rendered + 1))
	done
	for f in services/autokuma/monitors/*.toml.template; do
		[[ -e "$f" ]] || continue
		out="$autokuma_out/$(basename "$f" .template)"
		if [[ "$(basename "$f")" == front-door.toml.template && -z "$FRONT_DOOR_HOST" ]]; then
			# No front door now. A copy left from when there was one would keep
			# probing an address nothing serves: say so rather than delete it.
			[[ -f "$out" ]] && warn "Stale monitor definition: $out, but PROXY_PROTOCOL_FROM is no longer a single address. Delete it AND the monitor in Kuma's UI if the front door is gone."
			continue
		fi
		envsubst '$BASE_DOMAIN $BACKUP_PUSH_TOKEN $SMART_APPS_PUSH_TOKEN $SMART_HOST_PUSH_TOKEN $DRIFT_PUSH_TOKEN $OLLAMA_MINI_PUSH_TOKEN $NTFY_TOPIC $FRONT_DOOR_HOST' \
			< "$f" > "$out"
		rendered=$((rendered + 1))
	done
	log "Rendered $rendered AutoKuma monitor definition(s) to $autokuma_out"

	# Stale definitions: a monitor file deleted from the repo leaves its
	# rendered copy behind, and AutoKuma keeps reconciling it forever. Flag
	# rather than auto-delete — silently removing monitoring is worse.
	for f in "$autokuma_out"/*.toml; do
		[[ -e "$f" ]] || continue
		b="$(basename "$f")"
		if [[ ! -f "services/autokuma/monitors/$b" && ! -f "services/autokuma/monitors/$b.template" ]]; then
			warn "Stale monitor definition: $f has no source in services/autokuma/monitors/."
			warn "    If you removed it deliberately, delete this file AND the monitor in Kuma's UI."
		fi
	done
fi

# Restic repo password is a TIER-1 secret: lose it and every backup is
# unrecoverable. Warn loudly the first time we generate one so the admin
# records it on paper (see secret tiering) instead of trusting it lives only
# inside services/backup/.env on the very host the backups are meant to survive.
if [[ -f services/backup/.env ]] && grep -qE '^RESTIC_PASSWORD=$' services/backup/.env; then
	fill_secret services/backup/.env RESTIC_PASSWORD "$(gen_base64)"
	warn "Generated RESTIC_PASSWORD in services/backup/.env — this is a TIER-1 secret."
	warn "Without it your backups are UNRECOVERABLE. Copy it to paper in the safe now:"
	warn "    grep '^RESTIC_PASSWORD=' services/backup/.env"
fi

# Ente secrets — sized to match what museum's libsodium APIs decode to
# (crypto_secretbox_KEYBYTES=32 for ENTE_MUSEUM_KEY, generichash_BYTES_MAX=64
# for ENTE_MUSEUM_HASH). Don't change these sizes without checking museum's
# source. fill_secret is no-op when value already set, so re-runs are safe and
# you can migrate by copying an existing services/ente/.env in.
fill_secret services/ente/.env ENTE_DB_PASSWORD     "$(openssl rand -base64 21 | tr -d '\n')"
fill_secret services/ente/.env ENTE_MINIO_USER      "minio-$(openssl rand -base64 6 | tr -d '\n+/=')"
fill_secret services/ente/.env ENTE_MINIO_PASSWORD  "$(openssl rand -base64 21 | tr -d '\n')"
fill_secret services/ente/.env ENTE_MUSEUM_KEY      "$(openssl rand -base64 32 | tr -d '\n')"
fill_secret services/ente/.env ENTE_MUSEUM_HASH     "$(openssl rand -base64 64 | tr -d '\n')"
# JWT secret uses URL-safe base64 (per Ente's quickstart.sh: sodium_base64_VARIANT_URLSAFE).
fill_secret services/ente/.env ENTE_JWT_SECRET      "$(openssl rand -base64 32 | tr -d '\n' | tr '+/' '-_')"

# ─── Ente museum.yaml render ─────────────────────────────────────────────────
# museum.yaml is mounted into the ente-museum container; its content depends
# on per-deploy values (BASE_DOMAIN, generated secrets). We render it once
# from services/ente/museum.yaml.template and write to ${DATA_PATH}/ente/
# museum.yaml. Skip on re-runs so hand edits to the rendered file survive.
#
# Footgun: the template ships with permissive defaults so first-install
# signup works (`disable-registration: false`, `admins:` unset). If you `rm`
# the rendered file and re-run setup.sh to pick up template changes, your
# runtime customizations (admin user IDs, registration lockdown) are wiped
# and the next museum restart re-opens registration to the world. We can't
# detect this from inside setup.sh after the fact, so loud warnings + an
# auto-backup-of-existing-file are the mitigations:
ente_museum_yaml="$DATA_PATH/ente/museum.yaml"
ente_museum_template="services/ente/museum.yaml.template"

if [[ -f "$ente_museum_yaml" ]]; then
	# Auto-backup so re-rendering can be undone. Cheap insurance.
	# Filename includes a unix timestamp so multiple backups don't collide.
	cp "$ente_museum_yaml" "$ente_museum_yaml.bak.$(date +%s)"
fi

if [[ ! -f "$ente_museum_yaml" ]]; then
	# Either fresh install OR user explicitly rm'd to force re-render.
	log "Rendering $ente_museum_yaml from museum.yaml.template"
	# shellcheck disable=SC1091
	set -a; source services/ente/.env; set +a
	# Allowlist substitution to avoid clobbering any other $VAR-shaped strings
	# the template might gain in the future.
	envsubst '$BASE_DOMAIN $ENTE_DB_PASSWORD $ENTE_MINIO_USER $ENTE_MINIO_PASSWORD $ENTE_MUSEUM_KEY $ENTE_MUSEUM_HASH $ENTE_JWT_SECRET' \
		< "$ente_museum_template" > "$ente_museum_yaml"
	# If a backup exists from a previous render, this is almost certainly a
	# re-render after rm — warn loudly so admin remembers to re-apply runtime
	# customizations (internal.admins, disable-registration, etc.) before the
	# next museum restart.
	latest_bak=$(ls -1t "$ente_museum_yaml".bak.* 2>/dev/null | head -1 || true)
	if [[ -n "$latest_bak" ]]; then
		warn "museum.yaml was just regenerated from template — runtime customizations from the previous version are NOT carried over."
		warn "Compare against the backup and re-apply admin/disable-registration before restarting museum:"
		warn "    diff $latest_bak $ente_museum_yaml"
		warn "Specifically AT RISK on re-render: internal.admins, internal.disable-registration."
	fi
fi

# ─── Reconcile the declared OIDC clients ─────────────────────────────────────
# Runs before the stack comes up so the credentials are in place when the
# consuming services start. Needs Pocket ID already running and one API key:
# Administration -> API Keys in its admin UI, shown once, pasted into .env.
if [[ -n "${POCKET_ID_API_KEY:-}" ]] && compgen -G 'services/pocket-id/clients/*.client' >/dev/null; then
	if curl -sS -m 5 -o /dev/null "$POCKET_ID_API/api/oidc/clients" 2>/dev/null ||
	   [[ "$(curl -sS -m 5 -o /dev/null -w '%{http_code}' "$POCKET_ID_API/api/oidc/clients" 2>/dev/null)" != "000" ]]; then
		for decl in services/pocket-id/clients/*.client; do
			register_oidc_client "$decl" || break
		done
	else
		warn "Pocket ID is not reachable on $POCKET_ID_API — skipping OIDC client reconcile."
		warn "  It has to be up first: ./setup.sh once to start it, then re-run."
	fi
elif compgen -G 'services/pocket-id/clients/*.client' >/dev/null; then
	log "POCKET_ID_API_KEY is blank — OIDC clients not reconciled (this is the one manual bootstrap)."
	log "  Create a key at https://id.${BASE_DOMAIN} -> Administration -> API Keys (shown once)"
	log "  Put it in .env as POCKET_ID_API_KEY, then re-run ./setup.sh."
fi

# ─── Matrix (Synapse + MAS + Element) ────────────────────────────────────────
# Skipped entirely if matrix is commented out of the top-level compose.
if grep -qE '^\s*-\s*services/matrix/' docker-compose.yml; then

	# HEX, NOT base64 — unlike every other DB password in this stack, this one
	# is interpolated into a URI (MAS takes `database.uri`), and base64's @ / +
	# characters silently corrupt the connection string rather than failing
	# loudly. 48 hex chars is plenty of entropy and URI-safe by construction.
	fill_secret services/matrix/.env MATRIX_DB_PASSWORD                "$(openssl rand -hex 24)"
	fill_secret services/matrix/.env MATRIX_MAS_CLIENT_SECRET          "$(gen_hex)"
	fill_secret services/matrix/.env MATRIX_MAS_SHARED_SECRET            "$(gen_hex)"
	# MAS requires EXACTLY 64 hex characters here and refuses to start otherwise.
	fill_secret services/matrix/.env MATRIX_MAS_ENCRYPTION             "$(openssl rand -hex 32)"
	fill_secret services/matrix/.env MATRIX_MACAROON_SECRET            "$(gen_hex)"
	fill_secret services/matrix/.env MATRIX_FORM_SECRET                "$(gen_hex)"

	mkdir -p "$DATA_PATH/matrix/synapse" "$DATA_PATH/matrix/keys" "$DATA_PATH/matrix/db"

	# MAS signing key. Generated as a file because a PEM inlined into templated
	# YAML is a whitespace bug waiting to happen.
	if [[ ! -f "$DATA_PATH/matrix/keys/rsa.pem" ]]; then
		log "Generating MAS signing key"
		openssl genrsa -out "$DATA_PATH/matrix/keys/rsa.pem" 2048 2>/dev/null
		chmod 600 "$DATA_PATH/matrix/keys/rsa.pem"
	fi

	# Synapse's federation signing key. THIS IS THE SERVER'S IDENTITY to the
	# rest of the Matrix network — lose it and peers treat you as an impostor
	# and rooms break. Only Synapse can generate it in the right format, so we
	# run the image's `generate` once. It also writes a homeserver.yaml and a
	# log.config; we keep the log.config and render our own homeserver.yaml
	# over the top immediately below.
	synapse_key="$DATA_PATH/matrix/synapse/${BASE_DOMAIN}.signing.key"
	if [[ ! -f "$synapse_key" ]]; then
		log "Generating Synapse signing key (one-shot container run)"
		# BOTH of the next two lines are load-bearing, and leaving either out
		# makes the render below fail with EACCES. Measured 2026-10-15:
		#   - mkdir first, because Docker creates a MISSING bind-mount source
		#     directory as root.
		#   - --user, because Synapse's entrypoint chowns /data to its own
		#     in-container user (991) when it runs as root. That is what
		#     happened: data/matrix/synapse ended up drwxrwxr-x 991:991, with
		#     no group write for the admin (1000), so rendering homeserver.yaml
		#     by shell redirect died — after the signing key had been written,
		#     leaving the deploy half-done.
		# Verified in a scratch dir: generate succeeds as 1000:1000 and every
		# file it writes is admin-owned and overwritable.
		mkdir -p "$DATA_PATH/matrix/synapse"
		docker run --rm \
			--user "$(id -u):$(id -g)" \
			-v "$DATA_PATH/matrix/synapse:/data" \
			-e SYNAPSE_SERVER_NAME="$BASE_DOMAIN" \
			-e SYNAPSE_REPORT_STATS=no \
			ghcr.io/element-hq/synapse:v1.159.0 generate >/dev/null
		[[ -f "$synapse_key" ]] || die "Synapse did not produce $synapse_key — check the run above."
	fi

	# shellcheck disable=SC1091
	set -a; source services/matrix/.env; set +a

	# homeserver.yaml and mas-config.yaml are ALWAYS re-rendered. Unlike Ente's
	# museum.yaml there is no runtime state in them — registration lockdown and
	# the federation allowlist live in the template, so re-rendering restores
	# the safe posture rather than destroying it. Federation peers are added by
	# editing the template and re-running, which is the point.
	log "Rendering Matrix configs"
	envsubst '$DATA_PATH $BASE_DOMAIN $MATRIX_DB_PASSWORD $MATRIX_MAS_CLIENT_SECRET $MATRIX_MAS_SHARED_SECRET $MATRIX_MACAROON_SECRET $MATRIX_FORM_SECRET' \
		< services/matrix/homeserver.yaml.template > "$DATA_PATH/matrix/synapse/homeserver.yaml"

	envsubst '$DATA_PATH $BASE_DOMAIN $MATRIX_DB_PASSWORD $MATRIX_MAS_ENCRYPTION $MATRIX_MAS_SHARED_SECRET $MATRIX_MAS_CLIENT_SECRET $MATRIX_OIDC_PROVIDER_ID $MATRIX_OIDC_CLIENT_ID $MATRIX_OIDC_CLIENT_SECRET' \
		< services/matrix/mas-config.yaml.template > "$DATA_PATH/matrix/mas-config.yaml"

	envsubst '$BASE_DOMAIN' \
		< services/matrix/element-config.json.template > "$DATA_PATH/matrix/element-config.json"

	if [[ -z "${MATRIX_OIDC_CLIENT_ID:-}" || -z "${MATRIX_OIDC_CLIENT_SECRET:-}" ]]; then
		warn "Matrix: MATRIX_OIDC_CLIENT_* not set in services/matrix/.env — MAS has no upstream identity provider, so NOBODY can log in to chat yet."
		warn "  Create an OIDC client in Pocket ID with redirect URI:"
		warn "    https://auth.${BASE_DOMAIN}/upstream/callback/${MATRIX_OIDC_PROVIDER_ID:-<MATRIX_OIDC_PROVIDER_ID>}"
		warn "  then fill services/matrix/.env and re-run ./setup.sh."
	fi
fi

# ─── Jellyfin SSO plugin (pre-seed) ──────────────────────────────────────────
# Drop the SSO plugin into the Jellyfin config volume so it's loaded on first
# boot. No admin-UI install required. Skip if already present or if Jellyfin
# is commented out of the top-level compose.
jellyfin_plugin_dir="$DATA_PATH/jellyfin/config/plugins/SSO-Auth_${JELLYFIN_SSO_VERSION}"

if grep -qE '^\s*-\s*services/jellyfin/' docker-compose.yml && [[ ! -d "$jellyfin_plugin_dir" ]]; then
	log "Installing jellyfin-plugin-sso v${JELLYFIN_SSO_VERSION}"
	command -v curl >/dev/null || die "curl not found (needed for Jellyfin plugin install)."
	command -v unzip >/dev/null || die "unzip not found (needed for Jellyfin plugin install)."
	tmp_zip="$(mktemp -t jellyfin-sso.XXXXXX).zip"
	curl -fsSL \
		"https://github.com/9p4/jellyfin-plugin-sso/releases/download/v${JELLYFIN_SSO_VERSION}/sso-authentication_${JELLYFIN_SSO_VERSION}.zip" \
		-o "$tmp_zip"
	mkdir -p "$jellyfin_plugin_dir"
	unzip -q -o "$tmp_zip" -d "$jellyfin_plugin_dir"
	rm -f "$tmp_zip"
	log "Plugin staged at $jellyfin_plugin_dir"
fi

# ─── Jellyfin SSO plugin config (render) ─────────────────────────────────────
# Render the SSO provider config from template so Pocket ID SSO + permissions
# (admins→admin, members→user, Live TV on) are declarative instead of hand-
# clicked in the plugin UI. Needs the OIDC client id/secret from Pocket ID, so
# this no-ops on first boot and renders on a later re-run once
# services/jellyfin/.env is filled. Skip-if-exists so it never clobbers a config
# carrying runtime user links or intentional UI edits.
jellyfin_sso_template="services/jellyfin/SSO-Auth.xml.template"
jellyfin_sso_host="$DATA_PATH/jellyfin/config/plugins/configurations/SSO-Auth.xml"
jellyfin_sso_ctr="/config/plugins/configurations/SSO-Auth.xml"

if grep -qE '^\s*-\s*services/jellyfin/' docker-compose.yml && [[ -f "$jellyfin_sso_template" && -f services/jellyfin/.env ]]; then
	# shellcheck disable=SC1091
	set -a; source services/jellyfin/.env; set +a
	if [[ -z "${JELLYFIN_OIDC_CLIENT_ID:-}" || -z "${JELLYFIN_OIDC_CLIENT_SECRET:-}" ]]; then
		warn "Jellyfin SSO config not rendered: set JELLYFIN_OIDC_CLIENT_ID/SECRET in services/jellyfin/.env"
		warn "(register Jellyfin in Pocket ID — see docs/ONBOARDING.md §1 — then re-run ./setup.sh)"
	elif [[ -f "$jellyfin_sso_host" ]]; then
		log "Jellyfin SSO config already present — leaving as-is."
		log "  To re-render from template: docker exec jellyfin rm $jellyfin_sso_ctr, then re-run ./setup.sh"
	else
		log "Rendering Jellyfin SSO config from template"
		jellyfin_sso_rendered="$(mktemp)"
		envsubst '$BASE_DOMAIN $JELLYFIN_OIDC_CLIENT_ID $JELLYFIN_OIDC_CLIENT_SECRET' \
			< "$jellyfin_sso_template" > "$jellyfin_sso_rendered"
		if docker ps -a --format '{{.Names}}' | grep -qx jellyfin; then
			# Once Jellyfin has run, this dir is root-owned — write through the
			# container (setup.sh runs as the non-root admin) so we don't hit EACCES.
			docker exec jellyfin mkdir -p /config/plugins/configurations
			docker cp "$jellyfin_sso_rendered" "jellyfin:$jellyfin_sso_ctr"
			if docker ps --format '{{.Names}}' | grep -qx jellyfin; then
				log "Restarting Jellyfin to load the rendered SSO config"
				docker restart jellyfin >/dev/null
			fi
		else
			# Pre-first-boot: no container yet, host path is admin-owned.
			mkdir -p "$(dirname "$jellyfin_sso_host")"
			cp "$jellyfin_sso_rendered" "$jellyfin_sso_host"
		fi
		rm -f "$jellyfin_sso_rendered"
	fi
fi

# ─── Jellyfin GPU transcoding config (render) ────────────────────────────────
# Apply the VAAPI hardware-transcode config ONLY on a host that has the iGPU
# passed through — signalled by the presence of docker-compose.override.yml (the
# gitignored file that adds /dev/dri to Jellyfin; see docs/GPU_TRANSCODING.md).
# Keeps the setting reproducible across VM rebuilds without re-clicking the
# Playback UI. Skip-if-exists; same root-owned-volume docker cp pattern as the SSO
# render. NOTE: VAAPI (not QSV) — QSV fails on the Kaby Lake iGPU here.
jellyfin_enc_template="services/jellyfin/encoding.xml.template"
jellyfin_enc_host="$DATA_PATH/jellyfin/config/config/encoding.xml"
jellyfin_enc_ctr="/config/config/encoding.xml"

if grep -qE '^\s*-\s*services/jellyfin/' docker-compose.yml && [[ -f "$jellyfin_enc_template" && -f docker-compose.override.yml ]]; then
	if [[ -f "$jellyfin_enc_host" ]]; then
		log "Jellyfin encoding.xml already present — leaving as-is."
		log "  To re-apply the GPU template: docker exec jellyfin rm $jellyfin_enc_ctr, then re-run ./setup.sh"
	elif docker ps -a --format '{{.Names}}' | grep -qx jellyfin; then
		log "Applying Jellyfin GPU (VAAPI) transcoding config from template"
		docker exec jellyfin mkdir -p /config/config
		docker cp "$jellyfin_enc_template" "jellyfin:$jellyfin_enc_ctr"
		if docker ps --format '{{.Names}}' | grep -qx jellyfin; then
			log "Restarting Jellyfin to load the transcoding config"
			docker restart jellyfin >/dev/null
		fi
	else
		mkdir -p "$(dirname "$jellyfin_enc_host")"
		cp "$jellyfin_enc_template" "$jellyfin_enc_host"
	fi
fi

# ─── Bring it up ─────────────────────────────────────────────────────────────
# `docker compose up` builds a service with a build: directive THE FIRST TIME
# and then reuses the cached image, so a changed context can be merged, pulled
# onto the box, and still not be RUNNING: measured 2026-10-15, drift-check.sh
# was exactly that — `docker exec drift grep <new code>` found nothing while
# the repo had it. Repo and box agreed on the FILE and disagreed on the IMAGE,
# and drift's own check cannot catch it, because it compares the repo to
# origin/main and to Kuma, never to the running image. Hence --build.
#
# BUILDX_NO_DEFAULT_ATTESTATIONS is what makes --build safe to run every time.
# Docker attaches a provenance attestation to every build by default, recording
# when and how the build ran. Under the containerd image store that rides along
# in the image index, so a rebuild in which EVERY layer is CACHED still yields a
# new image id — and compose recreates any container whose image id moved. So
# Caddy was replaced on EVERY deploy, taking a new bridge IP each time, which a
# long-running Uptime Kuma keeps probing at the old address: a false DOWN with
# no change behind it (see MONITORING.md).
#
# Measured 2026-10-15. Two consecutive cached builds produced a byte-identical
# config blob and identical layer digests, differing only in the attestation;
# three builds with this variable set produced ONE id, two without it produced
# two. The timestamp is a red herring — `created` was already identical across
# builds without it, and pinning SOURCE_DATE_EPOCH did not help.
#
# Compose's own `build.provenance: false` is NOT a substitute: compose v5.1.3
# accepts the field and ignores it (measured — ids still moved). Nor does
# putting the variable in .env, which compose does not pass to the builder. It
# has to be exported here.
#
# Nothing consumes this provenance: these images are built on the box and never
# published to a registry, so there is no verifier to deprive — it costs an
# audit trail of how the local image was built, which the repo plus drift's
# repo/box agreement check already covers. If coralstack ever PUBLISHES these
# images for other hosts, that build wants attestations ON; it is only this
# local deploy loop that does not.
export BUILDX_NO_DEFAULT_ATTESTATIONS=1

log "Starting the stack (first run builds the custom Caddy image, ~2 min)"

# Caddy's container id is captured either side. With the variable above an
# unchanged deploy should not move it at all, but a REAL Caddy change still
# recreates the container and still hands it a new bridge IP — so the repair
# below stays, now firing only when something actually changed.
caddy_id_before="$(docker inspect -f '{{.Id}}' caddy 2>/dev/null || true)"
kuma_id_before="$(docker inspect -f '{{.Id}}' uptime-kuma 2>/dev/null || true)"

# A new box with the gateway: hold Open WebUI back until its gateway key exists.
# It copies its settings from the environment into its database on its FIRST
# start and reads them from there ever after, so a key made later would not
# reach it. It is started right after New API's step below. A box whose Open
# WebUI has already started is left alone.
webui_waits=""
if [[ ! -e "$DATA_PATH/open-webui/webui.db" ]] \
		&& grep -qE '^[[:space:]]*-[[:space:]]*services/open-webui/' docker-compose.yml \
		&& grep -qE '^[[:space:]]*-[[:space:]]*services/new-api/' docker-compose.yml; then
	webui_waits=1
fi
docker compose up -d --build ${webui_waits:+--scale open-webui=0}

caddy_id_after="$(docker inspect -f '{{.Id}}' caddy 2>/dev/null || true)"
kuma_id_after="$(docker inspect -f '{{.Id}}' uptime-kuma 2>/dev/null || true)"
caddy_new=""; kuma_new=""
[[ -n "$caddy_id_before" && -n "$caddy_id_after" && "$caddy_id_before" != "$caddy_id_after" ]] && caddy_new=1
[[ -n "$kuma_id_before" && -n "$kuma_id_after" && "$kuma_id_before" != "$kuma_id_after" ]] && kuma_new=1
# Kuma's image runs a DNS cache (nscd) that keeps an address for an hour. After a deploy moves containers
# it can check an old address: a false DOWN, or another container's answer read as UP. Both happened on
# 2026-12-01 (docs/MONITORING.md). Clearing it needs no restart. A new Kuma has nothing cached.
if [[ -n "$kuma_id_after" && -z "$kuma_new" ]]; then
	docker exec uptime-kuma nscd -i hosts >/dev/null 2>&1 \
		|| warn "Kuma: could not clear its DNS cache, so its monitors may be wrong for up to an hour"
fi
if [[ -n "$caddy_new$kuma_new" ]]; then
	if docker compose ps --services 2>/dev/null | grep -qx uptime-kuma; then
		# A new Caddy means an old IP in Kuma. A new Kuma has no old IPs, so it isn't restarted again.
		if [[ -n "$caddy_new" ]]; then
			log "Caddy was recreated — restarting Uptime Kuma so it stops probing the old IP"
			docker compose restart uptime-kuma >/dev/null 2>&1 || true
		else
			log "Uptime Kuma was recreated — AutoKuma has to reconnect"
		fi
		# Wait for HEALTHY, never a fixed sleep: restarting AutoKuma before Kuma
		# is ready is what left it disconnected for 2h on 2026-08-30, and an
		# 8-second gap produced a screenful of EngineIO errors on 2026-10-15.
		for _ in $(seq 1 20); do
			case "$(docker compose ps uptime-kuma --format '{{.Status}}' 2>/dev/null)" in
				*healthy*) break ;;
			esac
			sleep 3
		done
		# Mandatory second half: restarting or recreating Kuma disconnects AutoKuma.
		docker compose ps --services 2>/dev/null | grep -qx autokuma \
			&& docker compose restart autokuma >/dev/null 2>&1 || true
		log "  AutoKuma restarted"
	fi
fi

# ─── SCIM: Pocket ID tells a service who has left ────────────────────────────
# For each declared client with a SCIM_ENDPOINT (services/pocket-id/clients/).
# After the stack is up, because it ends with a sync. Sent on every run: the
# same settings again change nothing.
connect_scim() (                  # subshell: the declaration's vars stay local
	# shellcheck disable=SC1090
	. "$1"
	[[ -n "${SCIM_ENDPOINT:-}" ]] || return 0
	docker compose ps --services 2>/dev/null | grep -qx "$REQUIRES_SERVICE" || return 0
	token="$(grep -E "^${SCIM_TOKEN_KEY}=" "$TARGET_ENV" | cut -d= -f2- || true)"
	if [[ -z "$token" ]]; then
		warn "SCIM: no $SCIM_TOKEN_KEY in $TARGET_ENV, so Pocket ID can't tell $CLIENT_NAME who has left"
		return 0
	fi
	# Pocket ID may have been recreated a moment ago.
	for _ in $(seq 1 30); do
		curl -sf -m 2 -o /dev/null "$POCKET_ID_API/healthz" && break
		sleep 2
	done
	provider="$(jq -n --arg e "$SCIM_ENDPOINT" --arg t "$token" --arg c "$CLIENT_ID" '{endpoint:$e, token:$t, oidcClientId:$c}')"
	id="$(pid_api GET "/api/oidc/clients/$CLIENT_ID/scim-service-provider" | jq -r '.id // empty' || true)"
	if [[ -n "$id" ]]; then
		id="$(pid_api PUT "/api/scim/service-provider/$id" "$provider" | jq -r '.id // empty' || true)"
	else
		id="$(pid_api POST /api/scim/service-provider "$provider" | jq -r '.id // empty' || true)"
		[[ -z "$id" ]] || log "SCIM: Pocket ID now tells $CLIENT_NAME who has left"
	fi
	if [[ -z "$id" ]]; then
		warn "SCIM: Pocket ID did not take the settings for $CLIENT_NAME. People who leave keep their access to it until this works."
		return 0
	fi
	for _ in $(seq 1 5); do
		code="$(curl -sS -m 30 -o /dev/null -w '%{http_code}' -X POST -H "X-API-KEY: $POCKET_ID_API_KEY" \
			"$POCKET_ID_API/api/scim/service-provider/$id/sync" 2>/dev/null || true)"
		[[ "$code" != 2* ]] || return 0
		sleep 3
	done
	warn "SCIM: the sync with $CLIENT_NAME failed (HTTP $code). Pocket ID tries again every hour; see: docker logs pocket-id"
)

if [[ -n "${POCKET_ID_API_KEY:-}" ]]; then
	for decl in services/pocket-id/clients/*.client; do
		connect_scim "$decl"
	done
fi

# ─── New API (the AI gateway): first-run claim, settings, model routes ───────
# New API keeps all of this in its own database, so it is applied here through
# its admin API on 127.0.0.1:3010, on every run. Each setting is compared and
# set only when it differs; the client secret, which New API won't read back,
# is re-sent quietly. See docs/AI_GATEWAY.md.
#
# It runs BEFORE the Caddy reload below, because New API's first-run setup
# creates the root account without asking who you are: on a box already
# running Caddy, ai-gateway is not routed yet while that is claimed, and on a
# new box its site has no certificate for its first minutes anyway.
NEW_API="http://127.0.0.1:3010"

reconcile_new_api() (              # subshell: the .env's vars stay local
	# shellcheck disable=SC1091
	set -a; source services/new-api/.env; set +a
	for _ in $(seq 1 30); do
		curl -sf -m 2 "$NEW_API/api/status" >/dev/null && break
		sleep 2
	done
	if ! curl -sf -m 2 "$NEW_API/api/status" >/dev/null; then
		warn "New API is not answering on $NEW_API: its settings and model routes were not applied."
		return 0
	fi
	login="$(jq -n --arg p "$NEW_API_ROOT_PASSWORD" '{username:"root", password:$p}')"
	if [[ "$(curl -sS -m 5 "$NEW_API/api/setup" | jq -r '.data.status')" != "true" ]]; then
		if curl -sS -m 10 -H 'Content-Type: application/json' -d "$(jq --arg p "$NEW_API_ROOT_PASSWORD" \
				'. + {confirmPassword:$p, SelfUseModeEnabled:true, DemoSiteEnabled:false}' <<<"$login")" \
				"$NEW_API/api/setup" | jq -e '.success' >/dev/null; then
			log "New API: claimed its first-run setup (the root password is NEW_API_ROOT_PASSWORD in services/new-api/.env)"
		else
			warn "New API: its first-run setup failed. Claim it by hand at https://ai-gateway.${BASE_DOMAIN} before anyone else can."
			return 0
		fi
	fi
	token="$(curl -sS -m 10 -H 'Content-Type: application/json' -d "$login" "$NEW_API/api/user/login" \
		| jq -r '.data.access_token // empty')"
	if [[ -z "$token" ]]; then
		warn "New API: root could not sign in with NEW_API_ROOT_PASSWORD: its settings were not applied."
		return 0
	fi
	na() {  # method path [json]
		curl -sS -m 20 -X "$1" "$NEW_API$2" -H "Authorization: Bearer $token" -H 'New-Api-User: 1' \
			-H 'Content-Type: application/json' ${3:+-d "$3"}
	}
	have="$(na GET /api/option/ | jq -c '[.data[]? | {(.key): .value}] | add // {}')"
	option() {  # key value [quiet]: set it when it differs (always, quietly, for a secret)
		if [[ -z "${3:-}" && "$(jq -r --arg k "$1" '.[$k] // empty' <<<"$have")" == "$2" ]]; then
			return 0
		fi
		if na PUT /api/option/ "$(jq -n --arg k "$1" --arg v "$2" '{key:$k, value:$v}')" | jq -e '.success' >/dev/null; then
			[[ -n "${3:-}" ]] || log "New API: set $1"
		else
			warn "New API: could not set $1"
		fi
	}
	# Members only through Pocket ID, and never charged: see "Settings learned in the spike".
	option ServerAddress "https://ai-gateway.${BASE_DOMAIN}"
	option RegisterEnabled true
	option PasswordRegisterEnabled false
	option quota_setting.enable_free_model_pre_consume false
	if [[ -n "${NEW_API_OIDC_CLIENT_ID:-}" && -n "${NEW_API_OIDC_CLIENT_SECRET:-}" ]]; then
		option oidc.display_name "Coral (Pocket ID)"
		option oidc.client_id "$NEW_API_OIDC_CLIENT_ID"
		option oidc.client_secret "$NEW_API_OIDC_CLIENT_SECRET" quiet
		option oidc.well_known "https://id.${BASE_DOMAIN}/.well-known/openid-configuration"
		option oidc.authorization_endpoint "https://id.${BASE_DOMAIN}/authorize"
		option oidc.token_endpoint "https://id.${BASE_DOMAIN}/api/oidc/token"
		option oidc.user_info_endpoint "https://id.${BASE_DOMAIN}/api/oidc/userinfo"
		option oidc.enabled true
	else
		warn "New API: no Pocket ID client is wired yet, so members can't sign in. It is wired once POCKET_ID_API_KEY is set and setup.sh is re-run."
	fi

	# Routes to the model servers: add each one, or put it right when it exists.
	channels="$(na GET '/api/channel/?p=0&page_size=100' | jq -c '.data.items // .data // []')"
	routed=""
	omlx_models=""
	route() {  # name key base_url models(comma-separated)
		local body id
		body="$(jq -n --arg n "$1" --arg k "$2" --arg u "$3" --arg m "$4" \
			'{type:1, name:$n, key:$k, base_url:$u, models:$m, group:"default"}')"
		id="$(jq -r --arg n "$1" '.[] | select(.name==$n) | .id' <<<"$channels" | head -1)"
		if [[ -z "$id" ]]; then
			if na POST /api/channel/ "$(jq -n --argjson c "$body" '{mode:"single", channel:$c}')" | jq -e '.success' >/dev/null; then
				log "New API: added the $1 route ($4)"
			else
				warn "New API: could not add the $1 route"
				return 0
			fi
		elif ! na PUT /api/channel/ "$(jq --argjson id "$id" '. + {id:$id}' <<<"$body")" | jq -e '.success' >/dev/null; then
			warn "New API: could not update the $1 route"
			return 0
		fi
		routed="${routed:+$routed,}$4"
	}

	# A key for Open WebUI, able to call these models only. Made once and kept in
	# its .env; its limit is put right when the models change. True only when it
	# was made now.
	owui_key() {  # name models(comma-separated) .env-key
		local t id lim key made=1
		[[ -f services/open-webui/.env ]] || return 1
		token_row() { na GET '/api/token/?p=0&size=100' | jq -c --arg n "$1" '[(.data.items // .data // [])[] | select(.name==$n)][0] // empty'; }
		t="$(token_row "$1" || true)"
		if [[ -z "$t" ]]; then
			na POST /api/token/ "$(jq -n --arg n "$1" --arg m "$2" \
				'{name:$n, expired_time:-1, remain_quota:0, unlimited_quota:true, model_limits_enabled:true, model_limits:$m, group:"default"}')" >/dev/null
			t="$(token_row "$1" || true)"
		fi
		id="$(jq -r '.id // empty' <<<"$t" 2>/dev/null || true)"
		[[ -n "$id" ]] || { warn "New API: could not make the $1 key"; return 1; }
		lim="$(jq -r '.model_limits // ""' <<<"$t")"
		if [[ "$lim" != "$2" ]]; then
			na PUT /api/token/ "$(jq -c --arg m "$2" 'del(.key) | .model_limits=$m | .model_limits_enabled=true' <<<"$t")" | jq -e '.success' >/dev/null \
				|| warn "New API: could not update which models the $1 key can call"
		fi
		if ! grep -qE "^$3=." services/open-webui/.env; then
			key="$(na POST "/api/token/$id/key" | jq -r '.data.key // empty' || true)"
			[[ -n "$key" ]] || { warn "New API: could not read the $1 key"; return 1; }
			fill_secret services/open-webui/.env "$3" "sk-${key#sk-}"
			made=0
		fi
		return $made
	}

	# The mini, by the two names its models answer to: `coral`, the house model,
	# and `coral-trial`, whatever is on trial (docs/MINI_UPGRADES.md). FIXED
	# NAMES, NOT A MIRROR of the mini's list: a model downloaded to try must not
	# reach members because this happened to run while it was there, and
	# changing the house model is moving an alias on the mini, with nothing to
	# re-run here. Open WebUI shows a model to members only once it has an entry
	# in Admin -> Models shared with them: setup.sh makes `coral` one further
	# down, and `coral-trial` has none, so it stays admin-only.
	# (`|| true`: -e and pipefail would otherwise end the whole run here.)
	omlx_key="$(grep -E '^OMLX_API_KEY=' services/open-webui/.env 2>/dev/null | cut -d= -f2- || true)"
	if [[ -z "$omlx_key" || -z "${MAC_MINI_IP:-}" ]]; then
		warn "New API: no OMLX_API_KEY in services/open-webui/.env, or no MAC_MINI_IP: the chat route was not reconciled."
	else
		route oMLX "$omlx_key" "http://${MAC_MINI_IP}:8000" "coral,coral-trial"
		omlx_models="coral,coral-trial"
		# Only a warning, and only when the mini answers: whether it does is
		# the mini's own monitor's business, and the route is right either way.
		served="$(curl -sS -m 10 -H "Authorization: Bearer $omlx_key" "http://${MAC_MINI_IP}:8000/v1/models" 2>/dev/null \
			| jq -r '[.data[]?.id] | join(",")' 2>/dev/null || true)"
		if [[ -n "$served" && ",$served," != *",coral,"* ]]; then
			warn "New API: the mini answers but serves no model called coral ($served), so members have no chat model. Give the house model that alias in the oMLX dashboard."
		fi
	fi

	# Speech, when this box runs it: one model hears and one speaks. Their names are fixed by verbatim's
	# contract.
	speech_models="parakeet-tdt-0.6b-v2,phonon-31m-en"
	verbatim_key="$(grep -E '^VERBATIM_API_KEY=' services/verbatim/.env 2>/dev/null | cut -d= -f2- || true)"
	if grep -qE '^[[:space:]]*-[[:space:]]*services/verbatim/' docker-compose.yml && [[ -n "$verbatim_key" ]]; then
		route verbatim "$verbatim_key" "http://verbatim:8000" "$speech_models"
		# Open WebUI's speech key, able to call these models only. A new box's
		# Open WebUI starts with it; one that has already started needs it pasted
		# in by hand. docs/SPEECH.md says where.
		if owui_key open-webui "$speech_models" AI_GATEWAY_KEY; then
			if [[ -e "$DATA_PATH/open-webui/webui.db" ]]; then
				log "New API: made Open WebUI's speech key. Turn dictation and reading aloud on once, in Admin Settings -> Audio: docs/SPEECH.md, \"Turning on dictation and reading aloud\""
			else
				log "New API: made Open WebUI's speech key"
			fi
		fi
	fi

	# Open WebUI's chat key: the mini's two names only, so the speech models aren't
	# in members' model list. Only when the mini's route was made, so a box
	# without it keeps talking direct.
	if [[ -n "$omlx_models" ]]; then
		if owui_key open-webui-chat "$omlx_models" AI_GATEWAY_CHAT_KEY; then
			set_value services/open-webui/.env CHAT_API_BASE_URL "http://new-api:3000/v1"
			if [[ -e "$DATA_PATH/open-webui/webui.db" ]]; then
				log "New API: made Open WebUI's chat key. To send chat through the gateway, set it once in Admin Settings -> Connections: docs/AI_GATEWAY.md, \"Open WebUI\""
			else
				log "New API: made Open WebUI's chat key"
			fi
		fi
	fi

	# Free: a zero price for every routed model, keeping any other prices.
	if [[ -n "$routed" ]]; then
		prices="$(jq -r '.ModelPrice // "{}"' <<<"$have")"
		want="$(jq -c --arg m "$routed" '. + ($m | split(",") | map({(.): 0}) | add)' <<<"$prices")"
		if ! jq -e --argjson a "$want" '. == $a' <<<"$prices" >/dev/null 2>&1; then
			option ModelPrice "$want"
		fi
	fi
)

if grep -qE '^[[:space:]]*-[[:space:]]*services/new-api/' docker-compose.yml && [[ -f services/new-api/.env ]]; then
	reconcile_new_api
fi
if [[ -n "$webui_waits" ]]; then
	grep -qE '^[[:space:]]*-[[:space:]]*services/verbatim/' docker-compose.yml && ! grep -qE '^AI_GATEWAY_KEY=.' services/open-webui/.env \
		&& warn "Open WebUI: no gateway key, so it starts with its built-in dictation and the browser's voices. Turn the gateway's on by hand later: docs/SPEECH.md"
	grep -qE '^AI_GATEWAY_CHAT_KEY=.' services/open-webui/.env \
		|| warn "Open WebUI: no gateway chat key (is the mini up?), so it starts talking to the mini directly. Change it by hand later: docs/AI_GATEWAY.md"
	docker compose up -d open-webui
fi

# Members see `coral` in Open WebUI. A model with no entry in Admin -> Models is
# the admins' alone, which keeps `coral-trial` from members; `coral` gets an
# entry shared with everyone. It is made once per box and never changed after:
# services/open-webui/share-model.py says how and why.
if grep -qE '^[[:space:]]*-[[:space:]]*services/open-webui/' docker-compose.yml; then
	if share_out="$(docker compose exec -T open-webui python - coral < services/open-webui/share-model.py 2>&1)"; then
		[[ -z "$share_out" ]] || log "Open WebUI: $share_out"
	else
		warn "Open WebUI: $(tail -1 <<<"$share_out")"
	fi
fi

# ─── Homepage: API keys for its Jellyfin and qBittorrent tiles ───────────────
# Each app owns its key; this copies it into services/homepage/.env, so a key
# changed in the app reaches Homepage on the next run. It runs after the stack
# is up because both keys live in files the apps create on their first start.
homepage_stale=""
set_homepage_key() {  # KEY value
	grep -qxF "$1=$2" services/homepage/.env && return 0
	set_value services/homepage/.env "$1" "$2"
	log "Homepage: $1 set in services/homepage/.env"
	homepage_stale=1
}

if grep -qE '^[[:space:]]*-[[:space:]]*services/homepage/' docker-compose.yml; then
	# qBittorrent: services/arr/qbittorrent-init/ensure-api-key.sh makes the key
	# when the container starts, so a new box may need a moment.
	if grep -qE '^[[:space:]]*-[[:space:]]*services/arr/' docker-compose.yml; then
		qbit_key=""
		for _ in $(seq 1 10); do
			qbit_key="$(awk '/^\[/ { w = ($0 == "[WebUI]") } w && sub(/^APIKey=/, "") { print; exit }' \
				"$DATA_PATH/qbittorrent/qBittorrent/qBittorrent.conf" 2>/dev/null || true)"
			[[ -z "$qbit_key" ]] || break
			sleep 3
		done
		if [[ "$qbit_key" =~ ^qbt_[A-Za-z0-9]+$ ]]; then
			set_homepage_key HOMEPAGE_VAR_QBIT_KEY "$qbit_key"
		else
			warn "Homepage: qBittorrent has no API key, so its tile will show an error."
			warn "  docker compose restart qbittorrent makes one; then re-run ./setup.sh"
		fi
	fi

	# Jellyfin: its API only adds a key for a signed-in admin, which this script
	# is not, so the key goes straight into its database: one row, named
	# Homepage, added once. Jellyfin looks keys up on every request, so it needs
	# no restart. sqlite3 comes from the backup image, as root because Jellyfin's
	# files are root's. It retries because a new Jellyfin takes a moment to
	# create the table. If a future version moves the table, this only warns.
	if grep -qE '^[[:space:]]*-[[:space:]]*services/jellyfin/' docker-compose.yml; then
		jellyfin_key=""
		for _ in $(seq 1 20); do
			if [[ -f "$DATA_PATH/jellyfin/config/data/jellyfin.db" ]]; then
				jellyfin_key="$(docker run --rm -i --pull never --network none --user 0 --entrypoint sqlite3 \
					-v "$DATA_PATH/jellyfin/config/data:/db" coralstack/backup:restic -bail /db/jellyfin.db 2>/dev/null <<-'SQL' || true
					.timeout 10000
					INSERT INTO ApiKeys (Name, AccessToken, DateCreated, DateLastActivity)
					  SELECT 'Homepage', lower(hex(randomblob(16))), strftime('%Y-%m-%d %H:%M:%f', 'now'), '0001-01-01 00:00:00'
					  WHERE NOT EXISTS (SELECT 1 FROM ApiKeys WHERE Name = 'Homepage');
					SELECT AccessToken FROM ApiKeys WHERE Name = 'Homepage' ORDER BY Id LIMIT 1;
				SQL
				)"
			fi
			[[ -z "$jellyfin_key" ]] || break
			sleep 3
		done
		if [[ "$jellyfin_key" =~ ^[0-9a-f]{32}$ ]]; then
			set_homepage_key HOMEPAGE_VAR_JELLYFIN_KEY "$jellyfin_key"
		else
			warn "Homepage: could not get a Jellyfin API key, so its tile will show an error."
			warn "  By hand: Jellyfin Dashboard -> API Keys, into services/homepage/.env as HOMEPAGE_VAR_JELLYFIN_KEY"
		fi
	fi

	[[ -z "$homepage_stale" ]] || docker compose up -d homepage
fi

# Apply a changed Caddyfile. `up -d` only recreates Caddy when its image or
# settings change. An edited Caddyfile is already visible inside the container
# (docker-compose.yml mounts the directory), but Caddy reads it only when told
# to. `caddy reload` keeps connections open and does nothing when the config
# is unchanged. A recreated Caddy has just read the file, so it is skipped.
# On an invalid file Caddy keeps serving the previous config, and the reload
# fails: say so loudly, because otherwise the edit silently never happens.
if [[ -n "$caddy_id_after" && "$caddy_id_before" == "$caddy_id_after" ]]; then
	if reload_out="$(docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1)"; then
		log "Caddyfile applied (graceful reload; a no-op when unchanged)"
	else
		warn "Caddy did NOT take caddy/Caddyfile. It is still serving the previous config:"
		printf '%s\n' "$reload_out" | tail -5 >&2
	fi
fi

log "Stack is up. Check status with: docker compose ps"
echo
cat <<EOF
Next steps:

  1. Watch Caddy obtain certs: docker compose logs -f caddy
     (First boot takes 30-60s for DNS-01 challenges + LE issuance.)

  2. Open https://id.${BASE_DOMAIN}/signup/setup to bootstrap the first Pocket ID admin user.
     (The /signup/setup path is required only for the very first admin — visiting just / shows
     a login page that can't help you when no account exists yet.)

  3. Wire OIDC into Jellyfin and Open WebUI, then onboard the first Ente user — see docs/ONBOARDING.md.
     (Ente Photos has no native OIDC; members onboard via email-OTT and store
     their Ente password in their Pocket-ID-SSO'd Vaultwarden vault.)

  4. Matrix chat — see docs/MATRIX.md:
     a. In Pocket ID, create an OIDC client for Matrix with redirect URI:
          https://auth.${BASE_DOMAIN}/upstream/callback/\${MATRIX_OIDC_PROVIDER_ID}
        (the ULID is in services/matrix/.env — it must match exactly)
     b. Put its id/secret in services/matrix/.env, then re-run ./setup.sh and:
          docker compose up -d matrix-auth synapse element
        Until that's done MAS has no identity provider and nobody can sign in —
        which is the intended failure mode for a public vhost, not a bug.
     c. Federation ships OFF (empty allowlist in homeserver.yaml.template).
        Add sibling co-ops one line at a time; see docs/MATRIX.md.

  5. Monitoring — see docs/MONITORING.md:
     a. Claim the Uptime Kuma admin account at https://status.${BASE_DOMAIN} IMMEDIATELY.
        Until you do, its setup wizard is open to whoever finds it (docs/SECURITY_PASS.md, SEC-2).
     b. Put that password in services/autokuma/.env as AUTOKUMA__KUMA__PASSWORD,
        then: docker compose up -d autokuma
        (Until it's set, autokuma can't log in and no monitors get created.)
     c. Create a notification channel in Kuma and press its Test button.
        This step is manual on purpose, and nothing else alerts without it.
EOF

# Two hosts run their checks outside this compose — the Proxmox hypervisor and
# the Mac mini — so their push URLs can't be written to a file from here.
# Surface them rather than making the admin go digging in
# services/autokuma/.env for a value they don't know exists.
if [[ -n "${SMART_HOST_PUSH_TOKEN:-}" ]]; then
	cat <<EOF

  6. On the PROXMOX HOST (not this VM), run services/smart/host/install.sh and set
     HEALTHCHECK_URL in /etc/coralstack/smart.env to:

       https://status.${BASE_DOMAIN}/api/push/${SMART_HOST_PUSH_TOKEN}

     The public URL, not the container name — the host isn't on the coralstack
     docker network, so it hairpins back through the eero.
EOF
fi

if [[ -n "${OLLAMA_MINI_PUSH_TOKEN:-}" ]]; then
	cat <<EOF

  6. On the MAC MINI (not this VM), run host/mac-mini/install.sh and set
     HEALTHCHECK_URL in ~/.coralstack/ollama.env to:

       https://status.${BASE_DOMAIN}/api/push/${OLLAMA_MINI_PUSH_TOKEN}

     Public URL again, and for the same reason. Until this is set the mini's
     daily reconcile still runs and still exits non-zero — but nothing is
     listening, so a lagging Ollama or a missing model reaches nobody.

  7. ALSO ON THE MAC MINI, and in the other direction: install.sh generates an
     oMLX API key and prints it once. Paste that value into
     services/open-webui/.env here as OMLX_API_KEY.

     This one FAILS LOUDLY rather than quietly — open-webui's compose file
     declares it required, so the deploy refuses to start without it. That is
     deliberate: an inference server the household cannot reach is worth a
     failed deploy, not a silent 401. See docs/MAC_MINI.md.
EOF
fi
