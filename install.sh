#!/bin/bash
# Pingoo installer for Linux servers (x86-64)
# Relay: Ubuntu 22.04+ or Debian 12+. Server: Ubuntu 24.04+ or Debian 12+.
#
#   curl -fsSL https://raw.githubusercontent.com/amroodi/pingoo-install/main/install.sh | sudo bash
#
# asks what to install. Or say it directly:
#   ... | sudo bash -s -- relay  --backend https://api.example.com --secret HEX [--port 4500]
#   ... | sudo bash -s -- server --domain api.example.com --email you@example.com
#   ... | sudo bash -s -- update
#   ... | sudo bash -s -- uninstall relay|server
set -euo pipefail

RELEASE=https://github.com/amroodi/pingoo-install/releases/latest/download
PACKAGE=pingoo-linux-x86_64.tar.gz

say() { printf '\033[1m%s\033[0m\n' "$*"; }
die() { echo "Error: $*" >&2; exit 1; }
ask() { # ask VAR "question": keeps a value that is already set
  [ -n "${!1}" ] && return
  { : < /dev/tty; } 2>/dev/null || die "missing option for: $2"
  read -rp "$2: " "$1" < /dev/tty
}

need() { # command:package ...
  local miss=() p
  for p in "$@"; do command -v "${p%%:*}" >/dev/null || miss+=("${p##*:}"); done
  [ ${#miss[@]} = 0 ] && return
  say "Installing: ${miss[*]}"
  command -v apt-get >/dev/null || die "please install these packages first: ${miss[*]}"
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${miss[@]}" >/dev/null || die "could not install ${miss[*]}. The backend needs Debian 12+ or Ubuntu 24.04+."
}

# Stops before anything is changed if another program owns the port.
free_port() { # tcp|udp port "own programs, a|b"
  local o
  o=$(ss -H -lnp "--$1" "sport = :$2" | grep -vE "\"($3)\"" || true)
  [ -z "$o" ] && return
  o=$(sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<< "$o" | sort -u | paste -sd' ' -)
  die "$1 port $2 is already used by ${o:-another program}. Nothing was changed.${4:+ $4}"
}

free_net() {
  local o
  o=$( (ip -4 -o addr; ip -4 route) | grep -v pingoo0 | grep -E '(^|[ /])10\.213\.' || true)
  [ -z "$o" ] || die "this server already uses 10.213.x.x addresses, which Pingoo needs. Nothing was changed. Found: $o"
}

fetch() {
  DIR=$(mktemp -d); trap 'rm -rf "$DIR"' EXIT
  if [ -n "${PINGOO_PACKAGE:-}" ]; then
    cp "$PINGOO_PACKAGE" "$DIR/$PACKAGE" # a local build, for testing
  else
    say "Downloading Pingoo"
    curl -fsSL --retry 3 -o "$DIR/$PACKAGE" "$RELEASE/$PACKAGE"
    curl -fsSL --retry 3 -o "$DIR/SHA256SUMS" "$RELEASE/SHA256SUMS"
    (cd "$DIR" && grep " $PACKAGE\$" SHA256SUMS | sha256sum -c --quiet) || die "the download is damaged, try again"
  fi
  tar -xzf "$DIR/$PACKAGE" -C "$DIR"
}

open_port() { # port/proto
  if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then ufw allow "$1" >/dev/null; fi
}

relay() {
  local BACKEND='' SECRET='' PORT=4500
  while [ $# -gt 0 ]; do
    case $1 in
      --backend) BACKEND=${2:-}; shift 2 ;; --secret) SECRET=${2:-}; shift 2 ;; --port) PORT=${2:-}; shift 2 ;;
      *) die "unknown option $1" ;;
    esac
  done
  ask BACKEND "Backend address (https://...)"
  ask SECRET "Relay secret from the admin panel"
  [[ $BACKEND =~ ^https?://[A-Za-z0-9.:-]+/?$ ]] || die "the backend address must look like https://api.example.com"
  [[ $SECRET =~ ^[0-9a-f]{64}$ ]] || die "the secret must be the 64 characters shown in the admin panel"
  [[ $PORT =~ ^[0-9]+$ ]] || die "bad port"
  need ss:iproute2
  free_port udp "$PORT" pingoo-relay "Choose another with --port, and set the same port in the admin panel."
  free_net
  need nft:nftables ping:iputils-ping sysctl:procps
  fetch
  (umask 077; printf 'PINGOO_BACKEND=%s\nPINGOO_RELAY_SECRET=%s\nPINGOO_LISTEN=0.0.0.0:%s\nPINGOO_TUN=pingoo0\n' "${BACKEND%/}" "$SECRET" "$PORT" > /etc/pingoo-relay.env)
  sh "$DIR/relay-install.sh"
  open_port "$PORT/udp"
  local log=''
  for _ in $(seq 24); do
    sleep 0.5
    log=$(journalctl -o cat --no-pager "_SYSTEMD_INVOCATION_ID=$(systemctl show pingoo-relay -p InvocationID --value)" 2>/dev/null || true)
    case $log in *'connected to the backend'* | *'heartbeat failed'*) break ;; esac
  done
  systemctl is-active -q pingoo-relay || { journalctl -u pingoo-relay -n 15 --no-pager; die "the relay did not start"; }
  if [[ $log == *'connected to the backend'* ]]; then
    say "The relay is running and connected. Make sure your hosting firewall allows UDP port $PORT."
  else
    tail -n 3 <<< "$log"
    say "The relay runs, but cannot reach the backend. Check the address and secret, then run this again."
  fi
}

