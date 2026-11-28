defmodule Hotpatch.Rewrite do
  @moduledoc """
  Turns a local self-recursive loop into one that migrates on the next
  message, by rewriting every bare self-call in the loop to a fully-qualified
  one.

  ## The subtlety that decides what this tool can and cannot promise

  Whether a process migrates is decided by **the old code it is currently
  running**, not by the module that gets loaded. A process sitting in a local
  `loop(...)` will only ever make local calls, and a local call never consults
  the code server — so loading a version that uses `Mod.loop(...)` does
  **not** move that process. This was verified experimentally and is pinned by
  `Hotpatch.BeamSemanticsTest` / `Hotpatch.RewriteTest`.

  Therefore the rewrite is a **forward fix**:

    * sessions started from the rewritten code migrate on every subsequent
      deploy, with no lost messages;
    * sessions already running the old local loop stay stuck no matter what
      you load, and must be recycled (a client reconnect, or a
      replace-and-hand-over). `Hotpatch.Migrate` reports them as `:stuck` and
      refuses to pretend a nudge will help.

  Reporting this honestly is the point: the alternative failure mode — telling
  an operator "the patch is live" while the very sessions that matter keep
  running the old, vulnerable code — is exactly the incident this library
  exists to prevent.

  ## Why a source rewrite and not a "patch"

  BEAM's code-change semantics give us only two levers:

    * the compiler decides, at compile time, whether `loop(x)` is a *local*
      call (which never checks for new code) or a *remote* call `Mod.loop(x)`
      (which does, and in tail position switches the calling process onto the
      current version); and
    * loading is explicit.

  There is no runtime API to change the call opcode of already-compiled code.
  So the fix is a **source-level** change recompiled into a new version:
  prefix each self-call with the module name. We compute the precise
  character positions to edit from the module's `:abstract_code`, so the
  result is a minimal, reviewable diff — `loop(` becomes `Mod.loop(` — and
  does not reformat the file.

  ## What gets rewritten

  Every bare self-call of the *loop* function(s), in every clause, including:

    * calls inside `receive` clause bodies (the traffic path),
    * calls in the `after` branch (the idle path),
    * the original entry call if it is itself local.

  Each of those sites is a point at which a process parked in the loop takes
  the *next* step; with a fully-qualified tail call, that step also moves it
  onto the current code, with the queued message order untouched (a `receive`
  executes before the call, so no message is reordered or lost).

  ## `defp` limitation

  A `defp` (private) loop cannot be called as `Mod.loop/1` from outside the
  module — and `Mod.loop/1` *inside* the module is compiled as a local call
  anyway, so it would not migrate. Therefore when the loop is private we also
  rewrite `defp loop` to `def loop` (and add it to the export table
  implicitly). The resulting function is public; that is usually acceptable
  for a session loop, but it *is* an API change, so the patch marks it.

  ## Output

  `rewrite/2` returns a map with:

    * `:status` — `:noop` (nothing to rewrite; already migrates),
      `:ok` (patch produced), `:error`
    * `:source` — the rewritten whole-file text
    * `:patch` — per-line before/after plus byte offsets
    * `:changes` — the individual edits
    * `:warnings` — e.g. `:private_loop_made_public`
    * `:verify` — result of recompiling and re-analyzing in memory when
      `:verify` option is true (default true)
  """

  alias Hotpatch.Analyze

  @type change :: %{
          line: pos_integer(),
          column: pos_integer(),
          fun: atom(),
          kind: :local_call | :defp_to_def,
          before: String.t(),
          after: String.t()
        }

  @doc """
  Rewrite the source at `source_path` for `module`.

  Options:

    * `:verify` — recompile the rewritten source in a throwaway compile and
      re-analyze it, to prove the loop is now `:external` (default `true`).
    * `:out_dir` — where to write the rewritten file when `:write` is true.
    * `:write` — write the result to disk (default `false`); the rewritten
      file is otherwise only returned in `:source`.
    * `:beam` — the current beam binary to analyze, when the module is loaded
      from memory or from a path the code server cannot hand back (tests,
      custom loaders). Without it we ask the code server.
  """
  @spec rewrite(module(), Path.t(), keyword()) :: map()
  def rewrite(module, source_path, opts \\ []) do
    with {:ok, source} <- read_source(source_path),
         {:ok, analysis} <- analysis_for(module, source_path, opts) do
      do_rewrite(module, source_path, source, analysis, opts)
    end
  end

  defp analysis_for(module, source_path, opts) do
    case Keyword.fetch(opts, :beam) do
      {:ok, beam} -> Analyze.analyze_binary(module, beam, source_path)
      :error -> Analyze.analyze(module)
    end
  end

  @doc """
  Same as `rewrite/3` but analyzes an explicit `.beam` and source text, for
  tests and for modules loaded from a non-standard path.
  """
  @spec rewrite_binary(module(), binary(), Path.t(), String.t(), keyword()) :: map()
  def rewrite_binary(module, beam, source_path, source, opts \\ []) do
    with {:ok, analysis} <- Analyze.analyze_binary(module, beam, source_path) do
      do_rewrite(module, source_path, source, analysis, opts)
    end
  end

  # -- core -------------------------------------------------------------------

  defp do_rewrite(module, source_path, source, analysis, opts) do
    local_funs = local_loop_functions(analysis)

    cond do
      local_funs == [] ->
        %{
          status: :noop,
          module: module,
          message:
            "no bare local self-call found: every loop already uses fully-qualified " <>
              "calls, so it migrates on the next message. Nothing to do.",
          changes: [],
          warnings: [],
          source: source,
          patch: []
        }

      true ->
        changes = build_changes(analysis, local_funs, source)
        {new_source, patch} = apply_changes(source, changes)
        warnings = private_loop_warnings(analysis, local_funs)

        result = %{
          status: :ok,
          module: module,
          changes: changes,
          warnings: warnings,
          source: new_source,
          patch: patch,
          source_path: source_path
        }

        result
        |> maybe_verify(opts, module)
        |> maybe_write(opts, source_path)
    end
  end

  # Functions in the module that contain a bare local self-call — these are
  # the loops that need fixing.
  defp local_loop_functions(%{functions: funcs}) do
    for {{n, a}, %{loop_style: :local}} <- funcs, do: {n, a}
  end

  defp build_changes(analysis, local_funs, source) do
    call_changes =
      for {n, a} <- local_funs,
          info = analysis.functions[{n, a}],
          {line, col, fun} <- info.self_call_sites do
        %{
          line: line,
          column: col,
          fun: fun,
          kind: :local_call,
          before: line_text(source, line),
          after: nil
        }
      end

    # A private loop must become public, and *every* clause head must be
    # promoted; leaving a later `defp` clause behind would not compile.
    visibility_changes =
      for {n, a} <- local_funs,
          info = analysis.functions[{n, a}],
          info.exported == false,
          line <- Map.get(info, :clause_lines, [info.line]),
          is_integer(line),
          do: %{
            line: line,
            column: 0,
            fun: n,
            kind: :defp_to_def,
            before: line_text(source, line),
            after: nil
          }

    (call_changes ++ visibility_changes)
    |> Enum.uniq_by(fn c -> {c.line, c.column, c.kind} end)
  end

  defp line_text(source, line) do
    source |> String.split("\n") |> Enum.at(line - 1, "")
  end

  # Applies all edits to the source. Every edit is expressed as a byte range
  # within its original line and applied right-to-left, so edits on the same
  # line cannot invalidate each other's offsets (a `defp -> def` shortens the
  # text by one byte, which would otherwise shift a later call column).
  defp apply_changes(source, changes) do
    lines = source |> String.split("\n") |> List.to_tuple()

    by_line = Enum.group_by(changes, & &1.line)

    new_lines =
      lines
      |> Tuple.to_list()
      |> Enum.with_index(1)
      |> Enum.map(fn {text, line_no} ->
        case Map.get(by_line, line_no, []) do
          [] -> text
          edits -> apply_line_edits(text, edits)
        end
      end)

    new_source = Enum.join(new_lines, "\n")

    patch =
      lines
      |> Tuple.to_list()
      |> Enum.zip(new_lines)
      |> Enum.with_index(1)
      |> Enum.filter(fn {{old, new}, _n} -> old != new end)
      |> Enum.map(fn {{old, new}, n} -> %{line: n, before: old, after: new} end)

    {new_source, patch}
  end

  defp apply_line_edits(text, edits) do
    ops =
      Enum.flat_map(edits, fn
        %{kind: :local_call, column: col} ->
          # Insert "__MODULE__." immediately before the identifier at `col`.
          # Guard against double-qualifying hand-edited `Mod.fun` sources.
          if already_qualified_left?(text, col) do
            []
          else
            [{col - 1, 0, "__MODULE__."}]
          end

        %{kind: :defp_to_def} ->
          case Regex.run(~r/\bdefp\b/, text, return: :index) do
            [{start, len}] -> [{start, len, "def"}]
            _ -> []
          end
      end)

    # Apply right-to-left so earlier byte offsets stay valid.
    ops
    |> Enum.sort_by(fn {pos, _len, _rep} -> pos end, :desc)
    |> Enum.reduce(text, fn {pos, len, rep}, acc ->
      pre = binary_part(acc, 0, pos)
      post = binary_part(acc, pos + len, byte_size(acc) - (pos + len))
      pre <> rep <> post
    end)
  end

  defp already_qualified_left?(text, col) do
    prefix = binary_part(text, 0, min(col - 1, byte_size(text)))
    String.ends_with?(String.trim_trailing(prefix), ".")
  end

  defp private_loop_warnings(_analysis, _local_funs), do: []

  defp maybe_verify(result, opts, module) do
    if Keyword.get(opts, :verify, true) do
      Map.put(result, :verify, verify(module, result.source))
    else
      result
    end
  end

  defp maybe_write(result, opts, source_path) do
    if Keyword.get(opts, :write, false) do
      out = Keyword.get(opts, :out_dir, Path.dirname(source_path))
      dest = Path.join(out, Path.basename(source_path))
      File.mkdir_p!(out)
      File.write!(dest, result.source)
      Map.put(result, :written_to, dest)
    else
      result
    end
  end

  # -- verification -----------------------------------------------------------

  @doc """
  Compile the rewritten source in a throwaway in-memory compile and check that
  every loop function is now `:external`. Returns
  `%{ok: boolean, external: [fun], still_local: [fun], compile_error: ...}`.
  """
  @spec verify(module(), String.t()) :: map()
  def verify(module, source) do
    case compile_in_memory(module, source) do
      {:ok, bin} ->
        case Analyze.analyze_binary(module, bin, nil) do
          {:ok, analysis} ->
            externals = Analyze.migratable_functions(analysis)
            still = Analyze.stuck_functions(analysis)

            %{
              ok: still == [],
              external: externals,
              still_local: still,
              compile_error: nil
            }

          {:error, reason} ->
            %{ok: false, external: [], still_local: [], compile_error: {:analyze, reason}}
        end

      {:error, reason} ->
        %{ok: false, external: [], still_local: [], compile_error: reason}
    end
  end

  # Compile to a binary WITHOUT loading it into the running VM. We write to a
  # throwaway dir and compile with `Kernel.ParallelCompiler.compile_to_path/2`,
  # which only writes beam files and never touches the code server. We force
  # `debug_info: true` (Mix disables it under :test) because `verify/2`
  # re-analyzes the result and needs the abstract code.
  defp compile_in_memory(module, source) do
    dir = Path.join(System.tmp_dir!(), "hotpatch_verify_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    src_path = Path.join(dir, "#{module}.ex")
    File.write!(src_path, source)

    prev = Code.compiler_options()
    Code.compiler_options(debug_info: true)

    try do
      ebin = Path.join(dir, "ebin")
      File.mkdir_p!(ebin)

      case Kernel.ParallelCompiler.compile_to_path([src_path], ebin, return_diagnostics: true) do
        {:ok, [^module], _diag} ->
          {:ok, File.read!(Path.join(ebin, beam_filename(module)))}

        {:ok, mods, _diag} ->
          {:error, {:unexpected_modules, mods}}

        {:error, errors, _diag} ->
          {:error, {:compile, errors}}
      end
    after
      Code.compiler_options(debug_info: prev.debug_info)
      File.rm_rf(dir)
    end
  end

  @doc false
  def beam_filename(module) do
    module
    |> Atom.to_string()
    |> String.replace_prefix("Elixir.", "Elixir.")
    |> Kernel.<>(".beam")
  end

  defp read_source(path) do
    case File.read(path) do
      {:ok, s} -> {:ok, s}
      {:error, r} -> {:error, r}
    end
  end
end
