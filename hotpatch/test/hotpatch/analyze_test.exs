defmodule Hotpatch.AnalyzeTest do
  use ExUnit.Case, async: false

  alias Hotpatch.{Analyze, FixtureBuilder}

  setup do
    on_exit(fn -> :code.purge(:hotpatch_analyze_fixture) end)
    :ok
  end

  test "finds local self-calls and reports loop_style :local" do
    src = """
    defmodule HotpatchAnalyzeFixture do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
          :tick -> loop(st, coord)
        after
          1_000 -> loop(st, coord)
        end
      end
    end
    """

    {mod, beam} = FixtureBuilder.build(src, "analyze_local")
    :code.load_binary(mod, ~c"analyze_local.ex", beam)

    assert {:ok, a} = Analyze.analyze_binary(mod, beam, nil)
    assert Analyze.loop_style(a, :loop, 2) == :local
    assert Analyze.has_after?(a, :loop, 2)
    info = a.functions[{:loop, 2}]
    assert info.exported
    assert info.self_call_sites != []

    assert info.self_call_sites
           |> Enum.all?(fn {line, col, fun} -> is_integer(line) and col > 0 and fun == :loop end)
  end

  test "reports loop_style :external for fully-qualified self-calls" do
    src = """
    defmodule HotpatchAnalyzeFixture do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); __MODULE__.loop(%{st | n: st.n + m}, coord)
        end
      end
    end
    """

    {mod, beam} = FixtureBuilder.build(src, "analyze_ext")
    :code.load_binary(mod, ~c"analyze_ext.ex", beam)

    assert {:ok, a} = Analyze.analyze_binary(mod, beam, nil)
    assert Analyze.loop_style(a, :loop, 2) == :external
    assert a.functions[{:loop, 2}].self_call_sites == []
    assert Analyze.stuck_functions(a) == []
    assert "loop/2" in Analyze.migratable_functions(a)
  end

  test "marks a private loop as not exported" do
    src = """
    defmodule HotpatchAnalyzeFixture do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      defp loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
        end
      end
    end
    """

    {mod, beam} = FixtureBuilder.build(src, "analyze_priv")
    :code.load_binary(mod, ~c"analyze_priv.ex", beam)

    assert {:ok, a} = Analyze.analyze_binary(mod, beam, nil)
    info = a.functions[{:loop, 2}]
    assert info.exported == false
    assert info.loop_style == :local
    refute "loop/2" in a.exported
  end

  test "does not count a remote call to a DIFFERENT module as a self-call" do
    src = """
    defmodule HotpatchAnalyzeFixture do
      def start(coord), do: spawn(fn -> loop(coord) end)
      def loop(coord) do
        receive do
          :m -> OtherMod.loop(coord)
        end
      end
    end
    """

    {mod, beam} = FixtureBuilder.build(src, "analyze_other")
    :code.load_binary(mod, ~c"analyze_other.ex", beam)

    assert {:ok, a} = Analyze.analyze_binary(mod, beam, nil)
    assert a.functions[{:loop, 1}].loop_style == :unknown
  end
end
