package main

import (
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"math/rand/v2"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"golang.org/x/crypto/bcrypt"
	_ "modernc.org/sqlite"
)

type userRecord struct {
	Username     string
	PasswordHash string
}

type onlineUser struct {
	Username string `json:"username"`
	Color    string `json:"color"`
	Pubkey   string `json:"pubkey,omitempty"`
}

type chatMessage struct {
	Username  string `json:"username"`
	Message   string `json:"message"`
	Color     string `json:"color"`
	Timestamp int64  `json:"timestamp"`
}

type inboundEvent struct {
	Type     string `json:"type"`
	Username string `json:"username,omitempty"`
	Password string `json:"password,omitempty"`
	Message  string `json:"message,omitempty"`
	To       string `json:"to,omitempty"`
	Payload  string `json:"payload,omitempty"`
	Pubkey   string `json:"pubkey,omitempty"`
}

type outboundEvent struct {
	Type      string        `json:"type"`
	Success   bool          `json:"success,omitempty"`
	Message   string        `json:"message,omitempty"`
	Username  string        `json:"username,omitempty"`
	Color     string        `json:"color,omitempty"`
	Timestamp int64         `json:"timestamp,omitempty"`
	Messages  []chatMessage `json:"messages,omitempty"`
	Users     []onlineUser  `json:"users,omitempty"`
	From      string        `json:"from,omitempty"`
	To        string        `json:"to,omitempty"`
	Payload   string        `json:"payload,omitempty"`
	Pubkey    string        `json:"pubkey,omitempty"`
}

type client struct {
	conn     *websocket.Conn
	writeMu  sync.Mutex
	username string
	color    string
	authed   bool
	pubkey   string
	msgTimes []time.Time
}

const (
	rateLimitMax    = 15
	rateLimitWindow = 60 * time.Second
)

func (c *client) checkRateLimit() bool {
	now := time.Now()
	cutoff := now.Add(-rateLimitWindow)
	var kept []time.Time
	for _, t := range c.msgTimes {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	c.msgTimes = kept
	if len(c.msgTimes) >= rateLimitMax {
		log.Printf("RATE LIMITED %s (%d msgs in window)", c.username, len(c.msgTimes))
		return true
	}
	return false
}

type hub struct {
	mu      sync.RWMutex
	clients map[*client]struct{}
}

func newHub() *hub {
	return &hub{clients: make(map[*client]struct{})}
}

func (h *hub) add(c *client) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.clients[c] = struct{}{}
}

func (h *hub) remove(c *client) {
	h.mu.Lock()
	defer h.mu.Unlock()
	delete(h.clients, c)
}

func (h *hub) broadcast(event outboundEvent) {
	h.mu.RLock()
	clients := make([]*client, 0, len(h.clients))
	for c := range h.clients {
		clients = append(clients, c)
	}
	h.mu.RUnlock()

	for _, c := range clients {
		if err := c.send(event); err != nil {
			log.Printf("broadcast send failed: %v", err)
		}
	}
}

func (h *hub) onlineUsers() []onlineUser {
	h.mu.RLock()
	defer h.mu.RUnlock()
	users := make([]onlineUser, 0)
	for c := range h.clients {
		if c.authed {
			users = append(users, onlineUser{
				Username: c.username,
				Color:    c.color,
				Pubkey:   c.pubkey,
			})
		}
	}
	return users
}

func (h *hub) findByUsername(username string) *client {
	h.mu.RLock()
	defer h.mu.RUnlock()
	for c := range h.clients {
		if c.authed && strings.EqualFold(c.username, username) {
			return c
		}
	}
	return nil
}

func (c *client) send(event outboundEvent) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	return c.conn.WriteJSON(event)
}

var (
	colors = []string{
		"red", "green", "yellow", "blue", "magenta", "cyan",
		"brightRed", "brightGreen", "brightYellow", "brightBlue",
		"brightMagenta", "brightCyan",
	}

	rateLimitMsg = func() string {
		if v := os.Getenv("RATE_LIMIT_MSG"); v != "" {
			return v
		}
		return "calm down for 60s and wait before send new messages"
	}()

	upgrader = websocket.Upgrader{
		ReadBufferSize:  1024,
		WriteBufferSize: 1024,
		CheckOrigin: func(_ *http.Request) bool {
			return true
		},
	}
)

func randomColor() string {
	return colors[rand.IntN(len(colors))]
}

func sanitizeUsername(s string) string {
	return strings.TrimSpace(s)
}

func sanitizeMessage(s string) string {
	s = strings.TrimSpace(s)
	if len(s) > 1000 {
		s = s[:1000]
	}
	return s
}

func defaultDBPath() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return "./chat.db"
	}
	return filepath.Join(home, ".clichat", "db", "chat.db")
}

