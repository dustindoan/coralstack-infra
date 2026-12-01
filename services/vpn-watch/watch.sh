#!/bin/sh
# Keeps each VPN tunnel on an address its hostname lists. Why, and what it can reach: docker-compose.yml.
#
#   watch.sh render SOURCE DIR   write DIR/custom.ovpn (for Gluetun) and DIR/host from a downloaded .ovpn
#   watch.sh watch DIR...        when a tunnel stays down, move it to the next address and reconnect it
#
# DIR's name is the tunnel's container name, e.g. /vpn/arr-vpn.
set -u

log() { echo "$(date -u '+%F %TZ') $*"; }
remote() { awk '$1 == "remote" { print $2; exit }' "$1" 2>/dev/null; }
is_ip() { echo "$1" | grep -Eq '^[0-9]+(\.[0-9]+){3}$'; }
addresses() { getent ahostsv4 "$1" | awk '{ print $1 }' | sort -u; }

# The addresses the other tunnels use, so one dead server doesn't take them all down.
others() {
	for f in "$(dirname "$1")"/*/custom.ovpn; do
		[ "$f" = "$1/custom.ovpn" ] || remote "$f"
	done | tr '\n' ' '
}

# HOST CURRENT OTHERS: the address after CURRENT, skipping ones in OTHERS if it can. Fails if DNS lists none.
next() {
	addresses "$1" | awk -v cur="$2" -v others=" $3" '
		{ a[n++] = $1; if ($1 == cur) after = n }
		END {
			if (!n) exit 1
			for (i = 0; i < n; i++) {
				c = a[(after + i) % n]
				if (c == cur) continue
				if (first == "") first = c
				if (!index(others, " " c " ")) { print c; exit }
			}
			print (first == "" ? a[0] : first)
		}'
}

# FROM TO ADDRESS: copy FROM with its first remote pointed at ADDRESS. Gluetun crashes on a half-written
# file, so this checks the copy and then renames it into place.
write() {
	(umask 077 && awk -v ip="$3" '
		$1 == "remote" { if (done) next; $2 = ip; done = 1 }
		{ print }' "$1" > "$2.new") &&
		[ "$(remote "$2.new")" = "$3" ] &&
		mv "$2.new" "$2"
}

render() {
	src=$1 dir=$2 cur=$(remote "$2/custom.ovpn") host=$(remote "$1")
	[ -n "$host" ] || { log "$src: no remote line"; return 1; }
	mkdir -p "$dir" && echo "$host" > "$dir/host" || return 1
	if is_ip "$host"; then
		log "$src names an address, not a hostname: this tunnel can't move when that address goes"
		ip=$host
	elif [ -n "$cur" ] && addresses "$host" | grep -qxF "$cur"; then
		ip=$cur
	elif ! ip=$(next "$host" "$cur" "$(others "$dir")"); then
		log "$host: DNS lists no address"
		[ -n "$cur" ] || return 1
		ip=$cur
	fi
	write "$src" "$dir/custom.ovpn" "$ip"
}

# Gluetun reads its config again when its VPN is stopped and started. No container restarts, so the apps
# sharing its network stay attached.
reconnect() {
	for status in stopped running; do
		code=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -X PUT -H 'Content-Type: application/json' \
			-d "{\"status\":\"$status\"}" "http://$1:8000/v1/openvpn/status")
		[ "$code" = 200 ] || { log "$1: Gluetun answered $code to '$status'"; return 1; }
	done
}

watch_one() {
	dir=$1 name=$(basename "$1") down=0 pause=$FIRST_PAUSE
	while sleep "$CHECK_EVERY"; do
		case $(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$name:9999/") in
			200)
				[ "$down" -lt "$DOWN_CHECKS" ] || log "$name: up on $(remote "$dir/custom.ovpn")"
				down=0 pause=$FIRST_PAUSE
				continue ;;
			000) continue ;; # its container is stopped or still starting
		esac
		down=$((down + 1))
		[ "$down" -ge "$DOWN_CHECKS" ] || continue

		host=$(cat "$dir/host") cur=$(remote "$dir/custom.ovpn")
		if is_ip "$host"; then
			log "$name: down, and its .ovpn names an address, so there is nowhere to move to"
		elif ! ip=$(next "$host" "$cur" "$(others "$dir")"); then
			log "$name: down, and DNS lists no address for $host"
		elif write "$dir/custom.ovpn" "$dir/custom.ovpn" "$ip" && reconnect "$name"; then
			log "$name: down, moved from $cur to $ip"
		else
			log "$name: down, and moving it to $ip failed"
		fi
		sleep "$pause"
		pause=$((pause * 2))
		[ "$pause" -le 600 ] || pause=600
	done
}

: "${CHECK_EVERY:=15}" "${DOWN_CHECKS:=4}" "${FIRST_PAUSE:=60}"
cmd=${1:-}
[ $# -eq 0 ] || shift
case $cmd in
	render) render "$@" ;;
	watch)
		loops=
		for d in "$@"; do watch_one "$d" & loops="$loops $!"; done
		# shellcheck disable=SC2064,SC2086
		trap "kill $loops; exit 0" TERM INT
		log "watching $*"
		wait ;;
	*) echo "usage: watch.sh render SOURCE DIR | watch DIR..." >&2; exit 2 ;;
esac
