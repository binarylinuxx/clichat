package main

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"hash/fnv"
	"log"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"golang.org/x/crypto/bcrypt"
	"lukechampine.com/blake3"
)

type server struct {
	hub          *hub
	db           *store
	historyLimit int
	rateLimitMsg string
}

type route struct {
	fn   func(s *server, c *client, in *inboundEvent)
	auth bool
	// limiter, if set, picks the rate limit bucket charged for this event.
	limiter func(c *client) *rateLimiter
}

func chatBucket(c *client) *rateLimiter   { return &c.chatLimit }
func actionBucket(c *client) *rateLimiter { return &c.actionLimit }

var routes = map[string]route{
	"auth_register":   {fn: (*server).handleRegister},
	"auth_login":      {fn: (*server).handleLogin},
	"auth_recover":    {fn: (*server).handleRecover, limiter: actionBucket},
	"device_enroll":   {fn: (*server).handleDeviceEnroll, auth: true, limiter: actionBucket},
	"device_list":     {fn: (*server).handleDeviceList, auth: true},
	"device_forget":   {fn: (*server).handleDeviceForget, auth: true, limiter: actionBucket},
	"pubkey_announce": {fn: (*server).handlePubkey, auth: true},
	"chat_message":    {fn: (*server).handleChat, auth: true, limiter: chatBucket},
	"dm_request":      {fn: (*server).handleDmSignal, auth: true, limiter: actionBucket},
	"dm_accept":       {fn: (*server).handleDmSignal, auth: true},
	"dm_decline":      {fn: (*server).handleDmSignal, auth: true},
	"dm_message":      {fn: (*server).handleDm, auth: true, limiter: chatBucket},
	"room_create":     {fn: (*server).handleRoomCreate, auth: true, limiter: actionBucket},
	"invite_create":   {fn: (*server).handleInviteCreate, auth: true, limiter: actionBucket},
	"invite_list":     {fn: (*server).handleInviteList, auth: true},
	"invite_revoke":   {fn: (*server).handleInviteRevoke, auth: true},
	"room_join":       {fn: (*server).handleRoomJoin, auth: true, limiter: actionBucket},
	"room_leave":      {fn: (*server).handleRoomLeave, auth: true},
	"room_list":       {fn: (*server).handleRoomList, auth: true},
	"room_members":    {fn: (*server).handleRoomMembers, auth: true},
	"game_new":        {fn: (*server).handleGameNew, auth: true, limiter: actionBucket},
	"game_join":       {fn: (*server).handleGameJoin, auth: true},
	"game_move":       {fn: (*server).handleGameMove, auth: true, limiter: actionBucket},
	"game_quit":       {fn: (*server).handleGameQuit, auth: true},
	"game_state":      {fn: (*server).handleGameState, auth: true},
	"roll":            {fn: (*server).handleRoll, auth: true, limiter: actionBucket},
	"scores":          {fn: (*server).handleScores, auth: true},
}

func (s *server) dispatch(c *client, in *inboundEvent) {
	r, ok := routes[in.Type]
	if !ok {
		log.Printf("unknown event type %q", in.Type)
		c.fail("Unknown event type: " + in.Type)
		return
	}
	if r.auth {
		if _, _, authed := s.hub.identity(c); !authed {
			c.fail("Authentication required")
			return
		}
	}
	if r.limiter != nil && s.rateLimited(c, r.limiter(c), in.Type) {
		return
	}
	// Images are big, so they also draw from their own, smaller bucket.
	if in.Image && r.limiter != nil && s.rateLimited(c, &c.imageLimit, in.Type+" (image)") {
		return
	}
	r.fn(s, c, in)
}

// rateLimited charges one event to rl and tells the client when it is empty.
func (s *server) rateLimited(c *client, rl *rateLimiter, what string) bool {
	ok, wait := rl.allow(time.Now())
	if ok {
		return false
	}
	secs := int64(wait/time.Second) + 1
	username, _, _ := s.hub.identity(c)
	log.Printf("RATE LIMITED %s on %s (retry in %ds)", username, what, secs)
	_ = c.send(outboundEvent{Type: "rate_limited", Message: s.rateLimitMsg, RetryAfter: secs})
	return true
}

