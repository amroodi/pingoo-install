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
#   ... | sudo bash -s -- admin-password   (sets a new one)
#   ... | sudo bash -s -- cluster --servers b.example.com,c.example.com
#         (on an installed server: makes these two take over when one is down)
#   ... | sudo bash -s -- cluster-status
#   ... | sudo bash -s -- panel --domain panel.example.com
#         (opens the admin panel on its own address, with a phone code; --off closes it)
#   ... | sudo bash -s -- uninstall relay|server
set -euo pipefail

RELEASE=https://github.com/amroodi/pingoo-install/releases/latest/download
PACKAGE=pingoo-linux-x86_64.tar.gz
DBDIR=/etc/pingoo-db # only on servers that share one database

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
  DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -qq "${miss[@]}" >/dev/null || die "could not install ${miss[*]}. The backend needs Debian 12+ or Ubuntu 24.04+."
}

# Stops before anything is changed if another program owns the port.
free_port() { # tcp|udp port "own programs, a|b"
  local o
  o=$(ss -H -lnp "--$1" "sport = :$2" | grep -vE "\"($3)\"" || true)
  [ -z "$o" ] && return
  o=$(sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<< "$o" | sort -u | paste -sd' ' -)
  die "$1 port $2 is already used by ${o:-another program}. Nothing was changed.${4:+ $4}"
}

free_net() { # 10.213 own interface
  local o
  o=$( (ip -4 -o addr; ip -4 route) | grep -v "$2" | grep -E "(^|[ /])${1/./\\.}\." || true)
  [ -z "$o" ] || die "this server already uses $1.x.x addresses, which Pingoo needs. Nothing was changed. Found: $o"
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
  free_net 10.213 pingoo0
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
  local DOMAIN='' EMAIL='' PASS=''
  while [ $# -gt 0 ]; do
    case $1 in --domain) DOMAIN=${2:-}; shift 2 ;; --email) EMAIL=${2:-}; shift 2 ;; *) die "unknown option $1" ;; esac
  done
  ask DOMAIN "Domain for the backend (its DNS must point to this server)"
  ask EMAIL "Your email, for the first administrator"
  [[ $DOMAIN =~ ^[A-Za-z0-9.-]+$ ]] || die "bad domain"
  check_email "$EMAIL"
  need ss:iproute2
  free_port tcp 443 caddy "The backend needs it for https."
  free_port tcp 18480 pingoo-server
  free_port tcp 18481 pingoo-server
  free_port tcp 5432 postgres
  [ ! -f $DBDIR/cluster.env ] || die "this server already belongs to a group of three. Use update instead"
  need psql:postgresql caddy:caddy runuser:util-linux
  fetch
  add_user
  systemctl enable -q --now postgresql
  for _ in $(seq 30); do runuser -u postgres -- psql -qc 'select 1' >/dev/null 2>&1 && break; sleep 1; done
  # The database only accepts this server's own "pingoo" user: no password to leak.
  runuser -u postgres -- psql -tAc "select 1 from pg_roles where rolname='pingoo'" | grep -q 1 || runuser -u postgres -- createuser pingoo
  runuser -u postgres -- psql -tAc "select 1 from pg_database where datname='pingoo'" | grep -q 1 || { runuser -u postgres -- createdb -O pingoo pingoo; }

  copy_server
  server_env "$DOMAIN" 'postgres://pingoo@localhost/pingoo?host=/var/run/postgresql'
  systemctl daemon-reload
  systemctl enable -q pingoo-server
  if [ -z "$(admin_email)" ]; then
    new_password "$EMAIL" 0
  else
    systemctl restart pingoo-server
    wait_server
  fi

  https_for "$DOMAIN"

  say "The Pingoo backend is running at https://$DOMAIN"
  echo "The admin panel is not on the internet. From your own PC, run:"
  echo "    ssh -L 18481:127.0.0.1:18481 root@$DOMAIN"
  echo "and open http://localhost:18481 in your browser."
  if [ -n "$PASS" ]; then
    show_password "$EMAIL"
  else
    echo "    Email:    $(admin_email)"
    echo "    Password: unchanged. If you lost it, run this again with: admin-password"
  fi
}

