# Architecture and I/O multiplexing

[Docs](../README.md) / [Contribute](README.md) / Architecture

kgcache uses **I/O multiplexing**: each connection worker monitors many client
sockets through one OS event queue. The OS reports sockets that can make
progress. The worker then reads requests, runs commands, and writes replies.
Socket reads and writes are nonblocking.

The `threads` setting chooses how many connection workers the server starts
(four by default). Each worker has one thread, one poller, and one ready queue.
A session holds the state for one client connection. A connection stays on
the same worker until it closes. Workers share the Store.

## Worker layout

```mermaid
flowchart TD
    Clients["TCP clients"] --> Listener["Server listener and accept loop"]
    Listener --> Manager["ConnectionManager: reserve capacity and choose a worker"]
    Manager --> Admission1["Worker 1 admission queue"]
    Manager --> AdmissionN["Worker N admission queue"]
    subgraph W1["Worker 1: one thread, many sessions"]
        Admission1 --> Loop1["Event loop: poller, ready queue, session turns"]
        Loop1 <--> Sessions1["Client sessions and nonblocking sockets"]
    end
    subgraph WN["Worker N: one thread, many sessions"]
        AdmissionN --> LoopN["Event loop: poller, ready queue, session turns"]
        LoopN <--> SessionsN["Client sessions and nonblocking sockets"]
    end
    Loop1 --> Store["Shared Store"]
    LoopN --> Store
```

The diagram shows the client I/O path. Cron and persistence work have their
own lifecycles, described later in this guide and in
[persistence lifecycle](persistence.md).

An idle connection keeps its session and socket, but needs no dedicated
thread. When one client's socket cannot accept more reply bytes, its worker
can serve other ready sessions. This keeps socket waits from occupying a
worker thread for one client.

Command handlers run synchronously on the owning worker. Different workers
can execute commands concurrently against the shared Store, subject to its
transaction locking. A slow command, lock wait, or synchronous persistence
operation can still delay other sessions on that worker. The scheduling
budgets below limit work between operations; they cannot interrupt a running
command.

## Request and reply flow

Follow a `GET` for an existing key. Another client can replace the key as
soon as the read transaction ends. The first client still gets the value that
its command read.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Session on its worker
    participant D as Store
    C->>S: GET fruit
    S->>S: Decode the frame and dispatch GET
    S->>D: Read fruit in a transaction
    D-->>S: Return an owned copy and release the lock
    S->>S: Encode into the session reply buffer
    S->>S: Release the result, command and frame
    S-->>C: Write the buffered reply as the socket allows
```

The [request decoder](../../src/protocol/request_decoder.zig) accepts nonempty,
flat arrays of non-null bulk strings. It reports a consumed-byte count and a
[CommandFrame](../../src/protocol/command_frame.zig). The frame's name and
arguments borrow the input buffer. The caller owns the argument slice table.

Network input and AOF replay share this decoder. AOF writing uses a separate
[command encoder](../../src/protocol/resp_command_encoder.zig), independent
of reply mode.

The [command registry](../../src/commander.zig) owns typed names, arity, flags,
categories, and key metadata. Both dispatch and COMMAND introspection use it.
Handlers perform value-dependent validation and return semantic replies.
They do not write RESP bytes.

After execution, the connection reads the current protocol from
[ClientState](../../src/connection/client_state.zig). HELLO can change that
selection for its own reply and later commands. The encoders translate semantic
values into RESP2 or the supported RESP3 reply forms. Verbatim text becomes a
bulk string in RESP2 or a `txt:` verbatim value in RESP3; the RESP3 length counts
those four prefix bytes.

## Keep reply data alive

| Owner | When its data can be released |
| --- | --- |
| Decoded frame | The name and arguments borrow the session input buffer. After execution and encoding, the session frees the argument table and can reuse the consumed input. |
| Command result | The result owns any copied store value through encoding. The session measures the encoded length, reserves that many bytes, and encodes into its own buffer. |
| Session reply buffer | The session tracks how many bytes the socket accepted. A short write advances that offset. The buffer stays live until all bytes are sent or the session closes. |

A session stages one reply at a time. An encoded reply over 1 MiB, or a failed
reply-buffer reservation, closes that session before any bytes of the reply
reach the socket. A mutation may already have run. See the
[wire behavior](../reference/protocol.md#transport-behavior).

A conditional mutation returns `MutationResult(T)`. Its outcome is `applied`
or `not_applied`; its value can still contain requested data. SET uses that
value for GET semantics even when a condition rejects the write. DEL uses a
`void` value. Handlers convert the result to an owned semantic reply.

## Connection ownership

| Owner | Lifetime and responsibility |
| --- | --- |
| [Server](../../src/server.zig) | Listener, shared object graph, and shutdown sequence |
| [ConnectionManager](../../src/connection/manager.zig) | Owns the worker pool, shared connection and buffer budget, and live client registry |
| [ClientWorker](../../src/connection/worker.zig) | Owns its poller and ready queue. Sets up sessions and closes their streams. |
| [ClientSession](../../src/connection/session.zig) | Holds one connection's input buffer, pending reply, database selection, and protocol mode |

Before calling `accept()`, the listener asks the manager to reserve one client
slot. An accept error releases that slot. If the OS reports descriptor
exhaustion, only the accept task waits before retrying.

After a successful accept, the manager takes ownership of the stream and any
reserved slot. If the server was full before the call, the manager checks
again because a client may have disconnected. Once it has a slot, it reserves
the initial input buffer. It tries eligible workers in order of increasing
load, using worker busy time, ready-queue delay, and pending setup work.
When scores tie, the starting worker rotates. Each worker rechecks its capacity before taking
ownership. If none can take the socket, the manager releases the reservation.
On a capacity refusal it makes one attempt to send a RESP error, then closes
the socket.
See the [connection limits and refusal replies](../reference/configuration.md#network-and-databases).

### How a worker shares its thread

The worker registers the new socket with its poller and publishes the session
in the live client registry. The poller uses epoll on Linux or kqueue on macOS.
It reports readiness; the session performs the actual reads and writes.
Read readiness can mean data, EOF, or an error. It does not mean a complete
RESP command has arrived. Write readiness does not mean a whole reply will
fit. A nonblocking operation can still return `WouldBlock`.

The worker's ready queue holds sessions that can make progress now, including
sessions with work already buffered in memory. A **turn** is one call to
process a session from the head of that queue. Repeated readiness events for
an already queued session merge into its existing entry.

```mermaid
flowchart TD
    Poll["Poller reports socket readiness"] --> Queue["Queue the session or merge its ready events"]
    Queue --> Turn["Read, execute or write within one turn"]
    Turn -->|Budget used, work remains| Queue
    Turn -->|Read or write would block| Wait["Watch for that socket event"]
    Wait --> Poll
    Turn -->|EOF or terminal failure| Close["Unregister session, close socket, release reservations"]
