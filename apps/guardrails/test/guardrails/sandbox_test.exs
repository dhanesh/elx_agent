defmodule Guardrails.SandboxTest do
  use ExUnit.Case, async: false

  alias Guardrails.Sandbox
  alias Guardrails.Capabilities
  alias Guardrails.AuditLog

  @agent_id "test-agent-sandbox"

  setup do
    # Use a unique DETS path per test run to avoid collisions
    tmp_dir = System.tmp_dir!()
    audit_path = Path.join(tmp_dir, "sandbox_test_audit_#{System.unique_integer([:positive])}.dets")
    Application.put_env(:elx_agent, :audit_log_path, audit_path)

    # Stop the entire Guardrails application to prevent the supervisor from
    # restarting processes after we stop them (restart: :permanent).
    Application.stop(:guardrails)

    {:ok, _pid} = start_supervised(Guardrails.AuditLog)
    {:ok, _pid} = start_supervised(Guardrails.StateHolder)
    {:ok, _pid} = start_supervised(Guardrails.Sandbox)

    on_exit(fn ->
      File.rm(audit_path)
      Application.ensure_all_started(:guardrails)
    end)

    %{audit_path: audit_path}
  end

  describe "register_agent/2" do
    test "registers agent with capabilities" do
      caps = Capabilities.new(allowed: [:file_read, :shell_execute])
      assert :ok = Sandbox.register_agent(@agent_id, caps)
    end

    test "overwrites capabilities for already-registered agent" do
      caps1 = Capabilities.new(allowed: [:file_read])
      caps2 = Capabilities.new(allowed: [:file_read, :file_write])

      assert :ok = Sandbox.register_agent(@agent_id, caps1)
      assert :ok = Sandbox.register_agent(@agent_id, caps2)

      # Write should now be allowed
      tmp = Path.join(System.tmp_dir!(), "sandbox_overwrite_test.txt")
      on_exit(fn -> File.rm(tmp) end)

      assert {:ok, :ok} =
               Sandbox.execute(@agent_id, %{
                 type: :file_write,
                 params: %{path: tmp, content: "hello"}
               })
    end
  end

  describe "execute/2" do
    test "executes allowed file_read action" do
      tmp = Path.join(System.tmp_dir!(), "sandbox_read_test.txt")
      File.write!(tmp, "guardrails test content")
      on_exit(fn -> File.rm(tmp) end)

      caps = Capabilities.new(allowed: [:file_read])
      Sandbox.register_agent(@agent_id, caps)

      assert {:ok, {:ok, "guardrails test content"}} =
               Sandbox.execute(@agent_id, %{type: :file_read, params: %{path: tmp}})
    end

    test "executes allowed file_write action" do
      tmp = Path.join(System.tmp_dir!(), "sandbox_write_test.txt")
      on_exit(fn -> File.rm(tmp) end)

      caps = Capabilities.new(allowed: [:file_write])
      Sandbox.register_agent(@agent_id, caps)

      assert {:ok, :ok} =
               Sandbox.execute(@agent_id, %{
                 type: :file_write,
                 params: %{path: tmp, content: "written by sandbox"}
               })

      assert File.read!(tmp) == "written by sandbox"
    end

    test "executes allowed shell_execute action" do
      caps = Capabilities.new(allowed: [:shell_execute])
      Sandbox.register_agent(@agent_id, caps)

      assert {:ok, %{output: output, exit_code: 0}} =
               Sandbox.execute(@agent_id, %{
                 type: :shell_execute,
                 params: %{command: "echo", args: ["hello"]}
               })

      assert String.trim(output) == "hello"
    end

    test "denies action when capability not granted" do
      caps = Capabilities.new(allowed: [:file_read])
      Sandbox.register_agent(@agent_id, caps)

      assert {:error, :denied, reason} =
               Sandbox.execute(@agent_id, %{
                 type: :file_write,
                 params: %{path: "/tmp/nope.txt", content: "denied"}
               })

      assert reason =~ "file_write"
      assert reason =~ "not granted"
    end

    test "denies action for explicitly denied capability" do
      caps =
        Capabilities.new(allowed: [:file_read, :file_write])
        |> Capabilities.deny(:file_write)

      Sandbox.register_agent(@agent_id, caps)

      assert {:error, :denied, _reason} =
               Sandbox.execute(@agent_id, %{
                 type: :file_write,
                 params: %{path: "/tmp/nope.txt", content: "denied"}
               })
    end

    test "returns error for unregistered agent" do
      assert {:error, :unregistered} =
               Sandbox.execute("nonexistent-agent", %{
                 type: :file_read,
                 params: %{path: "/tmp/any.txt"}
               })
    end

    test "returns error for unknown action type" do
      caps = Capabilities.new(allowed: [:teleport])
      Sandbox.register_agent(@agent_id, caps)

      assert {:error, {:unknown_action_type, :teleport}} =
               Sandbox.execute(@agent_id, %{type: :teleport, params: %{}})
    end
  end

  describe "audit trail integration" do
    test "logs all actions to audit trail" do
      caps = Capabilities.new(allowed: [:file_read])
      Sandbox.register_agent(@agent_id, caps)

      tmp = Path.join(System.tmp_dir!(), "sandbox_audit_test.txt")
      File.write!(tmp, "audit me")
      on_exit(fn -> File.rm(tmp) end)

      # Execute an allowed action
      Sandbox.execute(@agent_id, %{type: :file_read, params: %{path: tmp}})

      # Execute a denied action
      Sandbox.execute(@agent_id, %{type: :file_write, params: %{path: tmp, content: "nope"}})

      # Give the casts time to process
      Process.sleep(50)

      entries = AuditLog.read_all()
      assert length(entries) == 2

      allowed_entry = Enum.find(entries, &(&1.result == :allowed))
      denied_entry = Enum.find(entries, &(&1.result == :denied))

      assert allowed_entry.action_type == :file_read
      assert allowed_entry.agent_id == @agent_id

      assert denied_entry.action_type == :file_write
      assert denied_entry.agent_id == @agent_id
      assert denied_entry.reason =~ "not granted"
    end
  end

  describe "unregister_agent/1" do
    test "unregisters agent so subsequent executions fail" do
      caps = Capabilities.new(allowed: [:file_read])
      Sandbox.register_agent(@agent_id, caps)
      assert :ok = Sandbox.unregister_agent(@agent_id)

      assert {:error, :unregistered} =
               Sandbox.execute(@agent_id, %{type: :file_read, params: %{path: "/tmp/any.txt"}})
    end
  end
end
