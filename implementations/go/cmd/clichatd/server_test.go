package main

import (
	"crypto/rand"
	"encoding/hex"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestTicTacToeWin(t *testing.T) {
	g := newGameSession(findGameSpec("ttt"), "alice")
	if err := g.join("bob"); err != nil {
		t.Fatal(err)
	}
	for _, m := range []struct{ who, sq string }{{"alice", "1"}, {"bob", "4"}, {"alice", "2"}, {"bob", "5"}} {
		if _, err := g.move(m.who, m.sq); err != nil {
			t.Fatalf("%s %s: %v", m.who, m.sq, err)
		}
	}
	if _, err := g.move("bob", "6"); err == nil {
		t.Fatal("bob moved out of turn")
	}
	if _, err := g.move("alice", "3"); err != nil {
		t.Fatal(err)
	}
	if !g.over || g.status != "alice wins!" {
		t.Fatalf("over=%v status=%q", g.over, g.status)
	}
	res := g.results("")
	if res["alice"] != outcomeWin || res["bob"] != outcomeLoss {
		t.Fatalf("results %v", res)
	}
}

func TestConnectFourVertical(t *testing.T) {
	g := newGameSession(findGameSpec("c4"), "a")
	_ = g.join("b")
	for i := 0; i < 3; i++ {
		_, _ = g.move("a", "1")
		_, _ = g.move("b", "2")
	}
	_, _ = g.move("a", "1")
	if over, w := g.engine.outcome(); !over || w != 0 {
		t.Fatalf("over=%v winner=%d\n%s", over, w, g.engine.board(g.players))
	}
}

func TestRPSBestOfThree(t *testing.T) {
	g := newGameSession(findGameSpec("rps"), "a")
	_ = g.join("b")
	for i := 0; i < 2; i++ {
		if _, err := g.move("a", "rock"); err != nil {
			t.Fatal(err)
		}
		if _, err := g.move("a", "paper"); err == nil {
			t.Fatal("picked twice in one round")
		}
		if _, err := g.move("b", "s"); err != nil {
			t.Fatal(err)
		}
	}
	if !g.over || g.status != "a wins!" {
		t.Fatalf("status %q", g.status)
	}
}

func TestGuessOpenToAll(t *testing.T) {
	g := newGameSession(findGameSpec("guess"), "host")
	target := g.engine.(*guessNumber).target
	if _, err := g.move("someone", "101"); err == nil {
		t.Fatal("accepted out of range guess")
	}
	if _, err := g.move("someone", strconv.Itoa(target)); err != nil {
		t.Fatal(err)
	}
	if !g.over || g.status != "someone wins!" {
		t.Fatalf("status %q", g.status)
	}
}

func TestRollDice(t *testing.T) {
	if _, err := rollDice("2d6"); err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"0d6", "2d1", "21d6", "xd6", "6"} {
		if _, err := rollDice(bad); err == nil {
			t.Errorf("rollDice(%q) should fail", bad)
		}
	}
}

func TestRateLimiter(t *testing.T) {
	r := rateLimiter{max: 2, window: time.Minute}
	now := time.Now()
	if ok, _ := r.allow(now); !ok {
		t.Fatal()
	}
	if ok, _ := r.allow(now); !ok {
		t.Fatal()
	}
	if ok, wait := r.allow(now); ok || wait <= 0 {
		t.Fatalf("third call ok=%v wait=%v", ok, wait)
	}
	if ok, _ := r.allow(now.Add(61 * time.Second)); !ok {
		t.Fatal("window did not slide")
	}
}

func TestTruncateRunes(t *testing.T) {
	if got := truncateRunes("héllo", 2); got != "h" {
		t.Fatalf("got %q", got)
	}
}

// ---- end to end over a real websocket ----

type testClient struct {
	t    *testing.T
	conn *websocket.Conn
}

