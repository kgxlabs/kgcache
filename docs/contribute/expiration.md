# Understand expiration storage

[Docs](../README.md) / [Contribute](README.md) / Expiration

The server uses `ConcurrentStorage` with **one shard per database**. Each shard
has a mutex, a value map, and a TTL index. The server sets the shard count in
`storage.init`. Changing it requires a rebuild. A backend keeps that count for
its lifetime. Direct callers of `ConcurrentStorage.init` can pass a different
count. Zero or a count too large for the shard allocation returns
`InvalidShardCount`. [Server storage](../../src/storage.zig)

## Store keys and deadlines

The shard's string hash map owns a copy of each key and value. Its array hash
map holds one absolute deadline per expiring key and borrows the stored key
bytes. Overwriting a value keeps the original key allocation. Deletion drops
the TTL record before freeing the key. A failed allocation during a put can
leave spare capacity. The previous value, deadline, and TTL membership stay
valid. [Shard storage](../../src/storage/shard_storage.zig)

A put with an explicit deadline replaces the old deadline. `KEEPTTL` keeps
it. An ordinary overwrite clears it. At the backend boundary, `clearExp` is
idempotent. `setExp(key, null)` returns the removed expiration or
`NoExpiration` for a persistent key. Setting or removing a deadline with
`setExp` on a missing key returns `KeyNotFound`. See the
[command behavior](../develop/strings.md).

## Choose the transaction scope

| Begin with | Operations and scope |
| --- | --- |
| `begin(key)` | Key operations on that exact key. Keep the caller's key bytes alive and unchanged until `end()`. |
| `beginShard(id)` or `beginShards(ids)` | Key operations, TTL counts, and samples within the selected shards. Use `shardIndex(key)` to find the shard. |
| `beginAll()` | All shards in one database. Required for `size` and snapshot iteration with `forEach`. |

The transaction owns its shard selection. For example, `{ 3, 1, 3 }` locks
shards 1 and 3 once each. The caller may reuse the ID slice after acquisition.
An empty request returns `EmptyShardSet`. An out-of-range ID returns
`InvalidShard`. Validation and any ID allocation finish before locking.

Acquire the full scope up front. The wrapper locks shards in ascending order.
For a snapshot across databases, pass the databases to `beginAllDatabases` in
ascending index order. Cancellation releases acquired locks in reverse order.
Using an ended transaction, a foreign owner, or a key outside the scope
returns `TransactionMismatch` before the notifier can prepare an AOF record.
Counts that exceed the interface's `u32` range return `Overflow`.
[Storage interface](../../src/storage/interface.zig)

Values returned by `get` and `put` borrow storage. Overwriting or deleting
the entry invalidates its old value. Expiration records borrow the key until
deletion. Copy any borrowed bytes needed after the transaction ends. Snapshot
visitors borrow their arguments for the call. Mutating storage during a visit
invalidates the iterator.

## Trace an expiration round

Cron visits shards in database order. One `active-expire-budget-ms` limit
covers the whole round, including empty shards. The cursor advances before
each visit. A round ends after one pass or when the budget expires. The next
round starts at the saved position. [Expiration worker](../../src/expiration.zig)

A sample draws one uniform rank among all TTL records in the transaction's
scope. Shards contribute ranks in proportion to their TTL counts. Every TTL
key has the same chance of selection, and repeated draws may return the same
key. Sampling returns `null` when the selected shards have no TTL records.
Both `sampleExpirableKey`
and a successful `tryExpireRandom` return an owned key copy. Free it with
the storage allocator. [Concurrent map](../../src/storage/concurrent_map.zig)

Cron samples one shard per transaction. If the sampled key is still live,
`tryExpireRandom` returns `null` and keeps the key.
When the expired percentage in a batch of `active-expire-batch-size` attempts
reaches `active-expire-threshold-percent`, cron tries another batch on that
shard. GET also removes an expired entry on read. DBSIZE can still count
expired entries awaiting cleanup. Snapshot iteration skips them.

With AOF enabled, the notifier holds the storage lock, takes the journal lock,
and prepares a DEL before removing an expired key. A preparation failure keeps
the key, deadline, and dirty count intact. After removal, the notifier advances
the dirty count, publishes the DEL, and flushes as required.
[Notifier storage](../../src/storage/notifier_storage.zig)

## List backend

`DefaultStorage` is the single-lock alternative. Each value stores an optional
`exp_index` into an array of TTL records. Removal moves the last TTL record
into the hole and updates that key's index. On a 64-bit target the optional
index takes 16 bytes per stored key, and each TTL array slot takes 24 bytes.
[DefaultStorage](../../src/storage/default_storage.zig)
