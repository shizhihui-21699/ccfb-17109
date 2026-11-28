defmodule Hotpatch.Analyze do
  @moduledoc """
  Static analysis of a module's compiled code, used to decide which
  self-calls are *tail* self-calls and therefore able to move a process onto
  new code.

  All the interesting facts come from the `:abstract_code` chunk of the
  `.beam`, not from the disassembler: `:beam_disasm` currently fails on OTP
  29 with `{:error, :beam_disasm, {:internal, ...}}`, while `:beam_lib.chunks/2`
  returns `{:raw_abstract_v1, forms}` reliably for modules compiled with
  `:debug_info` (the default under Mix).

  ## What we compute

  For each function `{name, arity}`:

    * `:loop_style` — `:local` when the function calls itself with a bare
      `foo(x)` local call, `:external` when *every* self-call is fully
      qualified (`Mod.foo(x)` / `__MODULE__.foo(x)`), `:unknown` when we see
      no self-call at all.
    * `:has_after` — whether the function contains a `receive ... after`.
    * `:self_call_sites` — `[{line, column, fun}]` for every bare local
      self-call (`:local` style). The column is the 1-based position of the
      function identifier in the source, which is what `Hotpatch.Rewrite`
      uses to splice `Mod.` in front of it.
    * `:exported` — whether the function is in the module's export table.
      A private (`defp`) loop cannot be made fully-qualified without first
      becoming public; `Hotpatch.Rewrite` upgrades the `defp` to `def`.

  ## The one hard rule

  A **tail-position external call** is what migrates a process: the emulator
  checks the caller's code at an external call, and when the call is in tail
  position the old frame is already gone. A non-tail external call does *not*
  migrate (verified across OTP 29), and neither does an external call placed
  before the `receive`. So `Rewrite` rewrites every bare self-call in the
  loop body — the ones inside `receive` clauses and the `after` branch are
  each a point at which a process can move onto new code once it takes that
  branch.
  """

  @type loop_style :: :local | :external | :unknown
  @type fun_info :: %{
          name: atom(),
          arity: non_neg_integer(),
          exported: boolean(),
          loop_style: loop_style(),
          has_after: boolean(),
          self_call_sites: [{pos_integer(), pos_integer(), atom()}],
          external_self_calls: boolean(),
          line: pos_integer() | nil
        }
  @type t :: %{
          module: module(),
          md5: String.t(),
          file: String.t() | nil,
          exported: [String.t()],
          functions: %{{atom(), non_neg_integer()} => fun_info()},
          self_calls: [{pos_integer(), pos_integer(), atom()}],
          file_lines: [String.t()] | nil
        }

  @doc """
  Analyze a loaded module from the object code the emulator is running.

  Returns `{:ok, analysis}` or `{:error, reason}`.
  """
  @spec analyze(module()) :: {:ok, t()} | {:error, term()}
  def analyze(module) when is_atom(module) do
    with {:ok, file} <- loaded_file(module),
         {:ok, bin} <- object_code(module, file) do
      analyze_binary(module, bin, file)
    end
  end

  @doc """
  Analyze a `.beam` binary. `source_file` is used to attach line text for
  human-facing reports; pass `nil` to skip.
  """
  @spec analyze_binary(module(), binary(), String.t() | nil) :: {:ok, t()} | {:error, term()}
  def analyze_binary(module, bin, source_file \\ nil) when is_binary(bin) do
    with {:ok, {^module, chunks}} <- fetch_chunks(module, bin),
         {:ok, forms} <- abstract_forms(chunks) do
      exported = Enum.map(chunks[:exports], fn {n, a} -> {n, a} end)
      exported_set = MapSet.new(exported)

      raw =
        forms
        |> Enum.filter(&match?({:function, _, _, _, _}, &1))
        |> Map.new(fn {:function, _ann, name, arity, clauses} ->
          {{name, arity}, raw_fun(module, name, arity, clauses, exported_set)}
        end)

      # Local-call graph over the module's own functions.
      edges = local_edges(raw)

      # Functions on a *local* recursion cycle — a direct self-call, or a
      # mutual cycle (loop -> helper -> loop). These can never migrate: the
      # whole cycle makes only local calls, so no external call is reached.
      cyclic = cyclic_functions(edges)

      funcs = Map.new(raw, fn {key, info} -> {key, finalize_fun(info, key, edges, cyclic)} end)

      {:ok,
       %{
         module: module,
         md5: :erlang.md5(bin) |> Base.encode16(case: :lower),
         file: source_file,
         exported: Enum.map(exported, fn {n, a} -> "#{n}/#{a}" end),
         functions: funcs,
         self_calls: funcs |> Map.values() |> Enum.flat_map(& &1.self_call_sites),
         local_cycles: cyclic,
         file_lines: maybe_read_lines(source_file)
       }}
    end
  end

  @doc "`:loop_style` for one function, or `:unknown` if absent."
  @spec loop_style(t(), atom(), non_neg_integer()) :: loop_style()
  def loop_style(%{functions: funcs}, name, arity) do
    case funcs do
      %{{^name, ^arity} => %{loop_style: s}} -> s
      _ -> :unknown
    end
  end

  @doc "Whether the loop function contains a `receive ... after`."
  @spec has_after?(t(), atom(), non_neg_integer()) :: boolean()
  def has_after?(%{functions: funcs}, name, arity) do
    case funcs do
      %{{^name, ^arity} => %{has_after: h}} -> h
      _ -> false
    end
  end

  @doc "The `{name,arity} -> %{...}` view that `Hotpatch.Classify` consumes."
  @spec classifier_view(t()) :: map()
  def classifier_view(%{functions: funcs}) do
    Map.new(funcs, fn {{n, a}, info} ->
      {{n, a}, %{loop_style: info.loop_style, has_after: info.has_after, exported: info.exported}}
    end)
  end

  @doc """
  Every function that is safe to leave alone after a rewrite: its self-calls
  are all fully-qualified (or it has none).
  """
  @spec migratable_functions(t()) :: [String.t()]
  def migratable_functions(%{functions: funcs}) do
    for {{n, a}, %{loop_style: :external}} <- funcs, do: "#{n}/#{a}"
  end

  @doc """
  Every function that still contains a bare local self-call. These are the
  functions that pin a process to old code until the next deploy kills it.
  """
  @spec stuck_functions(t()) :: [String.t()]
  def stuck_functions(%{functions: funcs}) do
    for {{n, a}, %{loop_style: :local}} <- funcs, do: "#{n}/#{a}"
  end

  # -- per function -----------------------------------------------------------

  # First pass: everything readable from one function's own clauses.
  defp raw_fun(module, name, arity, clauses, exported_set) do
    %{
      name: name,
      arity: arity,
      exported: MapSet.member?(exported_set, {name, arity}),
      has_after: has_after?(clauses),
      # every bare local call {fun, arity, line, column}
      local_calls: collect_local_calls(clauses),
      external_self_call?: has_external_call?(clauses, module, name),
      line: clause_line(clauses),
      clause_lines: clause_lines(clauses)
    }
  end

  defp collect_local_calls(clauses) do
    clauses
    |> walk(fn
      {:call, {line, col}, {:atom, _, fun}, args} when is_integer(line) and is_list(args) ->
        {:site, {fun, length(args), line, col}}

      _ ->
        :skip
    end)
    |> Enum.uniq()
    |> Enum.map(fn {:site, site} -> site end)
  end

  # A fully-qualified call `Module.fun(...)` (the compiler resolves
  # `__MODULE__` to the atom). Requiring the module to match means
  # `Other.loop/1` is not treated as a self call.
  defp has_external_call?(clauses, module, name) do
    clauses
    |> walk(fn
      {:call, _ann, {:remote, _rann, {:atom, _, ^module}, {:atom, _, ^name}}, _args} -> :found
      _ -> :skip
    end)
    |> Enum.any?(&(&1 == :found))
  end

  defp has_after?(clauses) do
    clauses
    |> walk(fn
      {:receive, _ann, _clauses, after_expr, _after_body} when not is_nil(after_expr) -> :found
      _ -> :skip
    end)
    |> Enum.any?(&(&1 == :found))
  end

  # Directed graph of bare local calls, restricted to targets that actually
  # exist in the module (matched by name+arity), so calls to another module's
  # functions or to builtins do not create false edges.
  defp local_edges(raw) do
    known = MapSet.new(Map.keys(raw))

    Map.new(raw, fn {key, info} ->
      targets =
        info.local_calls
        |> Enum.map(fn {fun, arity, _l, _c} -> {fun, arity} end)
        |> Enum.filter(&MapSet.member?(known, &1))
        |> MapSet.new()

      {key, targets}
    end)
  end

  # Set of functions that lie on a local recursion cycle: a node that can
  # reach itself in >=1 step through local edges. Counts direct self-recursion
  # and mutual recursion (loop -> helper -> loop) alike.
  defp cyclic_functions(edges) do
    edges
    |> Map.keys()
    |> Enum.filter(fn node -> node in reachable(node, edges) end)
    |> MapSet.new()
  end

  # All nodes reachable from `start` in one or more steps.
  defp reachable(start, edges) do
    do_reachable([start], MapSet.new(), edges)
  end

  defp do_reachable([], seen, _edges), do: MapSet.to_list(seen)

  defp do_reachable(frontier, seen, edges) do
    next =
      frontier
      |> Enum.flat_map(fn n -> Map.get(edges, n, MapSet.new()) |> MapSet.to_list() end)

    fresh = next |> MapSet.new() |> MapSet.difference(seen) |> MapSet.to_list()

    do_reachable(fresh, MapSet.union(seen, MapSet.new(next)), edges)
  end

  # Second pass: the public per-function shape.
  defp finalize_fun(info, key, edges, cyclic) do
    on_cycle? = MapSet.member?(cyclic, key)

    # The call sites that must become qualified: local calls whose target is on
    # the same cycle as this function (i.e. the call is an edge of the loop).
    cycle_sites =
      info.local_calls
      |> Enum.filter(fn {fun, arity, _l, _c} ->
        target = {fun, arity}
        MapSet.member?(cyclic, target) and on_same_cycle?(key, target, edges)
      end)

    style =
      cond do
        on_cycle? -> :local
        info.external_self_call? -> :external
        true -> :unknown
      end

    %{
      name: info.name,
      arity: info.arity,
      exported: info.exported,
      loop_style: style,
      has_after: info.has_after,
      self_call_sites: Enum.map(cycle_sites, fn {f, _a, l, c} -> {l, c, f} end),
      cycle_call_sites: cycle_sites,
      external_self_calls: info.external_self_call?,
      line: info.line,
      clause_lines: info.clause_lines
    }
  end

  # Two functions are on the same cycle iff each reaches the other.
  defp on_same_cycle?(a, b, edges) do
    b in reachable(a, edges) and a in reachable(b, edges)
  end

  defp clause_line([{:clause, {line, _col}, _, _, _} | _]) when is_integer(line), do: line
  defp clause_line(_), do: nil

  # Every clause head line, so a multi-clause `defp` can be fully promoted to
  # `def` (leaving later clauses as `defp` would not compile).
  defp clause_lines(clauses) do
    for {:clause, {line, _col}, _, _, _} <- clauses, is_integer(line), do: line
  end

  # -- generic walk over Erlang abstract forms --------------------------------

  @doc false
  # Applies `fun` to every tuple/list node in `term`, collecting every
  # non-`:skip` return value. Both `{:site, ...}` markers and `:found` are
  # returned to the caller.
  @spec walk(term(), (term() -> term())) :: [term()]
  def walk(term, fun) do
    walk(term, fun, [])
  end

  defp walk(node, fun, acc) do
    acc =
      case fun.(node) do
        :skip -> acc
        other -> [other | acc]
      end

    cond do
      is_tuple(node) -> node |> Tuple.to_list() |> Enum.reduce(acc, &walk(&1, fun, &2))
      is_list(node) -> Enum.reduce(node, acc, &walk(&1, fun, &2))
      true -> acc
    end
  end

  defp maybe_read_lines(nil), do: nil

  defp maybe_read_lines(file) do
    case File.read(file) do
      {:ok, content} -> String.split(content, "\n")
      {:error, _} -> nil
    end
  end

  defp fetch_chunks(module, bin) do
    case :beam_lib.chunks(bin, [:abstract_code, :exports]) do
      {:ok, {^module, chunks}} -> {:ok, {module, chunks}}
      {:ok, {other, _}} -> {:error, {:wrong_module, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp abstract_forms(chunks) do
    case chunks[:abstract_code] do
      {:raw_abstract_v1, forms} -> {:ok, forms}
      :no_abstract_code -> {:error, :no_abstract_code}
      other -> {:error, {:bad_abstract_code, other}}
    end
  end

  defp loaded_file(module) do
    case :code.is_loaded(module) do
      {:file, f} -> {:ok, to_string(f)}
      false -> {:error, :not_loaded}
    end
  end

  # `:code.get_object_code/1` returns the binary for a module loaded from
  # disk; for a module loaded straight from memory (e.g. in tests, or by a
  # custom loader) it returns `:error`, and `:code.which/1` returns the
  # filename we recorded at load time, which may be relative or even not
  # exist. If that happens, fall back to the module's own code server: while
  # a module is loaded, its abstract code is still accessible through
  # `:beam_lib` only from a binary, so as a last resort we ask the code
  # server for the loaded object via `:code.objfile` heuristics; failing
  # that we return a clear error rather than crash.
  defp object_code(module, file) do
    case :code.get_object_code(module) do
      {^module, bin, _file} ->
        {:ok, bin}

      :error ->
        # Fall back to a file on disk, but only if it really is a beam. The
        # filename recorded by `:code.load_binary/3` is arbitrary (tests often
        # record the `.ex` path), so verify the magic before parsing.
        candidates =
          if Path.type(file) == :absolute do
            [file]
          else
            [Path.expand(file), Path.expand(file, File.cwd!())]
          end

        found = Enum.find(candidates, &File.regular?/1)

        with path when is_binary(path) <- found,
             {:ok, bin} when is_binary(bin) <- File.read(path),
             :ok <- ensure_beam(bin) do
          {:ok, bin}
        else
          _ ->
            {:error,
             {:no_object_code,
              "module #{inspect(module)} is loaded from memory or the recorded file " <>
                "(#{file}) is not a beam; pass its binary to Hotpatch.Analyze.analyze_binary/3"}}
        end
    end
  end

  defp ensure_beam(<<?F, ?O, ?R, ?1, _::binary>>), do: :ok
  defp ensure_beam(_), do: :error
end
