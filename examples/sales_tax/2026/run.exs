Code.require_file("sales_tax.exs", __DIR__)

alias Writ.Examples.SalesTax2026, as: SalesTax
alias Writ.Examples.SalesTax2026.{Holiday, HolidayFacts}

# The policy's own functions answer from the same input the facts are built from.
item = %{
  region: "TX",
  tax_code: :school_supplies,
  purpose: :personal,
  cents: 9_999,
  on: ~D[2026-08-08]
}

IO.inspect(HolidayFacts.price_band(item), label: "Price band")
IO.inspect(Holiday.fetch_holiday_treatment(item), label: "Holiday treatment")
IO.inspect(Holiday.explain(:holiday_treatment, item).evidence, label: "Because of")

for {label, result} <- [
      {"Texas rolling revenue above the threshold",
       SalesTax.screen_nexus("TX", ~D[2026-08-08], %{
         preceding_12_calendar_months_cents: 50_000_001
       })},
      {"Texas school supplies at $99.99 on August 8",
       SalesTax.quote_line("TX", :school_supplies, :personal, 9_999, ~D[2026-08-08], :collect)},
      {"Texas school supplies at exactly $100 on August 8",
       SalesTax.quote_line("TX", :school_supplies, :personal, 10_000, ~D[2026-08-08], :collect)},
      {"Massachusetts computer at $2,500 on August 9",
       SalesTax.quote_line("MA", :computer, :personal, 250_000, ~D[2026-08-09], :collect)},
      {"Massachusetts $200 clothing item on August 10",
       SalesTax.quote_line("MA", :ordinary_clothing, :personal, 20_000, ~D[2026-08-10], :collect)},
      {"Oregon computer",
       SalesTax.quote_line("OR", :computer, :personal, 60_000, ~D[2026-08-08], :collect)}
    ] do
  IO.inspect(result, label: label, pretty: true, limit: :infinity)
end
