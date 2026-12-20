use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use yrs::StickyIndex;

pub const MAX_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_DOCS: usize = 16;
pub const VERSION: u8 = 3;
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

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Message {
    Open {
        id: Id,
        label: String,
        update: String,
    },
    Edit {
        id: Id,
        update: String,
    },
    Ack {
        id: Id,
        seen: u64,
    },
    Cursor {
        id: Id,
        point: StickyIndex,
        selection: Option<[StickyIndex; 2]>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        insert: bool,
    },
    Away,
    Ping,
    Leave,
}
