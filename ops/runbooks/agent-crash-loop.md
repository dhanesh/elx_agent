# Runbook: Agent Crash Loop

**Satisfies**: O3 (Auto Recovery), T4 (State Survives Crashes)
**Severity**: Medium to High (depends on whether other agents are affected)
**On-Call Scope**: Any operator with IEx access to the running node
**Last Updated**: 2026-02-15

---

## Overview

This runbook covers diagnosis and recovery when an agent enters a crash loop -- repeatedly crashing and being restarted by its supervisor until the supervisor's `max_restarts` threshold is exceeded. At that point, the supervisor itself terminates, and the `DynamicSupervisor` removes the agent from the process tree.

The ETS `:heir` mechanism (T4) ensures that agent state survives individual crashes. However, repeated crashes with the same state suggest a systemic issue (faulty goal tree, corrupted state, resource exhaustion) that state preservation alone cannot resolve.

---

## Symptoms

### Primary Indicators

| Symptom | Where to Observe | Severity |
|---------|------------------|----------|
| Supervisor `max_restarts` exceeded | `[error] ** (exit) :shutdown` in logs, mentioning the agent's supervisor | High |
| Agent disappears from registry | `ElxAgent.list_agents()` no longer includes the agent ID | High |
| Rapid restart telemetry events | Multiple `[:elx_agent, :agent, :start]` events for the same agent ID in quick succession | High |

### Secondary Indicators

| Symptom | Where to Observe | Severity |
|---------|------------------|----------|
| ETS table held by StateHolder | `Guardrails.StateHolder.held_tables()` includes the agent's table | Medium |
| Audit log shows repeated action attempts | `Guardrails.AuditLog.read_by_agent(agent_id)` shows rapid-fire entries | Medium |
| Increased BEAM memory churn | `:erlang.memory(:processes)` fluctuating rapidly | Low |

---

## Investigation

### Step 1: Identify the Crash Reason

Check the application logs for the crash reason. The supervisor logs the reason when a child exceeds restart limits:

```bash
# Search recent logs for the agent ID or supervisor crash
grep -B 5 -A 20 "shutdown" log/dev.log | tail -100

# Look for the initial crash reason (before restarts)
grep -B 2 "EXIT" log/dev.log | grep "<agent_id>"
```

From IEx, if the agent is still in a restart cycle (not yet exceeded max_restarts):

```elixir
# Check if the agent process exists
case Registry.lookup(ElxAgent.Registry, agent_id) do
  [{pid, _}] ->
    IO.puts("Agent alive at #{inspect(pid)}")
    Process.info(pid, [:status, :memory, :message_queue_len, :current_function])
  [] ->
    IO.puts("Agent not in registry (crashed and removed)")
end
```

### Step 2: Check ETS Table State

The agent's ETS table should have been transferred to `StateHolder` when the agent crashed. This table contains the agent's last known state, including the goal tree that may be causing the crash:

```elixir
# List tables held by StateHolder
held = Guardrails.StateHolder.held_tables()
IO.inspect(held, label: "Held tables")
# Look for a table named like :agent_<id>_state

# If the table exists, inspect its contents
table_name = :"agent_#{agent_id}_state"
if table_name in held do
  # The table is still accessible via ETS even though StateHolder owns it
  entries = :ets.tab2list(table_name)
  IO.inspect(entries, label: "Agent state", limit: :infinity)
end
```

### Step 3: Inspect the Goal Tree

The goal tree AST is the most likely cause of crash loops. A malformed or overly complex AST can cause:
- Pattern match failures in the agent core
- Infinite recursion in nested goal sequences
- Attempts to execute unknown action types

```elixir
# Extract the goal tree from the held ETS table
table_name = :"agent_#{agent_id}_state"
case :ets.lookup(table_name, {:goals, agent_id}) do
  [{_, goals}] ->
    IO.inspect(goals, label: "Goal tree", limit: :infinity, printable_limit: :infinity)
  [] ->
    IO.puts("No goal tree found in state")
end
```