func ensureDB(dbPath string) (*sql.DB, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o755); err != nil {
		return nil, err
	}

	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, err
	}

	schema := `
CREATE TABLE IF NOT EXISTS users (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  username TEXT NOT NULL UNIQUE,
  password_hash TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  last_login INTEGER,
  pubkey TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  username TEXT NOT NULL,
  message TEXT NOT NULL,
  color TEXT NOT NULL,
  timestamp INTEGER NOT NULL
);
`
	if _, err = db.Exec(schema); err != nil {
		_ = db.Close()
		return nil, err
	}

	// migration: safely add pubkey to existing databases
	_, _ = db.Exec(`ALTER TABLE users ADD COLUMN pubkey TEXT NOT NULL DEFAULT ''`)

	return db, nil
}

func findUser(db *sql.DB, username string) (*userRecord, error) {
	row := db.QueryRow(`SELECT username, password_hash FROM users WHERE lower(username) = lower(?) LIMIT 1`, username)
	var u userRecord
	if err := row.Scan(&u.Username, &u.PasswordHash); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return &u, nil
}

func createUser(db *sql.DB, username, passwordHash string, now int64) error {
	_, err := db.Exec(
		`INSERT INTO users (username, password_hash, created_at, last_login) VALUES (?, ?, ?, ?)`,
		username, passwordHash, now, now,
	)
	return err
}

func updateLastLogin(db *sql.DB, username string, now int64) error {
	_, err := db.Exec(`UPDATE users SET last_login = ? WHERE lower(username) = lower(?)`, now, username)
	return err
}

func saveMessage(db *sql.DB, msg chatMessage) error {
	_, err := db.Exec(
		`INSERT INTO messages (username, message, color, timestamp) VALUES (?, ?, ?, ?)`,
		msg.Username, msg.Message, msg.Color, msg.Timestamp,
	)
	return err
}

