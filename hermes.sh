#!/usr/bin/env bash
# Tailscale + Hermes Agent + Claude Code + Ollama on one Ubuntu mini PC, all signed in with subscriptions (OAuth), plus `mini-status` to monitor it from home. Safe to run again.
#
# AUTO-UPDATE: every PC checks this file on main every 15 min (mini-update) and runs the new version by itself, as root.
# So a merge to main that changes hermes.sh reaches every PC. Every night it also updates Hermes itself (stable releases).
#
#   wget -N https://raw.githubusercontent.com/rifqyyusuf12/hermes-mini-setup/main/hermes.sh
#   sudo bash hermes.sh
#
# Env (all optional, after sudo):
#   NAME          name in Tailscale. Default hermes-<hostname>; a PC already in Tailscale keeps its name unless NAME is given.
#                 Keep it starting with hermes- : hermes-fleet.sh finds the PCs by that prefix.
#   TS_AUTHKEY    Tailscale auth key. Not given: asked hidden; Enter = login link + QR.
#   HERMES_USER   Linux user that runs Hermes, default the user who called sudo. Never root.
#   AUTO=1        used by mini-update: ask nothing, leave the Tailscale and AI logins alone, do not restart Hermes.
#   OLLAMA_MODEL  local model, default by RAM: 28 GB+ qwen3:30b, less qwen3:4b. OLLAMA_MODEL=none = no Ollama.
#                 Remembered on the PC, so auto-updates keep it.
#   SKIP_LOGIN=1  do not open the AI login now (later: hermes model).
set -euo pipefail

G="\e[32m"; Y="\e[33m"; R="\e[31m"; B="\e[1m"; N="\e[0m"
step() { echo -e "\n${B}${G}==> $*${N}"; }
warn() { echo -e "${Y}!  $*${N}"; }
die()  { echo -e "${R}x  $*${N}" >&2; exit 1; }
has_tty() { [ "${AUTO:-0}" != 1 ] && { : </dev/tty; } 2>/dev/null; }

wait_apt() {
  local n=0
  while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do
    [ $((n % 6)) = 0 ] && echo "   waiting for Ubuntu's automatic updates to finish (apt lock)..."
    n=$((n + 1)); sleep 10
  done
}

# Run a command as the Hermes user, with that user's home and systemd session.
as_user() {
  (cd "$UHOME" && sudo -u "$HUSER" -H env "PATH=$UHOME/.local/bin:/usr/local/bin:/usr/bin:/bin" \
    "XDG_RUNTIME_DIR=/run/user/$HUID" "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$HUID/bus" "$@")
}

