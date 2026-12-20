# Pair editing protocol v1

## Local editor connection

Start one process per session. Run `collab json` for one UTF-8 JSON array per line on stdin and stdout. Flush after each line. Diagnostics go to stderr. The first input chooses the role. Use a channel value of 0 in JSON mode.

```json
["host",0,"Alice","127.0.0.1:0"]
```

The host gets `["invite","IP:port/token"]`. A second process starts with `["join",0,"Bob","IP:port/token"]`. Each receives `["connected","other user's name"]`. Wait for this event before sharing. Send `["leave"]` or close stdin to cancel a pending connection.

Neovim runs `collab nvim` with `jobstart(..., {rpc=true})`. The same arrays are the argument list of MessagePack-RPC notifications `[2, "collab", array]`. Supply the actual job channel as the second field of the first input. Output uses the fixed notification `[2, "nvim_exec_lua", ["require('collab')._event(...)", [channel, array]]]`. Only the local adapter has access to Neovim RPC. The network parser accepts a closed set of data messages.

### Editor to process

| Event | Meaning |
| --- | --- |
| `["share", id, label, text]` | Host only. Use increasing IDs starting at 1. Label is a display name. |
| `["lines", id, first, last, lines]` | Replace the previous half-open line interval with a string array. Increment the local generation even for an unchanged replacement. |
| `["applied", id, generation, ok]` | Reply once to each patch. Use the generation from that patch. |
| `["cursor", id, point, selection]` | Point is [row, byte column]. Selection is null or [start point, exclusive end point]. |
| `["away"]` | Hide presence while outside a shared buffer. |
| `["leave"]` | End the session. |

### Process to editor

| Event | Meaning |
| --- | --- |
| `["open", id, label, text]` | Create a guest buffer in memory. Treat the label as untrusted display data. |
| `["patch", id, generation, edits]` | Apply the ordered [start point, exclusive end point, replacement text] triples. |
| `["synced", id, generation]` | Peer acknowledged the local edits through this generation. This provides no disk persistence guarantee. |
| `["cursor", id, generation, point, selection]` | Render the peer's presence if the local generation still matches. |
| `["away"]` | Clear the peer cursor and selection. |
| `["left"]` or `["error", reason]` | Stop syncing and leave buffers available for recovery. |

All positions are zero-based UTF-8 byte boundaries. Join buffer lines with LF, omitting the editor's implicit final newline. The empty document has one empty line. Start a generation counter at zero for each document. Increment it once per local lines event. Never echo remote patches as local changes.

On receipt of a patch compare its generation with the current one. If different, send `applied` with false and leave the buffer alone. Rust recomputes the patch over any new local edits. Otherwise apply all triples in the supplied order, including an empty list, then send true. Neither action increments the counter. End the session on a partial application failure.

## Peer connection

The host generates a temporary self-signed ECDSA certificate and a separate 32-byte random guest credential. The invitation token is unpadded base64url of the SHA-256 digest of the certificate DER followed by the credential. The guest checks the exact certificate pin over TLS before sending any application data. The host checks the 32 raw credential bytes before accepting application messages. Both send a framed JSON hello with `version` equal to 1 and a display `name`.

Subsequent frames use a big-endian u32 byte length and UTF-8 JSON. The [wire schema](../src/protocol.rs) defines `open`, `edit`, `ack`, `cursor`, `away`, `ping` and `leave`. Each endpoint sends a heartbeat every 10 seconds. A read with no complete frame in 45 seconds ends the session. There is one ordered stream per direction.

## Concurrent editing

The engine uses two-party operational transformation. Each document tracks the common text, the editor's current text, and a queue of local operations the other person has yet to observe. Network offsets count UTF-8 bytes from the start of the document. Local line events are narrowed to a single replacement by trimming equal prefixes and suffixes on character boundaries.

A message's `seen` count acknowledges the sender's applied edits from the other side. Fold the acknowledged prefix into the common text. Transform an incoming edit against each remaining local operation, updating both sides of every pair. Simultaneous inserts at one boundary use host-first ordering. Overlapping deletions consume shared bytes once. A deletion spanning a concurrent insertion splits to preserve the inserted text. Patches run from higher offsets to lower ones.

Keep the result speculative until the editor confirms the patch. Pause incoming peer events meanwhile, continue accepting local events and retry stale proposals. After confirmation commit the rebased queue, advance the received counter, and acknowledge. Cursor positions go through the same pending operations. A disconnect discards this in-memory history.
