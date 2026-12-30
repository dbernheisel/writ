# Facts from existing structs

A policy selects the fields it reads. Writ uses those fields to validate facts, build the complete input domain, and generate an Elixir clause for every approved combination. Other fields on the record do not participate in a decision.

## Plain Elixir structs

Use `facts: YourStruct` and give explicit finite values for its selected fields. A plain struct exposes its field names and defaults. Writ needs the values to know what coverage the policy promises. A dedicated `Writ.Schema` struct can supply those values from its declaration instead.

```elixir
Writ.fields!(Sale,
  region: ["NORTH", "SOUTH"],
  tax_code: [:general, :school_supplies, :digital],
  nexus: [:none, :unknown, :economic, :physical]
)
```

Finite inputs can be atoms, strings, integers, or booleans. Writ checks the values exactly as supplied on the struct. Markdown labels must be distinct within a field. For example, an atom `:north` and a string `"north"` cannot both be members because they produce the same label.

## Building facts from application data

`Writ.Facts` declares each fact once, with the values it can have and how to work it out. The module is the facts struct too, so the policy needs no `fields:` option.

```elixir
defmodule ItemFacts do
  use Writ.Facts

  facts_from %{item: item, buyer: buyer, on: day} do
    fact :region, ["NORTH", "SOUTH"], buyer.region
    fact :gift, :boolean, item.gift == true
    band :price_band, item.cents, [:under_100, 10_000, :from_100, 250_000, :from_2500]
    effective_on day
  end
end
```

A `band` sorts an integer into a named range. Names alternate with cut points, and each cut point is the first number of the band after it: `9_999` is `:under_100` and `10_000` is `:from_100`. Bands written this way can't leave a gap or overlap. The first and last bands have no outer limit, so reject amounts such as negative prices before this point. Convert decimals to whole units such as cents first.

`ItemFacts.new(input)` returns the struct, and each fact has a function of its own, such as `ItemFacts.price_band(input)`. Load any database rows first and pass them in. `new/1` leaves checking to the policy, which reports a value outside its domain as invalid facts.

Write `approved:` out in the policy instead of copying it from the facts module. The separate copy is what catches a changed value.

## Ecto schemas

This fictional example uses an integer-backed tax code, a string jurisdiction, and a virtual nexus assessment. Writ sees the loaded tax-code atom and the virtual field value. The underlying database representation is Ecto’s responsibility. [Ecto.Enum documentation](https://hexdocs.pm/ecto/Ecto.Enum.html)

```elixir
defmodule TaxQuote do
  use Ecto.Schema

  schema "tax_quotes" do
    field :region, :string
    field :tax_code, Ecto.Enum, values: [general: 1, school_supplies: 2, digital: 3]
    field :nexus, Ecto.Enum, values: [:none, :unknown, :economic, :physical], virtual: true
    field :effective_on, :date
  end
end
```

Inspect all reflected scalar enum and boolean domains with `Writ.fields!(TaxQuote)`. In a policy, use `fields:` to set the selected fields and their order. Pick Ecto enums and booleans by name. Specify any other finite domain explicitly, such as the jurisdiction strings below.

```elixir
defmodule SalesTaxPolicy do
  @writs ["policy/common.md", "policy/north.md"]
  use Writ,
    facts: TaxQuote,
    fields: [{:region, ["NORTH", "SOUTH"]}, :tax_code, :nexus],
    date_field: :effective_on,
    approved: [
      region: ["NORTH", "SOUTH"],
      tax_code: [:general, :school_supplies, :digital],
      nexus: [:none, :unknown, :economic, :physical]
    ],
    decisions: [
      nexus_threshold_cents: {:scalar, :non_neg_integer},
      collection_treatment: {:scalar, {:enum, [:no_collection, :standard, :holiday_exempt]}}
    ]
end
```

The sales-tax example includes [shared rules](https://github.com/dbernheisel/writ/blob/main/examples/sales_tax/common.md) and [North rules](https://github.com/dbernheisel/writ/blob/main/examples/sales_tax/north.md). The reflected Ecto values and the independent `approved:` snapshot must agree. Adding a value to `TaxQuote.tax_code` triggers a release recompile and rejects the old snapshot. The application can load or cast the schema in its normal flow and supply the resulting struct. Writ performs no database queries.

Array-valued Ecto enums represent multiple simultaneous values. The finite matcher reads scalar facts. If a workflow depends on membership in an array, derive a boolean or enum fact in application code and select that field.

## Effective date

- A struct with an `:as_of` field can use that field by default.
- Use `date_field: :sold_on` or any existing field holding an ISO `Date` for a two-argument compiled call.
- A struct with no date field can be evaluated with `SalesTaxPolicy.decide(decision, quote, date)`. Use `date_field: nil` to require an explicit date even if an `:as_of` field exists.
- Supplying an explicit date also works when a date field is configured. This is useful for draft comparisons and replay.

## Sales-tax boundary

The sample codes, thresholds, and holiday dates are fictional. The `nexus_threshold_cents` decision supplies a configured threshold, and a host application owns the assessment of nexus from its chosen receipts and periods. After it supplies the resulting nexus status, Writ’s `collection_treatment` decision can distinguish these cases.

| Facts | Sample outcome |
| --- | --- |
| North, school supplies, economic nexus, August 7, 2027 | Holiday exemption |
| Same sale on August 9 | Standard treatment |
| North, digital goods during the holiday | Standard treatment |
| No nexus, any tax code | No collection in the sample policy |
| Unknown nexus | An explicit uncovered result for review |

Money calculation, filing obligations, and maintaining source rules belong in the consuming application.
