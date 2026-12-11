#!/usr/bin/env bash
# Put DAHA online on the Azure VM, from your laptop (infra/deploy/OWNERACTIONS.md).
#
#   ./infra/deploy/deploy.sh          deploy: the first run sets everything up, later runs update
#   ./infra/deploy/deploy.sh check    is everything a deploy needs in place? (changes nothing)
#   ./infra/deploy/deploy.sh login    once per laptop: put your SSH key (~/.ssh/id_ed25519, or --key <path>)
#                                     on the VM, so logins stop asking for its password
#   ./infra/deploy/deploy.sh prepare  build and start the app on the VM privately (no HTTPS, no web
#                                     address needed yet), so the real deploy later takes a minute
#   ./infra/deploy/deploy.sh status   what's running on the VM, plus an https check
#   ./infra/deploy/deploy.sh logs     follow the live logs (Ctrl+C to stop)
#   ./infra/deploy/deploy.sh backup   back up the database and photos right now
#
# It ships the code you have committed (git HEAD) and your backend/.env, then runs
# infra/deploy/remote.sh on the VM. It never prints your keys or the DuckDNS token.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CONF="$ROOT/infra/deploy/.env"
BACKEND_ENV="$ROOT/backend/.env"
die() { printf '\n✋ %s\n' "$*" >&2; exit 1; }
say() { printf '\n==> %s\n' "$*"; }

[ -f "$CONF" ] || die "infra/deploy/.env is missing. Taking over the live site? Get that file from the previous
   owner, privately. Setting up a new VM? cp infra/deploy/.env.example infra/deploy/.env and fill
   it in. Both are in infra/deploy/OWNERACTIONS.md."
# shellcheck source=/dev/null
. "$CONF"
if [ -z "${VM:-}" ] || [ "$VM" = "azureuser@0.0.0.0" ]; then die "Set VM=azureuser@<public IP> in infra/deploy/.env"; fi
DOMAIN="${DOMAIN:-}"
DOMAIN="${DOMAIN#https://}"
DOMAIN="${DOMAIN#http://}"
DOMAIN="${DOMAIN%%/*}"
SITE=""
resolve_site() { # sets SITE: your own subdomain (DOMAIN) or a DuckDNS name
  if [ -n "$DOMAIN" ]; then
    SITE="$DOMAIN" # its DNS A record points at the VM
    DUCKDNS_SUBDOMAIN=""
    DUCKDNS_TOKEN=""
  else
    [ -n "${DUCKDNS_SUBDOMAIN:-}" ] || die "Set DOMAIN (your own subdomain) or DUCKDNS_SUBDOMAIN + DUCKDNS_TOKEN in infra/deploy/.env"
    [ -n "${DUCKDNS_TOKEN:-}" ] || die "Set DUCKDNS_TOKEN in infra/deploy/.env"
    DUCKDNS_SUBDOMAIN="${DUCKDNS_SUBDOMAIN%.duckdns.org}"
    SITE="$DUCKDNS_SUBDOMAIN.duckdns.org"
  fi
}
DEMO_MODE="${DEMO_MODE:-true}"
case "$DEMO_MODE" in true | false) ;; *) die "DEMO_MODE must be true or false" ;; esac

# The VM's fingerprint is kept in the project (.daha/ is gitignored), not in ~/.ssh/known_hosts.
mkdir -p "$ROOT/.daha"
SSH_OPTS=(-o UserKnownHostsFile="$ROOT/.daha/known_hosts" -o StrictHostKeyChecking=accept-new
  -o ServerAliveInterval=30 -o ConnectTimeout=15)
if [ -n "${SSH_KEY:-}" ]; then
  SSH_KEY="${SSH_KEY/#\~/$HOME}"
  [ -f "$SSH_KEY" ] || die "SSH_KEY file not found: $SSH_KEY"
  SSH_OPTS+=(-i "$SSH_KEY")
