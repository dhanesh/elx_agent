# Satisfies: RT-4 (OTP Application Isolation), T2 (elixir_mlx Integration),
#            T7 (Multi-Agent Architecture Primitives)
# The :elx_agent application is the self-modifiable autonomous agent layer.
# It depends on :guardrails (in_umbrella), ensuring the safety layer is always
# started first and remains immutable to agent self-modification (TN1, TN8).
defmodule ElxAgent.MixProject do
  use Mix.Project

  def project do
    [
      app: :elx_agent,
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
      mod: {ElxAgent.Application, []},
      extra_applications: [:logger]
    ]
  end

  defp deps do
    [
      # Immutable safety layer - must start before agent (TN1, TN8 build-order dependency)
      {:guardrails, in_umbrella: true},

      # Nx tensor framework for numerical computing (T2)
      {:nx, "~> 0.9"},

      # Local MLX NIF bindings for Apple Silicon inference (T2, B1: zero cloud AI)
      {:elixir_mlx, path: "../../../elixir_mlx"},

      # Neural network framework for model definition (T8: NLU Pipeline)
      {:axon, "~> 0.8"},

      # HTTP client for HuggingFace Hub model downloads (B1: initial model fetch only)
      {:req, "~> 0.5"},

      # JSON encoding/decoding for structured NLU output (TN4: two-stage AST validation)
      {:jason, "~> 1.4"},

      # HuggingFace tokenizer bindings for text tokenization (T8: NLU Pipeline)
      {:tokenizers, "~> 0.4"},

      # Telemetry for observable agent state (U1, O1: Telemetry-Driven Monitoring)
      {:telemetry, "~> 1.0"},

      # TUI library for interactive terminal interface (B3: Single Lightweight Dependency, RT-1)
      {:owl, "~> 0.13"}
    ]
  end
end
