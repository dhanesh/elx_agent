# Runbook: Memory Budget Exceeded

**Satisfies**: T6 (Memory Budget), O4 (Resource Alerting), TN6 (Shared Model Weights)
**Severity**: High (can cascade to agent crashes and inference failures)
**On-Call Scope**: Any operator with IEx access to the running node
**Last Updated**: 2026-02-15

---

## Overview

Each agent operates within a configurable memory budget (default: 4GB, set via `max_memory_bytes` in config). The memory budget covers the entire BEAM VM, including shared model weights in ModelServer (TN6), per-agent KV-caches, ETS tables, process heaps, and BEAM runtime overhead.

When memory usage approaches or exceeds the budget, the system emits telemetry alerts and begins degradation measures. If left unresolved, memory pressure causes agent crashes, ModelServer OOM kills, or BEAM VM termination by the OS.

---

## Symptoms

### Primary Indicators

| Symptom | Where to Observe | Severity |
|---------|------------------|----------|
| `[:elx_agent, :resource, :alert]` telemetry events | Telemetry handler / monitoring dashboard | High |
| Agent process memory > 80% of budget | `Process.info(pid, :memory)` | High |
| BEAM total memory approaching system limits | `:erlang.memory(:total)` | Critical |

### Secondary Indicators

| Symptom | Where to Observe | Severity |
|---------|------------------|----------|
| Reflection pulse interval increasing | Agent state shows growing `reflection_interval_ms` | Medium |
| Garbage collection frequency increasing | `:erlang.statistics(:garbage_collection)` | Medium |
| Agents entering hibernation due to resource pressure | Agent status changes to `:hibernating` | Medium |
| OS-level memory warnings | macOS memory pressure notifications / `memory_pressure` command | High |

### Telemetry Event Structure

The HealthPulse emits resource alerts with the following structure:

```elixir
:telemetry.execute(
  [:elx_agent, :resource, :alert],
  %{
    usage_bytes: <current_usage>,
    budget_bytes: <configured_budget>,
    usage_percent: <percentage>
  },
  %{
    agent_id: <agent_id>,
    resource: :memory,
    threshold: <70 | 80 | 95>
  }
)
```

---

## Investigation

### Step 1: Identify the Top Memory Consumers

```elixir
# Total BEAM memory breakdown
:erlang.memory()
|> Enum.sort_by(fn {_type, bytes} -> -bytes end)
|> Enum.each(fn {type, bytes} ->
  IO.puts("#{type}: #{Float.round(bytes / 1_048_576, 1)} MB")
end)
```

Expected output categories:
- `total`: Should be below the configured `max_memory_bytes` (default: 4096 MB)
- `processes`: Sum of all process heaps (agent cores, pulse processes, ModelServer)
- `ets`: All ETS tables (agent state tables, Registry, BEAM internal tables)
- `binary`: Reference-counted binaries (model weights, inference buffers)
- `system`: BEAM runtime (schedulers, atoms, code)

### Step 2: Check Per-Agent Memory

```elixir
# Get memory for each running agent
ElxAgent.list_agents()
|> Enum.map(fn agent_id ->
  case Registry.lookup(ElxAgent.Registry, agent_id) do
    [{pid, _}] ->
      {:memory, mem} = Process.info(pid, :memory)
      {agent_id, Float.round(mem / 1_048_576, 1)}
    [] ->
      {agent_id, :not_found}
  end
end)
|> Enum.sort_by(fn {_id, mem} -> if is_number(mem), do: -mem, else: 0 end)
|> Enum.each(fn {id, mem} ->
  IO.puts("  #{id}: #{mem} MB")
end)
```

### Step 3: Check ModelServer Memory

The ModelServer holds shared model weights (TN6). This is typically the single largest memory consumer:

```elixir
model_pid = Process.whereis(ElxAgent.Inference.ModelServer)

if model_pid do
  {:memory, mem} = Process.info(model_pid, :memory)
  IO.puts("ModelServer process memory: #{Float.round(mem / 1_048_576, 1)} MB")

  # Check binary references (model weights are often stored as binaries)
  {:binary, bins} = Process.info(model_pid, :binary)
  total_binary = bins |> Enum.map(fn {_ref, size, _refcount} -> size end) |> Enum.sum()
  IO.puts("ModelServer binary references: #{Float.round(total_binary / 1_048_576, 1)} MB")
else
  IO.puts("ModelServer is not running")
end
```

