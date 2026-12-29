defmodule Writ.Fixtures.Billing do
  @moduledoc false

  def refund(paid, asked) when asked > paid, do: paid
  def refund(_paid, asked) when asked < 0, do: 0
  def refund(_paid, asked), do: asked

  def treatment("NORTH", :none), do: :no_collection
  def treatment(_region, :unknown), do: :uncovered
  def treatment(_region, _nexus), do: :standard

  def tax(region, nexus, cents) do
    case treatment(region, nexus) do
      :standard -> {:ok, div(cents * 8, 100)}
      :no_collection -> {:ok, 0}
      :uncovered -> :review
    end
  end

  def next(:draft, :send), do: :open
  def next(:open, :pay), do: :paid
  def next(:open, :void), do: :void
  def next(:paid, :refund), do: :refunded
  def next(status, _event), do: status

  def run(status, events), do: Enum.reduce(events, status, &next(&2, &1))

  def may?(:admin, _action), do: true
  def may?(:clerk, action), do: action in [:view, :send]
  def may?(_role, action), do: action == :view

  # The same as a rewrite.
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

  def fee(cents, kind), do: if(kind == :member, do: 0, else: cents + 50)
  def clamp(value, low, high), do: value |> max(low) |> min(high)
  def share(total, people), do: div(total, people)
  def percent(cents), do: div(cents * 8, 100)
  def square(value), do: value * value
  def total([]), do: 0
  def total([cents | rest]), do: cents + total(rest)
  def countdown(0), do: 0
  def countdown(days), do: countdown(days - 1)
  def label(name), do: "Customer: " <> name
end
