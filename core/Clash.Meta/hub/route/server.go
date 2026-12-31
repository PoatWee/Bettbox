package route

import (
	"bytes"
	"context"
	"fmt"
	"crypto/subtle"
	"encoding/json"
	"net"
	stdhttp "net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"runtime/debug"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/common/utils"
	"github.com/metacubex/mihomo/component/ca"
	"github.com/metacubex/mihomo/component/ech"
	C "github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/ntp"
	"github.com/metacubex/mihomo/tunnel/statistic"

	"github.com/metacubex/chi"
	"github.com/metacubex/chi/cors"
	"github.com/metacubex/chi/middleware"
	"github.com/metacubex/chi/render"
	"github.com/metacubex/http"
	"github.com/metacubex/tls"
)

var (
	uiPath = ""

	httpServer *http.Server
	tlsServer  *http.Server
	unixServer *http.Server
	pipeServer *http.Server

	// serverMu 串行化外部控制器重建：ApplyConfig 可被连续调用
	// （启动/重启内核/切配置），旧实现每次 go start() 并发抢绑同一端口，
	// 后到者报 address already in use。监听器显式持有，关闭后才重绑。
	serverMu       sync.Mutex
	httpListener   net.Listener
	tlsListener    net.Listener
	unixListener   net.Listener
	pipeListener   net.Listener
	currentCfgKey  string
	lastCfg        *Config
	retryGen       int
	// v18: 主进程面板反向代理（9090 -> 扩展核心 19090）
	proxyListener net.Listener
	proxyServer   *stdhttp.Server
	proxyKey      string

	embedMode = false
)

func SetEmbedMode(embed bool) {
	embedMode = embed
}

type Traffic struct {
	Up        int64 `json:"up"`
	Down      int64 `json:"down"`
	UpTotal   int64 `json:"upTotal"`
	DownTotal int64 `json:"downTotal"`
}

type Memory struct {
	Inuse   uint64 `json:"inuse"`
	OSLimit uint64 `json:"oslimit"` // maybe we need it in the future
}

type Config struct {
	Addr           string
	TLSAddr        string
	UnixAddr       string
	PipeAddr       string
	RoutingMark    int
	Secret         string
	Certificate    string
	PrivateKey     string
	ClientAuthType string
	ClientAuthCert string
	EchKey         string
	DohServer      string
	IsDebug        bool
	Cors           Cors
}

type Cors struct {
	AllowOrigins        []string
	AllowPrivateNetwork bool
}

func (c Cors) Apply(r chi.Router) {
	r.Use(cors.New(cors.Options{
		AllowedOrigins:      c.AllowOrigins,
		AllowedMethods:      []string{"GET", "POST", "PUT", "PATCH", "DELETE"},
		AllowedHeaders:      []string{"Content-Type", "Authorization"},
		AllowPrivateNetwork: c.AllowPrivateNetwork,
		MaxAge:              300,
	}).Handler)
}

// stopProxyLocked 关闭面板反向代理，调用方须持有 serverMu。
func stopProxyLocked() {
	if proxyListener != nil {
		_ = proxyListener.Close()
		proxyListener = nil
	}
	if proxyServer != nil {
		_ = proxyServer.Close()
		proxyServer = nil
	}
	proxyKey = ""
}

