# synod

> The council where nodes reach consensus — Raft, membership, and failure detection for Zig

synod는 I/O를 전혀 하지 않는 순수 상태기계 Raft 코어(선출, 로그 복제, 스냅샷, 조인트 합의 멤버십,
ReadIndex/리스 읽기)와 SWIM 가십 멤버십, φ-accrual 장애 감지기, 하이브리드 논리 시계를 **목표로**
설계된 프로젝트다 (`docs/PRD.md` 참고). 네트워크·디스크·시계는 vtable로 주입될 예정이며, 같은
코어를 결정론적 시뮬레이터로 검증하는 것이 최종 목표다. silica의 복제/failover와 zoltraak의
cluster/sentinel이 이 위로 이식될 예정이지만, 아래 "Status"에 나오듯 현재는 전부 스캐폴드 단계다.

[![CI](https://github.com/yusa-imit/synod/workflows/CI/badge.svg)](https://github.com/yusa-imit/synod/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.17.1-orange.svg)](https://ziglang.org)

---

## Status

**Phase 3 implemented** — `types`, `interfaces`, `log`, `store`, the Raft node (`raft`: PreVote
election, log replication, commit and apply), `driver` and the deterministic simulator `sim`
(virtual clock and network, crash and restart, five safety invariants, a linearizability
checker, `zig build sim -Dseeds=N`) are real, tested code. Snapshots, joint-consensus
membership, ReadIndex and lease reads (Phase 4), SWIM `membership`, `detector`, `clock`, and
`adapters` are still stubs (`error.NotImplemented`). The design in this README and in
`docs/PRD.md` is the target shape; treat synod as a pre-release consensus core until the
v0.5.0 tag. `docs/plans/004-*.md` tracks the Phase 3 milestone.

## Modules

| Module | Purpose | Status |
|---|---|---|
| `synod.types` | NodeId, Term, Index, Entry, HardState, Snapshot, Message union, ConfChange. | implemented |
| `synod.interfaces` | Transport, LogStore, StateMachine, Clock, Rng vtables. | implemented |
| `synod.log` | In-memory Raft log with append/truncate/term lookup and invariant validation. | implemented |
| `synod.raft` | Pure state machine: election (PreVote), replication, commit and apply, snapshots, joint-consensus membership, ReadIndex. | implemented |
| `synod.driver` | Executes Effects against Transport / LogStore / StateMachine. | implemented |
| `synod.membership` | SWIM gossip protocol: ping, ping-req, suspicion, incarnation numbers. | planned |
| `synod.detector` | φ-accrual failure detector. | planned |
| `synod.clock` | Hybrid logical clock, Lamport clock, monotonic Clock interface. | planned |
| `synod.store` | In-memory LogStore for tests and simulation. | implemented |
| `synod.sim` | Deterministic simulation: virtual clock, virtual network (delay, loss, partition, reorder), scenarios, Raft safety invariants, linearizability checker. | implemented |
| `synod_strata` | `DiskLog`, the LogStore on a disk, in the write-ahead log of strata. A module of its own. | implemented |
| `synod.adapters` | Opt-in adapters: a Transport. | planned |

## Install

`v0.2.0` contains only the scaffold; `v0.3.0` is the first release with Phase 1 code
(types, interfaces, log, in-memory store); `v0.4.0` adds the Phase 2 Raft core and driver;
`v0.5.0` adds the Phase 3 deterministic simulator. To fetch a tag:

```bash
zig fetch --save https://github.com/yusa-imit/synod/archive/refs/tags/v0.5.0.tar.gz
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
zig build            # library + CLI
zig build test       # unit tests
zig build bench      # benchmarks
zig build docs       # API docs → zig-out/docs
```

## Part of the Zig Kingdom

synod is a foundation component consumed by: silica, zoltraak.
See [citadel](https://github.com/yusa-imit/citadel) for the full map.

## License

MIT — see [LICENSE](LICENSE).