Look for:
- Action types not in the `Sandbox.execute_action/2` pattern match clauses
- Deeply nested structures (depth > 10 may indicate a parsing issue)
- Missing required fields (`:type`, `:params`)
- Circular references (should not be possible with JSON-parsed ASTs, but check)

### Step 4: Check the Audit Log for Patterns

The audit log records every action attempted by the agent, including denials. A crash loop often shows a pattern of the same action being attempted repeatedly:

```elixir
entries = Guardrails.AuditLog.read_by_agent(agent_id)

# Look at the last 20 entries
entries
|> Enum.take(-20)
|> Enum.each(fn entry ->
  IO.puts("#{entry.timestamp} | #{entry.action_type} | #{entry.result} | #{entry.reason || "ok"}")
end)
```

Patterns to look for:
- Repeated `:denied` entries for the same action: The agent keeps trying an action it does not have permission for, and the denial handling path has a bug.
- Alternating `:allowed` and crash: The action succeeds but the result handling crashes the agent.
- No entries at all: The agent crashes before reaching the Sandbox, indicating a crash in the agent core, pulse system, or state initialization.

### Step 5: Check Resource State

```elixir
# Overall BEAM memory
:erlang.memory() |> Enum.each(fn {type, bytes} ->
  IO.puts("#{type}: #{Float.round(bytes / 1_048_576, 1)} MB")
end)

# Process count (high count may indicate leaked processes from restarts)
IO.puts("Process count: #{:erlang.system_info(:process_count)}")

# ETS table count (each restart may leave orphaned tables if heir fails)
IO.puts("ETS table count: #{length(:ets.all())}")
```

---

## Resolution

### Resolution A: Fix the Goal Tree and Restart

If the crash is caused by a faulty goal tree (most common case):

```elixir
# Option 1: Delete the held state and restart with new instructions
table_name = :"agent_#{agent_id}_state"

# Delete the corrupted state
if table_name in Guardrails.StateHolder.held_tables() do
  # Cannot directly delete a held table -- the StateHolder owns it.
  # Instead, reclaim it and then delete it:
  case Guardrails.StateHolder.reclaim(table_name) do
    {:ok, _tid} ->
      :ets.delete(table_name)
      IO.puts("Cleared agent state")
    {:error, :not_found} ->
      IO.puts("Table not held (may have been cleaned up)")
  end
end

# Start a new agent with corrected instructions
{:ok, new_id} = ElxAgent.start_agent("corrected instructions here")
IO.puts("New agent: #{new_id}")
```

### Resolution B: Adjust Supervisor Restart Intensity

If the crash is caused by a transient condition (network-mounted filesystem, temporary resource exhaustion), the default `max_restarts: 3` / `max_seconds: 5` may be too aggressive:

```elixir
# This requires a code change and recompilation.
# In the per-agent supervisor module, adjust:
opts = [
  strategy: :one_for_all,
  max_restarts: 5,      # Increase from 3
  max_seconds: 30        # Increase window from 5s
]
```

**Warning**: Increasing restart intensity only masks the root cause. Use this as a temporary measure while investigating the underlying issue.

### Resolution C: Manual Agent Restart with Different Instructions

If the original instructions produce an inherently problematic goal tree:

```elixir
# Clean up the crashed agent's state
table_name = :"agent_#{agent_id}_state"
case Guardrails.StateHolder.reclaim(table_name) do
  {:ok, _tid} -> :ets.delete(table_name)
  {:error, :not_found} -> :ok
end

# Unregister from sandbox (may already be cleaned up)
Guardrails.Sandbox.unregister_agent(agent_id)

# Start with simplified instructions that avoid the problematic pattern
{:ok, new_id} = ElxAgent.start_agent(
  "simpler version of the original instructions",
  capabilities: [:file_read]  # Restrict capabilities as needed
)
```

### Resolution D: ETS State Recovery via StateHolder

If the agent's state is valuable and should be preserved (for example, partial results from a long-running task):

