package main

import (
	"crypto/subtle"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "modernc.org/sqlite"
)

const lobbyID = "worldwide"

type store struct {
	db *sql.DB
}

type userRecord struct {
	Username     string
	PasswordHash string
}

type roomRecord struct {
	ID         string
	Name       string
	Kind       string
	Private    bool
	Salt       []byte
	AccessHash []byte
	Owner      string
}

func (r *roomRecord) info(members int, member bool) roomInfo {
	return roomInfo{ID: r.ID, Name: r.Name, Kind: r.Kind, Private: r.Private, Owner: r.Owner, Members: members, Member: member}
}

func defaultDBPath() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return "./chat.db"
	}
	return filepath.Join(home, ".clichat", "db", "chat.db")
}

const schema = `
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

CREATE TABLE IF NOT EXISTS rooms (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'chat',
  private INTEGER NOT NULL DEFAULT 0,
  salt BLOB,
  access_hash BLOB,
  owner TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS room_members (
  room_id TEXT NOT NULL,
  username TEXT NOT NULL COLLATE NOCASE,
  joined_at INTEGER NOT NULL,
  PRIMARY KEY (room_id, username)
);

CREATE TABLE IF NOT EXISTS room_invites (
  id TEXT PRIMARY KEY,
  room_id TEXT NOT NULL,
  salt BLOB NOT NULL,
  token_hash BLOB NOT NULL,
  created_by TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL,
  max_uses INTEGER NOT NULL DEFAULT 0,
  uses INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS user_devices (
  id TEXT PRIMARY KEY,
  username TEXT NOT NULL,
  salt BLOB NOT NULL,
  token_hash BLOB NOT NULL,
  created_at INTEGER NOT NULL,
  last_used INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS game_scores (
  username TEXT NOT NULL COLLATE NOCASE,
  game TEXT NOT NULL,
  wins INTEGER NOT NULL DEFAULT 0,
  losses INTEGER NOT NULL DEFAULT 0,
  draws INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (username, game)
);
`

// Columns added after the first release. ALTER fails harmlessly when the
// column already exists.
var migrations = []string{
	`ALTER TABLE users ADD COLUMN pubkey TEXT NOT NULL DEFAULT ''`,
	`ALTER TABLE messages ADD COLUMN room TEXT NOT NULL DEFAULT 'worldwide'`,
	`ALTER TABLE messages ADD COLUMN encrypted INTEGER NOT NULL DEFAULT 0`,
	`ALTER TABLE messages ADD COLUMN image INTEGER NOT NULL DEFAULT 0`,
}

func openStore(dbPath string) (*store, error) {
	if err := os.MkdirAll(filepath.Dir(dbPath), 0o755); err != nil {
		return nil, err
	}
	db, err := sql.Open("sqlite", dbPath+"?_pragma=busy_timeout(5000)&_pragma=journal_mode(WAL)")
	if err != nil {
		return nil, err
	}
	if _, err = db.Exec(schema); err != nil {
		_ = db.Close()
		return nil, err
	}
	for _, m := range migrations {
		_, _ = db.Exec(m)
	}
	if _, err = db.Exec(`CREATE INDEX IF NOT EXISTS messages_room_id ON messages(room, id)`); err != nil {
		_ = db.Close()
		return nil, err
	}
	_, err = db.Exec(
		`INSERT OR IGNORE INTO rooms (id, name, kind, private, created_at) VALUES (?, ?, 'chat', 0, ?)`,
		lobbyID, lobbyID, time.Now().UnixMilli(),
	)
	if err != nil {
		_ = db.Close()
		return nil, err
	}
	return &store{db: db}, nil
}

func (s *store) close() error { return s.db.Close() }

// ---- users ----

func (s *store) findUser(username string) (*userRecord, error) {
	row := s.db.QueryRow(`SELECT username, password_hash FROM users WHERE lower(username) = lower(?) LIMIT 1`, username)
	var u userRecord
	if err := row.Scan(&u.Username, &u.PasswordHash); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return &u, nil
}

func (s *store) createUser(username, passwordHash string, now int64) error {
	_, err := s.db.Exec(
		`INSERT INTO users (username, password_hash, created_at, last_login) VALUES (?, ?, ?, ?)`,
		username, passwordHash, now, now,
	)
	return err
}