// StartProxyServer v18: 主进程在配置的控制器地址上反向代理到扩展核心
// 错开的控制器端口（+10000）。v16/v17 让出端口靠扩展抢绑接管真机仍不通，
// 且无日志无法区分抢绑失败/扩展沙箱禁监听；错开端口+代理后两边监听互不
// 争抢，面板（含 /ui 与 WebSocket）经主进程转发到真数据面。
func StartProxyServer(addr string, targetPort int) {
	serverMu.Lock()
	defer serverMu.Unlock()
	if addr == "" || targetPort <= 0 {
		return
	}
	key := fmt.Sprintf("%s->%d", addr, targetPort)
	if key == proxyKey && proxyListener != nil {
		return
	}
	// 先关本地空控制器与旧代理，再绑代理监听
	retryGen++
	currentCfgKey = ""
	lastCfg = nil
	for _, l := range []net.Listener{httpListener, tlsListener, unixListener, pipeListener} {
		if l != nil {
			_ = l.Close()
		}
	}
	httpListener, tlsListener, unixListener, pipeListener = nil, nil, nil, nil
	for _, srv := range []*http.Server{httpServer, tlsServer, unixServer, pipeServer} {
		if srv != nil {
			_ = srv.Close()
		}
	}
	httpServer, tlsServer, unixServer, pipeServer = nil, nil, nil, nil
	stopProxyLocked()
	target := &url.URL{Scheme: "http", Host: fmt.Sprintf("127.0.0.1:%d", targetPort)}
	proxy := httputil.NewSingleHostReverseProxy(target)
	proxy.ErrorHandler = func(w stdhttp.ResponseWriter, r *stdhttp.Request, err error) {
		log.Warnln("v18 panel proxy error %s %s: %s", r.Method, r.URL.Path, err)
		w.WriteHeader(stdhttp.StatusBadGateway)
		_, _ = w.Write([]byte("extension controller unavailable"))
	}
	lc := inbound.NewListenConfig()
	l, err := listenWithRetry(lc, "tcp", addr)
	if err != nil {
		log.Errorln("v18 panel proxy listen error %s: %s", addr, err)
		return
	}
	srv := &stdhttp.Server{Handler: proxy}
	proxyListener = l
	proxyServer = srv
	proxyKey = key
	log.Infoln("v18 panel proxy listening at %s -> %s", addr, target.Host)
	go func() {
		_ = srv.Serve(l)
		serverMu.Lock()
		if proxyListener == l {
			proxyListener = nil
			proxyServer = nil
			proxyKey = ""
		}
		serverMu.Unlock()
	}()
}

func ReCreateServer(cfg *Config) {
	// v17: 同步执行。异步时 setupConfig 的 ReCreate 与让出端口的 StopServer
	// 顺序不保证，主进程可能在 Stop 后又抢绑空控制器。
	func() {
		serverMu.Lock()
		defer serverMu.Unlock()
		key := fmt.Sprintf("%#v", *cfg)
		if key == currentCfgKey && (cfg.Addr == "" || httpListener != nil) {
			return
		}
		currentCfgKey = key
		lastCfg = cfg
		retryGen++
		stopProxyLocked()
		start(cfg)
		startTLS(cfg)
		startUnix(cfg)
		if inbound.SupportNamedPipe {
			startPipe(cfg)
		}
	}()
}

// StopServer 关闭全部外部控制器监听并取消自愈重试。
// v16: 鸿蒙双进程（主界面本地核心 + VPN 扩展核心）同绑一个控制器端口，
// 先绑的主进程核心没有 TUN 连接，面板打到它就看不到连接。VPN 通后主进程
// 调 StopServer 让出端口，扩展进程靠自愈重试接管，面板后端才是真数据面。
func StopServer() {
	func() {
		serverMu.Lock()
		defer serverMu.Unlock()
		retryGen++
		currentCfgKey = ""
		lastCfg = nil
		for _, l := range []net.Listener{httpListener, tlsListener, unixListener, pipeListener} {
			if l != nil {
				_ = l.Close()
			}
		}
		httpListener, tlsListener, unixListener, pipeListener = nil, nil, nil, nil
		for _, srv := range []*http.Server{httpServer, tlsServer, unixServer, pipeServer} {
			if srv != nil {
				_ = srv.Close()
			}
		}
		httpServer, tlsServer, unixServer, pipeServer = nil, nil, nil, nil
		stopProxyLocked()
		log.Infoln("External controller stopped (yielded to extension kernel)")
	}()
}

// listenWithRetry 旧监听器关闭后端口释放可能滞后，短暂重试避免误报占用
func listenWithRetry(lc *inbound.ListenConfig, network, addr string) (net.Listener, error) {
	var err error
	for i := 0; i < 20; i++ {
		var l net.Listener
		l, err = lc.Listen(context.Background(), network, addr)
		if err == nil {
			return l, nil
		}
		if !strings.Contains(err.Error(), "address already in use") {
			return nil, err
		}
		time.Sleep(100 * time.Millisecond)
	}
	return nil, err
}

