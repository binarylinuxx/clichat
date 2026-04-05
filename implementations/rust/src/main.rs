use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use chacha20poly1305::{
    aead::{Aead, AeadCore, KeyInit, OsRng},
    ChaCha20Poly1305, Key,
};
use chrono::Local;
use crossterm::event::{self, Event, KeyCode, KeyEventKind, KeyModifiers};
use crossterm::terminal::{disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen};
use futures_util::{SinkExt, StreamExt};
use ratatui::backend::CrosstermBackend;
use ratatui::layout::{Constraint, Direction, Layout};
use ratatui::prelude::*;
use ratatui::style::{Color, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, BorderType, Borders, Clear, Paragraph, Wrap};
use ratatui::Terminal;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::io::{self, Stdout, Write};
use std::path::PathBuf;
use std::time::{Duration, Instant};
use tokio::time;
use tokio_tungstenite::{connect_async, tungstenite::protocol::Message};
use x25519_dalek::{EphemeralSecret, PublicKey as X25519PublicKey, StaticSecret};

// ── Wire types ────────────────────────────────────────────────────────────────

#[derive(Debug, Deserialize)]
struct InEvent {
    #[serde(rename = "type")]
    kind: String,
    success: Option<bool>,
    message: Option<String>,
    username: Option<String>,
    color: Option<String>,
    timestamp: Option<i64>,
    messages: Option<Vec<ChatMessage>>,
    users: Option<Vec<OnlineUserInfo>>,
    from: Option<String>,
    payload: Option<String>,
    pubkey: Option<String>,
}

#[derive(Debug, Deserialize)]
struct ChatMessage {
    username: String,
    message: String,
    color: String,
    timestamp: i64,
}

#[derive(Debug, Deserialize)]
struct OnlineUserInfo {
    username: String,
    color: String,
    pubkey: Option<String>,
}

#[derive(Debug, Serialize)]
struct OutEvent<'a> {
    #[serde(rename = "type")]
    kind: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    username: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    password: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    to: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    payload: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pubkey: Option<&'a str>,
}

// ── Identity (X25519 keypair) ─────────────────────────────────────────────────

struct Identity {
    secret: StaticSecret,
    public: X25519PublicKey,
}

impl Identity {
    fn load_or_generate() -> anyhow::Result<Self> {
        let path = identity_path();
        let secret = if path.exists() {
            let bytes = std::fs::read(&path)?;
            let arr: [u8; 32] = bytes
                .try_into()
                .map_err(|_| anyhow::anyhow!("corrupt identity file — delete {}", path.display()))?;
            StaticSecret::from(arr)
        } else {
            let s = StaticSecret::random_from_rng(OsRng);
            if let Some(parent) = path.parent() {
                std::fs::create_dir_all(parent)?;
            }
            std::fs::write(&path, s.to_bytes())?;
            s
        };
        let public = X25519PublicKey::from(&secret);
        Ok(Self { secret, public })
    }

    fn public_b64(&self) -> String {
        B64.encode(self.public.as_bytes())
    }
}

fn identity_path() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home).join(".config").join("clichat").join("identity")
}

// ── App state ─────────────────────────────────────────────────────────────────

#[derive(Clone, PartialEq)]
enum ActiveConv {
    Worldwide,
    Dm(String),
}

struct OnlineUser {
    username: String,
    color: String,
    pubkey: Option<[u8; 32]>,
}

struct PopupState {
    message: String,
    expires_at: Instant,
}

struct SearchPopup {
    query: String,
    filtered: Vec<String>,
    selected: usize,
}

impl SearchPopup {
    fn new(users: &[OnlineUser], my_username: &str) -> Self {
        let filtered = users
            .iter()
            .filter(|u| !u.username.eq_ignore_ascii_case(my_username))
            .map(|u| u.username.clone())
            .collect();
        Self { query: String::new(), filtered, selected: 0 }
    }

    fn push(&mut self, c: char, users: &[OnlineUser], my_username: &str) {
        self.query.push(c);
        self.refilter(users, my_username);
    }

    fn pop(&mut self, users: &[OnlineUser], my_username: &str) {
        self.query.pop();
        self.refilter(users, my_username);
    }

    fn refilter(&mut self, users: &[OnlineUser], my_username: &str) {
        let q = self.query.trim_start_matches('$');
        self.filtered = users
            .iter()
            .filter(|u| !u.username.eq_ignore_ascii_case(my_username))
            .filter(|u| fuzzy_match(q, &u.username))
            .map(|u| u.username.clone())
            .collect();
        self.selected = self.selected.min(self.filtered.len().saturating_sub(1));
    }

    fn move_up(&mut self) {
        self.selected = self.selected.saturating_sub(1);
    }

    fn move_down(&mut self) {
        if !self.filtered.is_empty() {
            self.selected = (self.selected + 1).min(self.filtered.len() - 1);
        }
    }

    fn selected_user(&self) -> Option<&str> {
        self.filtered.get(self.selected).map(|s| s.as_str())
    }
}

fn fuzzy_match(query: &str, target: &str) -> bool {
    if query.is_empty() {
        return true;
    }
    let ql = query.to_lowercase();
    let mut qi = ql.chars().peekable();
    for c in target.to_lowercase().chars() {
        if qi.peek() == Some(&c) {
            qi.next();
        }
        if qi.peek().is_none() {
            return true;
        }
    }
    false
}