func (s *store) updateLastLogin(username string, now int64) error {
	_, err := s.db.Exec(`UPDATE users SET last_login = ? WHERE lower(username) = lower(?)`, now, username)
	return err
}

// ---- rooms ----

func (s *store) createRoom(r *roomRecord, now int64) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	_, err = tx.Exec(
		`INSERT INTO rooms (id, name, kind, private, salt, access_hash, owner, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
		r.ID, r.Name, r.Kind, r.Private, r.Salt, r.AccessHash, r.Owner, now,
	)
	if err != nil {
		return err
	}
	if _, err = tx.Exec(`INSERT OR IGNORE INTO room_members (room_id, username, joined_at) VALUES (?, ?, ?)`, r.ID, r.Owner, now); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *store) room(id string) (*roomRecord, error) {
	row := s.db.QueryRow(`SELECT id, name, kind, private, salt, access_hash, owner FROM rooms WHERE id = ?`, strings.ToLower(id))
	var r roomRecord
	if err := row.Scan(&r.ID, &r.Name, &r.Kind, &r.Private, &r.Salt, &r.AccessHash, &r.Owner); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	return &r, nil
}

func (s *store) deleteRoom(id string) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for _, q := range []string{
		`DELETE FROM messages WHERE room = ?`,
		`DELETE FROM room_invites WHERE room_id = ?`,
		`DELETE FROM room_members WHERE room_id = ?`,
		`DELETE FROM rooms WHERE id = ?`,
	} {
		if _, err := tx.Exec(q, id); err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *store) addMember(roomID, username string, now int64) (added bool, err error) {
	res, err := s.db.Exec(`INSERT OR IGNORE INTO room_members (room_id, username, joined_at) VALUES (?, ?, ?)`, roomID, username, now)
	if err != nil {
		return false, err
	}
	n, _ := res.RowsAffected()
	return n > 0, nil
}

func (s *store) removeMember(roomID, username string) error {
	_, err := s.db.Exec(`DELETE FROM room_members WHERE room_id = ? AND username = ?`, roomID, username)
	return err
}

func (s *store) isMember(roomID, username string) (bool, error) {
	var one int
	err := s.db.QueryRow(`SELECT 1 FROM room_members WHERE room_id = ? AND username = ?`, roomID, username).Scan(&one)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return err == nil, err
}

func (s *store) memberCount(roomID string) int {
	var n int
	_ = s.db.QueryRow(`SELECT count(*) FROM room_members WHERE room_id = ?`, roomID).Scan(&n)
	return n
}

func (s *store) roomMembers(roomID string) ([]string, error) {
	rows, err := s.db.Query(`SELECT username FROM room_members WHERE room_id = ? ORDER BY joined_at`, roomID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var u string
		if err := rows.Scan(&u); err != nil {
			return nil, err
		}
		out = append(out, u)
	}
	return out, rows.Err()
}

// userRooms returns every room the user is a member of, lobby first.
func (s *store) userRooms(username string) ([]*roomRecord, error) {
	rows, err := s.db.Query(`
SELECT r.id, r.name, r.kind, r.private, r.owner FROM rooms r
JOIN room_members m ON m.room_id = r.id
WHERE m.username = ?
ORDER BY r.id != ?, m.joined_at`, username, lobbyID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []*roomRecord
	for rows.Next() {
		var r roomRecord
		if err := rows.Scan(&r.ID, &r.Name, &r.Kind, &r.Private, &r.Owner); err != nil {
			return nil, err
		}
		out = append(out, &r)
	}
	return out, rows.Err()
}

// listRooms returns public rooms plus private rooms the user belongs to.
func (s *store) listRooms(username string) ([]roomInfo, error) {
	rows, err := s.db.Query(`
SELECT r.id, r.name, r.kind, r.private, r.owner,
       (SELECT count(*) FROM room_members WHERE room_id = r.id),
       EXISTS (SELECT 1 FROM room_members WHERE room_id = r.id AND username = ?)
FROM rooms r
WHERE r.private = 0 OR EXISTS (SELECT 1 FROM room_members WHERE room_id = r.id AND username = ?)
ORDER BY r.id != ?, r.kind, r.name`, username, username, lobbyID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []roomInfo
	for rows.Next() {
		var ri roomInfo
		if err := rows.Scan(&ri.ID, &ri.Name, &ri.Kind, &ri.Private, &ri.Owner, &ri.Members, &ri.Member); err != nil {
			return nil, err
		}
		out = append(out, ri)
	}
	return out, rows.Err()
}

// ---- invites ----

type inviteRecord struct {
	ID        string
	RoomID    string
	Salt      []byte
	TokenHash []byte
	CreatedBy string
	ExpiresAt int64
	MaxUses   int
}

func (s *store) createInvite(inv *inviteRecord, now int64) error {
	_, err := s.db.Exec(
		`INSERT INTO room_invites (id, room_id, salt, token_hash, created_by, created_at, expires_at, max_uses)
		 VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
		inv.ID, inv.RoomID, inv.Salt, inv.TokenHash, inv.CreatedBy, now, inv.ExpiresAt, inv.MaxUses,
	)
	return err
}

