# synod

> The council where nodes reach consensus — Raft, membership, and failure detection for Zig

synod의 중심은 I/O를 전혀 하지 않는 순수 상태기계 Raft 코어다(선출, 로그 복제, 스냅샷, 조인트 합의
멤버십, ReadIndex 읽기). 네트워크·디스크·시계는 vtable로 주입하고, 같은 코어를 결정론적 시뮬레이터가
메시지 유실, 분할, 크래시, 멤버십 변경 속에서 돌려 안전성과 선형화 가능성을 확인한다. silica와
zoltraak이 이것으로 서버 세 대를 한 묶음으로 돌린다. SWIM 멤버십, φ-accrual 장애
감지기, 하이브리드 논리 시계는 계획뿐이다(`docs/PRD.md`).

[![CI](https://github.com/yusa-imit/synod/workflows/CI/badge.svg)](https://github.com/yusa-imit/synod/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.17.1-orange.svg)](https://ziglang.org)

---

## Status

**Phase 4 implemented.** `types`, `interfaces`, `log`, `store`, the Raft node (`raft`), `driver`
and the deterministic simulator `sim` are real, tested code: PreVote election, replication, commit
and apply, snapshots, joint-consensus membership and ReadIndex. CI runs 1000 seeds of the simulator
for every change (`zig build sim -Dseeds=N`) and checks that it catches faults that are planted.
`synod_strata.DiskLog` keeps a node's votes, log and snapshot on a disk, and `tcp.Transport` carries
messages between machines. `host.Host` runs a node with all of these for a program: see
`examples/journal.zig`, a journal on three machines. `zig build test-failures` kills or freezes its
leader, or cuts its network or its power, again and again while clients write, and no line that was
said to be safe may be gone. An application may do
what a command says first and put what it has changed into the log, as a database has to, and
snapshots are files that are written and sent while the node goes on (`docs/adr/0013-ahead-and-files.md`).
One that has its data on a disk itself starts again from there, and is copied only for a node that
has fallen behind (`docs/adr/0014-application-with-a-disk.md`).

Not there yet: lease reads, SWIM `membership`, `detector` and `clock`, which are stubs
(`error.NotImplemented`). [zoltraak](https://github.com/yusa-imit/zoltraak) and
[silica](https://github.com/yusa-imit/silica) run on it, and both are experimental. So is synod: no
program runs it in production.

## Modules

| Module | Purpose | Status |
|---|---|---|
| `synod.types` | NodeId, Term, Index, Entry, HardState, Snapshot, Message union, ConfChange. | implemented |
| `synod.interfaces` | Transport, LogStore, StateMachine, Clock, Rng vtables. | implemented |
| `synod.log` | In-memory Raft log with append/truncate/term lookup and invariant validation. | implemented |
| `synod.raft` | Pure state machine: election (PreVote), replication, commit and apply, snapshots, joint-consensus membership, ReadIndex. | implemented |
| `synod.wire` | The bytes of a message between two nodes: a frame with a version and a checksum. | implemented |
| `synod.tcp` | A Transport over TCP. For a network that only the nodes are in: nothing is encrypted or authenticated. | implemented |
| `synod.driver` | Executes Effects against Transport / LogStore / StateMachine. | implemented |
| `synod.host` | Runs a driver for a whole program: append records, wait for a majority, read. | implemented |
| `synod.group` | The servers of a group as a part of a program's data: where they are, and how one comes or goes. | implemented |
| `synod.membership` | SWIM gossip protocol: ping, ping-req, suspicion, incarnation numbers. | planned |
| `synod.detector` | φ-accrual failure detector. | planned |
| `synod.clock` | Hybrid logical clock, Lamport clock, monotonic Clock interface. | planned |
| `synod.store` | In-memory LogStore for tests and simulation. | implemented |
| `synod.sim` | Deterministic simulation: virtual clock, virtual network (delay, loss, partition, reorder), scenarios, Raft safety invariants, linearizability checker. | implemented |
| `synod_strata` | `DiskLog`, the LogStore on a disk, in the write-ahead log of strata. A module of its own. | implemented |
| `synod_failures` | For the tests of programs that use synod: three servers as processes, of which the one that leads is killed, frozen, cut off or without power again and again. A module of its own. | implemented |
| `synod.adapters` | Opt-in adapters: a Transport on sirocco. | planned |

## Install

`v0.6.0` needs Zig 0.17.1, and `v0.5.0` is the last one for Zig 0.16. The [changelog](CHANGELOG.md) says
what each one has.

```bash
zig fetch --save https://github.com/yusa-imit/synod/archive/refs/tags/v0.6.0.tar.gz
```

```zig
// build.zig
const synod = b.dependency("synod", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("synod", synod.module("synod"));

// Only for a log on a disk: `@import("synod_strata").DiskLog`. strata is yours to add.
const disk = synod.module("synod_strata");
disk.addImport("strata", strata.module("strata"));
exe.root_module.addImport("synod_strata", disk);
```

## Build

```bash
zig build            # compile the library and its tests, also with -Dtarget=...
zig build test       # unit tests
zig build test-failures  # stop the leader of three processes 100 times in each way
zig build examples   # examples/journal.zig → zig-out/bin/journal
zig build bench      # benchmarks
zig build docs       # API docs → zig-out/docs
```

## Part of the Zig Kingdom

synod is a foundation component consumed by: silica, zoltraak.
See [citadel](https://github.com/yusa-imit/citadel) for the full map.

## License

MIT — see [LICENSE](LICENSE).
