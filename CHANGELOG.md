# Changelog

All notable changes to this project are documented in this file. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Fixed

- An application that keeps its data itself (`Application.keep`) got all of a snapshot whose file the disk
  had damaged since it was written, and had committed it by the time the host noticed. The host reads
  the file once before it hands it over.
- A cluster could be left without a leader for good after a membership change, though every node
  was up. A node ignored whoever was not in its own configuration, so one that had been away
  during a change never followed the leader that the change had brought, and a new member did not
  vote before it had the entry that added it. A node that an uncommitted change drops never asked
  for votes, though nobody else could win if only it held that entry. Messages now count whatever
  the receiver's configuration says of the sender (thesis §4.1), and such a node campaigns until
  the change is committed.
- A cluster whose log had run full stopped for good: a new leader found no slot for the first
  entry of its term, without which it commits nothing, and a snapshot was due only after
  `snapshot_entries_min` entries, however few of them the bytes allowed. Proposals now leave an
  eighth of the slots free (`ProposeLogFull` comes that much earlier), the first entry is tried
  again on every tick, a log that runs out of slots or bytes makes a snapshot due at once, and a
  follower that has no room for a batch still takes its commit index.
- A follower with room for some of a batch, but not for all of it, took nothing, and as its log was
  not full it did nothing to make room either: it stayed behind for as long as the leader had
  that much to send. It takes and acknowledges what fits.
- A leader that was cut off from the others went on leading, and took proposals that it could never
  commit, until it heard from them again. It steps down when no quorum has answered it for an
  election timeout (thesis §6.2).
- A peer whose window was full, or that was being sent a snapshot, heard nothing from its leader
  meanwhile and could call an election. It gets heartbeats now.
- A leader whose messages took longer than a heartbeat to come back never got further than its
  election: it asked a peer where to go on, asked again on the next heartbeat, and threw away the
  answer to the first question. No entry of its term was committed. The answer to any of these
  counts now, and only the first one carries entries.
- A leader took one round trip for every entry that a follower's log was shorter than its own, only
  to find out where to go on: seconds or minutes for one that had been away. A follower says now
  where its log ends (`Conflict`), and the leader goes there at once.
- A ReadIndex read waited for the next heartbeat. It asks the quorum at once and takes one round
  trip, two at most when many come together.

### Changed

- A commit costs no `sync` of its own. The driver used to sync the store whenever the commit index
  moved, so every write waited for the disk twice on each node. The index is durable with the
  next sync now; a node that loses it in a crash learns it again.
- `Driver.propose` returns where the proposal stands in the log (`Driver.Proposed`: index and term)
  instead of nothing, so that a caller can tell later whether it was committed or lost.
- Migrated to Zig 0.17.1: `minimum_zig_version` is now `0.17.1`, so 0.16 toolchains no longer
  build synod. No declaration, wire or on-disk format changed, and seeded simulator runs replay
  exactly as on 0.16.0.
- The seed sweep (`zig build sim`, in CI and every night) takes and installs snapshots, in nine
  ways, for seven of eight seeds. It ran with compaction off, so a node that did not restore its
  snapshot passed. It uses all CPUs (`-Djobs=N`), reports the lowest failing seed whatever their
  number, and fails if no seed has reached one of the paths it counts.

### Added

- `synod.group` is what a replicated server does about the servers of its group: their list as a part
  of the data, with their addresses, and how one comes or goes
  (`docs/adr/0015-servers-of-a-group.md`).
- `host.Application.Keep` is for an application that keeps its data on a disk itself, as silica does.
  A snapshot of it is a few bytes, a node starts again from what the application has, and all of the
  data is only written for a node that has fallen behind the log
  (`docs/adr/0014-application-with-a-disk.md`). `apply` and `restore` of every application get the
  position of the last record as one more argument.
- `Host.append_in` takes a record only if this node has led since a given term.
- `Host.begin` begins the log of a new cluster with the data that its first member has already.
- `zig build sim -Dlike=zoltraak` sweeps with the settings with which zoltraak runs synod: its
  timeouts, windows and parts of the log, long entries and short ones. CI and the nightly run do.
- `Options.ahead` of the host is for an application that does something first and appends what it has
  changed then, as a database has to: `admission`, `append_now`, `position_now`. If a later leader
  does not have it, the host starts the application again from the last snapshot and the log
  (`docs/adr/0013-ahead-and-files.md`). A leader whose application did something and could not
  append it resigns (`Driver.resign`, `Host.append_failed`).
- `Host.members_want` says of which nodes the cluster should consist, and whoever leads sees to it: a
  new node becomes a voter when it has caught up, one that is not wanted goes, and no step is made
  that a majority could not commit. `Host.members_now` says how far that is
  (`docs/adr/0013-ahead-and-files.md`).
- `Host.leadership` says who leads, `leadership_wait` waits until that changes, and `peers_progress`
  says how far the other nodes are.