fi
# The remote commands below are single-quoted on purpose: they expand on the VM, not here.
# shellcheck disable=SC2029
ssh_vm() { ssh "${SSH_OPTS[@]}" "$VM" "$@"; }
ssh_vm_tty() { ssh -t "${SSH_OPTS[@]}" "$VM" "$@"; }
healthy() { curl -fsS --max-time 10 "https://$SITE/api/health" 2>/dev/null | grep -q '"ok":true'; }
ssh_advice() { # $1 = ssh's error output: what went wrong and what to do, in plain words
  case "$1" in
    *"timed out"* | *"No route to host"* | *"Connection refused"* | *"Network is unreachable"*)
      echo "The VM (${VM#*@}) isn't answering. Most likely it's stopped: start it in the Azure portal
   (or ask whoever owns the Azure account), wait a minute, and run this again. If it came back
   with a new public IP, put that in VM= in infra/deploy/.env." ;;
    *"Could not resolve"*) echo "Can't find ${VM#*@}. Check VM= in infra/deploy/.env." ;;
    *"IDENTIFICATION HAS CHANGED"*)
      echo "The VM's identity changed since the last deploy (a new VM at the same address?).
   If you expected that, run:  rm $ROOT/.daha/known_hosts   and run this again." ;;
    *"Permission denied"*)
      echo "The VM refused the login for ${VM%@*}. A person needs to run this once: it puts this laptop's
   SSH key on the VM and asks for the VM's password one last time:   ./infra/deploy/deploy.sh login
   Using a downloaded .pem key instead? Check SSH_KEY in infra/deploy/.env." ;;
    *) echo "Can't SSH into $VM: $(printf '%s' "$1" | tail -1)
   Check VM and SSH_KEY in infra/deploy/.env, and that the VM is running." ;;
  esac
}
can_connect() { # $1 = a command to run on the VM; if logging in fails, say why and stop
  local err
  if err=$(ssh_vm "$1" 2>&1); then return 0; fi
  die "$(ssh_advice "$err")"
}

check() { # everything a deploy needs, changing nothing: each missing piece and how to fix it
  local problems=0 err tool key
  bad() { echo "❌ $*"; problems=$((problems + 1)); }
  for tool in git ssh curl; do
    if command -v "$tool" >/dev/null; then echo "✅ $tool"; else bad "$tool isn't installed on this laptop"; fi
  done
  echo "✅ infra/deploy/.env: VM=$VM, site https://$SITE"
  if [ ! -f "$BACKEND_ENV" ]; then
    bad "backend/.env is missing. Get it from the previous owner, privately (infra/deploy/OWNERACTIONS.md → \"Taking over the live site\")."
  else
    echo "✅ backend/.env"
    for key in HARNESSROUTER_API_KEY HARNESSROUTER_VISION_HARNESS_ID; do
      [ -n "$(env_value "$BACKEND_ENV" "$key")" ] || bad "$key is empty in backend/.env, so photo AI won't work. Get it from the previous owner."
    done
    if [ "$(env_value "$BACKEND_ENV" COMMERCIAL_PROVIDER)" = exa ] && [ -z "$(env_value "$BACKEND_ENV" EXA_API_KEY)" ]; then
      bad "EXA_API_KEY is empty, so store search will say it isn't set up. Add your own key (https://dashboard.exa.ai) or set COMMERCIAL_PROVIDER=off in backend/.env."
    fi
  fi
  if err=$(ssh "${SSH_OPTS[@]}" -o BatchMode=yes "$VM" true 2>&1); then
    echo "✅ SSH: this laptop logs in to the VM with its key"
  else
    bad "SSH: $(ssh_advice "$err")"
  fi
  if healthy; then echo "✅ https://$SITE is up"; else bad "https://$SITE isn't answering (expected while the VM is stopped)"; fi
  echo "ℹ️  a deploy would ship: $(git -C "$ROOT" rev-parse --abbrev-ref HEAD) @ $(git -C "$ROOT" rev-parse --short HEAD)"
  if [ "$problems" -gt 0 ]; then printf '\n%s to fix before deploying (the ❌ lines above).\n' "$problems"; return 1; fi
  printf '\nAll set: ./infra/deploy/deploy.sh will work.\n'
}
env_value() { # $1 = file, $2 = name: the value, without quotes or a trailing "  # comment"
  [ -f "$1" ] || return 0
  grep -E "^$2=" "$1" | tail -1 | cut -d= -f2- \
    | sed -E 's/[[:space:]]+#.*$//; s/^#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//' | tr -d "\"'"
}
count_list() { # how many comma-separated values a setting in backend/.env has
  env_value "$BACKEND_ENV" "$1" | tr ',' '\n' | grep -c '[^[:space:]]' || true
}
env_flag() { # true/false, read the way the backend reads it (true, 1, yes, on)
  case "$(env_value "$BACKEND_ENV" "$1" | tr '[:upper:]' '[:lower:]')" in
    true | 1 | yes | on) echo true ;;
    *) echo false ;;
  esac
}

