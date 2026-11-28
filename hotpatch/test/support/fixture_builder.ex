defmodule Hotpatch.FixtureBuilder do
  @moduledoc """
  Builds `.beam` files for test fixtures **without loading them**, so tests
  can control exactly which version is current and which is old. Loading is
  always explicit in the tests because the whole subject of this library is
  the code-loading lifecycle.
  """

  @doc """
  Compiles `source` (a string defining a single module) to a beam binary in a
  throwaway directory and returns the binary. Does not load the module.
  """
  def build(source, name_prefix \\ "fixture") do
    dir = Path.join(System.tmp_dir!(), "hp_fix_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    src = Path.join(dir, "#{name_prefix}.ex")
    File.write!(src, source)
    ebin = Path.join(dir, "ebin")
    File.mkdir_p!(ebin)

    # Mix defaults `debug_info` to false under `Mix.env() == :test` (it is
    # what `mix test` sets), and without it the beam carries no abstract code,
    # so `Hotpatch.Analyze` cannot see the source. Enable it for the duration
    # of the fixture compile and restore the previous value.
    prev = Code.compiler_options()
    Code.compiler_options(debug_info: true)

    try do
      case Kernel.ParallelCompiler.compile_to_path([src], ebin, return_diagnostics: true) do
        {:ok, [mod], _diag} ->
          beam = File.read!(Path.join(ebin, "#{mod}.beam"))
          {mod, beam}

        other ->
          raise "fixture compile failed: #{inspect(other, pretty: true)}"
      end
    after
      Code.compiler_options(debug_info: prev.debug_info)
      File.rm_rf(dir)
    end
  end

  @doc """
  Writes a source file to disk and returns its path (for rewrite tests that
  need the real file so line/column info points at it).
  """
  def source_file(source, name) do
    dir = Path.join(System.tmp_dir!(), "hp_src_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, name)
    File.write!(path, source)
    path
  end
end
