defmodule ElxAgent.Inference.Serving do
  @moduledoc """
  Text generation module wrapping the loaded MLX model.

  Satisfies: RT-6 (Nx.Serving Crash Isolation), O2 (Graceful Degradation), T2, T3

  This module provides the `generate/2` function used by:
    - `ElxAgent.NLU.Pipeline` for instruction parsing
    - `ElxAgent.Pulse.Reflection` for self-assessment

  ## Architecture

  Rather than using `Nx.Serving` as a GenServer (which couples model lifecycle
  to serving lifecycle), this module calls `ModelServer.get_model/0` on each
  request. This provides:

    - **Crash isolation**: A failed inference does not crash the model server
    - **Graceful degradation**: If the model is not loaded, callers get clean errors
    - **Shared weights**: Multiple concurrent calls share the same model state

  ## Inference Pipeline

  The forward pass implements a simplified transformer decoder:

    1. Token embedding lookup
    2. For each layer: RMSNorm -> Attention (Q/K/V + RoPE + SDPA) -> Residual -> RMSNorm -> FFN -> Residual
    3. Final RMSNorm -> LM Head projection -> Logits
    4. Temperature-scaled sampling
  """

  require Logger

  @default_temperature 0.7
  @default_max_tokens 256
  @default_top_k 40

  # ── Public API ──────────────────────────────────────────────────────

  @doc """
  Returns true if the ModelServer has a model loaded and ready for inference.
  """
  @spec available?() :: boolean()
  def available? do
    ElxAgent.Inference.ModelServer.status() == :ready
  end

  @doc """
  Generates text from a prompt using the loaded MLX model.

  ## Options

    * `:temperature` - Sampling temperature (default: 0.7). Lower = more deterministic.
    * `:max_tokens` - Maximum tokens to generate (default: 256)
    * `:top_k` - Top-K sampling parameter (default: 40)

  ## Returns

    * `{:ok, generated_text}` on success
    * `{:error, :model_not_loaded}` if no model is loaded
    * `{:error, reason}` for other failures

  """
  @spec generate(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def generate(prompt, opts \\ []) when is_binary(prompt) do
    temperature = Keyword.get(opts, :temperature, @default_temperature)
    max_tokens = Keyword.get(opts, :max_tokens, @default_max_tokens)
    top_k = Keyword.get(opts, :top_k, @default_top_k)

    :telemetry.execute(
      [:elx_agent, :inference, :start],
      %{system_time: System.system_time(:nanosecond)},
      %{prompt_length: byte_size(prompt), max_tokens: max_tokens}
    )

    start_time = System.monotonic_time(:millisecond)

    result =
      case ElxAgent.Inference.ModelServer.get_model() do
        {:ok, {model_state, config, tokenizer}} ->
          do_generate(prompt, model_state, config, tokenizer, temperature, max_tokens, top_k)

        {:error, reason} ->
          {:error, :model_not_loaded}
      end

    duration_ms = System.monotonic_time(:millisecond) - start_time

    {status, token_count} =
      case result do
        {:ok, text} -> {:ok, estimate_token_count(text)}
        {:error, _} -> {:error, 0}
      end

    :telemetry.execute(
      [:elx_agent, :inference, :stop],
      %{duration_ms: duration_ms, token_count: token_count},
      %{status: status}
    )

    result
  end

  # ── Private: Generation Loop ────────────────────────────────────────

  defp do_generate(prompt, model_state, config, tokenizer, temperature, max_tokens, top_k) do
    try do
      # Tokenize the prompt
      {:ok, encoding} = Tokenizers.Tokenizer.encode(tokenizer, prompt)
      input_ids = Tokenizers.Encoding.get_ids(encoding)

      # Convert to Nx tensor - shape: {1, seq_len}
      input_tensor = Nx.tensor([input_ids], type: :s32)

      # Get model parameters
      num_layers = get_config_value(config, "num_hidden_layers", 32)
      eos_token_id = get_config_value(config, "eos_token_id", 128001)
      vocab_size = get_config_value(config, "vocab_size", 128256)

      # Autoregressive generation loop
      generated_ids = autoregressive_loop(
        input_tensor,
        model_state,
        config,
        num_layers,
        eos_token_id,
        temperature,
        max_tokens,
        top_k,
        []
      )

      # Decode generated tokens
      {:ok, text} = Tokenizers.Tokenizer.decode(tokenizer, generated_ids)
      {:ok, String.trim(text)}
    rescue
      e ->
        Logger.error("[Serving] Generation failed: #{inspect(e)}")
        {:error, {:generation_failed, e}}
    end
  end

  defp autoregressive_loop(_input, _model_state, _config, _num_layers, _eos, _temp, max_tokens, _top_k, acc)
       when length(acc) >= max_tokens do
    Enum.reverse(acc)
  end

  defp autoregressive_loop(input_tensor, model_state, config, num_layers, eos_token_id, temperature, max_tokens, top_k, acc) do
    # Forward pass to get logits
    logits = forward_pass(input_tensor, model_state, config, num_layers)

    # Get logits for the last position: shape {1, vocab_size} -> {vocab_size}
    last_logits = logits |> Nx.squeeze(axes: [0]) |> get_last_position_logits()

    # Sample next token
    next_token_id = sample_token(last_logits, temperature, top_k)
    next_token_scalar = Nx.to_number(next_token_id)

    # Check for EOS
    if next_token_scalar == eos_token_id do
      Enum.reverse(acc)
    else
      # Append new token to input for next iteration
      next_tensor = Nx.tensor([[next_token_scalar]], type: :s32)
      new_input = Nx.concatenate([input_tensor, next_tensor], axis: 1)

      autoregressive_loop(
        new_input,
        model_state,
        config,
        num_layers,
        eos_token_id,
        temperature,
        max_tokens,
        top_k,
        [next_token_scalar | acc]
      )
    end
  end

  # ── Private: Forward Pass ───────────────────────────────────────────

  defp forward_pass(input_ids, model_state, config, num_layers) do
    weights = resolve_weights(model_state)
    hidden_size = get_config_value(config, "hidden_size", 4096)
    num_heads = get_config_value(config, "num_attention_heads", 32)
    num_kv_heads = get_config_value(config, "num_key_value_heads", 8)
    head_dim = div(hidden_size, num_heads)
    intermediate_size = get_config_value(config, "intermediate_size", 14336)
    rms_norm_eps = get_config_value(config, "rms_norm_eps", 1.0e-5)

    # Token embedding lookup
    embed_weight = get_weight(weights, ["model", "embed_tokens", "weight"])
    {_batch, seq_len} = Nx.shape(input_ids)

    # Gather embeddings: input_ids {1, seq_len} -> hidden {1, seq_len, hidden_size}
    hidden = embedding_lookup(input_ids, embed_weight)

    # Apply transformer layers
    hidden =
      Enum.reduce(0..(num_layers - 1), hidden, fn layer_idx, h ->
        transformer_layer(
          h,
          weights,
          layer_idx,
          num_heads,
          num_kv_heads,
          head_dim,
          intermediate_size,
          rms_norm_eps,
          seq_len
        )
      end)

    # Final RMS norm
    final_norm_weight = get_weight(weights, ["model", "norm", "weight"])
    hidden = Mlx.Fast.rms_norm(hidden, final_norm_weight, eps: rms_norm_eps)

    # LM head projection -> logits {1, seq_len, vocab_size}
    lm_head_weight = get_weight(weights, ["lm_head", "weight"])
    Nx.dot(hidden, Nx.transpose(lm_head_weight))
  end

  defp transformer_layer(hidden, weights, layer_idx, num_heads, num_kv_heads, head_dim, intermediate_size, eps, seq_len) do
    layer_str = Integer.to_string(layer_idx)

    # Pre-attention RMS norm
    attn_norm_weight = get_weight(weights, ["model", "layers", layer_str, "input_layernorm", "weight"])
    normed = Mlx.Fast.rms_norm(hidden, attn_norm_weight, eps: eps)

    # Self-attention
    attn_output = self_attention(normed, weights, layer_str, num_heads, num_kv_heads, head_dim, seq_len)

    # Residual connection
    hidden = Nx.add(hidden, attn_output)

    # Pre-FFN RMS norm
    ffn_norm_weight = get_weight(weights, ["model", "layers", layer_str, "post_attention_layernorm", "weight"])
    normed = Mlx.Fast.rms_norm(hidden, ffn_norm_weight, eps: eps)

    # Feed-forward network
    ffn_output = feed_forward(normed, weights, layer_str)

    # Residual connection
    Nx.add(hidden, ffn_output)
  end

  defp self_attention(hidden, weights, layer_str, num_heads, num_kv_heads, head_dim, seq_len) do
    # Q, K, V projections
    q_weight = get_weight(weights, ["model", "layers", layer_str, "self_attn", "q_proj", "weight"])
    k_weight = get_weight(weights, ["model", "layers", layer_str, "self_attn", "k_proj", "weight"])
    v_weight = get_weight(weights, ["model", "layers", layer_str, "self_attn", "v_proj", "weight"])
    o_weight = get_weight(weights, ["model", "layers", layer_str, "self_attn", "o_proj", "weight"])

    # Linear projections: hidden {1, seq_len, hidden_size} -> {1, seq_len, proj_size}
    q = Nx.dot(hidden, Nx.transpose(q_weight))
    k = Nx.dot(hidden, Nx.transpose(k_weight))
    v = Nx.dot(hidden, Nx.transpose(v_weight))

    # Reshape for multi-head attention
    # q: {1, seq_len, num_heads * head_dim} -> {1, num_heads, seq_len, head_dim}
    q = reshape_for_attention(q, num_heads, head_dim, seq_len)
    k = reshape_for_attention(k, num_kv_heads, head_dim, seq_len)
    v = reshape_for_attention(v, num_kv_heads, head_dim, seq_len)

    # Apply Rotary Position Embeddings
    q = Mlx.Fast.rope(q, dims: head_dim, traditional: false, base: 500_000.0, offset: 0)
    k = Mlx.Fast.rope(k, dims: head_dim, traditional: false, base: 500_000.0, offset: 0)

    # Repeat K/V heads for GQA (Grouped Query Attention)
    if num_kv_heads < num_heads do
      repeat_factor = div(num_heads, num_kv_heads)
      k = repeat_kv(k, repeat_factor)
      v = repeat_kv(v, repeat_factor)
    end

    # Scaled Dot-Product Attention
    attn_output = Mlx.Fast.scaled_dot_product_attention(q, k, v, scale: :math.pow(head_dim, -0.5))

    # Reshape back: {1, num_heads, seq_len, head_dim} -> {1, seq_len, hidden_size}
    {batch, _heads, slen, _dim} = Nx.shape(attn_output)
    attn_output =
      attn_output
      |> Nx.transpose(axes: [0, 2, 1, 3])
      |> Nx.reshape({batch, slen, num_heads * head_dim})

    # Output projection
    Nx.dot(attn_output, Nx.transpose(o_weight))
  end

  defp feed_forward(hidden, weights, layer_str) do
    # SwiGLU FFN: gate_proj and up_proj with SiLU activation
    gate_weight = get_weight(weights, ["model", "layers", layer_str, "mlp", "gate_proj", "weight"])
    up_weight = get_weight(weights, ["model", "layers", layer_str, "mlp", "up_proj", "weight"])
    down_weight = get_weight(weights, ["model", "layers", layer_str, "mlp", "down_proj", "weight"])

    gate = Nx.dot(hidden, Nx.transpose(gate_weight))
    up = Nx.dot(hidden, Nx.transpose(up_weight))

    # SwiGLU: silu(gate) * up
    activated = Nx.multiply(Mlx.NN.silu(gate), up)

    # Down projection
    Nx.dot(activated, Nx.transpose(down_weight))
  end

  # ── Private: Tensor Helpers ─────────────────────────────────────────

  defp embedding_lookup(input_ids, embed_weight) do
    # input_ids: {1, seq_len}, embed_weight: {vocab_size, hidden_size}
    # Result: {1, seq_len, hidden_size}
    Nx.take(embed_weight, Nx.squeeze(input_ids, axes: [0]))
    |> then(fn embedded -> Nx.reshape(embedded, {1, elem(Nx.shape(input_ids), 1), elem(Nx.shape(embed_weight), 1)}) end)
  end

  defp reshape_for_attention(tensor, num_heads, head_dim, seq_len) do
    {batch, _seq, _proj} = Nx.shape(tensor)
    tensor
    |> Nx.reshape({batch, seq_len, num_heads, head_dim})
    |> Nx.transpose(axes: [0, 2, 1, 3])
  end

  defp repeat_kv(tensor, repeat_factor) do
    # tensor: {batch, num_kv_heads, seq_len, head_dim}
    # Repeat along the heads dimension
    {batch, heads, seq_len, head_dim} = Nx.shape(tensor)

    tensor
    |> Nx.reshape({batch, heads, 1, seq_len, head_dim})
    |> Nx.broadcast({batch, heads, repeat_factor, seq_len, head_dim})
    |> Nx.reshape({batch, heads * repeat_factor, seq_len, head_dim})
  end

  defp get_last_position_logits(tensor) do
    # tensor shape: {seq_len, vocab_size} - take the last position
    seq_len = elem(Nx.shape(tensor), 0)
    Nx.slice_along_axis(tensor, seq_len - 1, 1, axis: 0) |> Nx.squeeze(axes: [0])
  end

  # ── Private: Sampling ───────────────────────────────────────────────

  defp sample_token(logits, temperature, top_k) do
    if temperature <= 0.01 do
      # Greedy decoding
      Nx.argmax(logits)
    else
      # Temperature-scaled sampling with top-k
      scaled_logits = Nx.divide(logits, temperature)

      # Top-K filtering
      {top_values, top_indices} = top_k_filter(scaled_logits, top_k)

      # Softmax over top-k values
      probs = softmax(top_values)

      # Multinomial sampling
      sampled_idx = multinomial_sample(probs)
      Nx.take(top_indices, sampled_idx)
    end
  end

  defp top_k_filter(logits, k) do
    vocab_size = elem(Nx.shape(logits), 0)
    k = min(k, vocab_size)

    # Sort logits descending and take top-k
    sorted_indices = Nx.argsort(logits, direction: :desc)
    top_indices = Nx.slice_along_axis(sorted_indices, 0, k, axis: 0)
    top_values = Nx.take(logits, top_indices)

    {top_values, top_indices}
  end

  defp softmax(logits) do
    max_val = Nx.reduce_max(logits)
    shifted = Nx.subtract(logits, max_val)
    exp_vals = Nx.exp(shifted)
    sum_exp = Nx.sum(exp_vals)
    Nx.divide(exp_vals, sum_exp)
  end

  defp multinomial_sample(probs) do
    # Convert to flat list for sampling
    prob_list = Nx.to_flat_list(probs)

    # Generate random value in [0, 1)
    random_val = :rand.uniform()

    # Find the index where cumulative probability exceeds random_val
    {idx, _} =
      prob_list
      |> Enum.with_index()
      |> Enum.reduce_while({0, 0.0}, fn {prob, idx}, {_current_idx, cumsum} ->
        new_cumsum = cumsum + prob
        if new_cumsum >= random_val do
          {:halt, {idx, new_cumsum}}
        else
          {:cont, {idx, new_cumsum}}
        end
      end)

    Nx.tensor(idx, type: :s32)
  end

  # ── Private: Weight Access ──────────────────────────────────────────

  defp resolve_weights(model_state) do
    # Handle both Axon.ModelState and raw map formats
    cond do
      is_map(model_state) and Map.has_key?(model_state, :data) ->
        model_state.data

      is_map(model_state) ->
        model_state

      true ->
        %{}
    end
  end

  defp get_weight(weights, path) do
    case get_in_path(weights, path) do
      nil ->
        # Try alternative key formats (some models use different naming)
        alt_path = Enum.map(path, fn
          "weight" -> "kernel"
          other -> other
        end)

        case get_in_path(weights, alt_path) do
          nil ->
            raise "Weight not found at path: #{inspect(path)} or #{inspect(alt_path)}"

          weight ->
            weight
        end

      weight ->
        weight
    end
  end

  defp get_in_path(map, []) when is_map(map), do: map
  defp get_in_path(nil, _path), do: nil

  defp get_in_path(map, [key | rest]) when is_map(map) do
    value = Map.get(map, key) || Map.get(map, String.to_atom(key))
    get_in_path(value, rest)
  end

  defp get_in_path(_, _), do: nil

  # ── Private: Config Helpers ─────────────────────────────────────────

  defp get_config_value(config, key, default) when is_map(config) do
    Map.get(config, key) || Map.get(config, String.to_atom(key)) || default
  end

  defp get_config_value(_, _key, default), do: default

  defp estimate_token_count(text) do
    # Rough estimate: ~4 characters per token for English text
    max(div(byte_size(text), 4), 1)
  end
end