install_status() {
  cat > /usr/local/bin/mini-status <<'EOF'
#!/usr/bin/env bash
# Health of this mini PC. `mini-status` = once, `-w` = refresh every 5 s, `--line` = one tab-separated line (hermes-fleet.sh).
owner=$(cat /etc/mini-setup/user 2>/dev/null)
if [ "$(id -u)" = 0 ] && [ -n "$owner" ] && [ "$owner" != root ]; then exec sudo -u "$owner" -H /usr/local/bin/mini-status "$@"; fi
if [ "${1:-}" = -w ]; then exec watch -t -n 5 /usr/local/bin/mini-status; fi
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
temp=$(cat /sys/class/hwmon/hwmon*/temp1_input /sys/class/thermal/thermal_zone*/temp 2>/dev/null | sort -n | tail -1)
cfg=$HOME/.hermes/config.yaml
field() { awk -v k="$1:" '/^[^ #]/ {m = ($1 == "model:")} m && $1 == k {gsub(/["\047]/, "", $2); print $2; exit}' "$cfg" 2>/dev/null; }
provider=$(field provider); model=$(field default)
gateway=$(systemctl --user is-active hermes-gateway 2>/dev/null || true)
script=$(cat /etc/mini-setup/script-status 2>/dev/null || echo "not checked yet")
nightly=$(cat /etc/mini-setup/hermes-status 2>/dev/null || echo "not run yet")
if [ "${1:-}" = --line ]; then
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "${gateway:-unknown}" "${provider:-NO LOGIN}${model:+/$model}" "${temp:+$((temp / 1000))C}" \
    "$(free -h | awk '/^Mem/ {print $7 " free"}')" "$(df -h --output=avail / | awk 'NR==2 {print $1 " free"}')" "$script"
  exit
fi
echo "PC         $(hostname)   $(date '+%F %T')   $(uptime -p)"
echo "CPU        load $(cut -d' ' -f1-3 /proc/loadavg) of $(nproc) threads   ${temp:+hottest sensor $((temp / 1000)) C}"
free -h | awk '/^Mem/ {print "RAM        " $3 " used, " $7 " available of " $2}'
df -h --output=used,avail,pcent / | awk 'NR==2 {print "Disk       " $1 " used, " $2 " free (" $3 ")"}'
echo "Tailscale  $(systemctl is-active tailscaled)   $(tailscale ip -4 2>/dev/null | head -1)"
echo "Hermes     gateway ${gateway:-unknown}"
echo "AI         ${provider:-not signed in (run: hermes model)}${model:+ / $model}"
if command -v ollama >/dev/null; then
  models=$(curl -fs -m 5 http://127.0.0.1:11434/api/tags | jq -r '[.models[]?.name] | join(", ")' 2>/dev/null)
  echo "Ollama     $(systemctl is-active ollama)   models: ${models:-none}"
fi
if [ -x "$HOME/.local/bin/claude" ]; then
  if [ -s "$HOME/.claude/.credentials.json" ]; then echo "Claude     signed in"; else echo "Claude     not signed in (run: claude auth login)"; fi
fi
echo "Script     $script"
echo "Nightly    $nightly"
EOF
  chmod 755 /usr/local/bin/mini-status
}

install_updater() {
  # Written to a new file and moved into place, because mini-update itself may be the one running this.
  cat > /usr/local/sbin/mini-update.new <<'EOF'
#!/usr/bin/env bash
# mini-update          run hermes.sh from GitHub main when it changed (timer: every 15 min)
# mini-update hermes   update Hermes itself to the latest stable release (timer: every night)
# FORCE=1 mini-update  run it even when nothing changed or when this version failed before
set -uo pipefail
REPO=https://github.com/rifqyyusuf12/hermes-mini-setup
D=/etc/mini-setup; SRC=/var/lib/mini-setup/repo
now() { date '+%F %H:%M'; }

script_update() {
  local new rev try
  [ -d "$SRC/.git" ] || { mkdir -p "$SRC" && git -C "$SRC" init -q; }
  if ! git -C "$SRC" fetch -q --depth 1 "$REPO" main; then echo "GitHub not reachable $(now)" > $D/script-status; return 1; fi
  rev=$(git -C "$SRC" rev-parse --short FETCH_HEAD)
  if ! new=$(git -C "$SRC" rev-parse -q --verify FETCH_HEAD:hermes.sh); then echo "no hermes.sh on main yet $(now)" > $D/script-status; return 0; fi
  if [ "${FORCE:-0}" != 1 ]; then
    if [ "$new" = "$(cat $D/applied 2>/dev/null)" ]; then echo "ok $rev, checked $(now)" > $D/script-status; return 0; fi
    if [ "$new" = "$(cat $D/failed 2>/dev/null)" ]; then return 1; fi   # wait for a fix on main
  fi
  try=$(mktemp); git -C "$SRC" show FETCH_HEAD:hermes.sh > "$try"
  echo "applying $rev since $(now)" > $D/script-status
  if bash -n "$try" && AUTO=1 HERMES_USER=$(cat $D/user) bash "$try" </dev/null; then
    install -m 600 "$try" $D/last-good.sh; echo "$new" > $D/applied; rm -f $D/failed
    echo "ok $rev, updated $(now)" > $D/script-status; rm -f "$try"; return 0
  fi
  rm -f "$try"; echo "$new" > $D/failed
  # Run the last version that worked, to undo what it can.
  if [ -s $D/last-good.sh ]; then AUTO=1 HERMES_USER=$(cat $D/user) bash $D/last-good.sh </dev/null || true; fi
  echo "FAILED $rev $(now), see: journalctl -u mini-update" > $D/script-status
  return 1
}

hermes_update() {
  local u id h
  u=$(cat $D/user); id=$(id -u "$u"); h=$(getent passwd "$u" | cut -d: -f6)
  if (cd "$h" && sudo -u "$u" -H env "PATH=$h/.local/bin:/usr/local/bin:/usr/bin:/bin" "XDG_RUNTIME_DIR=/run/user/$id" \
      "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$id/bus" "$h/.local/bin/hermes" update --yes </dev/null)
  then echo "ok $(now)" > $D/hermes-status
  else echo "FAILED $(now), see: journalctl -u mini-update-hermes" > $D/hermes-status; return 1; fi
}

main() {
  [ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
  exec 9> /run/mini-update.lock
  flock -w 3600 9 || { echo "another update is still running" >&2; exit 1; }
  case "${1:-script}" in
    script) script_update ;;
    hermes) hermes_update ;;
    *) echo "usage: mini-update [hermes]" >&2; exit 1 ;;
  esac
}
main "$@"; exit
EOF
  chmod 755 /usr/local/sbin/mini-update.new; mv /usr/local/sbin/mini-update.new /usr/local/sbin/mini-update
  cat > /etc/systemd/system/mini-update.service <<'EOF'
