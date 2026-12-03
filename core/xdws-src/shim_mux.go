// shim_mux.go — mode mux untuk satu port.
//
// Menangani tiga hal sekaligus di satu listener, supaya payload 1FTunnel
// PROXY-mode (decoy + PATCH / + magic) maupun klien Xray httpupgrade biasa
// sama-sama jalan tanpa mengubah routing nginx:
//
//  1. Request decoy (GET / tanpa upgrade)  → dibalas 200, koneksi diteruskan
//  2. Request upgrade (path apa pun)       → shim menjawab 101 sendiri
//  3. Setelah 101: buang magic, lalu lihat byte pertama
//       - "SSH-..."  → dial Dropbear
//       - selain itu → dial inbound Xray httpupgrade (kirim upgrade baru)
package main

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	muxHeaderLimit = 64 * 1024
	muxHandshake   = 8 * time.Second
	muxPeekLimit   = 16 * 1024
)

var muxRejected int64

// muxRoute — tujuan untuk satu path tertentu.
type muxRoute struct {
	addr string
	path string
}

type muxConfig struct {
	listen   string
	routes   map[string]muxRoute
	xrayAddr string
	xrayPath string
	sshAddr  string
	magic    []byte
	maxConns int
	maxDecoy int
	methods  map[string]bool
	// reply101 — banner yang dikirim ke klien setelah upgrade. Dapat diubah
	// supaya klien lama yang mengharapkan banner XDTunnel tetap senang.
	reply101 string
	// sshMode: "ws" = teruskan ke binary ws (10015) supaya logging & kontrol
	// IP tetap jalan; "raw" = langsung ke Dropbear.
	sshMode string
}

