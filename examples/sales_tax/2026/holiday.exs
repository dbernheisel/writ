defmodule Writ.Examples.SalesTax2026.HolidayFacts do
  @moduledoc false
  use Writ.Facts

  facts_from %{region: region, tax_code: tax_code, purpose: purpose, cents: cents, on: day} do
    fact :region, ["TX", "MA", "OR"], region
    fact :tax_code, [:school_supplies, :ordinary_clothing, :computer, :unknown], tax_code
    fact :purpose, [:personal, :business], purpose

    # Texas exempts items under $100. Massachusetts exempts clothing to $175 and,
    # on its holiday, single items to $2,500, both amounts included.
    band :price_band,
         cents,
         [
           :under_100,
           10_000,
           :at_100_through_175,
           17_501,
           :over_175_through_2500,
           250_001,
           :over_2500
         ]

    effective_on day
  end
end

defmodule Writ.Examples.SalesTax2026.Holiday do
  @moduledoc false

  @writs ["holiday-common.md", "holiday-tx.md", "holiday-ma.md"]
  use Writ,
    facts: Writ.Examples.SalesTax2026.HolidayFacts,
    approved: [
      region: ["TX", "MA", "OR"],
      tax_code: [:school_supplies, :ordinary_clothing, :computer, :unknown],
      purpose: [:personal, :business],
      price_band: [:under_100, :at_100_through_175, :over_175_through_2500, :over_2500]
    ],
    decisions: [holiday_treatment: {:scalar, {:enum, [:ordinary, :holiday_exempt]}}]
end