func dial(t *testing.T, url string) *testClient {
	t.Helper()
	conn, _, err := websocket.DefaultDialer.Dial(url, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return &testClient{t, conn}
}

func (c *testClient) send(ev inboundEvent) {
	c.t.Helper()
	if err := c.conn.WriteJSON(ev); err != nil {
		c.t.Fatal(err)
	}
}

// expect reads events until one of the given type arrives.
func (c *testClient) expect(typ string) outboundEvent {
	c.t.Helper()
	_ = c.conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	for {
		var ev outboundEvent
		if err := c.conn.ReadJSON(&ev); err != nil {
			c.t.Fatalf("waiting for %s: %v", typ, err)
		}
		if ev.Type == typ {
			return ev
		}
	}
}

func (c *testClient) register(name string) {
	c.t.Helper()
	c.send(inboundEvent{Type: "auth_register", Username: name, Password: "secret123"})
	if ev := c.expect("auth_result"); !ev.Success {
		c.t.Fatalf("register %s: %s", name, ev.Message)
	}
	// Every login starts by joining the lobby.
	if ev := c.expect("room_joined"); ev.Room != lobbyID {
		c.t.Fatalf("first room %q", ev.Room)
	}
}

func startServer(t *testing.T) string {
	url, _ := startServerDB(t)
	return url
}

func startServerDB(t *testing.T) (string, *store) {
	db, err := openStore(filepath.Join(t.TempDir(), "chat.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.close() })
	s := &server{hub: newHub(), db: db, historyLimit: 50, rateLimitMsg: "slow"}
	ts := httptest.NewServer(httpHandler(s))
	t.Cleanup(ts.Close)
	return "ws" + strings.TrimPrefix(ts.URL, "http") + "/ws", db
}

func randomToken() string {
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	return hex.EncodeToString(raw)
}

// invite asks c to mint an invite for room and returns its token and id.
func (c *testClient) invite(room string, ttl int64, uses int) (token, id string) {
	c.t.Helper()
	token = randomToken()
	c.send(inboundEvent{Type: "invite_create", Room: room, Access: token, TTL: ttl, Uses: uses})
	ev := c.expect("invite_created")
	return token, ev.Invite.ID
}

func TestPrivateRoomAndGameFlow(t *testing.T) {
	url := startServer(t)
	alice, bob, eve := dial(t, url), dial(t, url), dial(t, url)
	alice.register("alice")
	bob.register("bob")
	eve.register("eve")

	alice.send(inboundEvent{Type: "room_create", Name: "Poker Night", Kind: "game", Private: true})
	created := alice.expect("room_joined")
	if !created.Info.Private || created.Info.Kind != "game" {
		t.Fatalf("bad room %+v", created.Info)
	}
	room := created.Room
	access, _ := alice.invite(room, 0, 0)

	// Wrong token is rejected, right token admits.
	eve.send(inboundEvent{Type: "room_join", Room: room, Access: strings.Repeat("00", 32)})
	if ev := eve.expect("error"); !strings.Contains(ev.Message, "invalid") {
		t.Fatalf("eve got %q", ev.Message)
	}
	bob.send(inboundEvent{Type: "room_join", Room: room, Access: access})
	if ev := bob.expect("room_joined"); ev.Room != room {
		t.Fatalf("bob joined %q", ev.Room)
	}

	// Plaintext is refused in private rooms; ciphertext is relayed as-is.
	bob.send(inboundEvent{Type: "chat_message", Room: room, Message: "oops plaintext"})
	if ev := bob.expect("error"); !strings.Contains(ev.Message, "encrypted") {
		t.Fatalf("got %q", ev.Message)
	}
	bob.send(inboundEvent{Type: "chat_message", Room: room, Message: "Y2lwaGVydGV4dA==", Encrypted: true})
	if ev := alice.expect("chat_message"); ev.Room != room || !ev.Encrypted || ev.Message != "Y2lwaGVydGV4dA==" {
		t.Fatalf("alice got %+v", ev)
	}

	// Eve is not a member, so she can't post either.
	eve.send(inboundEvent{Type: "chat_message", Room: room, Message: "x", Encrypted: true})
	eve.expect("error")

	// A full game of tic-tac-toe, scored at the end.
	// Every game_state is broadcast to both players, so each drains one per step.
	alice.send(inboundEvent{Type: "game_new", Room: room, Game: "ttt"})
	alice.expect("game_state")
	bob.expect("game_state")
	bob.send(inboundEvent{Type: "game_join", Room: room})
	if st := bob.expect("game_state"); st.Game.Turn != "alice" {
		t.Fatalf("turn %q", st.Game.Turn)
	}
	alice.expect("game_state")
	for i, m := range []string{"1", "4", "2", "5", "3"} {
		who := alice
		if i%2 == 1 {
			who = bob
		}
		who.send(inboundEvent{Type: "game_move", Room: room, Move: m})
		st := alice.expect("game_state")
		bob.expect("game_state")
		if i == 4 && (!st.Game.Over || st.Game.Status != "alice wins!") {
			t.Fatalf("final %+v", st.Game)
		}
	}
	alice.send(inboundEvent{Type: "scores", Game: "ttt"})
	sc := alice.expect("scores")
	if len(sc.Scores) != 2 || sc.Scores[0].Username != "alice" || sc.Scores[0].Wins != 1 {
		t.Fatalf("scores %+v", sc.Scores)
	}

	// Leaving as the last member deletes the room.
	bob.send(inboundEvent{Type: "room_leave", Room: room})
	bob.expect("room_left")
	alice.send(inboundEvent{Type: "room_leave", Room: room})
	alice.expect("room_left")
	eve.send(inboundEvent{Type: "room_join", Room: room, Access: access})
	if ev := eve.expect("error"); !strings.Contains(ev.Message, "No such room") {
		t.Fatalf("got %q", ev.Message)
	}
}

func TestPublicRoomsAndDMs(t *testing.T) {
	url := startServer(t)
	alice, bob := dial(t, url), dial(t, url)
	alice.register("alice")
	bob.register("bob")

	alice.send(inboundEvent{Type: "room_create", Name: "#Zig"})
	if ev := alice.expect("room_joined"); ev.Room != "zig" {
		t.Fatalf("room %q", ev.Room)
	}
	alice.send(inboundEvent{Type: "room_create", Name: "zig"})
	alice.expect("error")
	bob.send(inboundEvent{Type: "room_join", Room: "zig"})
	bob.expect("room_joined")
	alice.send(inboundEvent{Type: "chat_message", Room: "zig", Message: "hi"})
	if ev := bob.expect("chat_message"); ev.Room != "zig" || ev.Message != "hi" {
		t.Fatalf("%+v", ev)
	}
	bob.send(inboundEvent{Type: "room_list"})
	if ev := bob.expect("room_list"); len(ev.Rooms) != 2 {
		t.Fatalf("rooms %+v", ev.Rooms)
	}
	bob.send(inboundEvent{Type: "dm_message", To: "alice", Payload: "opaque"})
	if ev := alice.expect("dm_message"); ev.From != "bob" || ev.Payload != "opaque" {
		t.Fatalf("%+v", ev)
	}
	bob.send(inboundEvent{Type: "roll", Room: "zig", Message: "3d6"})
	if ev := alice.expect("room_notice"); !strings.HasPrefix(ev.Message, "bob rolled 3d6") {
		t.Fatalf("%q", ev.Message)
	}
}

func TestInviteLifetimeUsesAndRevoke(t *testing.T) {
	url, db := startServerDB(t)
	alice, bob, carol, dave := dial(t, url), dial(t, url), dial(t, url), dial(t, url)
	alice.register("alice")
	bob.register("bob")
	carol.register("carol")
	dave.register("dave")

	alice.send(inboundEvent{Type: "room_create", Name: "club", Private: true})
	room := alice.expect("room_joined").Room
	joinErr := func(c *testClient, token string) string {
		c.send(inboundEvent{Type: "room_join", Room: room, Access: token})
		return c.expect("error").Message
	}

	// Lifetime must be within range.
	for _, ttl := range []int64{60, 31 * 24 * 3600} {
		alice.send(inboundEvent{Type: "invite_create", Room: room, Access: randomToken(), TTL: ttl})
		if ev := alice.expect("error"); !strings.Contains(ev.Message, "between 5m and 30d") {
			t.Fatalf("ttl %d: %q", ttl, ev.Message)
		}
	}

	// Single-use invite admits one person only.
	once, _ := alice.invite(room, 3600, 1)
	bob.send(inboundEvent{Type: "room_join", Room: room, Access: once})
	bob.expect("room_joined")
	if msg := joinErr(carol, once); !strings.Contains(msg, "used up") {
		t.Fatalf("reused single-use invite: %q", msg)
	}

	// An expired invite is refused (simulate time passing in the DB).
	old, _ := alice.invite(room, 600, 0)
	if _, err := db.db.Exec(`UPDATE room_invites SET expires_at = ?`, time.Now().Add(-time.Second).UnixMilli()); err != nil {
		t.Fatal(err)
	}
	if msg := joinErr(carol, old); !strings.Contains(msg, "expired") {
		t.Fatalf("expired invite: %q", msg)
	}

	// Members may revoke only their own invites; the owner may revoke any.
	aliceTok, aliceID := alice.invite(room, 3600, 0)
	bobTok, bobID := bob.invite(room, 3600, 0)
	bob.send(inboundEvent{Type: "invite_revoke", Room: room, Invite: aliceID})
	if ev := bob.expect("room_notice"); !strings.HasPrefix(ev.Message, "Nothing revoked") {
		t.Fatalf("bob revoked alice's invite: %q", ev.Message)
	}
	alice.send(inboundEvent{Type: "invite_list", Room: room})
	if ev := alice.expect("invite_list"); len(ev.Invites) != 2 {
		t.Fatalf("live invites %+v", ev.Invites)
	}
	alice.send(inboundEvent{Type: "invite_revoke", Room: room, Invite: bobID})
	alice.expect("room_notice")
	if msg := joinErr(carol, bobTok); !strings.Contains(msg, "revoked") {
		t.Fatalf("revoked invite: %q", msg)
	}
	carol.send(inboundEvent{Type: "room_join", Room: room, Access: aliceTok})
	carol.expect("room_joined")

	alice.send(inboundEvent{Type: "invite_revoke", Room: room, Invite: "all"})
	alice.expect("room_notice")
	if msg := joinErr(dave, aliceTok); !strings.Contains(msg, "invalid") {
		t.Fatalf("after revoke all: %q", msg)
	}

	// Existing members keep access after their invite is gone.
	carol.send(inboundEvent{Type: "chat_message", Room: room, Message: "c3RpbGwgaGVyZQ==", Encrypted: true})
	if ev := alice.expect("chat_message"); ev.Username != "carol" {
		t.Fatalf("%+v", ev)
	}
}

func TestImages(t *testing.T) {
	url := startServer(t)
	alice, bob := dial(t, url), dial(t, url)
	alice.register("alice")
	bob.register("bob")

	blob := strings.Repeat("A", 40*1024) // bigger than any text message
	alice.send(inboundEvent{Type: "chat_message", Message: blob, Image: true})
	if ev := bob.expect("chat_message"); !ev.Image || ev.Message != blob {
		t.Fatalf("image relayed as image=%v len=%d", ev.Image, len(ev.Message))
	}
	alice.send(inboundEvent{Type: "chat_message", Message: strings.Repeat("A", maxImageLen+1), Image: true})
	alice.expect("error")

	bob.send(inboundEvent{Type: "dm_message", To: "alice", Payload: blob, Image: true})
	if ev := alice.expect("dm_message"); !ev.Image || ev.Payload != blob {
		t.Fatalf("dm image=%v len=%d", ev.Image, len(ev.Payload))
	}

	// Rejoining replays history with only the newest images kept.
	hist := []chatMessage{{Image: true, Message: "old"}, {Message: "text"}, {Image: true, Message: "new"}}
	trimHistoryImages(hist, 1)
	if hist[0].Message != "" || hist[1].Message != "text" || hist[2].Message != "new" {
		t.Fatalf("%+v", hist)
	}
}

func TestDeviceRecovery(t *testing.T) {
	url := startServer(t)
	alice := dial(t, url)
	alice.register("alice")
	device := randomToken()
	alice.send(inboundEvent{Type: "device_enroll", Access: device})
	alice.send(inboundEvent{Type: "device_enroll", Access: device}) // same device twice: one entry
	alice.send(inboundEvent{Type: "device_list", Access: device})
	if ev := alice.expect("device_list"); len(ev.Devices) != 1 || !ev.Devices[0].Current {
		t.Fatalf("devices %+v", ev.Devices)
	}

	// A device that was never used with the account cannot recover it.
	mallory := dial(t, url)
	mallory.send(inboundEvent{Type: "auth_recover", Username: "alice", Access: randomToken(), Password: "stolen1"})
	if ev := mallory.expect("auth_result"); ev.Success {
		t.Fatal("unknown device recovered the account")
	}

	// Alice's device sets a new password and is logged in.
	again := dial(t, url)
	again.send(inboundEvent{Type: "auth_recover", Username: "ALICE", Access: device, Password: "newpass1"})
	if ev := again.expect("auth_result"); !ev.Success || ev.Username != "alice" {
		t.Fatalf("recovery: %+v", ev)
	}
	fresh := dial(t, url)
	fresh.send(inboundEvent{Type: "auth_login", Username: "alice", Password: "newpass1"})
	if ev := fresh.expect("auth_result"); !ev.Success {
		t.Fatalf("login with recovered password: %q", ev.Message)
	}

	// Forgetting the device disables recovery from it.
	fresh.send(inboundEvent{Type: "device_forget", Device: "all"})
	if ev := fresh.expect("device_list"); len(ev.Devices) != 0 {
		t.Fatalf("devices after forget %+v", ev.Devices)
	}
	late := dial(t, url)
	late.send(inboundEvent{Type: "auth_recover", Username: "alice", Access: device, Password: "another1"})
	if ev := late.expect("auth_result"); ev.Success {
		t.Fatal("forgotten device still recovered the account")
	}
}