func muxEnv(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func muxUnescape(s string) []byte {
	out := make([]byte, 0, len(s))
	for i := 0; i < len(s); i++ {
		if s[i] != '\\' || i+1 >= len(s) {
			out = append(out, s[i])
			continue
		}
		i++
		switch s[i] {
		case 'r':
			out = append(out, '\r')
		case 'n':
			out = append(out, '\n')
		case 't':
			out = append(out, '\t')
		case '0':
			out = append(out, 0)
		case '\\':
			out = append(out, '\\')
		case 'x':
			if i+2 < len(s) {
				if b, err := strconv.ParseUint(s[i+1:i+3], 16, 8); err == nil {
					out = append(out, byte(b))
					i += 2
					continue
				}
			}
			out = append(out, 'x')
		default:
			out = append(out, '\\', s[i])
		}
	}
	return out
}

func muxLoadConfig() muxConfig {
	cfg := muxConfig{
		listen:   muxEnv("SHIM_LISTEN", "127.0.0.1:10007"),
		xrayAddr: muxEnv("SHIM_XRAY", "127.0.0.1:20014"),
		xrayPath: muxEnv("SHIM_XRAY_PATH", "/upvmess"),
		sshAddr:  muxEnv("SHIM_SSH", "127.0.0.1:109"),
		magic:    muxUnescape(muxEnv("SHIM_MAGIC", `HTTP/ 69\r\n\r\n`)),
		maxConns: 2048,
		maxDecoy: 3,
		methods:  map[string]bool{},
	}
	// SHIM_ROUTES="path=host:port|upstreampath,path2=..."
	// Dipakai supaya satu listener bisa melayani beberapa inbound sekaligus.
	cfg.routes = map[string]muxRoute{}
	for _, item := range strings.Split(muxEnv("SHIM_ROUTES", ""), ",") {
		item = strings.TrimSpace(item)
		if item == "" {
			continue
		}
		kv := strings.SplitN(item, "=", 2)
		if len(kv) != 2 {
			continue
		}
		key := strings.TrimSpace(kv[0])
		if !strings.HasPrefix(key, "/") {
			key = "/" + key
		}
		spec := strings.SplitN(strings.TrimSpace(kv[1]), "|", 2)
		route := muxRoute{addr: strings.TrimSpace(spec[0]), path: key}
		if len(spec) == 2 && strings.TrimSpace(spec[1]) != "" {
			route.path = strings.TrimSpace(spec[1])
		}
		cfg.routes[key] = route
	}

	for _, m := range strings.Split(muxEnv("SHIM_METHODS", "GET,PATCH,POST,HEAD"), ",") {
		if m = strings.ToUpper(strings.TrimSpace(m)); m != "" {
			cfg.methods[m] = true
		}
	}
	if n, err := strconv.Atoi(muxEnv("SHIM_MAX_CONN", "2048")); err == nil && n > 0 {
		cfg.maxConns = n
	}
	cfg.sshMode = strings.ToLower(muxEnv("SHIM_SSH_MODE", "ws"))
	cfg.reply101 = muxEnv("SHIM_101",
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
	// Terima \r\n literal dari env
	cfg.reply101 = string(muxUnescape(strings.ReplaceAll(cfg.reply101, "\n", "\\n")))

	if n, err := strconv.Atoi(muxEnv("SHIM_MAX_DECOYS", "3")); err == nil && n >= 0 {
		cfg.maxDecoy = n
	}
	return cfg
}

func muxReadHeaders(r *bufio.Reader) ([]byte, error) {
	var h []byte
	for {
		part, err := r.ReadSlice('\n')
		if len(h)+len(part) > muxHeaderLimit {
			return nil, fmt.Errorf("header terlalu besar")
		}
		h = append(h, part...)
		if bytes.HasSuffix(h, []byte("\r\n\r\n")) {
			return h, nil
		}
		if err != nil && err != bufio.ErrBufferFull {
			return nil, err
		}
	}
}

func muxToken(v, tok string) bool {
	for _, item := range strings.Split(v, ",") {
		if strings.EqualFold(strings.TrimSpace(item), tok) {
			return true
		}
	}
	return false
}

// muxIsUpgrade — apakah request ini meminta upgrade (bukan decoy).
func muxIsUpgrade(req *http.Request) bool {
	return muxToken(req.Header.Get("Connection"), "upgrade") &&
		strings.EqualFold(req.Header.Get("Upgrade"), "websocket")
}

// muxStripMagic membuang tepat satu magic. Tidak cocok penuh = data biasa.
func muxStripMagic(r *bufio.Reader, magic []byte) ([]byte, error) {
	if len(magic) == 0 {
		return nil, nil
	}
	pre := make([]byte, 0, len(magic))
	for i := 0; i < len(magic); i++ {
		b, err := r.ReadByte()
		if err == io.EOF {
			return pre, nil
		}
		if err != nil {
			return nil, err
		}
		pre = append(pre, b)
		if b != magic[i] {
			return pre, nil
		}
	}
	return nil, nil
}

// muxSkipTextJunk membuang teks HTTP sisa setelah magic (mis. "HTTP/ 200 OK",
// potongan "PAT") sampai identitas SSH muncul atau byte biner ditemukan.
func muxSkipTextJunk(r *bufio.Reader, pend []byte) []byte {
	for len(pend) < muxPeekLimit {
		if i := bytes.Index(pend, []byte("SSH-")); i >= 0 {
			return pend[i:]
		}
		if !muxIsText(pend) {
			return pend
		}
		b, err := r.ReadByte()
		if err != nil {
			return pend
		}
		pend = append(pend, b)
	}
	return pend
}

// muxPeek membaca sampai n byte (atau sampai timeout singkat) tanpa
// menghilangkan data — hasilnya ikut dikirim ke upstream.
// muxIsHTTPStart melaporkan apakah byte awal terlihat seperti awal request
// HTTP ("GET ", "POST", "HEAD", ...).
func muxIsHTTPStart(b []byte) bool {
	if len(b) < 3 {
		return false
	}
	switch {
	case bytes.HasPrefix(b, []byte("GET ")),
		bytes.HasPrefix(b, []byte("POST")),
		bytes.HasPrefix(b, []byte("PUT ")),
		bytes.HasPrefix(b, []byte("HEAD")),
		bytes.HasPrefix(b, []byte("PATC")),
		bytes.HasPrefix(b, []byte("DELE")),
		bytes.HasPrefix(b, []byte("OPTI")):
		return true
	}
	return false
}

func muxPeek(r *bufio.Reader, n int) []byte {
	buf := make([]byte, 0, n)
	for len(buf) < n {
		b, err := r.ReadByte()
		if err != nil {
			break
		}
		buf = append(buf, b)
		if bytes.HasPrefix(buf, []byte("SSH-")) && len(buf) >= 8 {
			break
		}
		if len(buf) >= 4 && !bytes.HasPrefix([]byte("SSH-"), buf) {
			break
		}
	}
	return buf
}

func muxIsText(b []byte) bool {
	for _, c := range b {
		if c == '\r' || c == '\n' || c == '\t' || (c >= 0x20 && c < 0x7f) {
			continue
		}
		return false
	}
	return true
}

func muxCloseWrite(c net.Conn) {
	if tcp, ok := c.(*net.TCPConn); ok {
		_ = tcp.CloseWrite()
	}
}

// muxDialXray membuka koneksi ke inbound Xray dan mengirim request upgrade
// baru (klien asli tidak perlu tahu path yang benar).
func muxDialXray(cfg muxConfig, addr, path, host string) (net.Conn, error) {
	c, err := net.DialTimeout("tcp", addr, muxHandshake)
	if err != nil {
		return nil, err
	}
	req := &http.Request{
		Method: "GET",
		URL:    &url.URL{Path: path},
		Host:   host,
		Header: http.Header{
			"Connection": []string{"Upgrade"},
			"Upgrade":    []string{"websocket"},
			"User-Agent": nil,
		},
	}
	if err := req.Write(c); err != nil {
		c.Close()
		return nil, err
	}
	_ = c.SetDeadline(time.Now().Add(muxHandshake))
	br := bufio.NewReader(c)
	hdr, err := muxReadHeaders(br)
	if err != nil {
		c.Close()
		return nil, err
	}
	resp, err := http.ReadResponse(bufio.NewReader(bytes.NewReader(hdr)), req)
	if err != nil {
		c.Close()
		return nil, err
	}
	if resp.StatusCode != http.StatusSwitchingProtocols {
		c.Close()
		return nil, fmt.Errorf("xray menolak: %s", resp.Status)
	}
	_ = c.SetDeadline(time.Time{})
	// Data yang sudah ter-buffer di reader ikut dibawa.
	if n := br.Buffered(); n > 0 {
		rest := make([]byte, n)
		if _, err := io.ReadFull(br, rest); err == nil {
			return &muxPrefixedConn{Conn: c, pre: rest}, nil
		}
	}
	return c, nil
}

type muxPrefixedConn struct {
	net.Conn
	pre  []byte
	once sync.Once
}

func (c *muxPrefixedConn) Read(p []byte) (int, error) {
	var n int
	c.once.Do(func() {
		n = copy(p, c.pre)
		c.pre = c.pre[n:]
	})
	if n > 0 {
		return n, nil
	}
	return c.Conn.Read(p)
}

// muxPipe menyambung dua arah. Arah upload WAJIB membaca dari bufio.Reader,
// karena byte pertama payload biasanya sudah terlanjur masuk buffer saat
// header dibaca — kalau dibaca dari socket mentah, byte itu hilang dan Xray
// hanya menerima firstLen = 1.
// muxDialSSH meneruskan ke backend SSH. Mode "ws" memakai binary ws yang
// sudah ada (menjaga logging, X-Real-IP, dan kontrol kuota), mode "raw"
// menyambung langsung ke Dropbear.
func muxDialSSH(cfg muxConfig, clientIP, host string) (net.Conn, error) {
	c, err := net.DialTimeout("tcp", cfg.sshAddr, muxHandshake)
	if err != nil {
		return nil, err
	}
	if cfg.sshMode != "ws" {
		return c, nil
	}
	// Binary ws mengharapkan request HTTP dengan X-Real-Host / X-Real-IP.
	req := &http.Request{
		Method: "GET",
		URL:    &url.URL{Path: "/"},
		Host:   host,
		Header: http.Header{
			"Connection":  []string{"Upgrade"},
			"Upgrade":     []string{"websocket"},
			"X-Real-Host": []string{"127.0.0.1:109"},
			"User-Agent":  nil,
		},
	}
	if clientIP != "" {
		req.Header.Set("X-Real-IP", clientIP)
	}
	if err := req.Write(c); err != nil {
		c.Close()
		return nil, err
	}
	_ = c.SetDeadline(time.Now().Add(muxHandshake))
	br := bufio.NewReader(c)
	hdr, err := muxReadHeaders(br)
	if err != nil {
		c.Close()
		return nil, err
	}
	resp, err := http.ReadResponse(bufio.NewReader(bytes.NewReader(hdr)), req)
	if err != nil {
		c.Close()
		return nil, err
	}
	// ws membalas 101 dengan banner kustom; status bisa 101 atau 200.
	if resp.StatusCode != http.StatusSwitchingProtocols && resp.StatusCode != http.StatusOK {
		c.Close()
		return nil, fmt.Errorf("ws menolak: %s", resp.Status)
	}
	_ = c.SetDeadline(time.Time{})
	if n := br.Buffered(); n > 0 {
		rest := make([]byte, n)
		if _, err := io.ReadFull(br, rest); err == nil {
			return &muxPrefixedConn{Conn: c, pre: rest}, nil
		}
	}
	return c, nil
}

func muxPipe(down net.Conn, downReader *bufio.Reader, up net.Conn) {
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_, _ = io.Copy(up, downReader)
		muxCloseWrite(up)
	}()
	go func() {
		defer wg.Done()
		_, _ = io.Copy(down, up)
		muxCloseWrite(down)
	}()
	wg.Wait()
	down.Close()
	up.Close()
}

func muxHandle(down net.Conn, cfg muxConfig) {
	defer down.Close()
	_ = down.SetDeadline(time.Now().Add(muxHandshake))
	r := bufio.NewReader(down)

	// 1. lewati request decoy
	var req *http.Request
	for i := 0; i <= cfg.maxDecoy; i++ {
		hdr, err := muxReadHeaders(r)
		if err != nil {
			return
		}
		req, err = http.ReadRequest(bufio.NewReader(bytes.NewReader(hdr)))
		if err != nil {
			return
		}
		if muxIsUpgrade(req) {
			break
		}
		// decoy: balas seperti web server, jangan tutup
		if _, err := io.WriteString(down,
			"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n"+
				"Content-Length: 0\r\nConnection: keep-alive\r\n\r\n"); err != nil {
			return
		}
		req = nil
	}
	if req == nil {
		_, _ = io.WriteString(down, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		return
	}
	if !cfg.methods[strings.ToUpper(req.Method)] {
		_, _ = io.WriteString(down, "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
		return
	}

	// 2. jawab 101 sendiri
	if _, err := io.WriteString(down, cfg.reply101); err != nil {
		return
	}
	_ = down.SetDeadline(time.Time{})

	// 3. buang magic + sisa teks HTTP
	pre, err := muxStripMagic(r, cfg.magic)
	if err != nil && err != io.EOF {
		return
	}
	if len(pre) > 0 && muxIsText(pre) {
		pre = muxSkipTextJunk(r, pre)
	}

	// 3b. Setelah magic, klien Xray httpupgrade mengirim request ASLI-nya
	// sendiri ("GET /path HTTP/1.1 ..."). Header itu harus dibuang: kita sudah
	// mengirim 101 dan akan menyusun request baru ke Xray. Path-nya dipakai
	// sebagai petunjuk routing.
	if len(pre) == 0 {
		_ = down.SetReadDeadline(time.Now().Add(2 * time.Second))
		pre = muxPeek(r, 4)
		_ = down.SetReadDeadline(time.Time{})
	}
	if muxIsHTTPStart(pre) {
		hdr, herr := muxReadHeaders(r)
		if herr == nil {
			if inner, perr := http.ReadRequest(bufio.NewReader(bytes.NewReader(hdr))); perr == nil {
				// Path dari klien asli menang atas path payload kamuflase.
				if inner.URL.Path != "" && inner.URL.Path != "/" {
					req.URL.Path = inner.URL.Path
				}
				if inner.Host != "" {
					req.Host = inner.Host
				}
				if v := inner.Header.Get("X-Forwarded-For"); v != "" {
					req.Header.Set("X-Forwarded-For", v)
				}
			}
		}
		pre = nil
	}

	// Byte berikutnya menentukan tujuan (SSH vs Xray).
	if len(pre) == 0 {
		_ = down.SetReadDeadline(time.Now().Add(2 * time.Second))
		pre = muxPeek(r, 32)
		_ = down.SetReadDeadline(time.Time{})
	}

	// 4. tentukan tujuan: isi stream dulu, lalu path sebagai petunjuk
	route, hasRoute := cfg.routes[req.URL.Path]
	var up net.Conn
	switch {
	case bytes.HasPrefix(pre, []byte("SSH-")):
		up, err = muxDialSSH(cfg, req.Header.Get("X-Forwarded-For"), req.Host)
	case hasRoute:
		up, err = muxDialXray(cfg, route.addr, route.path, req.Host)
	default:
		up, err = muxDialXray(cfg, cfg.xrayAddr, cfg.xrayPath, req.Host)
	}
	if err != nil {
		log.Printf("dial gagal: %v", err)
		return
	}
	if len(pre) > 0 {
		if _, err := up.Write(pre); err != nil {
			up.Close()
			return
		}
	}
	muxPipe(down, r, up)
}

func muxServe(cfg muxConfig) error {
	ln, err := net.Listen("tcp", cfg.listen)
	if err != nil {
		return err
	}
	defer ln.Close()
	keys := make([]string, 0, len(cfg.routes))
	for k := range cfg.routes {
		keys = append(keys, k)
	}
	log.Printf("mux di %s | routes=%s | default=%s%s | ssh=%s | magic=%q | max=%d",
		cfg.listen, strings.Join(keys, ","), cfg.xrayAddr, cfg.xrayPath,
		cfg.sshAddr, cfg.magic, cfg.maxConns)
	slots := make(chan struct{}, cfg.maxConns)
	for {
		c, err := ln.Accept()
		if err != nil {
			return err
		}
		select {
		case slots <- struct{}{}:
			if tcp, ok := c.(*net.TCPConn); ok {
				_ = tcp.SetNoDelay(true)
				_ = tcp.SetKeepAlive(true)
				_ = tcp.SetKeepAlivePeriod(30 * time.Second)
			}
			go func() { defer func() { <-slots }(); muxHandle(c, cfg) }()
		default:
			c.Close()
			if n := atomic.AddInt64(&muxRejected, 1); n == 1 || n%100 == 0 {
				log.Printf("slot penuh: %d ditolak", n)
			}
		}
	}
}