func SetUIPath(path string) {
	uiPath = C.Path.Resolve(path)
}

func router(isDebug bool, secret string, dohServer string, cors Cors) *chi.Mux {
	r := chi.NewRouter()
	cors.Apply(r)
	if isDebug {
		r.Mount("/debug", func() http.Handler {
			r := chi.NewRouter()
			r.Put("/gc", func(w http.ResponseWriter, r *http.Request) {
				debug.FreeOSMemory()
			})
			handler := middleware.Profiler
			r.Mount("/", handler())
			return r
		}())
	}
	r.Group(func(r chi.Router) {
		if secret != "" {
			r.Use(authentication(secret))
		}
		r.Get("/", hello)
		r.Get("/logs", getLogs)
		r.Get("/traffic", traffic)
		r.Get("/memory", memory)
		r.Get("/version", version)
		r.Mount("/configs", configRouter())
		r.Mount("/proxies", proxyRouter())
		r.Mount("/group", groupRouter())
		r.Mount("/rules", ruleRouter())
		r.Mount("/connections", connectionRouter())
		r.Mount("/providers/proxies", proxyProviderRouter())
		r.Mount("/providers/rules", ruleProviderRouter())
		r.Mount("/cache", cacheRouter())
		r.Mount("/dns", dnsRouter())
		r.Mount("/storage", storageRouter())
		if !embedMode { // disallow restart in embed mode
			r.Mount("/restart", restartRouter())
		}
		r.Mount("/upgrade", upgradeRouter())
		addExternalRouters(r)

	})

	if uiPath != "" {
		r.Group(func(r chi.Router) {
			fs := http.StripPrefix("/ui", http.FileServer(http.Dir(uiPath)))
			r.Get("/ui", http.RedirectHandler("/ui/", http.StatusTemporaryRedirect).ServeHTTP)
			r.Get("/ui/*", func(w http.ResponseWriter, r *http.Request) {
				fs.ServeHTTP(w, r)
			})
		})
	}
	if len(dohServer) > 0 && dohServer[0] == '/' {
		r.Mount(dohServer, dohRouter())
	}

	return r
}

func start(cfg *Config) {
	// first stop existing server
	if httpListener != nil {
		_ = httpListener.Close()
		httpListener = nil
	}
	if httpServer != nil {
		_ = httpServer.Close()
		httpServer = nil
	}

	// handle addr
	if len(cfg.Addr) > 0 {
		lc := inbound.NewListenConfig()
		lc.SetRouteMark(cfg.RoutingMark)
		l, err := listenWithRetry(lc, "tcp", cfg.Addr)
		if err != nil {
			currentCfgKey = ""
			if strings.Contains(err.Error(), "address already in use") {
				// 双进程抢绑属预期，靠下方自愈重试接管，不弹 Error
				log.Warnln("External controller port busy, will retry: %s", err)
			} else {
				log.Errorln("External controller listen error: %s", err)
			}
			// v15: 双进程抢绑时扩展先失败，主界面划掉后端口释放，
			// 必须自愈重绑，否则面板后端永久连不上。
			gen := retryGen
			go func() {
				for i := 0; ; i++ {
					// v17: 不限次重试，主进程可能长时间持有端口
					time.Sleep(2 * time.Second)
					serverMu.Lock()
					if gen != retryGen || httpListener != nil || lastCfg == nil || lastCfg.Addr == "" {
						serverMu.Unlock()
						return
					}
					start(lastCfg)
					ok := httpListener != nil
					serverMu.Unlock()
					if ok {
						log.Infoln("External controller rebound after retry")
						return
					}
				}
			}()
			return
		}
		log.Infoln("RESTful API listening at: %s", l.Addr().String())

		server := &http.Server{
			Handler: router(cfg.IsDebug, cfg.Secret, cfg.DohServer, cfg.Cors),
		}
		httpServer = server
		httpListener = l
		go func() {
			_ = server.Serve(l)
			serverMu.Lock()
			if httpListener == l {
				httpListener = nil
				httpServer = nil
				currentCfgKey = ""
			}
			serverMu.Unlock()
		}()
	}
}

