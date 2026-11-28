defmodule Hotpatch.DetectTest do
  use ExUnit.Case, async: false

  alias Hotpatch.{Detect, Classify, FixtureBuilder, Scan}

  defp teardown(mod) do
    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)
  end

  defp local_loop(mod, v) do
    """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
        end
      end
      def version(), do: #{v}
    end
    """
  end

  test "old_code_exists? is false with one version and true after a reload" do
    mod = DetectFixA
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(local_loop(mod, 1), "da1")
    :code.load_binary(mod, ~c"da1.ex", v1)
    refute Detect.old_code_exists?(mod)

    {^mod, v2} = FixtureBuilder.build(local_loop(mod, 2), "da2")
    :code.load_binary(mod, ~c"da2.ex", v2)
    assert Detect.old_code_exists?(mod)
  end

  test "strict_holders finds a process parked in the old loop" do
    mod = DetectFixB
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(local_loop(mod, 1), "db1")
    :code.load_binary(mod, ~c"db1.ex", v1)
    pid = mod.start(self())
    Process.sleep(20)

    {^mod, v2} = FixtureBuilder.build(local_loop(mod, 2), "db2")
    :code.load_binary(mod, ~c"db2.ex", v2)

    holders = Detect.strict_holders(mod)
    pids = Enum.map(holders, & &1.pid)
    assert pid in pids
    snap = Enum.find(holders, &(&1.pid == pid))
    assert snap.holds_old_code
    assert snap.module == mod
    assert Hotpatch.Process.location(snap) =~ "loop/2"
    Process.exit(pid, :kill)
  end

  test "scan counts current, holders, and total consistently" do
    mod = DetectFixC
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(local_loop(mod, 1), "dc1")
    :code.load_binary(mod, ~c"dc1.ex", v1)

    pids =
      for _ <- 1..5,
          do:
            (
              p = mod.start(self())
              p
            )

    Process.sleep(20)
    {^mod, v2} = FixtureBuilder.build(local_loop(mod, 2), "dc2")
    :code.load_binary(mod, ~c"dc2.ex", v2)

    scan = Scan.run(mod)
    assert scan.total >= 5
    assert length(scan.holders) >= 5
    assert scan.current + length(scan.holders) + scan.dead_or_hidden == scan.total
    Enum.each(pids, &Process.exit(&1, :kill))
  end

  test "classifies a plain no-timeout loop as :stuck" do
    mod = DetectFixD
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(local_loop(mod, 1), "dd1")
    :code.load_binary(mod, ~c"dd1.ex", v1)
    pid = mod.start(self())
    Process.sleep(20)
    {^mod, v2} = FixtureBuilder.build(local_loop(mod, 2), "dd2")
    :code.load_binary(mod, ~c"dd2.ex", v2)
    Process.sleep(20)

    snap = Hotpatch.Process.inspect(pid, mod)

    static =
      Hotpatch.Analyze.classifier_view(elem(Hotpatch.Analyze.analyze_binary(mod, v2, nil), 1))

    assert Classify.role(snap, static) == :stuck
    Process.exit(pid, :kill)
  end

  test "classifies a loop with receive...after as :idle_loop" do
    mod = DetectFixE
    teardown(mod)

    src = fn v ->
      """
      defmodule #{inspect(mod)} do
        def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
        def loop(st, coord) do
          receive do
            {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
          after
            120_000 -> loop(st, coord)
          end
        end
        def version(), do: #{v}
      end
      """
    end

    {^mod, v1} = FixtureBuilder.build(src.(1), "de1")
    :code.load_binary(mod, ~c"de1.ex", v1)
    pid = mod.start(self())
    Process.sleep(20)
    {^mod, v2} = FixtureBuilder.build(src.(2), "de2")
    :code.load_binary(mod, ~c"de2.ex", v2)
    Process.sleep(20)

    snap = Hotpatch.Process.inspect(pid, mod)

    static =
      Hotpatch.Analyze.classifier_view(elem(Hotpatch.Analyze.analyze_binary(mod, v2, nil), 1))

    assert Classify.role(snap, static) == :idle_loop
    Process.exit(pid, :kill)
  end

  test "report gives all roles and a machine-readable map" do
    mod = DetectFixF
    teardown(mod)
    {^mod, v1} = FixtureBuilder.build(local_loop(mod, 1), "df1")
    :code.load_binary(mod, ~c"df1.ex", v1)
    pid = mod.start(self())
    Process.sleep(20)
    {^mod, v2} = FixtureBuilder.build(local_loop(mod, 2), "df2")
    :code.load_binary(mod, ~c"df2.ex", v2)
    Process.sleep(20)

    report = Detect.report(mod, beam: v2)
    assert report.module == mod
    assert report.old_code_exists
    assert Enum.any?(report.holders, &(&1.pid == pid))
    assert Map.has_key?(report.roles, :stuck)

    m = Hotpatch.Report.to_map(report)
    assert m.module == inspect(mod)
    assert is_list(m.holders)

    text = Hotpatch.Report.render(report)
    assert text =~ "UNSAFE"
    assert text =~ "HOLDS OLD CODE"

    Process.exit(pid, :kill)
  end

  test "a process holding a fun from the module is classified :fun_holder and is critical" do
    mod = DetectFixFun
    teardown(mod)

    src = fn v ->
      """
      defmodule #{inspect(mod)} do
        def make(), do: fn -> receive do :stop -> :ok end end
        def version(), do: #{v}
      end
      """
    end

    {^mod, v1} = FixtureBuilder.build(src.(1), "dfn1")
    :code.load_binary(mod, ~c"dfn1.ex", v1)
    holder = spawn(fn -> mod.make().() end)
    Process.sleep(20)
    {^mod, v2} = FixtureBuilder.build(src.(2), "dfn2")
    :code.load_binary(mod, ~c"dfn2.ex", v2)
    Process.sleep(20)

    snap = Hotpatch.Process.inspect(holder, mod)
    assert Classify.role(snap, %{}) == :fun_holder

    report = Detect.report(mod, beam: v2)
    assert Map.get(report.roles, :fun_holder, 0) >= 1
    assert Hotpatch.Report.render(report) =~ "UNSAFE"
    Process.exit(holder, :kill)
  end
end