login() { # once per laptop: put this laptop's SSH key on the VM, so logins stop asking for its password
  # The key: --key <path>, else SSH_KEY from infra/deploy/.env, else ~/.ssh/id_ed25519 (the usual
  # name, which ssh offers on its own). It never creates a key.
  local given="" key
  while [ $# -gt 0 ]; do
    case "$1" in
      --key) [ $# -ge 2 ] || die "--key needs a path, e.g. --key ~/.ssh/id_ed25519"; given=$2; shift 2 ;;
      --key=*) given=${1#--key=}; shift ;;
      *) die "Unknown option for login: $1 (use: login [--key <path to your private key>])" ;;
    esac
  done
  key="${given:-${SSH_KEY:-$HOME/.ssh/id_ed25519}}"
  key="${key/#\~/$HOME}"
  key="${key%.pub}" # the private key; its public half is the same path plus .pub
  for tool in ssh ssh-copy-id; do command -v "$tool" >/dev/null || die "This needs $tool on your laptop."; done
  if [ ! -f "$key" ]; then
    [ -n "$given${SSH_KEY:-}" ] && die "No SSH key at $key."
    die "This laptop has no SSH key at ~/.ssh/id_ed25519 (the usual one). Either make it:
     ssh-keygen -t ed25519        (press Enter at each question to keep that name)
   or use a key you already have:
     ./infra/deploy/deploy.sh login --key ~/.ssh/<its name>"
  fi
  if ssh "${SSH_OPTS[@]}" -i "$key" -o BatchMode=yes "$VM" true 2>/dev/null; then
    printf '\n✅ This laptop already logs in to the VM with %s. Nothing to add.\n' "$key"
  else
    [ -f "$key.pub" ] || die "No public half at $key.pub. Make it from the private key:   ssh-keygen -y -f $key > $key.pub"
    say "Adding $key.pub (the public half) to the VM. Type the VM's password when asked (the last time)"
    ssh-copy-id -i "$key.pub" -o UserKnownHostsFile="$ROOT/.daha/known_hosts" \
      -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "$VM" \
      || die "Couldn't add the key (the message above says why). VM not answering? Run ./infra/deploy/deploy.sh check."
    ssh "${SSH_OPTS[@]}" -i "$key" -o BatchMode=yes "$VM" true 2>/dev/null \
      || die "The key is on the VM, but logging in with it still fails. To see why:   ssh -v -i $key $VM"
    printf '\n✅ Done: this laptop logs in to the VM with %s, no password.\n' "$key"
  fi
  if [ "$key" != "$HOME/.ssh/id_ed25519" ] && [ "$key" != "${SSH_KEY:-}" ]; then
    printf '   Deploys use this key only once you add this line to infra/deploy/.env:   SSH_KEY=%s\n' "$key"
  fi
}