func startTLS(cfg *Config) {
	// first stop existing server
	if tlsListener != nil {
		_ = tlsListener.Close()
		tlsListener = nil
	}
	if tlsServer != nil {
		_ = tlsServer.Close()
		tlsServer = nil
	}

	// handle tlsAddr
	if len(cfg.TLSAddr) > 0 {
		certLoader, err := ca.NewTLSKeyPairLoader(cfg.Certificate, cfg.PrivateKey)
		if err != nil {
			log.Errorln("External controller tls listen error: %s", err)
			return
		}

		lc := inbound.NewListenConfig()
		lc.SetRouteMark(cfg.RoutingMark)
		l, err := listenWithRetry(lc, "tcp", cfg.TLSAddr)
		if err != nil {
			log.Errorln("External controller tls listen error: %s", err)
			return
		}

		log.Infoln("RESTful API tls listening at: %s", l.Addr().String())
		tlsConfig := &tls.Config{Time: ntp.Now}
		tlsConfig.NextProtos = []string{"h2", "http/1.1"}
		tlsConfig.GetCertificate = func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
			return certLoader()
		}
		tlsConfig.ClientAuth = ca.ClientAuthTypeFromString(cfg.ClientAuthType)
		if len(cfg.ClientAuthCert) > 0 {
			if tlsConfig.ClientAuth == tls.NoClientCert {
				tlsConfig.ClientAuth = tls.RequireAndVerifyClientCert
			}
		}
		if tlsConfig.ClientAuth == tls.VerifyClientCertIfGiven || tlsConfig.ClientAuth == tls.RequireAndVerifyClientCert {
			pool, err := ca.LoadCertificates(cfg.ClientAuthCert)
			if err != nil {
				log.Errorln("External controller tls listen error: %s", err)
				return
			}
			tlsConfig.ClientCAs = pool
		}

		if cfg.EchKey != "" {
			err = ech.LoadECHKey(cfg.EchKey, tlsConfig)
			if err != nil {
				log.Errorln("External controller tls serve error: %s", err)
				return
			}
		}
		server := &http.Server{
			Handler: router(cfg.IsDebug, cfg.Secret, cfg.DohServer, cfg.Cors),
		}
		tlsServer = server
		tlsListener = l
		go func() {
			if err := server.Serve(tls.NewListener(l, tlsConfig)); err != nil {
				log.Errorln("External controller tls serve error: %s", err)
			}
		}()
	}
}

func startUnix(cfg *Config) {
	// first stop existing server
	if unixListener != nil {
		_ = unixListener.Close()
		unixListener = nil
	}
	if unixServer != nil {
		_ = unixServer.Close()
		unixServer = nil
	}

	// handle addr
	if len(cfg.UnixAddr) > 0 {
		addr := C.Path.Resolve(cfg.UnixAddr)

		dir := filepath.Dir(addr)
		if _, err := os.Stat(dir); os.IsNotExist(err) {
			if err := os.MkdirAll(dir, 0o755); err != nil {
				log.Errorln("External controller unix listen error: %s", err)
				return
			}
		}

		// https://devblogs.microsoft.com/commandline/af_unix-comes-to-windows/
		//
		// Note: As mentioned above in the ‘security’ section, when a socket binds a socket to a valid pathname address,
		// a socket file is created within the filesystem. On Linux, the application is expected to unlink
		// (see the notes section in the man page for AF_UNIX) before any other socket can be bound to the same address.
		// The same applies to Windows unix sockets, except that, DeleteFile (or any other file delete API)
		// should be used to delete the socket file prior to calling bind with the same path.
		_ = syscall.Unlink(addr)

		lc := inbound.NewListenConfig()
		lc.SetRouteMark(0) // don't set route mark for unix socket
		l, err := lc.Listen(context.Background(), "unix", addr)
		if err != nil {
			log.Errorln("External controller unix listen error: %s", err)
			return
		}
		_ = os.Chmod(addr, 0o666)
		log.Infoln("RESTful API unix listening at: %s", l.Addr().String())

		server := &http.Server{
			Handler: router(cfg.IsDebug, "", cfg.DohServer, cfg.Cors),
		}
		unixServer = server
		unixListener = l
		go func() {
			if err := server.Serve(l); err != nil {
				log.Errorln("External controller unix serve error: %s", err)
			}
		}()
	}
}