struct App {
    username: String,
    server: String,
    connected: bool,
    input: String,
    worldwide: Vec<Line<'static>>,
    dms: HashMap<String, Vec<Line<'static>>>,
    unread_dms: HashSet<String>,
    online_users: Vec<OnlineUser>,
    active_conv: ActiveConv,
    scroll_offset: usize,
    should_quit: bool,
    popup: Option<PopupState>,
    search_popup: Option<SearchPopup>,
    incoming_request: Option<String>,
}

impl App {
    fn new(username: String, server: String) -> Self {
        Self {
            username,
            server,
            connected: true,
            input: String::new(),
            worldwide: Vec::new(),
            dms: HashMap::new(),
            unread_dms: HashSet::new(),
            online_users: Vec::new(),
            active_conv: ActiveConv::Worldwide,
            scroll_offset: 0,
            should_quit: false,
            popup: None,
            search_popup: None,
            incoming_request: None,
        }
    }

    fn push_to(vec: &mut Vec<Line<'static>>, line: Line<'static>) {
        vec.push(line);
        if vec.len() > 500 {
            let drop = vec.len() - 500;
            vec.drain(0..drop);
        }
    }

    fn insert_front(vec: &mut Vec<Line<'static>>, line: Line<'static>) {
        vec.insert(0, line);
        if vec.len() > 500 {
            vec.pop();
        }
    }

    fn push_worldwide(&mut self, line: Line<'static>) {
        Self::push_to(&mut self.worldwide, line);
        if matches!(self.active_conv, ActiveConv::Worldwide) && self.scroll_offset > 0 {
            self.scroll_offset = self.scroll_offset.saturating_add(1);
        }
    }

    fn push_dm(&mut self, peer: &str, line: Line<'static>) {
        let is_active = matches!(&self.active_conv, ActiveConv::Dm(u) if u == peer);
        let conv = self.dms.entry(peer.to_string()).or_default();
        Self::push_to(conv, line);
        if is_active {
            if self.scroll_offset > 0 {
                self.scroll_offset = self.scroll_offset.saturating_add(1);
            }
        } else {
            self.unread_dms.insert(peer.to_string());
        }
    }

    fn add_system<S: Into<String>>(&mut self, text: S) {
        let line = Line::from(vec![
            Span::styled(" ◆ ", Style::default().fg(Color::Black).bg(Color::Cyan)),
            Span::raw(" "),
            Span::styled(text.into(), Style::default().fg(Color::Cyan)),
        ]);
        self.push_worldwide(line);
    }

    fn insert_system_at_start<S: Into<String>>(&mut self, text: S) {
        let line = Line::from(vec![
            Span::styled(" ◆ ", Style::default().fg(Color::Black).bg(Color::Cyan)),
            Span::raw(" "),
            Span::styled(text.into(), Style::default().fg(Color::Cyan)),
        ]);
        Self::insert_front(&mut self.worldwide, line);
    }

    fn add_error<S: Into<String>>(&mut self, text: S) {
        let line = Line::from(vec![
            Span::styled(" ✕ ", Style::default().fg(Color::White).bg(Color::Red)),
            Span::raw(" "),
            Span::styled(text.into(), Style::default().fg(Color::LightRed)),
        ]);
        self.push_worldwide(line);
    }

    fn insert_error_at_start<S: Into<String>>(&mut self, text: S) {
        let line = Line::from(vec![
            Span::styled(" ✕ ", Style::default().fg(Color::White).bg(Color::Red)),
            Span::raw(" "),
            Span::styled(text.into(), Style::default().fg(Color::LightRed)),
        ]);
        Self::insert_front(&mut self.worldwide, line);
    }

    fn add_chat(&mut self, ts_ms: i64, username: &str, color: &str, message: &str) {
        let line = chat_line(ts_ms, username, color, message);
        self.push_worldwide(line);
    }

    fn insert_chat_at_start(&mut self, ts_ms: i64, username: &str, color: &str, message: &str) {
        let line = chat_line(ts_ms, username, color, message);
        Self::insert_front(&mut self.worldwide, line);
    }

    fn add_dm_incoming(&mut self, from: &str, message: &str) {
        let color = self
            .online_users
            .iter()
            .find(|u| u.username.eq_ignore_ascii_case(from))
            .map(|u| u.color.clone())
            .unwrap_or_else(|| "white".to_string());
        let ts = chrono::Utc::now().timestamp_millis();
        let line = chat_line(ts, from, &color, message);
        self.push_dm(from, line);
    }

    fn add_dm_outgoing(&mut self, to: &str, message: &str) {
        let ts = chrono::Utc::now().timestamp_millis();
        let username = self.username.clone();
        let line = chat_line(ts, &username, "white", message);
        let conv = self.dms.entry(to.to_string()).or_default();
        Self::push_to(conv, line);
    }

