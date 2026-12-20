# TandemType

TandemType lets two people edit the same text live in Neovim 0.13+. Each person has a local Rust process. The host shares individual buffers, and the guest gets an editable copy with a live cursor and selection. You can work in different files and jump to each other.

This is an experimental pair editor. Start with a disposable copy or a clean Git working tree. Normal Neovim undo can reverse a collaborator's work.

## Install

Both people need Neovim 0.13+, Git, a recent stable Rust toolchain with Cargo, a C compiler, pkg-config and the OpenSSL development files. Linux is the tested platform. For a private checkout, make sure Git can access the repository from each machine.

### Neovim's built-in package manager

Add this to your Neovim configuration.

```lua
vim.pack.add({ 'https://github.com/EthanMash0/tandemtype' })
```

Restart Neovim and accept the install prompt.

### lazy.nvim

Add this plugin specification. You can remove any previous Cargo build hook.

```lua
{
    'EthanMash0/tandemtype',
    opts = {},
}
```

### Automatic daemon builds

On first load, TandemType builds the release daemon in the background or verifies an existing build against the version in `Cargo.toml`. After that, it checks local file metadata on load and after `vim.pack` updates. A current build starts no subprocesses. Changes to Rust sources, the manifest or the lockfile trigger a new build. Lua-only updates skip Cargo.

Keep both peers' plugins up to date. You can edit while Cargo runs. `:TandemHost` and `:TandemJoin` wait for the daemon and then start automatically. Use `:TandemStatus` to check progress or `:TandemLeave` to cancel a queued session. If a build fails, run `:checkhealth tandemtype` and retry with `:TandemBuild`.

### Optional settings

The plugin works without a setup call. It uses your username for your display name and listens on loopback by default. To customize these, call `setup` after `vim.pack.add` or put the same settings in `opts` with lazy.nvim.

```lua
require('tandemtype').setup({
    name = 'Alice',
    bind = '127.0.0.1:0',
})
```

Set `cmd` to use your own executable and skip automatic builds. To manage builds yourself with the default lookup, set `auto_build = false`. In that mode the plugin looks for its release build, then its debug build, then `tandemtype` on PATH.

The plugin installs no key mappings. Customize `TandemCursor`, `TandemInsert`, `TandemName` and `TandemSelection` through your colorscheme.

## Try it locally

1. Open a named text file, enter some text, leave insert mode and run `:TandemHost`.
2. The host displays a six-digit code on systems with a private Unix runtime directory. Run `:TandemInvite` to display it again.
3. Open a second Neovim instance with the plugin installed. Use `:TandemJoin 123456`, substituting your code. Both terminals must share the same account and `XDG_RUNTIME_DIR`. If no code appears, use `:TandemInvite!` on the host to copy the full invitation and `:TandemJoin!` on the guest to read the clipboard.
4. Type in either editor. Try selecting text or running `:TandemJump`. The host can open another file and run `:TandemShare` to add it.
5. Check `:TandemStatus` in both editors. Wait for `syncing` to clear, save on the host with `:write`, then run `:TandemLeave` before quitting Neovim. Force-quitting during a sync can lose pending edits.

## Connect two machines

On the host, choose a specific LAN or VPN address reachable by your collaborator. For example, if your address is `192.168.1.23`, run `:TandemHost 192.168.1.23:7654`. Use port `0` to request an available port. The default `127.0.0.1:0` only works on the same machine unless you forward the port.

Use `:TandemInvite!` to copy the full invitation and share it privately with your collaborator. It contains the address and a 22-character token. The guest copies the invitation and runs `:TandemJoin!`, or runs `:TandemJoin` and pastes the entire single line into the hidden prompt. Both computers need the current build. Older invitations are incompatible.

The six-digit shortcut works only for loopback hosts sharing a private runtime directory. The host keeps the full invitation in a locked, owner-only file there until the guest connects or the host cancels. An abrupt exit may leave a stale file, which the guest rejects.

Anyone holding the invitation can take the guest slot. Use this with people you trust to edit your code. Only one guest can edit at a time. There is no discovery service, relay or NAT traversal.

## Rejoining after a disconnect