ship() { # $1 = deploy | prepare: send the code and settings, then run remote.sh on the VM
  local mode=$1
  for tool in git ssh curl; do command -v "$tool" >/dev/null || die "This needs $tool on your laptop."; done
  [ -f "$BACKEND_ENV" ] || die "backend/.env is missing. Create it with: make env (then add your keys)."
  for key in HARNESSROUTER_API_KEY HARNESSROUTER_VISION_HARNESS_ID EXA_API_KEY; do
    grep -qE "^$key=[^[:space:]#]" "$BACKEND_ENV" \
      || echo "⚠️  $key is empty in backend/.env, so that feature will say it isn't set up."
  done
  # A key without a harness id for a feature is skipped for that feature (never an error), so
  # say which: the usual reason is a key added without running the setup script.
  local n_keys n_ids pair
  n_keys=$(count_list HARNESSROUTER_API_KEY)
  echo "   HarnessRouter keys: $n_keys"
  for pair in VISION:photos CONDITION:"condition check" PROFILE:profiles HANDOFF:coordinator; do
    n_ids=$(count_list "HARNESSROUTER_${pair%%:*}_HARNESS_ID")
    if [ "$n_ids" -gt 1 ] && [ "$n_ids" -lt "$n_keys" ]; then
      local unused="key $n_keys"
      [ $((n_ids + 1)) -lt "$n_keys" ] && unused="keys $((n_ids + 1))-$n_keys"
      echo "⚠️  ${pair#*:}: harnesses on $n_ids of $n_keys keys, so $unused isn't used for it yet."
      echo "   Fix: cd backend && uv run python scripts/setup_harnessrouter.py --all --missing --write-env"
    fi
  done
  local commit branch host public_ip=""
  commit=$(git -C "$ROOT" rev-parse --short HEAD)
  branch=$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)
  if [ -n "$(git -C "$ROOT" status --porcelain --untracked-files=no)" ]; then
    echo "⚠️  You have uncommitted changes. Only committed code ($commit) is deployed."
  fi
  host="${VM#*@}"
  if [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then public_ip="$host"; fi
  # A name instead (e.g. VM=user@<name>.duckdns.org): use the address it points to right now.
  if [ -z "$public_ip" ] && command -v dig >/dev/null; then
    public_ip=$(dig +short "$host" A 2>/dev/null | grep -E '^[0-9]+(\.[0-9]+){3}$' | tail -1 || true)
  fi
  if [ "$mode" = deploy ] && [ -n "$DOMAIN" ] && [ -n "$public_ip" ] && command -v dig >/dev/null; then
    local resolved
    resolved=$(dig +short "$DOMAIN" A 2>/dev/null | tail -1 || true)
    if [ "$resolved" != "$public_ip" ]; then
      echo "⚠️  $DOMAIN points to ${resolved:-nothing yet}, not to the VM ($public_ip)."
      echo "   Add a DNS record: type A, name ${DOMAIN%%.*}, value $public_ip (OWNERACTIONS.md step 2)."
      echo "   HTTPS starts working within a minute or two of the record being right."
    fi
  fi

  say "Connecting to $VM"
  can_connect 'mkdir -p ~/daha/config'

  say "Sending the code ($branch @ $commit)"
  git -C "$ROOT" archive --format=tar HEAD \
    | ssh_vm 'rm -rf ~/daha/src.new && mkdir -p ~/daha/src.new && tar -x -C ~/daha/src.new'

  local base_url="https://$SITE"
  [ "$mode" = prepare ] && base_url="http://localhost:3000" # until the real deploy sets the address
  say "Sending your settings and keys (backend/.env, with the server's address applied)"
  {
    grep -vE '^(JWT_SECRET|DEMO_MODE|PUBLIC_BASE_URL|CORS_ORIGINS)=' "$BACKEND_ENV"
    printf '\n# --- set by infra/deploy/deploy.sh (%s) ---\n' "$mode"
    printf 'DEMO_MODE=%s\nPUBLIC_BASE_URL=%s\nCORS_ORIGINS=%s\n' "$DEMO_MODE" "$base_url" "$base_url"
  } | ssh_vm 'umask 077 && cat > ~/daha/config/backend.env.new'
  # The website's feature switches are baked in when it's built, so they come from here: the
  # features follow their backend switches in backend/.env, the theme follows web/.env.local.
  local theme condition handoff value
  theme=$(env_value "$ROOT/web/.env.local" NEXT_PUBLIC_THEME)
  [ "$theme" = classic ] || theme=holiday
  condition=$(env_flag CONDITION_CHECK_ENABLED)
  handoff=$(env_flag HANDOFF_COORDINATOR_ENABLED)
  value=false # value exchange needs both of its backend switches
  if [ "$(env_flag ITEM_VALUE_ENABLED)" = true ]; then value=$(env_flag VALUE_EXCHANGE_ENABLED); fi
  echo "   website switches: coordinator $handoff, condition check $condition, value exchange $value, theme $theme"
  {
    printf 'MODE=%q\nSITE=%q\nDEMO_MODE=%q\nDUCKDNS_SUBDOMAIN=%q\nDUCKDNS_TOKEN=%q\nPUBLIC_IP=%q\n' \
      "$mode" "$SITE" "$DEMO_MODE" "${DUCKDNS_SUBDOMAIN:-}" "${DUCKDNS_TOKEN:-}" "$public_ip"
    printf 'NEXT_PUBLIC_THEME=%q\nNEXT_PUBLIC_CONDITION_CHECK=%q\nNEXT_PUBLIC_HANDOFF_COORDINATOR=%q\n' \
      "$theme" "$condition" "$handoff"
    printf 'NEXT_PUBLIC_VALUE_EXCHANGE=%q\n' "$value"
  } | ssh_vm 'umask 077 && cat > ~/daha/config/deploy.env'

  say "Setting up the VM and starting DAHA (the first time takes 10-20 minutes)"
  ssh_vm 'bash ~/daha/src.new/infra/deploy/remote.sh'
}

