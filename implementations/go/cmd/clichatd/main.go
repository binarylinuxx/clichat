package main

import (
	"log"
	"net/http"
	"os"
	"strconv"
	"time"

	"github.com/gorilla/websocket"
)

const (
	pongWait     = 70 * time.Second
	pingInterval = 30 * time.Second
	maxFrameSize = 1 << 20 // fits one image message (maxImageLen) plus JSON
)

var upgrader = websocket.Upgrader{
	ReadBufferSize: 4096,
	// Large enough that typical history payloads go out as a single frame.
	WriteBufferSize: 64 * 1024,
	CheckOrigin: func(_ *http.Request) bool {
		return true
	},
}

func envOr(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func (s *server) serveWS(w http.ResponseWriter, r *http.Request) {
	log.Printf("ws connect from %s", r.RemoteAddr)
	conn, err := upgrader.Upgrade(w, r, nil)
	if err != nil {
		log.Printf("upgrade failed: %v", err)
		return
	}
	conn.SetReadLimit(maxFrameSize)
	_ = conn.SetReadDeadline(time.Now().Add(pongWait))
	conn.SetPongHandler(func(string) error {
		return conn.SetReadDeadline(time.Now().Add(pongWait))
	})

	c := newClient(conn)
	s.hub.add(c)

	done := make(chan struct{})
	go func() {
		t := time.NewTicker(pingInterval)
		defer t.Stop()
		for {
			select {
			case <-done:
				return
			case <-t.C:
				if err := conn.WriteControl(websocket.PingMessage, nil, time.Now().Add(writeTimeout)); err != nil {
					return
				}
			}
		}
	}()

	defer func() {
		close(done)
		username, _, authed := s.hub.identity(c)
		log.Printf("ws disconnect user=%s authed=%v", username, authed)
		s.hub.remove(c)
		_ = conn.Close()
		if authed && s.hub.sessions(username) == 0 {
			s.hub.broadcast(outboundEvent{Type: "user_left", Username: username, Timestamp: time.Now().UnixMilli()})
		}
	}()

	for {
		var in inboundEvent
		if err := conn.ReadJSON(&in); err != nil {
			if websocket.IsUnexpectedCloseError(err, websocket.CloseGoingAway, websocket.CloseNormalClosure) {
				log.Printf("ws read error: %v", err)
			}
			return
		}
		_ = conn.SetReadDeadline(time.Now().Add(pongWait))
		s.dispatch(c, &in)
	}
}

func httpHandler(s *server) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})
	mux.HandleFunc("/ws", s.serveWS)
	return mux
}

func main() {
	port := envOr("PORT", "3000")
	dbPath := envOr("DB_FILE", defaultDBPath())
	historyLimit, err := strconv.Atoi(envOr("HISTORY_LIMIT", "100"))
	if err != nil || historyLimit < 1 {
		log.Fatalf("HISTORY_LIMIT must be a positive integer")
	}

	db, err := openStore(dbPath)
	if err != nil {
		log.Fatalf("db setup failed: %v", err)
	}
	defer db.close()

	s := &server{
		hub:          newHub(),
		db:           db,
		historyLimit: historyLimit,
		rateLimitMsg: envOr("RATE_LIMIT_MSG", "calm down and wait before sending new messages"),
	}

	addr := ":" + port
	log.Printf("clichatd listening on %s (ws://localhost:%s/ws)", addr, port)
	log.Printf("sqlite db file: %s", dbPath)
	if err := http.ListenAndServe(addr, httpHandler(s)); err != nil {
		log.Fatalf("server error: %v", err)
	}
}
