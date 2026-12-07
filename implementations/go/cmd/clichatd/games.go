package main

import (
	"errors"
	"fmt"
	"math/rand/v2"
	"strconv"
	"strings"
)

// A gameEngine holds the rules of one game. Sessions (who is playing, whether
// it started) live in gameSession; engines only see player indexes.
type gameEngine interface {
	// move applies a move by player p and returns a public notice (may be "").
	move(p int, arg string) (string, error)
	board(players []string) string
	// turn returns the index of the player to move, or -1 when any player may act.
	turn() int
	// outcome reports whether the game is over; winner is -1 for a draw.
	outcome() (over bool, winner int)
}

type gameSpec struct {
	id         string
	title      string
	help       string
	minPlayers int
	maxPlayers int // 0 = anyone in the room may join by moving
	create     func() gameEngine
}

var gameSpecs = []gameSpec{
	{"ttt", "tic-tac-toe", "move 1-9 (1 = top-left, 9 = bottom-right)", 2, 2, func() gameEngine { return &ticTacToe{} }},
	{"c4", "connect four", "move 1-7 (column)", 2, 2, func() gameEngine { return &connectFour{} }},
	{"rps", "rock paper scissors (best of 3)", "move rock|paper|scissors (or r/p/s); picks stay hidden", 2, 2, func() gameEngine { return &rockPaperScissors{} }},
	{"guess", "guess the number (1-100)", "move <number>; anyone in the room can guess", 1, 0, func() gameEngine { return &guessNumber{target: 1 + rand.IntN(100)} }},
}

func findGameSpec(id string) *gameSpec {
	id = strings.ToLower(strings.TrimSpace(id))
	for i := range gameSpecs {
		if gameSpecs[i].id == id {
			return &gameSpecs[i]
		}
	}
	return nil
}

func gameList() string {
	parts := make([]string, len(gameSpecs))
	for i, g := range gameSpecs {
		parts[i] = g.id + " (" + g.title + ")"
	}
	return strings.Join(parts, ", ")
}

type gameSession struct {
	spec    *gameSpec
	engine  gameEngine
	players []string
	started bool
	over    bool
	status  string
}

func newGameSession(spec *gameSpec, starter string) *gameSession {
	g := &gameSession{spec: spec, engine: spec.create(), players: []string{starter}}
	if len(g.players) >= spec.minPlayers {
		g.started = true
	}
	g.refreshStatus()
	return g
}

func (g *gameSession) playerIndex(user string) int {
	for i, p := range g.players {
		if strings.EqualFold(p, user) {
			return i
		}
	}
	return -1
}

func (g *gameSession) join(user string) error {
	switch {
	case g.over:
		return errors.New("game is over; start a new one with /game")
	case g.playerIndex(user) >= 0:
		return errors.New("you are already playing")
	case g.spec.maxPlayers > 0 && len(g.players) >= g.spec.maxPlayers:
		return errors.New("game is full")
	}
	g.players = append(g.players, user)
	if len(g.players) >= g.spec.minPlayers {
		g.started = true
	}
	g.refreshStatus()
	return nil
}

func (g *gameSession) move(user, arg string) (string, error) {
	if g.over {
		return "", errors.New("game is over; start a new one with /game")
	}
	p := g.playerIndex(user)
	if p < 0 {
		if g.spec.maxPlayers != 0 {
			return "", errors.New("you are not playing; use /play to join")
		}
		if err := g.join(user); err != nil {
			return "", err
		}
		p = len(g.players) - 1
	}
	if !g.started {
		return "", errors.New("waiting for an opponent (/play)")
	}
	if t := g.engine.turn(); t >= 0 && t != p {
		return "", fmt.Errorf("not your turn; waiting for %s", g.players[t])
	}
	notice, err := g.engine.move(p, strings.TrimSpace(arg))
	if err != nil {
		return "", err
	}
	g.refreshStatus()
	return notice, nil
}

// forfeit ends the game with user losing. Returns false if the user is not a player.
func (g *gameSession) forfeit(user string) bool {
	p := g.playerIndex(user)
	if p < 0 || g.over {
		return false
	}
	g.over = true
	if !g.started || len(g.players) < 2 {
		g.status = user + " cancelled the game"
		return true
	}
	g.status = user + " forfeited"
	return true
}

func (g *gameSession) refreshStatus() {
	if !g.started {
		g.status = fmt.Sprintf("waiting for players (%d/%d) - /play to join", len(g.players), g.spec.minPlayers)
		return
	}
	over, winner := g.engine.outcome()
	if over {
		g.over = true
		if winner < 0 {
			g.status = "draw!"
		} else {
			g.status = g.players[winner] + " wins!"
		}
		return
	}
	if t := g.engine.turn(); t >= 0 {
		g.status = g.players[t] + " to move"
	} else {
		g.status = "anyone may move"
	}
}

