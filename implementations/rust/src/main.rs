use chrono::Local;
use crossterm::event::{self, Event, KeyCode, KeyEventKind, KeyModifiers};
use crossterm::terminal::{disable_raw_mode, enable_raw_mode, EnterAlternateScreen, LeaveAlternateScreen};
use futures_util::{SinkExt, StreamExt};
use ratatui::backend::CrosstermBackend;
use ratatui::layout::{Constraint, Direction, Layout};
use ratatui::prelude::*;
use ratatui::style::{Color, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Paragraph, Wrap};
use ratatui::Terminal;
use serde::{Deserialize, Serialize};
use std::io::{self, Stdout, Write};
use std::time::Duration;
use tokio::time;
use tokio_tungstenite::{connect_async, tungstenite::protocol::Message};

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
}

#[derive(Debug, Deserialize)]
struct ChatMessage {
    username: String,
    message: String,
    color: String,
    timestamp: i64,
}

#[derive(Debug, Serialize)]
struct OutEvent<'a> {
    #[serde(rename = "type")]
    kind: &'a str,
    username: Option<&'a str>,
    password: Option<&'a str>,
    message: Option<&'a str>,
}

struct App {
    username: String,
    server: String,
    connected: bool,
    input: String,
    messages: Vec<Line<'static>>,
    scroll_offset: usize,
    should_quit: bool,
}

impl App {
    fn new(username: String, server: String) -> Self {
        Self {
            username,
            server,
            connected: true,
            input: String::new(),
            messages: Vec::new(),
            scroll_offset: 0,
            should_quit: false,
        }
    }

    fn add_line(&mut self, line: Line<'static>) {
        self.messages.push(line);
        if self.messages.len() > 500 {
            let keep_from = self.messages.len().saturating_sub(500);
            self.messages = self.messages.split_off(keep_from);
        }
        if self.scroll_offset > 0 {
            self.scroll_offset = self.scroll_offset.saturating_add(1);
        }
    }

    fn add_system<S: Into<String>>(&mut self, text: S) {
        self.add_line(Line::from(vec![Span::styled(
            format!("[SYSTEM] {}", text.into()),
            Style::default().fg(Color::Cyan),
        )]));
    }

    fn insert_system_at_start<S: Into<String>>(&mut self, text: S) {
        let line = Line::from(vec![Span::styled(
            format!("[SYSTEM] {}", text.into()),
            Style::default().fg(Color::Cyan),
        )]);
        self.messages.insert(0, line);
        if self.messages.len() > 500 {
            self.messages.pop();
        }
    }

    fn add_error<S: Into<String>>(&mut self, text: S) {
        self.add_line(Line::from(vec![Span::styled(
            format!("[ERROR] {}", text.into()),
            Style::default().fg(Color::Red),
        )]));
    }

    fn insert_error_at_start<S: Into<String>>(&mut self, text: S) {
        let line = Line::from(vec![Span::styled(
            format!("[ERROR] {}", text.into()),
            Style::default().fg(Color::Red),
        )]);
        self.messages.insert(0, line);
        if self.messages.len() > 500 {
            self.messages.pop();
        }
    }

    fn add_chat(&mut self, ts_ms: i64, username: &str, color: &str, message: &str) {
        let ts = format_ts(ts_ms);
        self.add_line(Line::from(vec![
            Span::raw(format!("[{}] ", ts)),
            Span::styled(username.to_string(), Style::default().fg(color_from_name(color))),
            Span::raw(format!(": {}", message)),
        ]));
    }

    fn insert_chat_at_start(&mut self, ts_ms: i64, username: &str, color: &str, message: &str) {
        let ts = format_ts(ts_ms);
        let line = Line::from(vec![
            Span::raw(format!("[{}] ", ts)),
            Span::styled(username.to_string(), Style::default().fg(color_from_name(color))),
            Span::raw(format!(": {}", message)),
        ]);
        self.messages.insert(0, line);
        if self.messages.len() > 500 {
            self.messages.pop();
        }
    }

    fn scroll_up(&mut self, amount: usize) {
        let max_offset = self.messages.len().saturating_sub(1);
        self.scroll_offset = (self.scroll_offset.saturating_add(amount)).min(max_offset);
    }

    fn scroll_down(&mut self, amount: usize) {
        self.scroll_offset = self.scroll_offset.saturating_sub(amount);
    }

    fn scroll_bottom(&mut self) {
        self.scroll_offset = 0;
    }
}

struct TerminalGuard;

impl Drop for TerminalGuard {
    fn drop(&mut self) {
        let _ = disable_raw_mode();
        let mut stdout = io::stdout();
        let _ = crossterm::execute!(stdout, LeaveAlternateScreen);
    }
}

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

