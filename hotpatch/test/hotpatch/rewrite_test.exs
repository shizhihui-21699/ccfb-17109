defmodule Hotpatch.RewriteTest do
  use ExUnit.Case, async: false

  alias Hotpatch.{Rewrite, FixtureBuilder, Analyze}

  defp cleanup(mod) do
    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)
  end

  @local_src """
  defmodule HotpatchRewriteFixture do
    def start(coord) do
      spawn(fn -> loop(%{n: 0}, coord) end)
    end

    def loop(st, coord) do
      receive do
        {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
        :tick -> loop(st, coord)
      after
        30_000 -> loop(st, coord)
      end
    end

    def version(), do: 1
  end
  """

  test "rewrites every bare self-call to a fully-qualified call" do
    mod = HotpatchRewriteFixture
    cleanup(mod)
    src_path = FixtureBuilder.source_file(@local_src, "rewrite_fixture.ex")
    {^mod, beam} = FixtureBuilder.build(@local_src, "rewrite_fixture_pre")
    :code.load_binary(mod, to_charlist(src_path), beam)

    result = Rewrite.rewrite(mod, src_path, beam: beam)

    assert result.status == :ok
    assert result.changes != []
    assert result.verify.ok, "rewritten source should compile and have no local self-calls"
    assert result.verify.still_local == []

    # Every rewritten line that carried a self-call now begins the call with
    # __MODULE__.
    assert result.source =~ "__MODULE__.loop("
    # The receive/after structure and the message handling are untouched.
    assert result.source =~ "send(from, {:ok, m})"
    assert result.source =~ "after"
  end

  @tag :critical
  test "the rewrite makes FUTURE sessions migratable (not the ones already stuck)" do
    # The hard truth this library must be honest about: a process already
    # running a *local* loop cannot be migrated by loading anything, because
    # its own old code only ever makes local calls. The rewrite therefore
    # fixes the code for sessions started from it onward — those will migrate
    # on every subsequent deploy. Existing stuck sessions still need to be
    # recycled (reconnect, or replace-and-handover).
    mod = HotpatchRewriteFixture2
    cleanup(mod)

    local_v1 = """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
        end
      end
      def version(), do: 1
    end
    """

    src_path = FixtureBuilder.source_file(local_v1, "rw2.ex")
    {^mod, beam1} = FixtureBuilder.build(local_v1, "rw2")
    :code.load_binary(mod, to_charlist(src_path), beam1)

    # 1. The rewrite turns the local loop into a qualified one.
    result = Rewrite.rewrite(mod, src_path, beam: beam1)
    assert result.status == :ok and result.verify.ok
    {^mod, fixed_beam} = FixtureBuilder.build(result.source, "rw2fixed")

    # 2. A session already running the local version stays stuck, as it must.
    stuck = mod.start(self())
    :code.load_binary(mod, to_charlist(src_path <> ".v2"), fixed_beam)
    for i <- 1..10, do: send(stuck, {:sms, i, self()})
    Process.sleep(50)

    assert :erlang.check_process_code(stuck, mod),
           "a process started from LOCAL code cannot migrate, and we must not claim it can"

    Process.exit(stuck, :kill)

    # 3. A session started from the FIXED version migrates cleanly on the
    #    next deploy, with no lost messages.
    :code.purge(mod)
    :code.load_binary(mod, to_charlist(src_path <> ".v2b"), fixed_beam)
    fresh = mod.start(self())
    Process.sleep(10)
    {^mod, v3_beam} = FixtureBuilder.build(result.source, "rw2v3")
    :code.load_binary(mod, to_charlist(src_path <> ".v3"), v3_beam)
    assert :erlang.check_process_code(fresh, mod)

    for i <- 1..100 do
      send(fresh, {:sms, i, self()})
      assert_receive {:ok, ^i}, 500
    end

    refute :erlang.check_process_code(fresh, mod), "a session on fixed code migrates on traffic"
    assert :code.soft_purge(mod), "old code retires cleanly"
    Process.exit(fresh, :kill)
  end

  test "promotes a defp loop to def so the qualified call resolves" do
    mod = HotpatchRewritePrivate
    cleanup(mod)

    src = """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(coord) end)
      defp loop(coord) do
        receive do
          :m -> loop(coord)
        end
      end
      def version(), do: 1
    end
    """

    path = FixtureBuilder.source_file(src, "rwpriv.ex")
    {^mod, beam} = FixtureBuilder.build(src, "rwpriv")
    :code.load_binary(mod, to_charlist(path), beam)

    result = Rewrite.rewrite(mod, path, beam: beam)
    assert result.status == :ok
    assert result.source =~ "def loop(coord) do"
    refute result.source =~ "defp loop"
    assert result.verify.ok
  end

  test "reports :noop when the loop is already fully qualified" do
    mod = HotpatchRewriteAlready
    cleanup(mod)

    src = """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(coord) end)
      def loop(coord) do
        receive do
          :m -> __MODULE__.loop(coord)
        end
      end
    end
    """

    path = FixtureBuilder.source_file(src, "rwalready.ex")
    {^mod, beam} = FixtureBuilder.build(src, "rwalready")
    :code.load_binary(mod, to_charlist(path), beam)

    assert %{status: :noop} = Rewrite.rewrite(mod, path, beam: beam)
  end

  test "the produced patch lists only changed lines, with before/after" do
    mod = HotpatchRewritePatch
    cleanup(mod)

    src = """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(%{n: 0}, coord) end)
      def loop(st, coord) do
        receive do
          {:sms, m, from} -> send(from, {:ok, m}); loop(%{st | n: st.n + m}, coord)
        end
      end
    end
    """

    path = FixtureBuilder.source_file(src, "rwpatch.ex")
    {^mod, beam} = FixtureBuilder.build(src, "rwpatch")
    :code.load_binary(mod, to_charlist(path), beam)

    %{patch: patch} = Rewrite.rewrite(mod, path, beam: beam)
    assert patch != []
    assert Enum.all?(patch, fn %{before: b, after: a} -> b != a end)
    # The rewritten line contains the qualified call; the original did not.
    assert Enum.any?(patch, fn %{after: a} -> a =~ "__MODULE__.loop(" end)
  end
end

defmodule Hotpatch.RewriteMultiClauseTest do
  use ExUnit.Case, async: false
  alias Hotpatch.{Rewrite, FixtureBuilder}

  test "promotes every clause of a multi-clause private loop to def" do
    mod = HotpatchRewriteMulti

    on_exit(fn ->
      :code.purge(mod)
      :code.delete(mod)
    end)

    src = """
    defmodule #{inspect(mod)} do
      def start(coord), do: spawn(fn -> loop(:init, coord) end)
      defp loop(:init, coord), do: loop(0, coord)
      defp loop(n, coord) do
        receive do
          :m -> loop(n + 1, coord)
        end
      end
    end
    """

    path = FixtureBuilder.source_file(src, "rwmulti.ex")
    {^mod, beam} = FixtureBuilder.build(src, "rwmulti")
    :code.load_binary(mod, to_charlist(path), beam)

    result = Rewrite.rewrite(mod, path, beam: beam)
    assert result.status == :ok
    # Both clause heads promoted; no defp remains for this function.
    refute result.source =~ "defp loop"
    assert length(Regex.scan(~r/def loop\(/, result.source)) == 2
    assert result.verify.ok, "multi-clause promotion must still compile"
  end
end