// results maps each player to their outcome; nil when the game should not be scored.
func (g *gameSession) results(forfeiter string) map[string]outcome {
	if !g.over || len(g.players) < 2 {
		return nil
	}
	res := make(map[string]outcome, len(g.players))
	if forfeiter != "" {
		for _, p := range g.players {
			res[p] = outcomeWin
		}
		res[g.players[g.playerIndex(forfeiter)]] = outcomeLoss
		return res
	}
	_, winner := g.engine.outcome()
	for i, p := range g.players {
		switch {
		case winner < 0:
			res[p] = outcomeDraw
		case i == winner:
			res[p] = outcomeWin
		default:
			res[p] = outcomeLoss
		}
	}
	return res
}

func (g *gameSession) info() *gameInfo {
	gi := &gameInfo{
		Name:    g.spec.id,
		Board:   g.engine.board(g.players),
		Players: append([]string(nil), g.players...),
		Status:  g.status,
		Over:    g.over,
	}
	if g.started && !g.over {
		if t := g.engine.turn(); t >= 0 {
			gi.Turn = g.players[t]
		}
	}
	return gi
}

func parseIndex(arg string, max int) (int, error) {
	n, err := strconv.Atoi(arg)
	if err != nil || n < 1 || n > max {
		return 0, fmt.Errorf("move must be a number 1-%d", max)
	}
	return n - 1, nil
}

func playerName(players []string, i int) string {
	if i < len(players) {
		return players[i]
	}
	return "?"
}

// ---- tic-tac-toe ----

type ticTacToe struct {
	cells [9]int8 // 0 empty, 1 = X (player 0), 2 = O (player 1)
	moves int
}

var tttLines = [8][3]int{{0, 1, 2}, {3, 4, 5}, {6, 7, 8}, {0, 3, 6}, {1, 4, 7}, {2, 5, 8}, {0, 4, 8}, {2, 4, 6}}

func (t *ticTacToe) move(p int, arg string) (string, error) {
	i, err := parseIndex(arg, 9)
	if err != nil {
		return "", err
	}
	if t.cells[i] != 0 {
		return "", errors.New("that square is taken")
	}
	t.cells[i] = int8(p + 1)
	t.moves++
	return "", nil
}

func (t *ticTacToe) turn() int { return t.moves % 2 }

func (t *ticTacToe) outcome() (bool, int) {
	for _, l := range tttLines {
		if v := t.cells[l[0]]; v != 0 && v == t.cells[l[1]] && v == t.cells[l[2]] {
			return true, int(v - 1)
		}
	}
	return t.moves == 9, -1
}

func (t *ticTacToe) board(players []string) string {
	var b strings.Builder
	for r := 0; r < 3; r++ {
		for c := 0; c < 3; c++ {
			i := r*3 + c
			cell := strconv.Itoa(i + 1)
			switch t.cells[i] {
			case 1:
				cell = "X"
			case 2:
				cell = "O"
			}
			b.WriteString(" " + cell + " ")
			if c < 2 {
				b.WriteString("│")
			}
		}
		b.WriteString("\n")
		if r < 2 {
			b.WriteString("───┼───┼───\n")
		}
	}
	fmt.Fprintf(&b, "X = %s   O = %s", playerName(players, 0), playerName(players, 1))
	return b.String()
}

// ---- connect four ----

const c4Cols, c4Rows = 7, 6

type connectFour struct {
	grid  [c4Rows][c4Cols]int8 // row 0 is the top
	moves int
}

func (c *connectFour) move(p int, arg string) (string, error) {
	col, err := parseIndex(arg, c4Cols)
	if err != nil {
		return "", err
	}
	for r := c4Rows - 1; r >= 0; r-- {
		if c.grid[r][col] == 0 {
			c.grid[r][col] = int8(p + 1)
			c.moves++
			return "", nil
		}
	}
	return "", errors.New("that column is full")
}

func (c *connectFour) turn() int { return c.moves % 2 }

func (c *connectFour) outcome() (bool, int) {
	dirs := [4][2]int{{0, 1}, {1, 0}, {1, 1}, {1, -1}}
	for r := 0; r < c4Rows; r++ {
		for col := 0; col < c4Cols; col++ {
			v := c.grid[r][col]
			if v == 0 {
				continue
			}
			for _, d := range dirs {
				n := 1
				for ; n < 4; n++ {
					rr, cc := r+d[0]*n, col+d[1]*n
					if rr < 0 || rr >= c4Rows || cc < 0 || cc >= c4Cols || c.grid[rr][cc] != v {
						break
					}
				}
				if n == 4 {
					return true, int(v - 1)
				}
			}
		}
	}
	return c.moves == c4Rows*c4Cols, -1
}

func (c *connectFour) board(players []string) string {
	var b strings.Builder
	b.WriteString(" 1 2 3 4 5 6 7\n")
	for r := 0; r < c4Rows; r++ {
		b.WriteString("│")
		for col := 0; col < c4Cols; col++ {
			switch c.grid[r][col] {
			case 1:
				b.WriteString("X")
			case 2:
				b.WriteString("O")
			default:
				b.WriteString("·")
			}
			b.WriteString("│")
		}
		b.WriteString("\n")
	}
	fmt.Fprintf(&b, "X = %s   O = %s", playerName(players, 0), playerName(players, 1))
	return b.String()
}

