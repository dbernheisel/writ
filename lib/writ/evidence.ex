defmodule Writ.Evidence do
  @moduledoc "Identifies one source row supporting a decision."

  @enforce_keys [:rule, :reference, :source, :line]
  defstruct @enforce_keys

  @type t() :: %__MODULE__{
          rule: String.t(),
          reference: String.t(),
          source: String.t(),
          line: pos_integer()
        }
end
