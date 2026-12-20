//! Editor-independent pair editing and transport.
mod changes;
pub mod document;
#[cfg(unix)]
mod local_code;
pub mod protocol;
pub mod transport;
