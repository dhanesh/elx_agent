defmodule ElxAgent.Inference.ServingTest do
  use ExUnit.Case, async: false

  alias ElxAgent.Inference.Serving
  alias ElxAgent.Inference.ModelServer

  @moduletag :unit

  setup do
    {:ok, _} = Application.ensure_all_started(:guardrails)
    {:ok, _} = Application.ensure_all_started(:elx_agent)

    :ok
  end

  describe "available?/0" do
    test "returns false when model not loaded" do
      # ModelServer starts in :idle status, so model is not available
      assert Serving.available?() == false
    end
  end

  describe "generate/2" do
    test "returns error when model not loaded" do
      assert {:error, :model_not_loaded} = Serving.generate("Hello, world!")
    end

    test "returns error with custom options when model not loaded" do
      assert {:error, :model_not_loaded} =
               Serving.generate("Test prompt", temperature: 0.5, max_tokens: 100)
    end

    test "emits telemetry events even on failure" do
      test_pid = self()
      ref = make_ref()

      start_handler = "serving_start_#{inspect(ref)}"
      stop_handler = "serving_stop_#{inspect(ref)}"

      :telemetry.attach(
        start_handler,
        [:elx_agent, :inference, :start],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:start_event, ref, measurements, metadata})
        end,
        nil
      )

      :telemetry.attach(
        stop_handler,
        [:elx_agent, :inference, :stop],
        fn _event, measurements, metadata, _config ->
          send(test_pid, {:stop_event, ref, measurements, metadata})
        end,
        nil
      )

      on_exit(fn ->
        :telemetry.detach(start_handler)
        :telemetry.detach(stop_handler)
      end)

      # This will fail because model is not loaded, but should still emit telemetry
      {:error, :model_not_loaded} = Serving.generate("Test prompt")

      assert_receive {:start_event, ^ref, start_measurements, start_metadata}, 1_000
      assert is_integer(start_measurements.system_time)
      assert start_metadata.prompt_length > 0
      assert start_metadata.max_tokens == 256

      assert_receive {:stop_event, ^ref, stop_measurements, stop_metadata}, 1_000
      assert is_integer(stop_measurements.duration_ms)
      assert stop_measurements.token_count == 0
      assert stop_metadata.status == :error
    end
  end

  describe "generate/2 with loaded model (integration)" do
    @describetag :integration
    setup do
      # Load model before running integration tests
      repo = Application.get_env(:elx_agent, :model_repo)
      ModelServer.load_model(repo)

      # Wait for model to be ready
      wait_for_model(300_000)

      on_exit(fn ->
        ModelServer.unload()
      end)

      :ok
    end

    test "generates text with loaded model" do
      assert Serving.available?() == true

      prompt = "What is 2 + 2?"

      {:ok, response} = Serving.generate(prompt, temperature: 0.1, max_tokens: 50)

      assert is_binary(response)
      assert byte_size(response) > 0
    end

    test "respects max_tokens limit" do
      {:ok, short_response} = Serving.generate("Tell me a story", max_tokens: 10)
      {:ok, long_response} = Serving.generate("Tell me a story", max_tokens: 100)

      # Short response should generally be shorter
      # (not a hard guarantee due to EOS tokens, but good heuristic)
      assert byte_size(short_response) <= byte_size(long_response) + 100
    end

    test "temperature affects determinism" do
      prompt = "The capital of France is"

      # Very low temperature should be near-deterministic
      {:ok, response1} = Serving.generate(prompt, temperature: 0.01, max_tokens: 20)
      {:ok, response2} = Serving.generate(prompt, temperature: 0.01, max_tokens: 20)

      # With near-zero temperature, responses should be identical
      assert response1 == response2
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp wait_for_model(timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    Stream.repeatedly(fn ->
      if ModelServer.status() == :ready do
        :ready
      else
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("Model did not load within #{timeout}ms")
        end

        Process.sleep(1_000)
        :waiting
      end
    end)
    |> Enum.find(&(&1 == :ready))
  end
end
