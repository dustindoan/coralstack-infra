#!/usr/bin/env bash
# Record the model behind an oMLX alias, so the repo can pin it.
#
#   bash ~/.coralstack/omlx-promote.sh coral
#
# THE LAST STEP OF A MODEL TRIAL (docs/MINI_UPGRADES.md). The trial happens in
# the oMLX dashboard: download a model, give it the alias `coral-trial`, try
# it, and when it should become the house model, move the alias `coral` onto
# it. This script then turns what the box is running into a line for
# host/mac-mini/omlx-models.txt:
#
#   1. asks the server which model answers to the alias, and where it lives;
#   2. finds the Hugging Face revision it was downloaded at;
#   3. checks EVERY file in the folder against Hugging Face's own hashes for
#      that revision — size, then SHA-256 for large files and the git blob
#      hash for the rest — and refuses if a file is missing, different, or
#      there but not in the repository. An extra .py file matters: models that
#      need trust_remote_code run the Python they ship with;
#   4. writes .coralstack-revision beside the model, which is what the daily
#      reconcile reads to say which build is on disk;
#   5. prints the line to commit, with the settings the model is running.
#
# It changes nothing on the server. Read-only apart from that one file.
set -uo pipefail

log()  { printf '[omlx-promote] %s\n' "$*"; }
warn() { printf '[omlx-promote] %s\n' "$*" >&2; }
die()  { warn "$*"; exit 1; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=mini-lib.sh
. "$HERE/mini-lib.sh"

alias_="${1:-}"
[[ -n "$alias_" ]] || die "usage: omlx-promote.sh <alias>   e.g. omlx-promote.sh coral"

STATE="${OMLX_STATE_DIR:-$HOME/.coralstack}"
[[ -f "$STATE/omlx.env" ]] || die "no $STATE/omlx.env — run install.sh first"
OMLX_API_KEY="$(sed -n 's/^OMLX_API_KEY=//p' "$STATE/omlx.env" | head -1)"
port="$(sed -n 's/^OMLX_PORT=//p' "$STATE/omlx.env" | head -1)"
OMLX_PORT="${port:-8000}"
model_dir="$(sed -n 's/^OMLX_MODEL_DIR=//p' "$STATE/omlx.env" | tr -d '"' | head -1)"
model_dir="${model_dir:-$HOME/.omlx/models}"

# ─── 1. Which model is it? ───────────────────────────────────────────────────
models="$(omlx_get /admin/api/models)" || die "the oMLX admin API did not answer on :$OMLX_PORT"
m="$(jq -c --arg a "$alias_" '[.models[] | select(.settings.model_alias == $a)][0] // empty' <<<"$models")"
[[ -n "$m" ]] || die "no model has the alias '$alias_'. Set it in the oMLX dashboard (the model's settings), then re-run."
path="$(jq -r '.model_path' <<<"$m")"
[[ "$path" == "$model_dir"/*/* ]] \
	|| die "'$alias_' is $path, which is not an <org>/<name> folder under $model_dir — only Hugging Face downloads can be pinned"
repo="${path#"$model_dir"/}"
log "'$alias_' is $repo"

# ─── 2. At which revision? ───────────────────────────────────────────────────
# A download through the dashboard leaves Hugging Face's own record, one
# .metadata file per file, the commit on its first line. A fetch by
# install.sh leaves .coralstack-revision instead.
rev=""
if [[ -d "$path/.cache/huggingface/download" ]]; then
	revs="$(find "$path/.cache/huggingface/download" -name '*.metadata' -exec head -1 {} \; | sort -u)"
	(( $(grep -c . <<<"$revs") <= 1 )) \
		|| die "$repo holds files from more than one revision ($(tr '\n' ' ' <<<"$revs")) — download it again"
	rev="$revs"
fi
[[ -z "$rev" && -r "$path/.coralstack-revision" ]] && rev="$(tr -d '[:space:]' < "$path/.coralstack-revision")"
[[ "$rev" =~ ^[0-9a-f]{40}$ ]] || die "cannot tell which revision of $repo is on disk — download it again through the dashboard"
log "downloaded at revision $rev"

# ─── 3. Do the files match? ──────────────────────────────────────────────────
tree="$(curl -fsS -m 60 "https://huggingface.co/api/models/${repo}/tree/${rev}?recursive=true")" \
	|| die "Hugging Face has no $repo at $rev (rewritten or removed?) — a pin nobody can fetch again is not worth recording"
expected="$(jq -r '.[] | select(.type == "file")
	| [.path, .size, (if .lfs then "sha256" else "gitsha1" end), (if .lfs then .lfs.oid else .oid end)] | @tsv' <<<"$tree")"
[[ -n "$expected" ]] || die "Hugging Face listed no files for $repo at $rev"

bad=0
total=$(grep -c . <<<"$expected")
log "checking $total files against Hugging Face (15 seconds for the 33 GB house model)"
while IFS=$'\t' read -r f size kind want; do
	p="$path/$f"
	if [[ ! -f "$p" ]]; then warn "MISSING   $f"; bad=$((bad + 1)); continue; fi
	if [[ "$(stat -f %z "$p")" != "$size" ]]; then warn "SIZE      $f"; bad=$((bad + 1)); continue; fi
	if [[ "$kind" == sha256 ]]; then
		got="$(openssl dgst -sha256 -r "$p" | cut -d' ' -f1)"
	else
		got="$( { printf 'blob %d\0' "$size"; cat "$p"; } | openssl dgst -sha1 -r | cut -d' ' -f1)"
	fi
	[[ "$got" == "$want" ]] || { warn "DIFFERENT $f"; bad=$((bad + 1)); }
done <<<"$expected"

while IFS= read -r f; do
	grep -qxF "$f" < <(cut -f1 <<<"$expected") || { warn "EXTRA     $f (not in the repository)"; bad=$((bad + 1)); }
done < <(cd "$path" && find . -type f ! -path './.cache/*' ! -name .coralstack-revision | sed 's#^\./##')

(( bad == 0 )) || die "$bad file(s) do not match $repo at $rev — nothing was recorded"
printf '%s\n' "$rev" > "$path/.coralstack-revision"
log "all $total files match; wrote $path/.coralstack-revision"

# ─── 4. The line to commit ───────────────────────────────────────────────────
# The settings that change what the model is or how it loads, at the values
# it is running with now. Sampling defaults are left out on purpose: they come
# from the model's own generation_config, and pinning them here would freeze
# them across a model change.
settings="$(jq -r '.settings as $s
	| ["trust_remote_code", "mtp_enabled", "vlm_mtp_enabled", "dflash_enabled",
	   "qwen4_ple_ssd_offload", "deepseek_v41_engram_ssd_offload", "hy4_engram_ssd_offload",
	   "moe_expert_offload_enabled", "specprefill_enabled", "turboquant_kv_enabled",
	   "activation_fp16_enabled", "qwen35_ane_prefill_enabled", "is_pinned"]
	  | map(select($s[.] == true) | "\(.)=true")
	  + (if $s.dflash_enabled then ["dflash_draft_model=\($s.dflash_draft_model)"] else [] end)
	  + (if $s.moe_expert_offload_enabled then ["moe_expert_offload_resident_fraction=\($s.moe_expert_offload_resident_fraction)"] else [] end)
	  + (["ttl_seconds", "max_context_window", "max_tokens"] | map(select($s[.] != null) | "\(.)=\($s[.])"))
	| join(" ")' <<<"$m")"

cat <<DONE

Put this line in host/mac-mini/omlx-models.txt, replacing the model '$alias_'
answered to before (keep that one only if it should stay on the box):

${repo}@${rev:0:8} model_alias=${alias_}${settings:+ $settings}

Add a comment above it saying why, and its size on disk: $(du -sh "$path" | awk '{print $1}').
Any other setting you changed in the dashboard and want kept goes on the same
line as setting=value.
DONE
