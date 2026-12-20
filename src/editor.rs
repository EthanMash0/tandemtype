use crate::msgpack;
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::io::{self, BufRead, Write};
use tokio::sync::mpsc;

pub struct Editor {
    pub nvim: bool,
    pub channel: u64,
    input: mpsc::Receiver<Result<Value>>,
}

impl Editor {
    pub fn start(nvim: bool) -> Self {
        let (sender, input) = mpsc::channel(64);
        std::thread::spawn(move || {
            let mut stdin = io::stdin().lock();
            loop {
                let result = read(&mut stdin, nvim);
                let done = result.is_err();
                if sender.blocking_send(result).is_err() || done {
                    break;
                }
            }
        });
        Self {
            nvim,
            channel: 0,
            input,
        }
    }
    pub async fn next(&mut self) -> Result<Value> {
        self.input.recv().await.context("editor closed")?
    }
    pub fn emit(&self, event: Value) -> Result<()> {
        let mut out = io::stdout().lock();
        if self.nvim {
            // Never interpolate peer input into code, even for filenames.
            let rpc = json!([
                2,
                "nvim_exec_lua",
                ["require('tandemtype')._event(...)", [self.channel, event]]
            ]);
            msgpack::write(&mut out, &rpc)?;
        } else {
            serde_json::to_writer(&mut out, &event)?;
            writeln!(out)?;
        }
        out.flush()?;
        Ok(())
    }
}

fn read(input: &mut impl BufRead, nvim: bool) -> Result<Value> {
    if nvim {
        let mut v = msgpack::read(input)?;
        ensure!(
            v[0] == 2 && v[1] == "tandemtype" && v[2].is_array(),
            "expected tandemtype notification"
        );
        Ok(v[2].take())
    } else {
        let mut line = String::new();
        ensure!(input.read_line(&mut line)? > 0, "editor closed");
        Ok(serde_json::from_str(&line)?)
    }
}