// pruneInvites drops invites that expired or ran out of uses.
func (s *store) pruneInvites(now int64) {
	_, _ = s.db.Exec(`DELETE FROM room_invites WHERE expires_at <= ? OR (max_uses > 0 AND uses >= max_uses)`, now)
}

// redeemInvite consumes one use of a live invite matching token, atomically.
func (s *store) redeemInvite(roomID string, token []byte, now int64) (bool, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return false, err
	}
	defer tx.Rollback()
	rows, err := tx.Query(
		`SELECT id, salt, token_hash FROM room_invites
		 WHERE room_id = ? AND expires_at > ? AND (max_uses = 0 OR uses < max_uses)`, roomID, now)
	if err != nil {
		return false, err
	}
	match := ""
	for rows.Next() {
		var id string
		var salt, hash []byte
		if err := rows.Scan(&id, &salt, &hash); err != nil {
			rows.Close()
			return false, err
		}
		if subtle.ConstantTimeCompare(accessHash(salt, token), hash) == 1 {
			match = id
		}
	}
	rows.Close()
	if match == "" {
		return false, rows.Err()
	}
	if _, err := tx.Exec(`UPDATE room_invites SET uses = uses + 1 WHERE id = ?`, match); err != nil {
		return false, err
	}
	return true, tx.Commit()
}