```

Each pass limits both new session setups and ready turns. Each turn has
separate command, read-byte, and write-byte budgets. The worker checks time
between operations, so an expensive command can run past the turn's time
budget. For example, a 512 KiB reply takes several turns with the default
64 KiB write budget, even when the socket stays writable. See the
[scheduling defaults](../reference/configuration.md#network-and-databases).

When a turn uses its budget and still has work, the worker puts the session
at the tail of the ready queue. Buffered commands and unsent reply bytes can
therefore resume without a new socket event. When the queue or admission
queue has work, the next poll checks for events without waiting. Otherwise,
the poller can wait for socket activity, a worker notification, or a capacity
update deadline. New admissions and shutdown requests wake a waiting worker.

### Readiness and backpressure

The socket watches use level-triggered readiness. Linux does not set
`EPOLLET`; macOS read and write filters do not set `EV_CLEAR`. A watched
condition can be reported again while it still holds. The ready queue adds
bounded turns and local continuations on top of those OS notifications.

The worker enables write notifications only when a socket write returns
`WouldBlock`. Most connected sockets are often writable, so watching all of
them for writes would cause repeated wakeups with no pending work. While a
session waits to write, its read watch is disabled. It retains its pending
reply and write offset, then resumes when the socket becomes writable.

This applies **backpressure** to a slow reader. The session finishes sending
one reply before executing its next command. Other ready sessions can use
the worker in the meantime. See the
[slow-reader pipeline example](../develop/pipelining.md#when-a-reader-falls-behind).
The shared [client buffer budget](../reference/configuration.md#network-and-databases)
also limits how much buffer memory connections can reserve.

### Inspect live sessions

CLIENT INFO snapshots the caller's state. CLIENT LIST copies one row per live
session under the registry lock. Each row reflects its own capture time. The
command releases the locks before it sorts and formats the rows.

## Application startup and hooks

[main.zig](../../src/main.zig) creates the logger and calls
[application.run](../../src/application.zig) with empty options. The application
owns config loading, signal handling, supervision, and Server cleanup. It
reports source errors. The entry wrapper maps success to exit 0 and failure
to exit 1 without logging the error again.

The controlled test entry calls the same application function. Both entries
import the same application module and effective version input. See the
[process harness](../../tests/integration/harness/README.md) for test adapters.

In server mode, a bound port alone is too early to announce readiness.
Supervisors and process fixtures can use the readiness pipe to learn the
bound address after every configured worker is running.

```mermaid
flowchart TD
    Budget["Determine the effective client cap"] --> Create
    Create["Load data, then run optional configure_server"] --> Start["Bind listener, start cron, then start workers"]
    Start -->|All workers running| Ready["Call ready hook, then write ready pipe if configured"]
    Ready -->|Success| Accept["Start accepting connections"]
    Start -->|Startup error| Cleanup["Clean up before first accept"]
    Ready -->|Hook or pipe error| Cleanup
