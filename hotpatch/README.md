# hotpatch

Post-deploy verification and safe migration for BEAM hot-code loading.

A patched module is *current*, but the long-lived processes that matter may
still be running the *old* version — and the next deploy will kill them. This
library tells you which processes those are, proves it, gives you the source
fix, and moves processes onto new code without dropping messages.

## The incident this was written for

An SMS gateway cluster runs in Elixir. A caller-ID spoofing check is patched,
and — to avoid interrupting traffic — the patch is hot-loaded. Re-testing
shows forged caller IDs still going through. The patched module is
`current`; the session processes are not. They keep dispatching forged IDs
until ops load the module a *third* time, at which point the old version is
purged and thousands of live sessions are killed, taking their queued
messages with them.

## Why it happens (and what actually migrates a process)

BEAM keeps two versions of a module: *current* and *old*. When a module is
loaded again:

* the previous current becomes old,
* processes entered in it keep running it,
* `:code.purge/1` deletes it and **kills** every process still inside,
  regardless of `trap_exit`, discarding their mailboxes.

A process moves from old to current only when it makes a **fully-qualified**
call (`Mod.fun/arity`), because only that consults the code server. The
subtlety that this library is built around — verified experimentally on OTP
29 and pinned by tests — is *which* code decides:

> A process migrates based on the code it is **currently running**, not on
> the code you load.

* A loop written with **local** self-calls (`loop(state)`) only ever makes
  local calls, so loading a version that uses `Mod.loop(state)` does **not**
  move it. It stays on the old code forever.
* A loop that already uses **fully-qualified tail** self-calls migrates on
  its next message, losslessly (the `receive` runs first, so no message is
  reordered or dropped).
* A **non-tail** external call, or one placed before the `receive`, does
  **not** migrate the process.

Consequences:

* **Sessions already running a local loop cannot be rescued by any code
  load.** They must be recycled (client reconnect, or replace-and-handover).
* The **source fix** (a fully-qualified tail self-call) makes *future*
  sessions migratable, so the next deploy no longer strands them. It is a
  forward fix, and `hotpatch` says so rather than pretending otherwise.
* For those sessions, the only safe load primitive is one that **refuses**
  instead of killing: `:code.finish_loading/1` (via `prepare_loading/1`)
  returns `{:error, [{Mod, :not_purged}]}` and changes nothing.

## What the library does

| Module | Responsibility |
| --- | --- |
| `Hotpatch.Detect` | Census holders of old code. `old_code_exists?/1` is the pre-load gate; `strict_holders/1` suspends each process so the answer is exact. |
| `Hotpatch.Scan` | Cheap sweep with `:erlang.check_process_code/2` (~0.8µs/process). |
| `Hotpatch.Analyze` | Decode `:abstract_code` to find local vs external self-calls, `receive ... after`, private loops, and the exact source line/column of each call site. |
| `Hotpatch.Rewrite` | Produce a minimal source diff turning local self-calls into `__MODULE__.fun(...)` (and `defp` into `def`), verified by recompiling in memory and re-analyzing. |
| `Hotpatch.Migrate` | Batched, non-destructive nudging; `soft_purge/1` (never kills); `atomic_load_binary/3` (refuses instead of kills). |
| `Hotpatch.Classify` | Per-process role: `:stuck`, `:idle_loop`, `:gen_server`, ... — conservative, because a wrong "migratable" gets a process killed. |
| `Hotpatch.Report` | Operator-facing text + machine-readable map. |
| `Hotpatch` | Facade: `verify/2`, `verify_text/2`, `assert_safe_to_load/1`, `rewrite/2`, `migrate/2`. |

## Usage

From a remote console on a live node:

```elixir
iex> Hotpatch.verify_text(MyApp.Sms.Session) |> IO.puts()
========================================================================
hotpatch report: MyApp.Sms.Session
...
Processes holding old code: 4182
  roles: %{stuck: 4182}
  #PID<0.134.0> HOLDS OLD CODE at lib/my_app/sms/session.ex:19 (loop/3) [waiting, q=0]  role=stuck
...

VERDICT: UNSAFE to load again.
  4182 process(es) still hold old code; 4182 cannot be nudged (stuck/unknown).
  ...
```

Gate every hot load:

```elixir
:ok = Hotpatch.assert_safe_to_load(MyApp.Sms.Session)  # raises with the holder list
```

Produce and verify the source fix:

```elixir
Hotpatch.rewrite("lib/my_app/sms/session.ex", module: MyApp.Sms.Session, write: true)
#=> %{status: :ok, verify: %{ok: true, still_local: []}, patch: [...]}
```

Load the patch without risking a kill:

```elixir
Hotpatch.Migrate.atomic_load_binary(MyApp.Sms.Session, beam, "session.beam")
#=> :ok | {:error, [{MyApp.Sms.Session, :not_purged}]}   # refused, nothing killed
```

Phased migration of nudgeable holders:

```elixir
Hotpatch.migrate(MyApp.Sms.Session, batch_size: 200, settle_ms: 250,
  wake: Hotpatch.Migrate.wake_message({:hotpatch_wake, make_ref()}))
```

CLI (source tree / CI):

```
mix hotpatch verify  MyApp.Sms.Session
mix hotpatch gate    MyApp.Sms.Session        # exit 1 if a load would be unsafe
mix hotpatch rewrite MyApp.Sms.Session lib/my_app/sms/session.ex --write
mix hotpatch migrate MyApp.Sms.Session --batch-size 200
```

## The un-wakeable process, and why migrate won't fake it

A loop parked in `receive` with no `after` wakes only on *real* traffic.
Sending a synthetic message is safe only if the loop's `receive` has a
catch-all clause that round-trips unknown messages to itself — which cannot
be proven statically. So `migrate` sends only the wake you give it, reports
`:stuck` when nothing moves, and stops instead of churning. For those
processes the remedy is recycle-and-replace, with any in-flight frame moved
explicitly.

## Running the demonstration

```
mix run demo/run_demo.exs
```

It builds a realistic session module, reproduces the forged-ID-through-old-
code failure, shows the report, shows `atomic_load` refusing to kill, prints
the source fix, and proves a session started from the fixed code migrates
losslessly while the stuck ones honestly do not.

## Tests

`mix test` (32 tests). `test/hotpatch/beam_semantics_test.exs` pins the BEAM
behaviour itself — local never migrates, qualified tail does, non-tail does
not, third load kills, `soft_purge` refuses, `purge` kills through
`trap_exit`, `finish_loading` refuses — so a future OTP change is caught
here, not in production.

## Caveats

* `Hotpatch.Analyze` needs the `.beam`'s `:abstract_code`, i.e. debug info.
  Mix disables `debug_info` under `Mix.env() == :test`; production releases
  keep it. For modules loaded from memory, pass `beam:` / `analyze_binary/3`.
* `:erlang.check_process_code/2` is global; a sweep is O(processes) but very
  cheap. `strict_holders/1` additionally suspends each candidate briefly.
* `hotpatch` never purges without the strict holder set being empty, and its
  `purge` is `soft_purge` unless you call `hard_purge/1` on purpose.
