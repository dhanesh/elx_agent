# Satisfies: RT-3 (Model selection is configuration), RT-6 (Nx.Serving backend config),
#            RT-9 (Pulse intervals), RT-11 (Audit log path), RT-5 (Protected namespaces)
import Config

# --- ElxAgent Configuration ---
# Core agent settings for the self-modifiable autonomous agent application.
config :elx_agent,
  # HuggingFace model repository for local MLX inference (B1: zero cloud dependency)
  model_repo: "mlx-community/Llama-3.2-3B-Instruct-4bit",
  # Memory ceiling per agent in bytes (T6: Memory Budget Per Agent)
  max_memory_bytes: 4 * 1024 * 1024 * 1024,
  # Layer 1 health pulse interval in ms (RT-9: no MLX dependency)
  health_pulse_interval_ms: 1_000,
  # Layer 2 reflection pulse adaptive range in ms (T5: Adaptive Pulse Frequency)
  reflection_pulse_min_interval_ms: 1_000,
  reflection_pulse_max_interval_ms: 30_000,
  # Append-only audit log path (RT-11: Audit Log in Guardrail Application)
  audit_log_path: "priv/audit.dets",
  # Default capability set for new agents (S4: Action Sandboxing)
  default_capabilities: [:file_read, :shell_execute],
  # Namespaces the agent cannot hot-reload (S1/RT-5: Module Loading Namespace Restrictions)
  protected_namespaces: ["Guardrails"],
  # Local model cache directory (B1: offline operation)
  hub_cache_dir: "~/.cache/elx_agent/models"

# --- Nx Backend Configuration ---
# All tensor operations use the MLX backend for Apple Silicon local inference (T2).
config :nx, default_backend: Mlx.Backend

# Import environment-specific config (dev.exs, test.exs, prod.exs)
import_config "#{config_env()}.exs"
