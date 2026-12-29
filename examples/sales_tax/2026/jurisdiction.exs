defmodule Writ.Examples.SalesTax2026.JurisdictionFacts do
  @moduledoc false
  use Writ.Facts

  facts_from %{region: region, on: day} do
    fact :region, ["TX", "MA", "OR"], region
    effective_on day
  end
end

defmodule Writ.Examples.SalesTax2026.Jurisdiction do
  @moduledoc false

  @writs [
    "jurisdiction-common.md",
    "jurisdiction-tx.md",
    "jurisdiction-ma.md",
    "jurisdiction-or.md"
  ]
  use Writ,
    facts: Writ.Examples.SalesTax2026.JurisdictionFacts,
    approved: [region: ["TX", "MA", "OR"]],
    decisions: [
      remote_threshold_cents: {:scalar, :non_neg_integer},
      remote_measurement:
        {:scalar, {:enum, [:preceding_12_calendar_months, :prior_or_current_calendar_year]}},
      state_rate_bps: {:scalar, :non_neg_integer},
      clothing_allowance_cents: {:scalar, :non_neg_integer}
    ]
end
