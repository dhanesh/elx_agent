# elx-agent-tui

## Outcome

Interactive terminal interface for elx_agent enabling model download/loading with progress feedback, multi-turn chat with local MLX inference, autonomous agent lifecycle management, and real-time system observability -- all without leaving the terminal.

---

## Constraints

### Business

#### B1: Graceful Degradation Without Model

TUI must be fully navigable when no MLX model is loaded. Menu navigation, agent management, and system status must all function. Only chat generation requires a loaded model.

> **Rationale:** Model download takes minutes and may fail. Users must be able to explore the system, start agents, and view status before or without inference capability. The TUI should never crash or become unusable due to model state.

#### B2: Additive-Only Integration

TUI must not modify any existing module (Agent, ModelServer, Serving, Sandbox, etc.). Implementation is limited to new files under `tui/` plus dependency addition and Makefile target.

> **Rationale:** The existing 150 tests and 26 verified constraints must remain unaffected. The TUI is a presentation layer on top of stable, tested infrastructure.

#### B3: Single Lightweight Dependency

The only new dependency is Owl (`~> 0.13`), a pure-Elixir TUI library with no NIFs. No heavy curses frameworks (ratatouille/ex_termbox) or external C dependencies.

> **Rationale:** Minimizes compilation overhead, avoids platform-specific build issues on Apple Silicon, and keeps the dependency tree lean for an autonomous agent system.

### Technical

#### T1: Direct Serving Bypass for Chat

Chat must call `ElxAgent.Inference.Serving.generate/2` directly, never `ElxAgent.start_agent/2`. The start_agent path calls undefined `ElxAgent.NLU.parse/1` and `Guardrails.Sandbox.validate_ast/2`.

> **Rationale:** `ElxAgent.NLU` module doesn't exist (only `ElxAgent.NLU.Pipeline`), and `Sandbox.validate_ast/2` is not implemented. Using the broken chain would cause `UndefinedFunctionError` at runtime. Direct inference gives working chat immediately.

#### T2: Llama-3.2-Instruct Chat Template

Multi-turn prompts must use the Llama-3.2-Instruct special token format: `<|begin_of_text|>`, `<|start_header_id|>system/user/assistant<|end_header_id|>`, `<|eot_id|>`.

> **Rationale:** The configured model (`mlx-community/Llama-3.2-3B-Instruct-4bit`) is instruction-tuned and requires this exact template format. Wrong template produces incoherent output or infinite loops.

#### T3: DynamicSupervisor Agent Creation

Agent creation from TUI must go through `DynamicSupervisor.start_child(ElxAgent.AgentSupervisor, {ElxAgent.AgentInstance, opts})`, not the broken `ElxAgent.start_agent/2` → `ElxAgent.AgentRunner` path.

> **Rationale:** `ElxAgent.AgentRunner` module doesn't exist. `AgentInstance` is the actual per-agent supervisor that starts Agent + Health + Reflection in a `:rest_for_one` tree. This is the same path used by all passing tests.

#### T4: Async Model Loading with Poll-Based Progress

Model loading uses `ModelServer.load_model/1` (a GenServer cast). TUI must poll `ModelServer.status/0` periodically to track progress, wrapped in an Owl spinner.

> **Rationale:** `load_model/1` is fire-and-forget (cast). The loading Task calls `Mlx.Hub.snapshot_download/2` (NIF) which emits no intermediate progress telemetry. Polling is the only reliable mechanism.

#### T5: Recursive Loop Conversation State

Chat conversation history is passed as an argument through a recursive `loop/2` function. No GenServer, no ETS, no mutable state for the chat session.

> **Rationale:** Idiomatic Elixir pattern for REPL loops. History is naturally scoped to a single chat session. New sessions (via `/clear` or menu re-entry) reset history by starting a fresh recursion.

### User Experience

#### U1: Welcome Banner with System Status

On launch, display a branded welcome banner showing the configured model repo, model load status, and basic system info.

> **Rationale:** Immediate system awareness. Users see at a glance whether the model is loaded, which model is configured, and whether the system is ready for interaction.