panel() {
  local DOMAIN='' OFF=0 ip
  while [ $# -gt 0 ]; do
    case $1 in --domain) DOMAIN=${2:-}; shift 2 ;; --off) OFF=1; shift ;; *) die "unknown option $1" ;; esac
  done
  [ -f /etc/pingoo-server.env ] || die "the Pingoo backend is not installed on this server"
  if [ $OFF = 1 ]; then
    rm -f /etc/caddy/conf.d/pingoo-panel.caddy
    systemctl restart caddy
    say "The admin panel is closed to the internet again. It still opens through SSH."
    return
  fi
  ask DOMAIN "Address for the admin panel (its DNS must point to this server)"
  [[ $DOMAIN =~ ^[A-Za-z0-9.-]+$ ]] || die "bad domain"
  ! grep -qF "https://$DOMAIN" /etc/pingoo-server.env || die "the app already uses $DOMAIN. Choose another, such as panel.$DOMAIN"
  ip=$(getent ahostsv4 "$DOMAIN" | awk '{print $1; exit}')
  [ -n "$ip" ] || die "$DOMAIN has no address yet. Add it in your DNS first, then wait a few minutes"
  # An older backend would let anyone in with only the password.
  curl -fs http://127.0.0.1:18481/app.js | grep -q setup_code || die "update Pingoo on this server first"
  https_for "$DOMAIN" 18481 pingoo-panel
  say "The admin panel is at https://$DOMAIN"
  echo "At the first sign-in it shows a code to scan with an authenticator app, such as Google Authenticator."
  echo "Do that now: until then, your password alone protects the panel."
  echo "Lost your phone? admin-password sets a new password and lets you scan again."
}

https_for() { # domain, backend port, name
  # Certificates come through port 443 only. Port 80 stays free, because
  # panels such as x-ui need it to renew their own certificates.
  mkdir -p /etc/caddy/conf.d
  local tls=$'\ttls {\n\t\tissuer acme {\n\t\t\tdisable_http_challenge\n\t\t}\n\t}\n'
  case $1 in localhost | *.test) tls=$'\ttls internal\n' ;; esac
  printf '%s {\n%s\treverse_proxy 127.0.0.1:%s {\n\t\theader_up X-Real-IP {remote_host}\n\t}\n}\n' "$1" "$tls" "${2:-18480}" > "/etc/caddy/conf.d/${3:-pingoo}.caddy"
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
}

admin_email() { sql 'select email from users where is_admin order by id limit 1' 2>/dev/null || true; }

sql() { # runs a query on the live database
  if [ -f $DBDIR/cluster.env ]; then (. $DBDIR/cluster.env; PGPASSWORD=$APP_PASS psql -h 127.0.0.1 -p 18489 -U pingoo -d pingoo -tAc "$1")
  else runuser -u postgres -- psql -d pingoo -tAc "$1"; fi
}

show_password() { echo "    Email:    $1"; echo "    Password: $PASS   (shown only once, write it down)"; }

new_password() { # email, 1 to replace an existing password; sets PASS
  PASS=$(head -c 200 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 20)
  printf 'PINGOO_ADMIN_EMAIL=%s\nPINGOO_ADMIN_PASSWORD=%s\nPINGOO_ADMIN_RESET=%s\n' "$1" "$PASS" "$2" >> /etc/pingoo-server.env
  systemctl restart pingoo-server
  wait_server
  # The backend needs these only once.
  sed -i '/^PINGOO_ADMIN_\(EMAIL\|PASSWORD\|RESET\)=/d' /etc/pingoo-server.env
  curl -fs -o /dev/null -H 'content-type: application/json' -d @- http://127.0.0.1:18481/api/login <<< "{\"email\":\"$1\",\"password\":\"$PASS\"}" \
    || die "the new password was not accepted. Run this with: update, then try again"
}

admin_password() {
  [ -f /etc/pingoo-server.env ] || die "the Pingoo backend is not installed on this server"
  local EMAIL PASS=''; EMAIL=$(admin_email)
  [ -n "$EMAIL" ] || { ask EMAIL "Your email, for the administrator"; check_email "$EMAIL"; }
  new_password "$EMAIL" 1
  say "New administrator password"
  show_password "$EMAIL"
}

