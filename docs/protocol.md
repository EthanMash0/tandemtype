# TandemType protocol v3

## Local editor connection

Start one process per session. Run `tandemtype json` for one UTF-8 JSON array per line on stdin and stdout. Flush after each line. Diagnostics go to stderr. The first input chooses the role. Use a channel value of 0 in JSON mode.

```json
["host",0,"Alice","127.0.0.1:0"]
```

The host gets `["invite","IP:port/token",code]`. The final field is a six-digit string for a local session or null. A guest on the same account can substitute that string for the invitation. A second process starts with `["join",0,"Bob","IP:port/token"]`. Each receives `["connected","other user's name"]`. Wait for this event before sharing. Send `["leave"]` or close stdin to cancel a pending connection.

Neovim runs `tandemtype nvim` with `jobstart(..., {rpc=true})`. The same arrays are the argument list of MessagePack-RPC notifications `[2, "tandemtype", array]`. Supply the actual job channel as the second field of the first input. Output uses the fixed notification `[2, "nvim_exec_lua", ["require('tandemtype')._event(...)", [channel, array]]]`. Only the local adapter has access to Neovim RPC. The network parser accepts a closed set of data messages.

### Editor to process

| Event | Meaning |
| --- | --- |
| `["share", id, label, text]` | Host only. Use increasing IDs starting at 1. Label is a display name. |
| `["bytes", id, start, removed, text]` | Replace `removed` bytes beginning at absolute byte offset `start` with `text`. The Neovim adapter can append a sixth field for a batch of splices. |
| `["applied", id, generation, ok]` | Reply once to each patch. Use the generation from that patch. |
| `["cursor", id, point, selection]` | Point is [row, byte column]. Selection is null or [start point, exclusive end point]. Append `true` for an Insert-mode caret when supported. |
| `["away"]` | Hide presence while outside a shared buffer. |
| `["resume"]` | Host only. Confirm that the old guest is detached and request a fresh invitation. |
| `["leave"]` | Stop hosting or leave as guest. |

### Process to editor

| Event | Meaning |
| --- | --- |
| `["open", id, label, text]` | Create a guest buffer in memory. The label is an untrusted basename for display and local filetype detection. Never open it as a path. |
| `["patch", id, generation, edits]` | Apply the ordered [start point, exclusive end point, replacement text] triples. |
| `["synced", id, generation]` | Peer acknowledged the local edits through this generation. This provides no disk persistence guarantee. |
| `["cursor", id, generation, point, selection]` | Render the peer's presence if the local generation still matches. An optional final `true` marks an insertion point before the next character. |
| `["away"]` | Clear the peer cursor and selection. |
| `["disconnected", clean]` | Host only. The guest left explicitly if `clean` is true. Otherwise the connection failed. |
| `["left"]` or `["error", reason]` | Stop syncing and leave buffers available for recovery. |

On `disconnected`, the host editor retains its shared buffers, clears remote presence and stops sending edits. Send `resume` after retiring the old guest's local events, or `leave` to stop. The daemon discards any old edits before `resume`, rotates credentials and emits a new `invite` on the same port. On the next `connected`, send fresh `share` snapshots in ID order with generations reset to zero. Each connection gets new Yrs replicas. The guest must reconcile any unconfirmed edits separately.

All positions are zero-based UTF-8 byte boundaries. Join buffer lines with LF, omitting the editor's implicit final newline. The empty document has one empty line. Start a generation counter at zero for each document. Increment it once per local `bytes` event, including a no-op. Never echo remote patches as local changes.

Cursor coordinates stay identical across modes. In Neovim RPC mode the daemon appends `true` to `connected` when both daemons support the optional insertion flag. The plugin omits the flag otherwise. JSON clients can send the flag to an updated daemon, which handles compatibility with earlier v3 peers.

On receipt of a patch compare its generation with the current one. If different, send `applied` with false and leave the buffer alone. Rust recomputes the patch over any new local edits. Otherwise apply all triples in the supplied order, including an empty list, then send true. Neither action increments the counter. End the session on a partial application failure.

### Byte ranges and batches

