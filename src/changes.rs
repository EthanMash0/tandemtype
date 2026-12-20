//! Neovim can report several byte splices before their final contents can
//! be read. Keep track of surviving original bytes so separate edits stay
//! separate, even when all the characters in a run are identical.
use std::ops::Range;

pub(crate) struct Change<'a> {
    pub range: Range<usize>,
    pub insert: &'a str,
}

// A run of original bytes still present at "at" in the evolving buffer.
#[derive(Clone, Copy)]
struct Run {
    original: usize,
    at: usize,
    len: usize,
}

fn surviving_runs(start: usize, len: usize, spans: &[[usize; 3]]) -> Option<(Vec<Run>, usize)> {
    // Include Neovim's implicit final LF when accounting for line operations
    // at EOF. Neither the LF nor a position after it enters the shared text.
    let mut size = len + 1;
    let mut runs = vec![Run {
        original: 0,
        at: 0,
        len: size,
    }];
    for &[absolute, removed, added] in spans {
        let pos = absolute.checked_sub(start)?;
        let end = pos.checked_add(removed)?;
        if end > size {
            return None;
        }
        size = (size - removed).checked_add(added)?;
        let first = runs.partition_point(|r| r.at + r.len <= pos);
        let last = runs.partition_point(|r| r.at < end);
        let left = runs.get(first).filter(|r| r.at < pos).map(|r| Run {
            len: pos - r.at,
            ..*r
        });
        let right = last
            .checked_sub(1)
            .map(|i| runs[i])
            .filter(|r| r.at + r.len > end)
            .map(|r| Run {
                original: r.original + (end - r.at),
                at: end,
                len: r.at + r.len - end,
            });
        for run in &mut runs[last..] {
            run.at = run.at - removed + added;
        }
        let right = right.map(|r| Run {
            at: pos + added,
            ..r
        });
        runs.splice(first..last, left.into_iter().chain(right));
    }
    Some((runs, size))
}

fn exact<'a>(
    old: &str,
    new: &'a str,
    start: usize,
    spans: &[[usize; 3]],
) -> Option<Vec<Change<'a>>> {
    let (runs, size) = surviving_runs(start, old.len(), spans)?;
    if size != new.len() + 1 {
        return None;
    }
    let mut changes = Vec::new();
    let (mut a, mut b) = (0, 0);
    let eof = Run {
        original: old.len(),
        at: new.len(),
        len: 0,
    };
    for run in runs.into_iter().chain([eof]) {
        let x = run.original.min(old.len());
        let y = run.at.min(new.len());
        let len = run.len.min(old.len() - x).min(new.len() - y);
        if old.get(x..x + len)? != new.get(y..y + len)? {
            return None;
        }
        let insert = new.get(b..y)?;
        let removed = old.get(a..x)?;
        if removed != insert {
            // A formatter may report a whole-buffer replacement for one
            // inserted line. Preserve the unchanged prefix and suffix
            // inside that replacement, including their cursor anchors.
            if !removed.is_empty()
                && !insert.is_empty()
                && (removed.contains('\n') || insert.contains('\n'))
            {
                changes.push(narrow(removed, insert, start + a));
            } else {
                changes.push(Change {
                    range: start + a..start + x,
                    insert,
                });
            }
        }
        a = x + len;
        b = y + len;
    }
    Some(changes)
}

fn narrow<'a>(old: &str, new: &'a str, start: usize) -> Change<'a> {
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
    Change {
        range: start + prefix..start + old.len() - suffix,
        insert: &new[prefix..new.len() - suffix],
    }
}

pub(crate) fn changes<'a>(
    old: &str,
    new: &'a str,
    start: usize,
    spans: &[[usize; 3]],
) -> Vec<Change<'a>> {
    if !spans.is_empty() {
        if let Some(changes) = exact(old, new, start, spans) {
            return changes;
        }
        // A compound command can omit a byte event (e.g. a linewise paste
        // that removes an empty placeholder). Use one
        // replacement, retaining the longest prefix, then the longest suffix.
        if old != new {
            return vec![narrow(old, new, start)];
        }
    }
    if old == new {
        return vec![];
    }
    vec![Change {
        range: start..start + old.len(),
        insert: new,
    }]
}

#[cfg(test)]
mod tests {
    use super::*;

    fn replay(old: &str, edits: Vec<Change>) -> String {
        let mut s = old.to_owned();
        for change in edits.into_iter().rev() {
            s.replace_range(change.range, change.insert);
        }
        s
    }

    #[test]
    fn eof_line_operations_keep_the_final_lf_virtual() {
        for original in ["", "x", "x\ny", "🦀\nβ\n", "a\na\na"] {
            let lines: Vec<_> = original.split('\n').collect();
            for first in 0..=lines.len() {
                for last in first..=lines.len() {
                    for inserted in [vec![], vec![""], vec!["β", "🦀"], vec!["a", ""]] {
                        let mut expected = lines.clone();
                        expected.splice(first..last, inserted.clone());
                        let expected = expected.join("\n");
                        let size =
                            |slice: &[&str]| slice.iter().map(|s| s.len() + 1).sum::<usize>();
                        let span = [
                            size(&lines[..first]),
                            size(&lines[first..last]),
                            if first == 0 && last == lines.len() && inserted.is_empty() {
                                1
                            } else {
                                size(&inserted)
                            },
                        ];
                        let edits = exact(original, &expected, 0, &[span]).unwrap();
                        assert_eq!(replay(original, edits), expected);
                    }
                }
            }
        }
    }

    #[test]
    fn fallback_handles_omitted_placeholder_deletion() {
        let edits = changes("β", "🦀", 0, &[[0, 3, 1], [0, 0, 5]]);
        assert_eq!(replay("β", edits), "🦀");
    }

    #[test]
    fn overlapping_and_disjoint_splices_keep_their_positions() {
        let changes = exact(
            "aaaaa",
            "aXaaaaa",
            10,
            &[[10, 0, 2], [11, 1, 1], [15, 1, 0], [16, 0, 1]],
        )
        .unwrap();
        assert_eq!(changes.len(), 3);
        assert_eq!(changes[0].range, 10..10);
        assert_eq!(changes[0].insert, "aX");
        assert_eq!(changes[1].range, 13..14);
        assert_eq!(changes[2].range, 15..15);
    }

    #[test]
    fn batches_reconstruct_random_utf8_edits() {
        let mut seed = 53912_u64;
        let mut pick = |max: usize| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
            (seed >> 32) as usize % max
        };
        for _ in 0..500 {
            let original = "aaaa\n🦀β🦀\n👩‍💻";
            let mut expected = original.to_owned();
            let mut spans = vec![];
            for _ in 0..20 {
                let mut offsets: Vec<_> = expected.char_indices().map(|(i, _)| i).collect();
                offsets.push(expected.len());
                let i = pick(offsets.len());
                let start = offsets[i];
                let end = offsets[i + pick(offsets.len() - i)];
                let replacement = ["", "🧅", "\n", "a", "aaa", "ββ"][pick(6)];
                expected.replace_range(start..end, replacement);
                spans.push([start, end - start, replacement.len()]);
            }
            let edits = exact(original, &expected, 0, &spans).unwrap();
            assert_eq!(replay(original, edits), expected);
        }
    }
}
