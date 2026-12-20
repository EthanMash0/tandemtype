//! Each session has one independent Yrs document per shared buffer. The
//! editor replica follows exactly what the adapter has confirmed. A second
//! replica lets us preview remote changes while the user continues typing.
use std::{cell::RefCell, rc::Rc};

use anyhow::{Context, Result, bail, ensure};
use yrs::{
    Any, Assoc, ClientID, Doc, GetString, IndexedSequence, Observable, OffsetKind, Options, Out,
    ReadTxn, StickyIndex, Text, TextRef, Transact, Update, types::Delta, updates::decoder::Decode,
};

use crate::{
    changes::changes,
    protocol::{MAX_BYTES, check_text},
};

pub type Point = [usize; 2];
pub type Patch = (Point, Point, String);

// IDs are scoped to a single ephemeral, two-person document. Only the
// host and guest originate updates. The preview is always read-only.
const HOST: u64 = 1;
const GUEST: u64 = 2;
const PREVIEW: u64 = 3;

struct Replica {
    doc: Doc,
    body: TextRef,
}

impl Replica {
    fn new(id: u64) -> Self {
        let doc = Doc::with_options(Options {
            offset_kind: OffsetKind::Bytes,
            ..Options::with_client_id(ClientID::new(id))
        });
        let body = doc.get_or_insert_text("text");
        Self { doc, body }
    }

    fn snapshot(&self) -> Vec<u8> {
        self.doc
            .transact()
            .encode_state_as_update_v1(&Default::default())
    }

    fn apply(&self, bytes: &[u8]) -> Result<()> {
        let update = Update::decode_v1(bytes).context("invalid Yrs update")?;
        let mut txn = self.doc.transact_mut();
        txn.apply_update(update)
            .context("cannot integrate Yrs update")?;
        ensure!(
            txn.store().pending_update().is_none() && txn.store().pending_ds().is_none(),
            "missing Yrs update dependency"
        );
        ensure!(
            self.body.len(&txn) as usize <= MAX_BYTES,
            "document exceeds 2 MiB"
        );
        Ok(())
    }

    fn contents(&self) -> Result<String> {
        let txn = self.doc.transact();
        let text = self.body.get_string(&txn);
        ensure!(
            self.body.len(&txn) as usize == text.len(),
            "expected plain text"
        );
        check_text(&text)?;
        Ok(text)
    }
}

pub struct Document {
    editor: Replica,
    preview: Option<Replica>,
    text: String,
    sent: u64,
    acknowledged: u64,
    pub seen: u64,
    pub generation: u64,
}

pub struct Proposal {
    preview: Replica,
    text: String,
    pub update: Vec<u8>,
    pub generation: u64,
    pub patches: Vec<Patch>,
}

fn advance([row, col]: Point, text: &str) -> Point {
    match text.rsplit_once('\n') {
        Some((before, tail)) => [
            row + 1 + before.bytes().filter(|b| *b == b'\n').count(),
            tail.len(),
        ],
        None => [row, col + text.len()],
    }
}

pub fn position(text: &str, offset: usize) -> Result<Point> {
    Ok(advance(
        [0, 0],
        text.get(..offset).context("invalid byte offset")?,
    ))
}

pub fn offset(text: &str, [row, col]: Point) -> Result<usize> {
    let start = std::iter::once(0)
        .chain(text.match_indices('\n').map(|(i, _)| i + 1))
        .nth(row)
        .context("invalid row")?;
    let line = text[start..].split('\n').next().unwrap();
    ensure!(line.is_char_boundary(col), "invalid column");
    Ok(start + col)
}

impl Document {
    pub fn host(text: &str) -> Result<Self> {
        check_text(text)?;
        let editor = Replica::new(HOST);
        editor.body.insert(&mut editor.doc.transact_mut(), 0, text);
        Self::new(editor)
    }

    pub fn guest(snapshot: &[u8]) -> Result<Self> {
        let editor = Replica::new(GUEST);
        editor.apply(snapshot)?;
        Self::new(editor)
    }

