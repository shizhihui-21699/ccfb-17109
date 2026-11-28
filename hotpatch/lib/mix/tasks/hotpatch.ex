defmodule Mix.Tasks.Hotpatch do
  @shortdoc "Verify a hot-code patch actually reached the running processes"

  @moduledoc """
  Operator entry point for `hotpatch`.

      mix hotpatch verify MyApp.Sms.Session
      mix hotpatch verify MyApp.Sms.Session --no-strict
      mix hotpatch rewrite MyApp.Sms.Session lib/my_app/sms/session.ex --write
      mix hotpatch migrate MyApp.Sms.Session --batch-size 200
      mix hotpatch gate MyApp.Sms.Session     # exits 1 if a reload would be unsafe

  `verify` prints a report of processes still holding old code for the module
  and an explicit verdict.

  `rewrite` produces the source fix that turns local self-calls into
  fully-qualified ones, verifies it compiles, and (with `--write`) writes it
  next to the original.

  `migrate` batches holders and nudges them; it never kills.

  `gate` is the pre-deploy check: exit status 1 means "do not load a new
  version, it will kill sessions".

  In a release you normally call the library directly from a remote console
  (`Hotpatch.verify/1` et al.); this task is for source-tree use and CI.
  """

  use Mix.Task

  @switches [
    strict: :boolean,
    write: :boolean,
    out_dir: :string,
    batch_size: :integer,
    settle_ms: :integer,
    module: :string
  ]

  @impl Mix.Task
  def run(argv) do
    Mix.Task.run("app.start")

    {opts, rest, _invalid} = OptionParser.parse(argv, switches: @switches)

    case rest do
      ["verify", mod | _] ->
        mod
        |> mod_atom()
        |> Hotpatch.verify(strict: Keyword.get(opts, :strict, true))
        |> Hotpatch.Report.render()
        |> Mix.shell().info()

      ["gate", mod | _] ->
        gate(mod_atom(mod))

      ["rewrite", mod, path | _] ->
        rewrite(mod_atom(mod), path, opts)

      ["migrate", mod | _] ->
        migrate(mod_atom(mod), opts)

      _ ->
        Mix.shell().error("""
        usage:
          mix hotpatch verify  MODULE
          mix hotpatch gate    MODULE
          mix hotpatch rewrite MODULE PATH [--write] [--out-dir DIR]
          mix hotpatch migrate MODULE [--batch-size N] [--settle-ms N]
        """)
    end
  end

  defp mod_atom(str) do
    str |> String.split(".") |> Enum.map(&String.to_atom/1) |> Module.concat()
  end

  defp gate(mod) do
    case Hotpatch.Migrate.preload_check(mod) do
      :safe_to_load ->
        Mix.shell().info("#{inspect(mod)}: safe to load a new version")
        :ok

      {:unsafe, holders} ->
        Mix.shell().error("""
        #{inspect(mod)}: UNSAFE to load a new version.

        #{length(holders)} process(es) still hold old code. Loading now would purge
        the old version and kill them, dropping their queued messages.

        Run `mix hotpatch verify #{inspect(mod)}` for the full list.
        """)

        exit({:shutdown, 1})
    end
  end

  defp rewrite(mod, path, opts) do
    opts =
      opts
      |> Keyword.take([:verify, :write, :out_dir])
      |> Keyword.put_new(:verify, true)

    case Hotpatch.Rewrite.rewrite(mod, path, opts) do
      %{status: :noop, message: msg} ->
        Mix.shell().info("no change needed: #{msg}")

      %{status: :ok} = r ->
        Mix.shell().info("rewrote #{length(r.changes)} call site(s) in #{path}")

        Enum.each(r.patch, fn %{line: n, before: b, after: a} ->
          Mix.shell().info("  line #{n}:\n  - #{b}\n  + #{a}")
        end)

        case r[:verify] do
          %{ok: true} -> Mix.shell().info("verified: loop is now fully qualified")
          %{ok: false} = v -> Mix.shell().error("verify FAILED: #{inspect(v)}")
          _ -> :ok
        end

        if r[:written_to], do: Mix.shell().info("wrote #{r.written_to}")

      other ->
        Mix.shell().error("rewrite failed: #{inspect(other)}")
    end
  end

  defp migrate(mod, opts) do
    mopts =
      opts
      |> Keyword.take([:batch_size, :settle_ms])
      |> Keyword.put_new(:batch_size, 100)

    r = Hotpatch.Migrate.migrate(mod, mopts)

    Mix.shell().info("""
    migrated:      #{r.migrated}
    still holding: #{length(r.still_holding)}
    stopped early: #{inspect(r.stopped_early)}
    purge:         #{inspect(r.purged)}
    """)

    if r.still_holding != [] do
      Mix.shell().info("""
      #{length(r.still_holding)} process(es) could not be nudged. These are the
      "stuck" sessions: a loop with no receive timeout that predates the
      rewrite. They must be recycled (reconnect / replace-and-handover); no
      code load will migrate them.
      """)
    end

    r
  end
end
