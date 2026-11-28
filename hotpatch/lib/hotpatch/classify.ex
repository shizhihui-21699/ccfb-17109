defmodule Hotpatch.Classify do
  @moduledoc """
  Best-effort classification of *why* a process holds old code.

  This drives the choice of migration strategy. The categories, easiest to
  hardest:

    * `:gen_server` / `:gen_statem` / `:supervisor` — a `:gen_*` process whose
      callback module is the patched module. In practice these do **not**
      hold old code: the receive loop belongs to `:gen_server`, not to the
      callback module, and callback functions are short-lived external calls
      from `:gen_server`. If one is reported anyway (e.g. a callback passed
      as a `fun`), the `:gen_*` machinery migrates it on the next event and a
      `send` nudge is usually enough. **Never `:code.purge/1` these.**

    * `:idle_loop` — a plain loop with a `receive ... after` timeout, parked
      directly in one of the module's functions. It re-runs on its own within
      one `after` interval and, once the loop's self-call is fully qualified,
      migrates without help. Until then it is still a holder and must not be
      purged.

    * `:stuck` — a plain loop parked in `receive` with **no `after`** on the
      current frame and an empty queue. Nothing wakes it but real traffic,
      which may never come. This is the problem statement's hard case. It
      needs either an external tail-call rewrite or a probe.

    * `:foreign_loop` — parked directly in a function of the patched module,
      but we see no evidence it is a loop we can migrate (no self-call).
      Treat as `:stuck` for safety.

    * `:fun_holder` — the process does not call into the module; it holds an
      anonymous `fun` created there (a callback, a `Task`, a `:proc_lib`
      closure). Migratable only by rewriting the fun's creation site.

    * `:unknown` — no frame from the module and no attributable fun.

  Classification is deliberately conservative: when two readings are
  possible we pick the one that says "harder to migrate", because
  mis-classifying a `:stuck` process as migratable gets it killed on the
  next deploy.
  """

  alias Hotpatch.Process, as: Snap

  @type role ::
          :gen_server
          | :gen_statem
          | :supervisor
          | :idle_loop
          | :stuck
          | :foreign_loop
          | :fun_holder
          | :unknown

  @gen_modules [:gen_server, :gen_statem, :supervisor, :gen_event, :gen, :proc_lib]

  @doc """
  Classify one snapshot.

  `static` is the map from `Hotpatch.Analyze.classifier_view/1`, keyed by
  `{fun, arity}`. Pass `%{}` when unavailable; every loop then classifies as
  `:stuck`, the conservative reading.
  """
  @spec role(Snap.t(), map()) :: role()
  def role(%Snap{} = snap, static \\ %{}) do
    cond do
      not snap.holds_old_code -> :unknown
      gen = gen_role(snap) -> gen
      fun_holder?(snap) -> :fun_holder
      parked_in_module?(snap) -> loop_role(snap, static)
      true -> :unknown
    end
  end

  # An anonymous fun compiled by the module has a synthesised name like
  # `:"-make/0-fun-0-"`. The process is not parked in a module function, so it
  # cannot be nudged through a loop; it can only be fixed at the fun's
  # creation site. Treat it as an unmigratable holder (conservative).
  defp fun_holder?(%Snap{module: m, current_function: {m, fun, _a}}) when is_atom(fun) do
    fun
    |> Atom.to_string()
    |> String.starts_with?("-")
  end

  defp fun_holder?(_), do: false

  defp gen_role(%Snap{current_function: {mod, _fun, _arity}}) when mod in @gen_modules,
    do: :gen_server

  defp gen_role(_), do: nil

  defp parked_in_module?(%Snap{module: m, current_function: {m, _fun, _arity}}), do: true
  defp parked_in_module?(_), do: false

  defp loop_role(%Snap{module: m, current_function: {m, fun, arity}} = snap, static) do
    info = Map.get(static, {fun, arity}, %{})

    case info do
      %{loop_style: :external} ->
        # Every self-call is fully-qualified: a nudge migrates it. Whether it
        # also wakes on its own only affects how fast, not how safe.
        :idle_loop

      %{loop_style: :local, has_after: true} ->
        :idle_loop

      %{loop_style: :local} ->
        :stuck

      _ ->
        # Unknown static info: we cannot prove it migrates.
        if snap.status in [:waiting, :suspended] and (snap.message_queue_len || 0) == 0 do
          :stuck
        else
          :foreign_loop
        end
    end
  end
end
