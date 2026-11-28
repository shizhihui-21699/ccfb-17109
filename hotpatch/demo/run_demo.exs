# End-to-end demonstration of the incident and the tool.
# Run from the project root: mix run demo/run_demo.exs
Code.compiler_options(debug_info: true)
alias Hotpatch.{FixtureBuilder, Analyze, Rewrite, Migrate, Detect, Report}

defmodule DemoBuild do
  def compile!(source, tag) do
    dir = Path.join(System.tmp_dir!(), "demo_#{tag}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{tag}.ex")
    File.write!(path, source)
    {_, 0} = System.cmd("elixirc", ["-o", dir, path], stderr_to_stdout: true)
    {beam_file} = Path.wildcard(Path.join(dir, "Elixir.*.beam")) |> List.to_tuple() |> then(fn {f} -> {f} end)
    mod = beam_file |> Path.basename(".beam") |> String.trim_leading("Elixir.") |> then(&Module.concat([&1]))
    {mod, File.read!(beam_file)}
  end
end

mod = Demo.SmsSession
src_path = "demo/sms_session_v1.ex"
src_v1 = File.read!(src_path)

# Compile + load v1 from a real beam file on disk (the realistic path).
{^mod, v1_beam} = DemoBuild.compile!(src_v1, "sms_v1")
File.mkdir_p!("/tmp/demo_ebin")
beam_path = "/tmp/demo_ebin/Elixir.Demo.SmsSession.beam"
File.write!(beam_path, v1_beam)
:code.add_patha(~c"/tmp/demo_ebin")
:code.load_binary(mod, to_charlist(beam_path), v1_beam)

IO.puts("\n### 1. Ten live sessions, written with local self-calls")
sessions = for i <- 1..10, do: mod.start({:sock, i}, self())
Process.sleep(80)
IO.puts("spawned #{length(sessions)} sessions")

IO.puts("\n### 2. Static analysis of the shipped code")
{:ok, a1} = Analyze.analyze_binary(mod, v1_beam, src_path)
IO.puts("  loop/3 style: #{Analyze.loop_style(a1, :loop, 3)} (local => cannot migrate)")
IO.puts("  needs rewrite: #{inspect(Analyze.stuck_functions(a1))}")

IO.puts("\n### 3. Operator applies the security patch the usual way (loads v2)")
patched_src =
  String.replace(
    src_v1,
    "is_binary(sender_id) and byte_size(sender_id) > 0",
    "is_binary(sender_id) and byte_size(sender_id) > 3 and String.match?(sender_id, ~r/^\\+?[0-9]+$/)"
  )

{^mod, v2_beam} = DemoBuild.compile!(patched_src, "sms_v2")
:code.load_binary(mod, to_charlist(beam_path), v2_beam)
Process.sleep(80)

IO.puts("\n### 4. Re-test: feed a FORGED caller id through a live session")
# An existing session was started from v1, so it is still running the OLD
# validate/1. The new code is only used by sessions started AFTER this load.
send(hd(sessions), {:sms, "FORGED", "hello"})

receive do
  {:delivered, pid, id, _} -> IO.puts("  !! stuck session #{inspect(pid)} DELIVERED forged id #{inspect(id)} -- still on old code")
  {:rejected, pid, id} -> IO.puts("  session #{inspect(pid)} rejected #{inspect(id)} (on new code)")
after
  500 -> IO.puts("  no response")
end

# A session started now uses v2 and rejects the same forged id.
fresh = mod.start({:sock, :fresh}, self())
Process.sleep(20)
send(fresh, {:sms, "FORGED", "hello"})

receive do
  {:delivered, _, id, _} -> IO.puts("  fresh session delivered #{inspect(id)}")
  {:rejected, _, id} -> IO.puts("  fresh session (v2) rejected #{inspect(id)} -- the patch works on new sessions")
after
  500 -> IO.puts("  no response")
end

IO.puts("\n### 5. The verify report tells the operator the truth")
report = Detect.report(mod, beam: v2_beam, source_file: src_path)
IO.puts(Report.render(report))

IO.puts("\n### 6. Try to load a third version normally (what ops did next)")
IO.puts("  atomic_load result: #{inspect(Migrate.atomic_load_binary(mod, v2_beam, beam_path))}")

IO.puts("\n### 7. The source fix")
rw = Rewrite.rewrite(mod, src_path, beam: v2_beam)
IO.puts("  status=#{rw.status} verify_ok=#{rw.verify.ok}")

for %{line: n, before: b, after: af} <- rw.patch do
  IO.puts("  line #{n}:\n    - #{String.trim(b)}\n    + #{String.trim(af)}")
end

IO.puts("\n### 8. Honest outcome for the ALREADY-STUCK sessions")
IO.puts("  These 10 sessions run LOCAL v1 code. No load can migrate them.")
m = Migrate.migrate(mod, settle_ms: 100, wake: Migrate.wake_message({:sms, "+10000000000", "wake"}))
IO.puts("  migrate: migrated=#{m.migrated} still_holding=#{length(m.still_holding)} stopped=#{inspect(m.stopped_early)}")
IO.puts("  => recycle them (reconnect / handover). The rewrite stops this recurring.")

IO.puts("\n### 9. Prove the fix works for NEW sessions")
{^mod, v3_fixed_beam} = DemoBuild.compile!(rw.source, "sms_v3")
:code.purge(mod)
:code.load_binary(mod, to_charlist(beam_path), v3_fixed_beam)
new_session = mod.start({:sock, :new}, self())
Process.sleep(20)
{^mod, v4_beam} = DemoBuild.compile!(rw.source <> "\n# touch v4\n", "sms_v4")
:code.load_binary(mod, to_charlist(beam_path), v4_beam)
Process.sleep(20)
before = :erlang.check_process_code(new_session, mod)
send(new_session, {:sms, "+8613800000000", "hi"})

receive do
  {:delivered, _, _, _} -> :ok
  {:rejected, _, _} -> :ok
after
  300 -> :ok
end

Process.sleep(30)
after_ = :erlang.check_process_code(new_session, mod)
IO.puts("  new session holds old right after v4 load? #{before}")
IO.puts("  after one message? #{after_}   (false = migrated)")
IO.puts("  soft_purge succeeds now? #{Migrate.soft_purge(mod)}")
