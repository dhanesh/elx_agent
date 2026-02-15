defmodule Guardrails.Sandbox do
  @moduledoc """
  Capability-based action mediator for agent operations.

  Satisfies: S4 (Action Sandboxing), S1 (Immutable Guardrails),
             RT-8 (Capability Mediator), S3 (Injection Prevention via AST validation)

  The agent NEVER executes actions directly. Every operation flows through this
  GenServer, which checks the agent's capability set before execution.

  All calls are synchronous (handle_call) because the caller needs the result
  to proceed. Each execution emits telemetry events for observability.
  """

  use GenServer

  alias Guardrails.Capabilities
  alias Guardrails.AuditLog
  alias Guardrails.CodeLoader

  @type agent_id :: String.t()
  @type action :: %{type: atom(), params: map()}

  # ── Client API ──────────────────────────────────────────────────────

  @doc "Starts the Sandbox GenServer with a registered name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Registers an agent with its capability set.

  The agent_id must be unique. If an agent with the same id is already
  registered, its capabilities are overwritten.
  """
  @spec register_agent(agent_id(), Capabilities.t()) :: :ok
  def register_agent(agent_id, %Capabilities{} = caps) do
    GenServer.call(__MODULE__, {:register_agent, agent_id, caps})
  end

  @doc "Removes an agent's capability registration."
  @spec unregister_agent(agent_id()) :: :ok
  def unregister_agent(agent_id) do
    GenServer.call(__MODULE__, {:unregister_agent, agent_id})
  end

  @doc """
  Executes an action on behalf of an agent, subject to capability checks.

  The action map must contain:
    - `:type` - one of the capability atoms (e.g. :file_read)
    - `:params` - a map of parameters specific to the action type

  Returns:
    - `{:ok, result}` if the action is allowed and succeeds
    - `{:error, reason}` if the action fails during execution
    - `{:error, :denied, message}` if the agent lacks the capability
    - `{:error, :unregistered}` if the agent is not registered
  """
  @spec execute(agent_id(), action()) ::
          {:ok, term()} | {:error, term()} | {:error, :denied, String.t()} | {:error, :unregistered}
  def execute(agent_id, %{type: _type, params: _params} = action) do
    GenServer.call(__MODULE__, {:execute, agent_id, action})
  end

  # ── Server Callbacks ────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    {:ok, %{capabilities_by_agent: %{}}}
  end

  @impl true
  def handle_call({:register_agent, agent_id, caps}, _from, state) do
    new_state = put_in(state, [:capabilities_by_agent, agent_id], caps)
    {:reply, :ok, new_state}
  end

  def handle_call({:unregister_agent, agent_id}, _from, state) do
    new_state = %{state | capabilities_by_agent: Map.delete(state.capabilities_by_agent, agent_id)}
    {:reply, :ok, new_state}
  end

  def handle_call({:execute, agent_id, action}, _from, state) do
    case Map.fetch(state.capabilities_by_agent, agent_id) do
      {:ok, caps} ->
        if Capabilities.allowed?(caps, action.type) do
          result = execute_action(action.type, action.params)

          AuditLog.log(agent_id, action.type, action.params, :allowed)

          emit_telemetry(agent_id, action, :allowed, result)

          case result do
            {:error, reason} -> {:reply, {:error, reason}, state}
            other -> {:reply, {:ok, other}, state}
          end
        else
          reason = "capability :#{action.type} not granted"
          AuditLog.log(agent_id, action.type, action.params, :denied, reason)
          emit_telemetry(agent_id, action, :denied, nil)

          {:reply, {:error, :denied, reason}, state}
        end

      :error ->
        {:reply, {:error, :unregistered}, state}
    end
  end

  # ── Private Action Executors ────────────────────────────────────────

  defp execute_action(:file_read, %{path: path}) do
    File.read(path)
  end

  defp execute_action(:file_write, %{path: path, content: content}) do
    File.write(path, content)
  end

  defp execute_action(:file_delete, %{path: path}) do
    File.rm(path)
  end

  defp execute_action(:shell_execute, %{command: command} = params) do
    args = Map.get(params, :args, [])

    {output, code} = System.cmd(command, args, stderr_to_stdout: true)
    %{output: output, exit_code: code}
  end

  defp execute_action(:code_reload, %{module: module, binary: binary}) do
    CodeLoader.load_module(module, binary)
  end

  defp execute_action(:ets_read, %{table: table, key: key}) do
    :ets.lookup(table, key)
  end

  defp execute_action(:ets_write, %{table: table, entry: entry}) do
    :ets.insert(table, entry)
  end

  defp execute_action(unknown_type, _params) do
    {:error, {:unknown_action_type, unknown_type}}
  end

  # ── Telemetry ───────────────────────────────────────────────────────

  defp emit_telemetry(agent_id, action, verdict, result) do
    :telemetry.execute(
      [:elx_agent, :action, :executed],
      %{system_time: System.system_time(:nanosecond)},
      %{
        agent_id: agent_id,
        action_type: action.type,
        verdict: verdict,
        result: result
      }
    )
  end
end
