# Satisfies: T1 (Direct Serving Bypass), T2 (Llama-3.2-Instruct Chat Template),
#            T5 (Recursive Loop Conversation State), U3 (Typewriter Display),
#            U4 (Chat Slash Commands), RT-3 (Serving Accepts Raw Prompt),
#            RT-4 (Chat Template Produces Valid Format)
# Tension: TN1 resolved here — spinner during generate, typewriter after
defmodule ElxAgent.TUI.Chat do
  @moduledoc """
  Interactive chat REPL with multi-turn conversation history.

  Chat calls `ElxAgent.Inference.Serving.generate/2` directly (T1),
  bypassing the broken `ElxAgent.start_agent/2` path. Conversation
  history is passed through a recursive `loop/2` function (T5) —
  no GenServer, no ETS, no mutable state.

  The prompt is formatted using the Llama-3.2-Instruct special token
  template (T2) for correct multi-turn behavior.
  """

  alias ElxAgent.Inference.Serving
  alias ElxAgent.TUI.Display

  @default_system_prompt """
  You are ElxAgent, an autonomous AI assistant running locally on Apple Silicon \
  via MLX inference. You help users with tasks, answer questions, and can discuss \
  the system's capabilities. Be concise and helpful.\
  """

  @default_temperature 0.7
  @default_max_tokens 512

  # ── Public API ────────────────────────────────────────────────────────

  @doc """
  Start the chat REPL. Initializes conversation with a system prompt
  and enters the recursive loop.
  """
  def start(opts \\ []) do
    unless Serving.available?() do
      Display.error("  Model not loaded. Please load a model first.")
      return_value(opts)
    else
      Display.divider()
      Display.header("  Chat Mode")
      Display.muted("  Type /help for commands, /quit to exit.\n")

      system_prompt = Keyword.get(opts, :system_prompt, @default_system_prompt)
      history = [{:system, system_prompt}]

      chat_opts = %{
        temperature: Keyword.get(opts, :temperature, @default_temperature),
        max_tokens: Keyword.get(opts, :max_tokens, @default_max_tokens)
      }

      loop(history, chat_opts)
    end
  end

  # ── Recursive REPL Loop (T5) ─────────────────────────────────────────

  defp loop(history, opts) do
    input =
      Owl.IO.input(label: Owl.Data.tag("you> ", :green), optional: true)

    input = if is_nil(input), do: "", else: String.trim(input)

    cond do
      input == "" ->
        loop(history, opts)

      String.starts_with?(input, "/") ->
        handle_command(input, history, opts)

      true ->
        # Add user message to history
        history = history ++ [{:user, input}]

        # Build the full prompt with chat template (T2, RT-4)
        prompt = build_prompt(history)

        # Generate response with spinner (TN1 resolution)
        case generate_with_spinner(prompt, opts) do
          {:ok, response} ->
            response = String.trim(response)
            IO.puts("")

            # Typewriter display (U3, TN1 resolution)
            Display.typewriter(response)
            IO.puts("")

            # Add assistant response to history
            history = history ++ [{:assistant, response}]
            loop(history, opts)

          {:error, reason} ->
            Display.error("  Generation error: #{inspect(reason)}")
            loop(history, opts)
        end
    end
  end

  # ── Chat Template (T2, RT-4) ─────────────────────────────────────────

  # Builds the Llama-3.2-Instruct chat template from conversation history.
  #
  # Format:
  #   <|begin_of_text|><|start_header_id|>system<|end_header_id|>
  #
  #   {system_message}<|eot_id|><|start_header_id|>user<|end_header_id|>
  #
  #   {user_message}<|eot_id|><|start_header_id|>assistant<|end_header_id|>
  #
  defp build_prompt(history) do
    parts =
      Enum.map(history, fn
        {:system, msg} ->
          "<|start_header_id|>system<|end_header_id|>\n\n#{msg}<|eot_id|>"

        {:user, msg} ->
          "<|start_header_id|>user<|end_header_id|>\n\n#{msg}<|eot_id|>"

        {:assistant, msg} ->
          "<|start_header_id|>assistant<|end_header_id|>\n\n#{msg}<|eot_id|>"
      end)

    # Begin with special token, join parts, end with assistant header to prompt generation
    "<|begin_of_text|>" <>
      Enum.join(parts) <>
      "<|start_header_id|>assistant<|end_header_id|>\n\n"
  end

  # ── Slash Commands (U4) ──────────────────────────────────────────────

  defp handle_command("/quit", _history, _opts), do: :ok
  defp handle_command("/q", _history, _opts), do: :ok

  defp handle_command("/clear", _history, opts) do
    Display.success("  Conversation cleared.")
    system_prompt = @default_system_prompt
    loop([{:system, system_prompt}], opts)
  end

  defp handle_command("/help", history, opts) do
    IO.puts("")
    Display.info("  Chat Commands:")
    IO.puts("    /quit, /q     - Exit chat mode")
    IO.puts("    /clear        - Clear conversation history")
    IO.puts("    /history      - Show conversation history")
    IO.puts("    /status       - Show model status")
    IO.puts("    /temp X.X     - Set temperature (e.g. /temp 0.5)")
    IO.puts("    /tokens N     - Set max tokens (e.g. /tokens 1024)")
    IO.puts("    /help         - Show this help")
    IO.puts("")
    loop(history, opts)
  end

  defp handle_command("/history", history, opts) do
    IO.puts("")
    Display.info("  Conversation History (#{length(history)} messages):")
    Display.divider()

    Enum.each(history, fn
      {:system, msg} ->
        IO.puts("  [system] #{Display.truncate_text(msg, 60)}")

      {:user, msg} ->
        ["  ", Owl.Data.tag("[you] ", :green), msg] |> Owl.IO.puts()

      {:assistant, msg} ->
        ["  ", Owl.Data.tag("[assistant] ", :cyan), Display.truncate_text(msg, 60)]
        |> Owl.IO.puts()
    end)

    IO.puts("")
    loop(history, opts)
  end

  defp handle_command("/status", history, opts) do
    IO.puts("")
    status = ElxAgent.Inference.ModelServer.status()
    Display.model_status_line(status)
    IO.puts("  Temperature: #{opts.temperature}")
    IO.puts("  Max tokens:  #{opts.max_tokens}")
    IO.puts("")
    loop(history, opts)
  end

  defp handle_command("/temp " <> value, history, opts) do
    case Float.parse(value) do
      {temp, _} when temp >= 0.0 and temp <= 2.0 ->
        Display.success("  Temperature set to #{temp}")
        loop(history, %{opts | temperature: temp})

      _ ->
        Display.error("  Invalid temperature. Use a value between 0.0 and 2.0")
        loop(history, opts)
    end
  end

  defp handle_command("/tokens " <> value, history, opts) do
    case Integer.parse(value) do
      {tokens, _} when tokens > 0 and tokens <= 4096 ->
        Display.success("  Max tokens set to #{tokens}")
        loop(history, %{opts | max_tokens: tokens})

      _ ->
        Display.error("  Invalid token count. Use a value between 1 and 4096")
        loop(history, opts)
    end
  end

  defp handle_command(unknown, history, opts) do
    Display.warning("  Unknown command: #{unknown}. Type /help for available commands.")
    loop(history, opts)
  end

  # ── Generation with Spinner (TN1) ────────────────────────────────────

  defp generate_with_spinner(prompt, opts) do
    Owl.Spinner.run(
      fn ->
        # Satisfies T1: Direct Serving bypass
        case Serving.generate(prompt, temperature: opts.temperature, max_tokens: opts.max_tokens) do
          {:ok, text} -> {:ok, text}
          {:error, reason} -> {:error, reason}
        end
      end,
      labels: [
        processing: "Thinking...",
        ok: "",
        error: "Generation failed"
      ]
    )
  end

  # ── Helpers ──────────────────────────────────────────────────────────

  defp return_value(_opts), do: :ok
end