fn draw_ui(terminal: &mut Terminal<CrosstermBackend<Stdout>>, app: &App) -> io::Result<()> {
    terminal
        .draw(|f| {
            let chunks = Layout::default()
                .direction(Direction::Vertical)
                .constraints([
                    Constraint::Length(5),
                    Constraint::Min(5),
                    Constraint::Length(4),
                ])
                .split(f.area());

            let status = if app.connected {
                Span::styled("ONLINE", Style::default().fg(Color::Green).bg(Color::Black).bold())
            } else {
                Span::styled("OFFLINE", Style::default().fg(Color::Red).bg(Color::Black).bold())
            };

            let header = Paragraph::new(vec![
                Line::from(vec![Span::styled("CLI CHAT", Style::default().fg(Color::LightBlue))]),
                Line::from(vec![
                    Span::raw(format!("user: {} | status: ", app.username)),
                    status,
                ]),
                Line::from(format!("server: {}", app.server)),
            ])
            .block(Block::default().borders(Borders::ALL));

            let viewport_lines = chunks[1].height.saturating_sub(2) as usize;
            let max_start = app.messages.len().saturating_sub(viewport_lines);
            let start = max_start.saturating_sub(app.scroll_offset);
            let visible_messages: Vec<Line<'static>> = app.messages[start..].to_vec();

            let list = Paragraph::new(visible_messages)
                .block(Block::default().borders(Borders::ALL).title("messages  PgUp/PgDn scroll"))
                .wrap(Wrap { trim: false });

            let footer = Paragraph::new(vec![
                Line::from(Span::styled(
                    "/help /clear /server /quit",
                    Style::default().fg(Color::LightBlue),
                )),
                Line::from(format!("chat> {}", app.input)),
            ])
            .block(Block::default().borders(Borders::ALL));

            f.render_widget(header, chunks[0]);
            f.render_widget(list, chunks[1]);
            f.render_widget(footer, chunks[2]);
        })
        .map(|_| ())
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();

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

    let auth_kind = if has_account {
        "auth_login"
    } else {
        "auth_register"
    };

    let auth_payload = OutEvent {
        kind: auth_kind,
        username: Some(username.as_str()),
        password: Some(password.as_str()),
        message: None,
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

        let Message::Text(text) = msg else {
            continue;
        };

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

    let mut tick = time::interval(Duration::from_millis(50));

    while !app.should_quit {
        tokio::select! {
            _ = tick.tick() => {
                while event::poll(Duration::from_millis(0))? {
                    if let Event::Key(key) = event::read()? {
                        if key.kind != KeyEventKind::Press {
                            continue;
                        }

                        match key.code {
                            KeyCode::PageUp => app.scroll_up(10),
                            KeyCode::PageDown => app.scroll_down(10),
                            KeyCode::Home => app.scroll_up(usize::MAX),
                            KeyCode::End => app.scroll_bottom(),
                            KeyCode::Up if key.modifiers.contains(KeyModifiers::CONTROL) => app.scroll_up(1),
                            KeyCode::Down if key.modifiers.contains(KeyModifiers::CONTROL) => app.scroll_down(1),
                            KeyCode::Char(c) => app.input.push(c),
                            KeyCode::Backspace => { app.input.pop(); }
                            KeyCode::Enter => {
                                let line = app.input.trim().to_string();
                                app.input.clear();

                                if line.is_empty() {
                                    continue;
                                }

                                match line.as_str() {
                                    "/quit" | "/exit" => {
                                        app.should_quit = true;
                                    }
                                    "/help" => {
                                        app.add_system("Commands: /help /clear /server /quit /exit");
                                    }
                                    "/clear" => {
                                        app.messages.clear();
                                        app.scroll_bottom();
                                        app.add_system("Chat cleared");
                                    }
                                    "/server" => {
                                        app.add_system(format!("Connected server: {}", app.server));
                                    }
                                    _ => {
                                        let username = app.username.clone();
                                        let now = chrono::Utc::now().timestamp_millis();
                                        app.add_chat(now, &username, "white", &line);
                                        draw_ui(&mut terminal, &app)?;
                                        let ev = OutEvent {
                                            kind: "chat_message",
                                            username: None,
                                            password: None,
                                            message: Some(&line),
                                        };
                                        if let Err(e) = writer.send(Message::Text(serde_json::to_string(&ev)?.into())).await {
                                            app.add_error(format!("send failed: {}", e));
                                        }
                                    }
                                }
                            }
                            KeyCode::Esc => app.should_quit = true,
                            _ => {}
                        }
                    }
                }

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
                        if let Ok(event) = serde_json::from_str::<InEvent>(&text) {
                            match event.kind.as_str() {
                                "history" => {
                                    if let Some(items) = event.messages {
                                        for item in items.iter().rev() {
                                            app.insert_chat_at_start(item.timestamp, &item.username, &item.color, &item.message);
                                        }
                                        app.insert_system_at_start("Chat history restored");
                                    }
                                }
                                "chat_message" => {
                                    let event_user = event.username.as_deref().unwrap_or("unknown");
                                    let app_user = &app.username;
                                    if event_user != app_user {
                                        app.add_chat(
                                            event.timestamp.unwrap_or_default(),
                                            event_user,
                                            event.color.as_deref().unwrap_or("white"),
                                            event.message.as_deref().unwrap_or(""),
                                        );
                                    }
                                }
                                "user_joined" => {
                                    app.insert_system_at_start(format!("{} joined", event.username.unwrap_or_else(|| "unknown".to_string())));
                                }
                                "user_left" => {
                                    app.insert_system_at_start(format!("{} left", event.username.unwrap_or_else(|| "unknown".to_string())));
                                }
                                "error" => {
                                    app.insert_error_at_start(event.message.unwrap_or_else(|| "unknown error".to_string()));
                                }
                                _ => {}
                            }
                        }
                    }
                    Ok(_) => {}
                    Err(e) => {
                        app.connected = false;
                        app.insert_error_at_start(format!("socket error: {}", e));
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