- Snapshots of an application are files, as long as they need to be. One is written while the node
  goes on, and sent to a node that is behind over a connection of its own
  (`interfaces.FileTransport`, `tcp.Transport.file_send`). If the application says
  `error.Abandoned` while it writes one, the node goes on and asks for another.
- A state machine may take its time with a snapshot: it answers `SnapshotLater`, writes the state
  while the node goes on, and hands it over with `Driver.snapshot_finish`, or says with
  `snapshot_abandon` that nothing came of it. The simulator does so for three of seven seeds.
- `synod.host.Host` runs a node in a task of its own for all tasks of a program: `append` a record,
  `wait` until a majority has it, `read_barrier` before a read. What is appended while the disk is
  busy goes down together (`docs/adr/0012-host.md`).
- `examples/journal.zig`, a journal on three machines, and `zig build test-kill`, which kills the
  leader of three processes 100 times while clients write. CI runs it for every change.
- `synod.tcp.Transport` sends messages to other machines over TCP. `send` never waits, a connection
  that has ended or fallen silent is made again, and bytes that are no messages end their connection
  and nothing else (`docs/adr/0011-messages-on-a-wire.md`).
- `synod.wire` turns a message into bytes and back, with a version and a checksum
  (`docs/adr/0011-messages-on-a-wire.md`). Whatever the bytes are, `decode` returns a message or an
  error and reads nothing outside them.
- `synod_strata.DiskLog` keeps votes, log and snapshot on a disk, in the write-ahead log of
  strata. It is a module of its own: a program that uses it adds the import of strata
  (`docs/adr/0010-strata-disk-log.md`), and `synod` still depends on nothing.
- `Driver.conf_change` changes the voters and learners of the cluster (leader only).
- The simulator changes the members of the cluster (`sim.Options.reconfigure`), reads by ReadIndex
  (`Workload.Reads.index`, `Plant.stale_read`), and can end a run by mending everything and asking
  for a leader and for members that hold its whole log (`Simulation.settle`; `NoLeader`,
  `MemberBehind`). A leader that stays in office alone is `LeaderWithoutQuorum`. The seed sweep does
  all three, and `Stats` gains `changes`.
- `sim.Options.compact` turns snapshots on in a simulation.
- Joint consensus in the node (plan 005 item 8): `Input.conf_change` makes a leader append
  `enter_joint(current, target)`; a configuration takes effect when its entry is appended and
  is rolled back on truncation; once `enter_joint` commits the leader appends `leave_joint`
  (deferred to the next commit move or tick when the log is full); a leader that is not a
  voter of the settled configuration steps down. Elections, pre-votes and the commit rule use
  both voter sets; learners replicate but never vote; a node that is not a voter never grants
  a vote. Leader progress follows the configuration (survivors keep theirs, removed peers
  lose their slots). Breaking: `Node.InitError` and `ReceiveError` gain
  `membership.ConfDecodeError` members (an exhaustive `switch` must handle them) and
  `Status` gains `configuration_index`. `docs/adr/0009-phase4-node-contract.md` has the
  contract.
- `raft/membership.zig` (plan 005 item 7): the `ConfChange` entry codec (`SYCC` magic, version,
  crc32; `encode`, `decode`, typed `ConfDecodeError`), `enter_joint`/`leave_joint` builders and
  the joint-aware `quorum_reached`/`quorum_index`. The election and commit paths now share its
  `majority`/`quorum_reached`; `election.majority` and `election.quorum_reached` are removed.
- `log.Log` base index (plan 005 item 2): `Base`, `reset`, `compact`, `last_term`, `entry_at`,
  `range`; `term_at` returns `error.LogCompacted` below the base; `validate` checks the first
  entry sits at `base + 1` (new `InvariantBaseMalformed`). The node still runs with a zero base.
- Node compaction policy (plan 005 item 3): `Config.snapshot_entries_min`/`snapshot_trailing`,
  `Effect.snapshot_due` (snapshot phase 5, always last), `Input.snapshot_saved`,
  `Status.snapshot_index`, `StepError.SnapshotUnexpected`,
  `InvariantError.InvariantBaseBeyondApplied`; the node emits a due and compacts the log and
  entry-byte arena on confirmation. The declarations moved to `raft/contract.zig` (re-exported
  unchanged); commit, follower and leader paths use the log base. A save step now emits
  nothing (ADR-009); a due owed then is emitted by the next step. A follower request
  ending at a compacted base is checked against the base term.
- Driver snapshot path (plan 005 item 4): on `snapshot_due` the driver snapshots the state
  machine into a buffer sized at `init` (`snapshot_bytes_max`), saves, syncs and confirms;
  one over the buffer is `Fault.SnapshotTooLarge` (fail-stop). `Driver.init` restores the state
  machine from the store's snapshot and replays only the tail above it; `Restore.snapshot`
  carries the base (breaking: add `.snapshot = .zero` to existing `Restore` literals),
  `Driver.InitError` gains the restore and `load_snapshot` errors, `init_bytes_max` grows by
  `snapshot_bytes_max`. `snapshot_entries_min == 0` turns compaction off for harnesses whose
  state machine cannot snapshot yet (the simulator, until item 6).
