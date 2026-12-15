# Test a change

[Docs](../README.md) / [Contribute](README.md) / Testing

Choose the smallest test layer that exercises the behavior, then run the checks
required for the changed area. Run commands from the repository root with
Zig 0.16.0.

## Run the core checks

```sh
zig fmt --check build.zig build.zig.zon src tests
zig build
zig build test
zig build test-integration
```

Unit tests cover in-process behavior. Process tests start an executable and
check real TCP replies, files, exits, and restarts. Run on the affected OS
when changing a poller. A native macOS run exercises kqueue, and a native
Linux run exercises epoll.

```mermaid
flowchart TD
    Linux["Linux: Zig unit and process tests"] --> Gate{"Both passed?"}
    Mac["macOS: Zig unit and process tests"] --> Gate
    Gate -->|Yes| GoNode["Run every pinned Go and Node profile on both platforms"]
    Gate -->|No| Fail["Skip clients and fail the required check"]
    GoNode --> Result["Require all profiles to pass on both platforms"]
```

The final check is named **Unit and process integration tests**. If it fails,
open the failing OS or client-profile job. Process failure artifacts include
the OS in the name. Client failure artifacts include both the profile and OS.
To reproduce a single profile on that OS, use a command such as
`make test-go CLIENT_PROFILE=go-redis-v9.22.0` from the repository root.
The [weekly run](../../.github/workflows/weekly-client-compatibility.yml)
uses the same workflow.

| Layer | Command or guide | Main purpose |
| --- | --- | --- |
| Unit | `zig build test` | Decoding, exact reply bytes, commands, storage, ownership, and persistence failures |
| Process | `zig build test-integration` | Framing, config, protocol negotiation, restart, health, and shutdown |
| Real clients | [Client runner](../../tests/integration/clients/README.md) | Registered Go and Node API suites with exact dependencies |
| Build | [Build checks](../../tests/build/README.md) | Native defaults, version inputs, and foreign execution guards |
| Containers | [Container runner](../../tests/container/README.md) | Image identity, health, volumes, PID 1, and client endpoints |
| Releases | [Release checks](../../tests/release/README.md) | Exact artifacts, qualification, transfer, and publication logic |
| Shell | `make check-shell` | ShellCheck and shfmt through pinned tool images |

`make test` attempts the Zig, Go, and Node groups and reports any failed group.
It does not run every row above. Use the [compatibility reference](../reference/compatibility.md)
for the link between public claims and automated coverage.

## Add a Zig test

The unit root is [src/tests.zig](../../src/tests.zig). It imports the source and
test modules whose tests run under `zig build test`. Add a new test module there
once. Keep a direct source import when that source still has inline tests.

Shared application tests stay in [application.zig](../../src/application.zig).
Controller tests reuse the unit root's application types and shared protocol
module. Keep each source file under one module owner so tests remain discovered
once.

Use inline tests for a small local behavior or a private declaration. Put a
larger group in a nearby `*_tests.zig` file when that keeps the implementation
readable. One module can use both forms. There is no required size threshold.

For example, [mem_store_tests.zig](../../src/store/mem_store_tests.zig) imports
the memory store it tests. AOF has private inline tests and public journal tests
in [aof_tests.zig](../../src/persistence/aof_tests.zig). Both modules remain in
the unit root. Private cron tests stay in [cron.zig](../../src/cron.zig).

`zig test src/example.zig` follows only that file's imports. It does not replace
the project test root when related tests live elsewhere.

## Keep fixtures close to their owner

Test through replies, state changes, interfaces, and errors where practical.
Do not make a production declaration public only to move a test.

Keep helpers used by one test file private to that file. Put shared fixtures
with the subsystem they model, even when tests in other subsystems use them.
For example, [connection/testing.zig](../../src/connection/testing.zig) provides
shared client setup and connection settings. Larger test doubles can stay in
separate files, such as [test_network.zig](../../src/connection/test_network.zig).

Use [src/tests/helpers.zig](../../src/tests/helpers.zig) for support that combines
several subsystems. Extract helpers when callers need to share them, rather than
creating one helper file per production file. Shared support must not import
test suites. Keep test-only imports with their callers.

Split production code around a responsibility and a useful interface. A large
number of tests alone is not a reason to split it.

## Control persistence in process tests

The [controlled entry](../../src/tests/controlled_server.zig) calls the same
application lifecycle as the normal executable. Its
[controller](../../src/tests/persistence_controller.zig) installs lifecycle
hooks and process/I/O adapters after Server creation and before startup.
Keep child selection, gates, injected failures, and raw status reporting in
these test sources. The [harness guide](../../tests/integration/harness/README.md#controlled-persistence-tests)
defines the controls, stages, and descriptor owners.

Use `on_persistence_draining` to observe the initial shutdown boundary. Use
child gates, delegated process waits, or file observations for later progress.
The drain callback does not prove child completion. Keep the real reap,
publication, restart, deadline, and source-error assertions. Log counts are
not a substitute for those events.

## Add a process or client case

Use the existing [process fixture](../../tests/integration/harness/README.md)
or the language's shared client fixture. Each test owns its child, temporary
data, and port. Keep network operations and cleanup bounded. Reap the child on
success, failure, and cancellation.

Set `KGCACHE_TEST_ARTIFACT_DIR` to retain failed configs, logs, exits, and useful
persistence evidence. A test that needs a live endpoint must use the reported
READY address instead of guessing a port.

The client registry is [matrix.json](../../tests/integration/clients/matrix.json).
Add an exact profile and locks through review. Compatible client versions can
share an API suite. A new suite must preserve older required profiles unless
an explicit support decision retires them.

## Move tests without losing coverage

Record the passing result and tests being moved first. Preserve test names,
assertions, setup, and cleanup through each extraction. After a small move,
run formatting, `zig build test`, `zig build`, and `git diff --check`.

Confirm that the unit root still reaches every moved test and every remaining
inline test. Explain an intentional coverage change separately from a file move.