check_email() { [[ $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "bad email"; }

add_user() { id pingoo >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin pingoo; }

server_env() { # domain, database
  (umask 077; printf 'DATABASE_URL=%s\nPINGOO_ADMIN_DIR=/usr/local/share/pingoo/admin\nPINGOO_TRUST_PROXY=1\nPINGOO_PUBLIC_URL=https://%s\n' "$2" "$1" > /etc/pingoo-server.env)
}

copy_server() {
  install -m 755 "$DIR/pingoo-server" /usr/local/bin/pingoo-server
  rm -rf /usr/local/share/pingoo/admin
  mkdir -p /usr/local/share/pingoo
  cp -r "$DIR/admin" /usr/local/share/pingoo/admin
  chmod -R a+rX /usr/local/share/pingoo
  install -m 644 "$DIR"/pingoo-server.service "$DIR"/pingoo-backup.* /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable -q --now pingoo-backup.timer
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
      [ ! -f $DBDIR/cluster.env ] || die "this server holds one of the three copies of your customers' accounts, so it is not removed this way"
      systemctl disable -q --now pingoo-server pingoo-backup.timer 2>/dev/null || true
      rm -rf /etc/systemd/system/pingoo-server.service /etc/systemd/system/pingoo-backup.* /etc/pingoo-server.env /etc/caddy/conf.d/pingoo.caddy /etc/caddy/conf.d/pingoo-panel.caddy /usr/local/bin/pingoo-server /usr/local/share/pingoo
      systemctl restart caddy 2>/dev/null || true
      echo "Your customers' data is still in the PostgreSQL database \"pingoo\"." ;;
    *) die "say what to remove: uninstall relay, or uninstall server" ;;
  esac
  systemctl daemon-reload
  say "Removed"
}

# --- Three servers that share one database ---------------------------------
# PostgreSQL runs on each of them. Patroni picks one as the main copy and etcd
# makes sure two of the three agree on it, so a server that is cut off can
# never accept changes on its own. Everything between them goes through a
# private WireGuard network, 10.214.0.1 to .3.
#   18484/udp WireGuard   18485, 18486 etcd   18487 Patroni   18488 PostgreSQL
#   18489 HAProxy, on this machine only: always leads to the main copy

cluster() {
  local SERVERS='' SSHPORT=22 ONE='' TWO='' THREE='' W i d ip
  while [ $# -gt 0 ]; do
    case $1 in --servers) SERVERS=${2:-}; shift 2 ;; --ssh-port) SSHPORT=${2:-}; shift 2 ;; *) die "unknown option $1" ;; esac
  done
  [ -f /etc/pingoo-server.env ] || die "install the Pingoo server here first, then run this again"
  [ ! -f $DBDIR/cluster.env ] || die "this server already belongs to a group of three"
  ONE=$(sed -n 's|^PINGOO_PUBLIC_URL=https://||p' /etc/pingoo-server.env)
  [ -z "$SERVERS" ] || IFS=, read -r TWO THREE <<< "$SERVERS"
  ask TWO "Domain of the second server (its DNS must point to that server)"
  ask THREE "Domain of the third server"
  local ips=()
  for d in "$ONE" "$TWO" "$THREE"; do
    [[ $d =~ ^[A-Za-z0-9.-]+$ ]] || die "bad domain: $d"
    ip=$(getent ahostsv4 "$d" | awk '{print $1; exit}')
    [ -n "$ip" ] || die "$d has no address yet. Add it in your DNS first, then wait a few minutes"
    [[ " ${ips[*]-} " != *" $ip "* ]] || die "$d points to the same server as another one ($ip)"
    ips+=("$ip")
  done
  say "Three servers: $ONE (${ips[0]}), $TWO (${ips[1]}), $THREE (${ips[2]})"
  need ss:iproute2 openssl:openssl wg:wireguard-tools ssh:openssh-client
  fetch
  W=$DIR/join; mkdir -m 700 "$W"

  cluster_secrets "$W" "$ONE" "$TWO" "$THREE" "${ips[@]}"

  # One SSH connection per server, so its password is asked only once.
  say "Setting up the other two. Type each server's root password when asked."
  for i in 2 3; do
    ip=${ips[$((i - 1))]}
    ssh -o ControlMaster=yes -o ControlPersist=yes -o ControlPath="$W/ssh$i" -o ConnectTimeout=15 -o ServerAliveInterval=15 -p "$SSHPORT" "root@$ip" true \
      || die "could not log in to $ip as root. Nothing was changed"
  done
  # Everything that can go wrong is checked on all three before any change.
  for i in 2 3; do
    tar -C "$W/node$i" -cz . | on "$i" 'umask 077; rm -rf /root/pingoo-join; mkdir /root/pingoo-join; tar -xz -C /root/pingoo-join' || die "could not copy files to server $i"
    node "$i" check
  done
  (cluster_node check "$W/node1")
  for i in 2 3; do node "$i" prepare & done
  # In a subshell: it unpacks its own copy of the package.
  (cluster_node prepare "$W/node1")
  for i in $(jobs -p); do wait "$i" || die "one of the servers could not be prepared. Your running server was not changed"; done

  say "Starting the shared database"
  wait_for 60 etcd_ready || die "the servers cannot reach each other. Allow UDP port 18484 between them in your hosting firewall. Your running server was not changed"
  systemctl enable -q --now pingoo-db pingoo-db-proxy
  wait_for 90 is_main || { journalctl -u pingoo-db -n 20 --no-pager; die "the shared database did not start. Your running server was not changed"; }
  move_database
  for i in 2 3; do node "$i" finish & done
  for i in $(jobs -p); do wait "$i" || die "a server did not finish; see the messages above. The others are running. To try again, run on that server: bash /root/pingoo-join/install.sh cluster-node finish /root/pingoo-join"; done
  local ready=1; say "Copying the data to the other two"; wait_for 300 all_copies || ready=0
  for i in 2 3; do on "$i" 'rm -rf /root/pingoo-join' || true; ssh -o ControlPath="$W/ssh$i" -O exit x 2>/dev/null || true; done
  cluster_status
  [ $ready = 1 ] || die "the copies are not ready yet, so the group is not safe yet. Look again in a few minutes with: cluster-status"
  say "Done. Customers can now sign in while any one of the three is down."
}