[Unit]
Description=Run hermes.sh from GitHub main when it changed
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/mini-update
TimeoutStartSec=2h
EOF
  cat > /etc/systemd/system/mini-update.timer <<'EOF'
[Unit]
Description=Check GitHub for a new hermes.sh at boot and every 15 min

[Timer]
OnBootSec=2min
OnUnitInactiveSec=15min
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
EOF
  cat > /etc/systemd/system/mini-update-hermes.service <<'EOF'
[Unit]
Description=Update Hermes Agent
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/mini-update hermes
TimeoutStartSec=2h
EOF
  cat > /etc/systemd/system/mini-update-hermes.timer <<'EOF'
[Unit]
Description=Update Hermes Agent every night (or at the next boot)

[Timer]
OnCalendar=*-*-* 04:00:00
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
}

setup_ollama() {
  local ram disk need model conf=/etc/systemd/system/ollama.service.d/10-mini.conf saved=/etc/mini-setup/ollama-model
  if [ -e /etc/nodeagent/identity.json ]; then warn "Professionals AI fleet PC: Ollama skipped, its RAM belongs to the fleet"; return 0; fi
  ram=$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)
  model=${OLLAMA_MODEL:-$(cat "$saved" 2>/dev/null || true)}
  if [ -z "$model" ]; then
    if [ "$ram" -ge 28 ]; then model=qwen3:30b; else model=qwen3:4b; fi
  fi
  echo "$model" > "$saved"
  if [ "$model" = none ]; then echo "skipped (OLLAMA_MODEL=none)"; return 0; fi

  # Listens on 127.0.0.1 only (Ollama has no login). Hermes refuses local models with less than 64k context;
  # the 8-bit cache keeps that within RAM.
  install -d "$(dirname "$conf")"
  cat > "$conf.new" <<'EOF'
[Service]
Environment=OLLAMA_HOST=127.0.0.1:11434
Environment=OLLAMA_CONTEXT_LENGTH=65536
Environment=OLLAMA_FLASH_ATTENTION=1
Environment=OLLAMA_KV_CACHE_TYPE=q8_0
Environment=OLLAMA_NUM_PARALLEL=1
Environment=OLLAMA_MAX_LOADED_MODELS=1
EOF
  if cmp -s "$conf.new" "$conf"; then rm -f "$conf.new"; need=0; else mv "$conf.new" "$conf"; need=1; fi
  if ! command -v ollama >/dev/null; then wait_apt; curl -fsSL https://ollama.com/install.sh | sh; need=1; fi
  if [ "$need" = 1 ]; then systemctl daemon-reload; systemctl enable ollama >/dev/null 2>&1; systemctl restart ollama; fi
  for _ in $(seq 1 30); do curl -fs -m 2 http://127.0.0.1:11434/api/version >/dev/null && break; sleep 1; done

  if curl -fs -m 10 http://127.0.0.1:11434/api/tags | jq -e --arg m "$model" 'any(.models[]?; .name == $m)' >/dev/null; then
    echo "model ${model} is already here"; return 0
  fi
  case "$model" in qwen3:30b) need=25;; *) need=6;; esac
  disk=$(df -BG --output=avail /usr | tail -1 | tr -dc 0-9)
  if [ "$disk" -lt "$need" ]; then warn "only ${disk} GB free, ${model} needs ~${need} GB: no model downloaded"; return 0; fi
  echo "RAM ${ram} GB: downloading ${model} (Ctrl+C is safe, run again to resume)"
  HOME=/root ollama pull "$model" </dev/null || warn "download failed. Later: ollama pull ${model}"
}

