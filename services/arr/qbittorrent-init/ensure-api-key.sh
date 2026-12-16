#!/bin/bash
# Give qBittorrent an API key before it starts, if it has none.
#
# Runs the same way as bind-vpn-interface.sh next to it. qBittorrent owns the
# key: one that is already there, including one made in the Web UI (Options →
# WebUI → API Key), is left alone. setup.sh copies it to Homepage, whose
# qBittorrent tile signs in with it.
set -euo pipefail

conf=/config/qBittorrent/qBittorrent.conf
tag="[ensure-api-key]"

if [[ ! -f "$conf" ]]; then
	echo "$tag $conf does not exist, skipped"
	exit 0
fi

if awk '/^\[/ { in_webui = ($0 == "[WebUI]") }
	in_webui && /^APIKey=./ { found = 1 }
	END { exit !found }' "$conf"; then
	echo "$tag API key already set"
	exit 0
fi

# qBittorrent's own format: "qbt_" and 28 characters.
key="qbt_$(head -c 14 /dev/urandom | od -An -tx1 | tr -d ' \n')"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

# Add the key under [WebUI], replacing a blank one, and add the section if the
# file has none. The key goes in on stdin, so it is never on a command line.
awk '
	NR == FNR { key = $0; next }
	/^\[/ { in_webui = ($0 == "[WebUI]") }
	in_webui && /^APIKey=/ { next }
	{ print }
	$0 == "[WebUI]" && !done { print "APIKey=" key; done = 1 }
	END { if (!done) { print ""; print "[WebUI]"; print "APIKey=" key } }
' - "$conf" <<<"$key" >"$tmp"

# Write through the existing file so it keeps its abc ownership.
cat "$tmp" >"$conf"
echo "$tag made an API key"
