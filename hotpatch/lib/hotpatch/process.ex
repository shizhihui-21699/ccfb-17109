defmodule Hotpatch.Process do
  @moduledoc """
  A snapshot of a single BEAM process, as it relates to one module's code.

  The interesting field is `:holds_old_code`. BEAM keeps at most two versions
  of a module: *current* and *old*. A process that called into the module's
  old version — or was spawned from it — keeps running that old code until it
  makes a **fully-qualified** (`Mod.fun/arity`) call that resolves against the
  current version. While it does, it *holds* the old version. The next time
  the module is loaded a third time, the old version is purged and every
  holder is killed outright, with all of its queued messages.

  This struct records what we could observe about one process:

    * `:pid`
    * `:status` — `:running | :runnable | :waiting | :suspended | :garbage_collecting`
    * `:current_function` — `{module, fun, arity}`, where the process is parked (local frame)
    * `:stacktrace` — the raw frame list, used to name the exact line of old code
    * `:message_queue_len` — how many messages are currently queued
    * `:registered_name`
    * `:holds_old_code` — `true` when `:erlang.check_process_code/2` reports it
    * `:module` — the module this snapshot was taken for
    * `:role` — best-effort classification, see `Hotpatch.Classify`
    * `:woken_by_probe` — whether a probe answered (and therefore can be replayed)
    * `:alive`

  A snapshot is only ever a point-in-time observation. Processes move.
  """

  @type status :: :running | :runnable | :waiting | :suspended | :garbage_collecting
  @type t :: %__MODULE__{
          pid: pid(),
          module: module(),
          alive: boolean(),
          status: status() | nil,
          current_function: {module(), atom(), arity()} | nil,
          stacktrace: list() | nil,
          message_queue_len: non_neg_integer() | nil,
          registered_name: atom() | nil,
          initial_call: {module(), atom(), arity()} | nil,
          initial_module: module() | nil,
          holds_old_code: boolean() | nil,
          role: Hotpatch.Classify.role() | nil,
          woken_by_probe: boolean()
        }

  defstruct [
    :pid,
    :module,
    :alive,
    :status,
    :current_function,
    :stacktrace,
    :message_queue_len,
    :registered_name,
    :initial_call,
    :initial_module,
    :holds_old_code,
    :role,
    woken_by_probe: false
  ]

  @doc """
  Takes a snapshot of `pid` relative to `module`.

  `:erlang.check_process_code/2` is a *global* operation: the emulator briefly
  suspends every process to decide. It is therefore cheap per call but not
  free; callers that sweep many processes should batch (see
  `Hotpatch.Scan`). We still call it once per process here, which is what
  `:code.soft_purge/1` does internally anyway.
  """
  @spec inspect(pid(), module(), keyword()) :: t()
  def inspect(pid, module, opts \\ []) when is_pid(pid) and is_atom(module) do
    wake? = Keyword.get(opts, :woken_by_probe, false)

    base = %__MODULE__{
      pid: pid,
      module: module,
      woken_by_probe: wake?
    }

    case Process.info(pid, [
           :status,
           :current_function,
           :message_queue_len,
           :registered_name,
           :initial_call
         ]) do
      nil ->
        %{base | alive: false}

      info ->
        holds_old =
          case :erlang.check_process_code(pid, module) do
            true -> true
            false -> false
          end

        stack =
          case Process.info(pid, :current_stacktrace) do
            {:current_stacktrace, frames} -> frames
            nil -> nil
          end

        initial_call = info[:initial_call]

        %{
          base
          | alive: true,
            status: info[:status],
            current_function: info[:current_function],
            message_queue_len: info[:message_queue_len],
            registered_name: info[:registered_name],
            initial_call: initial_call,
            initial_module: initial_module(initial_call),
            holds_old_code: holds_old,
            stacktrace: stack
        }
    end
  end

  defp initial_module({mod, _fun, _arity}) when is_atom(mod), do: mod
  defp initial_module(_), do: nil

  @doc """
  The single best guess at where in the *source* this process is parked.

  Prefers the top stacktrace frame that belongs to `module`, so a process
  stuck in a local `loop/1` reports that frame rather than a `:gen_server`
  helper. Returns `nil` when no frame belongs to the module (e.g. the process
  only holds a fun from it).
  """
  @spec module_frame(t()) :: {atom(), atom(), arity(), keyword()} | nil
  def module_frame(%__MODULE__{module: m} = snap) do
    from_stack =
      case snap.stacktrace do
        frames when is_list(frames) ->
          Enum.find_value(frames, fn
            {^m, fun, arity, loc} -> {m, fun, arity, loc}
            {^m, fun, arity} -> {m, fun, arity, []}
            _ -> nil
          end)

        _ ->
          nil
      end

    from_stack || from_current_function(snap.current_function, m)
  end

  defp from_current_function({m, fun, arity}, m), do: {m, fun, arity, []}
  defp from_current_function(_other, _m), do: nil

  @doc "Convenience: `file:line` string for the module frame, or nil."
  @spec location(t()) :: String.t() | nil
  def location(%__MODULE__{} = snap) do
    with {_m, fun, arity, loc} <- module_frame(snap) do
      file = loc[:file]
      line = loc[:line]
      fun_s = "#{fun}/#{arity}"

      cond do
        file && line -> "#{to_string(file)}:#{line} (#{fun_s})"
        file -> "#{to_string(file)} (#{fun_s})"
        true -> fun_s
      end
    end
  end

  @doc "Human readable one-liner."
  @spec describe(t()) :: String.t()
  def describe(%__MODULE__{} = s) do
    pid = formatted_pid(s.pid)

    cond do
      not s.alive ->
        "#{pid} dead"

      s.holds_old_code ->
        where = location(s) || "unknown"
        "#{pid} HOLDS OLD CODE at #{where} [#{s.status}, q=#{s.message_queue_len}]"

      true ->
        "#{pid} current [#{s.status}, q=#{s.message_queue_len}]"
    end
  end

  @doc "Formats a pid without protocol cruft, safe for logs."
  def formatted_pid(pid) when is_pid(pid), do: inspect(pid)
end
