#!/usr/bin/env bash
# Watch and update every Hermes mini PC (Tailscale name hermes-*) from a laptop in the same Tailscale.
#
#   ./hermes-fleet.sh status         # one line per PC: gateway, AI login, temperature, RAM, disk, script version
#   ./hermes-fleet.sh update         # apply hermes.sh from main now instead of waiting up to 15 min
#   ./hermes-fleet.sh hermes         # update Hermes itself now instead of tonight
#   ./hermes-fleet.sh run '<cmd>'    # any command as root on every PC
#
# Connects as root over Tailscale SSH, 5 PCs at a time. Offline PCs catch up by themselves when they are back on.
set -euo pipefail

TS=$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)
[ -x "$TS" ] || { echo "tailscale CLI not found" >&2; exit 1; }
command -v jq >/dev/null || { echo "need jq (brew install jq)" >&2; exit 1; }

case "${1:-status}" in
  status) CMD='mini-status --line' ;;
  update) CMD='FORCE=1 mini-update && cat /etc/mini-setup/script-status' ;;
  hermes) CMD='mini-update hermes && cat /etc/mini-setup/hermes-status' ;;
  run)    CMD=${2:-}; [ -n "$CMD" ] || { echo "usage: $0 run '<cmd>'" >&2; exit 1; } ;;
  *)      sed -n 2,9p "$0"; exit 1 ;;
esac

list=$("$TS" status --json | jq -r '(.Peer // {})[] | (.DNSName | split(".")[0]) as $n | select($n | startswith("hermes-"))
  | "\($n)\t\(if .Online then "online" else "OFFLINE" end)"' | sort)
[ -n "$list" ] || { echo "no PC named hermes-* in this Tailscale"; exit 0; }
OUT=$(mktemp -d); trap 'rm -rf "${OUT:?}"' EXIT
export CMD OUT
{ awk -F'\t' '$2 == "online" {print $1}' <<<"$list" | xargs -P 5 -n 1 sh -c '
    [ -n "$1" ] || exit 0
    if ssh -n -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new "root@$1" "$CMD" > "$OUT/$1" 2>&1
    then touch "$OUT/$1.ok"; fi' _; } || true

if [ "${1:-status}" = status ]; then
  { printf 'PC\tGATEWAY\tAI\tTEMP\tRAM\tDISK\tSCRIPT\n'
    while IFS=$'\t' read -r n on; do
      if [ "$on" = OFFLINE ]; then printf '%s\tOFFLINE\t-\t-\t-\t-\t-\n' "$n"
      elif [ -e "$OUT/$n.ok" ]; then printf '%s\t%s\n' "$n" "$(tail -1 "$OUT/$n" | awk -F'\t' -v OFS='\t' '{for (i = 1; i <= NF; i++) if ($i == "") $i = "-"} 1')"
      else printf '%s\tSSH FAILED\t-\t-\t-\t-\t%s\n' "$n" "$(tail -1 "$OUT/$n" | tr '\t' ' ')"; fi
    done <<<"$list"; } | if command -v column >/dev/null; then column -t -s $'\t'; else cat; fi
else
  while IFS=$'\t' read -r n on; do
    if [ "$on" = OFFLINE ]; then echo "OFFLINE  $n"
    elif [ -e "$OUT/$n.ok" ]; then echo "OK       $n"; tail -20 "$OUT/$n" | sed 's/^/           /'
    else echo "FAILED   $n"; tail -20 "$OUT/$n" 2>/dev/null | sed 's/^/           /'; fi
  done <<<"$list"
fi
