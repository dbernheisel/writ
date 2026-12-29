defmodule Writ.StructInputTest do
  use ExUnit.Case, async: true

  defmodule Sale do
    defstruct [:region, :tax_code, :nexus, :sold_on, :buyer_email]
  end

  defmodule UndatedSale do
    defstruct [:region, :tax_code, :nexus]
  end

  @domains [
    region: ["NORTH", "SOUTH"],
    tax_code: [:general, :school_supplies, :digital],
    nexus: [:none, :unknown, :economic, :physical]
  ]
  @decisions [
    nexus_threshold_cents: {:scalar, :non_neg_integer},
    collection_treatment: {:scalar, {:enum, [:no_collection, :standard, :holiday_exempt]}}
  ]
  @files ["../examples/sales_tax/common.md", "../examples/sales_tax/north.md"]
  @sources Enum.map(@files, &{&1, File.read!(Path.expand(&1, __DIR__))})

  defmodule TaxPolicy do
    use Writ,
      facts: Sale,
      files: ["../examples/sales_tax/common.md", "../examples/sales_tax/north.md"],
      fields: [
        region: ["NORTH", "SOUTH"],
        tax_code: [:general, :school_supplies, :digital],
        nexus: [:none, :unknown, :economic, :physical]
      ],
      approved: [
        region: ["NORTH", "SOUTH"],
        tax_code: [:general, :school_supplies, :digital],
        nexus: [:none, :unknown, :economic, :physical]
      ],
      date_field: :sold_on,
      decisions: [
        nexus_threshold_cents: {:scalar, :non_neg_integer},
        collection_treatment: {:scalar, {:enum, [:no_collection, :standard, :holiday_exempt]}}
      ]
  end

  test "the same existing struct and date work for compiled and in-memory sales tax policies" do
    sale = sale()
    policy = Writ.compile!(Sale, @sources, config(:sold_on))
    assert Writ.fields!(Sale, @domains) == @domains

    assert {:ok, %{value: :holiday_exempt, evidence: [%{rule: "north-holiday-economic"}]}} =
             TaxPolicy.decide(:collection_treatment, sale)

    assert TaxPolicy.decide(:collection_treatment, sale) ==
             Writ.decide(policy, :collection_treatment, sale)

    assert TaxPolicy.decide_checked(:collection_treatment, sale) ==
             TaxPolicy.decide(:collection_treatment, sale)

    assert {:ok, %{value: 12_345_000}} = TaxPolicy.decide(:nexus_threshold_cents, sale)

    assert {:ok, %{value: :standard}} =
             TaxPolicy.decide(:collection_treatment, sale, ~D[2027-08-09])

    assert {:ok, %{value: :no_collection}} =
             TaxPolicy.decide(:collection_treatment, %{sale | nexus: :none})

    assert {:ok, %{value: :standard}} =
             TaxPolicy.decide(:collection_treatment, %{sale | tax_code: :digital})

    assert {:ok, %{status: :uncovered}} =
             TaxPolicy.decide(:nexus_threshold_cents, %{sale | region: "SOUTH"})
  end

  test "an existing struct can take its effective date from the caller" do
    facts = struct!(UndatedSale, Map.take(sale(), [:region, :tax_code, :nexus]))
    policy = Writ.compile!(UndatedSale, @sources, config(nil))
    assert Writ.decide(policy, :collection_treatment, facts) == {:error, :invalid_facts}
    date = ~D[2027-08-07]

    [{module, _binary}] =
      Code.compile_string(Writ.emit_source(policy, Writ.StructInputTest.UndatedPolicy))

    assert apply(module, :decide, [:collection_treatment, facts, date]) ==
             Writ.decide(policy, :collection_treatment, facts, date)

    refute function_exported?(module, :decide, 2)

    assert apply(module, :decide_checked, [:collection_treatment, facts, nil]) ==
             {:error, :invalid_facts}
  end

  test "invalid field selections fail before policy parsing" do
    assert_raise ArgumentError, ~r/needs an explicit finite set/, fn ->
      Writ.fields!(Sale, [:buyer_email])
    end

    assert_raise ArgumentError, ~r/no usable field/, fn ->
      Writ.fields!(Sale, jurisdiction: [:north])
    end

    assert_raise ArgumentError, ~r/no usable field/, fn ->
      Writ.compile!(Sale, @sources, config(:missing_date))
    end

    assert_raise ArgumentError, ~r/invalid finite domain/, fn ->
      Writ.fields!(Sale, region: ["north", :north])
    end
  end

  test "the runtime matcher keeps false and integer facts as literal values" do
    defmodule Meter do
      defstruct [:region, :active, :tier]
    end

    domain = [region: ["NORTH"], active: [false, true], tier: [0, 1]]

    source = """
    # NORTH

    ## included

    | Rule | Active | Tier | From | Until | Output | Evidence |
    | --- | --- | --- | --- | --- | --- | --- |
    | inactive-zero | false | 0 | * | * | false | Example |
    | inactive-one | false | 1 | * | * | true | Example |
    | active | true | * | * | * | true | Example |
    """

    policy =
      Writ.compile!(Meter, [{"meter.md", source}],
        fields: domain,
        approved: domain,
        decisions: [included: {:scalar, :boolean}]
      )

    facts = struct!(Meter, region: "NORTH", active: false, tier: 0)
    assert {:ok, %{value: false}} = Writ.decide(policy, :included, facts, ~D[2027-08-07])
  end

  defp config(date_field),
    do: [fields: @domains, approved: @domains, decisions: @decisions, date_field: date_field]

  defp sale,
    do: %Sale{
      region: "NORTH",
      tax_code: :school_supplies,
      nexus: :economic,
      sold_on: ~D[2027-08-07]
    }
end
