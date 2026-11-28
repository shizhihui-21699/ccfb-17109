defmodule Hotpatch.Report do
  @moduledoc """
  Renders `Hotpatch.Detect.report/2` and `Hotpatch.Migrate.migrate/2` results
  as text an operator can read at 3am, and as a JSON-ish map for tooling.

  The text report is deliberately explicit about certainty: it says what was
  *observed*, what was *verified*, and what is still *assumed*. A patch that
  cannot be proven to have retired old code must say so, because the whole
  failure mode we are defending against is "looks fine, still runs old code".
  """

  alias Hotpatch.Process, as: Snap

  @doc "Human-readable report for `Hotpatch.Detect.report/2`."
  @spec render(map()) :: String.t()
  def render(%{module: module} = report) do
    sections = [
      header(module),
      load_state(report),
      analysis_section(report),
      holders_section(report),
      verdict(report)
    ]

    sections
    |> List.flatten()
    |> Enum.join("\n")
  end

  defp header(module) do
    line = String.duplicate("=", 72)
    [line, "hotpatch report: #{inspect(module)}", line]
  end

  defp load_state(report) do
    old = if report.old_code_exists, do: "YES — an old version is still loaded", else: "no"

    [
      "",
      "Load state",
      "  module loaded:       #{inspect(report.loaded)}",
      "  old code present:    #{old}",
      "  current md5:         #{md5(report)}"
    ]
  end

  defp analysis_section(%{analysis: %{error: reason}}) do
    ["", "Static analysis", "  unavailable: #{inspect(reason)}"]
  end

  defp analysis_section(%{analysis: a}) do
    stuck = Hotpatch.Analyze.stuck_functions(a)
    migratable = Hotpatch.Analyze.migratable_functions(a)

    loops =
      a.functions
      |> Enum.filter(fn {_k, v} -> v.loop_style != :unknown end)
      |> Enum.map(fn {{n, ar}, v} ->
        "    #{n}/#{ar}: #{v.loop_style}#{if v.has_after, do: " (receive ... after)", else: ""}" <>
          if(v.exported, do: "", else: " [private]")
      end)

    [
      "",
      "Static analysis  (source: #{a.file || "unknown"})",
      "  loop functions (local cycle = cannot migrate):",
      loops,
      "  fast-path migratable:  #{inspect(migratable)}",
      "  NEEDS REWRITE:         #{inspect(stuck)}"
    ]
  end

  defp holders_section(report) do
    holders = report.holders

    head = [
      "",
      "Processes holding old code: #{length(holders)}",
      "  roles: #{inspect(report.roles)}"
    ]

    detail =
      holders
      |> Enum.sort_by(fn s -> {role_order(s.role), s.pid} end)
      |> Enum.map(fn s ->
        "  " <> Snap.describe(s) <> "  role=" <> to_string(s.role)
      end)

    head ++ if(detail == [], do: ["  (none)"], else: detail)
  end

  defp verdict(report) do
    # Roles that cannot be migrated by nudging and must not be purged: a
    # process in old local code will not move, and a fun-holder has no loop to
    # reach. `:idle_loop` and `:gen_server` are the only nudgeable roles.
    critical =
      Map.get(report.roles, :stuck, 0) + Map.get(report.roles, :foreign_loop, 0) +
        Map.get(report.roles, :fun_holder, 0) + Map.get(report.roles, :unknown, 0)

    cond do
      match?({:error, _}, report.loaded) ->
        [
          "",
          "VERDICT: module is not loaded — nothing to verify.",
          "  (#{inspect(report.loaded)})"
        ]

      report.holders == [] and not report.old_code_exists ->
        [
          "",
          "VERDICT: clean. No old code, no holders. Safe to load the next version."
        ]

      report.holders == [] ->
        [
          "",
          "VERDICT: old version is loaded but no live process holds it.",
          "  Run `soft_purge` (safe) before loading the next version."
        ]

      critical > 0 ->
        [
          "",
          "VERDICT: UNSAFE to load again.",
          "  #{length(report.holders)} process(es) still hold old code; #{critical} cannot be",
          "  nudged (a local loop or a fun cannot be moved by traffic). Loading a",
          "  third version WILL kill them and drop",
          "  their queued messages.",
          "  These sessions predate the fix. No code load migrates them — they must",
          "  be recycled (client reconnect, or replace-and-handover). Apply",
          "  `Hotpatch.Rewrite` so sessions started from now on DO migrate."
        ]

      true ->
        [
          "",
          "VERDICT: UNSAFE until migrated. #{length(report.holders)} holder(s), all nudgeable",
          "  (idle/gen_*). Use `Hotpatch.Migrate.migrate/2`, then soft_purge."
        ]
    end
  end

  @doc "Machine-readable report map."
  @spec to_map(map()) :: map()
  def to_map(report) do
    %{
      module: inspect(report.module),
      loaded: report.loaded,
      old_code_exists: report.old_code_exists,
      md5: md5(report),
      roles: report.roles,
      holders:
        Enum.map(report.holders, fn s ->
          %{
            pid: inspect(s.pid),
            role: s.role,
            status: s.status,
            holds_old_code: s.holds_old_code,
            location: Snap.location(s),
            message_queue_len: s.message_queue_len
          }
        end)
    }
  end

  defp md5(%{analysis: %{md5: md5}}), do: md5
  defp md5(_), do: "unknown"

  defp role_order(:stuck), do: 0
  defp role_order(:foreign_loop), do: 1
  defp role_order(:unknown), do: 2
  defp role_order(:fun_holder), do: 3
  defp role_order(:idle_loop), do: 4
  defp role_order(_), do: 5
end
