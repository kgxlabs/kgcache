# Understand persistence lifecycle

[Docs](../README.md) / [Contribute](README.md) / Persistence lifecycle

Persistence connects storage locks, journal records, background children, and
server teardown. Read this before changing their order. Operators should use
[persistence](../operate/persistence.md) and [shutdown](../operate/shutdown.md)
for settings and data-loss limits.

## Know the owners

| Component | Owns or coordinates |
| --- | --- |
| Server | Snapshot backend, optional journal, Store, storage instances, shared persistence state |
| Store | Transactions that protect reads, mutations, and snapshot capture |
| NotifierStorage | Journal preparation/publication and change counting around applied mutations |
| PersistenceState | Save/rewrite claims, child PIDs, pending work, retries, and dirty counts |
| Cron | Normal-runtime child reaping, result handling, scheduled work, and automatic attempts |
| Drain context | One shutdown deadline, result accounting, and first-error retention |

Sources: [server.zig](../../src/server.zig),
[notifier_storage.zig](../../src/storage/notifier_storage.zig),
[persistence_state.zig](../../src/persistence_state.zig), and
[drain.zig](../../src/persistence/drain.zig).

## Preserve mutation order

A journal-backed mutation prepares its record before touching storage. If
preparation fails, the mutation never runs. If storage fails, the prepared
record is aborted. After an applied mutation, publication adds the prepared
bytes without an allocation or disk operation and cannot fail.

Flush and sync happen separately. They can fail after memory and the journal
buffer have changed. Preserve that distinction in errors and retries. A
conditional write that does not apply must not publish a mutation record.
See [AOF transaction flow](aof.md#write-path).

## Capture a snapshot consistently

The Store takes all storage locks before accessing the full dataset. A
background save forks while those locks prevent writes. The parent captures
the dirty-change count before releasing capture locks and registering the
completed start. That count describes the child's frozen view.

A successful publication subtracts only the captured count. Later changes
stay dirty. A failed save preserves dirty state. See
[snapshot completion](snapshots.md#completion-and-publication).

## Coordinate background work

SAVE and BGSAVE share a save claim. Only one AOF rewrite can run at once.
With the default exclusivity policy, a save and rewrite cannot overlap.
A manual request blocked by the other kind records one pending request.
Repeated requests coalesce. A failed start keeps the request pending for retry.

Automatic work attempts immediately and does not join the manual queue.
Starting work is not successful completion. Result handling must run before
releasing a claim that guards publication or accounting.

## Shutdown order

The last command on a worker can start a persistence child. Stop accepting,
stop cron, then wake and join the workers before inspecting child state. If
the manager still owns worker resources after a cleanup error, destroy returns
at that point. An error reported after the manager has closed is saved while
persistence cleanup continues.

```mermaid
flowchart TD
    Hook["After worker cleanup, start grace clock and call optional hook"] --> Drain["Drain tracked children and settle their results"]
    Drain -->|Unresolved| Retain["Keep needed resources and return an error"]
    Drain -->|Settled, final save due| Save["Try final snapshot and drain it on the same deadline"]
    Drain -->|Settled, no final save| Close["Finish journal if enabled and release storage"]
    Save -->|Unresolved| Retain
    Save -->|Settled or start failed| Close
```

**A final snapshot is due** on a clean signal stop with AOF off,
`shutdown-save yes`, and dirty data still present after the first drain.
The save must start within the remaining budget. Shutdown makes one attempt.
A failed start or save makes shutdown fail. With AOF enabled, teardown
settles the rewrite before the final journal flush and any required sync.
Cleanup returns the first error after releasing the resources it can safely free.

**The grace clock starts after worker shutdown.** The drain hook runs once
even if there are no children. Its time counts against the same monotonic
deadline as both drains. The server keeps the backends, storage, and logger
alive and holds no persistence lock during the callback. To confirm that a
child published a file, inspect its result or the file itself.

`persistence-shutdown-grace-ms` defaults to 10000 ms. At zero, the server
still collects completed children. When grace expires, it sends SIGKILL to
remaining children and allows another 1000 ms to reap them. The deadline
bounds child polling. Worker shutdown and filesystem calls can take longer.
Allow for both when setting a supervisor's stop timeout. See
[operator shutdown settings](../operate/shutdown.md#set-the-child-wait-budget).

## Report child results

Children exit with 0 or 1 and avoid the copied logger. The parent reports a
failed snapshot or rewrite as a generic operation failure. Child source errors
and traces remain unavailable under the current contract.

An AOF failure cached by cron is not logged again during shutdown. It can still
make shutdown fail when shutdown handles that completion. Completion failures
and cleanup failures are separate errors. See [error reporting](errors.md).

## Keep the limits visible

Temporary data files are synced before rename, but their parent directory is
not fsynced. [#64](https://github.com/kgxlabs/kgcache/issues/64) tracks this gap.
Forked encoding, allocation, and I/O still need a full safety review under
[#118](https://github.com/kgxlabs/kgcache/issues/118). Stream collection remains
[#227](https://github.com/kgxlabs/kgcache/issues/227).

These are limits of current behavior. Passing clean-restart or child-timeout
tests does not remove them. Preserve the public limits when changing these
internals, and update the relevant [automated tests](testing.md).