func (s *store) liveInvites(roomID string, now int64) ([]inviteInfo, error) {
	s.pruneInvites(now)
	rows, err := s.db.Query(
		`SELECT id, created_by, expires_at, max_uses, uses FROM room_invites WHERE room_id = ? ORDER BY expires_at`, roomID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []inviteInfo
	for rows.Next() {
		var i inviteInfo
		if err := rows.Scan(&i.ID, &i.CreatedBy, &i.ExpiresAt, &i.MaxUses, &i.Uses); err != nil {
			return nil, err
		}
		out = append(out, i)
	}
	return out, rows.Err()
}

// revokeInvites deletes one invite (id) or all of them (id == ""), limited to
// those created by onlyBy unless it is empty. Revoking all as the owner also
// disables the room's legacy never-expiring access hash.
func (s *store) revokeInvites(roomID, id, onlyBy string) (int64, error) {
	q := `DELETE FROM room_invites WHERE room_id = ?`
	args := []any{roomID}
	if id != "" {
		q += ` AND id = ?`
		args = append(args, id)
	}
	if onlyBy != "" {
		q += ` AND created_by = ?`
		args = append(args, onlyBy)
	}
	res, err := s.db.Exec(q, args...)
	if err != nil {
		return 0, err
	}
	n, _ := res.RowsAffected()
	if id == "" && onlyBy == "" {
		if res, err := s.db.Exec(`UPDATE rooms SET access_hash = NULL WHERE id = ? AND access_hash IS NOT NULL`, roomID); err == nil {
			legacy, _ := res.RowsAffected()
			n += legacy
		}
	}
	return n, nil
}

// ---- messages ----

func (s *store) saveMessage(room string, msg chatMessage) error {
	_, err := s.db.Exec(
		`INSERT INTO messages (room, username, message, color, timestamp, encrypted, image) VALUES (?, ?, ?, ?, ?, ?, ?)`,
		room, msg.Username, msg.Message, msg.Color, msg.Timestamp, msg.Encrypted, msg.Image,
	)
	return err
}

func (s *store) recentHistory(room string, limit int) ([]chatMessage, error) {
	rows, err := s.db.Query(
		`SELECT username, message, color, timestamp, encrypted, image FROM messages WHERE room = ? ORDER BY id DESC LIMIT ?`,
		room, limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	items := make([]chatMessage, 0, limit)
	for rows.Next() {
		var m chatMessage
		if err := rows.Scan(&m.Username, &m.Message, &m.Color, &m.Timestamp, &m.Encrypted, &m.Image); err != nil {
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

// ---- scores ----

type outcome string

const (
	outcomeWin  outcome = "wins"
	outcomeLoss outcome = "losses"
	outcomeDraw outcome = "draws"
)

func (s *store) recordResults(game string, results map[string]outcome) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for user, col := range results {
		// col is one of the outcome constants above, never user input.
		_, err := tx.Exec(
			`INSERT INTO game_scores (username, game, `+string(col)+`) VALUES (?, ?, 1)
			 ON CONFLICT(username, game) DO UPDATE SET `+string(col)+` = `+string(col)+` + 1`,
			user, game,
		)
		if err != nil {
			return err
		}
	}
	return tx.Commit()
}

func (s *store) topScores(game string, limit int) ([]scoreRow, error) {
	q := `SELECT username, game, wins, losses, draws FROM game_scores`
	args := []any{}
	if game != "" {
		q += ` WHERE game = ?`
		args = append(args, game)
	}
	q += ` ORDER BY wins DESC, losses ASC, username LIMIT ?`
	args = append(args, limit)
	rows, err := s.db.Query(q, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []scoreRow
	for rows.Next() {
		var r scoreRow
		if err := rows.Scan(&r.Username, &r.Game, &r.Wins, &r.Losses, &r.Draws); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ---- devices (password recovery) ----

type deviceRecord struct {
	ID        string
	Salt      []byte
	TokenHash []byte
	CreatedAt int64
	LastUsed  int64
}

func (s *store) userDevices(username string) ([]deviceRecord, error) {
	rows, err := s.db.Query(
		`SELECT id, salt, token_hash, created_at, last_used FROM user_devices
		 WHERE lower(username) = lower(?) ORDER BY last_used DESC`, username)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []deviceRecord
	for rows.Next() {
		var d deviceRecord
		if err := rows.Scan(&d.ID, &d.Salt, &d.TokenHash, &d.CreatedAt, &d.LastUsed); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// addDevice stores a device and keeps only the max most recently used ones.
func (s *store) addDevice(username string, d deviceRecord, max int) error {
	if _, err := s.db.Exec(
		`INSERT INTO user_devices (id, username, salt, token_hash, created_at, last_used) VALUES (?, ?, ?, ?, ?, ?)`,
		d.ID, username, d.Salt, d.TokenHash, d.CreatedAt, d.LastUsed,
	); err != nil {
		return err
	}
	_, err := s.db.Exec(
		`DELETE FROM user_devices WHERE lower(username) = lower(?) AND id NOT IN
		 (SELECT id FROM user_devices WHERE lower(username) = lower(?) ORDER BY last_used DESC LIMIT ?)`,
		username, username, max)
	return err
}

func (s *store) touchDevice(id string, now int64) error {
	_, err := s.db.Exec(`UPDATE user_devices SET last_used = ? WHERE id = ?`, now, id)
	return err
}

// removeDevices deletes one device (id) or all of them (id == "").
func (s *store) removeDevices(username, id string) (int64, error) {
	var res interface{ RowsAffected() (int64, error) }
	var err error
	if id == "" {
		res, err = s.db.Exec(`DELETE FROM user_devices WHERE lower(username) = lower(?)`, username)
	} else {
		res, err = s.db.Exec(`DELETE FROM user_devices WHERE lower(username) = lower(?) AND id = ?`, username, id)
	}
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

func (s *store) setPassword(username, hash string) error {
	_, err := s.db.Exec(`UPDATE users SET password_hash = ? WHERE lower(username) = lower(?)`, hash, username)
	return err
}
