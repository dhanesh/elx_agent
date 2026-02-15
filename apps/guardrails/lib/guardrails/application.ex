defmodule Guardrails.Application do
  @moduledoc """
  OTP Application for the Guardrails safety layer.

  Satisfies: T1 (OTP Supervision), S1 (Immutable Guardrails), RT-4 (App Isolation)

  This application supervises the three core guardrail processes:
    1. AuditLog   - append-only audit trail (DETS-backed)
    2. StateHolder - ETS heir for agent crash recovery
    3. Sandbox    - capability-based action mediator

  The supervision strategy is :one_for_one because each child is independently
  recoverable. A crash in AuditLog should not bring down the Sandbox, and vice
  versa. The max_restarts/max_seconds values (3/5) prevent infinite restart
  loops while allowing transient failures to self-heal.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      Guardrails.AuditLog,
      Guardrails.StateHolder,
      Guardrails.Sandbox
    ]

    opts = [
      strategy: :one_for_one,
      name: Guardrails.Supervisor,
      max_restarts: 3,
      max_seconds: 5
    ]

    Supervisor.start_link(children, opts)
  end
end
