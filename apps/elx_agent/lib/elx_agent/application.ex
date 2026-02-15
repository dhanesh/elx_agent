defmodule ElxAgent.Application do
  @moduledoc """
  OTP Application for the ElxAgent autonomous agent layer.

  Satisfies: T1 (OTP Supervision), T7 (Multi-Agent Primitives), B4 (Multi-Agent Scaling), RT-4

  This application starts the core infrastructure for running autonomous agents:

    1. **Registry** - Unique-key registry for agent process discovery (T7)
    2. **ModelServer** - Singleton model lifecycle manager; loads weights once (TN6)
    3. **AgentSupervisor** - DynamicSupervisor for spawning per-agent supervision trees
    4. **TaskSupervisor** - Task.Supervisor for fire-and-forget async work

  Nx.Serving is NOT started here. ModelServer starts inference capabilities
  after the model has been loaded into memory.

  Supervision strategy is `:one_for_one` because each child is independently
  recoverable. The Registry crash should not tear down the ModelServer, and
  a ModelServer crash should not kill running agents.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: ElxAgent.Registry},
      ElxAgent.Inference.ModelServer,
      {DynamicSupervisor, name: ElxAgent.AgentSupervisor, strategy: :one_for_one},
      {Task.Supervisor, name: ElxAgent.TaskSupervisor}
    ]

    opts = [
      strategy: :one_for_one,
      name: ElxAgent.Supervisor,
      max_restarts: 5,
      max_seconds: 10
    ]

    Supervisor.start_link(children, opts)
  end
end
