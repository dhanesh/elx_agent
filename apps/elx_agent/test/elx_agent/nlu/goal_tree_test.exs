# Validates: T8 (NLU GoalTree AST), S3 (Injection Prevention), TN4 (Two-Stage Validation)
defmodule ElxAgent.NLU.GoalTreeTest do
  use ExUnit.Case, async: false

  alias ElxAgent.NLU.GoalTree
  alias Guardrails.Capabilities

  @moduletag :unit

  setup do
    {:ok, _} = Application.ensure_all_started(:guardrails)
    {:ok, _} = Application.ensure_all_started(:elx_agent)

    :ok
  end

  describe "from_map/1" do
    test "converts valid JSON map to GoalTree struct" do
      map = %{
        "goal" => "Read configuration file",
        "actions" => [
          %{"type" => "file_read", "params" => %{"path" => "/etc/config"}, "preconditions" => []}
        ],
        "children" => [],
        "metadata" => %{"priority" => "high"}
      }

      tree = GoalTree.from_map(map)

      assert %GoalTree{} = tree
      assert tree.goal == "Read configuration file"
      assert length(tree.actions) == 1
      assert hd(tree.actions).type == :file_read
      assert hd(tree.actions).params == %{"path" => "/etc/config"}
      assert hd(tree.actions).preconditions == []
      assert tree.metadata == %{"priority" => "high"}
    end

    test "handles nested children recursively" do
      map = %{
        "goal" => "Monitor logs",
        "actions" => [%{"type" => "file_read", "params" => %{}, "preconditions" => []}],
        "children" => [
          %{
            "goal" => "Analyze errors",
            "actions" => [%{"type" => "shell_execute", "params" => %{"cmd" => "grep ERROR"}, "preconditions" => ["file exists"]}],
            "children" => [],
            "metadata" => %{}
          }
        ],
        "metadata" => %{}
      }

      tree = GoalTree.from_map(map)

      assert tree.goal == "Monitor logs"
      assert length(tree.children) == 1
      child = hd(tree.children)
      assert child.goal == "Analyze errors"
      assert hd(child.actions).type == :shell_execute
      assert hd(child.actions).preconditions == ["file exists"]
    end

    test "provides defaults for missing fields" do
      minimal_map = %{"goal" => "Minimal goal"}

      tree = GoalTree.from_map(minimal_map)

      assert tree.goal == "Minimal goal"
      assert tree.actions == []
      assert tree.children == []
      assert tree.metadata == %{}
    end

    test "defaults to empty string when goal is missing" do
      empty_map = %{}

      tree = GoalTree.from_map(empty_map)

      assert tree.goal == ""
      assert tree.actions == []
      assert tree.children == []
      assert tree.metadata == %{}
    end

    test "converts action type strings to atoms" do
      map = %{
        "goal" => "Execute actions",
        "actions" => [
          %{"type" => "file_read", "params" => %{}, "preconditions" => []},
          %{"type" => "ets_write", "params" => %{}, "preconditions" => []}
        ]
      }

      tree = GoalTree.from_map(map)

      types = Enum.map(tree.actions, & &1.type)
      assert types == [:file_read, :ets_write]
    end

    test "handles non-existent action type atoms by creating new atoms" do
      map = %{
        "goal" => "Injection test",
        "actions" => [
          %{"type" => "malicious_action_that_does_not_exist", "params" => %{}, "preconditions" => []}
        ]
      }

      tree = GoalTree.from_map(map)

      # The action type will be created as a new atom
      assert is_atom(hd(tree.actions).type)
      assert hd(tree.actions).type == :malicious_action_that_does_not_exist
    end

    test "handles empty actions list" do
      map = %{"goal" => "No actions", "actions" => []}

      tree = GoalTree.from_map(map)

      assert tree.actions == []
    end

    test "handles deeply nested children" do
      map = %{
        "goal" => "Level 1",
        "children" => [
          %{
            "goal" => "Level 2",
            "children" => [
              %{
                "goal" => "Level 3",
                "actions" => [%{"type" => "file_read", "params" => %{}, "preconditions" => []}],
                "children" => []
              }
            ]
          }
        ]
      }

      tree = GoalTree.from_map(map)

      assert tree.goal == "Level 1"
      level2 = hd(tree.children)
      assert level2.goal == "Level 2"
      level3 = hd(level2.children)
      assert level3.goal == "Level 3"
      assert hd(level3.actions).type == :file_read
    end
  end

  describe "action_types/1" do
    test "extracts action types from flat tree" do
      tree = %GoalTree{
        goal: "Simple goal",
        actions: [
          %{type: :file_read, params: %{}, preconditions: []},
          %{type: :file_write, params: %{}, preconditions: []}
        ],
        children: []
      }

      types = GoalTree.action_types(tree)

      assert types == [:file_read, :file_write]
    end

    test "extracts action types from nested tree (depth-first)" do
      tree = %GoalTree{
        goal: "Parent",
        actions: [%{type: :file_read, params: %{}, preconditions: []}],
        children: [
          %GoalTree{
            goal: "Child 1",
            actions: [%{type: :shell_execute, params: %{}, preconditions: []}],
            children: []
          },
          %GoalTree{
            goal: "Child 2",
            actions: [%{type: :ets_write, params: %{}, preconditions: []}],
            children: [
              %GoalTree{
                goal: "Grandchild",
                actions: [%{type: :code_reload, params: %{}, preconditions: []}],
                children: []
              }
            ]
          }
        ]
      }

      types = GoalTree.action_types(tree)

      assert types == [:file_read, :shell_execute, :ets_write, :code_reload]
    end

    test "returns empty list for tree with no actions" do
      tree = %GoalTree{
        goal: "No actions",
        actions: [],
        children: [
          %GoalTree{goal: "Also no actions", actions: [], children: []}
        ]
      }

      types = GoalTree.action_types(tree)

      assert types == []
    end

    test "handles tree with only children having actions" do
      tree = %GoalTree{
        goal: "Parent with no actions",
        actions: [],
        children: [
          %GoalTree{
            goal: "Child with actions",
            actions: [%{type: :file_delete, params: %{}, preconditions: []}],
            children: []
          }
        ]
      }

      types = GoalTree.action_types(tree)

      assert types == [:file_delete]
    end
  end

  describe "validate_capabilities/2" do
    test "returns {:ok, tree} when all actions are allowed" do
      tree = %GoalTree{
        actions: [
          %{type: :file_read, params: %{}, preconditions: []},
          %{type: :ets_read, params: %{}, preconditions: []}
        ],
        children: []
      }

      caps = Capabilities.new(allowed: [:file_read, :ets_read, :shell_execute])

      assert {:ok, ^tree} = GoalTree.validate_capabilities(tree, caps)
    end

    test "returns {:error, :capability_violation, types} for denied actions" do
      tree = %GoalTree{
        actions: [
          %{type: :file_write, params: %{}, preconditions: []}
        ],
        children: []
      }

      caps = Capabilities.new(allowed: [:file_read])

      assert {:error, :capability_violation, [:file_write]} = GoalTree.validate_capabilities(tree, caps)
    end

    test "validates nested actions and returns all violations" do
      tree = %GoalTree{
        actions: [%{type: :file_read, params: %{}, preconditions: []}],
        children: [
          %GoalTree{
            actions: [%{type: :shell_execute, params: %{}, preconditions: []}],
            children: []
          },
          %GoalTree{
            actions: [%{type: :file_delete, params: %{}, preconditions: []}],
            children: []
          }
        ]
      }

      caps = Capabilities.new(allowed: [:file_read, :ets_read])

      assert {:error, :capability_violation, violations} = GoalTree.validate_capabilities(tree, caps)
      assert :shell_execute in violations
      assert :file_delete in violations
      assert length(violations) == 2
    end

    test "deny-overrides-allow (S2 cross-check)" do
      tree = %GoalTree{
        actions: [%{type: :file_write, params: %{}, preconditions: []}],
        children: []
      }

      # Even if file_write is in allowed, deny takes precedence
      caps = Capabilities.new(
        allowed: [:file_write, :file_read],
        denied: [:file_write]
      )

      assert {:error, :capability_violation, [:file_write]} = GoalTree.validate_capabilities(tree, caps)
    end

    test "detects injection: action type not in any valid set (S3)" do
      tree = %GoalTree{
        actions: [
          %{type: :malicious_unknown_action, params: %{}, preconditions: []}
        ],
        children: []
      }

      caps = Capabilities.new(allowed: [:file_read, :file_write])

      # Unknown action type should be rejected as it's not in the allowed set
      assert {:error, :capability_violation, [:malicious_unknown_action]} =
        GoalTree.validate_capabilities(tree, caps)
    end

    test "returns unique violation types even if duplicated in tree" do
      tree = %GoalTree{
        actions: [
          %{type: :file_write, params: %{}, preconditions: []},
          %{type: :file_write, params: %{"different" => "params"}, preconditions: []}
        ],
        children: [
          %GoalTree{
            actions: [%{type: :file_write, params: %{}, preconditions: []}],
            children: []
          }
        ]
      }

      caps = Capabilities.new(allowed: [:file_read])

      assert {:error, :capability_violation, [:file_write]} = GoalTree.validate_capabilities(tree, caps)
    end

    test "handles empty tree successfully" do
      tree = %GoalTree{actions: [], children: []}
      caps = Capabilities.new(allowed: [:file_read])

      assert {:ok, ^tree} = GoalTree.validate_capabilities(tree, caps)
    end

    test "validates complex nested structure with mixed permissions" do
      tree = %GoalTree{
        actions: [%{type: :file_read, params: %{}, preconditions: []}],
        children: [
          %GoalTree{
            actions: [%{type: :ets_read, params: %{}, preconditions: []}],
            children: [
              %GoalTree{
                actions: [%{type: :shell_execute, params: %{}, preconditions: []}],
                children: []
              }
            ]
          }
        ]
      }

      # Only file_read and ets_read allowed, shell_execute should violate
      caps = Capabilities.new(allowed: [:file_read, :ets_read])

      assert {:error, :capability_violation, [:shell_execute]} =
        GoalTree.validate_capabilities(tree, caps)
    end
  end
end
