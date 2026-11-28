defmodule Hotpatch do
  @moduledoc """
  Post-deploy verification for BEAM hot-code loading.

  ## The problem this solves

  BEAM keeps two versions of a module: *current* and *old*. A process that
  entered the old version keeps running it, with its own local calls
  compiled as local calls, until it happens to make a **fully-qualified**
  (`Mod.fun/arity`) call that resolves against the current version. A loop
  written with local self-calls never makes such a call, so it runs the old
  code forever. When the module is loaded yet again, the old version is
  purged and every process still in it is killed on the spot, with its
  queued messages.

  That is exactly how a patched SMS session loop can keep dispatching forged
  caller IDs: the patch is current, the session processes are old, and nobody
  notices until the *next* load drops them.

  ## What this library gives you

    * `verify/2` — after a deploy, census the cluster for processes still
      holding old code, and classify each one.
    * `Hotpatch.Analyze` — decode a module's `:abstract_code` to find which
      functions use local self-calls (the ones that cannot migrate) and which
      self-call sites need rewriting.
    * `Hotpatch.Rewrite` — produce a minimal source diff that turns each
      local self-call into a fully-qualified call (and promotes a `defp` loop
      to `def`), verified by recompiling in memory and re-analyzing.
    * `Hotpatch.Migrate` — phased, non-destructive migration of holders, and
      safe purge (`soft_purge` only). `atomic_load_binary/3` loads a new
      version in a way that *refuses* rather than kills when old code is in
      use.
    * `Hotpatch.Report` — an operator-facing text and map report.

  ## Quick start (from a remote console on a node under load)

      iex> Hotpatch.verify(MySms.Session)
      %{...}
      iex> Hotpatch.Report.render(Hotpatch.verify(MySms.Session))
      ... "VERDICT: UNSAFE to load again. 4182 process(es) still hold old code..."

      iex> Hotpatch.rewrite("lib/my_sms/session.ex", module: MySms.Session)
      %{status: :ok, verify: %{ok: true, still_local: []}, ...}

  And the pre-deploy gate, to call in your release before every reload:

      iex> Hotpatch.assert_safe_to_load(MySms.Session)
      :ok   # or raises, telling you who still holds old code

  ## Design notes

  The behavioural claims in this library were established experimentally on
  OTP 29 / Elixir 1.20 and are encoded as tests: a local self-call never
  migrates; a fully-qualified *tail* self-call does, on the first message; a
  non-tail external call does not; a third load silently kills old holders;
  `soft_purge` refuses rather than kill; `purge` kills even through
  `trap_exit`; `:code.finish_loading` refuses with `:not_purged` instead of
  killing.
  """

  alias Hotpatch.{Detect, Migrate, Report, Rewrite}

  @doc """
  Census the holders of old code for `module` and return a report map (see
  `Hotpatch.Detect.report/2`).

  Options:

    * `:strict` — suspend-check each process for an exact answer (default
      `true`; pass `false` for a faster, possibly-incomplete sweep).
  """
  @spec verify(module(), keyword()) :: map()
  def verify(module, opts \\ []) when is_atom(module) do
    Detect.report(module, opts)
  end

  @doc """
  As `verify/2` but returns the rendered text report.
  """
  @spec verify_text(module(), keyword()) :: String.t()
  def verify_text(module, opts \\ []) do
    module |> verify(opts) |> Report.render()
  end

  @doc """
  Pre-deploy gate. Returns `:ok` when it is safe to load a new version of
  `module`, otherwise raises `Hotpatch.UnsafeToLoadError` listing the holders.

  Call this before every hot load. It is cheap when there is no old code and
  exact when there is.
  """
  @spec assert_safe_to_load(module()) :: :ok
  def assert_safe_to_load(module) do
    case Migrate.preload_check(module) do
      :safe_to_load ->
        :ok

      {:unsafe, holders} ->
        raise Hotpatch.UnsafeToLoadError, module: module, holder_pids: Enum.map(holders, & &1.pid)
    end
  end

  @doc """
  Rewrite the loop at `source_path` so that it migrates on traffic.

  Options: `:verify` (default `true`), `:write` (default `false`), `:out_dir`.
  See `Hotpatch.Rewrite.rewrite/3`.
  """
  @spec rewrite(Path.t(), keyword()) :: map()
  def rewrite(source_path, opts \\ []) do
    module = Keyword.fetch!(opts, :module)
    Rewrite.rewrite(module, source_path, Keyword.delete(opts, :module))
  end

  @doc """
  Phased, non-destructive migration of holders. See `Hotpatch.Migrate.migrate/2`.
  """
  @spec migrate(module(), keyword()) :: map()
  def migrate(module, opts \\ []), do: Migrate.migrate(module, opts)

  @doc """
  Safe purge: delete old code only if nobody holds it. Never kills.
  """
  @spec soft_purge(module()) :: boolean()
  def soft_purge(module), do: Migrate.soft_purge(module)
end
