defmodule Writ.Result do
  @moduledoc """
  A typed policy outcome, its supporting Markdown rows, and the policy revision.

  `:decided` carries the declared output type. `:uncovered` and
  `:not_applicable` are explicit outcomes with evidence and a `nil` value.
  The revision identifies the source bundle and contract used to decide.
  """

  @enforce_keys [:decision, :status, :value, :evidence, :revision]
  defstruct @enforce_keys

  @type status() :: :decided | :uncovered | :not_applicable
  @type t(value) :: %__MODULE__{
          decision: atom(),
          status: status(),
          value: value | nil,
          evidence: [Writ.Evidence.t(), ...],
          revision: String.t()
        }

  @type t() :: t(term())
end