#### U2: Menu-Driven Navigation

Main menu with Owl.IO.select providing: Chat, Model Management, Agent Management, System Status, Quit. Each submenu returns to parent via "Back" option.

> **Rationale:** Discoverable interface for users unfamiliar with the system. No need to memorize commands. Menus dynamically reflect system state (e.g., Chat disabled when model not loaded).

#### U3: Typewriter Response Display

Agent responses displayed character-by-character with configurable delay (default 15ms per grapheme) to simulate streaming output.

> **Rationale:** `Serving.generate/2` returns complete text (no streaming API). Character-by-character display creates a natural reading pace and streaming feel that matches user expectations from modern chat interfaces.

#### U4: Chat Slash Commands

Chat REPL supports `/quit`, `/clear`, `/help`, `/history`, `/status`, `/temp X.X`, `/tokens N` for in-session control without leaving chat mode.

> **Rationale:** Power users need quick access to session controls. Slash commands are a universally understood pattern from Discord, Slack, and other chat interfaces.

### Security

#### S1: Explicit Capability Selection

When creating agents through the TUI, users must explicitly select capabilities from a multiselect menu. No implicit capability grants beyond what the user chooses.

> **Rationale:** The guardrails system enforces deny-overrides-allow. Implicit capability grants would undermine the security model. Users must consciously decide what actions an agent can perform.

#### S2: Public API Access Only

TUI accesses agent state exclusively through public functions (`Agent.get_state/1`, `Pulse.Health.get_metrics/1`, `ElxAgent.list_agents/0`). No direct ETS reads, no GenServer internals.

> **Rationale:** Direct ETS access bypasses the capability and audit systems. Public APIs ensure all interactions are observable, auditable, and consistent with the security model.

### Operational

#### O1: System Status Dashboard

A dedicated status view showing: model status and memory usage, running agent count and summary table, VM total memory, scheduler count, and application uptime.

> **Rationale:** Operators and developers need a single-pane view of system health without attaching to the BEAM observer or reading raw telemetry. Essential for debugging and monitoring during development.

#### O2: Mix Task and Makefile Entry Point

TUI launches via `mix tui` (Mix.Task) and `make run.tui` (Makefile target). Both ensure all OTP applications are started before entering the TUI.

> **Rationale:** Standard Elixir project integration. `mix tui` follows the convention of `mix test`, `mix format`, etc. Makefile target provides a consistent developer experience alongside existing `make run` and `make run.iex`.

---

## Tensions

### TN1: Generation Latency vs Streaming UX

Users expect streaming output (U3: Typewriter Display), but `Serving.generate/2` returns complete text with no streaming callback. The additive-only constraint (B2) forbids modifying Serving to add streaming, and the direct serving bypass (T1) means we use the existing synchronous API.

> **Resolution:** Accept a two-phase UX: Owl spinner during generation (blocking call), then typewriter character-by-character display after the full response arrives. This is the best possible experience without violating B2. The spinner provides liveness feedback; the typewriter provides reading pace.

### TN2: Menu State Awareness

Menu-driven navigation (U2) must dynamically reflect model state to satisfy graceful degradation (B1). The Chat menu option cannot simply be listed -- it must communicate whether the model is loaded and redirect appropriately when it isn't.

> **Resolution:** Build menu items dynamically on each loop iteration. Chat option shows "(model not loaded)" suffix when `ModelServer.status/0` is not `:ready`, and selecting it redirects to Model Management instead of entering chat mode. No static menu definitions.

### TN3: Security Explicitness vs UX Simplicity

Explicit capability selection (S1) requires users to consciously choose agent capabilities via multiselect, which adds friction to the menu-driven navigation (U2) -- especially for new users who may not understand what capabilities mean.

> **Resolution:** Use Owl multiselect with descriptions for each capability. Offer a "Safe defaults (recommended)" option that pre-selects `[:file_read, :ets_read]` -- the minimum read-only capabilities. Users can still deselect or add more. This satisfies S1 (explicit selection) while reducing cognitive load for U2.

