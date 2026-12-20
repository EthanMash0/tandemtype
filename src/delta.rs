//! Pairwise text operations. Lengths are UTF-8 bytes. Unmentioned tails
//! are unchanged. A concurrent insertion can split a deletion in two.
use crate::protocol::Splice;
use anyhow::{Result, ensure};

#[derive(Clone, Debug, PartialEq, Eq)]
enum Part {
    Keep(usize),
    Cut(usize),
    Add(String),
}

#[derive(Clone, Debug, Default)]
pub(crate) struct Delta(Vec<Part>);

impl Delta {
    pub fn splice(change: &Splice) -> Self {
        let mut op = Self::default();
        op.push(Part::Keep(change.start));
        op.push(Part::Add(change.text.clone()));
        op.push(Part::Cut(change.end - change.start));
        op
    }

    fn push(&mut self, part: Part) {
        use Part::*;
        match (self.0.last_mut(), part) {
            (_, Keep(0) | Cut(0)) => {}
            (_, Add(s)) if s.is_empty() => {}
            (Some(Keep(a)), Keep(b)) | (Some(Cut(a)), Cut(b)) => *a += b,
            (Some(Add(a)), Add(b)) => a.push_str(&b),
            (_, p) => self.0.push(p),
        }
    }

    pub fn splices(&self) -> Vec<Splice> {
        let mut out = Vec::new();
        let mut at = 0;
        let mut current = None;
        for part in &self.0 {
            if let Part::Keep(n) = part {
                out.extend(current.take());
                at += n;
                continue;
            }
            let edit = current.get_or_insert_with(|| Splice {
                start: at,
                end: at,
                text: String::new(),
            });
            match part {
                Part::Cut(n) => {
                    at += n;
                    edit.end = at;
                }
                Part::Add(s) => edit.text.push_str(s),
                Part::Keep(_) => unreachable!(),
            }
        }
        out.extend(current);
        out
    }

    pub fn apply(&self, old: &str) -> Result<String> {
        let mut result = String::new();
        let mut pos = 0;
        for edit in self.splices() {
            ensure!(
                old.is_char_boundary(edit.start) && old.is_char_boundary(edit.end),
                "invalid UTF-8 offset"
            );
            result.push_str(&old[pos..edit.start]);
            result.push_str(&edit.text);
            pos = edit.end;
        }
        result.push_str(&old[pos..]);
        Ok(result)
    }

    pub fn map_position(&self, mut pos: usize) -> usize {
        let mut out = 0;
        for part in &self.0 {
            match part {
                Part::Keep(n) if pos < *n => return out + pos,
                Part::Keep(n) => {
                    pos -= n;
                    out += n;
                }
                Part::Cut(n) => pos = pos.saturating_sub(*n),
                Part::Add(s) => out += s.len(),
            }
        }
        out + pos
    }
}

/// Return (a after b, b after a). Host wins ties between insertions.
/// Only consume old bytes once when both authors delete the same range.
pub(crate) fn transform(a: &Delta, b: &Delta, a_first: bool) -> (Delta, Delta) {
    use Part::*;
    let mut ai = a.0.iter().cloned();
    let mut bi = b.0.iter().cloned();
    let (mut x, mut y) = (ai.next(), bi.next());
    let (mut left, mut right) = (Delta::default(), Delta::default());
    while x.is_some() || y.is_some() {
        if matches!(x, Some(Add(_))) && (a_first || !matches!(y, Some(Add(_)))) {
            if let Some(Add(s)) = x {
                right.push(Keep(s.len()));
                left.push(Add(s));
            }
            x = ai.next();
            continue;
        }
        if let Some(Add(s)) = y {
            left.push(Keep(s.len()));
            right.push(Add(s));
            y = bi.next();
            continue;
        }
        let remaining = |part: &Option<Part>| match part {
            Some(Cut(n) | Keep(n)) => *n,
            None => usize::MAX,
            _ => unreachable!(),
        };
        let n = remaining(&x).min(remaining(&y));
        match (&x, &y) {
            (Some(Cut(_)), Some(Cut(_))) => {}
            (Some(Cut(_)), _) => left.push(Cut(n)),
            (_, Some(Cut(_))) => right.push(Cut(n)),
            _ => {
                left.push(Keep(n));
                right.push(Keep(n));
            }
        }
        for (part, iter) in [(&mut x, &mut ai), (&mut y, &mut bi)] {
            if let Some(Cut(len) | Keep(len)) = part {
                *len -= n;
                if *len == 0 {
                    *part = iter.next();
                }
            }
        }
    }
    (left, right)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn concurrent_replacements_converge() {
        let base = "a🦀b\nc";
        let mut ops = vec![];
        for start in 0..=base.len() {
            for end in start..=base.len() {
                if base.get(start..end).is_some() {
                    for text in ["", "xyz", "🥕\n"] {
                        ops.push(Delta::splice(&Splice {
                            start,
                            end,
                            text: text.into(),
                        }));
                    }
                }
            }
        }
        for a in &ops {
            for b in &ops {
                let (aa, bb) = transform(a, b, true);
                assert_eq!(
                    aa.apply(&b.apply(base).unwrap()).unwrap(),
                    bb.apply(&a.apply(base).unwrap()).unwrap(),
                    "{a:?} {b:?}"
                );
            }
        }
    }
}