func recentHistory(db *sql.DB, limit int) ([]chatMessage, error) {
	rows, err := db.Query(`SELECT username, message, color, timestamp FROM messages ORDER BY id DESC LIMIT ?`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	items := make([]chatMessage, 0, limit)
	for rows.Next() {
		var m chatMessage
		if err := rows.Scan(&m.Username, &m.Message, &m.Color, &m.Timestamp); err != nil {
			return nil, err
		}
		items = append(items, m)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}

	for i, j := 0, len(items)-1; i < j; i, j = i+1, j-1 {
		items[i], items[j] = items[j], items[i]
	}
	return items, nil
}

func sendHistory(c *client, db *sql.DB, limit int) {
	history, err := recentHistory(db, limit)
	if err != nil {
		_ = c.send(outboundEvent{Type: "error", Message: "Failed to load history"})
		return
	}
	_ = c.send(outboundEvent{Type: "history", Messages: history})
}

func onAuthSuccess(c *client, h *hub, db *sql.DB, maxMessages int, now int64) {
	_ = c.send(outboundEvent{Type: "auth_result", Success: true, Username: c.username, Message: "ok"})
	sendHistory(c, db, maxMessages)
	_ = c.send(outboundEvent{Type: "user_list", Users: h.onlineUsers()})
	h.broadcast(outboundEvent{Type: "user_joined", Username: c.username, Color: c.color, Timestamp: now})
}

func wsHandler(h *hub, db *sql.DB, maxMessages int) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		log.Printf("ws connect from %s", r.RemoteAddr)
		conn, err := upgrader.Upgrade(w, r, nil)
		if err != nil {
			log.Printf("upgrade failed: %v", err)
			return
		}

		c := &client{conn: conn}
		h.add(c)
		defer func() {
			log.Printf("ws disconnect user=%s authed=%v", c.username, c.authed)
			h.remove(c)
			_ = conn.Close()
			if c.authed {
				h.broadcast(outboundEvent{
					Type:      "user_left",
					Username:  c.username,
					Timestamp: time.Now().UnixMilli(),
				})
			}
		}()

		for {
			var in inboundEvent
			if err := conn.ReadJSON(&in); err != nil {
				log.Printf("ws read error: %v", err)
				break
			}
			log.Printf("ws event type=%s username=%s", in.Type, in.Username)

			switch in.Type {
			case "auth_register":
				username := sanitizeUsername(in.Username)
				if len(username) < 3 {
					_ = c.send(outboundEvent{Type: "auth_result", Success: false, Message: "Username must be at least 3 characters"})
					continue
				}
				if len(in.Password) < 6 {
					_ = c.send(outboundEvent{Type: "auth_result", Success: false, Message: "Password must be at least 6 characters"})
					continue
				}
				existing, err := findUser(db, username)
				if err != nil || existing != nil {
					_ = c.send(outboundEvent{Type: "auth_result", Success: false, Message: "Username already exists"})
					continue
				}
				hash, err := bcrypt.GenerateFromPassword([]byte(in.Password), bcrypt.DefaultCost)
				if err != nil {
					_ = c.send(outboundEvent{Type: "auth_result", Success: false, Message: "Registration failed"})
					continue
				}
				now := time.Now().UnixMilli()
				if err := createUser(db, username, string(hash), now); err != nil {
					_ = c.send(outboundEvent{Type: "auth_result", Success: false, Message: "Registration failed"})
					continue
				}
				c.authed = true
				c.username = username
				c.color = randomColor()
				onAuthSuccess(c, h, db, maxMessages, now)

			case "auth_login":
				username := sanitizeUsername(in.Username)
				if username == "" || in.Password == "" {
					_ = c.send(outboundEvent{Type: "auth_result", Success: false, Message: "Username and password required"})
					continue
				}
				u, err := findUser(db, username)
				if err != nil || u == nil {
					_ = c.send(outboundEvent{Type: "auth_result", Success: false, Message: "Invalid username or password"})
					continue
				}
				if err := bcrypt.CompareHashAndPassword([]byte(u.PasswordHash), []byte(in.Password)); err != nil {
					_ = c.send(outboundEvent{Type: "auth_result", Success: false, Message: "Invalid username or password"})
					continue
				}
				now := time.Now().UnixMilli()
				_ = updateLastLogin(db, u.Username, now)
				c.authed = true
				c.username = u.Username
				c.color = randomColor()
				onAuthSuccess(c, h, db, maxMessages, now)

			case "dm_request":
				if !c.authed {
					_ = c.send(outboundEvent{Type: "error", Message: "Authentication required"})
					continue
				}
				if in.To == "" {
					continue
				}
				target := h.findByUsername(in.To)
				if target == nil {
					_ = c.send(outboundEvent{Type: "error", Message: in.To + " is not online"})
					continue
				}
				_ = target.send(outboundEvent{Type: "dm_request", From: c.username})

			case "dm_accept":
				if !c.authed {
					continue
				}
				if target := h.findByUsername(in.To); target != nil {
					_ = target.send(outboundEvent{Type: "dm_accept", From: c.username})
				}

			case "dm_decline":
				if !c.authed {
					continue
				}
				if target := h.findByUsername(in.To); target != nil {
					_ = target.send(outboundEvent{Type: "dm_decline", From: c.username})
				}

			case "pubkey_announce":
				if !c.authed {
					_ = c.send(outboundEvent{Type: "error", Message: "Authentication required"})
					continue
				}
				c.pubkey = in.Pubkey
				h.broadcast(outboundEvent{
					Type:     "pubkey_update",
					Username: c.username,
					Pubkey:   c.pubkey,
				})

			case "dm_message":
				if !c.authed {
					_ = c.send(outboundEvent{Type: "error", Message: "Authentication required"})
					continue
				}
				if c.checkRateLimit() {
					_ = c.send(outboundEvent{Type: "error", Message: rateLimitMsg})
					continue
				}
				c.msgTimes = append(c.msgTimes, time.Now())
				if in.To == "" || in.Payload == "" {
					_ = c.send(outboundEvent{Type: "error", Message: "Invalid DM"})
					continue
				}
				target := h.findByUsername(in.To)
				if target == nil {
					_ = c.send(outboundEvent{Type: "error", Message: in.To + " is not online"})
					continue
				}
				_ = target.send(outboundEvent{
					Type:    "dm_message",
					From:    c.username,
					Payload: in.Payload,
				})

			case "chat_message":
				if !c.authed {
					_ = c.send(outboundEvent{Type: "error", Message: "Authentication required"})
					continue
				}
				if c.checkRateLimit() {
					_ = c.send(outboundEvent{Type: "error", Message: rateLimitMsg})
					continue
				}
				c.msgTimes = append(c.msgTimes, time.Now())
				msgText := sanitizeMessage(in.Message)
				if msgText == "" {
					continue
				}
				msg := chatMessage{
					Username:  c.username,
					Message:   msgText,
					Color:     c.color,
					Timestamp: time.Now().UnixMilli(),
				}
				if err := saveMessage(db, msg); err != nil {
					_ = c.send(outboundEvent{Type: "error", Message: "Failed to save message"})
					continue
				}
				h.broadcast(outboundEvent{
					Type:      "chat_message",
					Username:  msg.Username,
					Message:   msg.Message,
					Color:     msg.Color,
					Timestamp: msg.Timestamp,
				})

			default:
				payload, _ := json.Marshal(in)
				log.Printf("unknown event: %s", string(payload))
				_ = c.send(outboundEvent{Type: "error", Message: "Unknown event type"})
			}
		}
	}
}

func main() {
	port := os.Getenv("PORT")
	if port == "" {
		port = "3000"
	}

	dbPath := os.Getenv("DB_FILE")
	if dbPath == "" {
		dbPath = defaultDBPath()
	}

	db, err := ensureDB(dbPath)
	if err != nil {
		log.Fatalf("db setup failed: %v", err)
	}
	defer db.Close()

	h := newHub()
	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"ok":true}`))
	})
	mux.HandleFunc("/ws", wsHandler(h, db, 100))

	addr := ":" + port
	log.Printf("go chat server listening on %s", addr)
	log.Printf("sqlite db file: %s", dbPath)
	log.Printf("websocket endpoint: ws://localhost:%s/ws", port)

	if err := http.ListenAndServe(addr, mux); err != nil {
		log.Fatalf("server error: %v", err)
	}
}
