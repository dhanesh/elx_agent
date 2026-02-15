defmodule Guardrails.AuditLog do
  @moduledoc """
  Append-only audit trail backed by DETS.

  Satisfies: S5 (Audit Trail), RT-11 (Append-Only Audit Log)

  This GenServer maintains an immutable record of every action executed (or
  denied) through the Sandbox. Entries are persisted to a DETS file and are
  never updated or deleted.

  The append-only invariant is enforced structurally: this module exports no
  update or delete functions, and the handle_cast for logging only inserts.
  """

  use GenServer

  @type verdict :: :allowed | :denied

  defmodule Entry do
    @moduledoc "A single audit log record."

    @type t :: %__MODULE__{
            id: String.t(),
            agent_id: String.t(),
            action_type: atom(),
            params: map(),
            result: :allowed | :denied,
            reason: String.t() | nil,
            timestamp: DateTime.t()
          }

    @enforce_keys [:id, :agent_id, :action_type, :params, :result, :timestamp]
    defstruct [:id, :agent_id, :action_type, :params, :result, :reason, :timestamp]
  end

  # ── Client API ──────────────────────────────────────────────────────

  @doc "Starts the AuditLog GenServer, opening the DETS file."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Appends an audit entry. This is a cast (fire-and-forget) so it does not
  block the caller. The entry is written to DETS synchronously within the
  GenServer to guarantee ordering.
  """
  @spec log(String.t(), atom(), map(), verdict(), String.t() | nil) :: :ok
  def log(agent_id, action_type, params, result, reason \\ nil) do
    GenServer.cast(__MODULE__, {:log, agent_id, action_type, params, result, reason})
  end

  @doc "Returns all audit entries sorted by timestamp (ascending)."
  @spec read_all() :: [Entry.t()]
  def read_all do
    GenServer.call(__MODULE__, :read_all)
  end

  @doc "Returns audit entries for a specific agent, sorted by timestamp."
  @spec read_by_agent(String.t()) :: [Entry.t()]
  def read_by_agent(agent_id) do
    GenServer.call(__MODULE__, {:read_by_agent, agent_id})
  end

  @doc "Returns the total number of audit entries."
  @spec count() :: non_neg_integer()
  def count do
    GenServer.call(__MODULE__, :count)
  end

  # ── Server Callbacks ────────────────────────────────────────────────

  @impl true
  def init(_opts) do
    path =
      Application.get_env(:elx_agent, :audit_log_path, "priv/audit.dets")
      |> String.to_charlist()

    # Ensure the directory exists
    path
    |> List.to_string()
    |> Path.dirname()
    |> File.mkdir_p!()

    {:ok, table} =
      :dets.open_file(:guardrails_audit_log, [
        {:file, path},
        {:access, :read_write},
        {:type, :set}
      ])

    count = :dets.info(table, :size)
    {:ok, %{table: table, count: count}}
  end

  @impl true
  def handle_cast({:log, agent_id, action_type, params, result, reason}, state) do
    entry = %Entry{
      id: generate_uuid(),
      agent_id: agent_id,
      action_type: action_type,
      params: sanitize_params(params),
      result: result,
      reason: reason,
      timestamp: DateTime.utc_now()
    }

    :ok = :dets.insert(state.table, {entry.id, entry})
    {:noreply, %{state | count: state.count + 1}}
  end

  @impl true
  def handle_call(:read_all, _from, state) do
    entries =
      :dets.foldl(
        fn {_id, entry}, acc -> [entry | acc] end,
        [],
        state.table
      )
      |> Enum.sort_by(& &1.timestamp, {:asc, DateTime})

    {:reply, entries, state}
  end

  def handle_call({:read_by_agent, agent_id}, _from, state) do
    entries =
      :dets.foldl(
        fn {_id, entry}, acc ->
          if entry.agent_id == agent_id, do: [entry | acc], else: acc
        end,
        [],
        state.table
      )
      |> Enum.sort_by(& &1.timestamp, {:asc, DateTime})

    {:reply, entries, state}
  end

  def handle_call(:count, _from, state) do
    {:reply, state.count, state}
  end

  @impl true
  def terminate(_reason, state) do
    :dets.close(state.table)
    :ok
  end

  # ── Private Helpers ─────────────────────────────────────────────────

  # Generate a v4-style UUID without external dependencies.
  # Uses :crypto.strong_rand_bytes/1 for randomness.
  defp generate_uuid do
    <<a::32, b::16, _c_hi::4, c::12, _d_hi::2, d::14, e::48>> =
      :crypto.strong_rand_bytes(16)

    # Set version (4) and variant (10xx)
    <<a::32, b::16, 4::4, c::12, 2::2, d::14, e::48>>
    |> encode_uuid()
  end

  defp encode_uuid(
         <<a1::4, a2::4, a3::4, a4::4, a5::4, a6::4, a7::4, a8::4, b1::4, b2::4, b3::4, b4::4,
           c1::4, c2::4, c3::4, c4::4, d1::4, d2::4, d3::4, d4::4, e1::4, e2::4, e3::4, e4::4,
           e5::4, e6::4, e7::4, e8::4, e9::4, e10::4, e11::4, e12::4>>
       ) do
    <<hex(a1), hex(a2), hex(a3), hex(a4), hex(a5), hex(a6), hex(a7), hex(a8), ?-,
      hex(b1), hex(b2), hex(b3), hex(b4), ?-, hex(c1), hex(c2), hex(c3), hex(c4), ?-,
      hex(d1), hex(d2), hex(d3), hex(d4), ?-, hex(e1), hex(e2), hex(e3), hex(e4),
      hex(e5), hex(e6), hex(e7), hex(e8), hex(e9), hex(e10), hex(e11), hex(e12)>>
  end

  defp hex(n) when n < 10, do: ?0 + n
  defp hex(n), do: ?a + n - 10

  # Sanitize params to ensure they can be stored in DETS.
  # Converts non-serializable values to inspected strings.
  defp sanitize_params(params) when is_map(params) do
    Map.new(params, fn
      {k, v} when is_binary(v) or is_number(v) or is_atom(v) or is_list(v) -> {k, v}
      {k, v} when is_map(v) -> {k, sanitize_params(v)}
      {k, v} -> {k, inspect(v)}
    end)
  end

  defp sanitize_params(other), do: other
end
