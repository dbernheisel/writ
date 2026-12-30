defmodule Writ.Examples.Billing do
  @moduledoc "Plain functions whose guarantees are in billing.md."

  def refund(paid, asked) when asked > paid, do: paid
  def refund(_paid, asked) when asked < 0, do: 0
  def refund(_paid, asked), do: asked

  def tax(_region, :unknown, _cents), do: :review
  def tax("NORTH", :none, _cents), do: {:ok, 0}
  def tax(_region, _nexus, cents), do: {:ok, div(cents * 8, 100)}

  def next(:draft, :send), do: :open
  def next(:open, :pay), do: :paid
  def next(:open, :void), do: :void
  def next(:paid, :refund), do: :refunded
  def next(status, _event), do: status

  def run(status, events), do: Enum.reduce(events, status, &next(&2, &1))

  def may?(:admin, _action), do: true
  def may?(:clerk, action), do: action in [:view, :send]
  def may?(_role, action), do: action == :view

  # A rewrite, which has to allow the same.
  def may_v2?(role, action) do
    case {role, action} do
      {:admin, _} -> true
      {_, :view} -> true
      {:clerk, :send} -> true
      _ -> false
    end
  end

  def code(:draft), do: 0
  def code(:open), do: 1
  def code(:paid), do: 2
  def code(:void), do: 3
  def code(:refunded), do: 4

  def status(0), do: :draft
  def status(1), do: :open
  def status(2), do: :paid
  def status(3), do: :void
  def status(4), do: :refunded

  def total([]), do: 0
  def total([cents | rest]), do: cents + total(rest)
end
