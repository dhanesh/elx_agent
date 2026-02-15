# Runbook: MLX Inference Failure

**Satisfies**: O2 (Graceful Degradation), TN7 (Hibernation Mode)
**Severity**: High
**On-Call Scope**: Any operator with IEx access to the running node
**Last Updated**: 2026-02-15

---

## Overview

This runbook covers diagnosis and recovery when the local MLX inference pipeline fails. Because the system operates with zero cloud AI (B1), there is no fallback inference provider. When MLX inference fails, agents enter hibernation mode (TN7): they stop processing new instructions and pause reflection pulses, but health monitoring and in-progress goal execution continue.

---

## Symptoms

### Primary Indicators

| Symptom | Where to Observe | Severity |
|---------|------------------|----------|
| Agents enter hibernation state | `ElxAgent.get_state(agent_id)` returns `status: :hibernating` | High |
| Reflection pulse stops | `[:elx_agent, :pulse, :reflection]` telemetry events cease | High |
| Inference errors in logs | `[error] ModelServer inference failed: ...` in application log | High |
| New `start_agent/2` calls return `{:error, :model_unavailable}` | IEx or calling code | High |

### Secondary Indicators

| Symptom | Where to Observe | Severity |
|---------|------------------|----------|
| Health pulse reports ModelServer down | `[:elx_agent, :pulse, :health]` events with `model_server: :down` | Medium |
| Hibernation telemetry events | `[:elx_agent, :agent, :hibernation]` events increasing | Medium |
| KV-cache memory not being reclaimed | Process memory for ModelServer remains high after failed inference | Low |

---

## Investigation

### Step 1: Check ModelServer Process Status

From an IEx session connected to the running node:

```elixir
# Check if ModelServer is alive
Process.whereis(ElxAgent.Inference.ModelServer)
# Expected: #PID<0.xxx.0> (a valid PID)
# If nil: ModelServer has crashed and not restarted

# If the process exists, check its state
:sys.get_state(ElxAgent.Inference.ModelServer)
# Look for: model_loaded: true/false, last_error, inference_count

# Check process info
Process.info(Process.whereis(ElxAgent.Inference.ModelServer), [
  :memory, :message_queue_len, :status, :current_function
])
```

### Step 2: Check Process Memory

```elixir
# ModelServer memory (should be ~1.5-2GB for Llama-3.2-3B-4bit)
{:memory, bytes} = Process.info(
  Process.whereis(ElxAgent.Inference.ModelServer), :memory
)
IO.puts("ModelServer memory: #{bytes / 1_048_576} MB")

# Total BEAM memory
:erlang.memory() |> Enum.each(fn {type, bytes} ->
  IO.puts("#{type}: #{bytes / 1_048_576} MB")
end)
```

**Expected ranges**:
- ModelServer process memory: 1500-2500 MB (model weights + overhead)
- Total BEAM memory: 2000-4000 MB (depending on agent count)
- If ModelServer memory is near 0 or anomalously low, model weights were not loaded

### Step 3: Check MLX NIF Health

```elixir
# Test a minimal MLX operation to verify the NIF is functional
try do
  tensor = Nx.tensor([1.0, 2.0, 3.0], backend: Mlx.Backend)
  Nx.sum(tensor) |> Nx.to_number()
  # Expected: 6.0
  IO.puts("MLX NIF: healthy")
rescue
  e ->
    IO.puts("MLX NIF: FAILED - #{inspect(e)}")
end
```