prepare() {
  DUCKDNS_SUBDOMAIN=""
  DUCKDNS_TOKEN=""
  ship prepare
  printf '\n✅ Built and running on the VM, privately (database, backend, website).\n'
  printf '   Not public yet: open ports 80 and 443, set the web address in infra/deploy/.env,\n'
  printf '   then run ./infra/deploy/deploy.sh (about a minute now that everything is built).\n'
}

deploy() {
  resolve_site
  ship deploy
  say "Waiting for https://$SITE (the first certificate can take a minute)"
  for _ in $(seq 1 36); do
    if healthy; then
      printf '\n✅ DAHA is live: https://%s\n' "$SITE"
      printf '   Share that link. On a phone it can go on the home screen like an app:\n'
      printf '   iPhone: Share → Add to Home Screen · Android: ⋮ → Install app\n'
      return 0
    fi
    sleep 5
  done
  die "DAHA is running on the VM, but https://$SITE isn't answering yet.
   Most likely ports 80 and 443 aren't open in the VM's network settings (OWNERACTIONS.md step 1),
   or DuckDNS is still updating. Look at: ./infra/deploy/deploy.sh logs"
}

case "${1:-deploy}" in
  deploy | up) deploy ;;
  check)
    resolve_site
    check
    ;;
  login) login "${@:2}" ;;
  prepare) prepare ;;
  status)
    can_connect true
    ssh_vm 'cd ~/daha/src && sudo docker compose ps'
    [ -n "$DOMAIN${DUCKDNS_SUBDOMAIN:-}" ] || { echo "(no web address set yet)"; exit 0; }
    resolve_site
    if healthy; then echo "✅ https://$SITE is up"; else echo "❌ https://$SITE isn't answering"; fi
    ;;
  logs) ssh_vm_tty 'cd ~/daha/src && sudo docker compose logs -f --tail 100' ;;
  backup) ssh_vm 'bash ~/daha/src/infra/deploy/backup.sh' ;;
  *) die "Unknown command: $1 (use: deploy, check, login, prepare, status, logs, backup)" ;;
esac