    fn active_messages(&self) -> &Vec<Line<'static>> {
        match &self.active_conv {
            ActiveConv::Worldwide => &self.worldwide,
            ActiveConv::Dm(user) => self.dms.get(user.as_str()).unwrap_or(&self.worldwide),
        }
    }

    fn next_conv(&mut self) {
        self.scroll_offset = 0;
        let peers: Vec<String> = self
            .online_users
            .iter()
            .filter(|u| !u.username.eq_ignore_ascii_case(&self.username))
            .map(|u| u.username.clone())
            .collect();

        self.active_conv = match self.active_conv.clone() {
            ActiveConv::Worldwide => peers
                .first()
                .map(|u| ActiveConv::Dm(u.clone()))
                .unwrap_or(ActiveConv::Worldwide),
            ActiveConv::Dm(current) => {
                let pos = peers.iter().position(|u| u.eq_ignore_ascii_case(&current));
                match pos {
                    Some(i) if i + 1 < peers.len() => ActiveConv::Dm(peers[i + 1].clone()),
                    _ => ActiveConv::Worldwide,
                }
            }
        };

        if let ActiveConv::Dm(u) = &self.active_conv {
            self.unread_dms.remove(u);
        }
    }

    fn peer_pubkey(&self, username: &str) -> Option<[u8; 32]> {
        self.online_users
            .iter()
            .find(|u| u.username.eq_ignore_ascii_case(username))
            .and_then(|u| u.pubkey)
    }

    fn scroll_up(&mut self, amount: usize) {
        let max = self.active_messages().len().saturating_sub(1);
        self.scroll_offset = self.scroll_offset.saturating_add(amount).min(max);
    }

    fn scroll_down(&mut self, amount: usize) {
        self.scroll_offset = self.scroll_offset.saturating_sub(amount);
    }

    fn scroll_bottom(&mut self) {
        self.scroll_offset = 0;
    }

    fn open_search_popup(&mut self) {
        let sp = SearchPopup::new(&self.online_users, &self.username);
        self.search_popup = Some(sp);
    }

    fn show_popup(&mut self, message: &str, duration_secs: u64) {
        self.popup = Some(PopupState {
            message: message.to_string(),
            expires_at: Instant::now() + Duration::from_secs(duration_secs),
        });
    }

    fn tick_popup(&mut self) {
        if let Some(ref p) = self.popup {
            if Instant::now() >= p.expires_at {
                self.popup = None;
            }
        }
    }
}

// ── Helpers ───────────────────────────────────────────────────────────────────

fn chat_line(ts_ms: i64, username: &str, color: &str, message: &str) -> Line<'static> {
    let ts = format_ts(ts_ms);
    Line::from(vec![
        Span::styled(
            format!(" {} ", ts),
            Style::default().fg(Color::Rgb(80, 80, 80)).bg(Color::Rgb(18, 18, 18)),
        ),
        Span::raw(" "),
        Span::styled(username.to_string(), Style::default().fg(color_from_name(color)).bold()),
        Span::styled(" › ", Style::default().fg(Color::DarkGray)),
        Span::raw(message.to_string()),
    ])
}

fn color_from_name(name: &str) -> Color {
    match name {
        "red" => Color::Red,
        "green" => Color::Green,
        "yellow" => Color::Yellow,
        "blue" => Color::Blue,
        "magenta" => Color::Magenta,
        "cyan" => Color::Cyan,
        "brightRed" => Color::LightRed,
        "brightGreen" => Color::LightGreen,
        "brightYellow" => Color::LightYellow,
        "brightBlue" => Color::LightBlue,
        "brightMagenta" => Color::LightMagenta,
        "brightCyan" => Color::LightCyan,
        _ => Color::White,
    }
}

fn format_ts(ts_ms: i64) -> String {
    if let Some(dt) = chrono::DateTime::from_timestamp_millis(ts_ms) {
        dt.with_timezone(&Local).format("%H:%M:%S").to_string()
    } else {
        "--:--:--".to_string()
    }
}

fn pubkey_from_b64(s: &str) -> Option<[u8; 32]> {
    B64.decode(s).ok()?.try_into().ok()
}

// ── Encryption ────────────────────────────────────────────────────────────────

fn encrypt_dm(their_pubkey: &[u8; 32], plaintext: &str) -> anyhow::Result<String> {
    let their_pk = X25519PublicKey::from(*their_pubkey);
    let ephemeral = EphemeralSecret::random_from_rng(OsRng);
    let ephemeral_pk = X25519PublicKey::from(&ephemeral);
    let shared = ephemeral.diffie_hellman(&their_pk);

    let key = Key::from_slice(shared.as_bytes());
    let cipher = ChaCha20Poly1305::new(key);
    let nonce = ChaCha20Poly1305::generate_nonce(OsRng);
    let ciphertext = cipher
        .encrypt(&nonce, plaintext.as_bytes())
        .map_err(|_| anyhow::anyhow!("encryption failed"))?;

    // wire: ephemeral_pubkey[32] || nonce[12] || ciphertext
    let mut out = Vec::with_capacity(32 + 12 + ciphertext.len());
    out.extend_from_slice(ephemeral_pk.as_bytes());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ciphertext);
    Ok(B64.encode(&out))
}

fn decrypt_dm(identity: &Identity, payload_b64: &str) -> anyhow::Result<String> {
    let data = B64.decode(payload_b64)?;
    if data.len() < 32 + 12 + 16 {
        return Err(anyhow::anyhow!("payload too short"));
    }
    let eph_pk_bytes: [u8; 32] = data[0..32].try_into()?;
    let eph_pk = X25519PublicKey::from(eph_pk_bytes);
    let nonce = chacha20poly1305::Nonce::from_slice(&data[32..44]);
    let ciphertext = &data[44..];

    let shared = identity.secret.diffie_hellman(&eph_pk);
    let key = Key::from_slice(shared.as_bytes());
    let cipher = ChaCha20Poly1305::new(key);
    let plaintext = cipher
        .decrypt(nonce, ciphertext)
        .map_err(|_| anyhow::anyhow!("decryption failed"))?;
    String::from_utf8(plaintext).map_err(Into::into)
}

// ── Terminal guard ────────────────────────────────────────────────────────────

struct TerminalGuard;

impl Drop for TerminalGuard {
    fn drop(&mut self) {
        let _ = disable_raw_mode();
        let mut stdout = io::stdout();
        let _ = crossterm::execute!(stdout, LeaveAlternateScreen);
    }
}