**Expected ranges for Llama-3.2-3B-Instruct-4bit**:
- Process memory: 50-200 MB (overhead, excluding model weights stored as binaries)
- Binary references: 1500-2000 MB (the actual model weights)

### Step 4: Check KV-Cache Growth

Per-agent KV-caches grow with each inference call as the generation context accumulates. This is the most common source of gradual memory growth:

```elixir
# Check per-agent KV-cache sizes (implementation-dependent)
# This typically manifests as growing process or binary memory
ElxAgent.list_agents()
|> Enum.each(fn agent_id ->
  case Registry.lookup(ElxAgent.Registry, agent_id) do
    [{pid, _}] ->
      info = Process.info(pid, [:memory, :heap_size, :total_heap_size])
      IO.puts("#{agent_id}: heap=#{info[:heap_size]} words, " <>
              "total_heap=#{info[:total_heap_size]} words, " <>
              "memory=#{Float.round(info[:memory] / 1_048_576, 1)} MB")
    [] -> :ok
  end
end)
```

### Step 5: Check ETS Table Memory

```elixir
# List all ETS tables sorted by memory usage
:ets.all()
|> Enum.map(fn table ->
  info = :ets.info(table)
  {info[:name], info[:memory] * :erlang.system_info(:wordsize), info[:size]}
end)
|> Enum.sort_by(fn {_name, mem, _size} -> -mem end)
|> Enum.take(10)
|> Enum.each(fn {name, mem, size} ->
  IO.puts("  #{name}: #{Float.round(mem / 1_048_576, 1)} MB (#{size} entries)")
end)
```

### Step 6: Check OS-Level Memory

```bash
# macOS memory pressure
memory_pressure
# Look for "System-wide memory free percentage"
# Below 10% is critical

# Check BEAM process RSS
ps aux | grep beam | grep -v grep
# The RSS column shows actual physical memory usage

# Detailed memory breakdown
vmmap $(pgrep beam.smp) | tail -20
```

---

## Resolution

### Resolution A: Trigger Garbage Collection

Force garbage collection on high-memory processes:

```elixir
# GC on all agent processes
ElxAgent.list_agents()
|> Enum.each(fn agent_id ->
  case Registry.lookup(ElxAgent.Registry, agent_id) do
    [{pid, _}] ->
      before = Process.info(pid, :memory) |> elem(1)
      :erlang.garbage_collect(pid)
      after_ = Process.info(pid, :memory) |> elem(1)
      freed = Float.round((before - after_) / 1_048_576, 1)
      IO.puts("#{agent_id}: freed #{freed} MB")
    [] -> :ok
  end
end)

# GC on ModelServer
model_pid = Process.whereis(ElxAgent.Inference.ModelServer)
if model_pid do
  :erlang.garbage_collect(model_pid)
  IO.puts("ModelServer GC complete")
end
```

### Resolution B: Reduce Reflection Pulse Frequency

Reflection pulses drive MLX inference, which grows KV-caches. Reducing pulse frequency slows memory growth:

```elixir
# Dynamically increase the reflection pulse interval for all agents
# This is normally handled automatically by the adaptive pulse system (T5),
# but can be forced manually:
ElxAgent.list_agents()
|> Enum.each(fn agent_id ->
  case Registry.lookup(ElxAgent.Registry, agent_id) do
    [{pid, _}] ->
      # Send a message to the ReflectionPulse process to increase interval
      # (exact mechanism depends on implementation)
      GenServer.cast(pid, {:set_reflection_interval, 30_000})
      IO.puts("#{agent_id}: reflection interval set to 30s")
    [] -> :ok
  end
end)
```

### Resolution C: Unload Unused Model Contexts

If multiple agents have accumulated large KV-caches but some are idle:

```elixir
# Identify agents with stale contexts (no recent inference)
ElxAgent.list_agents()
|> Enum.each(fn agent_id ->
  {:ok, state} = ElxAgent.get_state(agent_id)
  last_inference = state[:last_inference_at]
  idle_seconds = if last_inference do
    DateTime.diff(DateTime.utc_now(), last_inference)
  else
    :never
  end
  IO.puts("#{agent_id}: last inference #{idle_seconds}s ago")
end)

# For idle agents, clear KV-cache (implementation-dependent)
# This forces the agent to rebuild context on the next inference call
```

