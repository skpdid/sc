#!/usr/bin/env bash
# ============================================================================
#  setup-payload-shim.sh — pasang XD Payload Shim
#
#  Fitur: HTTPUpgrade + payload custom (mode PROXY) + SSH-WS dalam satu
#  listener, meniru cara kerja 1FORCR/1FTunnel.
#
#  Aman dijalankan berulang. Pada VPS yang sudah terpasang, skrip ini:
#    - membackup wsxd.conf
#    - memperbaiki urutan location (upgrade SEBELUM /vless)
#    - memasang binary + service + env
#    - TIDAK me-restart Xray/nginx sampai kamu setuju
#
#  Pakai:
#    bash setup-payload-shim.sh                 # pasang / perbarui
#    bash setup-payload-shim.sh --check         # hanya cek, tanpa ubah
#    bash setup-payload-shim.sh --apply-nginx   # terapkan wsxd.conf + reload
# ============================================================================
set -uo pipefail

HOSTING="${HOSTING:-https://raw.githubusercontent.com/skpdid/sc/main}"
SHIM_BIN=/usr/local/bin/xd-payload-shim
SHIM_ENV=/etc/xd-payload-shim.env
SHIM_UNIT=/etc/systemd/system/xd-payload-shim.service
NGX_CONF=/etc/nginx/conf.d/wsxd.conf
BACKUP=/root/xd-shim-backup

CHECK_ONLY=0
APPLY_NGINX=0
for a in "$@"; do
  case "$a" in
    --check)       CHECK_ONLY=1 ;;
    --apply-nginx) APPLY_NGINX=1 ;;
  esac
done

ok()   { printf '\033[32m  ✓ %s\033[0m\n' "$*"; }
warn() { printf '\033[33m  ! %s\033[0m\n' "$*"; }
err()  { printf '\033[31m  ✗ %s\033[0m\n' "$*"; }
step() { printf '\n\033[1m[%s]\033[0m\n' "$*"; }

need_root() {
  [ "$(id -u)" = 0 ] || { err "jalankan sebagai root"; exit 1; }
}

# ---------------------------------------------------------------- 1. cek ----
step "1/6 Memeriksa sistem"
need_root
[ -f "$NGX_CONF" ] || { err "$NGX_CONF tidak ada — script ini untuk VPS XDTunnel"; exit 1; }
ok "nginx conf ditemukan"

if ! command -v systemctl >/dev/null; then err "systemd tidak ada"; exit 1; fi
ok "systemd tersedia"

if [ "$CHECK_ONLY" = 1 ]; then
  echo
  echo "Mode --check: tidak ada yang diubah."
  [ -x "$SHIM_BIN" ] && ok "shim sudah terpasang" || warn "shim belum terpasang"
  systemctl is-active --quiet xd-payload-shim && ok "service aktif" || warn "service tidak aktif"
  exit 0
fi

# ------------------------------------------------------------- 2. backup ----
step "2/6 Backup konfigurasi"
mkdir -p "$BACKUP"
STAMP=$(date +%Y%m%d-%H%M%S)
cp -a "$NGX_CONF" "$BACKUP/wsxd.conf.$STAMP"
[ -f /etc/xray/config.json ] && cp -a /etc/xray/config.json "$BACKUP/config.json.$STAMP"
[ -f "$SHIM_ENV" ] && cp -a "$SHIM_ENV" "$BACKUP/xd-payload-shim.env.$STAMP"
ok "backup di $BACKUP"

# ------------------------------------------------------------ 3. binary -----
step "3/6 Memasang binary"
if [ -f ./core/xd-payload-shim ]; then
  install -m 755 ./core/xd-payload-shim "$SHIM_BIN"
  ok "dari folder lokal"
else
  if wget -q -O /tmp/xd-payload-shim.new "$HOSTING/core/xd-payload-shim"; then
    install -m 755 /tmp/xd-payload-shim.new "$SHIM_BIN"
    rm -f /tmp/xd-payload-shim.new
    ok "diunduh dari repo"
  else
    err "gagal mengunduh binary"; exit 1
  fi
fi

# --------------------------------------------------------------- 4. env -----
step "4/6 Konfigurasi"
if [ -f "$SHIM_ENV" ]; then
  ok "env sudah ada, dibiarkan (backup tersimpan)"
elif [ -f ./config/xd-payload-shim.env ]; then
  install -m 600 ./config/xd-payload-shim.env "$SHIM_ENV"
  ok "env dari repo"
else
  cat > "$SHIM_ENV" <<'EOF'
SHIM_LISTEN=127.0.0.1:10007
SHIM_ROUTES="/vless-upgrade=127.0.0.1:20013|/vless-upgrade,/vmess-upgrade=127.0.0.1:20014|/vmess-upgrade,/trojan-upgrade=127.0.0.1:20015|/trojan-upgrade"
SHIM_XRAY=127.0.0.1:20013
SHIM_XRAY_PATH=/vless-upgrade
SHIM_SSH=127.0.0.1:10015
SHIM_SSH_MODE=ws
SHIM_MAGIC=HTTP/ 69\\r\\n\\r\\n
SHIM_MAX_CONN=2048
SHIM_MAX_DECOYS=3
SHIM_METHODS=GET,PATCH,POST,HEAD
EOF
  chmod 600 "$SHIM_ENV"
  ok "env dibuat"
fi

# ------------------------------------------------------------- 5. unit ------
step "5/6 Service"
if [ -f ./service/xd-payload-shim.service ]; then
  install -m 644 ./service/xd-payload-shim.service "$SHIM_UNIT"
