defmodule ElxAgent.Inference.ModelServer do
  @moduledoc """
  Singleton GenServer managing the MLX model lifecycle.

  Satisfies: T2 (elixir_mlx Integration), T6 (Memory Budget), TN6 (Shared Model Weights),
             B1 (Zero Cloud), RT-2 (Model Loading), RT-3 (Model Selection)

  This GenServer loads model weights ONCE into shared NIF-level memory. Multiple
  agents share the same weights but get separate inference contexts through the
  `ElxAgent.Inference.Serving` module.

  ## Model Loading

  Model loading is asynchronous (via `handle_cast`) to keep the GenServer
  responsive during the potentially long download and weight loading process.
  The actual loading work is delegated to `Task.Supervisor` to run in the
  background.

  ## Memory Management (T6)

  After loading, the server tracks estimated memory usage. This can be queried
  to enforce per-agent memory budgets.

  ## Weight Sharing (TN6)

  The model state (weights, config, tokenizer) is stored as GenServer state
  and accessed via `get_model/0`. Since Nx tensors backed by MLX NIF are
  reference-counted, multiple callers share the same underlying memory.
  """

  use GenServer

  require Logger

  @type status :: :idle | :loading | :ready | :error

  # ── Client API ──────────────────────────────────────────────────────

  @doc """
  Starts the ModelServer as a singleton GenServer.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Triggers asynchronous model loading.

  If `repo` is nil, reads the model repository from `:elx_agent` config.
  This is a cast (fire-and-forget) since model loading can take minutes
  for large models.
  """
  @spec load_model(String.t() | nil) :: :ok
  def load_model(repo \\ nil) do
    GenServer.cast(__MODULE__, {:load_model, repo})
  end

  @doc """
  Returns the loaded model state, config, and tokenizer.

  Returns:
    - `{:ok, {model_state, config, tokenizer}}` when the model is ready
    - `{:error, :not_loaded}` when no model is loaded
    - `{:error, :loading}` when a model is currently being loaded
  """
  @spec get_model() :: {:ok, {map(), map(), any()}} | {:error, :not_loaded | :loading}
  def get_model do
    GenServer.call(__MODULE__, :get_model)
  end

  @doc """
  Returns the current model lifecycle status.
  """
  @spec status() :: status()
  def status do
    GenServer.call(__MODULE__, :status)
  end

  @doc """
  Returns estimated memory usage in bytes for the loaded model.
  """
  @spec memory_usage() :: non_neg_integer()
  def memory_usage do
    GenServer.call(__MODULE__, :memory_usage)
  end

  @doc """
  Unloads the model and frees memory.

  After unloading, `get_model/0` will return `{:error, :not_loaded}`.
  """
  @spec unload() :: :ok
  def unload do
    GenServer.cast(__MODULE__, :unload)
  end

  # ── Server Callbacks ────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    state = %{
      model_state: nil,
      config: nil,
      tokenizer: nil,
      repo: nil,
      status: :idle,
      memory_bytes: 0,
      load_task_ref: nil
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:get_model, _from, %{status: :ready} = state) do
    {:reply, {:ok, {state.model_state, state.config, state.tokenizer}}, state}
  end

  def handle_call(:get_model, _from, %{status: :loading} = state) do
    {:reply, {:error, :loading}, state}
  end

  def handle_call(:get_model, _from, state) do
    {:reply, {:error, :not_loaded}, state}
  end

  def handle_call(:status, _from, state) do
    {:reply, state.status, state}
  end

  def handle_call(:memory_usage, _from, state) do
    {:reply, state.memory_bytes, state}
  end

  @impl true
  def handle_cast({:load_model, repo}, %{status: :loading} = state) do
    Logger.warning("[ModelServer] Model load already in progress, ignoring request")
    {:noreply, %{state | repo: repo || state.repo}}
  end

  def handle_cast({:load_model, repo}, state) do
    repo = repo || Application.get_env(:elx_agent, :model_repo, "mlx-community/Llama-3.2-3B-Instruct-4bit")
    cache_dir = Application.get_env(:elx_agent, :hub_cache_dir, "~/.cache/elx_agent/models")
    cache_dir = Path.expand(cache_dir)

    Logger.info("[ModelServer] Starting model load: #{repo}")

    new_state = %{state | status: :loading, repo: repo}

    # Run loading in a supervised task to keep GenServer responsive
    parent = self()

    {:ok, task_pid} =
      Task.Supervisor.start_child(ElxAgent.TaskSupervisor, fn ->
        result = do_load_model(repo, cache_dir)
        send(parent, {:model_load_result, result})
      end)

    ref = Process.monitor(task_pid)

    {:noreply, %{new_state | load_task_ref: ref}}
  end

  def handle_cast(:unload, state) do
    Logger.info("[ModelServer] Unloading model")

    new_state = %{state |
      model_state: nil,
      config: nil,
      tokenizer: nil,
      status: :idle,
      memory_bytes: 0
    }

    {:noreply, new_state}
  end

  @impl true
  def handle_info({:model_load_result, {:ok, model_state, config, tokenizer, memory_bytes}}, state) do
    Logger.info("[ModelServer] Model loaded successfully (#{format_bytes(memory_bytes)})")

    :telemetry.execute(
      [:elx_agent, :inference, :model_loaded],
      %{memory_bytes: memory_bytes, system_time: System.system_time(:nanosecond)},
      %{repo: state.repo}
    )

    new_state = %{state |
      model_state: model_state,
      config: config,
      tokenizer: tokenizer,
      status: :ready,
      memory_bytes: memory_bytes,
      load_task_ref: nil
    }

    {:noreply, new_state}
  end

  def handle_info({:model_load_result, {:error, reason}}, state) do
    Logger.error("[ModelServer] Model load failed: #{inspect(reason)}")

    new_state = %{state |
      status: :error,
      load_task_ref: nil
    }

    {:noreply, new_state}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{load_task_ref: ref} = state) when reason != :normal do
    Logger.error("[ModelServer] Model load task crashed: #{inspect(reason)}")
    {:noreply, %{state | status: :error, load_task_ref: nil}}
  end

  def handle_info({:DOWN, _ref, :process, _pid, :normal}, state) do
    {:noreply, state}
  end

  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ── Private Implementation ─────────────────────────────────────────

  defp do_load_model(repo, cache_dir) do
    try do
      # Step 1: Download model from HuggingFace Hub
      Logger.info("[ModelServer] Downloading model snapshot: #{repo}")
      {:ok, model_path} = Mlx.Hub.snapshot_download(repo, cache_dir: cache_dir)

      # Step 2: Load model config
      Logger.info("[ModelServer] Loading model config")
      config = Mlx.Models.load_config(model_path)

      # Step 3: Load model weights
      Logger.info("[ModelServer] Loading model weights")
      model_state = load_weights(model_path)

      # Step 4: Load tokenizer
      Logger.info("[ModelServer] Loading tokenizer")
      tokenizer_path = Path.join(model_path, "tokenizer.json")
      {:ok, tokenizer} = Tokenizers.Tokenizer.from_file(tokenizer_path)

      # Estimate memory usage from the loaded weights
      memory_bytes = estimate_memory(model_state)

      {:ok, model_state, config, tokenizer, memory_bytes}
    rescue
      e ->
        {:error, {e, __STACKTRACE__}}
    end
  end

  defp load_weights(model_path) do
    # Try single safetensors file first, then sharded format
    single_path = Path.join(model_path, "model.safetensors")

    if File.exists?(single_path) do
      Mlx.IO.load_weights(single_path)
    else
      # Sharded weights - use load_model_state which handles index files
      Mlx.Models.load_model_state(model_path, [])
    end
  end

  defp estimate_memory(model_state) when is_map(model_state) do
    # Walk the model state and sum tensor byte sizes
    estimate_map_memory(model_state)
  end

  defp estimate_memory(_), do: 0

  defp estimate_map_memory(map) when is_map(map) do
    Enum.reduce(map, 0, fn {_key, value}, acc ->
      acc + estimate_value_memory(value)
    end)
  end

  defp estimate_value_memory(%Nx.Tensor{} = tensor) do
    Nx.byte_size(tensor)
  end

  defp estimate_value_memory(map) when is_map(map) do
    estimate_map_memory(map)
  end

  defp estimate_value_memory(_), do: 0

  defp format_bytes(bytes) when bytes >= 1_073_741_824 do
    "#{Float.round(bytes / 1_073_741_824, 2)} GB"
  end

  defp format_bytes(bytes) when bytes >= 1_048_576 do
    "#{Float.round(bytes / 1_048_576, 2)} MB"
  end

  defp format_bytes(bytes) do
    "#{bytes} bytes"
  end
end