If the NIF test fails, the issue is at the `elixir_mlx` NIF level, not at the model level. Proceed to the [Escalation](#escalation) section.

### Step 4: Check Model File Integrity

```elixir
# Check the configured model cache directory
cache_dir = Application.get_env(:elx_agent, :hub_cache_dir)
             |> Path.expand()
IO.puts("Cache dir: #{cache_dir}")

# List model files
case File.ls(cache_dir) do
  {:ok, files} -> IO.inspect(files, label: "Model files")
  {:error, reason} -> IO.puts("Cannot access cache dir: #{reason}")
end

# Check model repo config
model_repo = Application.get_env(:elx_agent, :model_repo)
IO.puts("Configured model: #{model_repo}")
```

### Step 5: Check Dirty Scheduler Availability

```elixir
# Check dirty scheduler configuration
:erlang.system_info(:dirty_cpu_schedulers)
# Expected: number of CPU cores (e.g., 8, 10, 12)

:erlang.system_info(:dirty_cpu_schedulers_online)
# Should match the above unless manually reduced
```

If dirty schedulers are not available, MLX NIF calls will block normal schedulers and eventually time out.

---

## Resolution

### Resolution A: Restart ModelServer

If the ModelServer process exists but is in a bad state:

```elixir
# Option 1: Let the supervisor handle it
Process.exit(
  Process.whereis(ElxAgent.Inference.ModelServer),
  :kill
)
# The rest_for_one supervisor will restart ModelServer and all agents

# Option 2: Supervised restart (cleaner)
# If you have access to the supervisor:
Supervisor.restart_child(ElxAgent.Supervisor, ElxAgent.Inference.ModelServer)
```

After restart, verify recovery:

```elixir
# Wait for model loading (can take 10-30 seconds)
Process.sleep(30_000)

# Verify ModelServer is alive and loaded
:sys.get_state(ElxAgent.Inference.ModelServer)
# Look for model_loaded: true
```

### Resolution B: Reload Model Weights

If ModelServer is alive but model weights are corrupted or not loaded:

```elixir
# Trigger model reload through the ModelServer API
GenServer.call(ElxAgent.Inference.ModelServer, :reload_model, 60_000)
# Timeout set to 60s because model loading involves disk I/O

# Verify
:sys.get_state(ElxAgent.Inference.ModelServer)
```

### Resolution C: Clear Model Cache and Re-download

If model files are corrupted:

```elixir
# Stop all agents first
ElxAgent.list_agents()
|> Enum.each(&ElxAgent.stop_agent/1)

# Clear the cache
cache_dir = Application.get_env(:elx_agent, :hub_cache_dir) |> Path.expand()
File.rm_rf!(cache_dir)
File.mkdir_p!(cache_dir)

# Restart ModelServer to trigger re-download
Process.exit(Process.whereis(ElxAgent.Inference.ModelServer), :kill)

# Wait for download and loading (may take several minutes on first download)
# Monitor logs for download progress
```

**Note**: Re-downloading requires network access to HuggingFace Hub. This is the only operation in the system that uses the network (B1). If the machine has no internet access, you must copy model files to the cache directory manually.

### Resolution D: Check Apple Silicon GPU State

If the NIF is functional but inference produces errors:

```bash
# Check Metal GPU status (run from shell, not IEx)
system_profiler SPDisplaysDataType | grep -A 5 "Metal"

# Check GPU memory pressure
sudo memory_pressure

# Check for GPU process issues
ioreg -l | grep -i "AGX"
```

If the GPU is in a degraded state, a system restart may be required. This is outside the scope of the BEAM application.

---

## Recovery Verification

After applying any resolution, verify full recovery:

```elixir
# 1. ModelServer is alive and loaded
Process.whereis(ElxAgent.Inference.ModelServer) != nil
# => true

# 2. Test inference
ElxAgent.start_agent("List files in the current directory")
# => {:ok, "agent_xxxxxxxx"}

# 3. Check agents exited hibernation
ElxAgent.list_agents()
|> Enum.each(fn id ->
  {:ok, state} = ElxAgent.get_state(id)
  IO.puts("#{id}: #{state.status}")
end)
# All agents should show status: :running, not :hibernating

# 4. Verify reflection pulse resumed
# Watch for [:elx_agent, :pulse, :reflection] telemetry events
# (requires a telemetry handler to be attached)
```

---

## Escalation

### When to Escalate

- MLX NIF test (Step 3) fails consistently after ModelServer restart
- NIF crashes produce BEAM crash dumps in the `erl_crash.dump` file
- The same failure recurs within 1 hour after successful resolution
- GPU-level errors are reported by `system_profiler`

### NIF Crash Dump Analysis

If the `elixir_mlx` NIF crashes, the BEAM may generate a crash dump:

```bash
# Check for crash dumps
ls -la erl_crash.dump

# Analyze the crash dump
# Look for the NIF function in the stack trace
grep -A 20 "Slogan" erl_crash.dump

# Check the elixir_mlx NIF library
ls -la _build/dev/lib/elixir_mlx/priv/
# The .so/.dylib file should exist and have a recent modification time
```

### Collect Diagnostics for Bug Reports

```bash
# System information
uname -a
sysctl -n machdep.cpu.brand_string
sysctl -n hw.memsize

# Elixir/OTP versions
elixir --version
erl -eval 'erlang:display(erlang:system_info(otp_release)), halt().' -noshell

# elixir_mlx version
mix deps | grep elixir_mlx

# Collect logs from the failure window
# (adjust path to your log location)
grep -A 5 "ModelServer\|MLX\|inference\|NIF" log/dev.log
```

---

## Prevention

### Memory Budget Monitoring (O4)

Configure telemetry handlers to alert when memory approaches the budget:

```elixir
# Attach a handler for resource alerts
:telemetry.attach(
  "memory-alert",
  [:elx_agent, :resource, :alert],
  fn _event, measurements, metadata, _config ->
    Logger.warning(
      "Resource alert: #{metadata.resource} at #{measurements.usage_percent}%"
    )
  end,
  nil
)
```

**Alert thresholds**:
- 70% of budget: Increase reflection pulse interval (proactive throttling)
- 80% of budget: Emit `[:elx_agent, :resource, :alert]` telemetry event
- 95% of budget: Force garbage collection, consider stopping low-priority agents

### Proactive Model Health Checks

The HealthPulse (Layer 1) should include periodic ModelServer liveness checks. These run on normal BEAM schedulers and do not require inference:

```elixir
# Performed by HealthPulse every health_pulse_interval_ms
case Process.whereis(ElxAgent.Inference.ModelServer) do
  nil -> :model_server_down
  pid ->
    case Process.info(pid, :status) do
      {:status, :running} -> :model_server_healthy
      {:status, :waiting} -> :model_server_healthy
      {:status, other} -> {:model_server_degraded, other}
    end
end
```

### Regular Model Integrity Checks

Schedule periodic model file integrity checks outside peak usage windows:

```elixir
# Verify model files exist and have expected sizes
# Run this during low-activity periods
cache_dir = Application.get_env(:elx_agent, :hub_cache_dir) |> Path.expand()
expected_files = ["config.json", "tokenizer.json", "model.safetensors"]

Enum.each(expected_files, fn file ->
  path = Path.join(cache_dir, file)
  case File.stat(path) do
    {:ok, %{size: size}} when size > 0 ->
      IO.puts("#{file}: OK (#{size} bytes)")
    {:ok, %{size: 0}} ->
      IO.puts("#{file}: EMPTY - model may be corrupted")
    {:error, reason} ->
      IO.puts("#{file}: MISSING - #{reason}")
  end
end)
```