### Resolution D: Stop Low-Priority Agents

If memory pressure is severe and cannot be resolved by GC or cache clearing:

```elixir
# Identify the least critical agents and stop them
# Priority criteria: idle time, task importance, memory usage

agents_by_memory = ElxAgent.list_agents()
|> Enum.map(fn agent_id ->
  case Registry.lookup(ElxAgent.Registry, agent_id) do
    [{pid, _}] ->
      {:memory, mem} = Process.info(pid, :memory)
      {agent_id, mem}
    [] -> {agent_id, 0}
  end
end)
|> Enum.sort_by(fn {_id, mem} -> -mem end)

IO.puts("Agents by memory usage (highest first):")
Enum.each(agents_by_memory, fn {id, mem} ->
  IO.puts("  #{id}: #{Float.round(mem / 1_048_576, 1)} MB")
end)

# Stop the highest-memory agent
{top_id, _mem} = hd(agents_by_memory)
ElxAgent.stop_agent(top_id)
IO.puts("Stopped agent #{top_id}")
```

### Resolution E: Switch to a Smaller Model

If the shared model weights (TN6) themselves exceed the budget:

```elixir
# Check current model size
model_repo = Application.get_env(:elx_agent, :model_repo)
IO.puts("Current model: #{model_repo}")

# To switch to a smaller model:
# 1. Stop all agents
ElxAgent.list_agents() |> Enum.each(&ElxAgent.stop_agent/1)

# 2. Update configuration
Application.put_env(:elx_agent, :model_repo, "mlx-community/Llama-3.2-1B-Instruct-4bit")

# 3. Restart ModelServer to load new model
Process.exit(Process.whereis(ElxAgent.Inference.ModelServer), :kill)

# 4. Wait for new model to load
Process.sleep(30_000)

# 5. Verify new model is loaded and check memory
model_pid = Process.whereis(ElxAgent.Inference.ModelServer)
{:memory, mem} = Process.info(model_pid, :memory)
IO.puts("New ModelServer memory: #{Float.round(mem / 1_048_576, 1)} MB")
```

**Model size reference** (approximate weight sizes for 4-bit quantized models):

| Model | Weight Size | Recommended Budget |
|-------|-------------|-------------------|
| Llama-3.2-1B-Instruct-4bit | ~600 MB | 2 GB |
| Llama-3.2-3B-Instruct-4bit | ~1.7 GB | 4 GB |

---

## Recovery Verification

After applying any resolution:

```elixir
# 1. Check total BEAM memory is within budget
total = :erlang.memory(:total)
budget = Application.get_env(:elx_agent, :max_memory_bytes)
percent = Float.round(total / budget * 100, 1)
IO.puts("Memory usage: #{Float.round(total / 1_048_576, 1)} MB / " <>
        "#{Float.round(budget / 1_048_576, 1)} MB (#{percent}%)")
# Should be below 80%

# 2. Verify no resource alerts are firing
# Monitor telemetry for 60 seconds -- no [:elx_agent, :resource, :alert] events
# should appear

# 3. Check agents are operating normally
ElxAgent.list_agents()
|> Enum.each(fn id ->
  {:ok, state} = ElxAgent.get_state(id)
  IO.puts("#{id}: status=#{state.status}")
end)
# All should show :running

# 4. Verify ModelServer is healthy
Process.whereis(ElxAgent.Inference.ModelServer) != nil
# => true

# 5. Monitor memory stability over time
Enum.each(1..6, fn i ->
  Process.sleep(10_000)
  total = :erlang.memory(:total)
  IO.puts("T+#{i * 10}s: #{Float.round(total / 1_048_576, 1)} MB")
end)
# Memory should be stable or decreasing, not growing
```

---

## Escalation

### When to Escalate

- Memory exceeds 95% of the budget after all resolution steps
- The BEAM VM is killed by the OS OOM killer (`dmesg | grep -i oom`)
- ModelServer shared weights alone exceed 80% of the budget (no room for agents)
- Memory grows linearly over time with no agent activity (indicates a memory leak)
- Multiple agents simultaneously report memory alerts

