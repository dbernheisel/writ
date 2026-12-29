defmodule Writ.Diagnostic do
  @moduledoc """
  A source or coverage error found while preparing a policy.

  `code` identifies the kind of error. `source` and `line` are present when
  the error points to a specific Markdown location. Coverage errors include
  the decision, facts, and a date that reproduce the problem in their message.
  """

  defexception [:code, :detail, :source, :line]

  @type t() :: %__MODULE__{
          code: atom(),
          detail: String.t(),
          source: String.t() | nil,
          line: pos_integer() | nil
        }

  @impl true
  def message(%__MODULE__{source: nil, detail: detail}), do: detail
  def message(%__MODULE__{source: source, line: nil, detail: detail}), do: "#{source}: #{detail}"

  def message(%__MODULE__{source: source, line: line, detail: detail}),
    do: "#{source}:#{line}: #{detail}"

  @doc false
  def fail!(code, detail, source \\ nil, line \\ nil),
    do: raise(__MODULE__, code: code, detail: detail, source: source, line: line)
end
