defmodule Guardrails.AuditLogTest do
  use ExUnit.Case, async: false

  alias Guardrails.AuditLog
  alias Guardrails.AuditLog.Entry

  setup do
    tmp_dir = System.tmp_dir!()
    audit_path = Path.join(tmp_dir, "audit_log_test_#{System.unique_integer([:positive])}.dets")
    Application.put_env(:elx_agent, :audit_log_path, audit_path)

    # Stop the entire Guardrails application to prevent the supervisor from
    # restarting processes after we stop them (restart: :permanent).
    Application.stop(:guardrails)

    {:ok, pid} = start_supervised(AuditLog)

    on_exit(fn ->
      # The supervised process will be stopped by ExUnit, which closes DETS in terminate/2.
      # Clean up the file after.
      File.rm(audit_path)
      Application.ensure_all_started(:guardrails)
    end)

    %{audit_path: audit_path, pid: pid}
  end

  describe "log/5" do
    test "logs entries with auto-generated UUID" do
      AuditLog.log("agent-1", :file_read, %{path: "/tmp/test.txt"}, :allowed)

      # Give the cast time to process
      Process.sleep(50)

      entries = AuditLog.read_all()
      assert length(entries) == 1

      [entry] = entries
      assert %Entry{} = entry
      assert is_binary(entry.id)
      # UUID v4 format: 8-4-4-4-12 hex characters
      assert Regex.match?(~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/, entry.id)
      assert entry.agent_id == "agent-1"
      assert entry.action_type == :file_read
      assert entry.params == %{path: "/tmp/test.txt"}
      assert entry.result == :allowed
      assert entry.reason == nil
      assert %DateTime{} = entry.timestamp
    end

    test "logs denied entries with reason" do
      AuditLog.log("agent-2", :file_write, %{path: "/etc/passwd"}, :denied, "capability not granted")
      Process.sleep(50)

      [entry] = AuditLog.read_all()
      assert entry.result == :denied
      assert entry.reason == "capability not granted"
    end

    test "generates unique UUIDs for each entry" do
      for i <- 1..10 do
        AuditLog.log("agent-uuid", :file_read, %{index: i}, :allowed)
      end

      Process.sleep(100)

      entries = AuditLog.read_all()
      ids = Enum.map(entries, & &1.id)
      assert length(Enum.uniq(ids)) == 10
    end
  end

  describe "read_all/0" do
    test "returns entries sorted by timestamp ascending" do
      AuditLog.log("agent-sort", :file_read, %{step: 1}, :allowed)
      Process.sleep(10)
      AuditLog.log("agent-sort", :file_write, %{step: 2}, :allowed)
      Process.sleep(10)
      AuditLog.log("agent-sort", :file_delete, %{step: 3}, :denied, "not allowed")
      Process.sleep(50)

      entries = AuditLog.read_all()
      assert length(entries) == 3

      timestamps = Enum.map(entries, & &1.timestamp)

      assert timestamps ==
               Enum.sort(timestamps, {:asc, DateTime})
    end

    test "returns empty list when no entries" do
      assert AuditLog.read_all() == []
    end
  end

  describe "read_by_agent/1" do
    test "filters correctly by agent_id" do
      AuditLog.log("agent-alpha", :file_read, %{}, :allowed)
      AuditLog.log("agent-beta", :file_write, %{}, :allowed)
      AuditLog.log("agent-alpha", :shell_execute, %{}, :denied, "restricted")
      AuditLog.log("agent-beta", :file_read, %{}, :allowed)
      Process.sleep(100)

      alpha_entries = AuditLog.read_by_agent("agent-alpha")
      assert length(alpha_entries) == 2
      assert Enum.all?(alpha_entries, &(&1.agent_id == "agent-alpha"))

      beta_entries = AuditLog.read_by_agent("agent-beta")
      assert length(beta_entries) == 2
      assert Enum.all?(beta_entries, &(&1.agent_id == "agent-beta"))
    end

    test "returns empty list for unknown agent" do
      assert AuditLog.read_by_agent("nonexistent") == []
    end
  end

  describe "count/0" do
    test "returns correct count" do
      assert AuditLog.count() == 0

      AuditLog.log("agent-count", :file_read, %{}, :allowed)
      AuditLog.log("agent-count", :file_write, %{}, :denied)
      AuditLog.log("agent-count", :shell_execute, %{}, :allowed)
      Process.sleep(100)

      assert AuditLog.count() == 3
    end
  end

  describe "append-only invariant" do
    test "no delete or update functions exist on the module" do
      exported = AuditLog.__info__(:functions)
      function_names = Enum.map(exported, fn {name, _arity} -> name end)

      refute :delete in function_names
      refute :delete_all in function_names
      refute :update in function_names
      refute :remove in function_names
      refute :clear in function_names
      refute :purge in function_names
    end
  end
end
