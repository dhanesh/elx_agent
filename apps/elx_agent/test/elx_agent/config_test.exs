# Validates: O5 (Development Ergonomics — runtime env-var configuration)
defmodule ElxAgent.ConfigTest do
  use ExUnit.Case, async: true

  @moduletag :unit

  # ── Default configuration values (from config/config.exs + config/test.exs) ──

  describe "default configuration" do
    test "model_repo is configured" do
      repo = Application.get_env(:elx_agent, :model_repo)
      assert is_binary(repo)
      assert String.contains?(repo, "/")
    end

    test "max_memory_bytes is a positive integer" do
      bytes = Application.get_env(:elx_agent, :max_memory_bytes)
      assert is_integer(bytes)
      assert bytes > 0
    end

    test "health_pulse_interval_ms is a positive integer" do
      ms = Application.get_env(:elx_agent, :health_pulse_interval_ms)
      assert is_integer(ms)
      assert ms > 0
    end

    test "reflection_pulse_min_interval_ms <= max_interval_ms" do
      min_ms = Application.get_env(:elx_agent, :reflection_pulse_min_interval_ms)
      max_ms = Application.get_env(:elx_agent, :reflection_pulse_max_interval_ms)
      assert is_integer(min_ms)
      assert is_integer(max_ms)
      assert min_ms <= max_ms
    end

    test "audit_log_path is a non-empty string" do
      path = Application.get_env(:elx_agent, :audit_log_path)
      assert is_binary(path)
      assert byte_size(path) > 0
    end

    test "hub_cache_dir is a non-empty string" do
      dir = Application.get_env(:elx_agent, :hub_cache_dir)
      assert is_binary(dir)
      assert byte_size(dir) > 0
    end

    test "protected_namespaces includes Guardrails" do
      ns = Application.get_env(:elx_agent, :protected_namespaces)
      assert is_list(ns)
      assert "Guardrails" in ns
    end

    test "default_capabilities is a list of atoms" do
      caps = Application.get_env(:elx_agent, :default_capabilities)
      assert is_list(caps)
      assert Enum.all?(caps, &is_atom/1)
    end
  end

  # ── Nx backend configuration ──

  describe "Nx backend configuration" do
    test "default backend is set to Mlx.Backend" do
      backend = Application.get_env(:nx, :default_backend)
      assert backend == Mlx.Backend
    end
  end

  # ── Test environment overrides ──

  describe "test environment overrides" do
    test "health pulse interval is shortened for tests" do
      ms = Application.get_env(:elx_agent, :health_pulse_interval_ms)
      # Test config sets 50ms, well below the default 1000ms
      assert ms < 1_000
    end

    test "memory budget is reduced for tests" do
      bytes = Application.get_env(:elx_agent, :max_memory_bytes)
      # Test config sets 256MB, well below the default 4GB
      assert bytes <= 512 * 1024 * 1024
    end

    test "audit log uses test-specific path" do
      path = Application.get_env(:elx_agent, :audit_log_path)
      assert String.contains?(path, "test")
    end
  end
end
