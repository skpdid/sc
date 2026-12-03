#!/usr/bin/env bash
# ============================================================================
#  setup-slowdns.sh — SlowDNS (dnstt) memakai binary 1FORCR
#
#  Menerapkan cara kerja SlowDNS 1FORCR ke VPS XDTunnel:
#    - dnstt-server sc-fast25 (binary sama, checksum dipin)
#    - bind UDP 53 langsung (butuh CAP_NET_BIND_SERVICE)
#    - user sistem terpisah, key persisten lintas update
#    - jalur SSH (dropbear) + opsional jalur Xray (domain NS kedua)
#    - routes-file: ROUTE_SSH / ROUTE_XRAY bisa diubah tanpa restart
#
#  Beda dengan 1FORCR: tidak butuh sc-1forcr.env, service-gate, atau
#  ssh-live/xray-live. Semua dependensi itu diganti default yang aman.
#
#  Pakai:
#    bash setup-slowdns.sh                          # pasang + nyalakan
#    bash setup-slowdns.sh --ns dns.domainmu.com    # sekaligus set NS
#    bash setup-slowdns.sh --xray-ns xr.domain.com  # + jalur Xray
#    bash setup-slowdns.sh --status
#    bash setup-slowdns.sh --disable
#    bash setup-slowdns.sh --regen-key
#    bash setup-slowdns.sh --records                # tampilkan record DNS
# ============================================================================
set -uo pipefail

HOSTING="${HOSTING:-https://raw.githubusercontent.com/skpdid/sc/main}"

BIN=/usr/local/lib/xdtunnel/dnstt-server
KEY_DIR=/etc/xdtunnel/slowdns
STATE_FILE=/var/lib/xdtunnel/slowdns.state
UNIT_FILE=/etc/systemd/system/xdtunnel-slowdns.service
SERVICE=xdtunnel-slowdns.service
SVC_USER=xdtunnel-slowdns
ENV_FILE=/etc/xdtunnel/slowdns.env
PUBLIC_PORT=53
LISTEN_PORT=5300
MTU=1232

ok()   { printf '\033[32m  ✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$*"; }
err()  { printf '\033[31m  ✗ %s\033[0m\n' "$*"; }
step() { printf '\n\033[1m[%s]\033[0m\n' "$*"; }
die()  { err "$*"; exit 1; }

# ------------------------------------------------------------------ arg -----
NS=""
XRAY_NS=""
MODE=install
while [ $# -gt 0 ]; do
  case "$1" in
    --ns)        NS="${2:-}"; shift 2 ;;
    --xray-ns)   XRAY_NS="${2:-}"; shift 2 ;;
    --status)    MODE=status; shift ;;
    --disable)   MODE=disable; shift ;;
    --regen-key) MODE=regen; shift ;;
    --records)   MODE=records; shift ;;
    -h|--help)   sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "argumen tidak dikenal: $1" ;;
  esac
done

need_root() { [ "$(id -u)" = 0 ] || die "jalankan sebagai root"; }

valid_ns() {
  [ -n "${1:-}" ] && [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$ ]]
}

load_env() {
  # Nilai lama dipertahankan; argumen CLI menang.
  [ -f "$ENV_FILE" ] || return 0
  # shellcheck disable=SC1090
  . "$ENV_FILE"
  NS="${NS:-${SLOWDNS_NS_DOMAIN:-}}"
  XRAY_NS="${XRAY_NS:-${SLOWDNS_XRAY_NS_DOMAIN:-}}"
}

write_env() {
  mkdir -p "$(dirname "$ENV_FILE")"
  cat > "$ENV_FILE" <<EOF
# Dibuat oleh setup-slowdns.sh — jangan diedit tangan kecuali perlu.
SLOWDNS_NS_DOMAIN=$NS
SLOWDNS_XRAY_NS_DOMAIN=$XRAY_NS
SLOWDNS_LISTEN_PORT=$LISTEN_PORT
SLOWDNS_MTU=$MTU
DROPBEAR_PORT=$TARGET_PORT
DOMAIN=$DOMAIN_MAIN
EOF
  chmod 600 "$ENV_FILE"
}

