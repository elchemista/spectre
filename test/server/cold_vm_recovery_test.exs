defmodule Spectre.Server.ColdVMRecoveryTest do
  use ExUnit.Case, async: false

  @tag :tmp_dir
  test "a new VM can reopen an ambiguous disk submission and observe it once", %{tmp_dir: dir} do
    executable = System.find_executable("elixir") || flunk("elixir executable not found")
    paths = Path.wildcard(Path.join([Mix.Project.build_path(), "lib", "*", "ebin"]))
    script = Path.expand("../support/managed_cold_vm.exs", __DIR__)

    for phase <- ["create", "recover"] do
      args = Enum.flat_map(paths, &["-pa", &1]) ++ ["--no-color", script, phase, dir]
      {output, status} = System.cmd(executable, args, stderr_to_stdout: true)
      assert status == 0, "fresh VM failed during #{phase}\n#{output}"
    end
  end
end
