# Satisfies: U2 (Menu-Driven Navigation), B1 (Graceful Degradation Without Model),
#            O1 (System Status Dashboard)
# Tension: TN2 resolved here — dynamic menu items reflect model state
defmodule ElxAgent.TUI.App do
  @moduledoc """
  Main TUI orchestrator.

  Provides the entry point (`main/0`) which displays the welcome banner,
  offers model loading, and enters the main menu loop. All navigation is
  menu-driven via Owl.IO.select (U2).

  The menu dynamically reflects system state (TN2 resolution): Chat shows
  a disabled hint when the model is not loaded.
  """

  alias ElxAgent.TUI.{Display, ModelManager, Chat, AgentManager}

  # ── Public API ────────────────────────────────────────────────────────

  @doc """
  Main entry point for the TUI. Called by `Mix.Tasks.Tui`.

  1. Displays welcome banner (U1)
  2. Offers model loading if not loaded (B1)
  3. Enters main menu loop (U2)
  """
  def main do
    Display.welcome_banner()
    ModelManager.ensure_model_loaded()
    IO.puts("")
    main_menu_loop()
  end

  # ── Main Menu Loop (U2, TN2) ─────────────────────────────────────────

  defp main_menu_loop do
    Display.divider()

    # TN2 resolution: Build menu items dynamically based on model state
    model_ready? = ElxAgent.Inference.ModelServer.status() == :ready

    chat_label =
      if model_ready?,
        do: "Chat",
        else: "Chat (model not loaded)"

    choice =
      Owl.IO.select(
        [chat_label, "Model Management", "Agent Management", "System Status", "Quit"],
        label: Owl.Data.tag("Main Menu", [:bright, :cyan]),
        render_as: &(&1)
      )

    case choice do
      "Chat" ->
        Chat.start()
        main_menu_loop()

      "Chat (model not loaded)" ->
        # TN2: Redirect to model management when chat unavailable
        Display.warning("  Model not loaded. Redirecting to Model Management...")
        ModelManager.model_menu()
        main_menu_loop()

      "Model Management" ->
        ModelManager.model_menu()
        main_menu_loop()

      "Agent Management" ->
        AgentManager.agent_menu()
        main_menu_loop()

      "System Status" ->
        show_system_status()
        main_menu_loop()

      "Quit" ->
        Display.divider()
        Display.muted("  Goodbye!")
        :ok
    end
  end

  # ── System Status Dashboard (O1) ─────────────────────────────────────

  defp show_system_status do
    IO.puts("")
    Display.header("  System Status")
    Display.divider()

    # Model info
    Display.info("  Model")
    model_status = ElxAgent.Inference.ModelServer.status()
    Display.model_status_line(model_status)

    if model_status == :ready do
      memory = ElxAgent.Inference.ModelServer.memory_usage()
      IO.puts("  Model Memory: #{Display.format_bytes(memory)}")
    end

    repo = Application.get_env(:elx_agent, :model_repo, "not configured")
    IO.puts("  Repository:   #{repo}")
    IO.puts("")

    # Agent info
    Display.info("  Agents")
    agent_ids =
      ElxAgent.list_agents()
      |> Enum.filter(&is_binary/1)

    IO.puts("  Running: #{length(agent_ids)}")

    if agent_ids != [] do
      agents =
        Enum.map(agent_ids, fn id ->
          case ElxAgent.Agent.get_state(id) do
            {:ok, state} ->
              %{id: id, status: state[:status] || :unknown, instructions: state[:instructions] || ""}

            {:error, _} ->
              %{id: id, status: :unknown, instructions: ""}
          end
        end)

      Display.agent_table(agents)
    end

    IO.puts("")

    # VM info
    Display.info("  BEAM VM")
    vm_memory = :erlang.memory(:total)
    schedulers = :erlang.system_info(:schedulers_online)
    uptime_ms = :erlang.statistics(:wall_clock) |> elem(0)
    uptime_min = div(uptime_ms, 60_000)

    IO.puts("  VM Memory:    #{Display.format_bytes(vm_memory)}")
    IO.puts("  Schedulers:   #{schedulers}")
    IO.puts("  Uptime:       #{uptime_min} min")
    IO.puts("")
  end
end