# ---------------------------------------------------------------- status ----
do_status() {
  echo "SlowDNS (xdtunnel-slowdns)"
  echo "  service : $(systemctl is-active "$SERVICE" 2>/dev/null || echo tidak-aktif)"
  echo "  enabled : $(systemctl is-enabled "$SERVICE" 2>/dev/null || echo tidak)"
  [ -f "$ENV_FILE" ] && { echo "  env     :"; sed 's/^/            /' "$ENV_FILE"; }
  if [ -f "$STATE_FILE" ]; then
    echo "  state   :"; sed 's/^/            /' "$STATE_FILE"
  fi
  if [ -x "$BIN" ]; then
    echo "  binary  : $BIN"
    echo "            $(sha256sum "$BIN" | cut -c1-16)..."
  else
    echo "  binary  : belum terpasang"
  fi
  if [ -f "$KEY_DIR/server.pub" ]; then
    echo "  pubkey  : $(cat "$KEY_DIR/server.pub")"
  fi
  echo "  udp     :"
  ss -lnup 2>/dev/null | awk 'NR==1 || /:53 |:5300 /' | sed 's/^/            /'
}

do_records() {
  load_env
  local ip host
  ip="$(curl -4 -s --max-time 6 https://api.ipify.org 2>/dev/null || echo IP_VPS)"
  host="${DOMAIN_MAIN:-domain-utama}"
  echo "Buat record ini di DNS domain Anda:"
  [ -n "$NS" ] && echo "  NS  $NS  ->  $host   (SlowDNS SSH)"
  [ -n "$XRAY_NS" ] && echo "  NS  $XRAY_NS  ->  $host   (SlowDNS Xray)"
  echo
  echo "Syarat: $host punya A record ke $ip TANPA proxy Cloudflare (awan abu-abu)."
  echo "Kalau domain utama memakai proxy, buat A record baru tanpa proxy"
  echo "(misalnya dns-$host -> $ip) lalu arahkan record NS ke sana."
  echo "Record baru butuh beberapa menit sampai beberapa jam untuk aktif."
}

# ------------------------------------------------------------------ key -----
ensure_key() {
  mkdir -p "$KEY_DIR"
  chown root:"$SVC_USER" "$KEY_DIR" 2>/dev/null || true
  chmod 750 "$KEY_DIR"
  if [ -s "$KEY_DIR/server.key" ] && [ -s "$KEY_DIR/server.pub" ]; then
    ok "kunci sudah ada (dipertahankan)"
    return 0
  fi
  ( umask 077; "$BIN" -gen-key \
      -privkey-file "$KEY_DIR/server.key.new" \
      -pubkey-file "$KEY_DIR/server.pub.new" ) >/dev/null 2>&1 \
    || { err "gagal membuat kunci"; return 1; }
  mv -f "$KEY_DIR/server.key.new" "$KEY_DIR/server.key"
  mv -f "$KEY_DIR/server.pub.new" "$KEY_DIR/server.pub"
  chown root:"$SVC_USER" "$KEY_DIR/server.key" 2>/dev/null || true
  chmod 640 "$KEY_DIR/server.key"
  chmod 644 "$KEY_DIR/server.pub"
  ok "kunci baru dibuat"
}

do_regen() {
  need_root
  [ -x "$BIN" ] || die "binary belum terpasang"
  id -u "$SVC_USER" >/dev/null 2>&1 || die "user $SVC_USER belum ada"
  warn "Membuat kunci baru — semua pengguna harus mengganti pubkey di aplikasinya."
  rm -f "$KEY_DIR/server.key" "$KEY_DIR/server.pub"
  ensure_key || die "gagal"
  echo
  echo "Pubkey baru: $(cat "$KEY_DIR/server.pub")"
  systemctl restart "$SERVICE" 2>/dev/null
}

