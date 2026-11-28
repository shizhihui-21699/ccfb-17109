defmodule Hotpatch.UnsafeToLoadError do
  @moduledoc """
  Raised by `Hotpatch.assert_safe_to_load/1` when history makes the next load
  destructive: an old version is still loaded and processes are still in it,
  so loading a third version would purge the old one and kill them.
  """

  defexception [:module, :holder_pids, message: nil]

  @impl true
  def exception(opts) do
    module = Keyword.fetch!(opts, :module)
    pids = Keyword.get(opts, :holder_pids, [])

    msg = """
    Refusing to declare #{inspect(module)} safe to load.

    An old version of #{inspect(module)} is still loaded and #{length(pids)} \
    process(es) still hold it. Loading a new version now would purge the old \
    code and kill them, dropping any queued messages.

    Holders (first 20):
    #{pids |> Enum.take(20) |> Enum.map_join("\n", &("  " <> inspect(&1)))}
    #{if length(pids) > 20, do: "  ... and #{length(pids) - 20} more\n", else: ""}
    Run `Hotpatch.verify(#{inspect(module)})` for detail.
    """

    %__MODULE__{module: module, holder_pids: pids, message: msg}
  end
end