server() {
  local DOMAIN='' EMAIL='' PASS='' FRESH=0
  while [ $# -gt 0 ]; do
    case $1 in --domain) DOMAIN=${2:-}; shift 2 ;; --email) EMAIL=${2:-}; shift 2 ;; *) die "unknown option $1" ;; esac
  done
  ask DOMAIN "Domain for the backend (its DNS must point to this server)"
  ask EMAIL "Your email, for the first administrator"
  [[ $DOMAIN =~ ^[A-Za-z0-9.-]+$ ]] || die "bad domain"
  [[ $EMAIL =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || die "bad email"
  need ss:iproute2
  free_port tcp 443 caddy "The backend needs it for https."
  free_port tcp 18480 pingoo-server
  free_port tcp 18481 pingoo-server
  free_port tcp 5432 postgres
  need psql:postgresql caddy:caddy runuser:util-linux
  fetch
  id pingoo >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin pingoo
  systemctl enable -q --now postgresql
  for _ in $(seq 30); do runuser -u postgres -- psql -qc 'select 1' >/dev/null 2>&1 && break; sleep 1; done
  # The database only accepts this server's own "pingoo" user: no password to leak.
  runuser -u postgres -- psql -tAc "select 1 from pg_roles where rolname='pingoo'" | grep -q 1 || runuser -u postgres -- createuser pingoo
  runuser -u postgres -- psql -tAc "select 1 from pg_database where datname='pingoo'" | grep -q 1 || { runuser -u postgres -- createdb -O pingoo pingoo; FRESH=1; }

  copy_server
  (umask 077; cat > /etc/pingoo-server.env <<X
DATABASE_URL=postgres://pingoo@localhost/pingoo?host=/var/run/postgresql
PINGOO_ADMIN_DIR=/usr/local/share/pingoo/admin
PINGOO_TRUST_PROXY=1
PINGOO_PUBLIC_URL=https://$DOMAIN
X
  )
  if [ $FRESH = 1 ]; then
    PASS=$(head -c 200 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 20)
    printf 'PINGOO_ADMIN_EMAIL=%s\nPINGOO_ADMIN_PASSWORD=%s\n' "$EMAIL" "$PASS" >> /etc/pingoo-server.env
  fi
  systemctl daemon-reload
  systemctl enable -q pingoo-server
  systemctl restart pingoo-server
  wait_server
  # Only needed once, to create the account.
  sed -i '/^PINGOO_ADMIN_\(EMAIL\|PASSWORD\)=/d' /etc/pingoo-server.env

  # Certificates come through port 443 only. Port 80 stays free, because
  # panels such as x-ui need it to renew their own certificates.
  mkdir -p /etc/caddy/conf.d
  local tls=$'\ttls {\n\t\tissuer acme {\n\t\t\tdisable_http_challenge\n\t\t}\n\t}\n'
  [ "$DOMAIN" = localhost ] && tls=''
  printf '%s {\n%s\treverse_proxy 127.0.0.1:18480 {\n\t\theader_up X-Real-IP {remote_host}\n\t}\n}\n' "$DOMAIN" "$tls" > /etc/caddy/conf.d/pingoo.caddy
  if ! grep -qF 'import conf.d/*.caddy' /etc/caddy/Caddyfile 2>/dev/null; then
    local changed; changed=$(dpkg --verify caddy 2>/dev/null || true)
    if [[ $changed == *Caddyfile* ]]; then
      printf '\nimport conf.d/*.caddy\n' >> /etc/caddy/Caddyfile # yours: only add to it
    else
      printf '{\n\tauto_https disable_redirects\n}\n\nimport conf.d/*.caddy\n' > /etc/caddy/Caddyfile
    fi
  fi
  caddy validate --adapter caddyfile --config /etc/caddy/Caddyfile >/dev/null 2>&1 || die "Caddy does not accept /etc/caddy/Caddyfile"
  systemctl enable -q caddy
  systemctl restart caddy
  open_port 443/tcp

  say "The Pingoo backend is running at https://$DOMAIN"
  echo "The admin panel is not on the internet. From your own PC, run:"
  echo "    ssh -L 18481:127.0.0.1:18481 root@$DOMAIN"
  echo "and open http://localhost:18481 in your browser."
  if [ -n "$PASS" ]; then echo "    Email:    $EMAIL"; echo "    Password: $PASS   (shown only once, write it down)"; fi
}

copy_server() {
  install -m 755 "$DIR/pingoo-server" /usr/local/bin/pingoo-server
  rm -rf /usr/local/share/pingoo/admin
  mkdir -p /usr/local/share/pingoo
  cp -r "$DIR/admin" /usr/local/share/pingoo/admin
  chmod -R a+rX /usr/local/share/pingoo
  install -m 644 "$DIR/pingoo-server.service" /etc/systemd/system/
}

wait_server() {
  for _ in $(seq 40); do curl -fs -o /dev/null http://127.0.0.1:18481/ && return; sleep 0.5; done
  journalctl -u pingoo-server -n 15 --no-pager; die "the backend did not start"
}

update() {
  local any=0
  fetch
  if [ -f /etc/pingoo-relay.env ]; then sh "$DIR/relay-install.sh"; say "Relay updated"; any=1; fi
  if [ -f /etc/pingoo-server.env ]; then copy_server; systemctl daemon-reload; systemctl restart pingoo-server; wait_server; say "Backend updated"; any=1; fi
  [ $any = 1 ] || die "Pingoo is not installed on this server"
}

uninstall() {
  case ${1:-} in
    relay)
      systemctl disable -q --now pingoo-relay 2>/dev/null || true
      nft delete table inet pingoo 2>/dev/null || true
      ip link del pingoo0 2>/dev/null || true
      rm -rf /etc/systemd/system/pingoo-relay.service /etc/pingoo-relay.env /etc/sysctl.d/90-pingoo.conf /usr/local/bin/pingoo-relay /usr/local/lib/pingoo ;;
    server)
      systemctl disable -q --now pingoo-server 2>/dev/null || true
      rm -rf /etc/systemd/system/pingoo-server.service /etc/pingoo-server.env /etc/caddy/conf.d/pingoo.caddy /usr/local/bin/pingoo-server /usr/local/share/pingoo
      systemctl restart caddy 2>/dev/null || true
      echo "Your customers' data is still in the PostgreSQL database \"pingoo\"." ;;
    *) die "say what to remove: uninstall relay, or uninstall server" ;;
  esac
  systemctl daemon-reload
  say "Removed"
}

main() {
  [ "$(id -u)" = 0 ] || die "run this as root (use sudo)"
  [ "$(uname -m)" = x86_64 ] || die "only x86-64 servers are supported"
  command -v systemctl >/dev/null || die "this server does not use systemd"
  local WHAT=${1:-}
  [ $# -gt 0 ] && shift
  ask WHAT "Install what? (relay / server)"
  case $WHAT in relay | server | update | uninstall) "$WHAT" "$@" ;; *) die "choose relay or server" ;; esac
}

# Last line on purpose: a half-downloaded script does nothing.
main "$@"
