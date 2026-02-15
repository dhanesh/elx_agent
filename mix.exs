# Satisfies: RT-4 (Umbrella Project Enforces OTP Application Isolation)
# The umbrella root coordinates two child applications:
#   :guardrails - immutable safety layer (compile-time invariants)
#   :elx_agent  - self-modifiable autonomous agent
defmodule ElxAgent.Umbrella.MixProject do
  use Mix.Project

  def project do
    [
      apps_path: "apps",
      version: "0.1.0",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases()
    ]
  end

  def cli do
    [preferred_envs: ["test.trace": :test]]
  end

  defp deps do
    # All dependencies are declared in child app mix.exs files.
    # The umbrella root has no direct dependencies.
    []
  end

  defp aliases do
    [
      test: ["test --trace"]
    ]
  end
end
