defmodule ElxAgent.Inference.ModelServerTest do
  use ExUnit.Case, async: false

  alias ElxAgent.Inference.ModelServer

  @moduletag :unit

  setup do
    {:ok, _} = Application.ensure_all_started(:guardrails)
    {:ok, _} = Application.ensure_all_started(:elx_agent)

    :ok
  end

  describe "starts in :idle status" do
    test "ModelServer starts with :idle status" do
      # ModelServer is started by the application supervisor
      assert ModelServer.status() == :idle
    end
  end

  describe "status/0" do
    test "returns current status" do
      status = ModelServer.status()
      assert status in [:idle, :loading, :ready, :error]
    end
  end

  describe "get_model/0" do
    test "returns error when not loaded" do
      # Ensure model is not loaded (it starts idle)
      assert {:error, :not_loaded} = ModelServer.get_model()
    end
  end

  describe "memory_usage/0" do
    test "returns 0 when no model loaded" do
      assert ModelServer.memory_usage() == 0
    end
  end

  describe "unload/0" do
    test "unload returns to idle state" do
      ModelServer.unload()

      # Give the cast time to process
      Process.sleep(50)

      assert ModelServer.status() == :idle
      assert ModelServer.memory_usage() == 0
    end
  end

  describe "load_model/1 (integration)" do
    @describetag :integration
    test "loads model from configured repo" do
      # This test requires elixir_mlx NIF and a model download
      # It will be skipped in CI environments without GPU access
      repo = Application.get_env(:elx_agent, :model_repo)

      ModelServer.load_model(repo)

      # Model loading is async, wait for it
      # In integration tests, this could take minutes
      assert eventually(fn -> ModelServer.status() == :ready end, timeout: 300_000, interval: 1_000),
             "Model failed to load within timeout"

      {:ok, {model_state, config, tokenizer}} = ModelServer.get_model()

      assert is_map(model_state)
      assert is_map(config)
      assert tokenizer != nil
      assert ModelServer.memory_usage() > 0

      # Clean up
      ModelServer.unload()
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp eventually(fun, opts) do
    timeout = Keyword.get(opts, :timeout, 5_000)
    interval = Keyword.get(opts, :interval, 100)
    deadline = System.monotonic_time(:millisecond) + timeout

    do_eventually(fun, interval, deadline)
  end

  defp do_eventually(fun, interval, deadline) do
    if fun.() do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(interval)
        do_eventually(fun, interval, deadline)
      end
    end
  end
end