on() { ssh -o ControlPath="$W/ssh$1" -p "$SSHPORT" "root@${ips[$(($1 - 1))]}" "$2"; }
node() { on "$1" "bash /root/pingoo-join/install.sh cluster-node $2 /root/pingoo-join < /dev/null" 2>&1 | sed "s/^/[server $1] /"; return "${PIPESTATUS[0]}"; }
wait_for() { local n=$1; shift; while [ "$n" -gt 0 ]; do "$@" >/dev/null 2>&1 && return; sleep 1; n=$((n - 1)); done; return 1; }

cluster_secrets() { # folder, 3 domains, 3 addresses
  local W=$1 n m pass=() key=() pub=(); shift
  for n in 1 2 3 4; do pass+=("$(openssl rand -hex 24)"); done
  for n in 1 2 3; do key+=("$(wg genkey)"); pub+=("$(wg pubkey <<< "${key[-1]}")"); done
  # One private authority and one certificate, known to these three only.
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 7300 -subj /CN=pingoo-db-ca -keyout "$W/ca.key" -out "$W/ca.pem" 2>/dev/null
  openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=pingoo-db -keyout "$W/node.key" -out "$W/node.csr" 2>/dev/null
  openssl x509 -req -in "$W/node.csr" -CA "$W/ca.pem" -CAkey "$W/ca.key" -CAcreateserial -days 7300 -out "$W/node.pem" 2>/dev/null \
    -extfile <(printf 'subjectAltName=IP:127.0.0.1,IP:10.214.0.1,IP:10.214.0.2,IP:10.214.0.3\nextendedKeyUsage=serverAuth,clientAuth\n')
  for n in 1 2 3; do
    mkdir "$W/node$n"
    cp "$W/ca.pem" "$W/node.pem" "$W/node.key" "$DIR/install.sh" "$DIR/$PACKAGE" "$W/node$n/"
    printf 'NODE=%s\nDOMAIN=%s\nOS="%s"\nSUPER_PASS=%s\nCOPY_PASS=%s\nAPP_PASS=%s\nAPI_PASS=%s\n' "$n" "${!n}" "$(os)" "${pass[@]}" > "$W/node$n/cluster.env"
    {
      printf '[Interface]\nAddress = 10.214.0.%s/24\nListenPort = 18484\nPrivateKey = %s\n' "$n" "${key[$((n - 1))]}"
      for m in 1 2 3; do
        [ $m = $n ] || { local a=$((m + 3)); printf '\n[Peer]\nPublicKey = %s\nAllowedIPs = 10.214.0.%s/32\nEndpoint = %s:18484\nPersistentKeepalive = 15\n' "${pub[$((m - 1))]}" "$m" "${!a}"; }
      done
    } > "$W/node$n/pingoodb.conf"
  done
}