func startPipe(cfg *Config) {
	// first stop existing server
	if pipeListener != nil {
		_ = pipeListener.Close()
		pipeListener = nil
	}
	if pipeServer != nil {
		_ = pipeServer.Close()
		pipeServer = nil
	}

	// handle addr
	if len(cfg.PipeAddr) > 0 {
		if !strings.HasPrefix(cfg.PipeAddr, "\\\\.\\pipe\\") { // windows namedpipe must start with "\\.\pipe\"
			log.Errorln("External controller pipe listen error: windows namedpipe must start with \"\\\\.\\pipe\\\"")
			return
		}

		l, err := inbound.ListenNamedPipe(cfg.PipeAddr)
		if err != nil {
			log.Errorln("External controller pipe listen error: %s", err)
			return
		}
		log.Infoln("RESTful API pipe listening at: %s", l.Addr().String())

		server := &http.Server{
			Handler: router(cfg.IsDebug, "", cfg.DohServer, cfg.Cors),
		}
		pipeServer = server
		pipeListener = l
		go func() {
			if err := server.Serve(l); err != nil {
				log.Errorln("External controller pipe serve error: %s", err)
			}
		}()
	}
}

func safeEqual(a, b string) bool {
	aBuf := utils.ImmutableBytesFromString(a)
	bBuf := utils.ImmutableBytesFromString(b)
	return subtle.ConstantTimeCompare(aBuf, bBuf) == 1
}

func authentication(secret string) func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		fn := func(w http.ResponseWriter, r *http.Request) {
			// Browser websocket not support custom header
			if r.Header.Get("Upgrade") == "websocket" && r.URL.Query().Get("token") != "" {
				token := r.URL.Query().Get("token")
				if !safeEqual(token, secret) {
					render.Status(r, http.StatusUnauthorized)
					render.JSON(w, r, ErrUnauthorized)
					return
				}
				next.ServeHTTP(w, r)
				return
			}

			header := r.Header.Get("Authorization")
			bearer, token, found := strings.Cut(header, " ")

			hasInvalidHeader := bearer != "Bearer"
			hasInvalidSecret := !found || !safeEqual(token, secret)
			if hasInvalidHeader || hasInvalidSecret {
				render.Status(r, http.StatusUnauthorized)
				render.JSON(w, r, ErrUnauthorized)
				return
			}
			next.ServeHTTP(w, r)
		}
		return http.HandlerFunc(fn)
	}
}

func hello(w http.ResponseWriter, r *http.Request) {
	render.JSON(w, r, render.M{"hello": "mihomo"})
}

func traffic(w http.ResponseWriter, r *http.Request) {
	var wsConn net.Conn
	if r.Header.Get("Upgrade") == "websocket" {
		var err error
		wsConn, _, err = wsUpgrade(r, w)
		if err != nil {
			return
		}
	}

	if wsConn == nil {
		w.Header().Set("Content-Type", "application/json")
		render.Status(r, http.StatusOK)
	}

	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	t := statistic.DefaultManager
	buf := &bytes.Buffer{}
	var err error
	for range tick.C {
		buf.Reset()
		up, down := t.Now()
		upTotal, downTotal := t.Total()
		if err := json.NewEncoder(buf).Encode(Traffic{
			Up:        up,
			Down:      down,
			UpTotal:   upTotal,
			DownTotal: downTotal,
		}); err != nil {
			break
		}

		if wsConn == nil {
			_, err = w.Write(buf.Bytes())
			w.(http.Flusher).Flush()
		} else {
			err = wsWriteServerText(wsConn, buf.Bytes())
		}

		if err != nil {
			break
		}
	}
}

