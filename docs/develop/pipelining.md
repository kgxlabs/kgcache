# Pipelines

[Docs](../README.md) / [Develop](README.md) / Pipelines

A pipeline sends several commands on one connection before waiting for each
reply. Use it when independent cache operations can share a network round trip.
kgcache processes complete commands in order and returns replies in that order.

## Go

With a connected client from the [Go guide](clients/go.md), queue commands on
`Pipeline`, then execute the batch:

```go
pipe := client.Pipeline()
pipe.Set(ctx, "pipeline:go", "hello", time.Minute)
getResult := pipe.Get(ctx, "pipeline:go")
_, execErr := pipe.Exec(ctx)
if execErr != nil {
    panic(execErr)
}
fmt.Println(getResult.Val())
```

The result is `hello`. `ctx`, `fmt`, and `time` come from the complete Go
example. Use `Pipeline`, since `TxPipeline` requires transactions.

## Node.js

With a connected client from the [Node.js guide](clients/node.md), use
`execAsPipeline()` to send a batch without MULTI/EXEC:

```js
const replies = await client.multi()
  .set('pipeline:node', 'hello')
  .get('pipeline:node')
  .del('pipeline:node')
  .execAsPipeline();
console.log(replies);
```

The result is `['OK', 'hello', 1]`. Calling `exec()` instead requires a Redis
transaction, which kgcache does not implement.

## When a reader falls behind

kgcache uses [I/O multiplexing](../contribute/architecture.md) to share each
worker thread across many connections. If a reply write would block, the
worker keeps that session's pending bytes and serves other ready sessions.
Commands still run in order within each connection.

Suppose `fruit` is the only key. Client A requests it several times, then
sends `DEL fruit` in the same pipeline. It pauses reading long enough for the
server's send buffer to fill. Client B shares the same worker and database.

```mermaid
sequenceDiagram
    participant A as Client A
    participant W as Worker
    participant B as Client B
    A->>W: GET fruit several times, then DEL fruit
    W-->>A: Start sending GET replies
    Note over W: A's socket would block. Save its write offset.
    B->>W: DBSIZE
    W-->>B: 1
    Note over A,W: A resumes reading. Its socket becomes writable.
    W-->>A: Finish sending the GET replies
    W->>W: Execute DEL fruit
    W-->>A: 1 key deleted
```

The worker can execute A's next command when the socket accepts the last
byte of the previous reply. A can still have unread bytes on its side. Other
clients can run commands between any two commands in A's pipeline.

## Ordering and errors

| What happens | What the client can rely on |
| --- | --- |
| The final request is split across reads | Complete commands before it run in order. The server waits for the missing bytes before it executes that request. |
| A command has the wrong number of arguments | That command gets an error reply. Later complete commands can still run on the connection. |
| A request has malformed RESP or exceeds the request limit | The server sends a protocol error if it can, then closes. Earlier mutations remain applied. |
| A reply cannot be buffered, or a socket write fails | The session closes. The current command may already have run. Later commands on that connection do not run. |

The 1 MiB request limit applies to each encoded command. The separate 1 MiB
reply limit applies to each encoded reply, including its RESP framing. A batch
can exceed 1 MiB in total. See the [protocol limits](../reference/protocol.md#request-limits).

Size batches by expected reply bytes as well as command count. A batch of
large GETs can delay a later small command on the same connection. After a
disconnect, use any replies the client received to decide what to retry.
For example, repeating `SET key value PX 5000` starts a new five-second
expiration if the first SET already succeeded.