```

`Options.configure_server` can install caller-owned dependencies. If setup
fails, the application skips readiness, calls `destroy(.cleanup)` once, and
returns the setup error ahead of any cleanup error. A worker startup failure
rolls back the workers started in that attempt. Version and health modes
return before Server creation.

Each Server copies an optional [LifecycleHooks](../../src/lifecycle.zig) value
from its creation options. It borrows the context at a stable address. Keep
that context alive through `run` and `destroy`. The hooks are fixed optional
functions. Compose several actions inside a caller-owned adapter when needed.

| Callback | Phase and result |
| --- | --- |
| `on_ready` | Runs after the listener binds and cron and all workers have started. Receives the bound address, including an OS-selected port, before the first accept. Its source error fails `run`. |
| `on_persistence_draining` | Runs once when destroy reaches the persistence phase, after cron and the workers join. Returns void. See [shutdown order](persistence.md#shutdown-order). |

If the ready hook fails, the application skips the pipe write. A hook or
pipe-write failure stops cron, closes the listener, and triggers cleanup.
`ReadyPipe` owns the adopted ready descriptor. It closes it after a write
attempt, including failure. Application cleanup closes it if notification was
skipped.

Callbacks run synchronously in the parent process. Ready and drain callbacks
can run on different OS threads. Callers serialize `run` and `destroy` and keep
callbacks short. A callback must not re-enter those methods, free Server, or
change its hooks. The application joins supervised tasks before destroy starts.

Resolved cleanup consumes Server even if it returns an earlier error. An error
alone does not make the pointer valid for another destroy call. Unresolved
children or AOF state retain resources. A caller retaining that Server must
also retain its hook context, logger, allocator, and adapter dependencies.

## Startup configuration

CLI and file settings share the startup arena supplied by Zig. The arena owns
file bytes, decoded strings, copied CLI values, and collected save rules.
Every supplied occurrence is validated, even when another occurrence replaces
it. CLI values are prepared before reading the file, then applied after it.

The final order is defaults, file, and CLI. All settings users finish before
Zig releases the arena. A caller that supplies its own arena must enforce the
same lifetime. This arena controls ownership; it does not impose a memory limit.
See [configuration](../reference/configuration.md) for the public input rules.

## Stop the server

The application supervises `Server.run` and a signal waiter with `std.Io.Select`.
The signal handler records SIGINT or SIGTERM and wakes the waiter. Normal
application code cancels and waits for the server.

A fatal worker error also wakes server supervision and cancels the accept loop.
In both cases, the manager closes worker admission and wakes the pollers.
Workers close queued and active connections and return their reservations.
The server joins the workers before it drains persistence children. A command
already in progress could have started one of those children.

A clean signal stop can trigger a final snapshot. A runtime failure or a
cleanup error produces a nonzero exit. Follow the
[shutdown diagram](persistence.md#shutdown-order) for the persistence decisions.

## Find the relevant source

| Area | Entry point |
| --- | --- |
| Process and server lifecycle | [main.zig](../../src/main.zig), [application.zig](../../src/application.zig), [server.zig](../../src/server.zig), [lifecycle.zig](../../src/lifecycle.zig) |
| Connections and reports | [connection/](../../src/connection) |
| Requests and wire replies | [protocol/](../../src/protocol) |
| Commands and schemas | [commander/](../../src/commander) |
| Store and storage backends | [store/](../../src/store), [storage/](../../src/storage) |
| Config loading and validation | [config/](../../src/config), [cli.zig](../../src/cli.zig) |
| Housekeeping and expiration | [cron.zig](../../src/cron.zig), [expiration.zig](../../src/expiration.zig) |
| Snapshots and journal | [persistence/](../../src/persistence), [persistence_state.zig](../../src/persistence_state.zig) |
| Snapshot codecs | [codec/](../../src/codec) |
| Unit discovery | [tests.zig](../../src/tests.zig) |

## Further reading

- [Linux epoll overview](https://man7.org/linux/man-pages/man7/epoll.7.html):
  interest lists, readiness events, level-triggered behavior, and ready-queue
  scheduling considerations.
- [Apple kqueue and kevent manual](https://developer.apple.com/library/archive/documentation/System/Conceptual/ManPages_iPhoneOS/man2/kqueue.2.html):
  event filters, read and write readiness, and notification flags.

These references explain the OS mechanisms. kgcache's worker ownership,
admission policy, and turn budgets are defined by the implementation linked
above.

The server owns cache behavior and persistence. Integration with the kgx
platform is separate work.
