defmodule Hotpatch.Migrate do
  @moduledoc """
  Safe code retirement and phased process migration.

  ## Two ways to retire old code, and why only one is safe here

  * `:code.purge/1` — unconditionally deletes the old version. Every process
    still holding it is **killed** (exit reason `:killed`), together with its
    message queue. `:erlang.process_flag(:trap_exit, true)` does **not** save
    it: purge kills at the system level. On an SMS session that means the
    queued `{:tcp, ...}` frames go with it. Never call this on a live module.

  * `:code.soft_purge/1` — deletes the old version **only if nobody holds
    it**; returns `false` and does nothing otherwise. This is the "gentle"
    operation: it cannot lose a message because it cannot kill. Use it, and
    then report who is still blocking.

  So `purge/1` in this library is `soft_purge` only, and it refuses to fall
  back to the hard purge unless you literally ask for `:force`.

  ## Phased migration

  `migrate/2` walks the holder set in explicit *batches*. For each batch it:

    1. re-checks each pid still holds old code (some may have migrated or
       died since the scan),
    2. sends each one a wake message, if a wake message is configured,
    3. waits `:settle_ms` for the loops to process a message and (if the loop
       was rewritten to external calls) move to the current version,
    4. re-checks, and records who migrated and who did not.

  It never kills, never purges, and stops early when a batch makes no
  progress so you can investigate rather than churn.

  ## The un-wakeable case

  A loop parked in `receive` with no `after` will only wake on *real*
  traffic, and no synthetic nudge can be sent safely unless the loop's
  `receive` has a catch-all clause that round-trips unknown messages. The
  library cannot prove that statically, so `migrate` will not invent a wake
  message. For those processes `migrate` reports them as `:stuck` and the
  remedy is the `Hotpatch.Rewrite` fix plus a real-traffic wait, or a
  supervised *replacement* (spawn successor, transfer the socket, stop the
  old process) which necessarily moves any in-flight frame explicitly.
  """

  alias Hotpatch.Detect
  alias Hotpatch.Process, as: Snap

  @type batch_result :: %{
          batch: non_neg_integer(),
          pids: [pid()],
          migrated: [pid()],
          still_holding: [pid()],
          died: [pid()]
        }

  @type t :: %{
          module: module(),
          batches: [batch_result()],
          migrated: non_neg_integer(),
          still_holding: [pid()],
          stopped_early: nil | :no_progress,
          purged: {:not_attempted, term()} | {:ok, boolean()}
        }

  @doc """
  Migrate holders of old code for `module` in batches.

  Options:

    * `:batch_size` — pids per batch (default `100`).
    * `:settle_ms` — how long to wait after a batch's wake before rechecking
      (default `250`).
    * `:wake` — either `:none`, or a function `(pid -> :ok)` used to nudge a
      process. Build one with `wake_message/2`. Without a wake, `migrate`
      only *observes* whether processes wandering through traffic migrate;
      it sends nothing.
    * `:purge` — `:none` (default), `:soft`, or `:force` (hard purge; kills).
    * `:only` — restrict to these pids.

  Returns a summary map. This function never raises for a live process and
  never kills anything unless `:purge` is `:force`.
  """
  @spec migrate(module(), keyword()) :: t()
  def migrate(module, opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, 100)
    settle = Keyword.get(opts, :settle_ms, 250)
    wake = Keyword.get(opts, :wake, :none)
    purge = Keyword.get(opts, :purge, :none)

    pids =
      case Keyword.get(opts, :only) do
        nil -> Detect.strict_holders(module) |> Enum.map(& &1.pid)
        list when is_list(list) -> list
      end

    {batches, migrated, still, stopped} = run_batches(module, pids, batch_size, settle, wake)

    purged =
      case purge do
        :none -> {:not_attempted, :not_requested}
        :soft -> {:ok, soft_purge(module)}
        :force -> {:ok, hard_purge(module)}
      end

    %{
      module: module,
      batches: batches,
      migrated: migrated,
      still_holding: still,
      stopped_early: stopped,
      purged: purged
    }
  end

  defp run_batches(module, pids, batch_size, settle, wake) do
    chunks = Enum.chunk_every(pids, batch_size)

    chunks
    |> Enum.with_index()
    |> Enum.reduce_while({[], 0, [], nil}, fn {chunk, idx}, {acc, n_migrated, _still, _stopped} ->
      result = run_batch(module, chunk, idx, settle, wake)
      progress = length(result.migrated) + length(result.died)

      if progress == 0 and result.pids != [] do
        # No movement at all in this batch: stop rather than hammer the rest of
        # the cluster. Everything not yet processed is still a holder and must
        # remain in the report; fold the untouched later batches in.
        remaining = chunks |> Enum.drop(idx + 1) |> List.flatten()
        still = result.still_holding ++ remaining
        {:halt, {[result | acc], n_migrated, still, :no_progress}}
      else
        {:cont, {[result | acc], n_migrated + length(result.migrated), result.still_holding, nil}}
      end
    end)
    |> case do
      {acc, n, still, stopped} -> {Enum.reverse(acc), n, still, stopped}
    end
  end

  defp run_batch(module, pids, idx, settle, wake) do
    alive = Enum.filter(pids, &Process.alive?/1)

    # Snapshot which ones actually still hold old code right now.
    holding =
      alive
      |> Enum.filter(fn pid -> safe_check(pid, module) end)

    sender = build_sender(wake)
    sender.(holding)

    if settle > 0 and holding != [], do: Process.sleep(settle)

    {migrated, still, died} =
      Enum.reduce(holding, {[], [], []}, fn pid, {mig, st, dd} ->
        cond do
          not Process.alive?(pid) -> {mig, st, [pid | dd]}
          safe_check(pid, module) -> {mig, [pid | st], dd}
          true -> {[pid | mig], st, dd}
        end
      end)

    # pids that were already dead before we started
    pre_dead = Enum.reject(pids, &Process.alive?/1)

    %{
      batch: idx,
      pids: pids,
      migrated: Enum.reverse(migrated),
      still_holding: Enum.reverse(still),
      died: Enum.reverse(died) ++ pre_dead
    }
  end

  @doc """
  Build a function that wakes one process.

  `message` is either a static term sent to the pid, or `{:fn, fun}` where
  `fun.(pid)` returns the term to send (use this when the wake message
  contains a fresh reference or the pid itself).

  The returned function takes a single pid; `Migrate.migrate/2` applies it to
  each process in a batch.
  """
  @spec wake_message(term()) :: (pid() -> :ok)
  def wake_message(message) do
    fn pid -> send(pid, resolve(message, pid)) end
  end

  defp resolve({:fn, fun}, pid) when is_function(fun, 1), do: fun.(pid)
  defp resolve(message, _pid), do: message

  # `:none` sends nothing; anything else is applied to each pid in the batch.
  defp build_sender(:none), do: fn _pids -> :ok end

  defp build_sender(wake) when is_function(wake, 1) do
    fn pids -> Enum.each(pids, &wake.(&1)) end
  end

  @doc """
  Recheck a specific pid; returns `:migrated | :holding | :dead`.
  """
  @spec status(module(), pid()) :: :migrated | :holding | :dead
  def status(module, pid) do
    cond do
      not Process.alive?(pid) -> :dead
      safe_check(pid, module) -> :holding
      true -> :migrated
    end
  end

  @doc """
  Soft purge only: deletes old code iff no process holds it. Returns
  `true` (retired nothing) or `false` (something still holds it). Never kills.
  """
  @spec soft_purge(module()) :: boolean()
  def soft_purge(module), do: :code.soft_purge(module)

  @doc """
  Hard purge. **Kills every process holding old code** with exit reason
  `:killed`, discarding their message queues. Call only after
  `Hotpatch.Detect.strict_holders/1` is empty, or you accept the loss.
  """
  @spec hard_purge(module()) :: boolean()
  def hard_purge(module), do: :code.purge(module)

  @doc """
  The one call to make before loading a new version. Returns `:safe_to_load`
  when there is no old version (so loading cannot purge anything), or
  `{:unsafe, holders}` when there is — loading a *third* version now would
  kill those processes.
  """
  @spec preload_check(module()) :: :safe_to_load | {:unsafe, [Snap.t()]}
  def preload_check(module) do
    if Detect.old_code_exists?(module) do
      {:unsafe, Detect.strict_holders(module)}
    else
      :safe_to_load
    end
  end

  @doc """
  Atomic load from an in-memory binary that **refuses** rather than kills.

  This is the primitive to use for the deploy itself: it loads `beam` as the
  new current version, and if that would require purging old code that is
  still in use, it returns `{:error, [{module, :not_purged}]}` and changes
  nothing. That is exactly the failure mode we want in production: the
  operator learns the load was refused, not that sessions died.

  Returns `:ok` or `{:error, reason}`.
  """
  @spec atomic_load_binary(module(), binary(), Path.t()) :: :ok | {:error, term()}
  def atomic_load_binary(module, beam, filename) when is_binary(beam) do
    case :code.prepare_loading([{module, to_charlist(filename), beam}]) do
      {:ok, prepared} ->
        case :code.finish_loading(prepared) do
          :ok -> :ok
          {:error, reason} -> {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp safe_check(pid, module) do
    :erlang.check_process_code(pid, module)
  rescue
    ArgumentError -> false
  end
end