else
  cat > "$SHIM_UNIT" <<'EOF'
[Unit]
Description=XD Payload Shim (HTTPUpgrade + payload custom + SSH-WS)
After=network.target xray.service dropbear.service
Wants=xray.service

[Service]
Type=simple
EnvironmentFile=/etc/xd-payload-shim.env
ExecStart=/usr/local/bin/xd-payload-shim
Restart=always
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
fi
systemctl daemon-reload
systemctl enable xd-payload-shim >/dev/null 2>&1
systemctl restart xd-payload-shim
sleep 1.5
if systemctl is-active --quiet xd-payload-shim; then
  ok "service jalan"
else
  err "service gagal — cek: journalctl -u xd-payload-shim -n 30"
  exit 1
fi

# ------------------------------------------------------------ 6. nginx ------
step "6/6 Routing nginx"

# Perbaiki urutan: blok *-upgrade harus di atas "location ~ /vless".
fix_order() {
  python3 - "$NGX_CONF" <<'PY'
import re, sys

path = sys.argv[1]
src = open(path).read()

UPGRADE = """    # ---- HTTPUpgrade + payload custom (xd-payload-shim :10007) ----
    # WAJIB di atas "location ~ /vless|vmess|trojan|shadowsocks": nginx memakai
    # regex pertama yang cocok, dan "/vless" juga cocok untuk "/vless-upgrade".
    location ~ ^/vless-upgrade$ {
        proxy_pass http://127.0.0.1:10007;
        proxy_http_version 1.1;
        proxy_redirect off;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }

    location ~ ^/vmess-upgrade$ {
        proxy_pass http://127.0.0.1:10007;
        proxy_http_version 1.1;
        proxy_redirect off;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }

    location ~ ^/trojan-upgrade$ {
        proxy_pass http://127.0.0.1:10007;
        proxy_http_version 1.1;
        proxy_redirect off;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        proxy_buffering off;
    }

"""

changed = False

for p in ("/vless-upgrade", "/vmess-upgrade", "/trojan-upgrade", "/shadowsocks-upgrade"):
    pat = re.compile(r"[ \t]*location\s+~?\s*\^?\s*" + re.escape(p) + r"\$?\s*\{[^{}]*?\}", re.S)
    src, n = pat.subn("", src)
    if n:
        changed = True

marker = "    location ~ /vless {"
idx = src.find(marker)
if idx == -1:
    print("PERINGATAN: 'location ~ /vless' tidak ditemukan")
    sys.exit(2)
src = src[:idx] + UPGRADE + src[idx:]
changed = True

if "location ~ / {\n        proxy_pass http://127.0.0.1:10015;" in src:
    src = src.replace(
        "    location ~ / {\n        proxy_pass http://127.0.0.1:10015;",
        "    # Catch-all: shim memutuskan SSH atau Xray dari isi stream.\n"
        "    # Payload PROXY-mode mengirim \"PATCH /\" ke path ini.\n"
        "    location ~ / {\n        proxy_pass http://127.0.0.1:10007;",
    )
    changed = True

if changed:
    open(path, "w").write(src)
    print("diperbarui")
else:
    print("sudah benar")
PY
}

# Deteksi apakah routing sudah benar
if grep -q "127.0.0.1:10007" "$NGX_CONF" 2>/dev/null; then
  ok "routing sudah mengarah ke shim"
else
  warn "routing BELUM mengarah ke shim"
  if [ "$APPLY_NGINX" = 1 ]; then
    fix_order
    # Selalu uji dulu; kalau gagal, kembalikan dan tampilkan sebab aslinya.
    if nginx -t 2>"$BACKUP/nginx-t.log"; then
      systemctl reload nginx && ok "nginx di-reload"
    else
      err "nginx -t gagal — wsxd.conf dikembalikan"
      cp -a "$BACKUP/wsxd.conf.$STAMP" "$NGX_CONF"
      echo
      echo "  Sebab (bisa jadi bukan soal shim, mis. sertifikat hilang):"
      sed 's/^/    /' "$BACKUP/nginx-t.log" | tail -5
      echo
      echo "  Setelah masalah itu beres, jalankan lagi: bash $0 --apply-nginx"
    fi
  else
    echo
    echo "  Jalankan ulang dengan --apply-nginx untuk menerapkannya:"
    echo "      bash $0 --apply-nginx"
    echo
    echo "  Atau edit manual $NGX_CONF:"
    echo "    - pindahkan blok 'location ~ /xxx-upgrade' ke ATAS 'location ~ /vless'"
    echo "    - ubah proxy_pass-nya ke http://127.0.0.1:10007"
    echo "    - ubah 'location ~ /' dari 10015 menjadi 10007"
  fi
fi

# ------------------------------------------------------------- ringkasan ----
echo
printf '\033[1mRingkasan\033[0m\n'
echo "  binary   : $SHIM_BIN"
echo "  env      : $SHIM_ENV"
echo "  service  : xd-payload-shim ($(systemctl is-active xd-payload-shim 2>/dev/null || echo tidak-aktif))"
echo "  listener : $(grep -oP 'SHIM_LISTEN=\K.*' "$SHIM_ENV" 2>/dev/null || echo 127.0.0.1:10007)"
echo "  backup   : $BACKUP"
echo
echo "  Uji cepat:"
echo "    curl -s -o /dev/null -w '%{http_code}\\n' -H 'Upgrade: websocket' \\"
echo "         -H 'Connection: Upgrade' http://127.0.0.1:10007/vless-upgrade"
echo "    journalctl -u xd-payload-shim -f"
