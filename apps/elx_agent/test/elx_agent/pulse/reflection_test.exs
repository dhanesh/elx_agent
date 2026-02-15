# Validates: T5 (Adaptive Pulse), O2 (Graceful Degradation), TN7 (Hibernation)

defmodule ElxAgent.Pulse.ReflectionTest do
  use ExUnit.Case, async: false

  @moduletag :unit

  alias ElxAgent.Pulse.Reflection

  setup do
    {:ok, _} = Application.ensure_all_started(:guardrails)
    {:ok, _} = Application.ensure_all_started(:elx_agent)

    agent_id = "reflection_test_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
    capabilities = Guardrails.Capabilities.new(allowed: [:file_read, :ets_read])

    {:ok, _agent_pid} =
      ElxAgent.Agent.start_link(
        id: agent_id,
        instructions: "test agent for reflection pulse",
        capabilities: capabilities
      )

    on_exit(fn ->
      for key <- [agent_id, {agent_id, :reflection_pulse}] do
        case Registry.lookup(ElxAgent.Registry, key) do
          [{pid, _}] -> try do GenServer.stop(pid, :normal, 1_000) catch :exit, _ -> :ok end
          [] -> :ok
        end
      end

      try do
        :ets.delete(:"agent_#{agent_id}")
      rescue
        ArgumentError -> :ok
      end
    end)

    %{agent_id: agent_id}
  end

  describe "start_link/1" do
    test "starts in hibernated mode when inference unavailable", %{agent_id: agent_id} do
      {:ok, pid} = Reflection.start_link(agent_id: agent_id)

      assert Process.alive?(pid)
      assert {:ok, :hibernated} = GenServer.call(pid, :get_status)
    end

    test "process is alive and registered", %{agent_id: agent_id} do
      {:ok, pid} = Reflection.start_link(agent_id: agent_id)

      assert Process.alive?(pid)
      assert [{^pid, _}] = Registry.lookup(ElxAgent.Registry, {agent_id, :reflection_pulse})
    end
  end

  describe "hibernate/1" do
    test "hibernate returns :ok", %{agent_id: agent_id} do
      {:ok, _pid} = Reflection.start_link(agent_id: agent_id)

      assert :ok = Reflection.hibernate(agent_id)
    end

    test "hibernate emits telemetry event", %{agent_id: agent_id} do
      {:ok, _pid} = Reflection.start_link(agent_id: agent_id)

      test_pid = self()

      :telemetry.attach(
        "test-hibernate-#{agent_id}",
        [:elx_agent, :agent, :hibernated],
        fn event, measurements, metadata, _config ->
          send(test_pid, {:telemetry_event, event, measurements, metadata})
        end,
        nil
      )

      :ok = Reflection.hibernate(agent_id)

      assert_receive {:telemetry_event, [:elx_agent, :agent, :hibernated], _measurements,
                      metadata},
                     1_000

      assert metadata.agent_id == agent_id

      :telemetry.detach("test-hibernate-#{agent_id}")
    end
  end

  describe "resume/1" do
    test "resume returns error when inference unavailable", %{agent_id: agent_id} do
      {:ok, _pid} = Reflection.start_link(agent_id: agent_id)

      assert {:error, :inference_unavailable} = Reflection.resume(agent_id)
    end

    test "error for non-existent agent" do
      fake_id = "nonexistent_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

      assert {:error, :not_found} = Reflection.resume(fake_id)
    end
  end

  describe "trigger/1" do
    test "trigger returns :ok for existing agent", %{agent_id: agent_id} do
      {:ok, _pid} = Reflection.start_link(agent_id: agent_id)

      assert :ok = Reflection.trigger(agent_id)
    end

    test "trigger returns error for non-existent agent" do
      fake_id = "nonexistent_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

      assert {:error, :not_found} = Reflection.trigger(fake_id)
    end
  end

  describe "hibernation behavior" do
    test "process stays alive indefinitely while hibernated", %{agent_id: agent_id} do
      {:ok, pid} = Reflection.start_link(agent_id: agent_id)

      assert Process.alive?(pid)
      Process.sleep(200)
      assert Process.alive?(pid)

      assert {:ok, :hibernated} = GenServer.call(pid, :get_status)
    end

    test "no crash on scheduled :reflect while hibernated", %{agent_id: agent_id} do
      {:ok, pid} = Reflection.start_link(agent_id: agent_id)

      assert {:ok, :hibernated} = GenServer.call(pid, :get_status)

      send(pid, :reflect)

      Process.sleep(100)
      assert Process.alive?(pid)
      assert {:ok, :hibernated} = GenServer.call(pid, :get_status)
    end
  end
end
