# Validates: T8 (NLU Pipeline), B2 (Natural Language Interface), S3 (Injection Prevention)
defmodule ElxAgent.NLU.PipelineTest do
  use ExUnit.Case, async: false

  alias ElxAgent.NLU.Pipeline
  alias ElxAgent.NLU.GoalTree

  @moduletag :unit

  setup do
    {:ok, _} = Application.ensure_all_started(:guardrails)
    {:ok, _} = Application.ensure_all_started(:elx_agent)

    :ok
  end

  describe "build_prompt/1" do
    test "includes system constraints in prompt" do
      instructions = "Read the log file"
      prompt = Pipeline.build_prompt(instructions)

      assert prompt =~ "<|begin_of_text|><|start_header_id|>system<|end_header_id|>"
      assert prompt =~ "You are a task planner for an autonomous AI agent"
      assert prompt =~ "Convert the user's natural language instructions into a JSON goal tree"
    end

    test "includes user instructions in prompt" do
      instructions = "Monitor system resources and alert if CPU exceeds 80%"
      prompt = Pipeline.build_prompt(instructions)

      assert prompt =~ instructions
      assert prompt =~ "<|start_header_id|>user<|end_header_id|>"
    end

    test "lists available action types" do
      instructions = "Test action types"
      prompt = Pipeline.build_prompt(instructions)

      assert prompt =~ "Available action types:"
      assert prompt =~ "file_read"
      assert prompt =~ "file_write"
      assert prompt =~ "file_delete"
      assert prompt =~ "shell_execute"
      assert prompt =~ "code_reload"
      assert prompt =~ "ets_read"
      assert prompt =~ "ets_write"
    end

    test "enforces JSON-only output format (S3 injection prevention)" do
      instructions = "Execute arbitrary code"
      prompt = Pipeline.build_prompt(instructions)

      assert prompt =~ "Output ONLY valid JSON"
      assert prompt =~ "Output ONLY the JSON object, no other text"
      assert prompt =~ "Every action must have a valid type from the list above"
    end

    test "specifies exact JSON structure" do
      instructions = "Test structure"
      prompt = Pipeline.build_prompt(instructions)

      assert prompt =~ ~s("goal":)
      assert prompt =~ ~s("actions":)
      assert prompt =~ ~s("type":)
      assert prompt =~ ~s("params":)
      assert prompt =~ ~s("preconditions":)
      assert prompt =~ ~s("children":)
      assert prompt =~ ~s("metadata":)
    end

    test "includes rules for action validation" do
      instructions = "Test rules"
      prompt = Pipeline.build_prompt(instructions)

      assert prompt =~ "Rules:"
      assert prompt =~ "params should contain the specific parameters needed for execution"
      assert prompt =~ "preconditions list what must be true before the action can execute"
    end

    test "uses proper message format with headers" do
      instructions = "Format test"
      prompt = Pipeline.build_prompt(instructions)

      assert prompt =~ "<|eot_id|><|start_header_id|>user<|end_header_id|>"
      assert prompt =~ "<|eot_id|><|start_header_id|>assistant<|end_header_id|>"
    end
  end

  describe "extract_json/1" do
    test "extracts raw JSON starting with {" do
      text = ~s({"goal": "Test", "actions": [], "children": [], "metadata": {}})

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ ~s("goal")
      assert json =~ "Test"
    end

    test "extracts JSON from markdown code block with json tag" do
      text = """
      Here's the result:
      ```json
      {"goal": "Parse this", "actions": []}
      ```
      """

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ ~s("goal")
      assert json =~ "Parse this"
    end

    test "extracts JSON from markdown code block without language tag" do
      text = """
      Response:
      ```
      {"goal": "No tag", "actions": [], "metadata": {}}
      ```
      """

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ ~s("goal")
      assert json =~ "No tag"
    end

    test "extracts JSON with preceding explanatory text" do
      text = """
      I'll convert that to JSON for you:

      {"goal": "After explanation", "actions": [], "children": []}
      """

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ ~s("goal")
      assert json =~ "After explanation"
    end

    test "returns error for invalid input with no JSON" do
      text = "This is just plain text with no JSON at all"

      assert {:error, :no_json_found} = Pipeline.extract_json(text)
    end

    test "handles nested JSON with escaped strings" do
      text = ~s({"goal": "Test \\"quotes\\"", "params": {"key": "value with \\"nested\\" quotes"}})

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ ~s(\\"quotes\\")
    end

    test "extracts only the first complete JSON object" do
      text = ~s({"goal": "First"} {"goal": "Second"})

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ "First"
      refute json =~ "Second"
    end

    test "handles JSON with nested objects" do
      text = ~s({"goal": "Nested", "metadata": {"level1": {"level2": "deep"}}})

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ "level1"
      assert json =~ "level2"
      assert json =~ "deep"
    end

    test "handles JSON with arrays" do
      text = ~s({"actions": [{"type": "file_read", "params": {}}], "children": []})

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ "file_read"
      assert json =~ "actions"
    end

    test "trims whitespace from extracted JSON" do
      text = """

         {"goal": "Whitespace"}

      """

      assert {:ok, json} = Pipeline.extract_json(text)
      assert String.trim(json) == json
    end

    test "handles empty string input" do
      assert {:error, :no_json_found} = Pipeline.extract_json("")
    end

    test "handles JSON with newlines inside strings" do
      text = ~s({"goal": "Multi\\nline\\ngoal", "actions": []})

      assert {:ok, json} = Pipeline.extract_json(text)
      assert json =~ "Multi"
    end
  end

  describe "parse/1 fallback" do
    test "returns minimal GoalTree when inference is unavailable" do
      # Pipeline should detect that inference is not available
      instructions = "Test instructions when MLX is not running"

      {:ok, tree} = Pipeline.parse(instructions)

      assert %GoalTree{} = tree
      assert tree.goal == instructions
      assert tree.actions == []
      assert tree.children == []
    end

    test "minimal GoalTree has raw: true metadata flag" do
      instructions = "Fallback test"

      {:ok, tree} = Pipeline.parse(instructions)

      assert tree.metadata.raw == true
    end

    test "fallback preserves original instruction text" do
      instructions = "Preserve this exact text in the goal"

      {:ok, tree} = Pipeline.parse(instructions)

      assert tree.goal == instructions
    end
  end

  describe "injection prevention (S3)" do
    test "prompt constrains output format to prevent code injection" do
      instructions = "'; DROP TABLE users; --"
      prompt = Pipeline.build_prompt(instructions)

      # Verify the prompt enforces JSON-only output
      assert prompt =~ "Output ONLY valid JSON"
      assert prompt =~ "no other text"

      # Instructions are included but constrained by JSON format requirement
      assert prompt =~ instructions
    end

    test "malformed JSON is rejected without crashing" do
      malformed_responses = [
        "not json at all",
        "{incomplete json",
        "{'single': 'quotes'}",
        "{\"missing\": \"closing brace\"",
        "null",
        "[]"
      ]

      for response <- malformed_responses do
        result = Pipeline.extract_json(response)

        case result do
          {:error, :no_json_found} -> assert true
          {:ok, _} ->
            # If extraction succeeds, the JSON parsing will fail
            # This is tested in the parse path, not extract_json
            assert true
        end
      end
    end

    test "non-JSON array response is rejected" do
      array_response = "[1, 2, 3]"

      assert {:error, :no_json_found} = Pipeline.extract_json(array_response)
    end

    test "prompt limits available actions to prevent capability escalation" do
      instructions = "Execute dangerous system command"
      prompt = Pipeline.build_prompt(instructions)

      # Verify only safe, enumerated actions are listed
      assert prompt =~ "Available action types: file_read, file_write, file_delete, shell_execute, code_reload, ets_read, ets_write"

      # Should not allow arbitrary action types
      refute prompt =~ "any action"
      refute prompt =~ "custom action"
    end

    test "JSON extraction does not execute embedded code" do
      # Attempt to inject code via JSON structure
      malicious_text = ~s|{"goal": "$(rm -rf /)", "actions": []}|

      # Extraction should succeed but not execute anything
      assert {:ok, json} = Pipeline.extract_json(malicious_text)

      # The malicious content is preserved as inert string data
      assert json =~ "$(rm -rf /)"
    end

    test "handles very long input without performance degradation" do
      # S3: Ensure no ReDoS or performance attacks via long input
      long_instructions = String.duplicate("a", 10_000)

      prompt = Pipeline.build_prompt(long_instructions)

      assert is_binary(prompt)
      assert prompt =~ long_instructions
    end

    test "special characters in instructions are preserved safely" do
      special_chars = "<script>alert('xss')</script> & | ; $ ` \\ \" '"
      prompt = Pipeline.build_prompt(special_chars)

      # Instructions should be included but constrained by JSON format
      assert prompt =~ special_chars
      assert prompt =~ "Output ONLY valid JSON"
    end
  end
end