os() { (. /etc/os-release; echo "$ID $VERSION_ID"); }

# Runs on each of the three; the first one starts it on the others over SSH.
cluster_node() { # check|prepare|finish folder
  local J=$2 NODE DOMAIN OS SUPER_PASS COPY_PASS APP_PASS API_PASS p V
  . "$J/cluster.env"
  case $1 in
    check)
      [ "$(id -u)" = 0 ] || die "this needs root"
      command -v apt-get >/dev/null || die "this server needs Debian 12+ or Ubuntu 24.04+"
      [ "$(os)" = "$OS" ] || die "all three servers need the same system. The first one has $OS, this one $(os)"
      [ ! -f $DBDIR/cluster.env ] || die "this server already belongs to a group of three"
      if [ "$NODE" != 1 ]; then
        [ ! -f /etc/pingoo-server.env ] || die "this server already runs its own Pingoo server. Remove that first with: uninstall server"
        need ss:iproute2
        free_port tcp 443 caddy "The backend needs it for https."
        for p in 18480 18481; do free_port tcp $p pingoo-server; done
      fi
      cluster_reset
      for p in 18485 18486 18487 18488 18489; do free_port tcp $p none; done
      free_port udp 18484 none
      free_net 10.214 pingoodb
      { modprobe wireguard 2>/dev/null || [ -d /sys/module/wireguard ] || { ip link add pingoodb type wireguard 2>/dev/null && ip link del pingoodb; }; } \
        || die "this server's kernel has no WireGuard. Ask your host for a KVM server" ;;
    prepare)
      PINGOO_PACKAGE=$J/$PACKAGE fetch
      packages
      add_user
      V=$(ls /usr/lib/postgresql | sort -n | tail -1)
      install -d -m 750 -g postgres $DBDIR
      install -d -m 700 -o postgres -g postgres /var/lib/pingoo-db /var/lib/pingoo-db/etcd /var/lib/pingoo-db/pg
      install -m 640 -g postgres "$J/ca.pem" "$J/node.pem" "$J/node.key" $DBDIR/
      (umask 077; mkdir -p /etc/wireguard; cp "$J/pingoodb.conf" /etc/wireguard/pingoodb.conf)
      cluster_config "$V"
      copy_server
      systemctl daemon-reload
      open_port 18484/udp
      systemctl enable -q --now wg-quick@pingoodb
      systemctl enable -q pingoo-etcd
      systemctl start --no-block pingoo-etcd ;;
    finish)
      install -m 600 "$J/cluster.env" $DBDIR/cluster.env
      systemctl enable -q --now pingoo-db pingoo-db-proxy
      server_env "$DOMAIN" "postgres://pingoo:$APP_PASS@127.0.0.1:18489/pingoo"
      systemctl enable -q --now pingoo-server
      wait_server
      https_for "$DOMAIN" ;;
  esac
}

# What an earlier try left behind. Only called where no group was ever finished.
cluster_reset() {
  [ -f /etc/systemd/system/pingoo-etcd.service ] || return 0
  systemctl disable -q --now pingoo-db-proxy pingoo-db pingoo-etcd wg-quick@pingoodb 2>/dev/null || true
  rm -rf /var/lib/pingoo-db $DBDIR /etc/wireguard/pingoodb.conf /etc/systemd/system/pingoo-{etcd,db,db-proxy}.service
  systemctl daemon-reload
}

