# Satisfies: S1 (Immutable Safety Guardrails), RT-4 (OTP Application Isolation)
defmodule Guardrails do
  @moduledoc """
  The immutable safety layer for the ElxAgent autonomous AI system.

  This OTP application provides compile-time invariant safety constraints that
  the agent cannot modify at runtime. It lives in a separate OTP application
  from the agent, exploiting BEAM's application-level module isolation to
  prevent hot-code-reloading of guardrail modules (TN1 resolution).

  ## Responsibilities

  - **Module namespace enforcement** (RT-5): Validates that hot-reload requests
    only target allowed module namespaces (e.g., `ElxAgent.Behaviors.*`).
  - **Action sandboxing** (RT-8/S4): Mediates all agent actions through a
    capability-based permission system.
  - **Audit logging** (RT-11/S5): Maintains an append-only audit trail of all
    agent actions, inaccessible to the agent for modification.
  - **State holding** (RT-7): Acts as ETS table heir for crash-resistant agent state.

  ## Architecture

  The guardrails application starts its own supervision tree, independent of and
  protected from the agent's supervision tree. The agent application depends on
  `:guardrails` (declared in its `mix.exs`), ensuring guardrails are always
  started first and remain running even if the agent crashes.

  ## Usage

      iex> Guardrails.version()
      "0.1.0"

  """

  @version Mix.Project.config()[:version]

  @doc """
  Returns the current version of the Guardrails application.

  ## Examples

      iex> Guardrails.version()
      "0.1.0"

  """
  @spec version() :: String.t()
  def version, do: @version
end
