defmodule Guardrails.Capabilities do
  @moduledoc """
  Pure capability type system for action sandboxing.

  Satisfies: S4 (Action Sandboxing), TN3 (Tiered Capability Model), RT-8

  This module is stateless. It defines the capability struct and provides
  functions for querying and modifying capability sets. No GenServer, no ETS,
  no side effects.

  The capability model follows a deny-overrides-allow policy: if an action
  type appears in both `allowed` and `denied`, the denial wins. This ensures
  that security restrictions cannot be circumvented by granting capabilities
  after a deny has been established.
  """

  @type capability ::
          :file_read
          | :file_write
          | :file_delete
          | :shell_execute
          | :code_reload
          | :supervision_modify
          | :agent_spawn
          | :network_local
          | :ets_read
          | :ets_write

  @type t :: %__MODULE__{
          allowed: MapSet.t(capability()),
          denied: MapSet.t(capability()),
          protected_namespaces: [String.t()],
          protected_supervisors: [atom()],
          max_memory_bytes: non_neg_integer()
        }

  @enforce_keys []
  @derive {Inspect, optional: [:max_memory_bytes]}
  defstruct allowed: MapSet.new(),
            denied: MapSet.new([:network_external]),
            protected_namespaces: ["Guardrails"],
            protected_supervisors: [Guardrails.Supervisor],
            max_memory_bytes: 4 * 1024 * 1024 * 1024

  @doc """
  Creates a new capability set, merging provided options with defaults.

  Accepts a keyword list with the following keys:
    - `:allowed`              - list of capability atoms
    - `:denied`               - list of capability atoms
    - `:protected_namespaces` - list of namespace strings
    - `:protected_supervisors` - list of supervisor atoms
    - `:max_memory_bytes`     - integer memory ceiling

  ## Examples

      iex> caps = Guardrails.Capabilities.new(allowed: [:file_read, :shell_execute])
      iex> MapSet.member?(caps.allowed, :file_read)
      true
  """
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    defaults = %__MODULE__{}

    allowed =
      case Keyword.get(opts, :allowed) do
        nil -> defaults.allowed
        list when is_list(list) -> MapSet.new(list)
        %MapSet{} = set -> set
      end

    denied =
      case Keyword.get(opts, :denied) do
        nil -> defaults.denied
        list when is_list(list) -> MapSet.new(list)
        %MapSet{} = set -> set
      end

    %__MODULE__{
      allowed: allowed,
      denied: denied,
      protected_namespaces:
        Keyword.get(opts, :protected_namespaces, defaults.protected_namespaces),
      protected_supervisors:
        Keyword.get(opts, :protected_supervisors, defaults.protected_supervisors),
      max_memory_bytes: Keyword.get(opts, :max_memory_bytes, defaults.max_memory_bytes)
    }
  end

  @doc """
  Returns true if `action_type` is in the allowed set and NOT in the denied set.

  Deny-overrides-allow: if an action appears in both sets, it is denied.
  """
  @spec allowed?(t(), capability()) :: boolean()
  def allowed?(%__MODULE__{allowed: allowed, denied: denied}, action_type) do
    MapSet.member?(allowed, action_type) and not MapSet.member?(denied, action_type)
  end

  @doc """
  Builds a Capabilities struct from `:elx_agent` application config.

  Reads the `:default_capabilities` key from `:elx_agent` config and constructs
  a struct with those capabilities in the allowed set. Also reads
  `:protected_namespaces` and `:max_memory_bytes` from config.
  """
  @spec from_config() :: t()
  def from_config do
    allowed_list = Application.get_env(:elx_agent, :default_capabilities, [])
    protected_ns = Application.get_env(:elx_agent, :protected_namespaces, ["Guardrails"])
    max_mem = Application.get_env(:elx_agent, :max_memory_bytes, 4 * 1024 * 1024 * 1024)

    new(
      allowed: allowed_list,
      protected_namespaces: protected_ns,
      max_memory_bytes: max_mem
    )
  end

  @doc """
  Grants a capability by adding it to the allowed set.

  Returns the capability set unchanged if the capability is in the denied set,
  since deny-overrides-allow. This prevents escalation past explicit denials.
  """
  @spec grant(t(), capability()) :: t()
  def grant(%__MODULE__{denied: denied} = caps, capability) do
    if MapSet.member?(denied, capability) do
      caps
    else
      %{caps | allowed: MapSet.put(caps.allowed, capability)}
    end
  end

  @doc """
  Denies a capability by adding it to the denied set and removing it from allowed.

  This is an irrevocable operation within the lifetime of this struct: once
  denied, the capability cannot be re-granted via `grant/2` (it would be
  blocked by the denied set check).
  """
  @spec deny(t(), capability()) :: t()
  def deny(%__MODULE__{} = caps, capability) do
    %{caps | denied: MapSet.put(caps.denied, capability), allowed: MapSet.delete(caps.allowed, capability)}
  end
end
