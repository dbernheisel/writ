defmodule Writ.Protocol.Report do
  @moduledoc """
  The result of checking a protocol: its findings and the number of distinct
  system states explored.
  """

  alias Writ.Protocol.Finding

  defstruct [:protocol, findings: [], states: 0]

  @type t() :: %__MODULE__{
          protocol: Writ.Protocol.t() | nil,
          findings: [Finding.t()],
          states: non_neg_integer()
        }

  @doc "The findings with error severity."
  @spec errors(t()) :: [Finding.t()]
  def errors(%__MODULE__{findings: findings}), do: Enum.filter(findings, &(&1.severity == :error))

  @doc "The findings with warning severity."
  @spec warnings(t()) :: [Finding.t()]
  def warnings(%__MODULE__{findings: findings}),
    do: Enum.filter(findings, &(&1.severity == :warning))

  @doc "Formats every finding, one per paragraph."
  @spec format(t()) :: String.t()
  def format(%__MODULE__{findings: findings}),
    do: findings |> Enum.map(&Finding.format/1) |> Enum.join("\n\n")
end
