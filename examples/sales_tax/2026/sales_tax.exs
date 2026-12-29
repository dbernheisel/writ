Code.require_file("jurisdiction.exs", __DIR__)
Code.require_file("holiday.exs", __DIR__)

defmodule Writ.Examples.SalesTax2026 do
  @moduledoc "A researched teaching example for selected 2026 sales."

  alias Writ.Examples.SalesTax2026.{Holiday, HolidayFacts, Jurisdiction, JurisdictionFacts}

  @doc """
  Screens a direct remote seller using precomputed jurisdiction-specific receipts.

  A threshold result signals a registration and start-date review.
  """
  def screen_nexus(region, day, receipts) when is_map(receipts) do
    facts = JurisdictionFacts.new(%{region: region, on: day})

    with {:ok, threshold} <- Jurisdiction.decide_checked(:remote_threshold_cents, facts),
         {:ok, measurement} <- Jurisdiction.decide_checked(:remote_measurement, facts) do
      outcome =
        case {threshold.status, measurement.status} do
          {:not_applicable, :not_applicable} -> :no_general_sales_tax
          {:decided, :decided} -> compare(measurement.value, threshold.value, receipts)
          _ -> :review
        end

      {:ok, %{outcome: outcome, threshold: threshold, measurement: measurement}}
    end
  end

  @doc """
  Estimates the state component for one preclassified, individually priced item.

  The date is the already determined local tax date. The seller's collection
  status is a separate input. The example omits local rates.
  """
  def quote_line(region, tax_code, purpose, cents, day, collection)
      when is_integer(cents) and cents >= 0 and
             collection in [:collect, :not_required, :marketplace_collects, :review] do
    jurisdiction = JurisdictionFacts.new(%{region: region, on: day})

    item =
      HolidayFacts.new(%{
        region: region,
        tax_code: tax_code,
        purpose: purpose,
        cents: cents,
        on: day
      })

    with {:ok, rate} <- Jurisdiction.decide_checked(:state_rate_bps, jurisdiction),
         {:ok, holiday} <- Holiday.decide_checked(:holiday_treatment, item),
         {:ok, allowance} <- Jurisdiction.decide_checked(:clothing_allowance_cents, jurisdiction) do
      {treatment, taxable_cents} = taxable_amount(tax_code, cents, rate, holiday, allowance)

      {:ok,
       %{
         treatment: treatment,
         collection: collection,
         taxable_cents: taxable_cents,
         state_tax_cents: tax_to_collect(taxable_cents, rate.value, collection),
         evidence: %{rate: rate, holiday: holiday, clothing_allowance: allowance}
       }}
    end
  end

  def quote_line(_, _, _, _, _, _), do: {:error, :invalid_facts}

  defp compare(:preceding_12_calendar_months, threshold, receipts) do
    case Map.get(receipts, :preceding_12_calendar_months_cents) do
      amount when is_integer(amount) and amount == threshold -> :review_threshold_boundary
      amount when is_integer(amount) and amount > threshold -> :threshold_exceeded
      amount when is_integer(amount) and amount >= 0 -> :below_threshold
      _ -> :missing_history
    end
  end

  defp compare(:prior_or_current_calendar_year, threshold, receipts) do
    totals = [
      Map.get(receipts, :prior_calendar_year_cents),
      Map.get(receipts, :current_calendar_year_cents)
    ]

    cond do
      Enum.any?(totals, &(is_integer(&1) and &1 > threshold)) -> :threshold_exceeded
      Enum.all?(totals, &(is_integer(&1) and &1 >= 0)) -> :threshold_not_exceeded
      true -> :missing_history
    end
  end

  defp taxable_amount(_, _, %{status: :uncovered}, _, _), do: {:review, nil}
  defp taxable_amount(_, _, _, %{status: :uncovered}, _), do: {:review, nil}
  defp taxable_amount(_, _, %{status: :not_applicable}, _, _), do: {:no_general_sales_tax, 0}
  defp taxable_amount(_, _, _, %{value: :holiday_exempt}, _), do: {:holiday_exempt, 0}

  defp taxable_amount(:ordinary_clothing, price, _, _, %{value: allowance})
       when is_integer(allowance) and allowance > 0 do
    taxable = max(price - allowance, 0)
    treatment = if taxable == 0, do: :clothing_exempt, else: :partial_clothing_exemption
    {treatment, taxable}
  end

  defp taxable_amount(_, price, _, _, _), do: {:standard, price}

  defp tax_to_collect(nil, _rate, _collection), do: nil
  defp tax_to_collect(0, _rate, _collection), do: 0
  defp tax_to_collect(_taxable, _rate, :review), do: nil
  defp tax_to_collect(taxable, rate, :collect), do: div(taxable * rate + 5_000, 10_000)
  defp tax_to_collect(_taxable, _rate, _other), do: 0
end
