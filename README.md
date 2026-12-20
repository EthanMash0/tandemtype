# TandemType

TandemType lets two people edit the same text live in Neovim 0.13+. Each person has a local Rust process. The host shares individual buffers, and the guest gets an editable copy with a live cursor and selection. You can work in different files and jump to each other.

This is an experimental pair editor. Start with a disposable copy or a clean Git working tree. Normal Neovim undo can reverse a collaborator's work.

## Try it locally

Both users need Neovim 0.13+, a recent stable Rust toolchain with Cargo, a C compiler, pkg-config and the OpenSSL development files. Linux is the tested platform.

From the repository root, build once and launch the first editor.

```sh
cargo build --release --locked
nvim --clean --cmd "set runtimepath^=$PWD" /tmp/tandemtype-demo.txt
```

1. Enter some text, leave insert mode and run `:TandemHost`.
2. The host displays a six-digit code on systems with a private Unix runtime directory. Run `:TandemInvite` to display it again.
3. In a second terminal in the same directory, run `nvim --clean --cmd "set runtimepath^=$PWD"` with no file argument. Use `:TandemJoin 123456`, substituting your code. Both terminals must share the same account and `XDG_RUNTIME_DIR`. If no code appears, use `:TandemInvite!` on the host to copy the full invitation and `:TandemJoin!` on the guest to read the clipboard.
4. Type in either editor. Try selecting text or running `:TandemJump`. The host can open another file and run `:TandemShare` to add it.
5. Check `:TandemStatus` in both editors. Wait for `syncing` to clear, save on the host with `:write`, then run `:TandemLeave` before quitting Neovim. Force-quitting during a sync can lose pending edits.

## Connect two machines

On the host, choose a specific LAN or VPN address reachable by your collaborator. For example, if your address is `192.168.1.23`, run `:TandemHost 192.168.1.23:7654`. Use port `0` to request an available port. The default `127.0.0.1:0` only works on the same machine unless you forward the port.

Use `:TandemInvite!` to copy the full invitation and share it privately with your collaborator. It contains the address and a 22-character token. The guest copies the invitation and runs `:TandemJoin!`, or runs `:TandemJoin` and pastes the entire single line into the hidden prompt. Both computers need the current build. Older invitations are incompatible.

The six-digit shortcut works only for loopback hosts sharing a private runtime directory. The host keeps the full invitation in a locked, owner-only file there until the guest connects or the host cancels. An abrupt exit may leave a stale file, which the guest rejects.

Anyone holding the invitation can take the guest slot. Use this with people you trust to edit your code. The listener closes after one guest connects. There is no discovery service, relay or NAT traversal.

## Load with your existing configuration

Put this in your Neovim startup configuration, adjusting the path to your checkout. The plugin finds the release build under the repository root, then a debug build, then `tandemtype` on PATH.

```lua
vim.opt.rtp:prepend(vim.fn.expand('~/Projects/tandemtype'))
require('tandemtype').setup({
    name = 'Ethan',
    -- cmd = '/absolute/path/to/tandemtype',
    -- bind = '127.0.0.1:0',
})
```

Run `:checkhealth tandemtype` to verify the editor version and executable. The plugin installs no key mappings. Customize `TandemCursor`, `TandemName`, and `TandemSelection` through your colorscheme.

| Command | Effect |
| --- | --- |
| `:TandemHost [IP:port]` | Offer the current named text buffer. Its contents at connection time include unsaved edits. |
| `:TandemInvite[!]` | Display the local code when available, otherwise the full invitation. Add `!` to copy the full invitation. |
| `:TandemJoin [code]` | Enter a six-digit local code or leave it out to get a hidden prompt. |
| `:TandemJoin!` | Join from the system clipboard. |
| `:TandemShare` | Add the current named buffer as host after connecting. |
| `:TandemFiles` | Pick a shared buffer, including guest copies that opened in the background. |
| `:TandemStatus` | Show connection, pending edits and the current shared filename. |
| `:TandemJump` | Go to the peer's cursor. |
| `:TandemFollow` | Toggle following the peer. Entering insert mode or leaving the window stops following. |
| `:TandemLeave` | End the session and keep all buffers. |

## File safety and current limits

- The host controls writes. The daemon exchanges text, never opens a peer-supplied path and never writes the shared files. Your own editor plugins, including autosave or formatters, still run.
- Guest copies are unnamed, with swap, modelines and persistent undo disabled. Use `:saveas /path/to/a/new/file` to keep a local copy. Set a filetype manually if desired. The peer's label is available as `b:tandemtype_label`.
- Each session supports two people and up to 16 UTF-8 buffers of 2 MiB each. Only visible lines are shared. Final-newline and line-ending options stay local. Presence supports characterwise and linewise selections.
- Your peer can see every change in a shared buffer. Keep secrets out of shared text. Review changes before running code. Treat invitations like passwords, including in clipboard history.
- A reload or unload of a shared buffer ends the session. A broken connection can leave unconfirmed changes. Save copies on both sides, compare them, and start a fresh session with the reconciled file. Sessions currently have no persistent history, automatic reconnect, per-author undo or directory mirroring.

## Development

The Rust library contains the document model, peer messages and TLS transport. The executable bridges local editor events to that library. Neovim uses MessagePack-RPC over stdio. Other editors can use `tandemtype json`. See [the protocol and concurrency notes](docs/protocol.md).

```sh
cargo fmt --check
cargo clippy --locked --all-targets --all-features -- -D warnings
cargo test --locked
./tests/run.sh
```

The integration suite needs Bash, Python 3, GNU timeout and Neovim 0.13+. It runs two standalone JSON clients and two headless editors. By default it uses loopback TCP. Linux environments that prohibit socket binding can run `./tests/run.sh --pipes` to exercise the TLS and session code over named pipes. Set `TANDEMTYPE_PANELS` to a local nvim-panels checkout to run the cursor test with its file tree and buffer bar.