- InstallSnapshot (plan 005 item 5): a peer whose `next <= base` enters progress `snapshot` and
  gets one `Effect.send_snapshot` per round timeout, then probes from `match + 1`; a follower
  acks a snapshot at or below `commit` without installing, else emits `save_snapshot`,
  `restore` (apply phase, before any `apply`) and the reply. `Effect` gains `save_snapshot`,
  `send_snapshot` (the driver reads the stored record) and `restore`; `Driver.Fault` gains the
  `LogStore.ReadError` and `StateMachine.RestoreError` sets. On a term bump the follower saves
  term, vote and the old commit before `save_snapshot`, so a crash between them restarts.
- Simulator snapshots (plan 005 item 6): the KV `"SKV1"` snapshot/restore replaces the
  `StateMachineFailed` stubs; `CrashStore` journals `save_snapshot` (unsynced lost, torn caught
  by crc32); `Network` slots carry snapshot bytes; the checker compares state digests at equal
  applied indexes, accepts `installed(node, index)` jumps and windowed (compacted) logs
  (`Checker.Options.chosen_entries_max`); `Plant.restore_drops_key`; `Stats.snapshots` and
  `Stats.installs`. The simulator now runs with compaction on, and the workload test is back to
  `log_entries_max = 64`.
  A leader that commits and compacts in one event is verified from its previous window.

## [0.5.0] - 2026-10-27

### Changed

- Tiger Style baseline re-measured over Phase 3 (plan 004 item 11); README status and the `sim`
  module row now match the code. `zig build tidy` is clean and 860 tests pass (`zig build test`
  takes about 105 s, not the planned 10 s, because the seeded sim and model tests dominate).
  Non-test lines / `assert` calls / longest function: `sim/simulation.zig` 870 / 71 / 68
  (`init`), `sim/network.zig` 419 / 73 / 50 (`init`), `sim/workload.zig` 408 / 47 / 38 (`init`),
  `sim/crash_store.zig` 304 / 18 / 39 (`init`), `sim/invariants.zig` 282 / 44 / 39 (`init`),
  `sim/linearizability.zig` 173 / 21 / 45 (`search_key`), `sim/workload_hooks.zig` 94 / 5 / 46
  (`command_event`), `sim/prng.zig` 47 / 6 / 7, `sim/sim_node.zig` 32 / 2 / 9, `sim/clock.zig`
  21 / 2 / 6. No function exceeds 70 lines, so `tidy_baseline.txt` stays absent. Counts exclude
  blank lines, comments and `test` blocks; the longest function is measured brace to brace.

### Fixed

