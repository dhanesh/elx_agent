# Satisfies: T4 (Async Model Loading with Poll-Based Progress), B1 (Graceful Degradation),
#            RT-2 (ModelServer Polling Yields Accurate State)
# Uses: ModelServer.load_model/1, status/0, memory_usage/0, unload/0
defmodule ElxAgent.TUI.ModelManager do
  @moduledoc """
  Model lifecycle management UI.

  Provides a submenu for loading, unloading, and inspecting the MLX model.
  Uses Owl.Spinner with poll-based progress since ModelServer.load_model/1
  is a fire-and-forget cast with no intermediate telemetry (T4).
  """

  alias ElxAgent.Inference.ModelServer
  alias ElxAgent.TUI.Display

  @poll_interval_ms 500

  # ── Public API ────────────────────────────────────────────────────────

  @doc """
  Display the model management submenu and loop until "Back" is selected.
  """
  def model_menu do
    Display.divider()
    Display.header("  Model Management")
    Display.divider()

    choice =
      Owl.IO.select(
        ["View Status", "Load Model", "Unload Model", "Back"],
        label: "Select action",
        render_as: &(&1)
      )

    case choice do
      "View Status" ->
        show_status()
        model_menu()

      "Load Model" ->
        load_model()
        model_menu()

      "Unload Model" ->
        unload_model()
        model_menu()

      "Back" ->
        :ok
    end
  end

  @doc """
  Startup check: if model is idle, offer to download/load.
  Called once during TUI initialization. Satisfies B1 (graceful degradation).
  """
  def ensure_model_loaded do
    case ModelServer.status() do
      :ready ->
        Display.success("  Model already loaded and ready.")

      :loading ->
        Display.warning("  Model is currently loading...")
        wait_for_model()

      :idle ->
        IO.puts("")

        if Owl.IO.confirm(message: "  Model not loaded. Download and load now?", default: false) do
          load_model()
        else
          Display.muted("  Skipping model load. Chat will be unavailable until a model is loaded.")
        end

      :error ->
        Display.error("  Model is in error state. Try loading again from Model Management menu.")
    end
  end

  # ── Private Implementation ───────────────────────────────────────────

  defp show_status do
    status = ModelServer.status()
    memory = ModelServer.memory_usage()
    repo = Application.get_env(:elx_agent, :model_repo, "not configured")

    IO.puts("")
    Display.info("  Model Status")
    Display.divider()
    IO.puts("  Repository:  #{repo}")
    Display.model_status_line(status)

    if status == :ready do
      IO.puts("  Memory:      #{Display.format_bytes(memory)}")
    end

    IO.puts("")
  end

  defp load_model do
    case ModelServer.status() do
      :ready ->
        Display.warning("  Model already loaded.")

      :loading ->
        Display.warning("  Model load already in progress.")
        wait_for_model()

      _other ->
        repo = Application.get_env(:elx_agent, :model_repo, "mlx-community/Llama-3.2-3B-Instruct-4bit")
        Display.info("  Loading model: #{repo}")
        Display.muted("  This may take several minutes for first download...")
        IO.puts("")

        ModelServer.load_model(repo)
        wait_for_model()
    end
  end

  defp unload_model do
    case ModelServer.status() do
      :ready ->
        ModelServer.unload()
        Display.success("  Model unloaded.")

      :idle ->
        Display.muted("  No model loaded.")

      :loading ->
        Display.warning("  Cannot unload while model is loading.")

      _other ->
        ModelServer.unload()
        Display.success("  Model state reset.")
    end
  end

  defp wait_for_model do
    # Satisfies T4: Poll-based progress with Owl spinner
    Owl.Spinner.run(
      fn ->
        poll_until_loaded()
      end,
      labels: [
        processing: "Loading model (downloading weights, this may take a few minutes)...",
        ok: "Model loaded successfully!",
        error: "Model loading failed"
      ]
    )

    case ModelServer.status() do
      :ready ->
        memory = ModelServer.memory_usage()
        Display.success("  Model ready (#{Display.format_bytes(memory)})")

      :error ->
        Display.error("  Model failed to load. Check logs for details.")

      other ->
        Display.warning("  Unexpected model status: #{other}")
    end
  end

  defp poll_until_loaded do
    case ModelServer.status() do
      :ready -> :ok
      :error -> {:error, "Model loading failed"}
      :loading ->
        Process.sleep(@poll_interval_ms)
        poll_until_loaded()
      :idle ->
        # Might not have started yet
        Process.sleep(@poll_interval_ms)
        poll_until_loaded()
    end
  end
end