// ---- rock paper scissors, best of 3 ----

type rockPaperScissors struct {
	picks  [2]int // 0 = none, 1 rock, 2 paper, 3 scissors
	wins   [2]int
	rounds int
	last   string
}

var rpsNames = [4]string{"", "rock", "paper", "scissors"}

func parseRPS(arg string) int {
	switch strings.ToLower(arg) {
	case "r", "rock":
		return 1
	case "p", "paper":
		return 2
	case "s", "scissors":
		return 3
	}
	return 0
}

func (g *rockPaperScissors) move(p int, arg string) (string, error) {
	pick := parseRPS(arg)
	if pick == 0 {
		return "", errors.New("pick rock, paper or scissors (r/p/s)")
	}
	if g.picks[p] != 0 {
		return "", errors.New("you already picked this round")
	}
	g.picks[p] = pick
	if g.picks[1-p] == 0 {
		return "locked in, waiting for the other player", nil
	}
	a, b := g.picks[0], g.picks[1]
	g.rounds++
	switch {
	case a == b:
		g.last = fmt.Sprintf("round %d: both picked %s - tie", g.rounds, rpsNames[a])
	case (a-b+3)%3 == 1:
		g.wins[0]++
		g.last = fmt.Sprintf("round %d: %s beats %s", g.rounds, rpsNames[a], rpsNames[b])
	default:
		g.wins[1]++
		g.last = fmt.Sprintf("round %d: %s beats %s", g.rounds, rpsNames[b], rpsNames[a])
	}
	g.picks = [2]int{}
	return g.last, nil
}

func (g *rockPaperScissors) turn() int { return -1 }

func (g *rockPaperScissors) outcome() (bool, int) {
	for i, w := range g.wins {
		if w >= 2 {
			return true, i
		}
	}
	return false, -1
}

func (g *rockPaperScissors) board(players []string) string {
	ready := func(i int) string {
		if g.picks[i] != 0 {
			return "picked"
		}
		return "thinking..."
	}
	s := fmt.Sprintf("%s  %d : %d  %s\n%s / %s",
		playerName(players, 0), g.wins[0], g.wins[1], playerName(players, 1), ready(0), ready(1))
	if g.last != "" {
		s += "\n" + g.last
	}
	return s
}

// ---- guess the number ----

type guessNumber struct {
	target  int
	guesses int
	winner  int
	done    bool
	low     int
	high    int
}

func (g *guessNumber) move(p int, arg string) (string, error) {
	n, err := strconv.Atoi(arg)
	if err != nil || n < 1 || n > 100 {
		return "", errors.New("guess a number 1-100")
	}
	g.guesses++
	if g.low == 0 {
		g.low, g.high = 1, 100
	}
	switch {
	case n < g.target:
		g.low = max(g.low, n+1)
		return fmt.Sprintf("%d is too low", n), nil
	case n > g.target:
		g.high = min(g.high, n-1)
		return fmt.Sprintf("%d is too high", n), nil
	}
	g.done, g.winner = true, p
	return fmt.Sprintf("%d is correct! (%d guesses total)", n, g.guesses), nil
}

func (g *guessNumber) turn() int { return -1 }

func (g *guessNumber) outcome() (bool, int) {
	if g.done {
		return true, g.winner
	}
	return false, -1
}

func (g *guessNumber) board(players []string) string {
	if g.done {
		return fmt.Sprintf("the number was %d\nguessed by %s after %d guesses", g.target, playerName(players, g.winner), g.guesses)
	}
	low, high := g.low, g.high
	if low == 0 {
		low, high = 1, 100
	}
	return fmt.Sprintf("the number is between %d and %d\n%d guesses so far, %d players", low, high, g.guesses, len(players))
}

// ---- dice ----

// rollDice parses "NdM" (default 1d6) and returns a human readable result.
func rollDice(spec string) (string, error) {
	spec = strings.ToLower(strings.TrimSpace(spec))
	if spec == "" {
		spec = "1d6"
	}
	nStr, mStr, ok := strings.Cut(spec, "d")
	if !ok {
		return "", errors.New("usage: /roll [NdM], e.g. /roll 2d6")
	}
	if nStr == "" {
		nStr = "1"
	}
	n, err1 := strconv.Atoi(nStr)
	m, err2 := strconv.Atoi(mStr)
	if err1 != nil || err2 != nil || n < 1 || n > 20 || m < 2 || m > 1000 {
		return "", errors.New("dice must be 1-20 dice with 2-1000 sides")
	}
	parts := make([]string, n)
	total := 0
	for i := range parts {
		v := 1 + rand.IntN(m)
		total += v
		parts[i] = strconv.Itoa(v)
	}
	if n == 1 {
		return fmt.Sprintf("%dd%d → %d", n, m, total), nil
	}
	return fmt.Sprintf("%dd%d → %s = %d", n, m, strings.Join(parts, " + "), total), nil
}