If the guest leaves or loses the connection, the host keeps the same port and returns to `Waiting for guest`. Use `:TandemInvite!` to copy the **new** invitation, or `:TandemInvite` for a new local code. The old invitation expires. The host can keep editing while waiting. Run `:TandemLeave` on the host to stop listening.

The next guest gets fresh copies of all previously shared buffers, including unsaved host edits. Unsent changes in a disconnected guest's old buffers stay separate. Save those buffers first if there are any unconfirmed edits. They are not replayed on rejoin.

## Highlighting and cursors

Guest buffers use the shared filename and contents for local filetype detection. Your own `FileType` hooks, syntax settings and installed Tree-sitter parsers determine the highlighting. For an unrecognized file, set the type in the guest buffer with a command such as `:setlocal filetype=lua`.

In Normal mode, the peer cursor highlights the character under it. In Insert mode, a thin caret marks the gap where the next character will go. It occupies one display cell without changing the text. When the caret and your cursor overlap on a character, your cursor marks the shared position. Jump and Follow temporarily allow the cursor just past the end of a line. Both peers need an updated plugin and daemon to show Insert mode.

## Commands

| Command | Effect |
| --- | --- |
| `:TandemBuild` | Run a release build and verify the daemon in the installed plugin directory. |
| `:TandemHost [IP:port]` | Offer the current named text buffer. Its contents at connection time include unsaved edits. |
| `:TandemInvite[!]` | Display the local code when available, otherwise the full invitation. Add `!` to copy the full invitation. |
| `:TandemJoin [code]` | Enter a six-digit local code or leave it out to get a hidden prompt. |
| `:TandemJoin!` | Join from the system clipboard. |
| `:TandemShare` | Add the current named buffer as host after connecting. |
| `:TandemFiles` | Pick a shared buffer, including guest copies that opened in the background. |
| `:TandemStatus` | Show build progress or the connection, pending edits and current shared filename. |
| `:TandemJump` | Go to the peer's cursor. |
| `:TandemFollow` | Toggle following the peer. Entering insert mode or leaving the window stops following. |
| `:TandemLeave` | Cancel a queued session, leave as guest or stop hosting. Keep all buffers. |

## File safety and current limits

- The host controls writes. The daemon exchanges text, never opens a peer-supplied path and never writes the shared files. Your own editor plugins, including autosave or formatters, still run.
- Guest copies are unnamed, with swap, modelines and persistent undo disabled. Use `:saveas local-copy.txt` to keep a local copy. The peer's label is available as `b:tandemtype_label`.
- Each session supports two people and up to 16 UTF-8 buffers of 2 MiB each. Only visible lines are shared. Final-newline and line-ending options stay local. Presence supports characterwise and linewise selections.
- Your peer can see every change in a shared buffer. Keep secrets out of shared text. Review changes before running code. Treat invitations like passwords, including in clipboard history.
- A reload or unload of a shared buffer ends the session. A broken connection can leave unconfirmed changes. Save copies on both sides and compare them before resuming. Sessions currently have no persistent history, automatic reconnect, per-author undo or directory mirroring.

## Development

The Rust library uses [Yrs](https://github.com/y-crdt/y-crdt) to merge concurrent edits and track cursor positions. It also handles peer messages and TLS transport. The executable bridges local editor events to that library. Neovim uses MessagePack-RPC over stdio. Other editors can use `tandemtype json`. See [the protocol and concurrency notes](docs/protocol.md).

To try a development checkout without installing it, run these commands from the repository root. For the guest, run the same Neovim command without the filename in another terminal.

```sh
nvim --clean --cmd "set runtimepath^=$PWD" demo.txt
```

Run the checks from the repository root.

```sh
cargo fmt --check
cargo clippy --locked --all-targets --all-features -- -D warnings
cargo test --locked
./tests/run.sh
```

The integration suite needs Bash, Python 3, GNU timeout and Neovim 0.13+. It checks automatic builds and runs two standalone JSON clients and pairs of headless editors, including a live Insert-mode test. By default it uses loopback TCP. Linux environments that prohibit socket binding can run `./tests/run.sh --pipes` to exercise the TLS and session code over named pipes. Set `TANDEMTYPE_PANELS` to a local nvim-panels checkout to run the cursor test with its file tree and buffer bar.
