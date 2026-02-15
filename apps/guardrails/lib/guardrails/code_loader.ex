defmodule Guardrails.CodeLoader do
  @moduledoc """
  Namespace-restricted module loader for hot-code reloading.

  Satisfies: T9 (Hot-Code Reloading), S1 (Immutable Guardrails),
             RT-5 (Namespace Restrictions), TN1 (App Boundary),
             TN8 (Build-Order Dependency)

  This module wraps `:code.load_binary/3` with namespace validation. It is the
  ONLY sanctioned path for the agent to load compiled code at runtime.

  Policy:
    - Modules prefixed with `Elixir.ElxAgent.Behaviors.` are ALLOWED
    - Modules prefixed with `Elixir.Guardrails.` are ALWAYS REJECTED
    - Modules matching any entry in `protected_namespaces` config are REJECTED
    - All other modules are REJECTED (whitelist approach)

  This is a pure module with no GenServer state. It is invoked by
  `Guardrails.Sandbox` when handling `:code_reload` actions.
  """

  @allowed_prefix "Elixir.ElxAgent.Behaviors."
  @guardrails_prefix "Elixir.Guardrails."

  @doc """
  Loads a compiled module binary, subject to namespace restrictions.

  Returns:
    - `:ok` on successful load
    - `{:error, :restricted_namespace, reason}` if the namespace is protected
  """
  @spec load_module(atom(), binary()) :: :ok | {:error, :restricted_namespace, String.t()}
  def load_module(module, binary) when is_atom(module) and is_binary(binary) do
    module_name = Atom.to_string(module)

    cond do
      String.starts_with?(module_name, @guardrails_prefix) ->
        reason = "Cannot modify guardrail modules"
        emit_telemetry(module, :denied, reason)
        {:error, :restricted_namespace, reason}

      protected_namespace?(module) ->
        reason = "Module #{module_name} is in a protected namespace"
        emit_telemetry(module, :denied, reason)
        {:error, :restricted_namespace, reason}

      String.starts_with?(module_name, @allowed_prefix) ->
        charlist_name = String.to_charlist(inspect(module))
        {:module, ^module} = :code.load_binary(module, charlist_name, binary)
        emit_telemetry(module, :allowed, nil)
        :ok

      true ->
        reason = "Module #{module_name} is not in an allowed namespace (must be under ElxAgent.Behaviors.*)"
        emit_telemetry(module, :denied, reason)
        {:error, :restricted_namespace, reason}
    end
  end

  @doc """
  Returns true if the module is in an allowed namespace for hot-code loading.

  Only modules under `ElxAgent.Behaviors.*` are allowed.
  """
  @spec allowed_namespace?(atom()) :: boolean()
  def allowed_namespace?(module) when is_atom(module) do
    module_name = Atom.to_string(module)

    String.starts_with?(module_name, @allowed_prefix) and
      not String.starts_with?(module_name, @guardrails_prefix) and
      not protected_namespace?(module)
  end

  @doc """
  Returns true if the module is in a protected namespace.

  Checks against the `Guardrails.*` prefix and any additional namespaces
  defined in `:elx_agent` application config under `:protected_namespaces`.
  """
  @spec protected_namespace?(atom()) :: boolean()
  def protected_namespace?(module) when is_atom(module) do
    module_name = Atom.to_string(module)

    protected_prefixes =
      Application.get_env(:elx_agent, :protected_namespaces, ["Guardrails"])
      |> Enum.map(fn ns -> "Elixir.#{ns}." end)

    Enum.any?(protected_prefixes, fn prefix ->
      String.starts_with?(module_name, prefix)
    end)
  end

  # ── Telemetry ───────────────────────────────────────────────────────

  defp emit_telemetry(module, verdict, reason) do
    :telemetry.execute(
      [:elx_agent, :code_loader, :load],
      %{system_time: System.system_time(:nanosecond)},
      %{
        module: module,
        verdict: verdict,
        reason: reason
      }
    )
  end
end
