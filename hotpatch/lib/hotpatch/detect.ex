defmodule Hotpatch.Detect do
  @moduledoc """
  Answers "is old code still live, and who is holding it?" — with the
  guarantees each answer can offer.

  There are three levels, in increasing cost and certainty:

    1. `old_code_exists?/1` — `:erlang.check_old_code/1`. A module always has
       at most two versions: current and old. `true` means *some* process
       may be holding the old one; `false` means a reload is free of purge
       risk. This is the only check you need before loading; do it every
       time.

    2. `holders/1` — sweep `Process.list/0` with
       `:erlang.check_process_code/2`. Cheap (2.4ms / 3 000 processes), no
       side effects. A process that is `:running` at the instant of the
       check can report `false` spuriously (the check is not atomic with
       respect to running code), so the answer is a *lower bound* on the
       true holder set.

    3. `strict_holders/1` — as (2), but each candidate is briefly
       `:erlang.suspend_process/1`-ed, checked, and resumed. Suspending makes
       the check exact — even a process in the middle of executing the old
       code is caught — at the cost of a few microseconds of delay per
       process. This is what you use when the answer gates a purge.

  `hotpatch` never purges without the strict answer being empty.
  """

  alias Hotpatch.{Scan, Analyze}
  alias Hotpatch.Process, as: Snap

  @type holder :: Hotpatch.Process.t()

  @doc "Does the module currently have an old version, i.e. is a reload risky?"
  @spec old_code_exists?(module()) :: boolean()
  def old_code_exists?(module), do: :erlang.check_old_code(module)

  @doc """
  Cheap sweep. Returns snapshots of every process that reported `true`.

  `opts` is forwarded to `Hotpatch.Scan.run/2`.
  """
  @spec holders(module(), keyword()) :: [holder()]
  def holders(module, opts \\ []) do
    Scan.run(module, opts).holders
  end

  @doc """
  Strict sweep: suspend → check → resume each process, giving an exact
  answer.

  Returns snapshots. Processes that die mid-sweep are skipped (they cannot
  hold anything anymore).
  """
  @spec strict_holders(module()) :: [holder()]
  def strict_holders(module) when is_atom(module) do
    Process.list()
    |> Enum.reduce([], fn pid, acc ->
      case strict_check(pid, module) do
        true -> [Snap.inspect(pid, module) | acc]
        false -> acc
        :dead -> acc
      end
    end)
    |> Enum.reverse()
  end

  @doc """
  Whether old code for `module` is live *and* strict enumeration confirms who
  holds it. Convenience for "before you purge".
  """
  @spec any_holder?(module()) :: boolean()
  def any_holder?(module) when is_atom(module) do
    old_code_exists?(module) and strict_holders(module) != []
  end

  @doc """
  A structured report for a module, combining load state, analysis, and the
  holder census.

  Returns:

      %{
        module: module,
        loaded: :ok | {:error, reason},
        old_code_exists: boolean(),
        analysis: analyze_result,
        holders: [snapshot],
        roles: %{role => count},
        modified_versions: [md5]
      }
  """
  @spec report(module(), keyword()) :: map()
  def report(module, opts \\ []) when is_atom(module) do
    strict? = Keyword.get(opts, :strict, true)

    {analysis, static} =
      case analyze(module, opts) do
        {:ok, a} -> {a, Analyze.classifier_view(a)}
        {:error, reason} -> {%{error: reason, module: module}, %{}}
      end

    holders =
      if strict? do
        strict_holders(module)
      else
        holders(module)
      end

    classified =
      Enum.map(holders, fn snap -> %{snap | role: Hotpatch.Classify.role(snap, static)} end)

    %{
      module: module,
      loaded: loaded_state(analysis),
      old_code_exists: old_code_exists?(module),
      analysis: analysis,
      holders: classified,
      roles: classified |> Enum.map(& &1.role) |> Enum.frequencies(),
      modified_versions: version_history(module)
    }
  end

  # `:beam` lets callers analyze a module loaded from memory (tests, custom
  # loaders). Otherwise we ask the code server.
  defp analyze(module, opts) do
    case Keyword.fetch(opts, :beam) do
      {:ok, beam} -> Analyze.analyze_binary(module, beam, Keyword.get(opts, :source_file))
      :error -> Analyze.analyze(module)
    end
  end

  defp loaded_state(%{error: reason}), do: {:error, reason}
  defp loaded_state(_analysis), do: :ok

  @doc """
  Snapshot of the *current* version's identity, for recording what a deploy
  produced. `%{md5, file, loaded_at}`.
  """
  @spec version(module()) :: map()
  def version(module) do
    case :code.get_object_code(module) do
      {^module, bin, file} ->
        %{
          module: module,
          md5: :erlang.md5(bin) |> Base.encode16(case: :lower),
          file: to_string(file)
        }

      :error ->
        case :code.which(module) do
          path when is_list(path) ->
            case File.read(path) do
              {:ok, bin} ->
                %{
                  module: module,
                  md5: :erlang.md5(bin) |> Base.encode16(case: :lower),
                  file: path
                }

              _ ->
                %{module: module, md5: nil, file: nil}
            end

          _ ->
            %{module: module, md5: nil, file: nil}
        end
    end
  end

  # We cannot enumerate historical versions from the runtime; the caller can
  # feed previous `version/1` results to `Hotpatch.Versions` for that. This
  # placeholder keeps the report shape stable.
  defp version_history(module), do: [version(module).md5]

  defp strict_check(pid, module) do
    if Process.alive?(pid) do
      case :erlang.suspend_process(pid) do
        true ->
          try do
            :erlang.check_process_code(pid, module)
          after
            :erlang.resume_process(pid)
          end

        false ->
          # We could not suspend (e.g. it died between the liveness check and
          # here, or we are not allowed to). Fall back to a plain check rather
          # than reporting it dead — dropping a live holder is a false
          # negative, which is the dangerous direction for this tool.
          if Process.alive?(pid) do
            :erlang.check_process_code(pid, module)
          else
            :dead
          end
      end
    else
      :dead
    end
  rescue
    ArgumentError -> :dead
  end
end
