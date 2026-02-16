# Satisfies: O2 (Mix Task and Makefile Entry Point), RT-7 (Mix Task Boots Full OTP App)
defmodule Mix.Tasks.Tui do
  @moduledoc """
  Starts the ElxAgent interactive terminal interface.

  ## Usage

      mix tui

  This task starts all OTP applications (including the supervision trees,
  registries, and GenServers) before entering the TUI main menu.
  """

  use Mix.Task

  @shortdoc "Start the ElxAgent terminal user interface"

  @impl Mix.Task
  def run(_args) do
    # RT-7: Ensure all OTP applications are started
    Mix.Task.run("app.start")

    # Enter the TUI
    ElxAgent.TUI.App.main()
  end
end