# Decides which copy is the main one. Before 3.1 a server that had been cut off
# could take over again with old data, and Debian 12 still ships 3.0. So only
# this one program comes from PostgreSQL's own package source.
patroni_ok() { [[ $(patroni --version 2>/dev/null) == *" ${PINGOO_PATRONI:-4.1}."* ]]; }
patroni_package() {
  patroni_ok && return
  if ! grep -rqs 'apt\.postgresql\.org' /etc/apt/sources.list /etc/apt/sources.list.d; then
    local key=/usr/share/keyrings/pingoo-postgresql.asc
    curl -fsS --retry 5 -o $key https://www.postgresql.org/media/keys/ACCC4CF8.asc || die "could not reach postgresql.org"
    echo "0144068502a1eddd2a0280ede10ef607d1ec592ce819940991203941564e8e76  $key" | sha256sum -c --quiet - || { rm -f $key; die "the key of PostgreSQL's package source is not the expected one"; }
    printf 'Package: *\nPin: origin apt.postgresql.org\nPin-Priority: 100\n' > /etc/apt/preferences.d/pingoo-postgresql
    echo "deb [signed-by=$key] https://apt.postgresql.org/pub/repos/apt $(. /etc/os-release; echo "$VERSION_CODENAME")-pgdg main" > /etc/apt/sources.list.d/pingoo-postgresql.list
  fi
  # Only the line that passed our shutdown tests (5.0.0 did not), the same on all three.
  printf 'Package: patroni\nPin: version %s.*\nPin-Priority: 700\n' "${PINGOO_PATRONI:-4.1}" > /etc/apt/preferences.d/pingoo-patroni
  apt-get -o Acquire::Retries=5 update -qq
  DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -qq patroni >/dev/null
  patroni_ok || die "this needs version ${PINGOO_PATRONI:-4.1} of the package patroni; here is: $(patroni --version 2>&1)"
}