```elixir
# Reclaim the state table
table_name = :"agent_#{agent_id}_state"
{:ok, tid} = Guardrails.StateHolder.reclaim(table_name)

# Read the valuable state
state = :ets.tab2list(tid)
IO.inspect(state, label: "Recovered state")

# Save to disk if needed
File.write!("recovered_state_#{agent_id}.term", :erlang.term_to_binary(state))

# Clean up
:ets.delete(tid)

# Start a new agent and manually inject the recovered state if applicable
```

---

## Recovery Verification

After applying any resolution:

```elixir
# 1. Verify the new/restarted agent is running
ElxAgent.list_agents()
# Should include the new agent ID

# 2. Verify the agent is not crash-looping
Process.sleep(10_000)  # Wait 10 seconds
ElxAgent.list_agents()
# Should still include the agent ID

# 3. Check agent state is healthy
{:ok, state} = ElxAgent.get_state(new_agent_id)
IO.inspect(state.status)
# Should be :running, not :hibernating or :error

# 4. Verify StateHolder is clean
Guardrails.StateHolder.held_tables()
# Should not include the old crashed agent's table

# 5. Check process count is stable
count_before = :erlang.system_info(:process_count)
Process.sleep(5_000)
count_after = :erlang.system_info(:process_count)
IO.puts("Process count delta: #{count_after - count_before}")
# Should be 0 or very small (not growing)
```

---

## Escalation

### When to Escalate

- The same agent ID crashes more than 3 times after manual intervention
- Multiple different agents crash-loop simultaneously (indicates a systemic issue, not a per-agent problem)
- ETS tables accumulate in StateHolder without being reclaimed (memory leak)
- The `AgentSupervisor` (DynamicSupervisor) itself crashes (indicates a supervisor-level bug)
- BEAM process count grows unboundedly (process leak from restarts)

### Collect Diagnostics

```elixir
# Comprehensive system state dump
diagnostics = %{
  timestamp: DateTime.utc_now(),
  process_count: :erlang.system_info(:process_count),
  memory: :erlang.memory(),
  ets_tables: length(:ets.all()),
  held_tables: Guardrails.StateHolder.held_tables(),
  running_agents: ElxAgent.list_agents(),
  audit_log_count: Guardrails.AuditLog.count(),
  scheduler_usage: :scheduler.utilization(1),
}

IO.inspect(diagnostics, label: "System diagnostics", limit: :infinity)
```

```bash
# BEAM crash dump (if the entire VM crashed)
ls -la erl_crash.dump

# Application logs from the failure window
grep -E "(EXIT|error|crash|restart|max_restarts)" log/dev.log | tail -50
```

---

## Prevention

### Input Validation

Ensure that NLU output is thoroughly validated before agent startup:

1. **Schema validation**: The GoalTree AST must conform to the expected schema (TN4, Stage 1).
2. **Depth limits**: Reject ASTs with nesting depth exceeding the configured limit.
3. **Action type validation**: Every action type in the AST must be a known capability atom.
4. **Parameter validation**: Action parameters must match expected types and constraints.

### Capability Limits

Grant agents only the capabilities they need:

```elixir
# Minimal capability set for a read-only monitoring agent
ElxAgent.start_agent(instructions, capabilities: [:file_read])

# Do NOT grant :shell_execute or :code_reload unless specifically required
```

### Memory Budget Enforcement

Configure per-agent memory budgets and monitor via the HealthPulse:

```elixir
# In config.exs
config :elx_agent,
  max_memory_bytes: 4 * 1024 * 1024 * 1024  # 4GB total budget
```

The HealthPulse (Layer 1) checks per-agent memory usage every `health_pulse_interval_ms`. When an agent exceeds 80% of its budget, the pulse emits a `[:elx_agent, :resource, :alert]` telemetry event. At 95%, the pulse triggers forced garbage collection.

### Supervisor Configuration Review

The per-agent supervisor's restart strategy should match the expected failure patterns:

| Scenario | Recommended `max_restarts` | Recommended `max_seconds` |
|----------|---------------------------|---------------------------|
| Transient network failures | 5 | 30 |
| CPU-bound task crashes | 3 | 5 (default) |
| Memory-pressure crashes | 2 | 10 |
| Unknown / development | 3 | 5 (default) |

Document the rationale for any deviation from the defaults in the agent's supervisor module.
