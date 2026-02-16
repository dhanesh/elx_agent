# Satisfies: T3 (DynamicSupervisor Agent Creation), S1 (Explicit Capability Selection),
#            S2 (Public API Access Only), RT-5 (AgentInstance via DynamicSupervisor),
#            RT-6 (Agent State Observable via Public APIs)
# Tension: TN3 resolved here — multiselect with "Safe defaults" option
defmodule ElxAgent.TUI.AgentManager do
  @moduledoc """
  Agent lifecycle management UI.

  Creates agents through `DynamicSupervisor.start_child/2` with
  `ElxAgent.AgentInstance` (T3), bypassing the broken `ElxAgent.start_agent/2`
  path. All state access goes through public APIs only (S2).
  """

  alias ElxAgent.TUI.Display

  @all_capabilities [
    :file_read,
    :file_write,
    :file_delete,
    :shell_execute,
    :code_reload,
    :supervision_modify,
    :agent_spawn,
    :network_local,
    :ets_read,
    :ets_write
  ]

  @safe_defaults [:file_read, :ets_read]

  # ── Public API ────────────────────────────────────────────────────────

  @doc """
  Display the agent management submenu and loop until "Back" is selected.
  """
  def agent_menu do
    Display.divider()
    Display.header("  Agent Management")
    Display.divider()

    choice =
      Owl.IO.select(
        ["List Agents", "Start Agent", "Inspect Agent", "Hibernate Agent",
         "Resume Agent", "Stop Agent", "Back"],
        label: "Select action",
        render_as: &(&1)
      )

    case choice do
      "List Agents" -> list_agents()
      "Start Agent" -> start_agent()
      "Inspect Agent" -> inspect_agent()
      "Hibernate Agent" -> hibernate_agent()
      "Resume Agent" -> resume_agent()
      "Stop Agent" -> stop_agent()
      "Back" -> :ok
    end

    unless choice == "Back", do: agent_menu()
  end

  # ── Agent Operations ─────────────────────────────────────────────────

  defp list_agents do
    # Satisfies S2: Public API access only via ElxAgent.list_agents/0
    agent_ids = get_agent_ids()

    IO.puts("")

    if agent_ids == [] do
      Display.muted("  No agents running.")
    else
      agents =
        Enum.map(agent_ids, fn id ->
          case ElxAgent.Agent.get_state(id) do
            {:ok, state} ->
              %{
                id: id,
                status: state[:status] || :unknown,
                instructions: state[:instructions] || ""
              }

            {:error, _} ->
              %{id: id, status: :unknown, instructions: ""}
          end
        end)

      Display.agent_table(agents)
    end

    IO.puts("")
  end

  defp start_agent do
    IO.puts("")
    Display.info("  Start New Agent")
    Display.divider()

    # Get instructions
    instructions =
      Owl.IO.input(label: "  Enter agent instructions", optional: false)

    if is_nil(instructions) or String.trim(instructions) == "" do
      Display.error("  Instructions cannot be empty.")
    else
      # Satisfies S1: Explicit capability selection (TN3 resolution)
      capabilities = select_capabilities()

      agent_id = generate_agent_id()
      caps = Guardrails.Capabilities.new(allowed: capabilities)

      opts = [
        agent_id: agent_id,
        instructions: String.trim(instructions),
        capabilities: caps
      ]

      # Satisfies T3: DynamicSupervisor + AgentInstance, bypasses broken start_agent/2
      case DynamicSupervisor.start_child(
             ElxAgent.AgentSupervisor,
             {ElxAgent.AgentInstance, opts}
           ) do
        {:ok, _pid} ->
          Display.success("  Agent started: #{agent_id}")

        {:error, reason} ->
          Display.error("  Failed to start agent: #{inspect(reason)}")
      end
    end

    IO.puts("")
  end

  defp inspect_agent do
    case select_agent("inspect") do
      nil ->
        :ok

      agent_id ->
        IO.puts("")
        Display.info("  Agent: #{agent_id}")
        Display.divider()

        # Satisfies S2: Public API access only
        case ElxAgent.Agent.get_state(agent_id) do
          {:ok, state} ->
            IO.puts("  Status:       #{state[:status] || "unknown"}")
            IO.puts("  Instructions: #{state[:instructions] || "none"}")

            if caps = state[:capabilities] do
              allowed = caps.allowed |> MapSet.to_list() |> Enum.join(", ")
              IO.puts("  Capabilities: #{allowed}")
            end

            # Health metrics via Pulse.Health (RT-6)
            case ElxAgent.Pulse.Health.get_metrics(agent_id) do
              {:ok, metrics} ->
                IO.puts("")
                Display.info("  Health Metrics:")
                IO.puts("  Memory:       #{Display.format_bytes(metrics.memory_bytes)}")
                IO.puts("  Memory %:     #{Float.round(metrics.memory_percent * 100, 1)}%")
                IO.puts("  Queue Length: #{metrics.message_queue_len}")
                IO.puts("  Reductions:   #{metrics.reductions}")
                IO.puts("  VM Memory:    #{Display.format_bytes(metrics.vm_memory_total)}")

              {:error, _} ->
                Display.muted("  Health metrics unavailable.")
            end

          {:error, :not_found} ->
            Display.error("  Agent not found.")
        end

        IO.puts("")
    end
  end

  defp hibernate_agent do
    case select_agent("hibernate") do
      nil -> :ok
      agent_id ->
        case ElxAgent.Agent.hibernate(agent_id) do
          :ok -> Display.success("  Agent #{agent_id} hibernated.")
          {:error, :not_found} -> Display.error("  Agent not found.")
        end
    end
  end

  defp resume_agent do
    case select_agent("resume") do
      nil -> :ok
      agent_id ->
        case ElxAgent.Agent.resume(agent_id) do
          :ok -> Display.success("  Agent #{agent_id} resumed.")
          {:error, :not_found} -> Display.error("  Agent not found.")
        end
    end
  end

  defp stop_agent do
    case select_agent("stop") do
      nil ->
        :ok

      agent_id ->
        if Owl.IO.confirm(message: "  Stop agent #{agent_id}?", default: false) do
          # Use instance supervisor PID for DynamicSupervisor.terminate_child
          case Registry.lookup(ElxAgent.Registry, {agent_id, :instance_supervisor}) do
            [{pid, _}] ->
              DynamicSupervisor.terminate_child(ElxAgent.AgentSupervisor, pid)
              Display.success("  Agent #{agent_id} stopped.")

            [] ->
              Display.error("  Agent supervisor not found.")
          end
        end
    end
  end

  # ── Capability Selection (S1, TN3) ──────────────────────────────────

  defp select_capabilities do
    IO.puts("")
    Display.info("  Select capabilities for this agent:")
    Display.muted("  (deny-overrides-allow policy applies)")
    IO.puts("")

    # TN3 resolution: Offer safe defaults + individual selection
    preset =
      Owl.IO.select(
        [
          "Safe defaults (recommended): file_read, ets_read",
          "Custom selection"
        ],
        label: "Capability preset",
        render_as: &(&1)
      )

    case preset do
      "Safe defaults" <> _ ->
        Display.success("  Using safe defaults: #{inspect(@safe_defaults)}")
        @safe_defaults

      _ ->
        options =
          Enum.map(@all_capabilities, fn cap ->
            %{id: cap, label: "#{cap}#{if cap in @safe_defaults, do: " (safe)", else: ""}"}
          end)

        selected =
          Owl.IO.multiselect(
            options,
            label: "Select capabilities",
            min: 1,
            render_as: fn opt -> opt.label end
          )

        caps = Enum.map(selected, & &1.id)
        Display.success("  Selected: #{inspect(caps)}")
        caps
    end
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp get_agent_ids do
    # Filter for string keys only (agent IDs), not tuple keys (supervisor/pulse registrations)
    ElxAgent.list_agents()
    |> Enum.filter(&is_binary/1)
  end

  defp select_agent(action) do
    agent_ids = get_agent_ids()

    if agent_ids == [] do
      IO.puts("")
      Display.muted("  No agents running.")
      nil
    else
      IO.puts("")

      Owl.IO.select(
        agent_ids ++ ["Cancel"],
        label: "Select agent to #{action}",
        render_as: &(&1)
      )
      |> case do
        "Cancel" -> nil
        id -> id
      end
    end
  end

  defp generate_agent_id do
    "agent_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
  end
end