# --------------------------------------------------------------- binary -----
ensure_binary() {
  mkdir -p "$(dirname "$BIN")"
  if [ -x "$BIN" ]; then
    ok "binary sudah ada"
    return 0
  fi
  # Cari di folder repo lokal dulu (kalau dijalankan dari hasil clone).
  local local_bin
  for local_bin in ./core/dnstt-server ./dnstt-server ./payload/dnstt-server; do
    if [ -f "$local_bin" ]; then
      install -m 755 "$local_bin" "$BIN" && ok "dari file lokal $local_bin" && return 0
    fi
  done
  # Unduh .gz dari repo lalu dekompres.
  if wget -q -O /tmp/dnstt.gz "$HOSTING/core/dnstt-server-linux-amd64.gz" 2>/dev/null; then
    gzip -dc /tmp/dnstt.gz > "$BIN" && chmod 755 "$BIN" && rm -f /tmp/dnstt.gz \
      && ok "diunduh dari repo" && return 0
  fi
  err "binary dnstt tidak ditemukan"
  err "taruh dnstt-server di $(pwd)/core/ atau pastikan $HOSTING/core/dnstt-server-linux-amd64.gz ada"
  return 1
}

ensure_user() {
  local nologin
  nologin="$(command -v nologin 2>/dev/null || echo /usr/sbin/nologin)"
  getent group "$SVC_USER" >/dev/null 2>&1 || groupadd -r "$SVC_USER" >/dev/null 2>&1 || return 1
  id -u "$SVC_USER" >/dev/null 2>&1 || \
    useradd -r -g "$SVC_USER" -M -d /nonexistent -s "$nologin" "$SVC_USER" >/dev/null 2>&1 || return 1
  ok "user sistem $SVC_USER siap"
}