const (
	// maxImageLen bounds an image message or DM payload (base64 text). It
	// keeps the whole event under the 1 MiB websocket frame limit.
	maxImageLen = 576 * 1024
	// historyImages is how many of the newest images in a room's history
	// keep their data when someone joins; older ones arrive empty.
	historyImages = 5
)

// ---- validation helpers ----

var (
	usernameRe   = regexp.MustCompile(`^[A-Za-z0-9_.-]{3,24}$`)
	publicRoomRe = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{1,23}$`)

	colors = []string{
		"red", "green", "yellow", "blue", "magenta", "cyan",
		"brightRed", "brightGreen", "brightYellow", "brightBlue",
		"brightMagenta", "brightCyan",
	}
)

// colorFor gives every user a stable color so people are recognisable across sessions.
func colorFor(username string) string {
	h := fnv.New32a()
	_, _ = h.Write([]byte(strings.ToLower(username)))
	return colors[h.Sum32()%uint32(len(colors))]
}

// truncateRunes trims s and cuts it to at most max bytes without splitting a UTF-8 sequence.
func truncateRunes(s string, max int) string {
	s = strings.TrimSpace(s)
	if len(s) <= max {
		return s
	}
	cut := max
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}

func roomOf(in *inboundEvent) string {
	if in.Room == "" {
		return lobbyID
	}
	return strings.ToLower(strings.TrimSpace(in.Room))
}

func randomHex(n int) string {
	b := make([]byte, n)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

// accessHash is the "blake3-salted key": a keyed BLAKE3 of the client's
// access token, keyed with a per-room random salt. The token itself is
// derived client-side from the invite secret, so the server never learns the
// secret and cannot derive the room's message key.
func accessHash(salt, access []byte) []byte {
	h := blake3.New(32, salt)
	_, _ = h.Write(access)
	return h.Sum(nil)
}

func decodeAccess(s string) ([]byte, bool) {
	b, err := hex.DecodeString(strings.TrimSpace(s))
	return b, err == nil && len(b) == 32
}

// ---- auth ----

func (s *server) handleRegister(c *client, in *inboundEvent) {
	if _, _, authed := s.hub.identity(c); authed {
		c.fail("Already logged in")
		return
	}
	username := strings.TrimSpace(in.Username)
	fail := func(msg string) { _ = c.send(outboundEvent{Type: "auth_result", Message: msg}) }
	if !usernameRe.MatchString(username) {
		fail("Username must be 3-24 characters: letters, digits, _ . -")
		return
	}
	if msg := passwordProblem(in.Password); msg != "" {
		fail(msg)
		return
	}
	if existing, err := s.db.findUser(username); err != nil || existing != nil {
		fail("Username already exists")
		return
	}
	hash, err := bcrypt.GenerateFromPassword([]byte(in.Password), bcrypt.DefaultCost)
	if err != nil {
		fail("Registration failed")
		return
	}
	now := time.Now().UnixMilli()
	if err := s.db.createUser(username, string(hash), now); err != nil {
		fail("Username already exists")
		return
	}
	s.completeAuth(c, username, now)
}

func (s *server) handleLogin(c *client, in *inboundEvent) {
	if _, _, authed := s.hub.identity(c); authed {
		c.fail("Already logged in")
		return
	}
	fail := func(msg string) { _ = c.send(outboundEvent{Type: "auth_result", Message: msg}) }
	username := strings.TrimSpace(in.Username)
	if username == "" || in.Password == "" {
		fail("Username and password required")
		return
	}
	u, err := s.db.findUser(username)
	if err != nil || u == nil || bcrypt.CompareHashAndPassword([]byte(u.PasswordHash), []byte(in.Password)) != nil {
		fail("Invalid username or password")
		return
	}
	now := time.Now().UnixMilli()
	_ = s.db.updateLastLogin(u.Username, now)
	s.completeAuth(c, u.Username, now)
}

func passwordProblem(pw string) string {
	switch {
	case len(pw) < 6:
		return "Password must be at least 6 characters"
	case len(pw) > 72:
		return "Password must be at most 72 bytes"
	}
	return ""
}

// ---- devices and password recovery ----
//
// Every device that logs in enrolls a 32-byte token derived (client side)
// from its own secret, the server host and the username. The server keeps
// only a fresh random salt and BLAKE3-keyed(salt, token) per device, like
// invite tokens. Presenting a matching token proves the request comes from a
// device that was used with the account, which is enough to set a new
// password. Users list and remove their devices with device_list and
// device_forget, so a lost device can be cut off.

const maxDevices = 20

// matchDevice returns the id of the user's device whose hash matches token.
// Every stored hash is compared in constant time.
func (s *server) matchDevice(username string, token []byte) (string, bool) {
	devs, err := s.db.userDevices(username)
	if err != nil {
		return "", false
	}
	found := ""
	for _, d := range devs {
		if subtle.ConstantTimeCompare(accessHash(d.Salt, token), d.TokenHash) == 1 {
			found = d.ID
		}
	}
	return found, found != ""
}

func (s *server) handleRecover(c *client, in *inboundEvent) {
	if _, _, authed := s.hub.identity(c); authed {
		c.fail("Already logged in")
		return
	}
	fail := func(msg string) { _ = c.send(outboundEvent{Type: "auth_result", Message: msg}) }
	token, ok := decodeAccess(in.Access)
	if !ok {
		fail("This device has no recovery key")
		return
	}
	if msg := passwordProblem(in.Password); msg != "" {
		fail(msg)
		return
	}
	const nope = "Recovery failed: this device was never used with that account, or it was removed"
	u, err := s.db.findUser(strings.TrimSpace(in.Username))
	if err != nil || u == nil {
		fail(nope)
		return
	}
	id, ok := s.matchDevice(u.Username, token)
	if !ok {
		log.Printf("recovery refused for %s: unknown device", u.Username)
		fail(nope)
		return
	}
	hash, err := bcrypt.GenerateFromPassword([]byte(in.Password), bcrypt.DefaultCost)
	if err != nil || s.db.setPassword(u.Username, string(hash)) != nil {
		fail("Recovery failed")
		return
	}
	now := time.Now().UnixMilli()
	_ = s.db.touchDevice(id, now)
	_ = s.db.updateLastLogin(u.Username, now)
	log.Printf("password recovered for %s with device %s", u.Username, id)
	s.completeAuth(c, u.Username, now)
}

func (s *server) handleDeviceEnroll(c *client, in *inboundEvent) {
	username, _, _ := s.hub.identity(c)
	token, ok := decodeAccess(in.Access)
	if !ok {
		c.fail("Invalid device key")
		return
	}
	now := time.Now().UnixMilli()
	if id, ok := s.matchDevice(username, token); ok {
		_ = s.db.touchDevice(id, now)
		return
	}
	salt := make([]byte, 32)
	_, _ = rand.Read(salt)
	d := deviceRecord{ID: randomHex(4), Salt: salt, TokenHash: accessHash(salt, token), CreatedAt: now, LastUsed: now}
	if err := s.db.addDevice(username, d, maxDevices); err != nil {
		log.Printf("enroll device for %s: %v", username, err)
	}
}

// deviceList sends the user's devices, marking the one whose token is
// current (if the client sent it).
func (s *server) deviceList(c *client, username string, current []byte, msg string) {
	devs, err := s.db.userDevices(username)
	if err != nil {
		c.fail("Could not load devices")
		return
	}
	infos := make([]deviceInfo, len(devs))
	for i, d := range devs {
		infos[i] = deviceInfo{ID: d.ID, CreatedAt: d.CreatedAt, LastUsed: d.LastUsed}
		if current != nil && subtle.ConstantTimeCompare(accessHash(d.Salt, current), d.TokenHash) == 1 {
			infos[i].Current = true
		}
	}
	_ = c.send(outboundEvent{Type: "device_list", Devices: infos, Message: msg})
}

func (s *server) handleDeviceList(c *client, in *inboundEvent) {
	username, _, _ := s.hub.identity(c)
	token, _ := decodeAccess(in.Access)
	s.deviceList(c, username, token, "")
}

func (s *server) handleDeviceForget(c *client, in *inboundEvent) {
	username, _, _ := s.hub.identity(c)
	id := strings.TrimSpace(in.Device)
	if id == "" {
		c.fail("Which device? Give its id, or all")
		return
	}
	if id == "all" {
		id = ""
	}
	n, err := s.db.removeDevices(username, id)
	if err != nil {
		c.fail("Could not remove devices")
		return
	}
	token, _ := decodeAccess(in.Access)
	s.deviceList(c, username, token, fmt.Sprintf("Removed %d device(s)", n))
}

func (s *server) completeAuth(c *client, username string, now int64) {
	if _, err := s.db.addMember(lobbyID, username, now); err != nil {
		log.Printf("lobby membership for %s: %v", username, err)
	}
	rooms, err := s.db.userRooms(username)
	if err != nil {
		log.Printf("load rooms for %s: %v", username, err)
	}
	ids := make([]string, len(rooms))
	for i, r := range rooms {
		ids[i] = r.ID
	}
	firstSession := s.hub.sessions(username) == 0
	color := colorFor(username)
	s.hub.setAuthed(c, username, color, ids)

	_ = c.send(outboundEvent{Type: "auth_result", Success: true, Username: username, Color: color, Message: "ok"})
	_ = c.send(outboundEvent{Type: "user_list", Users: s.hub.onlineUsers()})
	for _, r := range rooms {
		_ = c.send(s.roomJoinedEvent(r, username))
	}
	if firstSession {
		s.hub.broadcast(outboundEvent{Type: "user_joined", Username: username, Color: color, Timestamp: now})
	}
}

func (s *server) handlePubkey(c *client, in *inboundEvent) {
	raw, err := base64.StdEncoding.DecodeString(in.Pubkey)
	if err != nil || len(raw) != 32 {
		c.fail("Invalid public key")
		return
	}
	username, _, _ := s.hub.identity(c)
	s.hub.setPubkey(c, in.Pubkey)
	s.hub.broadcast(outboundEvent{Type: "pubkey_update", Username: username, Pubkey: in.Pubkey})
}

// ---- chat ----

func (s *server) handleChat(c *client, in *inboundEvent) {
	username, color, _ := s.hub.identity(c)
	room := roomOf(in)
	if !s.hub.inRoom(c, room) {
		c.failRoom(room, "You are not in that room (/join it first)")
		return
	}
	r, err := s.db.room(room)
	if err != nil || r == nil {
		c.failRoom(room, "Room no longer exists")
		return
	}
	if r.Private != in.Encrypted {
		// Private rooms are end-to-end encrypted; refusing plaintext there
		// stops a buggy client from silently leaking messages to the server.
		c.failRoom(room, "Private rooms only accept encrypted messages")
		return
	}
	var text string
	if in.Image {
		// Never truncate an image: a cut blob is just garbage.
		if in.Message == "" || len(in.Message) > maxImageLen {
			c.failRoom(room, "Image is empty or too large")
			return
		}
		text = in.Message
	} else {
		limit := 1000
		if in.Encrypted {
			limit = 8192
		}
		text = truncateRunes(in.Message, limit)
	}
	if text == "" {
		return
	}
	msg := chatMessage{Username: username, Message: text, Color: color, Timestamp: time.Now().UnixMilli(), Encrypted: in.Encrypted, Image: in.Image}
	if err := s.db.saveMessage(room, msg); err != nil {
		c.failRoom(room, "Failed to save message")
		return
	}
	s.hub.broadcastRoom(room, outboundEvent{
		Type: "chat_message", Username: msg.Username, Message: msg.Message,
		Color: msg.Color, Timestamp: msg.Timestamp, Encrypted: msg.Encrypted, Image: msg.Image,
	})
}

func (s *server) dmTarget(c *client, to string) (from string, ok bool) {
	from, _, _ = s.hub.identity(c)
	to = strings.TrimSpace(to)
	switch {
	case to == "":
		c.fail("No recipient given")
	case strings.EqualFold(to, from):
		c.fail("You can't DM yourself")
	case !s.hub.isOnline(to):
		c.fail(to + " is not online")
	default:
		return from, true
	}
	return "", false
}

// handleDmSignal relays dm_request / dm_accept / dm_decline unchanged.
func (s *server) handleDmSignal(c *client, in *inboundEvent) {
	if from, ok := s.dmTarget(c, in.To); ok {
		s.hub.sendToUser(in.To, outboundEvent{Type: in.Type, From: from})
	}
}

func (s *server) handleDm(c *client, in *inboundEvent) {
	limit := 16384
	if in.Image {
		limit = maxImageLen
	}
	if in.Payload == "" || len(in.Payload) > limit {
		c.fail("Invalid DM")
		return
	}
	from, ok := s.dmTarget(c, in.To)
	if !ok {
		return
	}
	_, color, _ := s.hub.identity(c)
	s.hub.sendToUser(in.To, outboundEvent{
		Type: "dm_message", From: from, Color: color, Payload: in.Payload, Timestamp: time.Now().UnixMilli(), Image: in.Image,
	})
}

// ---- rooms ----

func (s *server) roomJoinedEvent(r *roomRecord, username string) outboundEvent {
	history, err := s.db.recentHistory(r.ID, s.historyLimit)
	if err != nil {
		log.Printf("history for %s: %v", r.ID, err)
	}
	trimHistoryImages(history, historyImages)
	info := r.info(s.db.memberCount(r.ID), true)
	ev := outboundEvent{Type: "room_joined", Room: r.ID, Info: &info, Messages: history}
	if r.Kind == "game" {
		ev.Game = s.hub.gameInfo(r.ID)
	}
	return ev
}

// trimHistoryImages empties all but the newest keep images so joining a room
// with a long image history stays cheap. Clients show the empties as a note.
func trimHistoryImages(history []chatMessage, keep int) {
	for i := len(history) - 1; i >= 0; i-- {
		if !history[i].Image {
			continue
		}
		if keep > 0 {
			keep--
			continue
		}
		history[i].Message = ""
	}
}

// broadcastRoomInfo keeps members' room metadata (e.g. member count) fresh.
func (s *server) broadcastRoomInfo(r *roomRecord) {
	info := r.info(s.db.memberCount(r.ID), true)
	s.hub.broadcastRoom(r.ID, outboundEvent{Type: "room_update", Info: &info})
}

func (s *server) handleRoomCreate(c *client, in *inboundEvent) {
	username, _, _ := s.hub.identity(c)
	kind := strings.ToLower(strings.TrimSpace(in.Kind))
	if kind == "" {
		kind = "chat"
	}
	if kind != "chat" && kind != "game" {
		c.fail("Room kind must be chat or game")
		return
	}

	r := &roomRecord{Kind: kind, Owner: username}
	if in.Private || in.Access != "" {
		r.Name = truncateRunes(in.Name, 32)
		if r.Name == "" {
			c.fail("Room needs a name")
			return
		}
		r.ID = randomHex(6)
		r.Private = true
		// New private rooms are joined only through expiring invites
		// (invite_create). An access token here is the older, permanent
		// room-wide key, still accepted for compatibility.
		if in.Access != "" {
			access, ok := decodeAccess(in.Access)
			if !ok {
				c.fail("Invalid access token")
				return
			}
			r.Salt = make([]byte, 32)
			_, _ = rand.Read(r.Salt)
			r.AccessHash = accessHash(r.Salt, access)
		}
	} else {
		name := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(in.Name, "#")))
		if !publicRoomRe.MatchString(name) {
			c.fail("Public room names are 2-24 chars: a-z 0-9 _ - (must start with a letter or digit)")
			return
		}
		if existing, _ := s.db.room(name); existing != nil {
			c.fail("Room #" + name + " already exists - use /join " + name)
			return
		}
		r.ID, r.Name = name, name
	}

	if err := s.db.createRoom(r, time.Now().UnixMilli()); err != nil {
		log.Printf("create room: %v", err)
		c.fail("Could not create room")
		return
	}
	s.hub.setRoom(username, r.ID, true)
	s.hub.sendToUser(username, s.roomJoinedEvent(r, username))
	log.Printf("room created id=%s kind=%s private=%v by %s", r.ID, r.Kind, r.Private, username)
}

func (s *server) handleRoomJoin(c *client, in *inboundEvent) {
	username, _, _ := s.hub.identity(c)
	room := strings.TrimPrefix(roomOf(in), "#")
	r, err := s.db.room(room)
	if err != nil || r == nil {
		c.fail("No such room: " + room)
		return
	}
	member, _ := s.db.isMember(r.ID, username)
	if !member && r.Private {
		token, ok := decodeAccess(in.Access)
		admitted := false
		if ok {
			admitted, err = s.db.redeemInvite(r.ID, token, time.Now().UnixMilli())
			if err != nil {
				log.Printf("redeem invite for %s: %v", r.ID, err)
			}
			if !admitted && r.AccessHash != nil {
				admitted = subtle.ConstantTimeCompare(accessHash(r.Salt, token), r.AccessHash) == 1
			}
		}
		if !admitted {
			c.fail("Invite is invalid, expired, revoked or used up - ask a member for a new one")
			return
		}
	}
	if !member {
		if _, err := s.db.addMember(r.ID, username, time.Now().UnixMilli()); err != nil {
			c.fail("Could not join room")
			return
		}
		s.hub.notice(r.ID, username+" joined the room")
		s.broadcastRoomInfo(r)
	}
	s.hub.setRoom(username, r.ID, true)
	s.hub.sendToUser(username, s.roomJoinedEvent(r, username))
}

// ---- invites ----

const (
	defaultInviteTTL = 24 * time.Hour
	minInviteTTL     = 5 * time.Minute
	maxInviteTTL     = 30 * 24 * time.Hour
	maxInviteUses    = 1000
)

// privateRoom checks that the event targets a private room the client is in.
func (s *server) privateRoom(c *client, in *inboundEvent) (*roomRecord, string, bool) {
	username, _, _ := s.hub.identity(c)
	room := roomOf(in)
	if !s.hub.inRoom(c, room) {
		c.failRoom(room, "You are not in that room")
		return nil, "", false
	}
	r, _ := s.db.room(room)
	if r == nil || !r.Private {
		c.failRoom(room, "Invites are only for private rooms")
		return nil, "", false
	}
	return r, username, true
}

func (s *server) handleInviteCreate(c *client, in *inboundEvent) {
	r, username, ok := s.privateRoom(c, in)
	if !ok {
		return
	}
	token, ok := decodeAccess(in.Access)
	if !ok {
		c.failRoom(r.ID, "Invalid invite token")
		return
	}
	ttl := defaultInviteTTL
	if in.TTL != 0 {
		ttl = time.Duration(in.TTL) * time.Second
	}
	if ttl < minInviteTTL || ttl > maxInviteTTL {
		c.failRoom(r.ID, "Invite lifetime must be between 5m and 30d")
		return
	}
	if in.Uses < 0 || in.Uses > maxInviteUses {
		c.failRoom(r.ID, "Invite use limit must be 0 (unlimited) to 1000")
		return
	}
	now := time.Now()
	inv := &inviteRecord{
		ID:        randomHex(4),
		RoomID:    r.ID,
		Salt:      make([]byte, 32),
		CreatedBy: username,
		ExpiresAt: now.Add(ttl).UnixMilli(),
		MaxUses:   in.Uses,
	}
	_, _ = rand.Read(inv.Salt)
	inv.TokenHash = accessHash(inv.Salt, token)
	if err := s.db.createInvite(inv, now.UnixMilli()); err != nil {
		log.Printf("create invite: %v", err)
		c.failRoom(r.ID, "Could not create invite")
		return
	}
	_ = c.send(outboundEvent{Type: "invite_created", Room: r.ID, Invite: &inviteInfo{
		ID: inv.ID, CreatedBy: username, ExpiresAt: inv.ExpiresAt, MaxUses: inv.MaxUses,
	}})
}

func (s *server) handleInviteList(c *client, in *inboundEvent) {
	r, _, ok := s.privateRoom(c, in)
	if !ok {
		return
	}
	invites, err := s.db.liveInvites(r.ID, time.Now().UnixMilli())
	if err != nil {
		c.failRoom(r.ID, "Could not list invites")
		return
	}
	_ = c.send(outboundEvent{Type: "invite_list", Room: r.ID, Invites: invites})
}

func (s *server) handleInviteRevoke(c *client, in *inboundEvent) {
	r, username, ok := s.privateRoom(c, in)
	if !ok {
		return
	}
	id := strings.TrimSpace(in.Invite)
	if id == "" {
		c.failRoom(r.ID, "Which invite? Give an id from /invites, or all")
		return
	}
	if id == "all" {
		id = ""
	}
	// The owner may revoke anyone's invites; members only their own.
	onlyBy := username
	if strings.EqualFold(username, r.Owner) {
		onlyBy = ""
	}
	n, err := s.db.revokeInvites(r.ID, id, onlyBy)
	if err != nil {
		c.failRoom(r.ID, "Could not revoke")
		return
	}
	msg := "Revoked " + strconv.FormatInt(n, 10) + " invite(s)"
	if n == 0 {
		msg = "Nothing revoked (unknown id, or not your invite)"
	}
	_ = c.send(outboundEvent{Type: "room_notice", Room: r.ID, Message: msg, Timestamp: time.Now().UnixMilli()})
}

func (s *server) handleRoomLeave(c *client, in *inboundEvent) {
	username, _, _ := s.hub.identity(c)
	room := roomOf(in)
	if room == lobbyID {
		c.fail("You can't leave #" + lobbyID)
		return
	}
	if !s.hub.inRoom(c, room) {
		c.fail("You are not in that room")
		return
	}
	if err := s.db.removeMember(room, username); err != nil {
		c.fail("Could not leave room")
		return
	}
	s.hub.setRoom(username, room, false)
	if s.db.memberCount(room) == 0 {
		// Last one out: nobody can read the history anymore, so drop it
		// before acknowledging, so the room is gone once room_left arrives.
		s.hub.dropGame(room)
		if err := s.db.deleteRoom(room); err != nil {
			log.Printf("delete room %s: %v", room, err)
		}
	} else {
		s.hub.notice(room, username+" left the room")
		if r, _ := s.db.room(room); r != nil {
			s.broadcastRoomInfo(r)
		}
	}
	s.hub.sendToUser(username, outboundEvent{Type: "room_left", Room: room})
}

func (s *server) handleRoomList(c *client, _ *inboundEvent) {
	username, _, _ := s.hub.identity(c)
	rooms, err := s.db.listRooms(username)
	if err != nil {
		c.fail("Could not list rooms")
		return
	}
	_ = c.send(outboundEvent{Type: "room_list", Rooms: rooms})
}

func (s *server) handleRoomMembers(c *client, in *inboundEvent) {
	room := roomOf(in)
	if !s.hub.inRoom(c, room) {
		c.fail("You are not in that room")
		return
	}
	r, _ := s.db.room(room)
	names, err := s.db.roomMembers(room)
	if err != nil || r == nil {
		c.fail("Could not list members")
		return
	}
	members := make([]memberInfo, len(names))
	for i, n := range names {
		members[i] = memberInfo{Username: n, Online: s.hub.isOnline(n), Owner: strings.EqualFold(n, r.Owner)}
	}
	_ = c.send(outboundEvent{Type: "room_members", Room: room, Members: members})
}

// ---- games ----

// gameRoom checks that the event targets a game room the client is in.
func (s *server) gameRoom(c *client, in *inboundEvent) (room, username string, ok bool) {
	username, _, _ = s.hub.identity(c)
	room = roomOf(in)
	if !s.hub.inRoom(c, room) {
		c.failRoom(room, "You are not in that room")
		return "", "", false
	}
	r, _ := s.db.room(room)
	if r == nil || r.Kind != "game" {
		c.failRoom(room, "Games can only be played in game rooms (/create game <name>)")
		return "", "", false
	}
	return room, username, true
}

func (s *server) publishGame(room string, info *gameInfo, notices ...string) {
	for _, n := range notices {
		if n != "" {
			s.hub.notice(room, n)
		}
	}
	if info != nil {
		s.hub.broadcastRoom(room, outboundEvent{Type: "game_state", Game: info})
	}
}

func (s *server) scoreGame(room string, g *gameSession, forfeiter string) {
	if res := g.results(forfeiter); res != nil {
		if err := s.db.recordResults(g.spec.id, res); err != nil {
			log.Printf("record results in %s: %v", room, err)
		}
	}
}

func (s *server) handleGameNew(c *client, in *inboundEvent) {
	room, username, ok := s.gameRoom(c, in)
	if !ok {
		return
	}
	spec := findGameSpec(in.Game)
	if spec == nil {
		c.failRoom(room, "Unknown game. Available: "+gameList())
		return
	}
	var info *gameInfo
	var busy bool
	s.hub.withGame(room, func(g *gameSession) *gameSession {
		if g != nil && !g.over {
			busy = true
			return nil
		}
		ng := newGameSession(spec, username)
		info = ng.info()
		return ng
	})
	if busy {
		c.failRoom(room, "A game is already running here (/forfeit to end it)")
		return
	}
	join := " - /play to join"
	if spec.maxPlayers == 0 {
		join = " - anyone can /move"
	}
	s.publishGame(room, info, username+" started "+spec.title+join, "how to play: "+spec.help)
}

func (s *server) handleGameJoin(c *client, in *inboundEvent) {
	room, username, ok := s.gameRoom(c, in)
	if !ok {
		return
	}
	var info *gameInfo
	var failMsg string
	s.hub.withGame(room, func(g *gameSession) *gameSession {
		if g == nil {
			failMsg = "No game here - start one with /game " + gameSpecs[0].id
			return nil
		}
		if err := g.join(username); err != nil {
			failMsg = err.Error()
			return nil
		}
		info = g.info()
		return nil
	})
	if failMsg != "" {
		c.failRoom(room, failMsg)
		return
	}
	s.publishGame(room, info, username+" joined the game - "+info.Status)
}

func (s *server) handleGameMove(c *client, in *inboundEvent) {
	room, username, ok := s.gameRoom(c, in)
	if !ok {
		return
	}
	var info *gameInfo
	var notice, failMsg string
	s.hub.withGame(room, func(g *gameSession) *gameSession {
		if g == nil {
			failMsg = "No game here - start one with /game " + gameSpecs[0].id
			return nil
		}
		n, err := g.move(username, in.Move)
		if err != nil {
			failMsg = err.Error()
			return nil
		}
		if n != "" {
			notice = username + ": " + n
		}
		info = g.info()
		if g.over {
			s.scoreGame(room, g, "")
		}
		return nil
	})
	if failMsg != "" {
		c.failRoom(room, failMsg)
		return
	}
	final := ""
	if info.Over {
		final = "game over - " + info.Status
	}
	s.publishGame(room, info, notice, final)
}

func (s *server) handleGameQuit(c *client, in *inboundEvent) {
	room, username, ok := s.gameRoom(c, in)
	if !ok {
		return
	}
	var info *gameInfo
	var failMsg string
	s.hub.withGame(room, func(g *gameSession) *gameSession {
		if g == nil || !g.forfeit(username) {
			failMsg = "You are not in a running game"
			return nil
		}
		s.scoreGame(room, g, username)
		info = g.info()
		return nil
	})
	if failMsg != "" {
		c.failRoom(room, failMsg)
		return
	}
	s.publishGame(room, info, "game over - "+info.Status)
}

func (s *server) handleGameState(c *client, in *inboundEvent) {
	room, _, ok := s.gameRoom(c, in)
	if !ok {
		return
	}
	info := s.hub.gameInfo(room)
	if info == nil {
		c.failRoom(room, "No game here - start one with /game <"+strings.Join(gameIDs(), "|")+">")
		return
	}
	_ = c.send(outboundEvent{Type: "game_state", Room: room, Game: info})
}

func gameIDs() []string {
	ids := make([]string, len(gameSpecs))
	for i, g := range gameSpecs {
		ids[i] = g.id
	}
	return ids
}

func (s *server) handleRoll(c *client, in *inboundEvent) {
	username, _, _ := s.hub.identity(c)
	room := roomOf(in)
	if !s.hub.inRoom(c, room) {
		c.failRoom(room, "You are not in that room")
		return
	}
	result, err := rollDice(in.Message)
	if err != nil {
		c.failRoom(room, err.Error())
		return
	}
	s.hub.notice(room, username+" rolled "+result)
}

func (s *server) handleScores(c *client, in *inboundEvent) {
	game := strings.ToLower(strings.TrimSpace(in.Game))
	if game != "" && findGameSpec(game) == nil {
		c.fail("Unknown game. Available: " + gameList())
		return
	}
	rows, err := s.db.topScores(game, 10)
	if err != nil {
		c.fail("Could not load scores")
		return
	}
	_ = c.send(outboundEvent{Type: "scores", Message: game, Scores: rows})
}
