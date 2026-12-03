# HTTPUpgrade + Payload Custom untuk XDTunnel / SukaPedia

Menambahkan jalur HTTPUpgrade dengan payload custom (pola 1FORCR) ke instalasi
XDTunnel yang sudah berjalan, **tanpa mengubah routing nginx yang ada**.

## Kenapa perlu shim

Payload PROXY-mode mengirim dua request di satu koneksi:

```
GET / HTTP/1.1[crlf]Host: chat.sociomile.com[crlf][crlf]        ← decoy
PATCH / HTTP/1.1[crlf]Host: [host][crlf]Upgrade: websocket[crlf][crlf]
[split]HTTP/ 69[crlf][crlf]                                      ← magic
```

Tiga masalah yang harus diselesaikan di sisi server:

1. **Request decoy** harus dibalas supaya klien lanjut ke request kedua.
2. **`PATCH /`** — path root. Di nginx kamu `location /` milik SSH-WS (`:10015`),
   jadi request ini tidak pernah sampai ke Xray kalau dibiarkan.
3. **Magic `HTTP/ 69`** harus dibuang sebelum masuk Xray, yang tidak mengenal
   byte itu.

Shim menyelesaikan ketiganya di satu port, lalu memutuskan tujuan dari **isi
stream**, bukan dari path:

- byte pertama `SSH-` → Dropbear
- selain itu → inbound Xray httpupgrade (shim yang mengirim request upgrade
  baru dengan path yang benar)

## Arsitektur

```
haproxy :443
   └─ nginx :10100  (config lama, tidak diubah)
        └─ location /  →  xd-payload-shim :10007
                              ├─ SSH-…  → dropbear :109
                              └─ lainnya → xray :20013 /vless-upgrade
```

Karena `location /` sudah ada dan mengarah ke `10015`, cukup **satu** perubahan:
arahkan ke `10007`. Semua path lain (`/vless`, `/vmess`, `/trojan`, gRPC) tetap
seperti sekarang.

## Isi paket

| File | Fungsi |
|---|---|
| `xd-payload-shim` | binary shim (linux amd64, statis) |
| `shim_mux.go`, `main_mux.go` | source shim |
| `patch-httpupgrade-payload.sh` | installer otomatis + rollback |
| `xray_payload_shim.go` | versi awal (route per-path, tanpa decoy) — referensi |

## Instalasi

```bash
# 1. salin paket ke VPS
scp -r httpupgrade-payload/ root@VPS:/root/

# 2. jalankan
cd /root/httpupgrade-payload
./patch-httpupgrade-payload.sh
```

Yang dilakukan skrip:

1. Pasang `/usr/local/bin/xd-payload-shim` + unit systemd
2. Pastikan inbound httpupgrade ada di `/etc/xray/config.json`
   (config kamu sudah punya `vless-upgrade :20013`, `vmess-upgrade :20014`,
   `trojan-upgrade :20015` — dilewati kalau sudah ada)
3. Validasi config dengan `xray run -test`, rollback otomatis kalau gagal
4. Restart Xray + shim, lalu verifikasi port

**Belum** mengubah nginx — itu langkah manual di bawah, supaya kamu bisa
memeriksa dulu.

## Ubah routing nginx

Di `/etc/nginx/conf.d/wsxd.conf`, pada server `listen 127.0.0.1:10100`, ubah
`location ~ /` dari `10015` ke `10007`:

```nginx
    location ~ / {
        proxy_pass http://127.0.0.1:10007;      # ← dari 10015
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
```

Lalu `nginx -t && systemctl reload nginx`.

SSH-WS lama tetap jalan — shim yang meneruskannya ke Dropbear, bukan nginx lagi.

## Payload di sisi klien

Sama seperti yang kamu pakai di 1FTunnel:

```
GET / HTTP/1.1[crlf]Host: chat.sociomile.com[crlf][crlf]PATCH / HTTP/1.1[crlf]Host: [host][crlf]Upgrade: websocket[crlf][crlf][split]HTTP/ 69[crlf][crlf]
```

Link Xray-nya:

```
vless://UUID@DOMAIN:443?path=/vless-upgrade&security=tls&type=httpupgrade&host=DOMAIN&sni=DOMAIN#UPGRADE
vmess://…  (net: httpupgrade, path: /vmess-upgrade, port 443, tls)
trojan://PASS@DOMAIN:443?path=/trojan-upgrade&security=tls&type=httpupgrade&sni=DOMAIN#UPGRADE
```

## Konfigurasi shim

`/etc/xd-payload-shim.env`:

| Variabel | Default | Keterangan |
|---|---|---|
| `SHIM_LISTEN` | `127.0.0.1:10007` | listener untuk nginx |
| `SHIM_XRAY` | `127.0.0.1:20013` | inbound Xray tujuan |
| `SHIM_XRAY_PATH` | `/vless-upgrade` | path yang dikirim ke Xray |
| `SHIM_SSH` | `127.0.0.1:109` | Dropbear |
| `SHIM_MAGIC` | `HTTP/ 69\r\n\r\n` | magic payload |
| `SHIM_MAX_CONN` | `2048` | batas koneksi bersamaan |
| `SHIM_MAX_DECOYS` | `3` | jumlah request decoy yang dilewati |
| `SHIM_METHODS` | `GET,PATCH,POST,HEAD` | metode yang diterima |

Ubah magic tanpa rebuild:

```bash
sed -i 's|^SHIM_MAGIC=.*|SHIM_MAGIC=HTTP/ 99\\r\\n\\r\\n|' /etc/xd-payload-shim.env
systemctl restart xd-payload-shim
```

## Hasil uji (dijalankan sungguhan, bukan asumsi)

| Uji | Hasil |
|---|---|
| Magic terbuang, data utuh | LULUS |
| Request decoy dibalas 200, koneksi lanjut | LULUS |
| `PATCH /` dinormalkan, sampai ke Xray | LULUS |
| Xray client asli → nginx → shim → Xray → internet | **HTTP 200, 577 byte** |
| Payload + magic + banner SSH → Dropbear | LULUS (banner diterima) |
| Config Xray hasil patch divalidasi `xray -test` | Configuration OK |
| Path tak dikenal tanpa fallback | 404 |

## Rollback

```bash
./patch-httpupgrade-payload.sh --rollback
```

Menghapus shim + unit, memulihkan `/etc/xray/config.json` dari
`/root/xd-patch-backup/`. Kembalikan `location ~ /` ke `10015` secara manual.

## Catatan

- Xray 26.x menandai HTTPUpgrade sebagai **deprecated** (disarankan pindah ke
  XHTTP). Fungsinya masih ada dan jalan — peringatan ini muncul di log, bukan error.
- Shim memakai satu slot per koneksi; klien non-mux membuka banyak koneksi.
  `SHIM_MAX_CONN=2048` cukup untuk ~20 klien aktif. Naikkan kalau perlu.
- Kalau payload kamu nanti berubah magic-nya, cukup ubah `SHIM_MAGIC`.
