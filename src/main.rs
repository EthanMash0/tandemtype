mod editor;
mod msgpack;

use anyhow::{Context, Result, bail, ensure};
use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use editor::Editor;
use serde_json::{Value, from_value, json};
use std::{collections::HashMap, time::Duration};
use tandemtype::{
    document::{Document, Point, Proposal},
    protocol::{Id, MAX_DOCS, Message, check_label},
    transport::{self, Connection, Host},
};
use tokio::{
    sync::mpsc,
    time::{interval, timeout},
};

const HELP: &str = "TandemType - live pair editing\n\n  tandemtype nvim   Neovim MessagePack-RPC over stdio\n  tandemtype json   JSON lines over stdio (see docs/protocol.md)\n\nIn Neovim use :TandemHost and :TandemJoin.";

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<()> {
    let nvim = match std::env::args().nth(1).as_deref() {
        Some("nvim") => true,
        Some("json") => false,
        None | Some("--help" | "-h") => {
            println!("{HELP}");
            return Ok(());
        }
        Some("--version" | "-V") => {
            println!("tandemtype {}", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
        _ => bail!("{HELP}"),
    };
    let mut editor = Editor::start(nvim);
    if let Err(error) = run(&mut editor).await {
        let _ = editor.emit(json!(["error", format!("{error:#}")]));
        return Err(error);
    }
    Ok(())
}

async fn run(editor: &mut Editor) -> Result<()> {
    let (role, channel, name, arg): (String, u64, String, String) =
        from_value(editor.next().await?)?;
    editor.channel = channel;
    check_label(&name)?;
    let host = role == "host";
    let mut server = if host {
        Some(Host::bind(arg.parse().context("expected IP:port")?).await?)
    } else {
        ensure!(role == "join", "expected host or join");
        None
    };
    loop {
        if let Some(server) = &server {
            editor.emit(json!(["invite", server.invite, server.local_code()]))?;
        }
        let connect = async {
            match &mut server {
                Some(server) => server.accept(name.clone()).await,
                None => transport::join(&arg, name.clone()).await,
            }
        };
        // A waiting listener still belongs to the editor. Closing the
        // editor or cancelling the session must release the port.
        let (stream, peer) = tokio::select! {
            result = connect => result?,
            msg = editor.next() => {
                if let Ok(event) = msg {
                    ensure!(event[0] == "leave", "wait for connected before sharing");
                }
                return Ok(());
            }
        };
        if editor.nvim && peer.insert_cursor {
            editor.emit(json!(["connected", peer.name, true]))?;
        } else {
            editor.emit(json!(["connected", peer.name]))?;
        }
        let end = Session::new(editor, host, stream, peer.insert_cursor)
            .run()
            .await?;
        let clean = match end {
            End::Local => return Ok(()),
            End::PeerLeft if !host => return editor.emit(json!(["left"])),
            End::Lost(error) if !host => return Err(error),
            End::PeerLeft => true,
            End::Lost(_) => false,
        };
        // Never carry unacknowledged changes, client IDs or queued editor
        // notifications over to a different guest. The host editor retains
        // the buffers and snapshots them again after the next handshake.
        editor.emit(json!(["disconnected", clean]))?;
        loop {
            let Ok(event) = editor.next().await else {
                return Ok(());
            };
            match event[0].as_str() {
                Some("leave") => return Ok(()),
                Some("resume") => break,
                Some("bytes" | "cursor" | "away" | "applied" | "share") => continue,
                _ => bail!("expected resume or leave after guest disconnect"),
            }
        }
        server.as_mut().context("no listener")?.renew()?;
    }
}

enum End {
    Local,
    PeerLeft,
    Lost(anyhow::Error),
}

struct Session<'a> {
    editor: &'a mut Editor,
    host: bool,
    insert_cursor: bool,
    docs: HashMap<Id, Document>,
    // While an editor patch is in flight, keep accepting local typing.
    // Pause consumption of ordered peer messages until accepted or retried.
    proposal: Option<(Id, Proposal)>,
    incoming: mpsc::Receiver<Result<Message>>,
    outgoing: tokio::io::WriteHalf<Connection>,
}

impl<'a> Session<'a> {
    fn new(editor: &'a mut Editor, host: bool, stream: Connection, insert_cursor: bool) -> Self {
        let (mut rx, outgoing) = tokio::io::split(stream);
        let (tx, incoming) = mpsc::channel(16);
        // A partial frame must survive cancellation of select! branches.
        tokio::spawn(async move {
            loop {
                let result = tokio::select! {
                    _ = tx.closed() => break,
                    frame = timeout(Duration::from_secs(45), transport::receive(&mut rx)) => {
                        frame.context("peer timed out").and_then(|result| result.context("peer disconnected"))
                    }
                };
                let done = result.is_err();
                if tx.send(result).await.is_err() || done {
                    break;
                }
            }
        });
        Self {
            editor,
            host,
            insert_cursor,
            docs: HashMap::new(),
            proposal: None,
            incoming,
            outgoing,
        }
    }

    async fn run(mut self) -> Result<End> {
        let mut heartbeat = interval(Duration::from_secs(10));
        loop {
            let msg = tokio::select! {
                _ = heartbeat.tick() => Some(Message::Ping),
                local = self.editor.next() => self.local(local?)?,
                incoming = self.incoming.recv(), if self.proposal.is_none() => {
                    match incoming.context("connection closed")? {
                        Err(error) => return Ok(End::Lost(error)),
                        Ok(Message::Leave) => return Ok(End::PeerLeft),
                        Ok(message) => self.remote(message)?,
                    }
                    None
                }
            };
            if let Some(message) = msg {
                let sent = timeout(
                    Duration::from_secs(15),
                    transport::send(&mut self.outgoing, &message),
                )
                .await
                .context("send timed out")
                .and_then(|sent| sent);
                if matches!(message, Message::Leave) {
                    return Ok(End::Local);
                }
                if let Err(error) = sent {
                    return Ok(End::Lost(error));
                }
            }
        }
    }

    fn open(&mut self, id: Id, label: &str, doc: Document) -> Result<()> {
        check_label(label)?;
        ensure!(
            self.docs.len() < MAX_DOCS && id as usize == self.docs.len() + 1,
            "session full or unexpected document ID"
        );
        self.docs.insert(id, doc);
        Ok(())
    }

    fn doc(&mut self, id: Id) -> Result<&mut Document> {
        self.docs.get_mut(&id).context("unknown document")
    }

    fn propose(&mut self, id: Id, update: Vec<u8>) -> Result<()> {
        let proposal = self.doc(id)?.prepare(update)?;
        self.editor
            .emit(json!(["patch", id, proposal.generation, proposal.patches]))?;
        self.proposal = Some((id, proposal));
        Ok(())
    }

    fn remote(&mut self, msg: Message) -> Result<()> {
        match msg {
            Message::Open { id, label, update } => {
                ensure!(!self.host, "guests cannot open documents");
                let doc = Document::guest(&B64.decode(update)?)?;
                self.open(id, &label, doc)?;
                self.editor
                    .emit(json!(["open", id, label, self.docs[&id].text()]))?;
            }
            Message::Edit { id, update } => self.propose(id, B64.decode(update)?)?,
            Message::Ack { id, seen } => {
                let doc = self.doc(id)?;
                doc.acknowledge(seen)?;
                if doc.is_synced() {
                    let generation = doc.generation;
                    self.editor.emit(json!(["synced", id, generation]))?;
                }
            }
            Message::Cursor {
                id,
                point,
                selection,
                insert,
            } => {
                let doc = self.doc(id)?;
                let point = doc.project(&point)?;
                let selection = match selection {
                    Some([start, end]) => {
                        let range = [doc.project(&start)?, doc.project(&end)?];
                        ensure!(range[0] <= range[1], "invalid selection");
                        Some(range)
                    }
                    None => None,
                };
                let generation = doc.generation;
                let mut event = vec![
                    json!("cursor"),
                    json!(id),
                    json!(generation),
                    json!(point),
                    json!(selection),
                ];
                if insert {
                    event.push(json!(true));
                }
                self.editor.emit(Value::Array(event))?;
            }
            Message::Away => self.editor.emit(json!(["away"]))?,
            Message::Ping | Message::Leave => {}
        }
        Ok(())
    }

    fn local(&mut self, msg: Value) -> Result<Option<Message>> {
        let outgoing = match msg[0].as_str().context("missing event")? {
            "share" => {
                ensure!(self.host, "only the host can share");
                let (_, id, label, text): (String, Id, String, String) = from_value(msg)?;
                let doc = Document::host(&text)?;
                let update = B64.encode(doc.snapshot());
                self.open(id, &label, doc)?;
                Message::Open { id, label, update }
            }
            "bytes" => {
                #[derive(serde::Deserialize)]
                struct Bytes(
                    String,
                    Id,
                    usize,
                    usize,
                    String,
                    #[serde(default)] Vec<[usize; 3]>,
                );
                let Bytes(_kind, id, start, removed, text, spans) = from_value(msg)?;
                let doc = self.doc(id)?;
                let Some(update) = doc.bytes(start, removed, &text, &spans)? else {
                    if doc.is_synced() {
                        let generation = doc.generation;
                        self.editor.emit(json!(["synced", id, generation]))?;
                    }
                    return Ok(None);
                };
                Message::Edit {
                    id,
                    update: B64.encode(update),
                }
            }
            "applied" => {
                let (_, id, generation, ok): (String, Id, u64, bool) = from_value(msg)?;
                let (expected, proposal) =
                    self.proposal.take().context("unexpected confirmation")?;
                ensure!(
                    expected == id && proposal.generation == generation,
                    "unexpected patch"
                );
                let doc = self.doc(id)?;
                if !ok {
                    ensure!(
                        generation != doc.generation,
                        "patch rejected without a concurrent edit"
                    );
                    self.propose(id, proposal.update)?;
                    return Ok(None);
                }
                doc.commit(proposal)?;
                Message::Ack { id, seen: doc.seen }
            }
            "cursor" => {
                #[derive(serde::Deserialize)]
                struct Cursor(
                    String,
                    Id,
                    Point,
                    Option<[Point; 2]>,
                    #[serde(default)] bool,
                );
                let Cursor(_kind, id, point, selection, insert) = from_value(msg)?;
                let insert = insert && self.insert_cursor;
                let doc = self.doc(id)?;
                Message::Cursor {
                    id,
                    insert,
                    point: doc.anchor(point)?,
                    selection: match selection {
                        Some([a, b]) => Some([doc.anchor(a)?, doc.anchor(b)?]),
                        None => None,
                    },
                }
            }
            "away" => Message::Away,
            "leave" => Message::Leave,
            _ => bail!("unexpected editor event"),
        };
        Ok(Some(outgoing))
    }
}
