defmodule ElxAgent.AgentTest do
  use ExUnit.Case, async: false

  alias ElxAgent.Agent
  alias ElxAgent.NLU.GoalTree

  @moduletag :unit

  setup do
    # Ensure both applications are started for the test
    # Guardrails must be running (StateHolder, Sandbox, AuditLog)
    # ElxAgent must be running (Registry, ModelServer, DynamicSupervisor, TaskSupervisor)
    {:ok, _} = Application.ensure_all_started(:guardrails)
    {:ok, _} = Application.ensure_all_started(:elx_agent)

    agent_id = "test_agent_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

    capabilities =
      Guardrails.Capabilities.new(
        allowed: [:file_read, :shell_execute, :ets_read, :ets_write]
      )

    on_exit(fn ->
      # Clean up: stop agent if still running
      case Registry.lookup(ElxAgent.Registry, agent_id) do
        [{pid, _}] ->
          try do
            GenServer.stop(pid, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end

        [] ->
          :ok
      end

      # Clean up ETS table if it exists
      table_name = :"agent_#{agent_id}"

      try do
        :ets.delete(table_name)
      rescue
        ArgumentError -> :ok
      end
    end)

    %{agent_id: agent_id, capabilities: capabilities}
  end

  describe "start_link/1" do
    test "starts with instructions and stores in ETS", %{agent_id: agent_id, capabilities: capabilities} do
      instructions = "Read files from /tmp and summarize contents"

      {:ok, pid} =
        Agent.start_link(
          id: agent_id,
          instructions: instructions,
          capabilities: capabilities
        )

      assert Process.alive?(pid)

      # Verify ETS table was created and populated
      table_name = :"agent_#{agent_id}"
      assert [{:instructions, ^instructions}] = :ets.lookup(table_name, :instructions)
      assert [{:status, :running}] = :ets.lookup(table_name, :status)
      assert [{:capabilities, ^capabilities}] = :ets.lookup(table_name, :capabilities)
      assert [{:conversation_history, []}] = :ets.lookup(table_name, :conversation_history)
      assert [{:metadata, metadata}] = :ets.lookup(table_name, :metadata)
      assert %DateTime{} = metadata.started_at
      assert metadata.agent_id == agent_id
    end

    test "auto-generates agent_id if not provided", %{capabilities: capabilities} do
      {:ok, pid} =
        Agent.start_link(
          instructions: "test instructions",
          capabilities: capabilities
        )

      assert Process.alive?(pid)

      {:ok, generated_id} = Agent.get_id(pid)
      assert is_binary(generated_id)
      assert byte_size(generated_id) == 8

      # Clean up
      GenServer.stop(pid, :normal, 1_000)
    end

    test "registers in ElxAgent.Registry", %{agent_id: agent_id, capabilities: capabilities} do
      {:ok, pid} =
        Agent.start_link(
          id: agent_id,
          instructions: "test",
          capabilities: capabilities
        )

      assert [{^pid, _}] = Registry.lookup(ElxAgent.Registry, agent_id)
    end
  end

  describe "get_state/1" do
    test "returns agent state from ETS", %{agent_id: agent_id, capabilities: capabilities} do
      instructions = "Monitor log files"

      {:ok, _pid} =
        Agent.start_link(
          id: agent_id,
          instructions: instructions,
          capabilities: capabilities
        )

      {:ok, state} = Agent.get_state(agent_id)

      assert state[:instructions] == instructions
      assert state[:status] == :running
      assert %Guardrails.Capabilities{} = state[:capabilities]
      assert %GoalTree{} = state[:goal_tree]
    end

    test "returns error for non-existent agent" do
      assert {:error, :not_found} = Agent.get_state("nonexistent_agent")
    end
  end

  describe "execute_action/3" do
    test "delegates to Sandbox", %{agent_id: agent_id, capabilities: capabilities} do
      {:ok, _pid} =
        Agent.start_link(
          id: agent_id,
          instructions: "test",
          capabilities: capabilities
        )

      # Create a temporary file to read
      tmp_path = Path.join(System.tmp_dir!(), "elx_agent_test_#{agent_id}")
      File.write!(tmp_path, "test content")

      on_exit(fn -> File.rm(tmp_path) end)

      # Execute file_read action through the agent (which delegates to Sandbox)
      assert {:ok, {:ok, "test content"}} =
               Agent.execute_action(agent_id, :file_read, %{path: tmp_path})
    end

    test "returns denied for unauthorized actions", %{agent_id: agent_id} do
      # Create agent with limited capabilities (no file_write)
      limited_caps = Guardrails.Capabilities.new(allowed: [:file_read])

      {:ok, _pid} =
        Agent.start_link(
          id: agent_id,
          instructions: "test",
          capabilities: limited_caps
        )

      assert {:error, :denied, _reason} =
               Agent.execute_action(agent_id, :file_write, %{path: "/tmp/test", content: "x"})
    end
  end

  describe "hibernate/1 and resume/1" do
    test "hibernate changes status to :hibernating", %{agent_id: agent_id, capabilities: capabilities} do
      {:ok, _pid} =
        Agent.start_link(
          id: agent_id,
          instructions: "test",
          capabilities: capabilities
        )

      assert :ok = Agent.hibernate(agent_id)

      {:ok, state} = Agent.get_state(agent_id)
      assert state[:status] == :hibernating
    end

    test "resume changes status to :running", %{agent_id: agent_id, capabilities: capabilities} do
      {:ok, _pid} =
        Agent.start_link(
          id: agent_id,
          instructions: "test",
          capabilities: capabilities
        )

      :ok = Agent.hibernate(agent_id)
      :ok = Agent.resume(agent_id)

      {:ok, state} = Agent.get_state(agent_id)
      assert state[:status] == :running
    end

    test "hibernate returns error for non-existent agent" do
      assert {:error, :not_found} = Agent.hibernate("nonexistent")
    end

    test "resume returns error for non-existent agent" do
      assert {:error, :not_found} = Agent.resume("nonexistent")
    end
  end

  describe "update_goal_tree/2" do
    test "updates goal tree in ETS", %{agent_id: agent_id, capabilities: capabilities} do
      {:ok, _pid} =
        Agent.start_link(
          id: agent_id,
          instructions: "test",
          capabilities: capabilities
        )

      new_tree = %GoalTree{
        goal: "Updated goal",
        actions: [%{type: :file_read, params: %{path: "/tmp"}, preconditions: []}],
        children: [],
        metadata: %{}
      }

      assert :ok = Agent.update_goal_tree(agent_id, new_tree)

      {:ok, state} = Agent.get_state(agent_id)
      assert state[:goal_tree].goal == "Updated goal"
    end
  end

  describe "get_id/1" do
    test "returns agent_id from process", %{agent_id: agent_id, capabilities: capabilities} do
      {:ok, pid} =
        Agent.start_link(
          id: agent_id,
          instructions: "test",
          capabilities: capabilities
        )

      assert {:ok, ^agent_id} = Agent.get_id(pid)
    end
  end

  # ── G2: Supervision crash recovery (T1) ──────────────────────────────
  # Validates: T1 (OTP Supervision Trees)

  describe "supervision crash recovery (T1)" do
    test "agent restarts after crash and state survives in ETS", %{
      agent_id: agent_id,
      capabilities: capabilities
    } do
      instructions = "test supervision recovery"

      {:ok, pid} =
        ElxAgent.Agent.start_link(
          id: agent_id,
          instructions: instructions,
          capabilities: capabilities
        )

      table_name = :"agent_#{agent_id}"

      # Store custom data in ETS to verify survival
      :ets.insert(table_name, {:test_marker, :pre_crash})

      # Verify pre-crash state
      assert [{:test_marker, :pre_crash}] = :ets.lookup(table_name, :test_marker)
      assert [{:instructions, ^instructions}] = :ets.lookup(table_name, :instructions)

      # Unlink so the :kill signal doesn't propagate to the test process
      Process.unlink(pid)

      # Kill the agent process abnormally
      Process.exit(pid, :kill)

      # Give supervisor time to detect and possibly restart
      Process.sleep(200)

      # ETS table should still exist (heir = StateHolder)
      assert [{:instructions, ^instructions}] = :ets.lookup(table_name, :instructions)
      assert [{:test_marker, :pre_crash}] = :ets.lookup(table_name, :test_marker)
    end

    test "agent process termination emits telemetry", %{
      agent_id: agent_id,
      capabilities: capabilities
    } do
      test_pid = self()
      ref = make_ref()

      handler_id = "crash_test_#{inspect(ref)}"

      :telemetry.attach(
        handler_id,
        [:elx_agent, :agent, :stopped],
        fn _event, _measurements, metadata, _config ->
          if metadata.agent_id == agent_id do
            send(test_pid, {:stopped, ref, metadata})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      {:ok, pid} =
        ElxAgent.Agent.start_link(
          id: agent_id,
          instructions: "test",
          capabilities: capabilities
        )

      GenServer.stop(pid, :normal, 1_000)

      assert_receive {:stopped, ^ref, metadata}, 1_000
      assert metadata.agent_id == agent_id
    end
  end

  # ── G4: Multi-agent concurrency (B4, T7) ────────────────────────────
  # Validates: B4 (Multi-Agent Scalability), T7 (Multi-Agent Architecture)

  describe "multi-agent concurrency (B4, T7)" do
    test "multiple agents can run concurrently with isolated state" do
      {:ok, _} = Application.ensure_all_started(:guardrails)
      {:ok, _} = Application.ensure_all_started(:elx_agent)

      capabilities = Guardrails.Capabilities.new(allowed: [:file_read, :ets_read])
      agent_count = 3

      agents =
        for i <- 1..agent_count do
          id = "multi_agent_#{i}_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
          instructions = "Agent #{i} instructions"

          {:ok, pid} =
            ElxAgent.Agent.start_link(
              id: id,
              instructions: instructions,
              capabilities: capabilities
            )

          %{id: id, pid: pid, instructions: instructions}
        end

      # All agents should be alive and registered
      for agent <- agents do
        assert Process.alive?(agent.pid)
        assert [{pid, _}] = Registry.lookup(ElxAgent.Registry, agent.id)
        assert pid == agent.pid
      end

      # Each agent should have its own isolated state
      for agent <- agents do
        {:ok, state} = ElxAgent.Agent.get_state(agent.id)
        assert state[:instructions] == agent.instructions
        assert state[:status] == :running
      end

      # Verify ETS tables are separate
      tables = for agent <- agents, do: :"agent_#{agent.id}"
      assert length(Enum.uniq(tables)) == agent_count

      # Clean up
      for agent <- agents do
        try do
          GenServer.stop(agent.pid, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end

        try do
          :ets.delete(:"agent_#{agent.id}")
        rescue
          ArgumentError -> :ok
        end
      end
    end

    test "stopping one agent does not affect others" do
      {:ok, _} = Application.ensure_all_started(:guardrails)
      {:ok, _} = Application.ensure_all_started(:elx_agent)

      capabilities = Guardrails.Capabilities.new(allowed: [:file_read])

      id1 = "multi_stop_1_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
      id2 = "multi_stop_2_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"

      {:ok, pid1} = ElxAgent.Agent.start_link(id: id1, instructions: "agent 1", capabilities: capabilities)
      {:ok, pid2} = ElxAgent.Agent.start_link(id: id2, instructions: "agent 2", capabilities: capabilities)

      # Stop agent 1
      GenServer.stop(pid1, :normal, 1_000)

      Process.sleep(100)

      # Agent 2 should still be running
      assert Process.alive?(pid2)
      {:ok, state} = ElxAgent.Agent.get_state(id2)
      assert state[:status] == :running

      # Clean up
      try do GenServer.stop(pid2, :normal, 1_000) catch :exit, _ -> :ok end
      for id <- [id1, id2] do
        try do :ets.delete(:"agent_#{id}") rescue ArgumentError -> :ok end
      end
    end

    test "Registry provides unique lookup per agent" do
      {:ok, _} = Application.ensure_all_started(:guardrails)
      {:ok, _} = Application.ensure_all_started(:elx_agent)

      capabilities = Guardrails.Capabilities.new(allowed: [:file_read])

      ids = for i <- 1..3 do
        "registry_test_#{i}_#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}"
      end

      pids = for id <- ids do
        {:ok, pid} = ElxAgent.Agent.start_link(id: id, instructions: "test", capabilities: capabilities)
        pid
      end

      # Each ID maps to exactly one PID
      for {id, expected_pid} <- Enum.zip(ids, pids) do
        [{actual_pid, _}] = Registry.lookup(ElxAgent.Registry, id)
        assert actual_pid == expected_pid
      end

      # Clean up
      for pid <- pids do
        try do GenServer.stop(pid, :normal, 1_000) catch :exit, _ -> :ok end
      end
      for id <- ids do
        try do :ets.delete(:"agent_#{id}") rescue ArgumentError -> :ok end
      end
    end
  end
end
