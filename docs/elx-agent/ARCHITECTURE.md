# ElxAgent Architecture

**Version**: 0.1.0
**Last Updated**: 2026-02-15
**Status**: Living Document

---

## Table of Contents

1. [System Overview](#1-system-overview)
2. [Supervision Tree](#2-supervision-tree)
3. [Data Flow](#3-data-flow)
4. [Inference Architecture](#4-inference-architecture)
5. [Pulse System](#5-pulse-system)
6. [Safety Architecture](#6-safety-architecture)
7. [State Management](#7-state-management)
8. [Multi-Agent Design](#8-multi-agent-design)
9. [Constraint Traceability Matrix](#9-constraint-traceability-matrix)

---

## 1. System Overview

ElxAgent is an autonomous AI agent built on the BEAM VM. It performs local-only inference on Apple Silicon hardware via `elixir_mlx`, supervised by OTP patterns, and governed by an immutable safety layer that the agent cannot modify at runtime.

### Umbrella Structure

The project is organized as an Elixir umbrella with two OTP applications:

```
elx_agent/                          # Umbrella root (RT-4)
  apps/
    guardrails/                     # :guardrails OTP application
      lib/guardrails/
        application.ex              # Supervisor: AuditLog, StateHolder, Sandbox
        sandbox.ex                  # Capability-based action mediator (S4)
        code_loader.ex              # Namespace-restricted module loader (T9)
        audit_log.ex                # Append-only DETS-backed log (S5)
        state_holder.ex             # ETS :heir for crash recovery (T4)
        capabilities.ex             # Pure capability type system (S4)
    agent/                          # :elx_agent OTP application
      lib/elx_agent/
        application.ex              # Supervisor: Registry, ModelServer, AgentSupervisor
        nlu/                        # NLU pipeline modules (T8)
        inference/                  # MLX model serving (T2)
        pulse/                      # Health + Reflection pulse (T5)
        behaviors/                  # Hot-reloadable agent behaviors (T9)
  config/
    config.exs                      # Base configuration (RT-3, RT-6, RT-9)
    dev.exs                         # Development overrides
    test.exs                        # Test overrides (fast pulses, reduced memory)
    runtime.exs                     # Environment variable overrides (O5)
```

### Why Two OTP Applications (TN1)

The separation between `:guardrails` and `:elx_agent` is the foundational architectural decision. It resolves the tension between Full Autonomy (B3) and Immutable Guardrails (S1).

**The problem**: An autonomous agent that can hot-reload its own code (T9) could, in theory, rewrite safety constraints.

**The solution**: BEAM's application-level module isolation. The `:guardrails` application owns its own module namespace. The `:elx_agent` application depends on `:guardrails` (declared in `mix.exs`), which guarantees:

1. **Boot order**: `:guardrails` always starts first (TN8).
2. **Namespace isolation**: The agent cannot call `:code.load_binary/3` for any module under the `Guardrails.*` namespace. The `CodeLoader` module enforces this with a whitelist approach (RT-5).
3. **Supervisor independence**: A crash in the agent supervision tree does not propagate to the guardrails supervision tree.
4. **Immutability guarantee**: There is no code path from the agent application that can modify guardrail modules at runtime.

### Dependency Direction

```
:elx_agent  ──depends on──>  :guardrails
(self-modifiable)             (immutable)
```

The dependency is strictly one-directional. The `:guardrails` application has zero knowledge of the agent's internals. It exposes three GenServer interfaces (`Sandbox`, `AuditLog`, `StateHolder`) and one pure module (`CodeLoader`). The agent calls into these interfaces; the guardrails never call into the agent.

---

## 2. Supervision Tree

### Complete Supervision Hierarchy

```
                        BEAM VM (Erlang Runtime)
                                |
               +----------------+----------------+
               |                                 |
     :guardrails Application            :elx_agent Application
               |                                 |
     Guardrails.Supervisor              ElxAgent.Supervisor
       (one_for_one, 3/5s)             (rest_for_one, 3/5s)
               |                                 |
     +---------+---------+         +-------------+-------------+
     |         |         |         |             |             |
  AuditLog  StateHolder  Sandbox  Registry   ModelServer  AgentSupervisor
  (GenServer) (GenServer) (GenServer) (Registry)  (GenServer)  (DynamicSupervisor)
   [DETS]    [ETS heir]  [caps map]  [agent     [Nx.Serving]    |
                                      lookup]   [MLX weights]   |
                                                          +-----+-----+
                                                          |           |
                                                   Agent "a1b2"  Agent "c3d4"
                                                   (Supervisor)  (Supervisor)
                                                      |             |
                                                +-----+-----+      ...
                                                |     |     |
                                             AgentCore  HealthPulse  ReflectionPulse
                                             (GenServer) (GenServer)  (GenServer)
                                             [ETS table] [Layer 1]   [Layer 2, MLX]
```

### Guardrails Supervisor

- **Strategy**: `:one_for_one` -- each child is independently recoverable. A crash in `AuditLog` must not bring down `Sandbox`.
- **Max restarts**: 3 within 5 seconds. This prevents infinite restart loops while allowing transient failures to self-heal.
- **Children**:
  - `Guardrails.AuditLog` -- append-only DETS-backed audit trail
  - `Guardrails.StateHolder` -- ETS heir process for crash recovery
  - `Guardrails.Sandbox` -- capability-based action mediator

### ElxAgent Supervisor

- **Strategy**: `:rest_for_one` -- if `ModelServer` crashes, all agents depending on it must restart. `Registry` is placed first so it survives agent restarts.
- **Children**:
  - `ElxAgent.Registry` -- agent discovery via `Registry` module (T7)
  - `ElxAgent.Inference.ModelServer` -- shared MLX model weights (TN6)
  - `ElxAgent.AgentSupervisor` -- `DynamicSupervisor` for per-agent trees

### Per-Agent Supervisor

Each agent started via `ElxAgent.start_agent/2` creates a child supervisor under `AgentSupervisor` with its own process tree:

- **Strategy**: `:one_for_all` -- if the core agent process crashes, both pulse loops must restart to re-sync with agent state.
- **Children**:
  - `AgentCore` -- main agent GenServer (goal tree execution, state management)
  - `HealthPulse` -- Layer 1 BEAM-native health monitoring
  - `ReflectionPulse` -- Layer 2 MLX-based self-reflection

---

## 3. Data Flow

### Instruction Processing Pipeline

The complete lifecycle of a natural language instruction follows this path:

```
 User (IEx / API)
       |
       | "Monitor /var/log/syslog and alert on errors"
       v
 ElxAgent.start_agent/2
       |
       v
 +------------------+
 | NLU Pipeline (T8)|  Local MLX inference via ModelServer
 |                  |  Tokenization -> Generation -> JSON parse
 +------------------+
       |
       | Structured GoalTree AST (map)
       v
 +------------------+
 | AST Validation   |  Two-stage validation (TN4):
 | Stage 1: Schema  |  1. Structural schema check (no code injection)
 | Stage 2: Caps    |  2. Capability set check against agent permissions
 +------------------+
       |
       | Validated AST
       v
 +------------------+
 | AgentCore        |  Registers with Sandbox, begins goal execution
 | (GenServer)      |  State stored in ETS (heir: StateHolder)
 +------------------+
       |
       | For each action in the goal tree:
       v
 +------------------+
 | Guardrails       |  Synchronous GenServer.call to Sandbox
 | Sandbox (S4)     |  Capability check -> Execute -> Audit
 +------------------+
       |
       +----> Execute action (file_read, shell_execute, code_reload, etc.)
       |
       +----> AuditLog.log/5 (async cast, append-only)
       |
       +----> Telemetry event [:elx_agent, :action, :executed]
       |
       v
 Result returned to AgentCore
```

### Action Type Matrix

| Action Type       | Sandbox Handler              | Capability Atom      | Risk Level |
|-------------------|------------------------------|----------------------|------------|
| File read         | `File.read/1`                | `:file_read`         | Low        |
| File write        | `File.write/2`               | `:file_write`        | Medium     |
| File delete       | `File.rm/1`                  | `:file_delete`       | High       |
| Shell execute     | `System.cmd/3`               | `:shell_execute`     | High       |
| Code reload       | `CodeLoader.load_module/2`   | `:code_reload`       | Critical   |
| ETS read          | `:ets.lookup/2`              | `:ets_read`          | Low        |
| ETS write         | `:ets.insert/2`              | `:ets_write`         | Medium     |

### Deny-Overrides-Allow Policy

The `Capabilities` module enforces a strict deny-overrides-allow policy. If an action type appears in both the `allowed` and `denied` MapSets, the denial wins. This prevents capability escalation:

```elixir
# Even if :file_write is granted, an explicit deny is irrevocable
caps = Capabilities.new(allowed: [:file_read, :file_write])
       |> Capabilities.deny(:file_write)

Capabilities.allowed?(caps, :file_write)  # => false
```

---

## 4. Inference Architecture

### Overview

All AI inference runs locally on Apple Silicon via the `elixir_mlx` library (B1: Zero Cloud AI). There is no network dependency for inference after the initial model download from HuggingFace Hub.

### ModelServer (TN6: Shared Model Weights)

The `ModelServer` GenServer holds the loaded MLX model weights in memory. It is a singleton process shared across all agents, resolving the tension between multi-agent scaling (B4) and the 4GB memory budget (T6).

```
                    ModelServer (GenServer)
                    [Loaded MLX weights]
                    [Nx.Serving instance]
                          |
              +-----------+-----------+
              |           |           |
         Agent "a1"   Agent "a2"   Agent "a3"
         (infer req)  (infer req)  (infer req)
```

**Key properties**:
- Model weights are loaded once and shared across all agents via `Nx.Serving`
- Each agent gets its own KV-cache for generation context
- The `Nx.Serving` supervisor manages batching and scheduling
- Model selection is configuration-driven (RT-3): `config :elx_agent, model_repo: "mlx-community/Llama-3.2-3B-Instruct-4bit"`

### elixir_mlx Pipeline

The inference pipeline follows the `elixir_mlx` library's architecture:

```
 HuggingFace Hub               Local Cache (~/.cache/elx_agent/models)
       |                                |
       | (initial download only)        | (subsequent loads)
       v                                v
 +------------------+          +------------------+
 | Mlx.Hub          |--------->| Mlx.Models       |
 | download_model/1 |          | load_weights/1   |
 +------------------+          +------------------+
                                        |
                                        v
                               +------------------+
                               | Mlx.IO           |
                               | Tokenizer load   |
                               +------------------+
                                        |
                                        v
                               +------------------+
                               | Nx.Serving       |
                               | Supervised batch  |
                               | inference (RT-6) |
                               +------------------+
                                        |
                                        v
                               Dirty CPU Scheduler (TN2)
```

### Dirty Scheduler Usage (TN2)

MLX NIF operations run on BEAM dirty CPU schedulers, not the normal scheduler pool. This resolves the tension between NIF execution latency and scheduler safety (T3: No Scheduler Blocking).

**Why dirty schedulers**: MLX inference calls are CPU-bound and can take 50ms-2s depending on token count. Running these on normal schedulers would block the BEAM's preemptive scheduling, starving other processes (health pulses, message passing, supervision heartbeats).

**How it works**: The `elixir_mlx` NIF is compiled with `ERL_NIF_DIRTY_JOB_CPU_BOUND`, which tells the BEAM to schedule these calls on the dirty CPU scheduler pool (default: number of CPU cores). Normal schedulers remain free for BEAM-native operations.

**Configuration**: The dirty scheduler pool size is controlled by the BEAM VM flag `+SDcpu`:

```
ERL_FLAGS="+SDcpu 4" iex -S mix
```

---

## 5. Pulse System

The pulse system provides continuous self-monitoring for each agent. It is split into two layers to resolve the tension between memory budget constraints and reflection depth (TN5).

### Layer 1: Health Pulse (BEAM-Native)

- **Process**: `HealthPulse` GenServer per agent
- **Interval**: Fixed, configurable (default: 1000ms, RT-9)
- **Dependencies**: Zero MLX dependency. Uses only BEAM-native primitives.
- **Checks performed**:
  - Process memory via `Process.info(pid, :memory)`
  - Message queue length via `Process.info(pid, :message_queue_len)`
  - ETS table size via `:ets.info(table, :memory)`
  - Reduction count (scheduler utilization proxy)
  - Linked process liveness
- **Telemetry**: Emits `[:elx_agent, :pulse, :health]` events for monitoring (O1)
- **Actions on anomaly**:
  - Message queue > 1000: Emit resource alert (O4)
  - Memory > 80% budget: Throttle reflection pulse, emit alert
  - Memory > 95% budget: Force garbage collection, consider hibernation

**Rationale**: Layer 1 must never depend on MLX inference. If the model server crashes, health monitoring continues uninterrupted. This is the foundation of graceful degradation (O2, TN7).

### Layer 2: Reflection Pulse (MLX-Based, Adaptive)

- **Process**: `ReflectionPulse` GenServer per agent
- **Interval**: Adaptive within configured bounds (T5)
  - Minimum: 1000ms (`reflection_pulse_min_interval_ms`)
  - Maximum: 30000ms (`reflection_pulse_max_interval_ms`)
- **Dependencies**: Requires `ModelServer` for MLX inference
- **Operations**:
  - Self-assessment: "Am I making progress toward my goals?"
  - Plan revision: "Should I adjust my approach?"
  - Environment reflection: "Has anything changed that affects my plan?"
- **Adaptive frequency logic**:
  - High novelty / goal progress stalled: Decrease interval (reflect more often)
  - Steady progress / low novelty: Increase interval (reflect less often)
  - Memory pressure > 70%: Increase interval to reduce MLX load
  - ModelServer unavailable: Pause entirely, enter hibernation mode (TN7)

### Pulse Interaction

```
 HealthPulse (Layer 1)              ReflectionPulse (Layer 2)
 [Fixed interval, 1000ms]           [Adaptive, 1000ms-30000ms]
 [BEAM-native only]                 [Requires MLX ModelServer]
       |                                    |
       +-- memory check -----> throttle? -->+
       |                                    |
       +-- queue check                      +-- self-assess (MLX inference)
       |                                    |
       +-- process liveness                 +-- plan revision (MLX inference)
       |                                    |
       v                                    v
 [:elx_agent, :pulse, :health]     [:elx_agent, :pulse, :reflection]
 (Telemetry event)                 (Telemetry event)
```

---

## 6. Safety Architecture

### Design Principle

The safety architecture follows a "defense in depth" model with the OTP application boundary as the outermost perimeter. Every layer is independently enforceable, meaning a failure in one layer does not compromise the others.

### Layer 1: Application Boundary (TN1, S1)

The `:guardrails` OTP application is the immutable safety perimeter. The agent cannot:
- Hot-reload any module in the `Guardrails.*` namespace (enforced by `CodeLoader`)
- Modify the guardrails supervision tree (enforced by the `protected_supervisors` list in `Capabilities`)
- Access the DETS audit log file for writes (no write API is exposed)

### Layer 2: Sandbox Mediator (S4, RT-8)

The `Guardrails.Sandbox` GenServer is the sole execution gateway. The agent never executes actions directly. Every operation flows through:

```
Agent  --call-->  Sandbox  --check-->  Capabilities.allowed?/2
                     |
                     +--(if allowed)-->  execute_action/2  --> result
                     |
                     +--(if denied)-->  {:error, :denied, reason}
                     |
                     +--(always)-->  AuditLog.log/5
```

The sandbox is a synchronous bottleneck by design. The agent must wait for the capability check and execution result before proceeding. This prevents race conditions in permission evaluation.

### Layer 3: CodeLoader Namespace Restriction (RT-5, T9)

The `Guardrails.CodeLoader` module is the only sanctioned code path for hot-code reloading. It implements a whitelist policy:

| Namespace                     | Policy  | Reason                                    |
|-------------------------------|---------|-------------------------------------------|
| `ElxAgent.Behaviors.*`        | ALLOWED | Agent's self-modifiable behavior modules  |
| `Guardrails.*`                | DENIED  | Immutable safety layer                    |
| Configured protected list     | DENIED  | Application-configured restrictions       |
| Everything else               | DENIED  | Whitelist approach: default deny          |

### Layer 4: Two-Stage AST Validation (TN4, S3)

Natural language instructions pass through two validation stages before execution:

1. **Schema validation**: The NLU output JSON must conform to the GoalTree AST schema. This prevents injection of arbitrary code structures through crafted natural language prompts.
2. **Capability validation**: Every action node in the AST is checked against the agent's capability set. If any action exceeds the granted capabilities, the entire instruction is rejected.

### Layer 5: Audit Trail (S5, RT-11)

The `Guardrails.AuditLog` GenServer maintains an append-only DETS-backed log of every action executed or denied. The structural guarantee of append-only behavior is enforced by the module's API surface: there are no update, delete, or truncate functions. The log stores:

- Unique entry ID (UUID v4)
- Agent ID
- Action type
- Sanitized parameters
- Verdict (`:allowed` or `:denied`)
- Denial reason (if applicable)
- UTC timestamp

---

## 7. State Management

### ETS with :heir (T4, RT-7)

Agent state is stored in ETS tables rather than GenServer state. This provides two critical properties:

1. **Concurrent read access**: Other processes (pulse loops, other agents) can read agent state without sending a message to the agent GenServer.
2. **Crash survival**: ETS tables outlive their owning process if configured with a `:heir`.

### StateHolder Mechanism

The `Guardrails.StateHolder` GenServer acts as the ETS heir process. The lifecycle is:

```
1. Agent starts
   |
   v
2. StateHolder.create_table(:agent_a1b2_state, agent_pid)
   |  Creates ETS table with {:heir, state_holder_pid, {table_name}}
   |  Transfers ownership to agent_pid via :ets.give_away/3
   v
3. Agent operates normally
   |  Reads/writes directly to ETS (no GenServer bottleneck)
   v
4. Agent crashes
   |  BEAM automatically sends ETS-TRANSFER message to StateHolder
   v
5. StateHolder holds the table
   |  Table data preserved in memory
   v
6. Agent restarts (via supervisor)
   |
   v
7. Agent calls StateHolder.reclaim(:agent_a1b2_state)
   |  StateHolder re-sets heir, gives table back to agent
   v
8. Agent resumes with pre-crash state intact
```

**Key detail**: The `reclaim/1` function re-sets the `:heir` option before giving the table away. This ensures that if the agent crashes again after reclaiming, the heir mechanism continues to function.

### What Is Stored in ETS

| Key Pattern              | Value Description                           |
|--------------------------|---------------------------------------------|
| `{:goals, agent_id}`    | Current goal tree AST                       |
| `{:state, agent_id}`    | Agent execution state (beliefs, plans)      |
| `{:metrics, agent_id}`  | Runtime metrics (action count, error count) |
| `{:pulse, agent_id}`    | Current pulse parameters and intervals      |

---

## 8. Multi-Agent Design

### Architecture Primitives (T7, B4)

Multi-agent support is built on three BEAM-native primitives:

#### Registry

`ElxAgent.Registry` is an Elixir `Registry` process started under the main `ElxAgent.Supervisor`. It provides:
- O(1) agent lookup by ID
- Agent enumeration via `Registry.select/2`
- Automatic cleanup when agent processes terminate

```elixir
# Agent discovery
Registry.lookup(ElxAgent.Registry, agent_id)

# List all agents
Registry.select(ElxAgent.Registry, [{{:"$1", :_, :_}, [], [:"$1"]}])
```

#### DynamicSupervisor

`ElxAgent.AgentSupervisor` is a `DynamicSupervisor` that allows agents to be started and stopped at runtime. Each agent is started as a `:transient` child, meaning it is restarted only if it terminates abnormally.

```elixir
# Start a new agent
DynamicSupervisor.start_child(ElxAgent.AgentSupervisor, child_spec)

# Stop an agent
DynamicSupervisor.terminate_child(ElxAgent.AgentSupervisor, pid)
```

#### Process Groups (pg)

For agent-to-agent communication beyond simple message passing, the `:pg` module (OTP 23+) provides process groups. Agents can join named groups for pub/sub-style coordination:

```elixir
# Agent joins a coordination group
:pg.join(:elx_agent_groups, :log_monitors, self())

# Broadcast to all agents in a group
:pg.get_members(:elx_agent_groups, :log_monitors)
|> Enum.each(&send(&1, {:event, :new_log_entry, data}))
```

### Shared Model Weights (TN6)

The `ModelServer` singleton prevents memory duplication across agents. Without shared weights, each agent would load its own copy of the model (approximately 1.5-2GB for a 3B-4bit model), quickly exceeding the 4GB memory budget (T6) with just 2-3 agents.

With `ModelServer`:
- Model weights: Loaded once (approximately 1.5-2GB)
- Per-agent overhead: KV-cache only (approximately 50-200MB depending on context length)
- Theoretical capacity: 4-8 agents within 4GB budget

---

## 9. Constraint Traceability Matrix

This table maps each module to the constraints it directly satisfies.

### Business Constraints

| Module                        | B1 | B2 | B3 | B4 |
|-------------------------------|:--:|:--:|:--:|:--:|
| ElxAgent (public API)         |    | x  | x  | x  |
| ElxAgent.Inference.ModelServer| x  |    |    |    |
| ElxAgent.NLU                  | x  | x  |    |    |
| ElxAgent.AgentCore            |    |    | x  |    |
| ElxAgent.Registry             |    |    |    | x  |
| ElxAgent.AgentSupervisor      |    |    |    | x  |

**Legend**: B1=Zero Cloud AI, B2=Natural Language Interface, B3=Full Autonomy, B4=Multi-Agent Scaling

### Technical Constraints

| Module                        | T1 | T2 | T3 | T4 | T5 | T6 | T7 | T8 | T9 |
|-------------------------------|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|:--:|
| Guardrails.Application        | x  |    |    |    |    |    |    |    |    |
| Guardrails.Sandbox            | x  |    |    |    |    |    |    |    |    |
| Guardrails.StateHolder        | x  |    |    | x  |    |    |    |    |    |
| Guardrails.AuditLog           | x  |    |    |    |    |    |    |    |    |
| Guardrails.CodeLoader         |    |    |    |    |    |    |    |    | x  |
| ElxAgent.Inference.ModelServer|    | x  | x  |    |    | x  |    |    |    |
| ElxAgent.NLU                  |    | x  |    |    |    |    |    | x  |    |
| ElxAgent.Pulse.HealthPulse    | x  |    |    |    | x  |    |    |    |    |
| ElxAgent.Pulse.ReflectionPulse| x  |    | x  |    | x  | x  |    |    |    |
| ElxAgent.Registry             | x  |    |    |    |    |    | x  |    |    |
| ElxAgent.AgentSupervisor      | x  |    |    |    |    |    | x  |    |    |

**Legend**: T1=OTP Supervision, T2=elixir_mlx Integration, T3=No Scheduler Blocking, T4=State Survives Crashes, T5=Adaptive Pulse, T6=Memory Budget, T7=Multi-Agent Primitives, T8=NLU Pipeline, T9=Hot-Code Reload

### Security Constraints

| Module                        | S1 | S2 | S3 | S4 | S5 |
|-------------------------------|:--:|:--:|:--:|:--:|:--:|
| Guardrails (root module)      | x  |    |    |    |    |
| Guardrails.Sandbox            | x  |    | x  | x  |    |
| Guardrails.CodeLoader         | x  |    |    |    |    |
| Guardrails.AuditLog           |    |    |    |    | x  |
| Guardrails.Capabilities       | x  | x  |    | x  |    |
| ElxAgent.NLU (AST validation) |    |    | x  |    |    |

**Legend**: S1=Immutable Guardrails, S2=No External Network, S3=Injection Prevention, S4=Action Sandboxing, S5=Audit Trail

### Operational Constraints

| Module                        | O1 | O2 | O3 | O4 | O5 |
|-------------------------------|:--:|:--:|:--:|:--:|:--:|
| Guardrails.Sandbox            | x  |    |    |    |    |
| Guardrails.CodeLoader         | x  |    |    |    |    |
| Guardrails.AuditLog           | x  |    |    |    |    |
| ElxAgent.Pulse.HealthPulse    | x  | x  | x  | x  |    |
| ElxAgent.Pulse.ReflectionPulse| x  | x  |    | x  |    |
| ElxAgent.Inference.ModelServer| x  | x  | x  |    |    |
| config/runtime.exs            |    |    |    |    | x  |

**Legend**: O1=Telemetry Monitoring, O2=Graceful Degradation, O3=Auto Recovery, O4=Resource Alerting, O5=Dev Ergonomics

### Tension Resolution Mapping

| Tension | Resolution                          | Primary Module(s)                  |
|---------|-------------------------------------|------------------------------------|
| TN1     | OTP Application Boundary            | Umbrella root, both `mix.exs`      |
| TN2     | Dirty CPU Schedulers                | ModelServer, elixir_mlx NIF        |
| TN3     | Tiered Capability Model             | Capabilities, Sandbox              |
| TN4     | Two-Stage AST Validation            | NLU pipeline, Sandbox              |
| TN5     | Tiered Pulse Architecture           | HealthPulse, ReflectionPulse       |
| TN6     | Shared Model Weights (ModelServer)  | ModelServer                        |
| TN7     | Hibernation Mode                    | ReflectionPulse, HealthPulse       |
| TN8     | Build-Order Dependency              | agent/mix.exs `:guardrails` dep    |
