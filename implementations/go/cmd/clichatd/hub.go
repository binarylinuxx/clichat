package main

import (
	"log"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

const writeTimeout = 10 * time.Second

type rateLimiter struct {
	max    int
	window time.Duration
	times  []time.Time
}

// allow records an action and reports whether it fits in the window. When it
// does not, retryAfter is how long until the oldest action expires.
func (r *rateLimiter) allow(now time.Time) (ok bool, retryAfter time.Duration) {
	cutoff := now.Add(-r.window)
	kept := r.times[:0]
	for _, t := range r.times {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	r.times = kept
	if len(r.times) >= r.max {
		return false, r.times[0].Sub(cutoff)
	}
	r.times = append(r.times, now)
	return true, 0
}

// client is one websocket connection. Fields below the mutex comment are
// shared with other goroutines and must only be touched under hub.mu.
type client struct {
	conn    *websocket.Conn
	writeMu sync.Mutex

	// only touched by the connection's own goroutine
	chatLimit   rateLimiter
	actionLimit rateLimiter
	imageLimit  rateLimiter

	// guarded by hub.mu
	username string
	color    string
	authed   bool
	pubkey   string
	rooms    map[string]bool
}

func newClient(conn *websocket.Conn) *client {
	return &client{
		conn:        conn,
		chatLimit:   rateLimiter{max: 15, window: 60 * time.Second},
		actionLimit: rateLimiter{max: 60, window: 60 * time.Second},
		imageLimit:  rateLimiter{max: 6, window: 60 * time.Second},
		rooms:       make(map[string]bool),
	}
}

func (c *client) send(event outboundEvent) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_ = c.conn.SetWriteDeadline(time.Now().Add(writeTimeout))
	return c.conn.WriteJSON(event)
}

func (c *client) fail(msg string) {
	_ = c.send(outboundEvent{Type: "error", Message: msg})
}

func (c *client) failRoom(room, msg string) {
	_ = c.send(outboundEvent{Type: "error", Room: room, Message: msg})
}

type hub struct {
	mu      sync.RWMutex
	clients map[*client]struct{}

	gamesMu sync.Mutex
	games   map[string]*gameSession
}

func newHub() *hub {
	return &hub{clients: make(map[*client]struct{}), games: make(map[string]*gameSession)}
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

// identity returns a consistent snapshot of the client's shared fields.
func (h *hub) identity(c *client) (username, color string, authed bool) {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return c.username, c.color, c.authed
}

func (h *hub) setAuthed(c *client, username, color string, rooms []string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	c.username, c.color, c.authed = username, color, true
	for _, r := range rooms {
		c.rooms[r] = true
	}
}

func (h *hub) setPubkey(c *client, pubkey string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	c.pubkey = pubkey
}

// setRoom adds or removes a room for every connection of the given user, so
// multiple sessions stay in sync.
func (h *hub) setRoom(username, room string, member bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for c := range h.clients {
		if c.authed && strings.EqualFold(c.username, username) {
			if member {
				c.rooms[room] = true
			} else {
				delete(c.rooms, room)
			}
		}
	}
}

func (h *hub) inRoom(c *client, room string) bool {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return c.rooms[room]
}

func (h *hub) snapshot(filter func(*client) bool) []*client {
	h.mu.RLock()
	defer h.mu.RUnlock()
	out := make([]*client, 0, len(h.clients))
	for c := range h.clients {
		if filter(c) {
			out = append(out, c)
		}
	}
	return out
}

func sendAll(clients []*client, event outboundEvent) {
	for _, c := range clients {
		if err := c.send(event); err != nil {
			log.Printf("send failed: %v", err)
		}
	}
}

func (h *hub) broadcast(event outboundEvent) {
	sendAll(h.snapshot(func(c *client) bool { return c.authed }), event)
}

func (h *hub) broadcastRoom(room string, event outboundEvent) {
	event.Room = room
	sendAll(h.snapshot(func(c *client) bool { return c.authed && c.rooms[room] }), event)
}

func (h *hub) sendToUser(username string, event outboundEvent) bool {
	targets := h.snapshot(func(c *client) bool { return c.authed && strings.EqualFold(c.username, username) })
	sendAll(targets, event)
	return len(targets) > 0
}

func (h *hub) notice(room, msg string) {
	h.broadcastRoom(room, outboundEvent{Type: "room_notice", Message: msg, Timestamp: time.Now().UnixMilli()})
}

func (h *hub) onlineUsers() []onlineUser {
	h.mu.RLock()
	defer h.mu.RUnlock()
	seen := make(map[string]bool)
	users := make([]onlineUser, 0)
	for c := range h.clients {
		key := strings.ToLower(c.username)
		if !c.authed || seen[key] {
			continue
		}
		seen[key] = true
		users = append(users, onlineUser{Username: c.username, Color: c.color, Pubkey: c.pubkey})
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

func (h *hub) isOnline(username string) bool { return h.findByUsername(username) != nil }

// sessions counts authenticated connections for a user, including c.
func (h *hub) sessions(username string) int {
	h.mu.RLock()
	defer h.mu.RUnlock()
	n := 0
	for c := range h.clients {
		if c.authed && strings.EqualFold(c.username, username) {
			n++
		}
	}
	return n
}

// ---- games ----

func (h *hub) withGame(room string, fn func(g *gameSession) *gameSession) {
	h.gamesMu.Lock()
	defer h.gamesMu.Unlock()
	if next := fn(h.games[room]); next != nil {
		h.games[room] = next
	}
}

func (h *hub) dropGame(room string) {
	h.gamesMu.Lock()
	defer h.gamesMu.Unlock()
	delete(h.games, room)
}

func (h *hub) gameInfo(room string) *gameInfo {
	h.gamesMu.Lock()
	defer h.gamesMu.Unlock()
	if g := h.games[room]; g != nil {
		return g.info()
	}
	return nil
}
