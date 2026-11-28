defmodule HotpatchTest do
  use ExUnit.Case, async: false

  alias Hotpatch.FixtureBuilder

  defp teardown(mod) do
    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)
  end

  defp loop_src(mod, v, qualified?) do
    recur = if qualified?, do: "#{inspect(mod)}.loop(st, coord)", else: "loop(st, coord)"

    """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); #{recur}
        end
      end
      def version(), do: #{v}
    end
    """
  end

  test "verify/2 returns a report and verify_text/2 renders it" do
    mod = HotpatchApiA
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(loop_src(mod, 1, false), "api1")
    :code.load_binary(mod, ~c"api1.ex", v1)
    pid = mod.start(self())
    Process.sleep(20)
    {^mod, v2} = FixtureBuilder.build(loop_src(mod, 2, false), "api2")
    :code.load_binary(mod, ~c"api2.ex", v2)
    Process.sleep(20)

    report = Hotpatch.verify(mod)
    assert report.module == mod
    assert Enum.any?(report.holders, &(&1.pid == pid))

    text = Hotpatch.verify_text(mod)
    assert text =~ "hotpatch report"
    assert text =~ "VERDICT"
    Process.exit(pid, :kill)
  end

  test "assert_safe_to_load/1 is :ok when clean and raises when holders exist" do
    mod = HotpatchApiB
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(loop_src(mod, 1, false), "apib1")
    :code.load_binary(mod, ~c"apib1.ex", v1)

    assert :ok = Hotpatch.assert_safe_to_load(mod)

    pid = mod.start(self())
    Process.sleep(10)
    {^mod, v2} = FixtureBuilder.build(loop_src(mod, 2, false), "apib2")
    :code.load_binary(mod, ~c"apib2.ex", v2)
    Process.sleep(20)

    assert_raise Hotpatch.UnsafeToLoadError, fn -> Hotpatch.assert_safe_to_load(mod) end
    Process.exit(pid, :kill)
  end

  test "rewrite/2 facade takes :module and forwards" do
    mod = HotpatchApiC
    teardown(mod)
    src = loop_src(mod, 1, false)
    path = FixtureBuilder.source_file(src, "apic.ex")
    {^mod, beam} = FixtureBuilder.build(src, "apic")
    :code.load_binary(mod, to_charlist(path), beam)

    result = Hotpatch.rewrite(path, module: mod, beam: beam)
    assert result.status == :ok
    assert result.verify.ok
  end

  test "soft_purge/1 delegates and never kills" do
    mod = HotpatchApiD
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(loop_src(mod, 1, false), "apid1")
    :code.load_binary(mod, ~c"apid1.ex", v1)
    pid = mod.start(self())
    Process.sleep(10)
    {^mod, v2} = FixtureBuilder.build(loop_src(mod, 2, false), "apid2")
    :code.load_binary(mod, ~c"apid2.ex", v2)
    Process.sleep(5)

    refute Hotpatch.soft_purge(mod)
    assert Process.alive?(pid)
    Process.exit(pid, :kill)
  end
end