// ── UI ────────────────────────────────────────────────────────────────────────

fn draw_ui(terminal: &mut Terminal<CrosstermBackend<Stdout>>, app: &App) -> io::Result<()> {
    terminal
        .draw(|f| {
            let area = f.area();

            f.render_widget(
                Block::default().style(Style::default().bg(Color::Black)),
                area,
            );

            let outer = Layout::default()
                .direction(Direction::Vertical)
                .constraints([Constraint::Length(5), Constraint::Min(5), Constraint::Length(4)])
                .split(area);

            let middle = Layout::default()
                .direction(Direction::Horizontal)
                .constraints([Constraint::Length(22), Constraint::Min(10)])
                .split(outer[1]);

            // ── Header ──────────────────────────────────────────────────────
            let (status_text, status_style) = if app.connected {
                (" ONLINE ", Style::default().fg(Color::Black).bg(Color::Green).bold())
            } else {
                (" OFFLINE ", Style::default().fg(Color::Black).bg(Color::Red).bold())
            };

            let header = Paragraph::new(vec![
                Line::from(vec![
                    Span::styled(" ◆ ", Style::default().fg(Color::Rgb(150, 150, 150))),
                    Span::styled("CLI CHAT", Style::default().fg(Color::White).bold()),
                ]),
                Line::from(vec![
                    Span::styled("  user:   ", Style::default().fg(Color::DarkGray)),
                    Span::styled(app.username.clone(), Style::default().fg(Color::White).bold()),
                    Span::raw("   "),
                    Span::styled(status_text, status_style),
                ]),
                Line::from(vec![
                    Span::styled("  server: ", Style::default().fg(Color::DarkGray)),
                    Span::styled(app.server.clone(), Style::default().fg(Color::Rgb(150, 150, 150))),
                ]),
            ])
            .style(Style::default().bg(Color::Rgb(10, 10, 10)))
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_type(BorderType::Rounded)
                    .border_style(Style::default().fg(Color::Rgb(50, 50, 50)))
                    .title(Span::styled(
                        " ◈ rurs-clichat ◈ ",
                        Style::default().fg(Color::Rgb(150, 150, 150)).bold(),
                    )),
            );

            // ── Sidebar ─────────────────────────────────────────────────────
            let mut sb: Vec<Line<'static>> = Vec::new();

            sb.push(Line::from(Span::styled(
                " channels",
                Style::default().fg(Color::DarkGray),
            )));

            let ww_active = matches!(app.active_conv, ActiveConv::Worldwide);
            sb.push(Line::from(vec![
                Span::styled(
                    if ww_active { " ▶ " } else { "   " },
                    Style::default().fg(Color::Rgb(150, 150, 150)),
                ),
                Span::styled(
                    "#worldwide",
                    if ww_active {
                        Style::default().fg(Color::White).bold().bg(Color::Rgb(25, 25, 25))
                    } else {
                        Style::default().fg(Color::Rgb(200, 200, 200))
                    },
                ),
            ]));

            // Collect peer data to avoid borrowing app inside the loop
            let peers: Vec<(String, String, bool, bool, bool)> = app
                .online_users
                .iter()
                .filter(|u| !u.username.eq_ignore_ascii_case(&app.username))
                .map(|u| {
                    let active = matches!(&app.active_conv,
                        ActiveConv::Dm(name) if name.eq_ignore_ascii_case(&u.username));
                    let unread = app.unread_dms.contains(&u.username);
                    let no_key = u.pubkey.is_none();
                    (u.username.clone(), u.color.clone(), active, unread, no_key)
                })
                .collect();

            if !peers.is_empty() {
                sb.push(Line::from(""));
                sb.push(Line::from(Span::styled(
                    format!(" online ({})", peers.len()),
                    Style::default().fg(Color::DarkGray),
                )));
                for (uname, ucolor, active, unread, no_key) in &peers {
                    let mut spans = vec![
                        Span::styled(
                            if *active { " ▶ " } else { "   " },
                            Style::default().fg(Color::Rgb(150, 150, 150)),
                        ),
                        Span::styled(
                            uname.clone(),
                            if *active {
                                Style::default()
                                    .fg(color_from_name(ucolor))
                                    .bold()
                                    .bg(Color::Rgb(25, 25, 25))
                            } else {
                                Style::default().fg(color_from_name(ucolor))
                            },
                        ),
                    ];
                    if *unread {
                        spans.push(Span::styled(" ●", Style::default().fg(Color::LightYellow)));
                    }
                    if *no_key {
                        spans.push(Span::styled(" ?", Style::default().fg(Color::DarkGray)));
                    }
                    sb.push(Line::from(spans));
                }
            }

            let sidebar = Paragraph::new(sb)
                .style(Style::default().bg(Color::Rgb(8, 8, 8)))
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .border_type(BorderType::Rounded)
                        .border_style(Style::default().fg(Color::Rgb(40, 40, 40)))
                        .title(Span::styled(" nav ", Style::default().fg(Color::Rgb(150, 150, 150)))),
                );

            // ── Messages ─────────────────────────────────────────────────────
            let messages = app.active_messages();
            let viewport = middle[1].height.saturating_sub(2) as usize;
            let max_start = messages.len().saturating_sub(viewport);
            let start = max_start.saturating_sub(app.scroll_offset);
            let visible: Vec<Line<'static>> = messages[start..].to_vec();

            let conv_title = match &app.active_conv {
                ActiveConv::Worldwide => " #worldwide ".to_string(),
                ActiveConv::Dm(user) => format!(" [enc] {user} "),
            };
            let scroll_hint = if app.scroll_offset > 0 {
                format!(" ↑{}  PgUp/PgDn ", app.scroll_offset)
            } else {
                " end  PgUp/PgDn ".to_string()
            };

            let msgs_widget = Paragraph::new(visible)
                .style(Style::default().bg(Color::Rgb(20, 18, 16)))
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .border_type(BorderType::Rounded)
                        .border_style(Style::default().fg(Color::Rgb(40, 40, 40)))
                        .title(Span::styled(conv_title, Style::default().fg(Color::Rgb(150, 150, 150))))
                        .title_bottom(Span::styled(
                            scroll_hint,
                            Style::default().fg(Color::Rgb(80, 80, 80)),
                        )),
                )
                .wrap(Wrap { trim: false });

            // ── Footer ───────────────────────────────────────────────────────
            let hints = match &app.active_conv {
                ActiveConv::Worldwide => " /help  /clear  /server  /quit    Tab=switch",
                ActiveConv::Dm(_) => " [E2E encrypted DM]    Tab=switch    Esc=quit",
            };

            let input_line = Line::from(vec![
                Span::styled(" chat", Style::default().fg(Color::White).bold()),
                Span::styled("> ", Style::default().fg(Color::Rgb(80, 80, 80))),
                Span::raw(app.input.clone()),
                Span::styled("▌", Style::default().fg(Color::White)),
            ]);

            let footer = Paragraph::new(vec![
                Line::from(Span::styled(hints, Style::default().fg(Color::Rgb(80, 80, 80)))),
                input_line,
            ])
            .style(Style::default().bg(Color::Rgb(10, 10, 10)))
            .block(
                Block::default()
                    .borders(Borders::ALL)
                    .border_type(BorderType::Rounded)
                    .border_style(Style::default().fg(Color::Rgb(50, 50, 50)))
                    .title(Span::styled(" input ", Style::default().fg(Color::Rgb(150, 150, 150)))),
            );

            f.render_widget(header, outer[0]);
            f.render_widget(sidebar, middle[0]);
            f.render_widget(msgs_widget, middle[1]);
            f.render_widget(footer, outer[2]);

            // ── Search popup (Ctrl+S) ────────────────────────────────────────
            if let Some(ref sp) = app.search_popup {
                let w = 42u16;
                let h = (sp.filtered.len().min(8) + 4) as u16;
                let pa = popup_area(f.area(), w, h);
                f.render_widget(Clear, pa);
                f.render_widget(Block::default().style(Style::default().bg(Color::Rgb(15,15,15))), pa);

                let mut lines: Vec<Line<'static>> = vec![Line::from(vec![
                    Span::styled(" $ ", Style::default().fg(Color::Rgb(150,150,150))),
                    Span::styled(sp.query.clone(), Style::default().fg(Color::White).bold()),
                    Span::styled("▌", Style::default().fg(Color::White)),
                ])];

                if sp.filtered.is_empty() {
                    lines.push(Line::from(Span::styled(
                        "  no users found",
                        Style::default().fg(Color::Rgb(80,80,80)),
                    )));
                } else {
                    for (i, name) in sp.filtered.iter().take(8).enumerate() {
                        let sel = i == sp.selected;
                        lines.push(Line::from(vec![
                            Span::styled(
                                if sel { " ▶ " } else { "   " },
                                Style::default().fg(Color::Rgb(150,150,150)),
                            ),
                            Span::styled(
                                name.clone(),
                                if sel {
                                    Style::default().fg(Color::White).bold().bg(Color::Rgb(30,30,30))
                                } else {
                                    Style::default().fg(Color::Rgb(180,180,180))
                                },
                            ),
                        ]));
                    }
                }

                let block = Paragraph::new(lines)
                    .style(Style::default().bg(Color::Rgb(15,15,15)))
                    .block(
                        Block::default()
                            .borders(Borders::ALL)
                            .border_type(BorderType::Rounded)
                            .border_style(Style::default().fg(Color::Rgb(80,80,80)))
                            .title(Span::styled(
                                " find user  Esc=cancel  Enter=request ",
                                Style::default().fg(Color::Rgb(120,120,120)),
                            )),
                    );
                f.render_widget(block, pa);
            }

            // ── Incoming DM request popup ─────────────────────────────────────
            if let Some(ref from) = app.incoming_request {
                let w = 46u16;
                let pa = popup_area(f.area(), w, 5);
                f.render_widget(Clear, pa);
                f.render_widget(Block::default().style(Style::default().bg(Color::Rgb(15,15,15))), pa);

                let block = Paragraph::new(vec![
                    Line::from(vec![
                        Span::styled(" ", Style::default()),
                        Span::styled(from.clone(), Style::default().fg(Color::White).bold()),
                        Span::styled(" wants to DM you", Style::default().fg(Color::Rgb(180,180,180))),
                    ]),
                    Line::from(""),
                    Line::from(vec![
                        Span::styled("  [Y] ", Style::default().fg(Color::Green).bold()),
                        Span::styled("accept    ", Style::default().fg(Color::Rgb(150,150,150))),
                        Span::styled("[N] ", Style::default().fg(Color::Red).bold()),
                        Span::styled("decline", Style::default().fg(Color::Rgb(150,150,150))),
                    ]),
                ])
                .style(Style::default().bg(Color::Rgb(15,15,15)))
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .border_type(BorderType::Rounded)
                        .border_style(Style::default().fg(Color::Rgb(80,80,80)))
                        .title(Span::styled(
                            " incoming DM request ",
                            Style::default().fg(Color::Rgb(120,120,120)),
                        )),
                );
                f.render_widget(block, pa);
            }

            // ── Rate-limit popup overlay ──────────────────────────────────────
            if let Some(ref popup) = app.popup {
                let remaining = popup.expires_at.saturating_duration_since(Instant::now()).as_secs();
                let popup_w = f.area().width.saturating_sub(4);
                let popup_h = 7u16;
                let pa = popup_area(f.area(), popup_w, popup_h);

                f.render_widget(Clear, pa);

                let popup_text = Paragraph::new(vec![
                    Line::from(Span::styled(
                        popup.message.clone(),
                        Style::default().fg(Color::Black).bg(Color::Rgb(255, 140, 0)).bold(),
                    )),
                    Line::from(""),
                    Line::from(Span::styled(
                        format!("resets in {remaining}s"),
                        Style::default().fg(Color::Black).bg(Color::Rgb(255, 140, 0)),
                    )),
                ])
                .alignment(Alignment::Center)
                .wrap(Wrap { trim: true })
                .style(Style::default().bg(Color::Rgb(255, 140, 0)))
                .block(
                    Block::default()
                        .borders(Borders::ALL)
                        .border_type(BorderType::Rounded)
                        .border_style(Style::default().fg(Color::Black))
                        .style(Style::default().bg(Color::Rgb(255, 140, 0))),
                );
                f.render_widget(popup_text, pa);
            }
        })
        .map(|_| ())
}

