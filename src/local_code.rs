//! A six-digit local lookup is only a convenience for processes under the
//! same account. Only a full, random invitation can authenticate on the wire.
use anyhow::{Context, Result, ensure};
use openssl::rand::rand_bytes;
use std::{
    fs::{self, File, OpenOptions},
    io::{ErrorKind, Read, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::PathBuf,
};

fn private_runtime() -> Result<PathBuf> {
    let dir = PathBuf::from(std::env::var_os("XDG_RUNTIME_DIR").context("no runtime directory")?);
    let meta = dir.symlink_metadata()?;
    ensure!(
        dir.is_absolute()
            && meta.is_dir()
            && meta.mode() & 0o077 == 0
            && meta.uid() == rustix::process::geteuid().as_raw(),
        "runtime directory must be private"
    );
    Ok(dir)
}

pub struct LocalCode {
    pub digits: String,
    path: PathBuf,
    file: File,
}

impl LocalCode {
    pub fn register(invitation: &str) -> Result<Self> {
        let dir = private_runtime()?;
        for _ in 0..16 {
            let mut random = [0; 4];
            rand_bytes(&mut random)?;
            let digits = format!("{:06}", u32::from_be_bytes(random) % 1_000_000);
            let path = dir.join(format!("tandemtype-{digits}.invite"));
            let file = match OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)
            {
                Ok(f) => f,
                Err(e) if e.kind() == ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e.into()),
            };
            let mut record = Self { digits, path, file };
            record.file.try_lock()?;
            record.file.write_all(invitation.as_bytes())?;
            return Ok(record);
        }
        anyhow::bail!("no available local code")
    }
}

impl Drop for LocalCode {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.path);
    }
}

pub fn resolve(digits: &str) -> Result<String> {
    ensure!(
        digits.len() == 6 && digits.bytes().all(|c| c.is_ascii_digit()),
        "expected six digits"
    );
    let path = private_runtime()?.join(format!("tandemtype-{digits}.invite"));
    let meta = path.symlink_metadata()?;
    ensure!(
        meta.is_file()
            && meta.uid() == rustix::process::geteuid().as_raw()
            && meta.mode() & 0o077 == 0
            && meta.len() <= 256,
        "invalid local invitation"
    );
    let file = File::open(path)?;
    // Ignore files left by a crashed host.
    ensure!(
        matches!(file.try_lock(), Err(std::fs::TryLockError::WouldBlock)),
        "expired code"
    );
    let mut invitation = String::new();
    file.take(256).read_to_string(&mut invitation)?;
    Ok(invitation)
}
