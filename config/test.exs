import Config

# Test environment configuration.
# Shortened pulse intervals for fast test cycles.
# Reduced memory budget to avoid resource pressure during CI.
config :logger, level: :warning

config :elx_agent,
  # Fast pulse for test assertions without waiting
  health_pulse_interval_ms: 50,
  reflection_pulse_min_interval_ms: 100,
  reflection_pulse_max_interval_ms: 500,
  # Isolated test audit log to avoid polluting dev/prod data
  audit_log_path: "priv/audit_test.dets",
  # Smaller memory budget for test environments (256MB)
  max_memory_bytes: 256 * 1024 * 1024,
  # Test model repo (can be overridden in individual tests)
  model_repo: "mlx-community/Llama-3.2-3B-Instruct-4bit",
  # Test cache directory
  hub_cache_dir: "/tmp/elx_agent_test_cache"
