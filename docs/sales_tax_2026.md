# Sales tax in three states

This example decides how to tax a sale in Texas, Massachusetts, or Oregon in 2026. It has what makes such rules hard: they differ by state, by product, by price, and by day, and some questions have no answer that a program should give.

This page is all you need to follow it. The other pages of this section are the rule files that it uses, for when you want to look up a row.

> #### Not tax advice {: .warning}
>
> The rules are a teaching example for a few products and days of 2026. They leave out local rates, and they may be wrong for your sale.

## The scenario

A shop sells school supplies, clothing, and computers to other states. For each sale, it has two questions:

1. **Does the shop have to collect tax there?** A seller from another state has to once its sales there pass a threshold. Each state sets its own amount, and its own way to count.
2. **How much is the tax on this item?** Texas and Massachusetts have a tax holiday in August, when some items are exempt. Massachusetts also never taxes the first $175 of a piece of clothing. Oregon has no general sales tax.

| | Texas | Massachusetts | Oregon |
| --- | --- | --- | --- |
| Threshold | $500,000 | $100,000 | none |
| Counted over | the last 12 calendar months | this or the last calendar year | |
| State rate | 6.25% | 6.25% | none |
| Tax holiday | August 7 to 9 | August 8 and 9 | none |
| Exempt then | school supplies and clothing under $100 | personal items up to $2,500 | |

## The rules

There are two policies, because the questions depend on different facts:

- `Jurisdiction` depends on the state and the day. It has the threshold, how to count, the rate, and the clothing allowance.
- `Holiday` depends on the state, the day, the product, the purpose, and the price.

Each has a file with common rules, and one for each state that differs. This is the whole holiday file for Texas:

```markdown
# TX

## holiday_treatment

| Rule | Tax Code | Purpose | Price Band | From | Until | Output | Evidence |
| --- | --- | --- | --- | --- | --- | --- | --- |
| tx-school_supplies-under-100 | school_supplies | * | under_100 | 2026-08-07 | 2026-08-10 | holiday_exempt | taxjar-holidays-2026-texas |
| tx-ordinary_clothing-under-100 | ordinary_clothing | * | under_100 | 2026-08-07 | 2026-08-10 | holiday_exempt | taxjar-holidays-2026-texas |
```

`Until` is the first day on which a rule no longer applies, so this holiday ends with August 9. For any other sale in Texas, the common file answers, such as with this row:

```markdown
| ordinary-computer | computer | * | * | 2026-01-01 | 2027-01-01 | ordinary | example-catalog-scope |
```

A price is a number, and a table can't list them all. So `HolidayFacts` says which prices the rules tell apart. The number between two names is the first price, in cents, of the second one:

```elixir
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
```

That makes 96 combinations of state, product, purpose, and price for each period of the year. If one had no rule, or two that disagree, the policy wouldn't compile.

## Ask a policy

Each decision is a function. It takes the sale as the shop has it, and `HolidayFacts` turns it into facts:

```elixir
iex> alias Writ.Examples.SalesTax2026.Holiday
iex> notebook = %{region: "TX", tax_code: :school_supplies, purpose: :personal, cents: 9_999, on: ~D[2026-08-08]}
iex> Holiday.fetch_holiday_treatment(notebook)
{:ok, :holiday_exempt}
iex> Holiday.fetch_holiday_treatment(%{notebook | cents: 10_000})
{:ok, :ordinary}
iex> Holiday.fetch_holiday_treatment(%{notebook | on: ~D[2026-08-10]})
{:ok, :ordinary}
```

`explain/2` also says which row decided, for an audit or a support question:

```elixir
iex> alias Writ.Examples.SalesTax2026.Holiday
iex> notebook = %{region: "TX", tax_code: :school_supplies, purpose: :personal, cents: 9_999, on: ~D[2026-08-08]}
iex> [row] = Holiday.explain(:holiday_treatment, notebook).evidence
iex> {row.rule, row.reference, row.source, row.line}
{"tx-school_supplies-under-100", "taxjar-holidays-2026-texas", "holiday-tx.md", 7}
```

### When there's no answer

The rules cover 2026 and three kinds of products. The common file says so with `uncovered`, which means that a person has to decide. The function is called `fetch_` because of that:

```elixir
iex> alias Writ.Examples.SalesTax2026.Holiday
iex> gift = %{region: "TX", tax_code: :unknown, purpose: :personal, cents: 9_999, on: ~D[2026-08-08]}
iex> Holiday.fetch_holiday_treatment(gift)
:uncovered
iex> Holiday.fetch_holiday_treatment(%{gift | tax_code: :computer, on: ~D[2027-08-08]})
:uncovered
```

Oregon's rate is `not_applicable` instead. That's an answer: there's no such tax.

## Tax a sale

The policies only decide. Plain Elixir does the math with their answers, in `Writ.Examples.SalesTax2026`. `quote_line/6` asks both policies about one item:

```elixir
iex> alias Writ.Examples.SalesTax2026, as: SalesTax
iex> tax = fn region, product, cents, day ->
...>   {:ok, quote} = SalesTax.quote_line(region, product, :personal, cents, day, :collect)
...>   {quote.treatment, quote.taxable_cents, quote.state_tax_cents}
...> end
iex> tax.("TX", :school_supplies, 9_999, ~D[2026-08-08])
{:holiday_exempt, 0, 0}
iex> tax.("TX", :school_supplies, 10_000, ~D[2026-08-08])
{:standard, 10_000, 625}
iex> tax.("MA", :computer, 250_000, ~D[2026-08-09])
{:holiday_exempt, 0, 0}
iex> tax.("MA", :ordinary_clothing, 20_000, ~D[2026-08-10])
{:partial_clothing_exemption, 2_500, 156}
iex> tax.("OR", :computer, 60_000, ~D[2026-08-08])
{:no_general_sales_tax, 0, 0}
iex> tax.("TX", :unknown, 9_999, ~D[2026-08-08])
{:review, nil, nil}
```

The $200 coat in Massachusetts was sold the day after the holiday, so only what it costs over $175 is taxed.

The result also has the evidence of all three decisions, so the shop can store why it charged what it did.

## Does the shop have to collect?

`screen_nexus/3` asks for the threshold and for how to count, and compares the shop's sales with them:

```elixir
iex> alias Writ.Examples.SalesTax2026, as: SalesTax
iex> screen = fn region, sales ->
...>   {:ok, result} = SalesTax.screen_nexus(region, ~D[2026-08-08], sales)
...>   result.outcome
...> end
iex> screen.("TX", %{preceding_12_calendar_months_cents: 50_000_001})
:threshold_exceeded
iex> screen.("TX", %{preceding_12_calendar_months_cents: 50_000_000})
:review_threshold_boundary
iex> screen.("MA", %{prior_calendar_year_cents: 0, current_calendar_year_cents: 9_000_000})
:threshold_not_exceeded
iex> screen.("MA", %{current_calendar_year_cents: 9_000_000})
:missing_history
iex> screen.("OR", %{})
:no_general_sales_tax
```

## Change a rule

When Texas announces its next holiday, add a row with the new dates to `holiday-tx.md`, and extend the common rules to that year. No Elixir changes, and the project only compiles again once every combination has one answer.

## Run it

The code is in [`examples/sales_tax/2026`](https://github.com/dbernheisel/writ/tree/main/examples/sales_tax/2026). In a checkout of Writ, this prints the full results:

```sh
mix run examples/sales_tax/2026/run.exs
```