# --------------------------------------------------------------- routes -----
write_state() {
  mkdir -p "$(dirname "$STATE_FILE")"
  local route_ssh=0 route_xray=0
  [ -n "$NS" ] && route_ssh=1
  [ -n "$XRAY_NS" ] && route_xray=1
  cat > "$STATE_FILE" <<EOF
ROUTE_SSH=$route_ssh
ROUTE_XRAY=$route_xray
ROUTE_HC=0
PUBLIC_IP=$(curl -4 -s --max-time 6 https://api.ipify.org 2>/dev/null || echo "")
NS=$NS
XRAY_NS=$XRAY_NS
EOF
  chmod 644 "$STATE_FILE"
  ok "state ditulis (SSH=$route_ssh Xray=$route_xray)"
}

# ----------------------------------------------------------------- unit -----
write_unit() {
  local args="" udp="" deps="" extra=""

  # Domain listener: pakai NS kalau ada, kalau tidak placeholder yang aman.
  local listener_ns="${NS:-listener.slowdns.invalid}"

  if [ -n "$XRAY_NS" ]; then
    args+=" -xray-domain ${XRAY_NS} -xray-route ${XRAY_ROUTES}"
  fi

  # Bind UDP 53 langsung + port cadangan (IPv6 / IP lain).
  # Format dnstt: daftar alamat dipisah koma, tiap entri "HOST:PORT" atau ":PORT".
  udp=":${PUBLIC_PORT},:${LISTEN_PORT}"
  extra=$'\nAmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE'

  cat > "$UNIT_FILE" <<UNIT
[Unit]
Description=XDTunnel SlowDNS (dnstt-server)
After=network-online.target dropbear.service
Wants=network-online.target${deps}

[Service]
Type=simple
User=${SVC_USER}
Group=${SVC_USER}
ExecStart=${BIN} -udp ${udp} -privkey-file ${KEY_DIR}/server.key -mtu ${MTU} -routes-file ${STATE_FILE}${args} ${listener_ns} 127.0.0.1:${TARGET_PORT}
Restart=always
RestartSec=3
Environment=GOMAXPROCS=2
Environment=GOGC=300
RuntimeDirectory=xdtunnel-slowdns
RuntimeDirectoryMode=0700
TasksMax=64
LimitNOFILE=8192
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
LogRateLimitIntervalSec=60
LogRateLimitBurst=120${extra}

[Install]
WantedBy=multi-user.target
UNIT
  chmod 644 "$UNIT_FILE"
  systemctl daemon-reload
  ok "unit ditulis"
}

# ------------------------------------------------------------- firewall -----
open_udp() {
  command -v iptables >/dev/null || { warn "iptables tidak ada, lewati"; return 0; }
  local i
  for i in 53 5300; do
    iptables -w -C INPUT -p udp --dport "$i" -j ACCEPT 2>/dev/null || \
      iptables -w -I INPUT -p udp --dport "$i" -j ACCEPT 2>/dev/null || true
  done
  if command -v netfilter-persistent >/dev/null; then
    netfilter-persistent save >/dev/null 2>&1 || true
  fi
  ok "UDP 53/5300 dibuka"
}

# --------------------------------------------------------------- install ----
do_install() {
  need_root
  step "1/6 Memeriksa sistem"
  command -v systemctl >/dev/null || die "systemd tidak ada"
  command -v gzip >/dev/null || die "gzip tidak ada (apt install gzip)"
  ok "systemd + gzip tersedia"

  # Domain utama untuk pesan record
  DOMAIN_MAIN=""
  [ -f /etc/xray/domain ] && DOMAIN_MAIN="$(cat /etc/xray/domain)"
  # Upstream SSH: port dropbear dari config kalau ada
  TARGET_PORT=109
  if [ -f /etc/default/dropbear ]; then
    local p
    p="$(grep -oP '^DROPBEAR_PORT=\K[0-9]+' /etc/default/dropbear 2>/dev/null | head -1)"
    [ -n "$p" ] && TARGET_PORT="$p"
  fi
  ok "upstream SSH 127.0.0.1:$TARGET_PORT"

  step "2/6 Binary dnstt"
  ensure_binary || exit 1

  step "3/6 User + kunci"
  ensure_user || die "gagal membuat user"
  ensure_key || die "gagal membuat kunci"

  step "4/6 Konfigurasi"
  if [ -z "$NS" ]; then
    warn "NS domain belum diisi"
    echo "    Jalankan: bash $0 --ns dns.domainmu.com"
    echo "    (SlowDNS tidak akan melayani SSH sebelum NS diarahkan)"
  fi
  write_env
  ok "env ditulis"
  write_state

  step "5/6 Service"
  write_unit
  systemctl enable "$SERVICE" >/dev/null 2>&1
  systemctl restart "$SERVICE"
  sleep 2
  if systemctl is-active --quiet "$SERVICE"; then
    ok "service jalan"
  else
    err "service gagal — log:"
    journalctl -u "$SERVICE" -n 20 --no-pager | sed 's/^/    /'
    exit 1
  fi

  step "6/6 Firewall"
  open_udp

  echo
  echo "Pubkey : $(cat "$KEY_DIR/server.pub" 2>/dev/null)"
  echo "Domain : ${NS:-(belum diisi)}"
  echo
  do_records
  echo
  echo "Cek status : bash $0 --status"
  echo "Lihat log  : journalctl -u $SERVICE -f"
}

do_disable() {
  need_root
  systemctl disable --now "$SERVICE" >/dev/null 2>&1 || true
  ok "service dimatikan (kunci + config tetap disimpan)"
}

# ------------------------------------------------------------------ main ----
# Port dropbear & domain dipakai di beberapa fungsi
DOMAIN_MAIN=""
TARGET_PORT=109
[ -f /etc/xray/domain ] && DOMAIN_MAIN="$(cat /etc/xray/domain)"
if [ -f /etc/default/dropbear ]; then
  _p="$(grep -oP '^DROPBEAR_PORT=\K[0-9]+' /etc/default/dropbear 2>/dev/null | head -1)"
  [ -n "$_p" ] && TARGET_PORT="$_p"
fi

# Rute Xray: path WS -> inbound lokal (sama seperti wsxd.conf)
XRAY_ROUTES="/vmess=127.0.0.1:20002,/vless=127.0.0.1:20001,/trojan=127.0.0.1:20003,/shadowsocks=127.0.0.1:20004"

load_env
case "$MODE" in
  status)  do_status ;;
  records) do_records ;;
  regen)   do_regen ;;
  disable) do_disable ;;
  install) do_install ;;
esac
