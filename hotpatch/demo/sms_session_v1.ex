defmodule Demo.SmsSession do
  @moduledoc """
  A long-lived SMS session loop, written the way the incident's code was:
  a `receive` loop with *local* self-calls. It also has a validation function
  (here a stand-in for the caller-ID check) so a patch can plausibly change it.
  """

  @doc "Spawn a new session bound to a fake socket."
  def start(socket, coordinator) do
    spawn(fn -> loop(socket, %{socket: socket, seen: 0}, coordinator) end)
  end

  @doc false
  def validate(sender_id) do
    # v1: the buggy check. (The story's forged-caller-ID hole.)
    is_binary(sender_id) and byte_size(sender_id) > 0
  end

  defp loop(socket, state, coordinator) do
    receive do
      {:sms, from_id, body} ->
        if validate(from_id) do
          send(coordinator, {:delivered, self(), from_id, body})
          loop(socket, %{state | seen: state.seen + 1}, coordinator)
        else
          send(coordinator, {:rejected, self(), from_id})
          loop(socket, state, coordinator)
        end

      {:tcp_closed, ^socket} ->
        send(coordinator, {:closed, self()})
        :ok

      _other ->
        loop(socket, state, coordinator)
    end
  end
end
