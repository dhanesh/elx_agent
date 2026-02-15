defmodule Guardrails.CodeLoaderTest do
  use ExUnit.Case, async: false

  alias Guardrails.CodeLoader

  setup do
    # Ensure protected_namespaces config is set for tests
    Application.put_env(:elx_agent, :protected_namespaces, ["Guardrails"])
    :ok
  end

  describe "load_module/2" do
    test "allows loading modules in ElxAgent.Behaviors namespace" do
      # Compile a trivial module to get valid binary
      module_name = :"Elixir.ElxAgent.Behaviors.TestBehavior#{System.unique_integer([:positive])}"

      code =
        quote do
          defmodule unquote(module_name) do
            def hello, do: :world
          end
        end

      [{^module_name, binary}] = Code.compile_quoted(code)

      # Purge the module so load_module can load it fresh
      :code.purge(module_name)
      :code.delete(module_name)

      assert :ok = CodeLoader.load_module(module_name, binary)

      # Verify the module is loaded and callable
      assert module_name.hello() == :world

      # Cleanup
      :code.purge(module_name)
      :code.delete(module_name)
    end

    test "rejects loading modules in Guardrails namespace" do
      # We don't need valid binary since namespace check happens first
      module_name = :"Elixir.Guardrails.EvilModule"
      binary = <<>>

      assert {:error, :restricted_namespace, reason} =
               CodeLoader.load_module(module_name, binary)

      assert reason =~ "Cannot modify guardrail modules"
    end

    test "rejects loading modules in protected namespaces from config" do
      # Add a custom protected namespace
      Application.put_env(:elx_agent, :protected_namespaces, ["Guardrails", "CriticalSystem"])

      module_name = :"Elixir.CriticalSystem.CoreModule"
      binary = <<>>

      assert {:error, :restricted_namespace, reason} =
               CodeLoader.load_module(module_name, binary)

      assert reason =~ "protected namespace"

      # Reset config
      Application.put_env(:elx_agent, :protected_namespaces, ["Guardrails"])
    end

    test "rejects loading modules outside allowed namespaces" do
      module_name = :"Elixir.SomeRandomModule"
      binary = <<>>

      assert {:error, :restricted_namespace, reason} =
               CodeLoader.load_module(module_name, binary)

      assert reason =~ "not in an allowed namespace"
    end
  end

  describe "allowed_namespace?/1" do
    test "returns true for ElxAgent.Behaviors modules" do
      assert CodeLoader.allowed_namespace?(:"Elixir.ElxAgent.Behaviors.MyBehavior")
      assert CodeLoader.allowed_namespace?(:"Elixir.ElxAgent.Behaviors.Nested.Module")
    end

    test "returns false for Guardrails modules" do
      refute CodeLoader.allowed_namespace?(:"Elixir.Guardrails.Sandbox")
      refute CodeLoader.allowed_namespace?(:"Elixir.Guardrails.AuditLog")
    end

    test "returns false for arbitrary modules" do
      refute CodeLoader.allowed_namespace?(:"Elixir.SomeOtherModule")
      refute CodeLoader.allowed_namespace?(:"Elixir.ElxAgent.Core")
    end

    test "returns false for protected namespace modules" do
      Application.put_env(:elx_agent, :protected_namespaces, ["Guardrails", "Kernel"])
      refute CodeLoader.allowed_namespace?(:"Elixir.Kernel.SpecialForms")
      Application.put_env(:elx_agent, :protected_namespaces, ["Guardrails"])
    end
  end

  describe "protected_namespace?/1" do
    test "returns true for Guardrails modules" do
      assert CodeLoader.protected_namespace?(:"Elixir.Guardrails.Sandbox")
      assert CodeLoader.protected_namespace?(:"Elixir.Guardrails.AuditLog")
      assert CodeLoader.protected_namespace?(:"Elixir.Guardrails.CodeLoader")
    end

    test "returns false for ElxAgent.Behaviors modules" do
      refute CodeLoader.protected_namespace?(:"Elixir.ElxAgent.Behaviors.MyBehavior")
    end

    test "returns true for custom protected namespaces from config" do
      Application.put_env(:elx_agent, :protected_namespaces, ["Guardrails", "Restricted"])
      assert CodeLoader.protected_namespace?(:"Elixir.Restricted.SomeModule")
      Application.put_env(:elx_agent, :protected_namespaces, ["Guardrails"])
    end
  end
end
