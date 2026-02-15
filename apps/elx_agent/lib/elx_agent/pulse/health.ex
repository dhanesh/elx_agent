defmodule ElxAgent.Pulse.Health do
  @moduledoc """
  Layer 1 Health Pulse - BEAM-native process monitoring with zero MLX dependency.

  Satisfies: T3 (No Scheduler Blocking), T5 (Adaptive Pulse), TN5 (Tiered Pulse L1),
             RT-9 (No MLX Dependency), O1 (Telemetry), O4 (Resource Alerting)

  This GenServer runs on a self-scheduling timer via `Process.send_after/3`.
  It monitors the agent's BEAM process health using only native BEAM operations:

    - `Process.info/2` for process memory, message queue length, reductions
    - `:erlang.memory/0` for VM-wide memory usage
    - ETS counter reads for error tracking

  ## Adaptive Interval

  The pulse interval adapts based on anomaly detection:
    - More anomalies detected -> shorter interval (more frequent checks, min 100ms)
    - Stable state -> longer interval (up to configured maximum)

  When anomaly count exceeds a threshold, the health pulse triggers the
  reflection pulse for deeper MLX-based analysis.
  """

  use GenServer

  require Logger

  @anomaly_threshold 5
  @min_interval_ms 100
  @memory_alert_threshold 0.8

  @type metrics :: %{
          memory_bytes: non_neg_integer(),
          memory_percent: float(),
          message_queue_len: non_neg_integer(),
          reductions: non_neg_integer(),
          vm_memory_total: non_neg_integer(),
          timestamp: DateTime.t()
        }

  # ── Client API ──────────────────────────────────────────────────────

  @doc """
  Starts the Health Pulse for a specific agent.

  ## Options

    * `:agent_id` - The agent to monitor (required)

  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    name = {:via, Registry, {ElxAgent.Registry, {agent_id, :health_pulse}}}
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Returns the latest health metrics for the given agent.
  """
  @spec get_metrics(String.t()) :: {:ok, metrics()} | {:error, :not_found}
  def get_metrics(agent_id) do
    case Registry.lookup(ElxAgent.Registry, {agent_id, :health_pulse}) do
      [{pid, _}] ->
        GenServer.call(pid, :get_metrics)

      [] ->
        {:error, :not_found}
    end
  end

  @doc """
  Manually adjusts the pulse interval for the given agent.
  """
  @spec adjust_interval(String.t(), pos_integer()) :: :ok | {:error, :not_found}
  def adjust_interval(agent_id, new_interval_ms) when is_integer(new_interval_ms) and new_interval_ms > 0 do
    case Registry.lookup(ElxAgent.Registry, {agent_id, :health_pulse}) do
      [{pid, _}] ->
        GenServer.call(pid, {:adjust_interval, new_interval_ms})

      [] ->
        {:error, :not_found}
    end
  end

  # ── Server Callbacks ────────────────────────────────────────────────

  @impl true
  def init(opts) do
    agent_id = Keyword.fetch!(opts, :agent_id)
    interval_ms = Application.get_env(:elx_agent, :health_pulse_interval_ms, 1_000)
    max_memory = Application.get_env(:elx_agent, :max_memory_bytes, 4 * 1024 * 1024 * 1024)

    state = %{
      agent_id: agent_id,
      interval_ms: interval_ms,
      max_interval_ms: interval_ms,
      max_memory_bytes: max_memory,
      metrics_history: [],
      anomaly_count: 0,
      latest_metrics: nil
    }

    # Schedule the first pulse
    schedule_pulse(state.interval_ms)

    {:ok, state}
  end

  @impl true
  def handle_call(:get_metrics, _from, state) do
    case state.latest_metrics do
      nil -> {:reply, {:ok, %{}}, state}
      metrics -> {:reply, {:ok, metrics}, state}
    end
  end

  def handle_call({:adjust_interval, new_interval_ms}, _from, state) do
    new_state = %{state | interval_ms: new_interval_ms}

    :telemetry.execute(
      [:elx_agent, :pulse, :frequency_change],
      %{old_interval_ms: state.interval_ms, new_interval_ms: new_interval_ms},
      %{agent_id: state.agent_id, source: :manual}
    )

    {:reply, :ok, new_state}
  end

  @impl true
  def handle_info(:pulse, state) do
    new_state = perform_health_check(state)
    schedule_pulse(new_state.interval_ms)
    {:noreply, new_state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ── Private Implementation ─────────────────────────────────────────

  defp perform_health_check(state) do
    case find_agent_pid(state.agent_id) do
      {:ok, agent_pid} ->
        collect_and_evaluate_metrics(state, agent_pid)

      :error ->
        handle_agent_not_found(state)
    end
  end

  defp find_agent_pid(agent_id) do
    case Registry.lookup(ElxAgent.Registry, agent_id) do
      [{pid, _}] when is_pid(pid) ->
        if Process.alive?(pid), do: {:ok, pid}, else: :error

      _ ->
        :error
    end
  end

  defp collect_and_evaluate_metrics(state, agent_pid) do
    info = Process.info(agent_pid, [:memory, :message_queue_len, :reductions])

    case info do
      nil ->
        handle_agent_not_found(state)

      info_list ->
        memory_bytes = Keyword.get(info_list, :memory, 0)
        message_queue_len = Keyword.get(info_list, :message_queue_len, 0)
        reductions = Keyword.get(info_list, :reductions, 0)
        vm_memory = :erlang.memory(:total)
        memory_percent = if state.max_memory_bytes > 0, do: memory_bytes / state.max_memory_bytes, else: 0.0

        metrics = %{
          memory_bytes: memory_bytes,
          memory_percent: memory_percent,
          message_queue_len: message_queue_len,
          reductions: reductions,
          vm_memory_total: vm_memory,
          timestamp: DateTime.utc_now()
        }

        # Emit health telemetry
        :telemetry.execute(
          [:elx_agent, :pulse, :health],
          %{
            memory_bytes: memory_bytes,
            memory_percent: memory_percent,
            message_queue_len: message_queue_len,
            reductions: reductions,
            vm_memory_total: vm_memory
          },
          %{agent_id: state.agent_id}
        )

        # Check for resource alerts (O4)
        if memory_percent > @memory_alert_threshold do
          :telemetry.execute(
            [:elx_agent, :resource, :alert],
            %{memory_percent: memory_percent, memory_bytes: memory_bytes},
            %{agent_id: state.agent_id, alert_type: :memory_high}
          )

          Logger.warning("[Health #{state.agent_id}] Memory alert: #{Float.round(memory_percent * 100, 1)}% of budget")
        end

        # Detect anomalies (high message queue, memory spikes)
        anomaly_detected = message_queue_len > 100 or memory_percent > @memory_alert_threshold
        new_anomaly_count = if anomaly_detected, do: state.anomaly_count + 1, else: max(state.anomaly_count - 1, 0)

        # Trigger reflection if anomalies persist
        if new_anomaly_count > @anomaly_threshold do
          trigger_reflection(state.agent_id)
        end

        # Adapt interval: more anomalies -> shorter interval
        new_interval = adapt_interval(new_anomaly_count, state.max_interval_ms)

        if new_interval != state.interval_ms do
          :telemetry.execute(
            [:elx_agent, :pulse, :frequency_change],
            %{old_interval_ms: state.interval_ms, new_interval_ms: new_interval},
            %{agent_id: state.agent_id, source: :adaptive}
          )
        end

        # Keep last 10 metrics for history
        history = Enum.take([metrics | state.metrics_history], 10)

        %{state |
          latest_metrics: metrics,
          metrics_history: history,
          anomaly_count: new_anomaly_count,
          interval_ms: new_interval
        }
    end
  end

  defp handle_agent_not_found(state) do
    new_anomaly_count = state.anomaly_count + 1

    Logger.debug("[Health #{state.agent_id}] Agent process not found, anomaly_count=#{new_anomaly_count}")

    new_interval = adapt_interval(new_anomaly_count, state.max_interval_ms)

    %{state | anomaly_count: new_anomaly_count, interval_ms: new_interval}
  end

  defp adapt_interval(anomaly_count, max_interval_ms) do
    # Linear reduction: each anomaly reduces interval by 10%, min 100ms
    reduction_factor = max(1.0 - anomaly_count * 0.1, 0.0)
    interval = round(max_interval_ms * reduction_factor)
    max(interval, @min_interval_ms)
  end

  defp trigger_reflection(agent_id) do
    # Best-effort trigger - don't crash if reflection pulse is not running
    try do
      ElxAgent.Pulse.Reflection.trigger(agent_id)
    rescue
      _ -> :ok
    end
  end

  defp schedule_pulse(interval_ms) do
    Process.send_after(self(), :pulse, interval_ms)
  end
end
