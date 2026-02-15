defmodule ElxAgent.AgentInstance do
  @moduledoc """
  Per-agent Supervisor that manages a single agent's process tree.

  Satisfies: T1 (OTP Supervision), TN5 (Tiered Pulse), O3 (Automatic Recovery)

  Each agent instance runs as a `:rest_for_one` supervised group containing:

    1. **ElxAgent.Agent** - The main agent GenServer (must start first)
    2. **ElxAgent.Pulse.Health** - Layer 1 BEAM-native health monitoring
    3. **ElxAgent.Pulse.Reflection** - Layer 2 MLX-based self-assessment

  The `:rest_for_one` strategy ensures that if the Agent crashes, both pulse
  processes are restarted (they depend on the agent's ETS table and Registry
  entry). If a pulse process crashes, only processes started after it restart.

  This module is started as a child of `ElxAgent.AgentSupervisor` (the
  DynamicSupervisor), enabling dynamic multi-agent scaling (B4).
  """

  use Supervisor

  @doc """
  Starts a per-agent supervision tree.

  ## Options

    * `:agent_id` - Unique agent identifier
    * `:instructions` - Natural language instructions
    * `:capabilities` - `%Guardrails.Capabilities{}` struct

  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    Supervisor.start_link(__MODULE__, opts, name: via(agent_id))
  end

  @doc """
  Returns a child specification compatible with DynamicSupervisor.
  """
  def child_spec(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)

    %{
      id: {__MODULE__, agent_id},
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      restart: :transient
    }
  end

  @impl true
  def init(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    instructions = Keyword.get(opts, :instructions, "")
    capabilities = Keyword.get(opts, :capabilities, Guardrails.Capabilities.new())

    children = [
      {ElxAgent.Agent,
       id: agent_id,
       instructions: instructions,
       capabilities: capabilities},
      {ElxAgent.Pulse.Health, agent_id: agent_id},
      {ElxAgent.Pulse.Reflection, agent_id: agent_id}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  # ── Private Helpers ─────────────────────────────────────────────────

  defp via(agent_id) do
    {:via, Registry, {ElxAgent.Registry, {agent_id, :instance_supervisor}}}
  end
end
