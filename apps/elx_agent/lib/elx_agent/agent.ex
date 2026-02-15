defmodule ElxAgent.Agent do
  @moduledoc """
  Main agent GenServer. Each agent instance is a GenServer registered
  in `ElxAgent.Registry` with a unique agent ID.

  Satisfies: B3 (Full Autonomy), T4 (State Survives Crashes), U3 (IEx Compatible), RT-7

  ## State Architecture

  Heavy state lives in ETS (via `Guardrails.StateHolder`) for crash recovery.
  The GenServer state is intentionally minimal:

      %{id: String.t(), table: atom(), status: atom()}

  The ETS table stores:
    - `{:instructions, text}` - Original natural language instructions
    - `{:goal_tree, %GoalTree{}}` - Parsed NLU AST
    - `{:capabilities, %Capabilities{}}` - Granted capability set
    - `{:status, atom()}` - Current lifecycle status
    - `{:pulse_config, map()}` - Health/reflection pulse intervals
    - `{:conversation_history, list()}` - Interaction history
    - `{:metadata, map()}` - Timestamps and runtime metadata
  """

  use GenServer

  require Logger

  alias ElxAgent.NLU.GoalTree

  @type agent_id :: String.t()

  # ── Client API ──────────────────────────────────────────────────────

  @doc """
  Starts an agent GenServer and registers it in `ElxAgent.Registry`.

  ## Options

    * `:id` - Unique agent identifier (auto-generated if not provided)
    * `:instructions` - Natural language instructions for the agent
    * `:capabilities` - `%Guardrails.Capabilities{}` struct

  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    agent_id = Keyword.get_lazy(opts, :id, &generate_id/0)
    name = {:via, Registry, {ElxAgent.Registry, agent_id}}
    GenServer.start_link(__MODULE__, Keyword.put(opts, :id, agent_id), name: name)
  end

  @doc """
  Returns the full agent state by reading all entries from the ETS table.

  Looks up the agent process via the Registry, then reads from ETS directly
  (no GenServer bottleneck for reads).
  """
  @spec get_state(agent_id()) :: {:ok, map()} | {:error, :not_found}
  def get_state(agent_id) do
    case Registry.lookup(ElxAgent.Registry, agent_id) do
      [{pid, _}] ->
        GenServer.call(pid, :get_state)

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Executes an action through the Guardrails Sandbox on behalf of this agent.

  The action map must contain `:type` and `:params` keys.
  """
  @spec execute_action(agent_id(), atom(), map()) ::
          {:ok, term()} | {:error, term()}
  def execute_action(agent_id, action_type, params) do
    action = %{type: action_type, params: params}
    Guardrails.Sandbox.execute(agent_id, action)
  end

  @doc """
  Updates the agent's goal tree in ETS.
  """
  @spec update_goal_tree(agent_id(), GoalTree.t()) :: :ok | {:error, :not_found}
  def update_goal_tree(agent_id, %GoalTree{} = goal_tree) do
    case Registry.lookup(ElxAgent.Registry, agent_id) do
      [{pid, _}] ->
        GenServer.call(pid, {:update_goal_tree, goal_tree})

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Returns the agent_id from a running agent process.
  """
  @spec get_id(pid()) :: {:ok, agent_id()} | {:error, :not_agent}
  def get_id(pid) when is_pid(pid) do
    try do
      GenServer.call(pid, :get_id)
    catch
      :exit, _ -> {:error, :not_agent}
    end
  end

  @doc """
  Transitions the agent to `:hibernating` status (TN7).

  The agent process remains alive but stops active work. Health pulse
  continues; reflection pulse pauses.
  """
  @spec hibernate(agent_id()) :: :ok | {:error, :not_found}
  def hibernate(agent_id) do
    case Registry.lookup(ElxAgent.Registry, agent_id) do
      [{pid, _}] ->
        GenServer.call(pid, :hibernate)

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Resumes a hibernating agent back to `:running` status.
  """
  @spec resume(agent_id()) :: :ok | {:error, :not_found}
  def resume(agent_id) do
    case Registry.lookup(ElxAgent.Registry, agent_id) do
      [{pid, _}] ->
        GenServer.call(pid, :resume)

      [] ->
        {:error, :not_found}
    end
  end

  # ── Server Callbacks ────────────────────────────────────────────────

  @impl true
  def init(opts) do
    agent_id = Keyword.fetch!(opts, :id)
    instructions = Keyword.get(opts, :instructions, "")
    capabilities = Keyword.get(opts, :capabilities, Guardrails.Capabilities.new())

    table_name = :"agent_#{agent_id}"

    # Create ETS table via Guardrails.StateHolder for crash recovery (RT-7)
    {:ok, _tid} = Guardrails.StateHolder.create_table(table_name, self())

    # Register capabilities with the Guardrails Sandbox
    :ok = Guardrails.Sandbox.register_agent(agent_id, capabilities)

    # Store initial state in ETS
    health_interval = Application.get_env(:elx_agent, :health_pulse_interval_ms, 1_000)
    reflection_min = Application.get_env(:elx_agent, :reflection_pulse_min_interval_ms, 1_000)

    :ets.insert(table_name, {:instructions, instructions})
    :ets.insert(table_name, {:goal_tree, %GoalTree{}})
    :ets.insert(table_name, {:capabilities, capabilities})
    :ets.insert(table_name, {:status, :initializing})
    :ets.insert(table_name, {:pulse_config, %{health_interval_ms: health_interval, reflection_interval_ms: reflection_min}})
    :ets.insert(table_name, {:conversation_history, []})
    :ets.insert(table_name, {:metadata, %{started_at: DateTime.utc_now(), agent_id: agent_id}})

    state = %{id: agent_id, table: table_name, status: :initializing}

    # Parse instructions asynchronously to avoid blocking init
    if instructions != "" do
      parent = self()

      Task.Supervisor.start_child(ElxAgent.TaskSupervisor, fn ->
        result = ElxAgent.NLU.Pipeline.parse(instructions)
        send(parent, {:nlu_parse_result, result})
      end)
    end

    # Emit telemetry for agent start
    :telemetry.execute(
      [:elx_agent, :agent, :started],
      %{system_time: System.system_time(:nanosecond)},
      %{agent_id: agent_id}
    )

    # Transition to running
    :ets.insert(table_name, {:status, :running})
    state = %{state | status: :running}

    {:ok, state}
  end

  @impl true
  def handle_call(:get_state, _from, %{table: table} = state) do
    ets_state =
      :ets.tab2list(table)
      |> Map.new(fn {k, v} -> {k, v} end)

    {:reply, {:ok, ets_state}, state}
  end

  def handle_call({:update_goal_tree, goal_tree}, _from, %{table: table} = state) do
    :ets.insert(table, {:goal_tree, goal_tree})
    {:reply, :ok, state}
  end

  def handle_call(:get_id, _from, %{id: id} = state) do
    {:reply, {:ok, id}, state}
  end

  def handle_call(:hibernate, _from, %{table: table} = state) do
    :ets.insert(table, {:status, :hibernating})
    new_state = %{state | status: :hibernating}

    :telemetry.execute(
      [:elx_agent, :agent, :hibernated],
      %{system_time: System.system_time(:nanosecond)},
      %{agent_id: state.id}
    )

    {:reply, :ok, new_state}
  end

  def handle_call(:resume, _from, %{table: table} = state) do
    :ets.insert(table, {:status, :running})
    new_state = %{state | status: :running}
    {:reply, :ok, new_state}
  end

  @impl true
  def handle_info({:nlu_parse_result, {:ok, %GoalTree{} = goal_tree}}, %{table: table} = state) do
    :ets.insert(table, {:goal_tree, goal_tree})
    Logger.info("[Agent #{state.id}] NLU parse completed: goal=#{goal_tree.goal}")
    {:noreply, state}
  end

  def handle_info({:nlu_parse_result, {:error, reason}}, state) do
    Logger.warning("[Agent #{state.id}] NLU parse failed: #{inspect(reason)}")
    {:noreply, state}
  end

  def handle_info(:timeout, state) do
    # Idle timeout - could trigger hibernation logic
    Logger.debug("[Agent #{state.id}] Idle timeout received")
    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(reason, %{id: agent_id} = _state) do
    :telemetry.execute(
      [:elx_agent, :agent, :stopped],
      %{system_time: System.system_time(:nanosecond)},
      %{agent_id: agent_id, reason: reason}
    )

    # Unregister from Sandbox (best-effort)
    try do
      Guardrails.Sandbox.unregister_agent(agent_id)
    rescue
      _ -> :ok
    end

    :ok
  end

  # ── Private Helpers ─────────────────────────────────────────────────

  defp generate_id do
    :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
  end
end
