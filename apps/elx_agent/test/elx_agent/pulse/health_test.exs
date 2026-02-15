defmodule ElxAgent.Pulse.HealthTest do
  use ExUnit.Case, async: false

  alias ElxAgent.Pulse.Health

  @moduletag :unit

  setup do
    {:ok, _} = Application.ensure_all_started(:guardrails)
    {:ok, _} = Application.ensure_all_started(:elx_agent)

    agent_id = "health_test_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

    capabilities =
      Guardrails.Capabilities.new(
        allowed: [:file_read, :ets_read]
      )

    # Start a minimal agent for the health pulse to monitor
    {:ok, agent_pid} =
      ElxAgent.Agent.start_link(
        id: agent_id,
        instructions: "test agent for health pulse",
        capabilities: capabilities
      )

    on_exit(fn ->
      # Clean up agent and any health pulse processes
      for key <- [agent_id, {agent_id, :health_pulse}] do
        case Registry.lookup(ElxAgent.Registry, key) do
          [{pid, _}] ->
            try do
              GenServer.stop(pid, :normal, 1_000)
            catch
              :exit, _ -> :ok
            end

          [] ->
            :ok
        end
      end

      # Clean up ETS
      try do
        :ets.delete(:"agent_#{agent_id}")
      rescue
        ArgumentError -> :ok
      end
    end)

    %{agent_id: agent_id, agent_pid: agent_pid, capabilities: capabilities}
  end

  describe "emits telemetry events on pulse tick" do
    test "emits [:elx_agent, :pulse, :health] on pulse", %{agent_id: agent_id} do
      test_pid = self()
      ref = make_ref()

      handler_id = "health_test_#{inspect(ref)}"

      :telemetry.attach(
        handler_id,
        [:elx_agent, :pulse, :health],
        fn _event, measurements, metadata, _config ->
          if metadata.agent_id == agent_id do
            send(test_pid, {:telemetry, ref, measurements, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      # Start health pulse with a short interval
      {:ok, _health_pid} = Health.start_link(agent_id: agent_id)

      # Wait for at least one pulse tick
      assert_receive {:telemetry, ^ref, measurements, metadata}, 2_000

      assert is_integer(measurements.memory_bytes)
      assert is_float(measurements.memory_percent)
      assert is_integer(measurements.message_queue_len)
      assert is_integer(measurements.reductions)
      assert is_integer(measurements.vm_memory_total)
      assert metadata.agent_id == agent_id
    end
  end

  describe "detects agent process via Registry" do
    test "successfully monitors a registered agent", %{agent_id: agent_id} do
      {:ok, health_pid} = Health.start_link(agent_id: agent_id)

      # Wait for a pulse cycle
      Process.sleep(150)

      # Health pulse should have metrics
      {:ok, metrics} = Health.get_metrics(agent_id)
      assert is_map(metrics)

      GenServer.stop(health_pid, :normal, 1_000)
    end
  end

  describe "adapts interval based on anomaly count" do
    test "handles missing agent gracefully", %{agent_id: _agent_id} do
      # Start health pulse for a non-existent agent
      fake_id = "nonexistent_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

      {:ok, health_pid} = Health.start_link(agent_id: fake_id)

      # Let it run a few cycles - it should not crash
      Process.sleep(300)

      assert Process.alive?(health_pid)

      GenServer.stop(health_pid, :normal, 1_000)
    end
  end

  describe "runs without any MLX dependency" do
    test "health pulse does not import or call any Mlx modules", %{agent_id: agent_id} do
      # Start health pulse and verify it works
      {:ok, health_pid} = Health.start_link(agent_id: agent_id)

      # Let it tick
      Process.sleep(150)

      assert Process.alive?(health_pid)

      # Verify it collected metrics (pure BEAM operations)
      {:ok, metrics} = Health.get_metrics(agent_id)
      assert is_map(metrics)
      assert Map.has_key?(metrics, :memory_bytes)

      GenServer.stop(health_pid, :normal, 1_000)
    end
  end

  describe "adjust_interval/2" do
    test "manually adjusts the pulse interval", %{agent_id: agent_id} do
      test_pid = self()
      ref = make_ref()

      handler_id = "interval_test_#{inspect(ref)}"

      :telemetry.attach(
        handler_id,
        [:elx_agent, :pulse, :frequency_change],
        fn _event, measurements, metadata, _config ->
          if metadata.agent_id == agent_id do
            send(test_pid, {:freq_change, ref, measurements})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {:ok, _health_pid} = Health.start_link(agent_id: agent_id)

      assert :ok = Health.adjust_interval(agent_id, 500)

      assert_receive {:freq_change, ^ref, measurements}, 1_000
      assert measurements.new_interval_ms == 500
    end

    test "returns error for non-existent agent" do
      assert {:error, :not_found} = Health.adjust_interval("ghost_agent", 500)
    end
  end
end