A standalone adapter can send one exact replacement at a time. For instance, `["bytes",1,0,0,"a"]` inserts an `a` before the first character of document 1. Replacing a crab emoji removes four bytes. Both endpoints of each replacement must be UTF-8 boundaries.

Neovim's `on_bytes` reports positions and sizes, sometimes before the replacement text is readable. The plugin collects those events until the command finishes. It increments the generation when the first event arrives, reads the affected rows once and flushes the batch before replying to a patch, reporting a cursor or leaving. The optional sixth field is a chronological list of `[absolute_start, removed_bytes, added_bytes]` triples. Each triple uses the buffer state immediately before that splice, including Neovim's implicit final LF for line operations. The outer replacement describes the final text of the affected window and excludes the implicit LF.

For example, starting with `aaa`, `["bytes",1,0,3,"aaaa",[[0,0,1]]]` preserves the insertion at byte zero. The daemon tracks which original bytes survive all splices, checks them against the final window and inserts only the gaps. This preserves separate edits in one command. A compound command can omit an intermediate splice, such as deleting an empty placeholder after a linewise paste. If the spans cannot explain the final text, the daemon uses one replacement for the window, retaining the longest common prefix first and then the longest remaining common suffix on UTF-8 boundaries. This fallback can lose positional intent within repeated text.

## Peer connection

Each host generates a fresh self-signed ECDSA certificate and a 16-byte random invitation secret. The 22-character token is the unpadded base64url encoding of that secret. Both peers use TLS 1.2 or newer. The application authenticates the host certificate using the invitation instead of a public trust store.

The host sends a fresh 32-byte challenge inside TLS and a 32-byte HMAC-SHA256 tag. The guest verifies it before returning its own tag. The host verifies the guest tag. Each tag uses the invitation secret as the key and concatenates the ASCII prefix `collab/v2/`, the ASCII role (`host` or `guest`), the 32-byte [TLS server endpoint binding](https://www.rfc-editor.org/rfc/rfc5929.html#section-4) and the challenge. The handshake retains the existing prefix so peers can report a version mismatch after authentication. The invitation secret stays out of the handshake. After verification, both send a framed JSON hello with `version` equal to 3 and a display `name`. This application handshake is experimental and has not been independently audited.

The optional hello field `insert_cursor: true` advertises support for the optional `insert: true` field in cursor frames. Both default to false. Send the cursor field only when the peer advertised support.

Subsequent frames use a big-endian u32 byte length and UTF-8 JSON. The [wire schema](../src/protocol.rs) defines `open`, `edit`, `ack`, `cursor`, `away`, `ping` and `leave`. Each endpoint sends a heartbeat every 10 seconds. A read with no complete frame in 45 seconds ends the session. There is one ordered stream per direction.

## Concurrent editing

Each shared buffer has an independent, in-memory Yrs document with one `Y.Text` root named `text`. The editor-facing offsets use `OffsetKind::Bytes`. The host and guest use Yrs client IDs 1 and 2 within that document. No history is reused across sessions.

- The host initializes the text once. The `open` frame carries a full Yrs state update, so both editors refer to the same initial items.
- Each changed `bytes` event produces one Yrs transaction. The `edit` frame carries only that transaction's update. Both frames encode the binary Yrs v1 payload as unpadded base64url in `update`.
- Yrs merges concurrent operations by item identity. Cursor and selection endpoints travel as serialized Yrs sticky indexes with right association. The receiving daemon resolves them against its current editor replica.
- The receiver integrates each update into a preview replica and converts the observed Yrs text delta into editor patches in descending byte order. The preview never originates edits. While awaiting confirmation, the daemon pauses inbound peer processing and accepts local edits on the editor replica.
- If the editor rejects a stale patch, the daemon rebuilds the preview from the current editor replica and retries the same update. On success it applies the update to the editor replica and sends `ack`. Its `seen` value counts accepted peer edit frames for this document. This count drives the sync indicator. Yrs handles merge ordering independently.

Version 3 changes both the editor event format and the peer protocol. Update the plugin and rebuild the daemon on both machines. A disconnect discards the in-memory replicas.
