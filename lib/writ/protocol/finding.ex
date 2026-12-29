defmodule Writ.Protocol.Finding do
  @moduledoc """
  One problem found in a protocol or in the code that implements it.

  `severity` is `:error`, `:warning`, or `:note`. A note is something that Writ
  couldn't read in the code, which `Writ.ProtocolCase` tests by running it. `code` names the kind of problem,
  such as `:unhandled_message` or `:deadlock`. `source` and `line` point at
  the Markdown sentence or the Elixir clause responsible, when there is one.
  `trace` lists the steps, in order, of the shortest run that reaches the
  problem.
  """

  defstruct [:severity, :code, :message, :source, :line, trace: []]

  @type t() :: %__MODULE__{
          severity: :error | :warning | :note,
          code: atom(),
          message: String.t(),
          source: String.t() | nil,
          line: pos_integer() | nil,
          trace: [String.t()]
        }

  @doc false
  def error(code, message, source \\ nil, line \\ nil, trace \\ []),
    do: %__MODULE__{
      severity: :error,
      code: code,
      message: message,
      source: source,
      line: line,
      trace: trace
    }

  @doc false
  def warning(code, message, source \\ nil, line \\ nil, trace \\ []),
    do: %{error(code, message, source, line, trace) | severity: :warning}

  @doc false
  def note(code, message, source, line),
    do: %{error(code, message, source, line) | severity: :note}

  @doc "Formats the finding the way the Elixir compiler formats diagnostics."
  @spec format(t()) :: String.t()
  def format(%__MODULE__{} = finding) do
    location =
      case {finding.source, finding.line} do
        {nil, _} -> ""
        {source, nil} -> "#{source}: "
        {source, line} -> "#{source}:#{line}: "
      end

    steps =
      finding.trace
      |> Enum.with_index(1)
      |> Enum.map(fn {step, index} -> "\n  #{index}. #{step}" end)

    IO.iodata_to_binary([
      location,
      Atom.to_string(finding.severity),
      ": ",
      finding.message,
      steps
    ])
  end
end