    fn new(editor: Replica) -> Result<Self> {
        let text = editor.contents()?;
        Ok(Self {
            editor,
            preview: None,
            text,
            sent: 0,
            acknowledged: 0,
            seen: 0,
            generation: 0,
        })
    }

    pub fn snapshot(&self) -> Vec<u8> {
        self.editor.snapshot()
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn is_synced(&self) -> bool {
        self.sent == self.acknowledged
    }

    /// Replace a byte range. Optional chronological Neovim byte spans
    /// identify distinct edits within the supplied window of final text.
    pub fn bytes(
        &mut self,
        start: usize,
        removed: usize,
        text: &str,
        spans: &[[usize; 3]],
    ) -> Result<Option<Vec<u8>>> {
        let end = start.checked_add(removed).context("range overflow")?;
        let old = self
            .text
            .get(start..end)
            .context("invalid UTF-8 byte range")?;
        check_text(text)?;
        ensure!(
            self.text.len() - removed + text.len() <= MAX_BYTES,
            "document exceeds 2 MiB"
        );
        self.generation += 1;
        let edits = changes(old, text, start, spans);
        if edits.is_empty() {
            return Ok(None);
        }
        ensure!(
            self.sent - self.acknowledged < 4096,
            "too many unacknowledged edits"
        );
        let mut txn = self.editor.doc.transact_mut();
        for edit in edits.into_iter().rev() {
            let at = edit.range.start as u32;
            if !edit.range.is_empty() {
                self.editor
                    .body
                    .remove_range(&mut txn, at, edit.range.len() as u32);
            }
            if !edit.insert.is_empty() {
                self.editor.body.insert(&mut txn, at, edit.insert);
            }
        }
        let update = txn.encode_update_v1();
        drop(txn);
        self.text.replace_range(start..end, text);
        debug_assert_eq!(self.text, self.editor.contents()?);
        if let Some(preview) = &self.preview {
            preview.apply(&update)?;
        }
        self.sent += 1;
        Ok(Some(update))
    }

    pub fn acknowledge(&mut self, seen: u64) -> Result<()> {
        ensure!(
            seen >= self.acknowledged && seen <= self.sent,
            "invalid acknowledgement"
        );
        self.acknowledged = seen;
        Ok(())
    }

    pub fn anchor(&self, point: Point) -> Result<StickyIndex> {
        let index = offset(&self.text, point)?;
        self.editor
            .body
            .sticky_index(&self.editor.doc.transact(), index as u32, Assoc::After)
            .context("invalid cursor")
    }

    pub fn project(&self, anchor: &StickyIndex) -> Result<Point> {
        let point = anchor
            .get_offset(&self.editor.doc.transact())
            .context("unknown peer cursor")?;
        position(&self.text, point.index as usize)
    }

    pub fn prepare(&mut self, update: Vec<u8>) -> Result<Proposal> {
        // Doc::clone shares the same store. Rebuild an independent preview
        // only on first use or after discarding a stale proposal.
        let preview = if let Some(preview) = self.preview.take() {
            preview
        } else {
            let replica = Replica::new(PREVIEW);
            replica.apply(&self.snapshot())?;
            replica
        };
        let delta = Rc::new(RefCell::new(Vec::new()));
        let captured = delta.clone();
        preview.body.observe("patch", move |txn, event| {
            captured.borrow_mut().extend_from_slice(event.delta(txn));
        });
        preview.apply(&update)?;
        preview.body.unobserve("patch");
        let text = preview.contents()?;
        let patches = patches(&self.text, &delta.borrow(), &text)?;
        Ok(Proposal {
            preview,
            text,
            update,
            generation: self.generation,
            patches,
        })
    }

    pub fn commit(&mut self, proposal: Proposal) -> Result<()> {
        ensure!(
            proposal.generation == self.generation,
            "stale patch accepted"
        );
        self.editor.apply(&proposal.update)?;
        self.preview = Some(proposal.preview);
        self.text = proposal.text;
        debug_assert_eq!(self.text, self.editor.contents()?);
        self.seen += 1;
        Ok(())
    }
}

// Event deltas preserve the actual Yrs item boundaries, including separate
// deletions on either side of a concurrent insertion.
fn patches(old: &str, delta: &[Delta], expected: &str) -> Result<Vec<Patch>> {
    let mut patches = Vec::new();
    let mut point = [0, 0];
    let mut remaining = old;
    let mut output = expected;
    // Walk the input once. Adjacent deletes and inserts form one Neovim
    // replacement, so intermediate states never contain both versions.
    for group in delta.split_inclusive(|item| matches!(item, Delta::Retain(..))) {
        let start = point;
        let mut insert = String::new();
        let mut retain = 0;
        for item in group {
            match item {
                Delta::Retain(n, None) => retain = *n as usize,
                Delta::Deleted(n) => {
                    let (deleted, rest) = remaining
                        .split_at_checked(*n as usize)
                        .context("bad deleted text")?;
                    point = advance(point, deleted);
                    remaining = rest;
                }
                Delta::Inserted(Out::Any(Any::String(text)), None) => insert.push_str(text),
                _ => bail!("only plain text updates are supported"),
            }
        }
        if point != start || !insert.is_empty() {
            output = output
                .strip_prefix(&insert)
                .context("inconsistent Yrs insertion")?;
            patches.push((start, point, insert));
        }
        let (kept, rest) = remaining
            .split_at_checked(retain)
            .context("bad retained text")?;
        point = advance(point, kept);
        remaining = rest;
        output = output
            .strip_prefix(kept)
            .context("inconsistent Yrs retention")?;
    }
    ensure!(remaining == output, "inconsistent Yrs text delta");
    patches.reverse();
    Ok(patches)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::VecDeque;

    fn pair(text: &str) -> [Document; 2] {
        let host = Document::host(text).unwrap();
        let guest = Document::guest(&host.snapshot()).unwrap();
        [host, guest]
    }

    fn receive(doc: &mut Document, update: Vec<u8>) {
        let next = doc.prepare(update).unwrap();
        let mut actual = doc.text.clone();
        for (a, b, replacement) in &next.patches {
            actual.replace_range(
                offset(&actual, *a).unwrap()..offset(&actual, *b).unwrap(),
                replacement,
            );
        }
        assert_eq!(actual, next.text);
        doc.commit(next).unwrap();
        assert_eq!(actual, doc.editor.contents().unwrap());
    }

    #[test]
    fn malformed_input_is_rejected() {
        let mut doc = Document::host("🦀").unwrap();
        assert!(doc.bytes(1, 0, "a", &[]).is_err());
        assert!(doc.bytes(0, 3, "", &[]).is_err());
        assert!(doc.bytes(4, usize::MAX, "", &[]).is_err());
        assert!(doc.bytes(0, 4, "nul\0", &[]).is_err());
        assert!(doc.bytes(4, 0, &"a".repeat(MAX_BYTES), &[]).is_err());
        assert!(doc.acknowledge(1).is_err());
        assert!(doc.anchor([0, 1]).is_err());
        assert!(doc.prepare(vec![0xff]).is_err());
        assert!(Document::guest(&[0xff]).is_err());
        assert!(Document::host("nul\0").is_err());
        assert_eq!(doc.generation, 0);
    }

    #[test]
    fn repeated_characters_preserve_exact_intent_on_retry() {
        let [mut host, mut guest] = pair("aaa");
        let x = guest.bytes(1, 0, "X", &[]).unwrap().unwrap();
        let stale = host.prepare(x.clone()).unwrap();
        let a = host.bytes(0, 3, "aaaa", &[[0, 0, 1]]).unwrap().unwrap();
        assert!(host.commit(stale).is_err());
        receive(&mut host, x);
        receive(&mut guest, a);
        assert_eq!(host.text(), "aaXaa");
        assert_eq!(guest.text(), host.text());
    }

    #[test]
    fn separated_byte_events_preserve_interior_text() {
        let [mut host, mut guest] = pair("βββ");
        let a = host
            .bytes(0, 6, "βββββ", &[[0, 0, 2], [8, 0, 2]])
            .unwrap()
            .unwrap();
        let b = guest.bytes(2, 2, "🦀", &[]).unwrap().unwrap();
        receive(&mut host, b);
        receive(&mut guest, a);
        assert_eq!(host.text(), "ββ🦀ββ");
        assert_eq!(guest.text(), host.text());
    }

    #[test]
    fn deletion_preserves_concurrent_insert_and_cursor() {
        let [mut local, mut remote] = pair("abcd");
        let cursor = remote.anchor([0, 3]).unwrap();
        let a = local.bytes(2, 0, "🦀", &[]).unwrap().unwrap();
        assert_eq!(local.project(&cursor).unwrap(), [0, 7]);
        let b = remote.bytes(1, 2, "", &[]).unwrap().unwrap();
        let next = local.prepare(b).unwrap();
        assert_eq!(
            next.patches,
            vec![
                ([0, 6], [0, 7], String::new()),
                ([0, 1], [0, 2], String::new())
            ]
        );
        local.commit(next).unwrap();
        receive(&mut remote, a);
        assert_eq!(remote.text(), "a🦀d");
        assert_eq!(local.project(&cursor).unwrap(), [0, 5]);
        for point in [[0, 0], [0, 1], [0, 5], [0, 6]] {
            let anchor = local.anchor(point).unwrap();
            assert_eq!(remote.project(&anchor).unwrap(), point);
        }
    }

    #[test]
    fn empty_document_and_duplicate_updates() {
        let [mut host, mut guest] = pair("");
        assert_eq!(
            host.project(&guest.anchor([0, 0]).unwrap()).unwrap(),
            [0, 0]
        );
        let edit = guest.bytes(0, 0, "🦀\n", &[]).unwrap().unwrap();
        receive(&mut host, edit.clone());
        receive(&mut host, edit);
        assert_eq!(host.text(), "🦀\n");
        assert!(host.bytes(0, 5, "🦀\n", &[]).unwrap().is_none());
        assert_eq!(host.generation, 1);
    }

    // Arbitrary delivery delays, FIFO in each direction. Verify patch
    // application at every step in addition to eventual convergence.
    #[test]
    fn delayed_concurrent_operations_converge() {
        let mut seed = 73129_u64;
        let mut pick = |max: usize| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
            (seed >> 32) as usize % max
        };
        for _ in 0..100 {
            let mut docs = pair("hello 🌍\n");
            let mut queues: [VecDeque<Vec<u8>>; 2] = Default::default();
            for tick in 0..200 {
                let i = pick(2);
                if tick < 125 && pick(3) != 0 {
                    let doc = &mut docs[i];
                    let mut offsets: Vec<_> = doc.text().char_indices().map(|(at, _)| at).collect();
                    offsets.push(doc.text().len());
                    let start = pick(offsets.len());
                    let end = start + pick(offsets.len() - start);
                    let insert = ["", "a", "🧅", "Ʊ", "_", "\n", "abc"][pick(7)];
                    if let Some(edit) = doc
                        .bytes(offsets[start], offsets[end] - offsets[start], insert, &[])
                        .unwrap()
                    {
                        queues[1 - i].push_back(edit);
                    }
                } else if let Some(edit) = queues[i].pop_front() {
                    receive(&mut docs[i], edit);
                }
            }
            for (doc, queue) in docs.iter_mut().zip(queues) {
                for edit in queue {
                    receive(doc, edit);
                }
            }
            assert_eq!(docs[0].text, docs[1].text);
            for i in 0..2 {
                let seen = docs[1 - i].seen;
                docs[i].acknowledge(seen).unwrap();
                assert!(docs[i].is_synced());
            }
        }
    }
}
