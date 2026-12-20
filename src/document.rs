//! Each endpoint sends local edits immediately. An ordered stream and a
//! per-document count of observed edits identify the common revision.
//! Rebase a received edit over the outstanding local suffix, then wait
//! for the editor to confirm that the patch actually landed.
use std::collections::VecDeque;

use anyhow::{Context, Result, ensure};

use crate::{
    delta::{Delta, transform},
    protocol::{Splice, check_text},
};

pub type Point = [usize; 2];
pub type Patch = (Point, Point, String);

#[derive(Clone)]
pub struct Document {
    host: bool,
    text: String,
    common: String,
    pending: VecDeque<Delta>,
    acknowledged: u64,
    pub seen: u64,
    pub generation: u64,
}

pub fn position(text: &str, offset: usize) -> Result<Point> {
    let before = text.get(..offset).context("invalid byte offset")?;
    let row = before.bytes().filter(|b| *b == b'\n').count();
    let col = before.rsplit('\n').next().unwrap().len();
    Ok([row, col])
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

// Narrow Neovim's linewise event to one span without splitting a codepoint.
fn narrow(old: &str, new: &str, start: usize) -> Option<Splice> {
    if old == new {
        return None;
    }
    let prefix: usize = old
        .chars()
        .zip(new.chars())
        .take_while(|(a, b)| a == b)
        .map(|(c, _)| c.len_utf8())
        .sum();
    let suffix: usize = old[prefix..]
        .chars()
        .rev()
        .zip(new[prefix..].chars().rev())
        .take_while(|(a, b)| a == b)
        .map(|(c, _)| c.len_utf8())
        .sum();
    Some(Splice {
        start: start + prefix,
        end: start + old.len() - suffix,
        text: new[prefix..new.len() - suffix].into(),
    })
}

impl Document {
    pub fn new(text: String, host: bool) -> Result<Self> {
        check_text(&text)?;
        Ok(Self {
            host,
            common: text.clone(),
            text,
            pending: VecDeque::new(),
            acknowledged: 0,
            seen: 0,
            generation: 0,
        })
    }

    pub fn text(&self) -> &str {
        &self.text
    }
    pub fn is_synced(&self) -> bool {
        self.pending.is_empty()
    }

    pub fn lines(
        &mut self,
        first: usize,
        last: usize,
        lines: Vec<String>,
    ) -> Result<Option<Splice>> {
        ensure!(
            first <= last && lines.iter().all(|s| !s.contains('\n')),
            "invalid lines"
        );
        // Treat every line as LF-terminated for indexing, then remove the
        // virtual final LF. At EOF include the preceding separator instead.
        let mut breaks = std::iter::once(0)
            .chain(self.text.match_indices('\n').map(|(i, _)| i + 1))
            .chain(std::iter::once(self.text.len() + 1));
        let mut start = breaks.nth(first).context("invalid first line")?;
        let mut end = if first == last {
            start
        } else {
            breaks.nth(last - first - 1).context("invalid last line")?
        };
        let mut replacement = lines.join("\n");
        if end > self.text.len() {
            end -= 1;
            if start > end {
                start = end;
                if !lines.is_empty() {
                    replacement.insert(0, '\n');
                }
            } else if start > 0 && lines.is_empty() {
                start -= 1;
            }
        } else if !lines.is_empty() {
            replacement.push('\n');
        }
        let change = narrow(&self.text[start..end], &replacement, start);
        self.generation += 1;
        if let Some(c) = &change {
            self.text.replace_range(c.start..c.end, &c.text);
            check_text(&self.text)?;
            ensure!(self.pending.len() < 4096, "too many unacknowledged edits");
            self.pending.push_back(Delta::splice(c));
        }
        Ok(change)
    }

    pub fn acknowledge(&mut self, seen: u64) -> Result<()> {
        ensure!(
            seen >= self.acknowledged && seen - self.acknowledged <= self.pending.len() as u64,
            "invalid acknowledgement"
        );
        while self.acknowledged < seen {
            self.common = self.pending.pop_front().unwrap().apply(&self.common)?;
            self.acknowledged += 1;
        }
        Ok(())
    }

    pub fn project(&self, point: usize) -> Result<Point> {
        ensure!(self.common.is_char_boundary(point), "bad peer cursor");
        position(
            &self.text,
            self.pending.iter().fold(point, |p, op| op.map_position(p)),
        )
    }

    /// Compute a speculative next state. The caller must discard it if a
    /// local change occurred before the editor processed these patches.
    pub fn prepare(&self, change: &Splice) -> Result<(Self, Vec<Patch>)> {
        ensure!(
            change.start <= change.end
                && self.common.is_char_boundary(change.start)
                && self.common.is_char_boundary(change.end),
            "bad peer edit"
        );
        check_text(&change.text)?;
        let mut remote = Delta::splice(change);
        let mut next = self.clone();
        next.common = remote.apply(&self.common)?;
        check_text(&next.common)?;
        for local in &mut next.pending {
            (*local, remote) = transform(local, &remote, self.host);
        }
        next.text = remote.apply(&self.text)?;
        check_text(&next.text)?;
        next.seen += 1;
        let mut patches = Vec::new();
        for s in remote.splices().into_iter().rev() {
            patches.push((
                position(&self.text, s.start)?,
                position(&self.text, s.end)?,
                s.text,
            ));
        }
        Ok((next, patches))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn line_events_match_array_splicing() {
        for initial in ["", "a", "\n", "🪴\n\nabc\n", "日\nb"] {
            let lines: Vec<_> = initial.split('\n').collect();
            for first in 0..=lines.len() {
                for last in first..=lines.len() {
                    for inserted in [vec![], vec![""], vec!["a", "🦀"], vec!["x", ""]] {
                        let mut expected = lines.clone();
                        expected.splice(first..last, inserted.clone());
                        let mut doc = Document::new(initial.into(), true).unwrap();
                        doc.lines(
                            first,
                            last,
                            inserted.into_iter().map(String::from).collect(),
                        )
                        .unwrap();
                        assert_eq!(doc.text(), expected.join("\n"));
                    }
                }
            }
        }
    }

    #[test]
    fn malformed_input_is_rejected() {
        let mut doc = Document::new("🦀".into(), false).unwrap();
        assert!(
            doc.prepare(&Splice {
                start: 4,
                end: 2,
                text: String::new()
            })
            .is_err()
        );
        assert!(
            doc.prepare(&Splice {
                start: 1,
                end: 2,
                text: String::new()
            })
            .is_err()
        );
        assert!(
            doc.prepare(&Splice {
                start: 0,
                end: usize::MAX,
                text: String::new()
            })
            .is_err()
        );
        assert!(doc.acknowledge(1).is_err());
        assert!(doc.project(1).is_err());
        assert!(doc.lines(0, 2, vec![]).is_err());
        assert!(doc.lines(usize::MAX, usize::MAX, vec![]).is_err());
        assert!(doc.lines(0, 1, vec!["a\nb".into()]).is_err());
        assert!(Document::new("nul\0".into(), true).is_err());
    }

    #[test]
    fn deletion_preserves_concurrent_insert_and_cursor() {
        let mut local = Document::new("abcd".into(), true).unwrap();
        local.lines(0, 1, vec!["ab🦀cd".into()]).unwrap();
        assert_eq!(local.project(3).unwrap(), [0, 7]);
        let (doc, patches) = local
            .prepare(&Splice {
                start: 1,
                end: 3,
                text: String::new(),
            })
            .unwrap();
        assert_eq!(doc.text(), "a🦀d");
        assert_eq!(
            patches,
            vec![
                ([0, 6], [0, 7], String::new()),
                ([0, 1], [0, 2], String::new())
            ]
        );
    }

    // Deterministic schedules with arbitrary delays but FIFO delivery per
    // direction. Check the model, the actual patches, and acknowledgements.
    #[test]
    fn delayed_concurrent_operations_converge() {
        let mut seed = 73129_u64;
        let mut pick = |max: usize| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
            (seed >> 32) as usize % max
        };
        for _ in 0..100 {
            let mut docs =
                [true, false].map(|host| Document::new("hello 🌍\n".into(), host).unwrap());
            let mut queues: [VecDeque<(u64, Splice)>; 2] = Default::default();
            for tick in 0..200 {
                let i = pick(2);
                if tick < 125 && pick(3) != 0 {
                    let doc = &mut docs[i];
                    let mut lines: Vec<String> = doc.text().split('\n').map(String::from).collect();
                    let row = pick(lines.len());
                    let text = &mut lines[row];
                    let mut offsets: Vec<_> = text.char_indices().map(|(at, _)| at).collect();
                    offsets.push(text.len());
                    let start = pick(offsets.len());
                    let end = start + pick(offsets.len() - start);
                    let insert = ["", "a", "🧅", "Ʊ", "_", "\n", "abc"][pick(7)];
                    text.replace_range(offsets[start]..offsets[end], insert);
                    if let Some(edit) = doc
                        .lines(row, row + 1, text.split('\n').map(String::from).collect())
                        .unwrap()
                    {
                        queues[1 - i].push_back((doc.seen, edit));
                    }
                } else if let Some((seen, edit)) = queues[i].pop_front() {
                    receive(&mut docs[i], seen, &edit);
                }
            }
            for (doc, queue) in docs.iter_mut().zip(queues) {
                for (seen, edit) in queue {
                    receive(doc, seen, &edit);
                }
            }
            assert_eq!(docs[0].text, docs[1].text);
            for i in 0..2 {
                let seen = docs[1 - i].seen;
                docs[i].acknowledge(seen).unwrap();
                assert!(docs[i].is_synced());
                assert_eq!(docs[i].common, docs[i].text);
            }
        }
    }

    fn receive(doc: &mut Document, seen: u64, edit: &Splice) {
        doc.acknowledge(seen).unwrap();
        let (next, patches) = doc.prepare(edit).unwrap();
        let mut actual = doc.text.clone();
        for (a, b, replacement) in patches {
            actual.replace_range(
                offset(&actual, a).unwrap()..offset(&actual, b).unwrap(),
                &replacement,
            );
        }
        assert_eq!(actual, next.text);
        *doc = next;
    }
}
