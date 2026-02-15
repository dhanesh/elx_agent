defmodule ElxAgent.NLU.Pipeline do
  @moduledoc """
  Natural Language Understanding pipeline for converting instructions to GoalTree AST.

  Satisfies: T8 (NLU Pipeline), B2 (Natural Language Interface),
             TN4 (Two-Stage AST Validation), S3 (Injection Prevention)

  The NLU pipeline is a two-stage process:

    1. **Stage 1 (this module)**: Uses local MLX inference to convert natural
       language instructions into a structured JSON representation, then parses
       that into a `%GoalTree{}` AST.

    2. **Stage 2 (GoalTree.validate_capabilities/2)**: The produced AST is
       validated against the agent's capability set before any actions execute.

  ## Injection Prevention (S3)

  The system prompt is carefully constructed to constrain model output to
  a specific JSON schema. The model is instructed to output ONLY valid JSON
  with a predefined structure, limiting the attack surface for prompt injection.
  All model output is parsed as JSON and validated structurally before execution.
  """

  alias ElxAgent.NLU.GoalTree

  require Logger

  @available_actions [
    "file_read",
    "file_write",
    "file_delete",
    "shell_execute",
    "code_reload",
    "ets_read",
    "ets_write"
  ]

  @doc """
  Parses natural language instructions into a structured GoalTree.

  This is the main entry point for the NLU pipeline. It:
    1. Builds a structured prompt for the model
    2. Calls MLX inference for text generation
    3. Extracts JSON from the model response
    4. Parses JSON into a `%GoalTree{}` struct

  Returns:
    - `{:ok, %GoalTree{}}` on success
    - `{:error, :inference_unavailable}` if the model is not loaded
    - `{:error, :parse_failed, raw_response}` if JSON extraction/parsing fails
    - `{:error, reason}` for other failures
  """
  @spec parse(String.t()) :: {:ok, GoalTree.t()} | {:error, term()}
  def parse(instructions) when is_binary(instructions) do
    if not ElxAgent.Inference.Serving.available?() do
      # Fallback: create a minimal goal tree without inference
      Logger.info("[NLU Pipeline] Inference unavailable, creating minimal goal tree")
      {:ok, %GoalTree{goal: instructions, actions: [], children: [], metadata: %{raw: true}}}
    else
      prompt = build_prompt(instructions)

      case ElxAgent.Inference.Serving.generate(prompt, max_tokens: 512, temperature: 0.1) do
        {:ok, response} ->
          parse_response(response)

        {:error, reason} ->
          Logger.warning("[NLU Pipeline] Inference failed: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  @doc """
  Builds the system + user prompt for structured JSON output.

  The system prompt constrains the model to output a specific JSON schema
  that maps to the GoalTree structure. This acts as a structural guard
  against prompt injection (S3).
  """
  @spec build_prompt(String.t()) :: String.t()
  def build_prompt(instructions) do
    actions_list = Enum.join(@available_actions, ", ")

    """
    <|begin_of_text|><|start_header_id|>system<|end_header_id|>

    You are a task planner for an autonomous AI agent. Convert the user's natural language instructions into a JSON goal tree.

    Output ONLY valid JSON with this exact structure:
    {
      "goal": "High-level description of the goal",
      "actions": [
        {
          "type": "action_type",
          "params": {"key": "value"},
          "preconditions": ["condition1"]
        }
      ],
      "children": [],
      "metadata": {}
    }

    Available action types: #{actions_list}

    Rules:
    - Output ONLY the JSON object, no other text
    - Every action must have a valid type from the list above
    - Use children for multi-step goals that decompose into sub-goals
    - params should contain the specific parameters needed for execution
    - preconditions list what must be true before the action can execute<|eot_id|><|start_header_id|>user<|end_header_id|>

    #{instructions}<|eot_id|><|start_header_id|>assistant<|end_header_id|>

    """
  end

  @doc """
  Extracts JSON from model response text.

  Handles multiple response formats:
    1. Raw JSON object starting with `{`
    2. JSON wrapped in markdown code blocks (```json ... ```)
    3. JSON preceded by explanatory text

  Returns `{:ok, json_string}` or `{:error, :no_json_found}`.
  """
  @spec extract_json(String.t()) :: {:ok, String.t()} | {:error, :no_json_found}
  def extract_json(text) when is_binary(text) do
    text = String.trim(text)

    cond do
      # Try markdown code block first
      json = extract_code_block(text) ->
        {:ok, json}

      # Try raw JSON starting with {
      json = extract_raw_json(text) ->
        {:ok, json}

      true ->
        {:error, :no_json_found}
    end
  end

  # ── Private Implementation ─────────────────────────────────────────

  defp parse_response(response) do
    case extract_json(response) do
      {:ok, json_string} ->
        case Jason.decode(json_string) do
          {:ok, map} when is_map(map) ->
            goal_tree = GoalTree.from_map(map)
            {:ok, goal_tree}

          {:ok, _other} ->
            {:error, :parse_failed, response}

          {:error, _decode_error} ->
            {:error, :parse_failed, response}
        end

      {:error, :no_json_found} ->
        {:error, :parse_failed, response}
    end
  end

  defp extract_code_block(text) do
    # Match ```json ... ``` or ``` ... ```
    case Regex.run(~r/```(?:json)?\s*\n?(.*?)\n?\s*```/s, text) do
      [_, json] -> String.trim(json)
      _ -> nil
    end
  end

  defp extract_raw_json(text) do
    # Find the first { and match to the closing }
    case find_json_bounds(text) do
      {:ok, json} -> json
      :error -> nil
    end
  end

  defp find_json_bounds(text) do
    case :binary.match(text, "{") do
      {start, _} ->
        substring = binary_part(text, start, byte_size(text) - start)
        # Walk through to find matching closing brace
        case find_matching_brace(substring) do
          {:ok, end_pos} ->
            {:ok, binary_part(substring, 0, end_pos + 1)}

          :error ->
            :error
        end

      :nomatch ->
        :error
    end
  end

  defp find_matching_brace(text) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({0, 0, false, false}, fn char, {depth, pos, in_string, escaped} ->
      cond do
        escaped ->
          {:cont, {depth, pos + 1, in_string, false}}

        char == "\\" and in_string ->
          {:cont, {depth, pos + 1, in_string, true}}

        char == "\"" ->
          {:cont, {depth, pos + 1, not in_string, false}}

        in_string ->
          {:cont, {depth, pos + 1, in_string, false}}

        char == "{" ->
          {:cont, {depth + 1, pos + 1, in_string, false}}

        char == "}" ->
          new_depth = depth - 1
          if new_depth == 0 do
            {:halt, {:ok, pos}}
          else
            {:cont, {new_depth, pos + 1, in_string, false}}
          end

        true ->
          {:cont, {depth, pos + 1, in_string, false}}
      end
    end)
    |> case do
      {:ok, pos} -> {:ok, pos}
      {_, _, _, _} -> :error
    end
  end
end
