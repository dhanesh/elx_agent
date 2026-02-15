defmodule ElxAgent.Telemetry do
  @moduledoc """
  Telemetry event definitions and handler attachment for the ElxAgent system.

  Satisfies: O1 (Telemetry Monitoring), U1 (Observable State), RT-10 (Telemetry Events)

  This module centralizes all telemetry event definitions and provides a
  default Logger-based handler for development and debugging. Production
  deployments should attach their own handlers (e.g., Prometheus, StatsD)
  in addition to or instead of the default handlers.

  ## Event Naming Convention

  All events use the `[:elx_agent, ...]` prefix to avoid collisions with
  other applications in the BEAM VM.

  ## Usage

      # Attach default handlers (typically in Application.start/2)
      ElxAgent.Telemetry.attach_default_handlers()

      # Emit an event
      ElxAgent.Telemetry.emit([:elx_agent, :agent, :started], %{system_time: ...}, %{agent_id: "..."})

      # Get all defined event names
      ElxAgent.Telemetry.events()

  """

  require Logger

  # ── Event Definitions ───────────────────────────────────────────────

  @pulse_health [:elx_agent, :pulse, :health]
  @pulse_reflection [:elx_agent, :pulse, :reflection]
  @pulse_frequency_change [:elx_agent, :pulse, :frequency_change]
  @inference_start [:elx_agent, :inference, :start]
  @inference_stop [:elx_agent, :inference, :stop]
  @inference_model_loaded [:elx_agent, :inference, :model_loaded]
  @action_executed [:elx_agent, :action, :executed]
  @agent_started [:elx_agent, :agent, :started]
  @agent_stopped [:elx_agent, :agent, :stopped]
  @agent_hibernated [:elx_agent, :agent, :hibernated]
  @resource_alert [:elx_agent, :resource, :alert]

  @doc """
  Returns the list of all defined telemetry event names.

  Useful for attaching handlers to all events at once, or for
  documentation and testing purposes.
  """
  @spec events() :: [list(atom())]
  def events do
    [
      @pulse_health,
      @pulse_reflection,
      @pulse_frequency_change,
      @inference_start,
      @inference_stop,
      @inference_model_loaded,
      @action_executed,
      @agent_started,
      @agent_stopped,
      @agent_hibernated,
      @resource_alert
    ]
  end

  @doc """
  Attaches Logger-based handlers for all defined telemetry events.

  Each event is logged at `:info` level with the event name, measurements,
  and metadata. This is suitable for development and debugging; production
  systems should attach metric-exporting handlers.

  Returns `:ok`. Handlers are idempotent; calling this multiple times
  will not create duplicate handlers (previous handlers are detached first).
  """
  @spec attach_default_handlers() :: :ok
  def attach_default_handlers do
    # Detach existing handlers to prevent duplicates
    for event <- events() do
      handler_id = handler_id(event)
      :telemetry.detach(handler_id)
    end

    # Attach fresh handlers
    for event <- events() do
      :telemetry.attach(
        handler_id(event),
        event,
        &handle_event/4,
        nil
      )
    end

    :ok
  end

  @doc """
  Emits a telemetry event with the given measurements and metadata.

  This is a convenience wrapper around `:telemetry.execute/3`.

  ## Parameters

    * `event` - List of atoms forming the event name
    * `measurements` - Map of numeric measurements
    * `metadata` - Map of contextual metadata (default: `%{}`)

  """
  @spec emit(list(atom()), map(), map()) :: :ok
  def emit(event, measurements, metadata \\ %{}) when is_list(event) and is_map(measurements) do
    :telemetry.execute(event, measurements, metadata)
  end

  # ── Event Name Accessors ────────────────────────────────────────────

  @doc "Returns the pulse health event name: `[:elx_agent, :pulse, :health]`"
  @spec pulse_health() :: list(atom())
  def pulse_health, do: @pulse_health

  @doc "Returns the pulse reflection event name: `[:elx_agent, :pulse, :reflection]`"
  @spec pulse_reflection() :: list(atom())
  def pulse_reflection, do: @pulse_reflection

  @doc "Returns the pulse frequency change event name: `[:elx_agent, :pulse, :frequency_change]`"
  @spec pulse_frequency_change() :: list(atom())
  def pulse_frequency_change, do: @pulse_frequency_change

  @doc "Returns the inference start event name: `[:elx_agent, :inference, :start]`"
  @spec inference_start() :: list(atom())
  def inference_start, do: @inference_start

  @doc "Returns the inference stop event name: `[:elx_agent, :inference, :stop]`"
  @spec inference_stop() :: list(atom())
  def inference_stop, do: @inference_stop

  @doc "Returns the inference model loaded event name: `[:elx_agent, :inference, :model_loaded]`"
  @spec inference_model_loaded() :: list(atom())
  def inference_model_loaded, do: @inference_model_loaded

  @doc "Returns the action executed event name: `[:elx_agent, :action, :executed]`"
  @spec action_executed() :: list(atom())
  def action_executed, do: @action_executed

  @doc "Returns the agent started event name: `[:elx_agent, :agent, :started]`"
  @spec agent_started() :: list(atom())
  def agent_started, do: @agent_started

  @doc "Returns the agent stopped event name: `[:elx_agent, :agent, :stopped]`"
  @spec agent_stopped() :: list(atom())
  def agent_stopped, do: @agent_stopped

  @doc "Returns the agent hibernated event name: `[:elx_agent, :agent, :hibernated]`"
  @spec agent_hibernated() :: list(atom())
  def agent_hibernated, do: @agent_hibernated

  @doc "Returns the resource alert event name: `[:elx_agent, :resource, :alert]`"
  @spec resource_alert() :: list(atom())
  def resource_alert, do: @resource_alert

  # ── Private: Default Handler ────────────────────────────────────────

  defp handle_event(event, measurements, metadata, _config) do
    event_name = Enum.join(event, ".")

    Logger.info(
      "[Telemetry] #{event_name} | " <>
        "measurements=#{inspect(measurements, limit: 5)} | " <>
        "metadata=#{inspect(metadata, limit: 5)}"
    )
  end

  defp handler_id(event) do
    "elx_agent_default_" <> Enum.join(event, "_")
  end
end
