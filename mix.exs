defmodule Writ.MixProject do
  use Mix.Project

  def project do
    [
      app: :writ,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      test_ignore_filters: [&String.starts_with?(&1, "test/fixtures/")],
      deps: deps(),
      docs: docs()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp docs do
    [
      main: "Writ",
      extra_section: "Guides",
      groups_for_extras: ["2026 sales tax rules": ~r|examples/sales_tax/2026/|],
      extras: [
        {"README.md", title: "Quick start"},
        "docs/facts.md",
        "docs/policy-format.md",
        "docs/compilation.md",
        "docs/protocols.md",
        "docs/guarantees.md",
        {"examples/protocols/checkout.md", title: "Protocol example · Checkout"},
        {"examples/protocols/form_sending.md",
         filename: "form-sending", title: "Protocol example · Form sending"},
        {"examples/guarantees/billing.md",
         filename: "guarantees-billing", title: "Guarantees example · Billing"},
        {"examples/sales_tax/common.md",
         filename: "sales-tax-common", title: "Sales tax example · Shared rules"},
        {"examples/sales_tax/north.md",
         filename: "sales-tax-north", title: "Sales tax example · North rules"},
        {"examples/sales_tax/2026/jurisdiction-common.md", title: "Jurisdiction · 2026 horizon"},
        {"examples/sales_tax/2026/jurisdiction-tx.md", title: "Jurisdiction · Texas"},
        {"examples/sales_tax/2026/jurisdiction-ma.md", title: "Jurisdiction · Massachusetts"},
        {"examples/sales_tax/2026/jurisdiction-or.md", title: "Jurisdiction · Oregon"},
        {"examples/sales_tax/2026/holiday-common.md", title: "Holiday · Shared fallbacks"},
        {"examples/sales_tax/2026/holiday-tx.md", title: "Holiday · Texas"},
        {"examples/sales_tax/2026/holiday-ma.md", title: "Holiday · Massachusetts"}
      ]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      # Lynx proves things about compiled code with Lean, and needs Lean to compile.
      {:lynx, "~> 0.4.0", optional: true, runtime: false},
      # Random walks in Writ.ProtocolCase, and samples in Writ.GuaranteeCase.
      {:stream_data, "~> 1.2", optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:makeup_syntect, "~> 0.2", only: :dev, runtime: false}
    ]
  end
end