fn popup_area(area: Rect, width: u16, height: u16) -> Rect {
    let x = area.x + (area.width.saturating_sub(width)) / 2;
    let y = area.y + (area.height.saturating_sub(height)) / 2;
    Rect::new(x, y, width.min(area.width), height.min(area.height))
}

// ── Pre-TUI helpers ───────────────────────────────────────────────────────────

fn prompt(label: &str) -> io::Result<String> {
    print!("{}", label);
    io::stdout().flush()?;
    let mut buf = String::new();
    io::stdin().read_line(&mut buf)?;
    Ok(buf.trim().to_string())
}

fn to_ws_url(raw: &str) -> String {
    let mut value = raw.trim().to_string();
    if value.is_empty() {
        value = "https://chat.zapzig.org".to_string();
    }
    if !value.contains("://") {
        value = format!("https://{}", value);
    }
    value = value
        .replace("https://", "wss://")
        .replace("http://", "ws://");
    if !value.ends_with("/ws") {
        if value.ends_with('/') {
            value.push_str("ws");
        } else {
            value.push_str("/ws");
        }
    }
    value
}

// ── Main ──────────────────────────────────────────────────────────────────────

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();

    let identity = Identity::load_or_generate()?;
    let my_pubkey_b64 = identity.public_b64();

    println!("rurs-clichat");

    let server_input = prompt("Enter server URL (default https://chat.zapzig.org): ")?;
    let ws_url = to_ws_url(&server_input);

    let has_account = prompt("Do you have an account? (y/n): ")?
        .to_lowercase()
        .starts_with('y');
    let username = prompt("Input your Name: ")?;
    let password = prompt("Input your Password: ")?;

    let (stream, _) = connect_async(&ws_url).await?;
    let (mut writer, mut reader) = stream.split();

    let auth_kind = if has_account { "auth_login" } else { "auth_register" };
    let auth_payload = OutEvent {
        kind: auth_kind,
        username: Some(username.as_str()),
        password: Some(password.as_str()),
        message: None,
        to: None,
        payload: None,
        pubkey: None,
    };
    writer
        .send(Message::Text(serde_json::to_string(&auth_payload)?.into()))
        .await?;

    let authed_user = loop {
        let msg = match reader.next().await {
            Some(Ok(m)) => m,
            Some(Err(e)) => return Err(e.into()),
            None => return Err(anyhow::anyhow!("connection closed before auth")),
        };
        let Message::Text(text) = msg else { continue };
        let event: InEvent = match serde_json::from_str(&text) {
            Ok(e) => e,
            Err(_) => continue,
        };
        if event.kind == "auth_result" {
            if event.success.unwrap_or(false) {
                break event.username.unwrap_or_else(|| username.clone());
            }
            return Err(anyhow::anyhow!(
                "authentication failed: {}",
                event.message.unwrap_or_else(|| "unknown".to_string())
            ));
        }
    };

    enable_raw_mode()?;
    let mut stdout = io::stdout();
    crossterm::execute!(stdout, EnterAlternateScreen)?;
    let _guard = TerminalGuard;
    let backend = CrosstermBackend::new(stdout);
    let mut terminal = Terminal::new(backend)?;

    let mut app = App::new(authed_user.clone(), ws_url.clone());
    app.add_system(format!("Connected as {}", authed_user));

    // Announce public key so peers can encrypt DMs to us
    let announce = OutEvent {
        kind: "pubkey_announce",
        username: None,
        password: None,
        message: None,
        to: None,
        payload: None,
        pubkey: Some(&my_pubkey_b64),
    };
    writer
        .send(Message::Text(serde_json::to_string(&announce)?.into()))
        .await?;

    let mut tick = time::interval(Duration::from_millis(50));

    while !app.should_quit {
        tokio::select! {
            _ = tick.tick() => {
                while event::poll(Duration::from_millis(0))? {
                    if let Event::Key(key) = event::read()? {
                        if key.kind != KeyEventKind::Press { continue; }

                        // ── Mode: search popup ───────────────────────────────
                        if app.search_popup.is_some() {
                            match key.code {
                                KeyCode::Esc => { app.search_popup = None; }
                                KeyCode::Up => {
                                    if let Some(sp) = &mut app.search_popup { sp.move_up(); }
                                }
                                KeyCode::Down => {
                                    if let Some(sp) = &mut app.search_popup { sp.move_down(); }
                                }
                                KeyCode::Backspace => {
                                    let users: Vec<(String,String)> = app.online_users.iter()
                                        .map(|u| (u.username.clone(), u.color.clone()))
                                        .collect();
                                    let me = app.username.clone();
                                    let fake: Vec<OnlineUser> = users.into_iter()
                                        .map(|(u,c)| OnlineUser { username: u, color: c, pubkey: None })
                                        .collect();
                                    if let Some(sp) = &mut app.search_popup { sp.pop(&fake, &me); }
                                }
                                KeyCode::Char(c) => {
                                    let users: Vec<(String,String)> = app.online_users.iter()
                                        .map(|u| (u.username.clone(), u.color.clone()))
                                        .collect();
                                    let me = app.username.clone();
                                    let fake: Vec<OnlineUser> = users.into_iter()
                                        .map(|(u,c)| OnlineUser { username: u, color: c, pubkey: None })
                                        .collect();
                                    if let Some(sp) = &mut app.search_popup { sp.push(c, &fake, &me); }
                                }
                                KeyCode::Enter => {
                                    let target = app.search_popup
                                        .as_ref()
                                        .and_then(|sp| sp.selected_user())
                                        .map(|s| s.to_string());
                                    app.search_popup = None;
                                    if let Some(target) = target {
                                        let ev = serde_json::to_string(&OutEvent {
                                            kind: "dm_request",
                                            username: None,
                                            password: None,
                                            message: None,
                                            to: Some(&target),
                                            payload: None,
                                            pubkey: None,
                                        })?;
                                        if let Err(e) = writer.send(Message::Text(ev.into())).await {
                                            app.add_error(format!("request failed: {e}"));
                                        } else {
                                            app.add_system(format!("DM request sent to {target} — waiting..."));
                                        }
                                    }
                                }
                                _ => {}
                            }
                            continue;
                        }

                        // ── Mode: incoming DM request ────────────────────────
                        if let Some(from) = app.incoming_request.clone() {
                            match key.code {
                                KeyCode::Char('y') | KeyCode::Char('Y') => {
                                    app.incoming_request = None;
                                    app.dms.entry(from.clone()).or_default();
                                    app.active_conv = ActiveConv::Dm(from.clone());
                                    app.unread_dms.remove(&from);
                                    app.add_system(format!("DM with {from} is now open"));
                                    let ev = serde_json::to_string(&OutEvent {
                                        kind: "dm_accept",
                                        username: None,
                                        password: None,
                                        message: None,
                                        to: Some(&from),
                                        payload: None,
                                        pubkey: None,
                                    })?;
                                    let _ = writer.send(Message::Text(ev.into())).await;
                                }
                                KeyCode::Char('n') | KeyCode::Char('N') | KeyCode::Esc => {
                                    app.incoming_request = None;
                                    let ev = serde_json::to_string(&OutEvent {
                                        kind: "dm_decline",
                                        username: None,
                                        password: None,
                                        message: None,
                                        to: Some(&from),
                                        payload: None,
                                        pubkey: None,
                                    })?;
                                    let _ = writer.send(Message::Text(ev.into())).await;
                                }
                                _ => {}
                            }
                            continue;
                        }

                        // ── Normal mode ──────────────────────────────────────
                        match key.code {
                            KeyCode::PageUp    => app.scroll_up(10),
                            KeyCode::PageDown  => app.scroll_down(10),
                            KeyCode::Home      => app.scroll_up(usize::MAX),
                            KeyCode::End       => app.scroll_bottom(),
                            KeyCode::Up   if key.modifiers.contains(KeyModifiers::CONTROL) => app.scroll_up(1),
                            KeyCode::Down if key.modifiers.contains(KeyModifiers::CONTROL) => app.scroll_down(1),
                            KeyCode::Tab       => app.next_conv(),
                            KeyCode::Char('s') if key.modifiers.contains(KeyModifiers::CONTROL) => {
                                app.open_search_popup();
                            }
                            KeyCode::Char(c)   => app.input.push(c),
                            KeyCode::Backspace => { app.input.pop(); }
                            KeyCode::Esc       => app.should_quit = true,
                            KeyCode::Enter => {
                                let line = app.input.trim().to_string();
                                app.input.clear();
                                if line.is_empty() { continue; }

                                // DM mode
                                if let ActiveConv::Dm(target) = app.active_conv.clone() {
                                    match app.peer_pubkey(&target) {
                                        Some(pk) => match encrypt_dm(&pk, &line) {
                                            Ok(enc) => {
                                                app.add_dm_outgoing(&target, &line);
                                                draw_ui(&mut terminal, &app)?;
                                                let ev = serde_json::to_string(&OutEvent {
                                                    kind: "dm_message",
                                                    username: None,
                                                    password: None,
                                                    message: None,
                                                    to: Some(&target),
                                                    payload: Some(&enc),
                                                    pubkey: None,
                                                })?;
                                                if let Err(e) = writer.send(Message::Text(ev.into())).await {
                                                    app.add_error(format!("dm failed: {e}"));
                                                }
                                            }
                                            Err(e) => app.add_error(format!("encrypt failed: {e}")),
                                        },
                                        None => app.add_error(
                                            format!("{target} has no key yet — wait a moment"),
                                        ),
                                    }
                                    continue;
                                }

                                // Worldwide commands
                                match line.as_str() {
                                    "/quit" | "/exit" => app.should_quit = true,
                                    "/help" => app.add_system(
                                        "Commands: /help /clear /server /quit  |  Tab=switch  Ctrl+S=DM",
                                    ),
                                    "/clear" => {
                                        app.worldwide.clear();
                                        app.scroll_bottom();
                                        app.add_system("Chat cleared");
                                    }
                                    "/server" => {
                                        app.add_system(format!("Server: {}", app.server));
                                    }
                                    _ => {
                                        let ev = serde_json::to_string(&OutEvent {
                                            kind: "chat_message",
                                            username: None,
                                            password: None,
                                            message: Some(&line),
                                            to: None,
                                            payload: None,
                                            pubkey: None,
                                        })?;
                                        if let Err(e) = writer.send(Message::Text(ev.into())).await {
                                            app.add_error(format!("send failed: {e}"));
                                        }
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                }
                app.tick_popup();
                draw_ui(&mut terminal, &app)?;
            }

            maybe_msg = reader.next() => {
                let Some(msg) = maybe_msg else {
                    app.connected = false;
                    app.insert_system_at_start("Disconnected from server");
                    draw_ui(&mut terminal, &app)?;
                    break;
                };

                match msg {
                    Ok(Message::Text(text)) => {
                        if let Ok(ev) = serde_json::from_str::<InEvent>(&text) {
                            match ev.kind.as_str() {
                                "history" => {
                                    if let Some(items) = ev.messages {
                                        for item in items.iter().rev() {
                                            app.insert_chat_at_start(
                                                item.timestamp,
                                                &item.username,
                                                &item.color,
                                                &item.message,
                                            );
                                        }
                                        app.insert_system_at_start("Chat history restored");
                                    }
                                }
                                "user_list" => {
                                    if let Some(users) = ev.users {
                                        app.online_users.clear();
                                        for u in users {
                                            let pubkey =
                                                u.pubkey.as_deref().and_then(pubkey_from_b64);
                                            app.online_users.push(OnlineUser {
                                                username: u.username,
                                                color: u.color,
                                                pubkey,
                                            });
                                        }
                                    }
                                }
                                "pubkey_update" => {
                                    if let (Some(uname), Some(pk_b64)) =
                                        (ev.username, ev.pubkey)
                                    {
                                        let pk = pubkey_from_b64(&pk_b64);
                                        if let Some(u) = app
                                            .online_users
                                            .iter_mut()
                                            .find(|u| u.username.eq_ignore_ascii_case(&uname))
                                        {
                                            u.pubkey = pk;
                                        }
                                    }
                                }
                                "dm_message" => {
                                    if let (Some(from), Some(payload)) =
                                        (ev.from, ev.payload)
                                    {
                                        match decrypt_dm(&identity, &payload) {
                                            Ok(pt) => app.add_dm_incoming(&from, &pt),
                                            Err(_) => app.add_error(
                                                format!("failed to decrypt DM from {from}"),
                                            ),
                                        }
                                    }
                                }
                                "chat_message" => {
                                    let event_user =
                                        ev.username.as_deref().unwrap_or("unknown");
                                    app.add_chat(
                                        ev.timestamp.unwrap_or_default(),
                                        event_user,
                                        ev.color.as_deref().unwrap_or("white"),
                                        ev.message.as_deref().unwrap_or(""),
                                    );
                                }
                                "user_joined" => {
                                    let uname = ev
                                        .username
                                        .unwrap_or_else(|| "unknown".to_string());
                                    let color = ev
                                        .color
                                        .unwrap_or_else(|| "white".to_string());
                                    if !app.online_users.iter().any(|u| {
                                        u.username.eq_ignore_ascii_case(&uname)
                                    }) {
                                        app.online_users.push(OnlineUser {
                                            username: uname.clone(),
                                            color,
                                            pubkey: None,
                                        });
                                    }
                                    app.insert_system_at_start(format!("{uname} joined"));
                                }
                                "user_left" => {
                                    let uname = ev
                                        .username
                                        .unwrap_or_else(|| "unknown".to_string());
                                    app.online_users
                                        .retain(|u| !u.username.eq_ignore_ascii_case(&uname));
                                    app.insert_system_at_start(format!("{uname} left"));
                                }
                                "dm_request" => {
                                    if let Some(from) = ev.from {
                                        app.incoming_request = Some(from);
                                    }
                                }
                                "dm_accept" => {
                                    if let Some(from) = ev.from {
                                        app.dms.entry(from.clone()).or_default();
                                        app.active_conv = ActiveConv::Dm(from.clone());
                                        app.unread_dms.remove(&from);
                                        app.add_system(format!("{from} accepted your DM request"));
                                    }
                                }
                                "dm_decline" => {
                                    if let Some(from) = ev.from {
                                        app.add_system(format!("{from} declined your DM request"));
                                    }
                                }
                                "error" => {
                                    let msg = ev.message
                                        .unwrap_or_else(|| "unknown error".to_string());
                                    if msg.contains("calm down") || msg.contains("завали") || msg.contains("60") {
                                        app.show_popup(&msg, 60);
                                    } else {
                                        app.insert_error_at_start(msg);
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                    Ok(_) => {}
                    Err(e) => {
                        app.connected = false;
                        app.insert_error_at_start(format!("socket error: {e}"));
                        draw_ui(&mut terminal, &app)?;
                        break;
                    }
                }
            }
        }
    }

    let _ = writer.send(Message::Close(None)).await;
    Ok(())
}
