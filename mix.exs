defmodule Writ.MixProject do
  use Mix.Project

  @source_url "https://github.com/dbernheisel/writ"
  @version "0.1.0"

  def project do
    [
      app: :writ,
      version: @version,
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      test_ignore_filters: [&String.starts_with?(&1, "test/fixtures/")],
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: docs()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp description,
    do: "Checks Elixir code against business rules and process protocols written in Markdown"

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url, "Changelog" => @source_url <> "/blob/main/CHANGELOG.md"},
      files: ~w(lib docs examples .formatter.exs mix.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    [
      main: "Writ",
      source_ref: "v#{@version}",
      extra_section: "Guides",
      before_closing_body_tag: &before_closing_body_tag/1,
      groups_for_extras: [
        "Decision table example": ~r{docs/sales_tax_2026|examples/sales_tax/2026/},
        "Protocol example": ~r{docs/order_events|examples/protocols/},
        "Guarantee example": ~r{docs/billing|examples/guarantees/}
      ],
      extras: [
        {"README.md", title: "Quick start"},
        "docs/how_it_works.md",
        "docs/facts.md",
        "docs/policy-format.md",
        "docs/compilation.md",
        "docs/protocols.md",
        "docs/guarantees.md",
        {"docs/sales_tax_2026.md",
         filename: "sales-tax-in-three-states", title: "Sales tax in three states"},
        {"examples/sales_tax/2026/holiday-common.md", title: "Rules · Holiday, all states"},
        {"examples/sales_tax/2026/holiday-tx.md", title: "Rules · Holiday, Texas"},
        {"examples/sales_tax/2026/holiday-ma.md", title: "Rules · Holiday, Massachusetts"},
        {"examples/sales_tax/2026/jurisdiction-common.md",
         title: "Rules · Jurisdiction, all states"},
        {"examples/sales_tax/2026/jurisdiction-tx.md", title: "Rules · Jurisdiction, Texas"},
        {"examples/sales_tax/2026/jurisdiction-ma.md",
         title: "Rules · Jurisdiction, Massachusetts"},
        {"examples/sales_tax/2026/jurisdiction-or.md", title: "Rules · Jurisdiction, Oregon"},
        {"docs/order_events.md", title: "A new event on a PubSub topic"},
        {"examples/protocols/packing.md", title: "Protocol · Packing"},
        {"examples/protocols/revenue.md", title: "Protocol · Revenue"},
        {"docs/billing.md", filename: "a-billing-module", title: "The rules of a billing module"},
        {"examples/guarantees/billing.md",
         filename: "guarantees-billing", title: "Guarantees · Billing"},
        "CHANGELOG.md": [title: "Changelog"],
        LICENSE: [title: "License"]
      ]
    ]
  end

  # Draws the Mermaid diagrams of the guides with Pele, in ExDoc's colors.
  defp before_closing_body_tag(:html) do
    """
    <style>
      .pele {
        --pele-bg: var(--background);
        --pele-fg: var(--textBody);
        --pele-muted: var(--textBody);
        --pele-line: var(--gray400);
        --pele-surface: var(--codeBackground);
        --pele-surface-alt: var(--codeBackground);
        --pele-border: var(--gray400);
        --pele-accent: var(--main);
        --pele-font: var(--sansFontFamily);
      }
      .diagram { margin: 1.5em 0; }
    </style>
    <script defer src="https://cdn.jsdelivr.net/npm/pele@1.13.0/dist/pele.global.js"
      integrity="sha384-vDPV1LDXGIwjU5/gMUtHbn/WAmwRmOgkQpiq+Rm4d/BPTsdfpIUpvi2xVET6z85W"
      crossorigin="anonymous"></script>
    <script>
      window.addEventListener("exdoc:loaded", () => {
        for (const code of document.querySelectorAll("pre code.mermaid")) {
          const source = code.closest("pre");
          const diagram = document.createElement("div");
          diagram.className = "diagram";
          source.after(diagram);
          source.hidden = true;
          pele.mount(diagram, code.textContent, {
            onError: () => { diagram.remove(); source.hidden = false; }
          });
        }
      });
    </script>
    """
  end

  defp before_closing_body_tag(_), do: ""

  defp deps do
    [
      # Both are for tests. Projects that use Writ list them with `only: :test`, and only if they
      # want what they add. Lynx proves things about compiled code, and needs Lean to compile.
      {:lynx, "~> 0.4.0", optional: true, runtime: false},
      # Random walks in Writ.ProtocolCase, and samples in Writ.GuaranteeCase.
      {:stream_data, "~> 1.2", optional: true},
      # What the example in docs/order_events.md broadcasts with.
      {:phoenix_pubsub, "~> 2.1", only: :test},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:makeup_syntect, "~> 0.2", only: :dev, runtime: false}
    ]
  end
end
