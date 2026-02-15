# Architecture Decision Records

**Project**: ElxAgent
**Version**: 0.1.0
**Last Updated**: 2026-02-15

This document records the architectural decisions made to resolve the tensions identified during constraint analysis. Each tension represents a conflict between two or more desirable properties. The resolutions described here are the chosen trade-offs.

---

## Table of Contents

- [TN1: OTP Application Boundary](#tn1-otp-application-boundary)
- [TN2: Dirty CPU Schedulers](#tn2-dirty-cpu-schedulers)
- [TN3: Tiered Capability Model](#tn3-tiered-capability-model)
- [TN4: Two-Stage AST Validation](#tn4-two-stage-ast-validation)
- [TN5: Tiered Pulse Architecture](#tn5-tiered-pulse-architecture)
- [TN6: Shared Model Weights via ModelServer](#tn6-shared-model-weights-via-modelserver)
- [TN7: Hibernation Mode](#tn7-hibernation-mode)
- [TN8: Build-Order Dependency](#tn8-build-order-dependency)

---

## TN1: OTP Application Boundary

**Status**: Accepted

### Context

The system requires two contradictory properties:

- **Full Autonomy (B3)**: The agent must be able to modify its own behavior at runtime, including hot-code reloading of its behavior modules.
- **Immutable Guardrails (S1)**: Safety constraints (action sandboxing, audit logging, namespace restrictions) must be immune to modification by the agent.

If both the agent and the guardrails live in the same OTP application, the agent's hot-code reload capability (T9) could theoretically be used to replace guardrail modules with permissive stubs, bypassing all safety constraints.

### Decision

Separate the agent and guardrails into two distinct OTP applications within an Elixir umbrella project. The `:guardrails` application owns all safety modules. The `:elx_agent` application depends on `:guardrails` but cannot modify its modules.

The `Guardrails.CodeLoader` module enforces this boundary at the code loading level: it rejects any attempt to load a module in the `Guardrails.*` namespace and only allows modules under `ElxAgent.Behaviors.*`.

### Consequences

**Positive**:
- The agent cannot circumvent safety constraints through hot-code reload. The BEAM's application isolation ensures that `:code.load_binary/3` calls targeting `Guardrails.*` modules are rejected by `CodeLoader` before reaching the BEAM loader.
- Supervision trees are independent. A crash in the agent tree does not affect guardrail processes.
- The guardrails application can be compiled and tested independently of the agent.
- Clear separation of concerns: safety code and agent code have distinct ownership boundaries.

**Negative**:
- Cross-application function calls incur no runtime overhead on the BEAM, but the architectural separation adds cognitive overhead for developers who must understand the boundary.
- Configuration shared between apps (such as `audit_log_path`) must be managed carefully to avoid divergence between application environments.
- The umbrella structure adds build complexity compared to a single-app project.

### Constraints Addressed

B3 (Full Autonomy), S1 (Immutable Guardrails), T1 (OTP Supervision), T9 (Hot-Code Reload)

---

## TN2: Dirty CPU Schedulers

**Status**: Accepted

### Context

The system requires two properties that conflict at the scheduler level:

- **elixir_mlx Integration (T2)**: Inference runs through a NIF (Native Implemented Function) that calls Apple's MLX framework. A single inference call can take 50ms to 2s depending on prompt length and token generation count.
- **No Scheduler Blocking (T3)**: The BEAM VM uses a cooperative scheduling model. If a NIF runs for more than 1ms on a normal scheduler, it blocks that scheduler thread. With the default 4-8 normal schedulers, a few concurrent inference calls could starve the entire VM -- preventing supervision heartbeats, message delivery, health pulses, and even crash detection.

### Decision

All MLX NIF operations are scheduled on BEAM dirty CPU schedulers. The `elixir_mlx` NIF is compiled with the `ERL_NIF_DIRTY_JOB_CPU_BOUND` flag, which tells the BEAM to execute these calls on a separate pool of OS threads dedicated to long-running CPU work.

Normal schedulers remain exclusively available for BEAM-native operations: message passing, supervision, pulse loops, ETS access, and GenServer callbacks.

### Consequences

**Positive**:
- Normal schedulers remain responsive. Health pulses (Layer 1) run on normal schedulers at their configured interval without interference from inference workloads.
- Supervision heartbeats and crash detection are never delayed by inference.
- The BEAM's preemptive scheduling guarantees for Erlang/Elixir code are preserved.
- Multiple concurrent inference requests can run on separate dirty scheduler threads without blocking each other's completion on the BEAM side.

**Negative**:
- Dirty scheduler pool size is fixed at VM boot time (default: number of CPU cores). Under heavy multi-agent load, inference calls may queue waiting for a dirty scheduler thread.
- Dirty schedulers do not participate in the BEAM's reduction-based preemption. A runaway NIF on a dirty scheduler must be killed externally.
- Debugging NIF crashes on dirty schedulers produces less informative crash dumps compared to normal scheduler crashes.
- The dirty scheduler pool is shared with any other NIFs in the system. If other libraries use dirty schedulers, contention increases.

### Constraints Addressed

T2 (elixir_mlx Integration), T3 (No Scheduler Blocking), O2 (Graceful Degradation)

---

## TN3: Tiered Capability Model

**Status**: Accepted

### Context

Two constraints create opposing pressures on the agent's operational freedom:

- **Full Autonomy (B3)**: The agent should be able to perform a wide range of actions to accomplish its goals -- file operations, shell commands, code reload, ETS access.
- **Action Sandboxing (S4)**: Every action the agent performs must be mediated by a permission system that can deny dangerous operations.

A binary allow/deny system is too coarse. Some agents need file read access but not file write. Some need shell execution but not code reload. The capability model must support fine-grained, per-agent permission sets.

### Decision

Implement a tiered capability model via the `Guardrails.Capabilities` struct with the following properties:

1. **Per-agent capability sets**: Each agent is registered with its own `%Capabilities{}` struct containing `allowed` and `denied` MapSets.
2. **Deny-overrides-allow**: If a capability appears in both sets, the denial wins. This is an irrevocable operation -- once denied, a capability cannot be re-granted within the same struct lifetime.
3. **Default deny**: Unrecognized action types are rejected. The `Sandbox.execute_action/2` function returns `{:error, {:unknown_action_type, type}}` for any type not in its pattern match clauses.
4. **Configuration-driven defaults**: New agents receive capabilities from the `:default_capabilities` application config, which defaults to `[:file_read, :shell_execute]`.
5. **Protected resources**: The capability struct also carries `protected_namespaces`, `protected_supervisors`, and `max_memory_bytes` constraints.

### Consequences

**Positive**:
- Agents can be granted precisely the capabilities they need for their task. A log-monitoring agent gets `:file_read` and `:shell_execute`. A code-generating agent additionally gets `:code_reload`.
- The deny-overrides-allow policy provides a strong security guarantee: explicit denials cannot be circumvented by subsequent grants.
- Capability sets are data structures (not code), making them easy to inspect, serialize, and audit.
- The `Capabilities.from_config/0` function allows operational teams to adjust default permissions without code changes.

**Negative**:
- The capability model operates at the action-type level, not the resource level. `:file_read` grants read access to all files, not specific paths. Path-level restrictions would require an additional authorization layer.
- The deny-overrides-allow policy means that accidentally denying a capability requires creating a new capability struct. There is no "un-deny" operation.
- The synchronous GenServer.call to `Sandbox.execute/2` means all agent actions are serialized through a single process per sandbox instance. Under heavy multi-agent load, this could become a bottleneck.

### Constraints Addressed

B3 (Full Autonomy), S4 (Action Sandboxing), S1 (Immutable Guardrails), S3 (Injection Prevention)

---

## TN4: Two-Stage AST Validation

**Status**: Accepted

### Context

Two constraints conflict at the NLU pipeline boundary:

- **Natural Language Interface (B2)** and **NLU Pipeline (T8)**: The agent accepts free-form natural language instructions and parses them into structured goal tree ASTs via local MLX inference.
- **Injection Prevention (S3)**: A maliciously crafted or ambiguous natural language input could produce an AST that encodes dangerous operations -- for example, a prompt injection attack that makes the model generate a goal tree containing `:code_reload` actions targeting guardrail modules.

The NLU pipeline must be flexible enough to handle diverse natural language inputs while being strict enough to prevent adversarial ASTs from reaching the execution engine.

### Decision

Validate NLU output in two stages before any action execution:

**Stage 1 -- Schema Validation**: The raw JSON output from the MLX model is validated against a strict GoalTree AST schema. This stage checks structural integrity:
- All required fields are present (`:type`, `:params` for action nodes; `:children` for sequence nodes)
- No unexpected fields exist (prevents smuggled metadata)
- Data types match expectations (action types are atoms from a known enum, params are maps)
- Nesting depth does not exceed configured limits (prevents resource exhaustion)

**Stage 2 -- Capability Validation**: Every action node in the validated AST is checked against the agent's capability set via `Capabilities.allowed?/2`. If any single action in the tree exceeds the agent's permissions, the entire instruction is rejected. There is no partial execution.

### Consequences

**Positive**:
- Injection attacks that produce structurally malformed ASTs are caught at Stage 1, before any capability evaluation occurs.
- Injection attacks that produce valid AST structures but with unauthorized actions are caught at Stage 2.
- The all-or-nothing rejection policy (reject entire instruction if any action is denied) prevents partial execution attacks where early allowed actions create preconditions for later unauthorized actions.
- Schema validation is a pure function with no MLX dependency, making it fast and testable.

**Negative**:
- The strict schema validation may reject creative or novel AST structures that the model produces. This requires ongoing schema evolution as the model's output patterns change.
- All-or-nothing rejection means that a long instruction with one unauthorized action is entirely rejected, even if 95% of it is safe. The user must rephrase or split the instruction.
- The two-stage approach adds latency to instruction processing. Both stages run synchronously before the agent begins execution.

### Constraints Addressed

B2 (Natural Language Interface), T8 (NLU Pipeline), S3 (Injection Prevention), S4 (Action Sandboxing)

---

## TN5: Tiered Pulse Architecture

**Status**: Accepted

### Context

Two constraints pull in opposite directions on the self-awareness pulse system:

- **Adaptive Pulse Frequency (T5)**: The agent should continuously reflect on its own state, progress, and environment. Deeper reflection requires MLX inference, which provides richer self-assessment than simple metric checks.
- **Memory Budget Per Agent (T6)**: Each agent operates within a 4GB memory ceiling. MLX inference for reflection consumes memory (KV-cache growth) and compute. Running deep reflection at high frequency could exhaust the memory budget, leaving insufficient headroom for actual task execution.

### Decision

Split the pulse system into two independent layers:

**Layer 1 -- Health Pulse**: BEAM-native monitoring with zero MLX dependency. Runs at a fixed interval (default: 1000ms). Checks process memory, message queue length, ETS table size, and linked process liveness. This layer is always active, even when ModelServer is unavailable.

**Layer 2 -- Reflection Pulse**: MLX-based self-assessment with adaptive frequency. The interval adjusts between configured bounds (1000ms to 30000ms) based on three signals:
- Goal progress rate (stalled progress increases reflection frequency)
- Novelty detection (new or unexpected observations increase frequency)
- Memory pressure (high memory usage decreases frequency to reduce MLX load)

Layer 1 acts as the governor for Layer 2. If Layer 1 detects memory pressure above 70%, it signals Layer 2 to increase its interval (reduce frequency). If Layer 1 detects memory pressure above 95%, Layer 2 pauses entirely.

### Consequences

**Positive**:
- Health monitoring is always available. Even if the MLX model crashes, the agent's vital signs are continuously tracked.
- The adaptive frequency prevents the reflection pulse from consuming excessive resources during stable operation while allowing intensive self-assessment during challenging periods.
- The tiered design provides graceful degradation (O2): if ModelServer fails, agents lose reflection but retain health monitoring and can continue executing their current goal tree.
- Memory budget compliance is enforced proactively through pulse throttling rather than reactively through crashes.

**Negative**:
- Two pulse processes per agent doubles the per-agent process count for monitoring.
- The adaptive frequency algorithm introduces tuning complexity. The relationship between novelty signals, progress rate, and interval adjustment needs calibration per model and task type.
- During high-frequency reflection periods, the per-agent KV-cache can grow significantly, temporarily reducing headroom for other operations.

### Constraints Addressed

T5 (Adaptive Pulse), T6 (Memory Budget), O2 (Graceful Degradation), O4 (Resource Alerting)

---

## TN6: Shared Model Weights via ModelServer

**Status**: Accepted

### Context

Two constraints create a direct resource conflict:

- **Multi-Agent Scaling (B4)**: The system should support multiple concurrent agents, each with independent goals and pulse loops.
- **Memory Budget Per Agent (T6)**: Each agent operates within a 4GB memory ceiling. The default model (`Llama-3.2-3B-Instruct-4bit`) requires approximately 1.5-2GB of memory for weights alone.

If each agent loads its own copy of the model weights, two agents would consume 3-4GB just for model data, leaving no headroom for KV-caches, ETS tables, process state, or BEAM runtime overhead.

### Decision

Implement a singleton `ModelServer` GenServer that loads the MLX model weights once and serves inference requests from all agents via `Nx.Serving`. Each agent gets its own KV-cache for generation context, but the base weights are shared.

**Memory accounting**:
- Shared weights: approximately 1.5-2GB (loaded once)
- Per-agent KV-cache: approximately 50-200MB (depends on context length)
- BEAM overhead per agent: approximately 10-50MB (processes, ETS, message queues)

This allows 4-8 concurrent agents within the 4GB budget.

### Consequences

**Positive**:
- Model weights are loaded once, regardless of agent count. Memory usage scales with per-agent context (KV-cache) rather than with model size multiplied by agent count.
- `Nx.Serving` provides built-in batching, allowing multiple inference requests to be batched together for GPU efficiency.
- A single point of model lifecycle management simplifies model loading, health checks, and error recovery.

**Negative**:
- `ModelServer` is a single point of failure. If it crashes, all agents lose inference capability simultaneously. The `rest_for_one` supervisor strategy in `ElxAgent.Supervisor` mitigates this by restarting `ModelServer` and all dependent agents, but there is still a disruption window.
- Inference requests from all agents are serialized through `Nx.Serving`'s batching queue. Under heavy multi-agent load, individual agent latency increases.
- Model switching (loading a different model) requires stopping all agents, as the shared weights would change underneath them.
- KV-cache isolation must be carefully maintained. A bug that leaks one agent's context into another's generation would be a security and correctness issue.

### Constraints Addressed

B4 (Multi-Agent Scaling), T6 (Memory Budget), T2 (elixir_mlx Integration), B1 (Zero Cloud AI)

---

## TN7: Hibernation Mode

**Status**: Accepted

### Context

Two constraints create a conflict around failure modes:

- **Zero Cloud AI (B1)**: All inference runs locally on Apple Silicon via `elixir_mlx`. There is no cloud fallback. If the local model fails to load, produces corrupted output, or the MLX NIF crashes, inference is completely unavailable.
- **Graceful Degradation (O2)**: The system should continue operating at reduced capability rather than crashing entirely when a subsystem fails.

Without a degradation strategy, an MLX failure would leave agents unable to process new instructions, unable to run reflection pulses, and potentially stuck in crash loops as they attempt to invoke the unavailable ModelServer.

### Decision

Implement a hibernation mode that agents enter when inference is unavailable:

1. **Detection**: The `HealthPulse` (Layer 1) detects ModelServer unavailability through process monitoring and failed health checks.
2. **Transition**: The agent enters hibernation state:
   - ReflectionPulse (Layer 2) pauses entirely (no MLX calls)
   - HealthPulse (Layer 1) continues at normal frequency (BEAM-native only)
   - The agent stops accepting new natural language instructions (NLU requires inference)
   - The agent continues executing its current goal tree if actions remain
   - The agent emits `[:elx_agent, :agent, :hibernation]` telemetry events
3. **Recovery**: When ModelServer recovers, HealthPulse detects liveness and signals the agent to exit hibernation. ReflectionPulse resumes. NLU pipeline becomes available again.

### Consequences

**Positive**:
- Agents do not crash when inference fails. They degrade to a reduced-capability mode where existing goal trees can complete but new instructions cannot be processed.
- Health monitoring continues throughout the failure, providing visibility into agent state and recovery progress.
- The hibernation/recovery transition is automated. No operator intervention is required for transient MLX failures.
- Telemetry events during hibernation enable alerting and dashboards (O1, O4).

**Negative**:
- Agents in hibernation cannot adapt to changing conditions. Without reflection, they execute their goal tree mechanically, even if the environment has changed in ways that would normally trigger plan revision.
- Long hibernation periods accumulate stale state. When reflection resumes, the agent may need to re-evaluate its entire goal tree, causing a burst of inference activity.
- The hibernation state adds complexity to agent lifecycle management. Operators must understand the difference between a healthy agent, a hibernating agent, and a crashed agent.

### Constraints Addressed

B1 (Zero Cloud AI), O2 (Graceful Degradation), O3 (Auto Recovery), O4 (Resource Alerting)

---

## TN8: Build-Order Dependency

**Status**: Accepted

### Context

The hot-code reload capability (T9) combined with the guardrail boundary (TN1) creates a build-order constraint:

- The `:elx_agent` application must be able to hot-reload its own behavior modules.
- The `:guardrails` application must be fully compiled and loaded before the agent starts, because the agent calls into guardrail functions (`Sandbox.execute/2`, `CodeLoader.load_module/2`) during initialization and operation.
- If the agent application were compiled before guardrails, there would be a window during startup where agent code exists but guardrail enforcement does not.

### Decision

Declare `:guardrails` as an `in_umbrella` dependency of `:elx_agent` in the agent's `mix.exs`:

```elixir
{:guardrails, in_umbrella: true}
```

This establishes both a compile-time and runtime dependency:

1. **Compile order**: Mix compiles `:guardrails` before `:elx_agent`, ensuring all guardrail modules are available when agent code compiles.
2. **Boot order**: The BEAM application controller starts `:guardrails` before `:elx_agent`, ensuring `Guardrails.Supervisor` and all its children (AuditLog, StateHolder, Sandbox) are running before any agent process starts.
3. **Crash isolation**: The dependency is one-directional. If `:elx_agent` crashes, `:guardrails` continues running. The reverse is not true -- if `:guardrails` crashes, `:elx_agent` may also be terminated by the application controller, depending on the dependency type.

### Consequences

**Positive**:
- The guardrail boundary is guaranteed to be enforced from the first moment of agent operation. There is no startup race condition.
- The compile-time dependency ensures that agent code referencing guardrail modules gets proper compile-time checks (function existence, arity, typespec validation with Dialyzer).
- The boot-order guarantee means `Guardrails.Sandbox` is registered and ready to accept capability registrations before any agent process attempts to register.

**Negative**:
- The dependency coupling means that changes to the guardrails API require recompilation of the agent application. In practice, the guardrails API is intentionally stable, so this is a minor concern.
- If the `:guardrails` application fails to start (for example, DETS file corruption in AuditLog), the `:elx_agent` application also fails to start. This is the correct behavior for safety but can be surprising during development.
- The umbrella dependency model does not provide the same level of isolation as separate OTP releases. In a distributed deployment, separate releases would provide stronger guarantees but are not necessary for the current single-node architecture.

### Constraints Addressed

T9 (Hot-Code Reload), S1 (Immutable Guardrails), T1 (OTP Supervision)
