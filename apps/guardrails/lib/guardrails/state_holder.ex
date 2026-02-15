defmodule Guardrails.StateHolder do
  @moduledoc """
  ETS heir process for agent crash recovery.

  Satisfies: T4 (State Survives Crashes), RT-7 (ETS with :heir)

  When an agent process creates an ETS table via this module, the table is
  configured with `{:heir, self(), {table_name}}` pointing to this GenServer.
  If the owning agent process crashes, ETS automatically transfers ownership
  to this process via the `ETS-TRANSFER` message. When the agent restarts, it
  can reclaim its table through `reclaim/1`.

  This ensures that in-flight agent state (beliefs, plans, working memory)
  survives process crashes without requiring serialization to DETS or disk.
  """

  use GenServer

  # ── Client API ──────────────────────────────────────────────────────

  @doc "Starts the StateHolder GenServer with a registered name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Creates a named ETS table with heir set to this process.

  The table is owned by `agent_pid` so that ordinary reads/writes go directly
  through ETS (no GenServer bottleneck). If `agent_pid` dies, ownership
  transfers to this StateHolder process.

  Returns `{:ok, table_ref}` on success, `{:error, reason}` on failure.
  """
  @spec create_table(atom(), pid()) :: {:ok, :ets.tid()} | {:error, term()}
  def create_table(table_name, agent_pid) when is_atom(table_name) and is_pid(agent_pid) do
    GenServer.call(__MODULE__, {:create_table, table_name, agent_pid})
  end

  @doc """
  Transfers ownership of a held table back to the calling process.

  Returns `{:ok, tid}` if the table was held and ownership transferred,
  or `{:error, :not_found}` if no such table is held.
  """
  @spec reclaim(atom()) :: {:ok, :ets.tid()} | {:error, :not_found}
  def reclaim(table_name) when is_atom(table_name) do
    GenServer.call(__MODULE__, {:reclaim, table_name, self()})
  end

  @doc "Returns the list of table names currently held by this process."
  @spec held_tables() :: [atom()]
  def held_tables do
    GenServer.call(__MODULE__, :held_tables)
  end

  # ── Server Callbacks ────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    {:ok, %{held_tables: %{}}}
  end

  @impl true
  def handle_call({:create_table, table_name, agent_pid}, _from, state) do
    heir_pid = self()

    try do
      tid =
        :ets.new(table_name, [
          :named_table,
          :set,
          :public,
          {:heir, heir_pid, {table_name}}
        ])

      # Transfer ownership to the agent process
      :ets.give_away(tid, agent_pid, {table_name})

      {:reply, {:ok, tid}, state}
    rescue
      e -> {:reply, {:error, e}, state}
    end
  end

  def handle_call({:reclaim, table_name, caller_pid}, _from, state) do
    case Map.pop(state.held_tables, table_name) do
      {nil, _held_tables} ->
        {:reply, {:error, :not_found}, state}

      {tid, remaining} ->
        # Re-set heir before giving away so crash recovery continues to work
        :ets.setopts(tid, {:heir, self(), {table_name}})
        :ets.give_away(tid, caller_pid, {table_name})
        {:reply, {:ok, tid}, %{state | held_tables: remaining}}
    end
  end

  def handle_call(:held_tables, _from, state) do
    {:reply, Map.keys(state.held_tables), state}
  end

  @impl true
  def handle_info({:"ETS-TRANSFER", tid, _from_pid, {table_name}}, state) do
    new_state = %{state | held_tables: Map.put(state.held_tables, table_name, tid)}
    {:noreply, new_state}
  end

  # Ignore unexpected messages
  def handle_info(_msg, state) do
    {:noreply, state}
  end
end