packages() {
  if ! command -v pg_ctlcluster >/dev/null; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -qq postgresql-common >/dev/null
    # The shared database has its own place; an empty extra one is not needed.
    sed -i 's/^#\?create_main_cluster.*/create_main_cluster = false/' /etc/postgresql-common/createcluster.conf
  fi
  # Not judged by psql: that also comes alone, without a server.
  ls /usr/lib/postgresql/*/bin/postgres >/dev/null 2>&1 || DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=5 install -y -qq postgresql >/dev/null
  local s had=''
  for s in etcd patroni haproxy; do if systemctl cat $s >/dev/null 2>&1; then had+=" $s"; fi; done
  need psql:postgresql caddy:caddy runuser:util-linux etcd:etcd-server etcdctl:etcd-client haproxy:haproxy wg:wireguard-tools
  patroni_package
  # Pingoo runs these under its own names. Yours, if you had any, stay as they are.
  for s in etcd patroni haproxy; do [[ $had == *" $s"* ]] || systemctl disable -q --now $s 2>/dev/null || true; done
}

cluster_config() { # postgresql version
  local n urls='' hosts=''
  for n in 1 2 3; do urls+=",node$n=https://10.214.0.$n:18485"; hosts+=", '10.214.0.$n:18486'"; done
  local tls="--trusted-ca-file $DBDIR/ca.pem --cert-file $DBDIR/node.pem --key-file $DBDIR/node.key --client-cert-auth"
  local peer="--peer-trusted-ca-file $DBDIR/ca.pem --peer-cert-file $DBDIR/node.pem --peer-key-file $DBDIR/node.key --peer-client-cert-auth"
  cat > /etc/systemd/system/pingoo-etcd.service <<X
[Unit]
StartLimitIntervalSec=0
Description=Pingoo: agreement between the three servers
After=network-online.target wg-quick@pingoodb.service
Wants=network-online.target wg-quick@pingoodb.service

[Service]
Type=notify
User=postgres
ExecStart=$(command -v etcd) --name node$NODE --data-dir /var/lib/pingoo-db/etcd --initial-cluster ${urls#,} --initial-cluster-state new --initial-cluster-token pingoo --listen-peer-urls https://10.214.0.$NODE:18485 --initial-advertise-peer-urls https://10.214.0.$NODE:18485 --listen-client-urls https://10.214.0.$NODE:18486,https://127.0.0.1:18486 --advertise-client-urls https://10.214.0.$NODE:18486 --heartbeat-interval 250 --election-timeout 2500 --auto-compaction-retention 1 $tls $peer
Restart=always
RestartSec=2
TimeoutStartSec=infinity
OOMScoreAdjust=-900
ProtectSystem=full
ProtectHome=yes
NoNewPrivileges=yes

[Install]
WantedBy=multi-user.target
X
  (umask 027; cat > $DBDIR/patroni.yml) <<X
scope: pingoo
name: node$NODE
restapi:
  listen: 10.214.0.$NODE:18487
  connect_address: 10.214.0.$NODE:18487
  authentication: { username: pingoo, password: $API_PASS }
etcd3:
  hosts: [${hosts#, }]
  protocol: https
  cacert: $DBDIR/ca.pem
  cert: $DBDIR/node.pem
  key: $DBDIR/node.key
bootstrap:
  dcs:
    ttl: 20
    loop_wait: 5
    retry_timeout: 5
    primary_start_timeout: 10
    # A change counts only once a second server has it: no account gets lost.
    synchronous_mode: true
    postgresql:
      use_pg_rewind: true
      use_slots: true
      parameters:
        max_connections: 100
        wal_keep_size: 256MB
        # A server that stays away must not fill the others' disks.
        max_slot_wal_keep_size: 2GB
        tcp_keepalives_idle: 10
        tcp_keepalives_interval: 5
        tcp_keepalives_count: 3
        wal_sender_timeout: 10s
        wal_receiver_timeout: 10s
  initdb: [{ encoding: UTF8 }, { locale: C.UTF-8 }, data-checksums]
postgresql:
  listen: 10.214.0.$NODE,127.0.0.1:18488
  connect_address: 10.214.0.$NODE:18488
  data_dir: /var/lib/pingoo-db/pg/data
  bin_dir: /usr/lib/postgresql/$1/bin
  pgpass: /run/pingoo-db/pgpass
  use_unix_socket: true
  # When the old copy cannot be repaired, take a fresh one from the main
  # server, which has every confirmed account. Otherwise it would retry forever.
  remove_data_directory_on_rewind_failure: true
  # Make a new copy at once, instead of at the next quiet checkpoint.
  basebackup: [{ checkpoint: fast }]
  parameters: { unix_socket_directories: /run/pingoo-db, password_encryption: scram-sha-256 }
  authentication:
    superuser: { username: postgres, password: $SUPER_PASS }
    replication: { username: replicator, password: $COPY_PASS }
  pg_hba:
    - local all postgres peer
    - local replication postgres peer
    - host all all 127.0.0.1/32 scram-sha-256
    # Patroni asks its own copy how far it is, before it lets it rejoin.
    - host replication replicator 127.0.0.1/32 scram-sha-256
    - host all all 10.214.0.0/24 scram-sha-256
    - host replication replicator 10.214.0.0/24 scram-sha-256
tags: {}
X
  chgrp postgres $DBDIR/patroni.yml
  cat > /etc/systemd/system/pingoo-db.service <<X
[Unit]
StartLimitIntervalSec=0
Description=Pingoo: this server's copy of the database
After=pingoo-etcd.service
Wants=pingoo-etcd.service

[Service]
User=postgres
RuntimeDirectory=pingoo-db
ExecStart=$(command -v patroni) $DBDIR/patroni.yml
ExecReload=/bin/kill -HUP \$MAINPID
KillMode=process
TimeoutStopSec=60
Restart=always
RestartSec=3
OOMScoreAdjust=-900

[Install]
WantedBy=multi-user.target
X
  {
    cat <<X
defaults
  mode tcp
  maxconn 500
  timeout connect 3s
  timeout check 3s
  timeout client 30m
  timeout server 30m
listen pingoo
  bind 127.0.0.1:18489
  option httpchk OPTIONS /primary
  http-check expect status 200
  default-server check port 18487 inter 2s fastinter 1s fall 2 rise 1 on-marked-down shutdown-sessions
X
    for n in 1 2 3; do echo "  server node$n 10.214.0.$n:18488"; done
  } > $DBDIR/haproxy.cfg
  chmod 644 $DBDIR/haproxy.cfg
  cat > /etc/systemd/system/pingoo-db-proxy.service <<X
[Unit]
StartLimitIntervalSec=0
Description=Pingoo: leads to the main copy of the database
After=network.target

[Service]
Type=notify
DynamicUser=yes
SupplementaryGroups=postgres
ExecStart=$(command -v haproxy) -Ws -f $DBDIR/haproxy.cfg
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
X
}

etcd_ready() {
  ETCDCTL_API=3 etcdctl --endpoints https://127.0.0.1:18486 --cacert $DBDIR/ca.pem --cert $DBDIR/node.pem --key $DBDIR/node.key endpoint health
}
is_main() { curl -fs -m 3 http://10.214.0.1:18487/primary; }
shared() { runuser -u postgres -- psql -h /run/pingoo-db -p 18488 -v ON_ERROR_STOP=1 "$@"; }
# Both copies run, and one is marked as having every account. Before that mark
# nobody may take over, so losing the main server would stop everything.
all_copies() {
  [ "$(shared -tAc "select count(*) from pg_stat_replication where state = 'streaming'")" = 2 ] &&
    runuser -u postgres -- patronictl -c $DBDIR/patroni.yml list -f json 2>/dev/null | grep -q '"Sync Standby"'
}

COUNTS="select (select count(*) from users), (select count(*) from subscriptions), (select count(*) from relays), (select count(*) from games)"

# The running server is off for some seconds here. If anything fails, it goes
# back to its old database, which is never changed.
move_database() {
  local APP_PASS NODE DOMAIN OS SUPER_PASS COPY_PASS API_PASS old new
  . "$W/node1/cluster.env"
  shared -q -d postgres <<< "create role pingoo login password '$APP_PASS'; grant pg_monitor to pingoo; create database pingoo owner pingoo;"
  say "Moving your customers' data. The Pingoo server pauses for a moment."
  cp -p /etc/pingoo-server.env "$W/server.env"
  systemctl stop pingoo-server
  if runuser -u postgres -- pg_dump --no-owner --no-privileges pingoo | PGPASSWORD=$APP_PASS psql -q -h 127.0.0.1 -p 18488 -U pingoo -d pingoo -1 -v ON_ERROR_STOP=1 >/dev/null \
    && old=$(runuser -u postgres -- psql -d pingoo -tAc "$COUNTS") && new=$(shared -d pingoo -tAc "$COUNTS") && [ -n "$old" ] && [ "$old" = "$new" ] \
    && (cluster_node finish "$W/node1"); then
    # Kept as it was, under another name, so nothing uses it by mistake.
    runuser -u postgres -- psql -qc 'alter database pingoo rename to pingoo_before_group' || true
    say "Moved: $(IFS='|' read -r u _ r g <<< "$new"; echo "$u accounts, $r relays, $g games"). The old database is kept as pingoo_before_group."
  else
    cp -p "$W/server.env" /etc/pingoo-server.env
    rm -f $DBDIR/cluster.env
    systemctl restart pingoo-server
    die "the data could not be moved. Your server is running again as before"
  fi
}

cluster_status() {
  [ -f $DBDIR/cluster.env ] || die "this server does not belong to a group of three"
  runuser -u postgres -- patronictl -c $DBDIR/patroni.yml list
  echo "Leader: the main copy. Sync Standby: always up to date. Replica: up to date within moments."
}

main() {
  [ "$(id -u)" = 0 ] || die "run this as root (use sudo)"
  [ "$(uname -m)" = x86_64 ] || die "only x86-64 servers are supported"
  command -v systemctl >/dev/null || die "this server does not use systemd"
  say "Pingoo, made by Amroodi"
  local WHAT=${1:-}
  [ $# -gt 0 ] && shift
  ask WHAT "Install what? (relay / server)"
  case $WHAT in admin-password) admin_password ;; cluster-status) cluster_status ;; cluster-node) cluster_node "$@" ;; relay | panel | cluster | server | update | uninstall) "$WHAT" "$@" ;; *) die "choose relay or server" ;; esac
}

# Last line on purpose: a half-downloaded script does nothing.
main "$@"
