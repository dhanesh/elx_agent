# Satisfies: O5 (Development Ergonomics) - runtime config via environment variables
import Config

# Runtime configuration reads from environment variables with sensible fallbacks.
# This runs at application boot time (not compile time), enabling container and
# deployment flexibility without recompilation.

if model_repo = System.get_env("ELX_AGENT_MODEL") do
  config :elx_agent, model_repo: model_repo
end

if cache_dir = System.get_env("ELX_AGENT_CACHE_DIR") do
  config :elx_agent, hub_cache_dir: cache_dir
end

if max_memory_mb = System.get_env("ELX_AGENT_MAX_MEMORY_MB") do
  case Integer.parse(max_memory_mb) do
    {mb, _} when mb > 0 ->
      config :elx_agent, max_memory_bytes: mb * 1024 * 1024

    _ ->
      raise """
      Invalid ELX_AGENT_MAX_MEMORY_MB value: #{inspect(max_memory_mb)}.
      Expected a positive integer representing megabytes.
      """
  end
end

if audit_path = System.get_env("ELX_AGENT_AUDIT_LOG_PATH") do
  config :elx_agent, audit_log_path: audit_path
end