- Review of the simulator snapshot PR (#85): the leader's relaxed `state != .snapshot`
  assertion in `step_snapshot_response` is now covered by a cluster test (the ack of a snapshot
  the leader compacted past gets a newer snapshot at once); `Driver.init` restores the state
  machine last, after the store and the node accepted the snapshot, so a refused boot leaves it
  untouched (covered by "a refused boot never restores the state machine").
- KV workload review findings (plan 004 item 10): a put of 0, a command with a key outside the
  table and any other entry that claims to be a command but fails to decode are recorded as
  corrupt (`Applied.corrupt`) and fail the run with `KvInvariant` / `WorkloadInvariant` and its
  seed instead of asserting or counting as a pending operation; `Workload.applied` returns
  `WorkloadInvariant` for a client or event-order mismatch; `WorkloadInvalid` is tested for every
  branch and also refuses the `ack_uncommitted` plant without clients; the propose switch lists
  its errors; ADR-008 documents `workload_hooks`, the invariant errors, `Options` by value, the
  workload's PRNG lane 1 and the missing KV snapshot stream.

- `Simulation` review findings (plan 004 items 4 and 6): `init` returns `CrashPercentInvalid`,
  `TornPercentInvalid` and `DownDurationInvalid` instead of asserting mid-run; a proposal of
  more than 8 bytes no longer overruns its buffer; the proposal switch names `ProposeTooLarge`;
  `partition_start` and `propose_draw` are documented and asserted.

### Added

- `sim/workload.zig` (plan 004 item 10): `Workload` and `KvStateMachine`. Clients invoke `put`/`get`
  commands through the log; an operation completes when the proposer applies it and stays pending
  when the proposer crashes or loses leadership. `Simulation` runs the workload as `command`
  events, `Options.sweep` turns it on, `run_seed` checks linearizability, and the planted
  `ack_uncommitted` fault (a put acked before it commits) fails the sweep with `Linearizability`.

- `sim/linearizability.zig` (plan 004 item 9): `HistoryChecker`, a Wing–Gong search over a
  per-key register model (split per key, explicit stack, no recursion, allocation in `init`
  only). Pending puts may or may not take effect; a history over `history_ops_max` returns
  `HistoryTooLong` and a search past `search_steps_max` returns `CheckInconclusive`, never a
  pass.

- `.github/workflows/sim-nightly.yml` (plan 004 item 8): a nightly (03:17 UTC) and manually
  dispatchable `zig build sim -Dseeds=100000` sweep whose seed window rotates by UTC day
  (`-Dseed_start` = day number times `seeds`); inputs `seeds` and `plant` (a planted fault must
  turn the run red). Separate from CI so its runtime cap is its own failure mode.

- `tools/sim.zig`, `zig build sim` (plan 004 item 7): a ReleaseSafe seed sweep of the stress
  preset (crashes, partitions, proposals, lossy network; 10 s virtual per seed) with `-Dseeds=N`
  (default 1000), `-Dseed=S` (replay one), `-Dseed_start=S` and `-Dplant=NAME`; the first
  failing `Report` goes to stderr with its replay command and the exit code is 1. CI runs 1000
  seeds and requires a planted lost synced write to fail. `zig build bench` gains
  `sim_cluster_5_nodes_10s` (PRD section 5; about 22 ms mean per scenario, target under 50 ms).

- `src/sim/simulation_churn_test.zig` (plan 004 item 6): `Faults.partition_percent`/
  `partition_ms_max` (seeded one-node cuts that heal) and `Proposals` (seeded leader proposals)
  in `Simulation`, new `Stats.truncates`/`partitions`/`proposed`, `OptionsError` refusals at
  `init`. The 100-seed churn run keeps `cluster_test`'s vacuity floors and planted faults
  (`forge_votes`, `flip_data`); `src/raft/cluster_test.zig` and its private `Cluster` are
  deleted. `zig build test` takes about 23 s in Debug, not the planned 10 s; item 11 re-measures.

- `src/sim/crash_store.zig`, `src/sim/sim_node.zig` (plan 004 item 5): sim-only crash store over
  `MemoryStore` (writes since the last `sync` vanish on a torn crash; planted
  `lose_synced_hard_state` fault) and a per-node crash/restart wrapper; `Simulation` crashes
  nodes on a seeded schedule and restarts them through a fresh `Driver.init` over the same
  store. A planted lost synced vote breaks `ElectionSafety` with its seed in the `Report`;
  the honest store passes 200 crash-heavy seeds.

- `src/sim/simulation.zig` (plan 004 item 4): `Simulation` event loop over N `Driver`s,
  `MemoryStore`s, the seeded `Network` and the virtual clock; `step` runs one delivery or tick,
  then every `check_invariants()` and the invariants `Checker`; `run_until` stops at
  `events_max` with `error.EventsExhausted`; `Report` carries the seed; `run_seed`.
  `Node.init_bytes_max` and `Driver.init_bytes_max` give the exact init allocation bound.
- `src/sim/invariants.zig` (plan 004 item 3): `Checker` with five safety properties (election
  safety, leader append-only, log matching, leader completeness, state machine safety), driven
  by `Observation`s and applied records, blind to `Node` internals; latches the first
  violation per property. Allocates only in `init`. `raft/cluster_test.zig` now uses it and
  its private `Oracle` is gone (`CommitRegression`, `CommittedOverwritten`, `ApplyOrder` fold
  into `StateMachineSafety`).
- `src/sim/prng.zig`, `src/sim/clock.zig`, `src/sim/network.zig` (plan 004 item 2): `Prng`
  (SplitMix64) with `derive_seed` per-concern streams, `VirtualClock`, and `Network`, a fixed
  table `Transport` with seeded delay, loss, duplication, reorder, one-way cuts, partitions, the
  planted faults `forge_votes` and `flip_data`, a trace hash and `check_invariants`. Allocates
  only in `init`; `bytes_required` is exact. Tests: `prng_test`, `clock_test`, `network_test`,
  a 200-seed FIFO-model and conservation test in `network_model_test`, shared `fixtures`.
- `tools/tidy.zig` simulator purity gate (plan 004 item 2): `sim_purity_dir`,
  `is_sim_purity_file`, `sim_banned_patterns` (ADR-008), `sim_banned_tokens` (bare `std.time`,
  `std.crypto`, `std.os`, `std.posix`, `std.fs`, `std.c.`, `io.random`, `io.now`, `@cImport`)
  and `check_sim_purity`, applied to `src/sim.zig` and `src/sim/**.zig`; comment lines are
  skipped.

- ADR-008 amendment (plan 004 item 2): `bytes_required` counts per-slot bookkeeping
  (`Network.slot_meta_bytes`), `Network.check_invariants` and `InvariantError` join the surface,
  and the `pop_due`, `drop_down`, duplicate and `set_partition` semantics are pinned.
- `docs/adr/0008-simulator-contract.md` (plan 004 item 1): ADR-008 fixes the public `sim`
  surface (`Simulation`, `Network`, `CrashStore`, `VirtualClock`, invariants, linearizability
  checker, KV workload), per-concern seed streams, the crash model and the `zig build sim` CLI.

## [0.4.0] - 2026-10-14

### Changed

- Tiger Style baseline re-measured over Phase 2 (plan 003 item 11); README status and the `raft`
  and `driver` module rows now match the code. `zig build tidy` is clean and 495 tests pass.
  Non-test lines / `assert` calls / longest function: `raft/node.zig` 791 / 84 / 66 (`init`),
  `raft/leader.zig` 382 / 50 / 32, `raft/node_init.zig` 239 / 41 / 23, `raft/progress.zig`
  204 / 37 / 19, `raft/follower.zig` 236 / 33 / 33, `raft/commit.zig` 145 / 24 / 24,
  `raft/election.zig` 111 / 18 / 8, `driver.zig` 216 / 13 / 34 (`init`). No function exceeds 70
  lines, so no split was needed and `tidy_baseline.txt` stays absent. `node.zig` is 9 lines
  under the 800-line cap. No `@panic`, `std.debug.print` or `while (true)` in `src/raft/` or
  `driver.zig`; the only `catch unreachable` (`driver.zig` `poll`) and two `@errorCast`
  (`receive`, `propose`) carry proof comments.

### Added

- `src/driver.zig` (plan 003 item 2D): `Driver`, the `std.Io` boundary of ADR-007. `init` restores
  the node from the `LogStore`; `receive`, `propose` and `poll` (clock to whole ticks, capped at
  `ticks_per_poll_max`, remainder carried) step the node once per input and execute its effects
  in phase order: persist, one `sync`, then send, then apply. An `unsynced` flag is asserted
  clear before every send and apply, phases are asserted non-decreasing, and any `Fault` stops
  the driver (`stopped`). `phase_ready` and `phase_ordered` are the pure checks. Tests in
  `src/driver_test.zig`: three drivers elect a leader and apply 100 entries, ordering, faults,
  restart replay, tick conversion, rejected inputs, allocation, and a 40-seed chaos model.
- `src/raft/cluster_test.zig` (plan 003, model-based seeded cluster test): 500 seeds of 3 and 5
  real `raft.Node`s driven by one PRNG (ticks, proposals, seeded delivery with drops and
  duplicates), `check_invariants()` on every node after every step, and an oracle for election
  safety, log matching, leader completeness, committed-prefix stability and state machine
  safety. A seeded partition schedule makes leaders change and logs diverge (asserted across
  seeds). Two planted harness-level faults (forged vote grants, flipped entry byte) must be
  caught as specific violations and report their seed. Test-only; no API change.
- `docs/adr/0007-raft-node-contract.md`: ADR-007 fixes the `raft.Node`, `Input`, `Effect`,
  `Config`, and `Driver` contract (plan 003 item 1). Docs only.
- `src/raft/node.zig` (plan 003 item 2A-i): the `raft.Node` skeleton of ADR-007. `Config`,
  `Restore`, `Input`, `Effect` (with `phase()`), `Effects`, `Role`, `Status`, the `InitError`,
  `ReceiveError`, `ProposeError`, `StepError` and `InvariantError` sets, and `Node` with `init`
  (copies `Restore` into node-owned storage allocated once), `deinit`, `step`, `status`,
  `entries` and `check_invariants`. A higher term from a known member makes a follower and
  emits one `save_hard_state`; a stale term is dropped; a `StepError` mutates nothing; ticks
  only count. Elections, replication and apply land in later items. `src/raft.zig` re-exports
  the public surface.
- `src/raft/fixtures.zig`, `src/raft/node_test.zig`, `src/raft/node_step_test.zig`,
  `src/raft/node_invariants_test.zig`: construction, term-rule, rejection, seeded-stream, fuzz
  and invariant tests for `Node`.
- `docs/PRD.md` §4.2 points at ADR-007 as the authoritative `Node`/`Effect` contract.
- `src/raft/node.zig` election (plan 003 item 2A-ii): a tick past the randomized timeout starts
  a campaign (term + 1, self vote, one `save_hard_state`, `request_vote` to each other voter);
  `request_vote` is granted once per term when the candidate's log is up to date (§5.4.1) and
  refused otherwise; `request_vote_response` is tallied against a joint-shaped quorum and a
  winner appends an empty entry and emits `leader_changed`. `src/raft/election.zig` holds the
  pure helpers and `src/raft/node_init.zig` the init-time helpers moved out of `node.zig`.
  `src/raft/node_election_test.zig` covers it, including a seeded model-based stream.
- `src/raft/node.zig` PreVote (plan 003 item 2A-iii): an election timeout makes a voter a
  `pre_candidate` that sends `pre_vote` at term + 1 without bumping its term, voting, or
  persisting; a voter grants only if the asker's would-be term is higher, its log is up to date,
  and no leader was heard within `election_ticks`. A joint quorum of grants starts the real
  campaign. A lone voter still campaigns directly. A learner's `pre_vote` is ignored.
  `src/raft/node_prevote_test.zig` covers it, including a partitioned node rejoining without
  deposing the leader.
- `src/raft/progress.zig` (plan 003 item 2C): the internal per-follower replication tracker,
  not re-exported. `match`/`next`, `probe` and `replicate` states, an in-flight window fixed at
  `init`, `on_send`/`on_accepted`/`on_rejected` with stale-response filtering, fast backtrack
  from a `Conflict`, `on_timeout` to reopen a window after lost messages, and
  `check_invariants` (`InvariantProgressOrder`, `InvariantInflightOverflow`).
  `src/raft/progress_test.zig` covers it, including a seeded stream against a naive reference.
- `src/raft/leader.zig` (plan 003 item 2B-i-a): the leader send side. A winner builds one
  probing `Progress` per other peer (both sets of a joint configuration, plus learners, which
  replicate but never vote) and sends
  each an `append_entries` carrying the term's empty entry; `propose` and every
  `heartbeat_ticks`-th leader tick send to each peer whose window has room, batches capped by
  `message_limits.entries_max`. Each send is a recorded round (id, `prev`, `last_sent`, send
  tick); a round unanswered for `election_ticks` ticks times out and `Progress.on_timeout`
  reopens the window. `Node.check_invariants` now covers every live `Progress` and round record. `Node.init`
  allocates the progress and round storage once; `peers_max + 5` effect slots cover the winning
  step. `src/raft/node_leader_test.zig` covers it, including seeded probe and pipeline models.
- `src/raft/leader.zig` (plan 003 item 2B-i-b): the leader response side. An
  `append_entries_response` is matched to its sender's live round record; unknown, duplicate,
  wrong-term, timed-out or out-of-range (`prev <= matched <= last_sent`) answers are dropped.
  `accepted` advances `Progress` and refills the window; `rejected` backs `next` up to the
  conflict run and resends in the same step. A probing peer's lost round now expires after
  `heartbeat_ticks` (was `election_ticks`), closing the liveness gap: a peer's round trip must
  stay below `heartbeat_ticks`. `Progress.on_stale_rejection` frees the slot of a stale
  rejection. `src/raft/node_leader_response_test.zig` covers it, including a seeded model.
- `src/raft/follower.zig` (plan 003 item 2B-ii): follower log matching. A voter's
  `append_entries` at our term names the leader (a candidate yields, the timer restarts); a
  mismatch at `prev_log_index` is refused with the fast-backtrack `Conflict`, a match skips the
  entries already held, truncates at the first conflicting one and appends the rest, copying the
  bytes into the node's arena, then replies `accepted(prev + entries.len)` after the persist
  effects. A stale term is refused with `rejected{0, 0}` at our term; non-members, learners, a
  leader and a second claimant of a term are ignored. A conflict at or below `commit_index` and
  an append that overflows the log slots or arena are dropped whole (no mutation, no reply; the
  overflow rule replaces ADR-007's "store the prefix", which the ADR now amends).
  `leader_changed` is now emitted after the persist and send effects. `leader_commit` is
  ignored until 2B-iii. `src/raft/node_follower_test.zig` covers it, including a seeded model.
- `src/raft/commit.zig` (plan 003 item 2B-iii): commit advancement and apply. A leader commits the
  highest index a quorum of every voter set matches (joint configurations need both; learners
  never count) whose entry has the leader's current term, so an older-term entry is never
  committed by counting replicas (Raft Figure 8). A follower takes `min(leader_commit, last new
  entry)` after an accepted append. Each advance is a `save_hard_state` ahead of the sends of
  the step, and `commit_index` never decreases. `step` ends by emitting one `apply` for
  `(applied_index, commit_index]` after the sends and before `leader_changed`, so a restored
  node replays its committed prefix once, on its first step. A lone voter commits its election
  entry and every proposal in the step that makes it. The effect array grows to `peers_max + 7`
  slots (a follower's worst step now has eight effects); ADR-007 is amended. Existing leader,
  response, election and follower tests are adjusted where they encoded the no-commit behaviour;
  `src/raft/node_commit_test.zig` covers the new rules, including a seeded model.

### Changed

- `src/raft/commit.zig`, `src/raft/node.zig`: review of item 8 — `match_of` treats a missing
  `Progress` as a broken invariant instead of a silent 0; the lone-voter win asserts that a
  commit move implies no peers, so `save_hard_state` precedes every send.
- `tools/tidy.zig`: `is_core_purity_file` also covers every `.zig` file under `src/raft/` (an
  anchored prefix rule beside the five whole-path files), so `std.Io` is banned there too.
- `src/raft.zig`: drops the unused `Error{NotImplemented}` stub set (ADR-007).
- `src/interfaces.zig`, `src/interfaces_test.zig`: the 15 remaining camelCase functions (private
  helpers) renamed to snake_case per Tiger Style §3.6. No public API change.
- `build.zig`, `tools/tidy.zig`, `tools/tidy_test.zig`, `bench/main.zig`: camelCase functions
  renamed to snake_case per Tiger Style §3.6. No library API change.
- `src/store_test.zig`: tests now provoke all eight `MemoryStore.check_invariants` error variants
  (`CountOverCapacity` through `SnapshotMisplaced`), each with a valid-state control. Test-only.
- `src/types.zig`: tests now provoke every `MessageLogPositionInvalid` branch of
  `Message.validate` (nonzero index with zero term on votes; zero index with nonzero term and
  `prev_log_term` above the header term on `append_entries`). Test-only.

## [0.3.0] - 2026-10-01

### Changed

- `src/log.zig`, `src/types.zig`: camelCase functions renamed to snake_case per Tiger Style §3.6
  (`last_index`, `term_at`, `conflict_at`, `validate_transition`, and private helpers). Public
  API rename, done before the v0.3.0 tag pins it.
- `README.md` (plan 002, item 10): `types`, `interfaces`, `log`, and `store` marked
  *implemented*; status paragraph and install section no longer claim a pure scaffold.
  Tiger Style baseline re-measured over Phase 1 code: `tidy` clean, 0 `NotImplemented` in those
  four modules, no function over 70 lines.

### Added

- `src/types.zig` (plan 002, item 1A-i): `NodeId`, `Term`, `Index` as distinct non-exhaustive
  `enum(u64)` types (never `usize`), each with a named zero sentinel; `EntryKind`, `Entry`,
  `HardState` (24-byte `extern struct`, no padding, `eql` and `validate_transition`), and
  `Snapshot`. See ADR-004 for the wire-shape rationale.
- `src/types.zig` (plan 002, item 1A-ii): the `Message` union (`RequestVote`/`PreVote`/
  `AppendEntries`/`InstallSnapshot` and their responses), `Header` (protocol-version and term
  on every variant), and the joint-consensus `Configuration`/`ConfChange` membership types,
  each with a structural `validate()`. See ADR-005 for the wire-shape rationale.
- `src/log.zig` (plan 002, item 1B-i): in-memory Raft `Log` — `init`/`deinit`/`append`/
  `truncate`/`term_at`/`last_index`, allocated once at `init` from a bounded `entries_max`,
  returning `error.LogFull` at capacity rather than growing unbounded.
- `src/log.zig` (plan 002, item 1B-ii): `Log.conflict_at`, the Raft thesis §5.3 fast-backtrack
  conflict-point search over `AppendResponse.outcome.rejected`'s `Conflict` hint; and
  `Log.validate`/`InvariantError`, a defense-in-depth corruption checker (index contiguity,
  non-decreasing terms, no snapshot-boundary gap) for Phase 3's simulator to report a failing
  seed instead of panicking.
- `src/interfaces.zig` (plan 002, item 1C): the five vtables `Transport`, `LogStore`,
  `StateMachine`, `Clock`, `Rng` and `SnapshotRecord`, each two words and built only through
  comptime `X.init(&impl)` (a static per-type vtable; `@compileError` on a missing or mis-typed
  method). Forwarding methods assert the caller's contract. Narrow named error sets
  (`LogStore.WriteError`/`UpdateError`/`ReadError`, `StateMachine.ApplyError`/`SnapshotError`/
  `RestoreError`) replace the PRD's `anyerror`; `Rng.uint_less_than` is a one-draw multiply-high
  bound. See ADR-006.
- `src/store.zig` (plan 002, item 1D): `MemoryStore`, an in-memory `LogStore` that copies all
  entry, snapshot and node-list bytes into four buffers allocated once in `init` from
  `Options` (`entries_max`, `data_bytes_max`, `snapshot_bytes_max`); `StoreFull` is checked
  before any mutation. `check_invariants()` names the first broken invariant. The reusable
  `store.conformance(store: LogStore)` suite (`src/store_conformance.zig`) drives only the
  vtable, so the future strata adapter runs the same cases; a seeded model-based test
  compares `MemoryStore` against a trivial reference table.

### Fixed

- `synod.version` (and `synod version`) is now derived from `build.zig.zon` at build time
  instead of a hardcoded `0.1.0`, so the reported version can no longer drift from the
  manifest; v0.2.0 reported itself as 0.1.0.
- `tools/tidy.zig`'s wire-`usize` check now recognizes `extern`/`packed` struct and union
  declarations — previously `pub const HardState = extern struct { ... }` silently skipped the
  check entirely.

## [0.2.0] - 2026-09-16

### Changed

- README reconciled with reality: Zig badge `0.15.x` → `0.16.0`; module table gained a
  `Status` column, every row marked `planned` (nothing is implemented yet); the intro
  paragraph and `Status` section now say plainly that the repo is a scaffold, not a working
  library; the install snippet points at the not-yet-tagged `v0.2.0` instead of the
  never-published `v0.1.0`, with a note that no tag exists until plan 001 item 11 releases it.
- `minimum_zig_version` bumped to `0.16.0`; CI resolves the toolchain from `build.zig.zon`
  instead of pinning `0.15.2` in `mlugg/setup-zig@v2`.
- `src/main.zig` migrated to the 0.16 entry-point shape: `pub fn main(init: std.process.Init)
  !void`, `init.gpa`, `init.minimal.args.toSlice(arena)`, `std.Io.File.stdout().writer(init.io,
  ...)`.
- `bench/main.zig` migrated to 0.16: `pub fn main(init: std.process.Init) !void`, `init.gpa`,
  `Io.Clock.Timestamp.now(init.io, .awake)`/`.untilNow(init.io)` replacing `std.time.Timer`, and
  the benchmark name filter extracted into a pure, unit-tested `matchesFilter` using
  `std.mem.find` instead of the removed `std.mem.indexOf`.
- CI gained a "Bench (compile + smoke run)" step (`zig build bench -- __ci_no_match__`) so the
  bench executable — previously unreachable from CI, since `zig build`'s default step never
  installs it — is actually built and its `main()` run on every push.
- `tools/tidy.zig` migrated to 0.16: `std.fs.Dir`/`std.fs.File` → `std.Io.Dir`/`std.Io.File`
  with `io: Io` threaded through every file-touching function, `GeneralPurposeAllocator` →
  `DebugAllocator`, `mem.trimLeft` → `mem.trimStart`.
- 0.16 library-core sweep confirmed: `src/` has zero hits for every remaining 0.15-only pattern
  (`= .{}` list literals, `indexOf*`, `fs.cwd`, `std.net`, `Thread.*`, `std.once`, `@Type`,
  `else => unreachable` over I/O errors, `std.time`) — no code change, `zig test src/root.zig`
  stays 12/12 green.

### Fixed

- CI `paths-ignore` no longer references the removed `.claude/memory/**` path.
- `src/root.zig` and `bench/main.zig` doc comments point at `docs/plans/000-inherited.md`
  instead of the renamed `docs/milestones.md`.
- `tools/tidy.zig`'s `hasModuleHeader` rewrote a compound `assert(!a or b)` implication as the
  Tiger-Style-preferred `if (a) assert(b);` form (rule: split compound assertions and
  conditions) — no behavior change.

### Added

- `docs/adr/0001-zero-dependency-core.md` recording the foundation-layer zero-dependency core
  decision.
- `tools/tidy.zig`: a Tiger Style size floor — `zig build tidy` (now a `zig build test`
  dependency) enforces line length ≤ 100 columns and function length ≤ 70 lines, with a
  `tools/tidy_baseline.txt` red-zone allowance (≤ 72 lines) for pre-existing functions listed
  there by `path:function:lines`.
- `tools/tidy.zig` ban list: `zig build tidy` now also rejects `catch unreachable` without a
  `// proof:` comment on the same or previous line, `std.debug.print`/`std.time.*` in `src/`,
  a `usize` field inside a wire/format struct (`Message`, `Entry`, `HardState`, `Snapshot`),
  and any `.zig` file missing a `//!` module header. `build.zig` and `src/main.zig` gained the
  headers they lacked.
- `docs/adr/0002-io-at-the-boundary.md` recording the `io: Io`-at-the-boundary rule: `io: Io`
  is the first parameter after the receiver on `src/driver.zig`/`src/adapters.zig` and the
  CLI/bench entry points, while `src/raft.zig`, `src/membership.zig`, `src/detector.zig`,
  `src/clock.zig`, and `src/log.zig` never reference `std.Io` and keep the injected
  `Clock`/`Rng` vtables instead. `tools/tidy.zig` gained a matching `core_purity_files`/
  `isCorePurityFile` check so `zig build tidy` fails on a `std.Io` hit in any of those five
  files.
- `docs/adr/0003-assertion-baseline.md` recording the assertion-baseline contract: `src/main.zig`
  and `bench/main.zig` (the only real code today) keep their existing preconditions/postconditions
  from prior review cycles (`grep -c assert` gives 3 and 6); `src/types.zig`, `src/interfaces.zig`,
  `src/log.zig`, and `src/store.zig` (the next modules per `REALM.md`'s build order) must assert
  preconditions on entry and invariants on exit on every `pub fn` once real logic lands, with
  `log.validate()` run at the end of every test that mutates the log.
