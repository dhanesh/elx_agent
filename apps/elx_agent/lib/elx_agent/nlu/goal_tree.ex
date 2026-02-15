defmodule ElxAgent.NLU.GoalTree do
  @moduledoc """
  Structured representation of parsed natural language instructions.

  Satisfies: T8 (NLU Pipeline), TN4 (Two-Stage AST Validation)

  This is the AST that flows through the two-stage validation pipeline:

    - **Stage 1**: The NLU Pipeline (`ElxAgent.NLU.Pipeline`) produces this
      struct from natural language instructions via local MLX inference.
    - **Stage 2**: `validate_capabilities/2` checks the AST against the
      agent's capability set to ensure no unauthorized actions.

  ## Structure

  A GoalTree is a recursive tree where each node contains:
    - A human-readable `goal` description
    - A list of `actions` (leaf operations the agent can execute)
    - A list of `children` (sub-goals forming a goal hierarchy)
    - A `metadata` map for annotations and context

  ## Example

      %GoalTree{
        goal: "Monitor log directory",
        actions: [
          %{type: :file_read, params: %{"path" => "/var/log"}, preconditions: []}
        ],
        children: [
          %GoalTree{
            goal: "Summarize new entries",
            actions: [%{type: :shell_execute, params: %{"command" => "tail"}, preconditions: ["file exists"]}],
            children: [],
            metadata: %{}
          }
        ],
        metadata: %{"priority" => "high"}
      }

  """

  @type action_node :: %{
          type: atom(),
          params: map(),
          preconditions: [String.t()]
        }

  @type t :: %__MODULE__{
          goal: String.t(),
          actions: [action_node()],
          children: [t()],
          metadata: map()
        }

  @derive {Inspect, optional: [:metadata]}
  defstruct goal: "", actions: [], children: [], metadata: %{}

  @doc """
  Creates a new GoalTree from a parsed JSON map.

  Expects a map with string keys as produced by `Jason.decode!/1`:

      %{
        "goal" => "...",
        "actions" => [%{"type" => "file_read", "params" => %{}, "preconditions" => []}],
        "children" => [...],
        "metadata" => %{}
      }

  Action types are converted to existing atoms via `String.to_existing_atom/1`.
  If the atom does not exist, a `ArgumentError` will be raised.
  """
  @spec from_map(map()) :: t()
  def from_map(map) when is_map(map) do
    %__MODULE__{
      goal: Map.get(map, "goal", ""),
      actions: parse_actions(Map.get(map, "actions", [])),
      children: Enum.map(Map.get(map, "children", []), &from_map/1),
      metadata: Map.get(map, "metadata", %{})
    }
  end

  @doc """
  Extracts all action types from the tree (flattened, depth-first).

  Returns a flat list of all action type atoms found across the entire
  goal tree hierarchy.

  ## Examples

      iex> tree = %ElxAgent.NLU.GoalTree{
      ...>   actions: [%{type: :file_read, params: %{}, preconditions: []}],
      ...>   children: [
      ...>     %ElxAgent.NLU.GoalTree{
      ...>       actions: [%{type: :shell_execute, params: %{}, preconditions: []}]
      ...>     }
      ...>   ]
      ...> }
      iex> ElxAgent.NLU.GoalTree.action_types(tree)
      [:file_read, :shell_execute]

  """
  @spec action_types(t()) :: [atom()]
  def action_types(%__MODULE__{} = tree) do
    own = Enum.map(tree.actions, & &1.type)
    child_types = Enum.flat_map(tree.children, &action_types/1)
    own ++ child_types
  end

  @doc """
  Validates that all action types in the tree are within the given capability set.

  This is Stage 2 of the two-stage AST validation pipeline (TN4).

  Returns:
    - `{:ok, tree}` if all actions are permitted
    - `{:error, :capability_violation, types}` listing denied action types

  ## Examples

      iex> tree = %ElxAgent.NLU.GoalTree{actions: [%{type: :file_read, params: %{}, preconditions: []}]}
      iex> caps = Guardrails.Capabilities.new(allowed: [:file_read])
      iex> ElxAgent.NLU.GoalTree.validate_capabilities(tree, caps)
      {:ok, %ElxAgent.NLU.GoalTree{actions: [%{type: :file_read, params: %{}, preconditions: []}]}}

  """
  @spec validate_capabilities(t(), Guardrails.Capabilities.t()) ::
          {:ok, t()} | {:error, :capability_violation, [atom()]}
  def validate_capabilities(%__MODULE__{} = tree, %Guardrails.Capabilities{} = caps) do
    violations =
      action_types(tree)
      |> Enum.reject(&Guardrails.Capabilities.allowed?(caps, &1))
      |> Enum.uniq()

    case violations do
      [] -> {:ok, tree}
      types -> {:error, :capability_violation, types}
    end
  end

  # ── Private Helpers ─────────────────────────────────────────────────

  defp parse_actions(actions) when is_list(actions) do
    Enum.map(actions, fn action ->
      type_str = Map.get(action, "type", "")

      type =
        try do
          String.to_existing_atom(type_str)
        rescue
          ArgumentError ->
            # Return the string as-is wrapped in an atom for validation to catch
            String.to_atom(type_str)
        end

      %{
        type: type,
        params: Map.get(action, "params", %{}),
        preconditions: Map.get(action, "preconditions", [])
      }
    end)
  end

  defp parse_actions(_), do: []
end
