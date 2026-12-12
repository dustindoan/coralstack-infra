#!/bin/bash
# Pin qBittorrent's BitTorrent traffic to the VPN tunnel, on every start.
#
# Mounted at /custom-cont-init.d by services/arr/docker-compose.yml. The
# linuxserver image runs every executable file there as root, after it has
# created /config/qBittorrent/qBittorrent.conf and before qBittorrent starts,
# so whatever this writes is what qBittorrent loads. A change made later in the
# Web UI (Options → Advanced → Network interface) is undone at the next start.
#
# Why: left at "Any interface", qBittorrent also listens on the container's
# Docker address and sends its tracker and DHT traffic from there. arr-vpn's
# kill switch drops all of it, so nothing leaks, but nothing downloads either:
# trackers fail with "Operation not permitted" and DHT stays at 0 nodes. Seen
# 2026-12-04 → 2026-12-11: zero bytes moved in a week.
#
# The interface is bound by NAME with no address. qBittorrent then hands
# "tun0" itself to libtorrent, which follows the tunnel when the VPN reconnects
# with a new address and waits for it when qBittorrent starts before the tunnel
# is up. Pinning an address would break on the first reconnect.
set -euo pipefail

conf=/config/qBittorrent/qBittorrent.conf
iface=tun0
tag="[bind-vpn-interface]"

if [[ ! -f "$conf" ]]; then
	# The image's own init creates this file before custom scripts run, so this
	# only happens if that changes. Start one; qBittorrent fills in the rest.
	mkdir -p "$(dirname "$conf")"
	: >"$conf"
	chown abc:abc "$(dirname "$conf")" "$conf"
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

# Two passes over the file. The first notes which of the three keys already
# hold the right value in [BitTorrent]; the second keeps those where they are,
# drops the interface keys that hold anything else, and writes the missing
# ones under the section header. Keys left in place matter because qBittorrent
# sorts a section's keys when it saves: moving them would rewrite the file on
# every start. The section is added if the file has none, as in the image's
# default config. index() rather than a regex: the keys contain backslashes.
awk -v iface="$iface" '
	function key_of(line,   i) {
		for (i = 1; i <= n; i++) if (index(line, keys[i]) == 1) return keys[i]
		return ""
	}
	function right(line, k) { return line == (k want[k]) }
	function write_missing(   i) {
		for (i = 1; i <= n; i++) if (!have[keys[i]]) print keys[i] want[keys[i]]
	}
	BEGIN {
		n = split("Session\\Interface= Session\\InterfaceAddress= Session\\InterfaceName=", keys, " ")
		want[keys[1]] = iface
		want[keys[2]] = ""
		want[keys[3]] = iface
	}
	FNR == 1 { in_bt = 0 }
	/^\[/ { in_bt = ($0 == "[BitTorrent]") }
	NR == FNR {
		if ($0 == "[BitTorrent]") found = 1
		if (in_bt && (k = key_of($0)) != "" && right($0, k)) have[k] = 1
		next
	}
	in_bt && (k = key_of($0)) != "" && (!right($0, k) || kept[k]++) { next }
	{ print }
	$0 == "[BitTorrent]" { write_missing() }
	END {
		if (!found) {
			if (NR > 0) print ""
			print "[BitTorrent]"
			write_missing()
		}
	}
' "$conf" "$conf" >"$tmp"

if cmp -s "$tmp" "$conf"; then
	echo "$tag BitTorrent interface already pinned to $iface"
else
	# Write through the existing file so it keeps its abc ownership; a
	# replacement written by this root script would leave qBittorrent unable to
	# save its settings.
	cat "$tmp" >"$conf"
	echo "$tag pinned BitTorrent interface to $iface"
fi
