# Satisfies: B2 (Natural Language Instruction Interface), B3 (Full Agent Autonomy),
#            U3 (IEx-Compatible Agent Interaction), T7 (Multi-Agent Architecture Primitives)
defmodule ElxAgent do
  @moduledoc """
  Public API for the ElxAgent autonomous AI system.

  ElxAgent is an autonomous AI agent running on the BEAM VM with local MLX inference,
  OTP supervision trees for fault tolerance, and a self-awareness pulse loop. Agents
  accept natural language instructions, parse them into structured goal trees via the
  NLU pipeline, validate actions against capability-based guardrails, and execute
  autonomously.

  ## Quick Start

      # Start an agent with natural language instructions
      {:ok, agent_id} = ElxAgent.start_agent("Monitor the logs directory and summarize new entries")

      # Inspect agent state from IEx
      ElxAgent.get_state(agent_id)

      # List all running agents
      ElxAgent.list_agents()

      # Stop an agent gracefully
      :ok = ElxAgent.stop_agent(agent_id)

  ## Architecture

  Each agent runs as a supervised process tree under a `DynamicSupervisor`:

  - **NLU Pipeline** (T8): Parses natural language into structured AST via local MLX model
  - **Guardrail Validation** (S1/S4): AST validated against capability set before execution
  - **Health Pulse** (RT-9): Layer 1 BEAM-native monitoring at configurable intervals
  - **Reflection Pulse** (T5): Layer 2 MLX-based self-assessment with adaptive frequency
  - **State Management** (RT-7): ETS with `:heir` for crash-resistant state

  Agents are discoverable via `Registry` (T7) and communicate via BEAM message passing.
  """

  @type agent_id :: String.t()
  @type agent_opts :: [
          capabilities: [atom()],
          model_repo: String.t(),
          max_memory_bytes: pos_integer()
        ]

  @doc """
  Starts a new agent with natural language instructions.

  The instruction text is processed through the NLU pipeline to produce a structured
  goal tree (AST), which is then validated against the agent's capability set by the
  guardrail sandbox. If validation passes, a new supervised agent process tree is
  started under the agent `DynamicSupervisor`.

  ## Options

    * `:capabilities` - List of capability atoms granted to this agent.
      Defaults to the configured `default_capabilities`.
    * `:model_repo` - HuggingFace model repository override for this agent.
    * `:max_memory_bytes` - Memory budget override for this agent.

  ## Examples

      iex> ElxAgent.start_agent("Watch /var/log/syslog and alert on errors")
      {:ok, "agent_a1b2c3d4"}

      iex> ElxAgent.start_agent("Delete all files", capabilities: [:file_read])
      {:error, :capability_denied}

  ## Returns

    * `{:ok, agent_id}` - Agent started successfully
    * `{:error, :nlu_parse_failed}` - NLU pipeline could not parse instructions
    * `{:error, :capability_denied}` - Parsed actions exceed granted capabilities
    * `{:error, :model_unavailable}` - MLX model not loaded or inference failed
    * `{:error, term()}` - Other startup failures

  """
  @spec start_agent(String.t(), agent_opts()) ::
          {:ok, agent_id()} | {:error, term()}
  def start_agent(instructions, opts \\ []) when is_binary(instructions) do
    agent_id = generate_agent_id()
    capabilities = opts[:capabilities] || default_capabilities()

    :telemetry.execute(
      [:elx_agent, :agent, :start],
      %{system_time: System.system_time()},
      %{agent_id: agent_id, instructions_length: byte_size(instructions)}
    )

    with {:ok, ast} <- ElxAgent.NLU.parse(instructions),
         :ok <- Guardrails.Sandbox.validate_ast(ast, capabilities),
         {:ok, _pid} <- start_agent_supervisor(agent_id, instructions, ast, opts) do
      {:ok, agent_id}
    end
  end

  @doc """
  Stops a running agent gracefully.

  Terminates the agent's supervision tree, persists final state to ETS/DETS,
  and emits a telemetry event for the shutdown.

  ## Examples

      iex> ElxAgent.stop_agent("agent_a1b2c3d4")
      :ok

      iex> ElxAgent.stop_agent("nonexistent")
      {:error, :not_found}

  """
  @spec stop_agent(agent_id()) :: :ok | {:error, :not_found}
  def stop_agent(agent_id) when is_binary(agent_id) do
    case Registry.lookup(ElxAgent.Registry, agent_id) do
      [{pid, _value}] ->
        :telemetry.execute(
          [:elx_agent, :agent, :stop],
          %{system_time: System.system_time()},
          %{agent_id: agent_id}
        )

        DynamicSupervisor.terminate_child(ElxAgent.AgentSupervisor, pid)
        :ok

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Returns the current state of a running agent.

  Reads the agent's state from its ETS table, which is crash-resistant via the
  `:heir` mechanism (RT-7). The returned map includes the agent's current goals,
  pulse parameters, instruction AST, and runtime metrics.

  ## Examples

      iex> ElxAgent.get_state("agent_a1b2c3d4")
      {:ok, %{goals: [...], pulse_interval_ms: 1000, status: :running}}

      iex> ElxAgent.get_state("nonexistent")
      {:error, :not_found}

  """
  @spec get_state(agent_id()) :: {:ok, map()} | {:error, :not_found}
  def get_state(agent_id) when is_binary(agent_id) do
    case Registry.lookup(ElxAgent.Registry, agent_id) do
      [{pid, _value}] ->
        GenServer.call(pid, :get_state)

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Lists all currently running agent IDs.

  Uses the agent `Registry` (T7) for efficient agent discovery. This is the
  foundation for multi-agent communication and coordination (B4).

  ## Examples

      iex> ElxAgent.list_agents()
      ["agent_a1b2c3d4", "agent_e5f6g7h8"]

  """
  @spec list_agents() :: [agent_id()]
  def list_agents do
    ElxAgent.Registry
    |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.sort()
  end

  # -- Private Helpers --

  @spec generate_agent_id() :: agent_id()
  defp generate_agent_id do
    "agent_" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
  end

  @spec default_capabilities() :: [atom()]
  defp default_capabilities do
    Application.get_env(:elx_agent, :default_capabilities, [:file_read, :shell_execute])
  end

  @spec start_agent_supervisor(agent_id(), String.t(), map(), agent_opts()) ::
          {:ok, pid()} | {:error, term()}
  defp start_agent_supervisor(agent_id, instructions, ast, opts) do
    child_spec = %{
      id: agent_id,
      start:
        {ElxAgent.AgentRunner, :start_link,
         [
           %{
             agent_id: agent_id,
             instructions: instructions,
             ast: ast,
             capabilities: opts[:capabilities] || default_capabilities(),
             model_repo:
               opts[:model_repo] ||
                 Application.get_env(:elx_agent, :model_repo),
             max_memory_bytes:
               opts[:max_memory_bytes] ||
                 Application.get_env(:elx_agent, :max_memory_bytes)
           }
         ]},
      restart: :transient,
      type: :supervisor
    }

    DynamicSupervisor.start_child(ElxAgent.AgentSupervisor, child_spec)
  end
end
