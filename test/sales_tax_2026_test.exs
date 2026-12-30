Code.require_file("../examples/sales_tax/2026/sales_tax.exs", __DIR__)

defmodule Writ.SalesTax2026Test do
  use ExUnit.Case, async: true

  alias Writ.Examples.SalesTax2026, as: Tax

  doctest_file("docs/sales_tax_2026.md")

  @august ~D[2026-08-08]

  test "Texas uses rolling receipts and exposes the exact safe-harbor boundary" do
    for {cents, expected} <- [
          {49_999_999, :below_threshold},
          {50_000_000, :review_threshold_boundary},
          {50_000_001, :threshold_exceeded}
        ] do
      assert {:ok, %{outcome: ^expected, measurement: %{value: :preceding_12_calendar_months}}} =
               Tax.screen_nexus("TX", @august, %{preceding_12_calendar_months_cents: cents})
    end
  end

  test "Massachusetts checks both calendar years and keeps its greater-than threshold" do
    assert {:ok, %{outcome: :threshold_not_exceeded}} =
             Tax.screen_nexus("MA", @august, %{
               prior_calendar_year_cents: 10_000_000,
               current_calendar_year_cents: 0
             })

    assert {:ok, %{outcome: :threshold_exceeded}} =
             Tax.screen_nexus("MA", @august, %{current_calendar_year_cents: 10_000_001})

    assert {:ok, %{outcome: :threshold_exceeded}} =
             Tax.screen_nexus("MA", @august, %{
               prior_calendar_year_cents: 10_000_001,
               current_calendar_year_cents: 0
             })

    assert {:ok, %{outcome: :missing_history}} =
             Tax.screen_nexus("MA", @august, %{current_calendar_year_cents: 500})
  end

  test "Texas excludes $100 exactly and computer hardware from the selected school-supply holiday" do
    assert {:ok, %{treatment: :holiday_exempt, state_tax_cents: 0, evidence: trace}} =
             Tax.quote_line("TX", :school_supplies, :personal, 9_999, @august, :collect)

    assert [%{rule: "tx-school_supplies-under-100", reference: "taxjar-holidays-2026-texas"}] =
             trace.holiday.evidence

    assert {:ok, %{treatment: :standard, state_tax_cents: 625}} =
             Tax.quote_line("TX", :school_supplies, :personal, 10_000, @august, :collect)

    assert {:ok, %{treatment: :standard}} =
             Tax.quote_line("TX", :computer, :personal, 9_999, @august, :collect)

    assert {:ok, %{treatment: :standard}} =
             Tax.quote_line("TX", :school_supplies, :personal, 9_999, ~D[2026-08-10], :collect)
  end

  test "Massachusetts includes $2,500 but requires personal use and preserves the clothing allowance" do
    assert {:ok, %{treatment: :holiday_exempt, state_tax_cents: 0}} =
             Tax.quote_line("MA", :computer, :personal, 250_000, ~D[2026-08-09], :collect)

    assert {:ok, %{treatment: :standard, taxable_cents: 250_001}} =
             Tax.quote_line("MA", :computer, :personal, 250_001, @august, :collect)

    assert {:ok, %{treatment: :standard, state_tax_cents: 15_625}} =
             Tax.quote_line("MA", :computer, :business, 250_000, @august, :collect)

    assert {:ok,
            %{treatment: :partial_clothing_exemption, taxable_cents: 2_500, state_tax_cents: 156}} =
             Tax.quote_line("MA", :ordinary_clothing, :personal, 20_000, ~D[2026-08-10], :collect)

    assert {:ok, %{treatment: :partial_clothing_exemption, taxable_cents: 232_501}} =
             Tax.quote_line("MA", :ordinary_clothing, :personal, 250_001, @august, :collect)
  end

  test "collection responsibility, missing policy, and no general sales tax stay distinct" do
    assert {:ok, %{outcome: :no_general_sales_tax}} = Tax.screen_nexus("OR", @august, %{})

    assert {:ok, %{treatment: :no_general_sales_tax, taxable_cents: 0}} =
             Tax.quote_line("OR", :computer, :personal, 20_000, @august, :collect)

    assert {:ok, %{treatment: :standard, taxable_cents: 20_000, state_tax_cents: 0}} =
             Tax.quote_line("TX", :computer, :personal, 20_000, @august, :marketplace_collects)

    assert {:ok, %{treatment: :review, state_tax_cents: nil}} =
             Tax.quote_line("TX", :unknown, :personal, 20_000, @august, :collect)

    assert {:ok, %{treatment: :review, state_tax_cents: nil}} =
             Tax.quote_line("MA", :computer, :personal, 20_000, ~D[2027-08-08], :collect)
  end
end