func memory(w http.ResponseWriter, r *http.Request) {
	var wsConn net.Conn
	if r.Header.Get("Upgrade") == "websocket" {
		var err error
		wsConn, _, err = wsUpgrade(r, w)
		if err != nil {
			return
		}
	}

	if wsConn == nil {
		w.Header().Set("Content-Type", "application/json")
		render.Status(r, http.StatusOK)
	}

	tick := time.NewTicker(time.Second)
	defer tick.Stop()
	t := statistic.DefaultManager
	buf := &bytes.Buffer{}
	var err error
	first := true
	for range tick.C {
		buf.Reset()

		inuse := t.Memory()
		// make chat.js begin with zero
		// this is shit var,but we need output 0 for first time
		if first {
			inuse = 0
			first = false
		}
		if err := json.NewEncoder(buf).Encode(Memory{
			Inuse:   inuse,
			OSLimit: 0,
		}); err != nil {
			break
		}
		if wsConn == nil {
			_, err = w.Write(buf.Bytes())
			w.(http.Flusher).Flush()
		} else {
			err = wsWriteServerText(wsConn, buf.Bytes())
		}

		if err != nil {
			break
		}
	}
}

type Log struct {
	Type    string `json:"type"`
	Payload string `json:"payload"`
}
type LogStructuredField struct {
	Key   string `json:"key"`
	Value string `json:"value"`
}
type LogStructured struct {
	Time    string               `json:"time"`
	Level   string               `json:"level"`
	Message string               `json:"message"`
	Fields  []LogStructuredField `json:"fields"`
}

func getLogs(w http.ResponseWriter, r *http.Request) {
	levelText := r.URL.Query().Get("level")
	if levelText == "" {
		levelText = "info"
	}

	formatText := r.URL.Query().Get("format")
	isStructured := false
	if formatText == "structured" {
		isStructured = true
	}

	level, ok := log.LogLevelMapping[levelText]
	if !ok {
		render.Status(r, http.StatusBadRequest)
		render.JSON(w, r, ErrBadRequest)
		return
	}

	var wsConn net.Conn
	if r.Header.Get("Upgrade") == "websocket" {
		var err error
		wsConn, _, err = wsUpgrade(r, w)
		if err != nil {
			return
		}
	}

	if wsConn == nil {
		w.Header().Set("Content-Type", "application/json")
		render.Status(r, http.StatusOK)
	}

	ch := make(chan log.Event, 1024)
	sub := log.Subscribe()
	defer log.UnSubscribe(sub)
	buf := &bytes.Buffer{}

	go func() {
		for logM := range sub {
			select {
			case ch <- logM:
			default:
			}
		}
		close(ch)
	}()

	for logM := range ch {
		if logM.LogLevel < level {
			continue
		}
		buf.Reset()

		if !isStructured {
			if err := json.NewEncoder(buf).Encode(Log{
				Type:    logM.Type(),
				Payload: logM.Payload,
			}); err != nil {
				break
			}
		} else {
			newLevel := logM.Type()
			if newLevel == "warning" {
				newLevel = "warn"
			}
			if err := json.NewEncoder(buf).Encode(LogStructured{
				Time:    time.Now().Format(time.TimeOnly),
				Level:   newLevel,
				Message: logM.Payload,
				Fields:  []LogStructuredField{},
			}); err != nil {
				break
			}
		}

		var err error
		if wsConn == nil {
			_, err = w.Write(buf.Bytes())
			w.(http.Flusher).Flush()
		} else {
			err = wsWriteServerText(wsConn, buf.Bytes())
		}

		if err != nil {
			break
		}
	}
}

func version(w http.ResponseWriter, r *http.Request) {
	render.JSON(w, r, render.M{"meta": C.Meta, "version": C.Version})
}
