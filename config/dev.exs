import Config

# Development environment configuration.
# Verbose logging for debugging agent behavior and pulse cycles.
config :logger, level: :debug

config :elx_agent,
  audit_log_path: "priv/audit_dev.dets"
