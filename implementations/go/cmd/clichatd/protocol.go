package main

// Wire protocol: one JSON object per websocket text message. Every event has a
// "type"; room-scoped events carry the room id in "room" (defaults to the
// public lobby when omitted, which keeps old clients working).

type inboundEvent struct {
	Type      string `json:"type"`
	Username  string `json:"username,omitempty"`
	Password  string `json:"password,omitempty"`
	Message   string `json:"message,omitempty"`
	To        string `json:"to,omitempty"`
	Payload   string `json:"payload,omitempty"`
	Pubkey    string `json:"pubkey,omitempty"`
	Room      string `json:"room,omitempty"`
	Name      string `json:"name,omitempty"`
	Kind      string `json:"kind,omitempty"`
	Access    string `json:"access,omitempty"` // hex, 32 bytes: invite token
	Private   bool   `json:"private,omitempty"`
	TTL       int64  `json:"ttl,omitempty"`    // invite lifetime in seconds
	Uses      int    `json:"uses,omitempty"`   // invite use limit, 0 = unlimited
	Invite    string `json:"invite,omitempty"` // invite id, or "all"
	Game      string `json:"game,omitempty"`
	Move      string `json:"move,omitempty"`
	Encrypted bool   `json:"encrypted,omitempty"`
	Image     bool   `json:"image,omitempty"` // message/payload is a clichat image blob
	Device    string `json:"device,omitempty"` // device id, or "all" (device_forget)
}

type outboundEvent struct {
	Type       string        `json:"type"`
	Success    bool          `json:"success,omitempty"`
	Message    string        `json:"message,omitempty"`
	Username   string        `json:"username,omitempty"`
	Color      string        `json:"color,omitempty"`
	Timestamp  int64         `json:"timestamp,omitempty"`
	Messages   []chatMessage `json:"messages,omitempty"`
	Users      []onlineUser  `json:"users,omitempty"`
	From       string        `json:"from,omitempty"`
	To         string        `json:"to,omitempty"`
	Payload    string        `json:"payload,omitempty"`
	Pubkey     string        `json:"pubkey,omitempty"`
	Room       string        `json:"room,omitempty"`
	Info       *roomInfo     `json:"info,omitempty"`
	Rooms      []roomInfo    `json:"rooms,omitempty"`
	Members    []memberInfo  `json:"members,omitempty"`
	Game       *gameInfo     `json:"game,omitempty"`
	Scores     []scoreRow    `json:"scores,omitempty"`
	Invite     *inviteInfo   `json:"invite,omitempty"`
	Invites    []inviteInfo  `json:"invites,omitempty"`
	Encrypted  bool          `json:"encrypted,omitempty"`
	Image      bool          `json:"image,omitempty"`
	Devices    []deviceInfo  `json:"devices,omitempty"`
	RetryAfter int64         `json:"retry_after,omitempty"` // seconds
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
	Encrypted bool   `json:"encrypted,omitempty"`
	Image     bool   `json:"image,omitempty"`
}

type roomInfo struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Kind    string `json:"kind"` // "chat" | "game"
	Private bool   `json:"private,omitempty"`
	Owner   string `json:"owner,omitempty"`
	Members int    `json:"members"`
	Member  bool   `json:"member,omitempty"`
}

type memberInfo struct {
	Username string `json:"username"`
	Online   bool   `json:"online,omitempty"`
	Owner    bool   `json:"owner,omitempty"`
}

type gameInfo struct {
	Name    string   `json:"name"`
	Board   string   `json:"board"`
	Players []string `json:"players"`
	Turn    string   `json:"turn,omitempty"`
	Status  string   `json:"status"`
	Over    bool     `json:"over,omitempty"`
}

type inviteInfo struct {
	ID        string `json:"id"`
	CreatedBy string `json:"created_by"`
	ExpiresAt int64  `json:"expires_at"` // unix ms
	MaxUses   int    `json:"max_uses,omitempty"`
	Uses      int    `json:"uses"`
}

type scoreRow struct {
	Username string `json:"username"`
	Game     string `json:"game"`
	Wins     int    `json:"wins"`
	Losses   int    `json:"losses"`
	Draws    int    `json:"draws"`
}

// deviceInfo describes a device that can recover an account. The device's
// secret never leaves it; the server keeps only a salted BLAKE3 of a token
// derived from it.
type deviceInfo struct {
	ID        string `json:"id"`
	CreatedAt int64  `json:"created_at"` // unix ms
	LastUsed  int64  `json:"last_used"`  // unix ms
	Current   bool   `json:"current,omitempty"`
}