main() {
  [ "$(id -u)" = 0 ] || die "run with sudo"
  [ -d /run/systemd/system ] || die "needs Ubuntu with systemd"
  HUSER=${HERMES_USER:-${SUDO_USER:-}}
  if [ -z "$HUSER" ] || [ "$HUSER" = root ]; then HUSER=$(getent passwd 1000 | cut -d: -f1 || true); fi
  [ -n "$HUSER" ] && id "$HUSER" >/dev/null 2>&1 || die "no normal user found: run again with HERMES_USER=<user>"
  HUID=$(id -u "$HUSER"); UHOME=$(getent passwd "$HUSER" | cut -d: -f6)
  [ "$HUID" != 0 ] || die "Hermes must not run as root: use HERMES_USER=<user>"
  # Do not run at the same time as an auto-update (which already holds this lock itself).
  if [ "${AUTO:-0}" != 1 ]; then exec 8> /run/mini-update.lock; flock -w 1800 8 || die "an auto-update is still running, try again later"; fi
  export DEBIAN_FRONTEND=noninteractive
  local apt="apt-get -o DPkg::Lock::Timeout=600" name ts_ip installer hermes claude keyfile

  step "1/6 Basics (Hermes runs as '${HUSER}')"
  wait_apt
  $apt update -q >/dev/null
  $apt install -y -q curl git jq tar ca-certificates procps psmisc libatomic1 build-essential zstd >/dev/null
  # A PC that goes to sleep cannot be monitored.
  systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1
  install -d -m 755 /etc/mini-setup
  echo "$HUSER" > /etc/mini-setup/user
  install_status
  install_updater

  step "2/6 Tailscale"
  name=${NAME:-hermes-$(hostname -s)}
  name=$(tr '[:upper:]' '[:lower:]' <<<"$name" | sed 's/[^a-z0-9-]/-/g; s/--*/-/g; s/^-//' | cut -c1-63 | sed 's/-$//')
  wait_apt
  command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh
  systemctl enable --now tailscaled >/dev/null 2>&1
  if [ "${AUTO:-0}" = 1 ]; then echo "left as is"
  elif tailscale status >/dev/null 2>&1; then
    echo "already signed in"
    [ -z "${NAME:-}" ] || tailscale set --hostname="$name"
    tailscale set --ssh || warn "Tailscale SSH not changed (are you connected through Tailscale right now?)"
  else
    if [ -z "${TS_AUTHKEY:-}" ] && has_tty; then
      read -rsp "Tailscale auth key (tskey-auth-..., Enter = login with QR instead): " TS_AUTHKEY </dev/tty || true
      echo
    fi
    if [ -n "${TS_AUTHKEY:-}" ]; then 
      # Through a root-only file, so the key never shows in the process list.
      keyfile=$(mktemp); printf '%s' "$TS_AUTHKEY" > "$keyfile"; unset TS_AUTHKEY
      tailscale up --auth-key="file:$keyfile" --hostname="$name" --ssh || { rm -f "$keyfile"; die "Tailscale refused the key (expired, or typed wrong?): run again"; }
      rm -f "$keyfile"
    else tailscale up --hostname="$name" --ssh --qr; fi
  fi
  ts_ip=$(tailscale ip -4 2>/dev/null | head -1 || true)

  step "3/6 Hermes Agent"
  hermes=$UHOME/.local/bin/hermes
  loginctl enable-linger "$HUSER"            # its services start at boot, without anyone logging in
  systemctl start "user@${HUID}.service"
  if [ -x "$hermes" ]; then echo "already installed (update: hermes update)"
  else
    installer=$(mktemp); curl -fsSL https://hermesagent.com/install.sh -o "$installer"; chmod 644 "$installer"
    as_user bash "$installer" --non-interactive </dev/null
    rm -f "$installer"
    [ -x "$hermes" ] || die "Hermes did not install: see ${UHOME}/.hermes/logs/install.log"
  fi

  step "4/6 Choose the AI for Hermes"
  if [ "${AUTO:-0}" = 1 ]; then echo "left as is"
  elif [ "${SKIP_LOGIN:-0}" = 1 ] || ! has_tty; then warn "skipped. Later, as ${HUSER}: hermes model"
  else
    cat <<'EOF'
In the menu pick "ChatGPT or Codex Subscription", then a model.
It shows a link + code: open the link on your phone or laptop, sign in to ChatGPT, type the code. No API key.
You can run it again any time: hermes model
EOF
    as_user "$hermes" model </dev/tty || warn "not finished. Later, as ${HUSER}: hermes model"
  fi
  # The official Claude Code, unmodified, with the owner's own Claude subscription. Hermes hands it tasks (its claude-code skill).
  # Hermes itself does not get the Claude login.
  step "5/6 Claude Code (Claude subscription)"
  claude=$UHOME/.local/bin/claude
  if [ -x "$claude" ]; then echo "already installed (updates itself)"
  else
    installer=$(mktemp)
    if curl -fsSL https://claude.ai/install.sh -o "$installer"; then chmod 644 "$installer"; as_user bash "$installer" </dev/null || true; fi
    rm -f "$installer"
    [ -x "$claude" ] || warn "Claude Code did not install. As ${HUSER}: curl -fsSL https://claude.ai/install.sh | bash"
  fi
  if [ ! -x "$claude" ] || [ -s "$UHOME/.claude/.credentials.json" ]; then :
  elif [ "${SKIP_LOGIN:-0}" = 1 ] || ! has_tty; then echo "not signed in. As ${HUSER}: claude auth login"
  else
    echo "Open the link on your phone or laptop, sign in to Claude, paste the code back here. (Ctrl+C = later)"
    as_user "$claude" auth login </dev/tty || warn "not finished. Later, as ${HUSER}: claude auth login"
  fi

  # After the login, so the background service starts with the chosen model.
  as_user "$hermes" gateway install --if-missing --start-now --start-on-login </dev/null || warn "background service failed. As ${HUSER}: hermes gateway install"
  [ "${AUTO:-0}" = 1 ] || as_user "$hermes" gateway restart </dev/null >/dev/null 2>&1 || true
  step "6/6 Ollama"
  setup_ollama

  systemctl enable mini-update.timer mini-update-hermes.timer >/dev/null 2>&1
  systemctl start mini-update.timer mini-update-hermes.timer
  if [ "${AUTO:-0}" = 1 ]; then echo "Auto-update done"; return 0; fi

  echo; as_user mini-status
  echo -e "
${B}From home (laptop in the same Tailscale account):${N}
  All PCs      : ./hermes-fleet.sh status   (from this repo)
  Live monitor : ssh -t ${HUSER}@${ts_ip} mini-status -w
  Chat         : ssh -t ${HUSER}@${ts_ip} '~/.local/bin/hermes'
  ChatGPT login: ssh -t ${HUSER}@${ts_ip} '~/.local/bin/hermes model'
  Claude login : ssh -t ${HUSER}@${ts_ip} '~/.local/bin/claude auth login'
  Claude Code  : ssh -t ${HUSER}@${ts_ip} '~/.local/bin/claude'
  Local model  : same menu -> "Custom endpoint" -> http://localhost:11434/v1, no key, model $(cat /etc/mini-setup/ollama-model 2>/dev/null || echo none)
  Desktop app  : Hermes Desktop -> Settings -> Machines -> SSH -> ${HUSER}@${ts_ip}
"
  if [ "$(tailscale status --json | jq '(.Self.Tags // []) | length')" = 0 ]; then
    warn "Tailscale login on this PC expires (180 days by default). Admin console -> Machines -> this PC -> ... -> Disable key expiry"
  fi
}

main "$@"
