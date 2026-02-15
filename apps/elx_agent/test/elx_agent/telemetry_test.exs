# Validates: O4 (Telemetry Observability), O1 (Telemetry Monitoring), RT-10

defmodule ElxAgent.TelemetryTest do
  use ExUnit.Case, async: false

  @moduletag :unit

  alias ElxAgent.Telemetry

  setup do
    {:ok, _} = Application.ensure_all_started(:guardrails)
    {:ok, _} = Application.ensure_all_started(:elx_agent)

    on_exit(fn ->
      :telemetry.list_handlers([])
      |> Enum.filter(fn %{id: id} -> String.starts_with?("#{id}", "test-telemetry-") end)
      |> Enum.each(fn %{id: id} -> :telemetry.detach(id) end)
    end)

    :ok
  end

  describe "events/0" do
    test "returns exactly 11 events" do
      events = Telemetry.events()

      assert length(events) == 11
    end

    test "all events start with [:elx_agent, ...]" do
      events = Telemetry.events()

      Enum.each(events, fn event ->
        assert is_list(event)
        assert hd(event) == :elx_agent
      end)
    end
  end

  describe "event accessors" do
    test "pulse_health/0 returns correct event name" do
      assert Telemetry.pulse_health() == [:elx_agent, :pulse, :health]
    end

    test "pulse_reflection/0 returns correct event name" do
      assert Telemetry.pulse_reflection() == [:elx_agent, :pulse, :reflection]
    end

    test "all 11 accessors return valid lists" do
      accessors = [
        :pulse_health,
        :pulse_reflection,
        :pulse_frequency_change,
        :inference_start,
        :inference_stop,
        :inference_model_loaded,
        :action_executed,
        :agent_started,
        :agent_stopped,
        :agent_hibernated,
        :resource_alert
      ]

      Enum.each(accessors, fn accessor ->
        event = apply(Telemetry, accessor, [])
        assert is_list(event)
        assert hd(event) == :elx_agent
      end)
    end
  end

  describe "emit/3" do
    test "emits event receivable by :telemetry handler" do
      test_pid = self()
      event_name = [:elx_agent, :test, :event]

      :telemetry.attach(
        "test-telemetry-emit",
        event_name,
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry_received, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit(event_name, %{value: 42}, %{key: "test"})

      assert_receive {:telemetry_received, ^event_name, %{value: 42}, %{key: "test"}}, 1_000

      :telemetry.detach("test-telemetry-emit")
    end

    test "default metadata is empty map" do
      test_pid = self()
      event_name = [:elx_agent, :test, :default_meta]

      :telemetry.attach(
        "test-telemetry-default-meta",
        event_name,
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry_received, event, measurements, metadata})
        end,
        nil
      )

      Telemetry.emit(event_name, %{count: 1})

      assert_receive {:telemetry_received, ^event_name, %{count: 1}, metadata}, 1_000
      assert metadata == %{}

      :telemetry.detach("test-telemetry-default-meta")
    end
  end

  describe "attach_default_handlers/0" do
    test "attaches handlers for all events" do
      Telemetry.attach_default_handlers()

      handlers = :telemetry.list_handlers([])
      handler_ids = Enum.map(handlers, fn %{id: id} -> id end)

      assert "elx_agent_default_elx_agent_pulse_health" in handler_ids
      assert "elx_agent_default_elx_agent_pulse_reflection" in handler_ids
      assert "elx_agent_default_elx_agent_pulse_frequency_change" in handler_ids
      assert "elx_agent_default_elx_agent_inference_start" in handler_ids
      assert "elx_agent_default_elx_agent_inference_stop" in handler_ids
      assert "elx_agent_default_elx_agent_inference_model_loaded" in handler_ids
      assert "elx_agent_default_elx_agent_action_executed" in handler_ids
      assert "elx_agent_default_elx_agent_agent_started" in handler_ids
      assert "elx_agent_default_elx_agent_agent_stopped" in handler_ids
      assert "elx_agent_default_elx_agent_agent_hibernated" in handler_ids
      assert "elx_agent_default_elx_agent_resource_alert" in handler_ids
    end

    test "idempotent (calling twice doesn't duplicate)" do
      Telemetry.attach_default_handlers()
      initial_count = length(:telemetry.list_handlers([]))

      Telemetry.attach_default_handlers()
      second_count = length(:telemetry.list_handlers([]))

      assert initial_count == second_count
    end
  end
end