---

## Required Truths

### RT-1: Owl TUI Primitives Available

Owl `~> 0.13` must be a compiled dependency providing `Owl.IO.select`, `Owl.Spinner`, `Owl.Tag`, `Owl.Box`, and `Owl.Table` primitives for menu navigation, progress feedback, and formatted output.

**Gap:** Dependency not yet declared in `apps/elx_agent/mix.exs`. Need to add `{:owl, "~> 0.13"}` and run `mix deps.get`.

### RT-2: ModelServer Polling Yields Accurate State

`ModelServer.status/0` must return one of `:idle | :loading | :ready | :error` accurately reflecting the model lifecycle. This is the only mechanism for tracking async model load progress.

**Status:** SATISFIED -- already implemented in `model_server.ex` with full lifecycle transitions.

### RT-3: Serving Accepts Raw Prompt String

`Serving.generate/2` must accept a fully-formatted prompt string (with embedded chat template tokens) and return `{:ok, text}` or `{:error, reason}`. Supports opts: `temperature`, `max_tokens`, `top_k`.

**Status:** SATISFIED -- verified in `serving_test.exs` and source code. The autoregressive loop handles arbitrary input strings.

### RT-4: Chat Template Produces Valid Llama-3.2-Instruct Format

A `build_prompt/1` function must convert `[{:system, msg}, {:user, msg}, {:assistant, msg}]` into the Llama-3.2-Instruct special token format: `<|begin_of_text|><|start_header_id|>system<|end_header_id|>\n\nmsg<|eot_id|>...`

**Gap:** No template function exists. Must be created in the Chat module. Format is well-defined by Meta's Llama specification.

### RT-5: AgentInstance Startable via DynamicSupervisor

`DynamicSupervisor.start_child(ElxAgent.AgentSupervisor, {ElxAgent.AgentInstance, opts})` must create a `:rest_for_one` supervision tree with Agent + Health + Reflection children. Opts: `[agent_id: uuid, instructions: string, capabilities: Capabilities.t()]`.

**Status:** SATISFIED -- this is the exact path used by all 113 passing elx_agent tests.

### RT-6: Agent State Observable via Public APIs

`ElxAgent.list_agents/0` returns agent IDs via Registry. `Agent.get_state/1` returns full state map. `Pulse.Health.get_metrics/1` returns health metrics (memory, reductions, queue length). All data needed for display is accessible.

**Status:** SATISFIED -- all APIs verified and tested.

### RT-7: Mix Task Boots Full OTP Application

`mix tui` must call `Mix.Task.run("app.start")` ensuring all supervisors, registries, and GenServers are running before entering the TUI loop.

**Gap:** No `Mix.Tasks.Tui` module exists. Standard Mix pattern, straightforward implementation.

---

## Solution Space

### Option A: Owl REPL TUI (Recommended)

6 new files under `tui/` + 1 mix task. Owl provides spinners, select menus, input, tables, and colored output.

- **Satisfies:** RT-1, RT-2, RT-3, RT-4, RT-5, RT-6, RT-7
- **Gaps:** None (with implementation)
- **Complexity:** Medium
- **Risk:** Low (Owl is mature, pure Elixir, no NIFs)

### Option B: Raw IO.ANSI TUI

Zero external dependencies. Must manually implement spinner animation, select menus, table formatting.

- **Satisfies:** RT-2, RT-3, RT-4, RT-5, RT-6, RT-7
- **Gaps:** RT-1 partial (no select/spinner primitives -- hundreds of LOC to reimplement)
- **Complexity:** High
- **Risk:** Medium (custom ANSI code fragile across terminals)

### Option C: Curses-based TUI (ratatouille/ex_termbox)

Full terminal UI with panels, windows, event loop.

- **Satisfies:** RT-2, RT-3, RT-4, RT-5, RT-6, RT-7
- **Gaps:** None technically, but **violates B3** (requires C NIFs)
- **Complexity:** High
- **Risk:** High (platform-specific build issues on Apple Silicon)
