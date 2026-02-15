# Satisfies: RT-4 (OTP Application Isolation), S1 (Immutable Safety Guardrails)
# The :guardrails application is the immutable safety layer. It is a separate
# OTP application from :elx_agent, exploiting BEAM's application-level module
# isolation to prevent the agent from hot-reloading guardrail modules (TN1).
defmodule Guardrails.MixProject do
  use Mix.Project

  def project do
    [
      app: :guardrails,
      version: "0.1.0",
      build_path: "../../_build",
      config_path: "../../config/config.exs",
      deps_path: "../../deps",
      lockfile: "../../mix.lock",
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      mod: {Guardrails.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      # Telemetry for observable guardrail events (O1: Telemetry-Driven Monitoring)
      {:telemetry, "~> 1.0"}
    ]
  end
end
