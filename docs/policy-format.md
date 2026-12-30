# Policy format

## Facts and decisions

A policy declares a finite domain over the selected fields of a dedicated or existing facts struct. See [facts from existing structs](facts.md) for domain collection, Ecto reflection, and effective dates.

A release also declares its approved values. The independent snapshot forces a review when an authoritative schema adds, removes, or renames a value. Every tuple in the selected Cartesian product needs an outcome. Represent a deliberate gap with a traced `uncovered` row.

Declare the result type for each Markdown decision heading.

```elixir
[
  nexus_threshold_cents: {:scalar, :non_neg_integer},
  collection_treatment: {:scalar, {:enum, [:no_collection, :standard, :holiday_exempt]}},
  receipt_channels: {:collect, {:enum, [:email, :paper, :portal]}},
  receipt_required: {:scalar, :boolean}
]
```

A scalar yields a single value. A collected decision yields a list of distinct enum values sorted by atom order. Any decision can return explicit `uncovered` or `not_applicable`. These outcomes carry row evidence and a `nil` value. A decided value of `0` or `false` stays a normal result.

## File and row structure

Start a file with a scope heading such as `# NORTH` or `# COMMON`. The default scope axis is `:region`. Configure `scope: :jurisdiction` to select another declared field. Scope names are case-insensitive and `common` is reserved for shared rules. A file has one scope, and a second `# ` heading is an error. So is a line right after a table that doesn't start with `|`, since it could be a row that lost it.

A heading such as `## collection_treatment` introduces one contiguous table. Several decision headings can share a file. Fenced code blocks are skipped so a prose example does not add executable rows.

Start with `Rule`, then include the non-scope facts in their declared order. Follow them with `From`, `Until`, `Output`, and `Evidence`. Header matching ignores case and treats spaces as underscores. Use a Markdown separator row and leading and trailing pipes. Rule IDs are unique across the revision.

- A fact cell contains the value’s literal label, such as `school_supplies`, `NORTH`, `7`, or `false`. `*` matches any approved value.
- `From` is inclusive and `Until` is exclusive. Use ISO dates or `*` for an open endpoint.
- `Output` contains one value of the decision’s declared type, `uncovered`, or `not_applicable`.
- Evidence names a reference such as a source document or policy section. Keep literal pipes out of cells.

Writ checks the raw row width. A shortened or extra cell is a build error even if a Markdown renderer can display the row. [GitHub Flavored Markdown table rules](https://github.github.com/gfm/#tables-extension-)

## Scalar precedence and conflicts

Regional scalar matches take precedence over the common fallback. Agreeing matches in the active scope retain all supporting rows. Disagreeing matches within a scope fail compilation with the location of each source row and a witness. This includes common rules whose conflict happens to be hidden by a regional result.

The fictional North holiday below takes precedence over the standard treatment for the matching dates, code, and nexus status. The common result supplies standard treatment outside the holiday.

```markdown
# NORTH

## collection_treatment

| Rule | Tax Code | Nexus | From | Until | Output | Evidence |
| --- | --- | --- | --- | --- | --- | --- |
| north-holiday-economic | school_supplies | economic | 2027-08-06 | 2027-08-09 | holiday_exempt | fictional North school supplies holiday |
```

## Collected obligations

Collected decisions combine common and regional values. For example, the common file could supply an email receipt and the regional file could supply a portal receipt. Repeated channels appear once in the result and all supporting source rows stay visible.

```markdown
# COMMON

## receipt_channels

| Rule | Tax Code | Nexus | From | Until | Output | Evidence |
| --- | --- | --- | --- | --- | --- | --- |
| email-receipt | * | economic | * | * | email | example receipts procedure |
```

A collected result cannot simultaneously be an explicit gap and contain a channel. Scope and date the gap row so it applies only where intended. The host application supplies facts and applies results to its workflows.