### Collect Diagnostics

```elixir
# Comprehensive memory snapshot
snapshot = %{
  timestamp: DateTime.utc_now(),
  erlang_memory: :erlang.memory(),
  process_count: :erlang.system_info(:process_count),
  ets_table_count: length(:ets.all()),
  running_agents: ElxAgent.list_agents(),
  held_tables: Guardrails.StateHolder.held_tables(),
  gc_stats: :erlang.statistics(:garbage_collection),
  scheduler_util: :scheduler.utilization(1),
  top_processes: Process.list()
    |> Enum.map(fn pid ->
      info = Process.info(pid, [:memory, :registered_name, :current_function])
      if info, do: {info[:registered_name] || pid, info[:memory]}, else: nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(fn {_name, mem} -> -mem end)
    |> Enum.take(20)
}

IO.inspect(snapshot, label: "Memory diagnostic snapshot", limit: :infinity)
```

```bash
# OS-level memory state
memory_pressure
sysctl hw.memsize
ps -o pid,rss,vsz,comm -p $(pgrep beam.smp)

# Check for OOM kills
dmesg | grep -i "out of memory\|oom\|killed"
log show --predicate 'eventMessage contains "jettisoned"' --last 1h
```

---

## Prevention

### Memory Monitoring Dashboard (O4)

Attach telemetry handlers for continuous memory monitoring:

```elixir
# In your application startup or telemetry supervisor:
:telemetry.attach_many(
  "memory-monitor",
  [
    [:elx_agent, :resource, :alert],
    [:elx_agent, :pulse, :health]
  ],
  fn event, measurements, metadata, _config ->
    case event do
      [:elx_agent, :resource, :alert] ->
        Logger.warning(
          "[MEMORY] Agent #{metadata.agent_id}: " <>
          "#{measurements.usage_percent}% of budget " <>
          "(#{Float.round(measurements.usage_bytes / 1_048_576, 1)} MB)"
        )

      [:elx_agent, :pulse, :health] ->
        if measurements[:memory_percent] > 70 do
          Logger.info(
            "[MEMORY] Agent #{metadata.agent_id}: " <>
            "#{measurements.memory_percent}% memory usage"
          )
        end
    end
  end,
  nil
)
```

### Proactive Pulse Throttling at 70% Threshold

The HealthPulse (Layer 1) should signal the ReflectionPulse (Layer 2) to increase its interval when memory usage crosses 70%. This slows KV-cache growth before it becomes critical:

| Memory Usage | Reflection Pulse Behavior | Rationale |
|-------------|--------------------------|-----------|
| 0-70% | Normal adaptive range (1-30s) | Full reflection capability |
| 70-80% | Minimum interval raised to 15s | Slow KV-cache growth |
| 80-95% | Minimum interval raised to 30s | Minimal reflection |
| 95%+ | Reflection paused entirely | Preserve memory for core operations |

### Agent Count Budgeting

Before starting new agents, estimate total memory usage:

```
Budget calculation:
  Shared model weights:   ~1700 MB (Llama-3.2-3B-4bit)
  BEAM runtime overhead:  ~200 MB
  Per-agent overhead:     ~100-300 MB (KV-cache + ETS + processes)
  Safety margin:          10% of total budget

  Available for agents = budget - weights - overhead - margin
                       = 4096 - 1700 - 200 - 410
                       = 1786 MB

  Max agents = available / per_agent_overhead
             = 1786 / 200
             = ~8 agents (conservative estimate)
```

Use this calculation to reject `start_agent/2` calls when the system is at capacity:

```elixir
# Before starting a new agent, check available memory
total = :erlang.memory(:total)
budget = Application.get_env(:elx_agent, :max_memory_bytes)
available_percent = 100 - Float.round(total / budget * 100, 1)

if available_percent < 15 do
  {:error, :memory_budget_insufficient}
else
  # Proceed with agent creation
end
```

### Regular KV-Cache Pruning

Implement periodic KV-cache pruning for idle agents. Agents that have not performed inference in a configurable window (for example, 5 minutes) should have their KV-cache cleared to free memory. They can rebuild context on the next inference call at the cost of increased latency for that single call.
