defmodule Guardrails.StateHolderTest do
  use ExUnit.Case, async: false

  alias Guardrails.StateHolder

  setup do
    # Stop the entire Guardrails application to prevent the supervisor from
    # restarting the process after we stop it (restart: :permanent).
    Application.stop(:guardrails)

    {:ok, _pid} = start_supervised(StateHolder)

    on_exit(fn ->
      Application.ensure_all_started(:guardrails)
    end)

    :ok
  end

  describe "create_table/2" do
    test "creates ETS table with heir set to StateHolder" do
      table_name = :"test_table_#{System.unique_integer([:positive])}"

      assert {:ok, _tid} = StateHolder.create_table(table_name, self())

      # Verify the table exists and is accessible
      :ets.insert(table_name, {:key, "value"})
      assert [{:key, "value"}] = :ets.lookup(table_name, :key)

      # Verify heir is set to StateHolder
      heir_info = :ets.info(table_name, :heir)
      assert heir_info == Process.whereis(StateHolder)

      # Cleanup
      :ets.delete(table_name)
    end

    test "table is owned by the agent_pid" do
      table_name = :"test_owner_#{System.unique_integer([:positive])}"

      {:ok, _tid} = StateHolder.create_table(table_name, self())

      owner = :ets.info(table_name, :owner)
      assert owner == self()

      :ets.delete(table_name)
    end
  end

  describe "ETS heir transfer" do
    test "receives table ownership when creating process dies" do
      table_name = :"test_heir_#{System.unique_integer([:positive])}"

      # Spawn a short-lived process that creates the table, inserts data, then dies
      test_pid = self()

      pid =
        spawn(fn ->
          receive do
            {:create, tname} ->
              {:ok, _tid} = StateHolder.create_table(tname, self())
              :ets.insert(tname, {:preserved, "data"})
              send(test_pid, :table_created)

              receive do
                :die -> :ok
              end
          end
        end)

      send(pid, {:create, table_name})
      assert_receive :table_created, 1000

      # Verify owner is the spawned process
      assert :ets.info(table_name, :owner) == pid

      # Kill the process
      Process.exit(pid, :kill)
      Process.sleep(100)

      # StateHolder should now hold the table
      held = StateHolder.held_tables()
      assert table_name in held

      # Data should still be there
      assert [{:preserved, "data"}] = :ets.lookup(table_name, :preserved)

      # Cleanup - reclaim then delete
      {:ok, _tid} = StateHolder.reclaim(table_name)
      :ets.delete(table_name)
    end
  end

  describe "reclaim/1" do
    test "transfers table back to caller" do
      table_name = :"test_reclaim_#{System.unique_integer([:positive])}"

      # Create a process that makes the table, puts data in it, then dies
      test_pid = self()

      pid =
        spawn(fn ->
          receive do
            {:create, tname} ->
              {:ok, _tid} = StateHolder.create_table(tname, self())
              :ets.insert(tname, {:key, "survives crash"})
              send(test_pid, :ready)

              receive do
                :die -> :ok
              end
          end
        end)

      send(pid, {:create, table_name})
      assert_receive :ready, 1000

      # Kill the process so StateHolder inherits
      Process.exit(pid, :kill)
      Process.sleep(100)

      assert table_name in StateHolder.held_tables()

      # Reclaim the table
      assert {:ok, _tid} = StateHolder.reclaim(table_name)

      # Now we own it
      assert :ets.info(table_name, :owner) == self()
      assert [{:key, "survives crash"}] = :ets.lookup(table_name, :key)

      # Heir should be re-set to StateHolder
      assert :ets.info(table_name, :heir) == Process.whereis(StateHolder)

      # Should no longer be in held tables
      refute table_name in StateHolder.held_tables()

      :ets.delete(table_name)
    end

    test "returns error for non-held tables" do
      assert {:error, :not_found} = StateHolder.reclaim(:nonexistent_table)
    end
  end

  describe "held_tables/0" do
    test "returns empty list when no tables are held" do
      assert StateHolder.held_tables() == []
    end
  end
end
