use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};

pub const MAX_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_DOCS: usize = 16;
pub const VERSION: u8 = 2;
pub type Id = u32;

pub fn check_label(label: &str) -> Result<()> {
    ensure!(
        !label.trim().is_empty() && label.len() <= 255 && !label.chars().any(char::is_control),
        "invalid name"
    );
    Ok(())
}

pub fn check_text(text: &str) -> Result<()> {
    ensure!(text.len() <= MAX_BYTES, "document exceeds 2 MiB");
    ensure!(!text.contains('\0'), "binary text is unsupported");
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Splice {
    pub start: usize,
    pub end: usize,
    pub text: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Message {
    Open {
        id: Id,
        label: String,
        text: String,
    },
    Edit {
        id: Id,
        seen: u64,
        change: Splice,
    },
    Ack {
        id: Id,
        seen: u64,
    },
    Cursor {
        id: Id,
        seen: u64,
        point: usize,
        selection: Option<[usize; 2]>,
    },
    Away,
    Ping,
    Leave,
}
