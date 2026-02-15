defmodule ElxAgent.Pulse.Reflection do
  @moduledoc """
  Layer 2 Reflection Pulse - MLX-based self-assessment with adaptive scheduling.

  Satisfies: T5 (Adaptive Pulse), TN5 (Tiered Pulse L2), T3 (No Scheduler Blocking),
             TN7 (Hibernation)

  This GenServer periodically runs MLX inference to assess the agent's progress
  toward its goals and determine next actions. Unlike the Health pulse (Layer 1),
  this pulse USES the MLX model for self-reflection.

  ## Hibernation (TN7)

  When MLX inference is unavailable (model not loaded, GPU busy, etc.), the
  reflection pulse enters hibernation:

    - Process remains alive (no crash, no supervisor restart)
    - Reflection scheduling stops
    - Health pulse continues independently (RT-9)
    - `trigger/1` or `resume/1` can wake it to retry

  ## Adaptive Interval

  The reflection interval adapts based on result urgency:
    - Urgent insights (goal progress changes) -> shorter interval
    - Stable state -> longer interval (up to configured maximum)
  """

  use GenServer

  require Logger

  @default_min_interval_ms 1_000
  @default_max_interval_ms 30_000

  # ── Client API ──────────────────────────────────────────────────────

  @doc """
  Starts the Reflection Pulse for a specific agent.

  ## Options

    * `:agent_id` - The agent to reflect on (required)

  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    name = {:via, Registry, {ElxAgent.Registry, {agent_id, :reflection_pulse}}}
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Manually triggers a reflection cycle for the given agent.

  If the pulse is hibernated, this will attempt to wake it and run
  one reflection cycle.
  """
  @spec trigger(String.t()) :: :ok | {:error, :not_found}
  def trigger(agent_id) do
    case Registry.lookup(ElxAgent.Registry, {agent_id, :reflection_pulse}) do
      [{pid, _}] ->
        send(pid, :trigger_reflect)
        :ok

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Puts the reflection pulse into hibernation mode.

  The process stays alive but stops scheduling reflection cycles.
  """
  @spec hibernate(String.t()) :: :ok | {:error, :not_found}
  def hibernate(agent_id) do
    case Registry.lookup(ElxAgent.Registry, {agent_id, :reflection_pulse}) do
      [{pid, _}] ->
        GenServer.call(pid, :hibernate)

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Resumes the reflection pulse from hibernation if MLX is available.
  """
  @spec resume(String.t()) :: :ok | {:error, :not_found | :inference_unavailable}
  def resume(agent_id) do
    case Registry.lookup(ElxAgent.Registry, {agent_id, :reflection_pulse}) do
      [{pid, _}] ->
        GenServer.call(pid, :resume)

      [] ->
        {:error, :not_found}
    end
  end

  # ── Server Callbacks ────────────────────────────────────────────────

  @impl true
  def init(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)

    min_interval = Application.get_env(:elx_agent, :reflection_pulse_min_interval_ms, @default_min_interval_ms)
    max_interval = Application.get_env(:elx_agent, :reflection_pulse_max_interval_ms, @default_max_interval_ms)

    state = %{
      agent_id: agent_id,
      interval_ms: min_interval,
      min_interval_ms: min_interval,
      max_interval_ms: max_interval,
      status: :active,
      last_reflection: nil,
      consecutive_failures: 0
    }

    # Check if inference is available; if not, start in hibernated mode
    if ElxAgent.Inference.Serving.available?() do
      schedule_reflect(state.interval_ms)
      {:ok, state}
    else
      Logger.info("[Reflection #{agent_id}] MLX inference unavailable, starting in hibernated mode")
      {:ok, %{state | status: :hibernated}}
    end
  end

  @impl true
  def handle_call(:get_status, _from, state) do
    {:reply, {:ok, state.status}, state}
  end

  def handle_call(:hibernate, _from, state) do
    Logger.info("[Reflection #{state.agent_id}] Entering hibernation")

    :telemetry.execute(
      [:elx_agent, :agent, :hibernated],
      %{system_time: System.system_time(:nanosecond)},
      %{agent_id: state.agent_id, component: :reflection_pulse}
    )

    {:reply, :ok, %{state | status: :hibernated}}
  end

  def handle_call(:resume, _from, state) do
    if ElxAgent.Inference.Serving.available?() do
      Logger.info("[Reflection #{state.agent_id}] Resuming from hibernation")
      schedule_reflect(state.interval_ms)
      {:reply, :ok, %{state | status: :active, consecutive_failures: 0}}
    else
      {:reply, {:error, :inference_unavailable}, state}
    end
  end

  @impl true
  def handle_info(:reflect, %{status: :hibernated} = state) do
    # Ignore scheduled reflections while hibernated
    {:noreply, state}
  end

  def handle_info(:reflect, state) do
    new_state = perform_reflection(state)

    if new_state.status == :active do
      schedule_reflect(new_state.interval_ms)
    end

    {:noreply, new_state}
  end

  def handle_info(:trigger_reflect, state) do
    # Manual trigger always attempts reflection regardless of hibernation
    new_state = perform_reflection(%{state | status: :active})

    if new_state.status == :active do
      schedule_reflect(new_state.interval_ms)
    end

    {:noreply, new_state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ── Private Implementation ─────────────────────────────────────────

  defp perform_reflection(state) do
    if ElxAgent.Inference.Serving.available?() do
      do_reflect(state)
    else
      Logger.info("[Reflection #{state.agent_id}] MLX inference unavailable, entering hibernation")
      return_hibernated(state)
    end
  end

  defp do_reflect(state) do
    # Read agent's current state from ETS
    table_name = :"agent_#{state.agent_id}"

    goal_tree = read_ets(table_name, :goal_tree)
    agent_status = read_ets(table_name, :status)

    # Build reflection prompt
    prompt = build_reflection_prompt(goal_tree, agent_status, state.agent_id)

    start_time = System.monotonic_time(:millisecond)

    case ElxAgent.Inference.Serving.generate(prompt, max_tokens: 128, temperature: 0.3) do
      {:ok, response} ->
        duration_ms = System.monotonic_time(:millisecond) - start_time

        # Emit reflection telemetry
        :telemetry.execute(
          [:elx_agent, :pulse, :reflection],
          %{duration_ms: duration_ms, response_length: byte_size(response)},
          %{agent_id: state.agent_id, status: :completed}
        )

        # Parse response for actionable insights
        urgency = assess_urgency(response)
        new_interval = adapt_interval(urgency, state.min_interval_ms, state.max_interval_ms)

        if new_interval != state.interval_ms do
          :telemetry.execute(
            [:elx_agent, :pulse, :frequency_change],
            %{old_interval_ms: state.interval_ms, new_interval_ms: new_interval},
            %{agent_id: state.agent_id, source: :reflection_adaptive}
          )
        end

        Logger.debug("[Reflection #{state.agent_id}] Completed in #{duration_ms}ms, urgency=#{urgency}")

        %{state |
          last_reflection: DateTime.utc_now(),
          interval_ms: new_interval,
          consecutive_failures: 0,
          status: :active
        }

      {:error, reason} ->
        Logger.warning("[Reflection #{state.agent_id}] Inference failed: #{inspect(reason)}")

        new_failures = state.consecutive_failures + 1

        :telemetry.execute(
          [:elx_agent, :pulse, :reflection],
          %{duration_ms: 0, response_length: 0},
          %{agent_id: state.agent_id, status: :failed, reason: reason}
        )

        # After 3 consecutive failures, enter hibernation
        if new_failures >= 3 do
          return_hibernated(state)
        else
          %{state | consecutive_failures: new_failures}
        end
    end
  end

  defp return_hibernated(state) do
    %{state | status: :hibernated}
  end

  defp build_reflection_prompt(goal_tree, agent_status, agent_id) do
    goal_text = if goal_tree, do: inspect(goal_tree, limit: 500), else: "No goals set"
    status_text = if agent_status, do: Atom.to_string(agent_status), else: "unknown"

    """
    You are an autonomous agent (ID: #{agent_id}) performing self-reflection.
    Current status: #{status_text}
    Current goals: #{goal_text}

    Assess your current progress. Respond with:
    1. URGENCY: [low|medium|high] - How urgently should I act?
    2. NEXT_ACTION: What should I do next?
    3. GOAL_STATUS: Are my current goals still valid?

    Be concise. Respond in 2-3 sentences maximum.
    """
  end

  defp read_ets(table_name, key) do
    try do
      case :ets.lookup(table_name, key) do
        [{^key, value}] -> value
        [] -> nil
      end
    rescue
      ArgumentError -> nil
    end
  end

  defp assess_urgency(response) do
    response_lower = String.downcase(response)

    cond do
      String.contains?(response_lower, "high") -> :high
      String.contains?(response_lower, "medium") -> :medium
      true -> :low
    end
  end

  defp adapt_interval(urgency, min_interval, max_interval) do
    case urgency do
      :high -> min_interval
      :medium -> div(min_interval + max_interval, 2)
      :low -> max_interval
    end
  end

  defp schedule_reflect(interval_ms) do
    Process.send_after(self(), :reflect, interval_ms)
  end
end
