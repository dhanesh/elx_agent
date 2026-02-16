# Satisfies: U1 (Welcome Banner), U3 (Typewriter Display), O1 (System Status Dashboard)
# Tension: TN1 (typewriter display is the resolution for generation latency vs streaming UX)
defmodule ElxAgent.TUI.Display do
  @moduledoc """
  Formatting helpers for the TUI, wrapping Owl's tag/box/table APIs.

  All output goes through this module to ensure consistent styling.
  No side effects beyond IO — this module is pure presentation.
  """

  @typewriter_delay_ms 15

  # ── Color Helpers ────────────────────────────────────────────────────

  @doc "Print bold header text."
  def header(text), do: text |> Owl.Data.tag([:bright, :cyan]) |> Owl.IO.puts()

  @doc "Print green success message."
  def success(text), do: text |> Owl.Data.tag(:green) |> Owl.IO.puts()

  @doc "Print red error message."
  def error(text), do: text |> Owl.Data.tag(:red) |> Owl.IO.puts()

  @doc "Print yellow warning message."
  def warning(text), do: text |> Owl.Data.tag(:yellow) |> Owl.IO.puts()

  @doc "Print cyan info message."
  def info(text), do: text |> Owl.Data.tag(:cyan) |> Owl.IO.puts()

  @doc "Print dimmed/muted text."
  def muted(text), do: text |> Owl.Data.tag(:light_black) |> Owl.IO.puts()

  # ── Welcome Banner (U1) ─────────────────────────────────────────────

  @doc """
  Display the branded welcome banner with model repo and system info.
  """
  def welcome_banner do
    model_repo = Application.get_env(:elx_agent, :model_repo, "not configured")
    status = ElxAgent.Inference.ModelServer.status()

    banner = """
     _____ _        _                    _
    | ____| |_  __ / \\   __ _  ___ _ __ | |_
    |  _| | \\ \\/ // _ \\ / _` |/ _ \\ '_ \\| __|
    | |___| |>  </ ___ \\ (_| |  __/ | | | |_
    |_____|_/_/\\_\\_/  \\_\\__, |\\___|_| |_|\\__|
                        |___/
    """

    banner
    |> Owl.Data.tag(:cyan)
    |> Owl.Box.new(
      border_style: :solid_rounded,
      border_tag: :blue,
      padding: 1,
      min_width: 55,
      horizontal_align: :center
    )
    |> Owl.IO.puts()

    info("  Model: #{model_repo}")
    model_status_line(status)
    muted("  Type 'help' in chat or use menu to navigate.\n")
  end

  # ── Model Status Display ─────────────────────────────────────────────

  @doc """
  Display a colored model status line with memory usage when available.
  """
  def model_status_line(:ready) do
    memory = ElxAgent.Inference.ModelServer.memory_usage()

    [
      "  Status: ",
      Owl.Data.tag("ready", :green),
      Owl.Data.tag(" (#{format_bytes(memory)})", :light_black)
    ]
    |> Owl.IO.puts()
  end

  def model_status_line(:loading) do
    ["  Status: ", Owl.Data.tag("loading...", :yellow)] |> Owl.IO.puts()
  end

  def model_status_line(:error) do
    ["  Status: ", Owl.Data.tag("error", :red)] |> Owl.IO.puts()
  end

  def model_status_line(:idle) do
    ["  Status: ", Owl.Data.tag("not loaded", :light_black)] |> Owl.IO.puts()
  end

  def model_status_line(_status) do
    ["  Status: ", Owl.Data.tag("unknown", :light_black)] |> Owl.IO.puts()
  end

  # ── Typewriter Display (U3, TN1 resolution) ──────────────────────────

  @doc """
  Display text character-by-character to simulate streaming output.

  Uses grapheme clusters to handle Unicode correctly.
  Default delay: #{@typewriter_delay_ms}ms per grapheme.
  """
  def typewriter(text, delay_ms \\ @typewriter_delay_ms) do
    text
    |> String.graphemes()
    |> Enum.each(fn char ->
      IO.write(char)
      Process.sleep(delay_ms)
    end)

    IO.puts("")
  end

  # ── Agent Table (O1) ─────────────────────────────────────────────────

  @doc """
  Render a list of agent summaries as an Owl table.

  Expects a list of maps with :id, :status, and :instructions keys.
  """
  def agent_table([]) do
    muted("  No agents running.")
  end

  def agent_table(agents) do
    agents
    |> Enum.map(fn agent ->
      %{
        "ID" => truncate_text(agent.id, 20),
        "Status" => format_agent_status(agent.status),
        "Instructions" => truncate_text(agent.instructions, 40)
      }
    end)
    |> Owl.Table.new(
      border_style: :solid_rounded,
      padding_x: 1,
      sort_columns: fn cols -> Enum.sort_by(cols, fn c -> Enum.find_index(["ID", "Status", "Instructions"], &(&1 == c)) || 99 end) end
    )
    |> Owl.IO.puts()
  end

  # ── Formatting Utilities ──────────────────────────────────────────────

  @doc "Format bytes into human-readable string."
  def format_bytes(bytes) when bytes >= 1_073_741_824 do
    "#{Float.round(bytes / 1_073_741_824, 2)} GB"
  end

  def format_bytes(bytes) when bytes >= 1_048_576 do
    "#{Float.round(bytes / 1_048_576, 2)} MB"
  end

  def format_bytes(bytes) when bytes >= 1024 do
    "#{Float.round(bytes / 1024, 2)} KB"
  end

  def format_bytes(bytes), do: "#{bytes} bytes"

  @doc "Print a horizontal divider."
  def divider do
    String.duplicate("─", 55)
    |> Owl.Data.tag(:light_black)
    |> Owl.IO.puts()
  end

  # ── Private Helpers ──────────────────────────────────────────────────

  defp format_agent_status(:running), do: Owl.Data.tag("running", :green)
  defp format_agent_status(:hibernating), do: Owl.Data.tag("hibernating", :yellow)
  defp format_agent_status(:initializing), do: Owl.Data.tag("initializing", :cyan)
  defp format_agent_status(status), do: Owl.Data.tag(to_string(status), :light_black)

  @doc "Truncate text to max_len characters, appending '...' if truncated."
  def truncate_text(text, max_len) when is_binary(text) do
    if String.length(text) > max_len do
      String.slice(text, 0, max_len - 3) <> "..."
    else
      text
    end
  end

  def truncate_text(nil, _max_len), do: ""
  def truncate_text(other, _max_len), do: to_string(other)
end
