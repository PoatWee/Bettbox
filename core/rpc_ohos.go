//go:build ohos && cgo

package main

import "C"

import (
	bridge "core/dart-bridge"
	"encoding/binary"
	"encoding/json"
	"io"
	"net"
	"strings"
	"sync"
	"time"

	"github.com/metacubex/mihomo/log"
)

// 二期：内核跑在 VPN 扩展进程，UI 经抽象命名空间 socket 走 Action 协议 RPC。
// 帧格式与 Dart FrameCodec 一致：4 字节小端长度 + UTF-8 JSON。
// 入站帧 = Action JSON（invokeActionBuffered 语义）；
// 出站帧 = ActionResult 帧文本（header\npayload），含 method=message 推送。
// 抽象 socket 无文件 inode，扩展隔离 SELinux 域可达（TUN fd 交接已实测）。

var (
	rpcMu       sync.Mutex
	rpcListener net.Listener
	rpcConns    = map[net.Conn]bool{}
)

func rpcWriteFrame(conn net.Conn, data string) error {
	buf := make([]byte, 4+len(data))
	binary.LittleEndian.PutUint32(buf[:4], uint32(len(data)))
	copy(buf[4:], data)
	_, err := conn.Write(buf)
	return err
}

func rpcServeConn(conn net.Conn) {
	rpcMu.Lock()
	rpcConns[conn] = true
	rpcMu.Unlock()
	defer func() {
		rpcMu.Lock()
		delete(rpcConns, conn)
		rpcMu.Unlock()
		_ = conn.Close()
	}()
	// 出站：轮询 remote 事件队列推给 UI
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		ticker := time.NewTicker(50 * time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case <-stop:
				return
			case <-ticker.C:
				for _, event := range bridge.PollEvents() {
					if err := rpcWriteFrame(conn, event); err != nil {
						return
					}
				}
			}
		}
	}()
	header := make([]byte, 4)
	for {
		if _, err := io.ReadFull(conn, header); err != nil {
			return
		}
		length := binary.LittleEndian.Uint32(header)
		if length > 256*1024*1024 {
			return
		}
		payload := make([]byte, length)
		if _, err := io.ReadFull(conn, payload); err != nil {
			return
		}
		var action = &Action{}
		if err := json.Unmarshal(payload, action); err != nil {
			continue
		}
		result := ActionResult{Id: action.Id, Method: action.Method, Port: 0}
		dispatchAction(action, result)
	}
}

//export startRpcServer
func startRpcServer(sockPathChar *C.char) C.int {
	sockPath := C.GoString(sockPathChar)
	if !strings.HasPrefix(sockPath, "@") {
		return -1
	}
	rpcMu.Lock()
	defer rpcMu.Unlock()
	if rpcListener != nil {
		return 0
	}
	listener, err := net.Listen("unix", sockPath)
	if err != nil {
		log.Errorln("[RPC] listen %s failed: %v", sockPath, err)
		return -1
	}
	rpcListener = listener
	log.Infoln("[RPC] core RPC listening on %s", sockPath)
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go rpcServeConn(conn)
		}
	}()
	return 0
}

//export stopRpcServer
func stopRpcServer() {
	rpcMu.Lock()
	defer rpcMu.Unlock()
	if rpcListener != nil {
		_ = rpcListener.Close()
		rpcListener = nil
	}
	for conn := range rpcConns {
		_ = conn.Close()
	}
	rpcConns = map[net.Conn]bool{}
}
