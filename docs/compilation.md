# Compilation, replay, and verification

## Release and preview entry points

A module names its Markdown with the `@writs` attribute, relative to its own source file. It goes above the `use` line that reads it, so one set below is reported:

```elixir
@writs ["policy/common.md", "policy/north.md"]
use Writ, facts: Sale, approved: [...], decisions: [...]
```

Give all files of a policy in one list, because a second `@writs` replaces the first. A protocol or a guarantees table is one file, such as `@writs "checkout.md"`. The options `files:` and `file:` do the same, for a module that uses Writ twice.

A string is always the path of a file. To write the Markdown in the module itself, use `~WRIT` from `Writ.Sigil`, on its own or in the list:

```elixir
import Writ.Sigil

@writs ~WRIT"""
# Cart

## Processes
...
"""
use Writ.Protocol, process: :cart, state: :status
```

Errors point at the line in the module. A policy's revision changes with this Markdown, not with the code around it.

With `use Writ`, Mix tracks policy paths as external resources and the calling module depends on its facts schema. A release build reads Markdown, checks the schema’s enum domain against the approved snapshot, validates rules, and emits Elixir clauses. Calling `decide/2` on the release checks the facts with guards, calculates their effective-date band, and calls the generated resolver with a tuple of enum values. Successful results include the decision, status, value, evidence, and revision. There is no runtime Markdown load on this path.

With a date field on the struct the policy supports `decide/2`. Use `decide/3` to supply the effective date independently. At dynamic boundaries, the corresponding `decide_checked/2` and `decide_checked/3` return `{:error, :invalid_facts}` for an invalid struct, unsupported field value, or invalid date, and `{:error, :unknown_decision}` for an unknown decision.

## Answer functions

A compiled policy also has a function for each decision. It takes the facts struct, or the input of a [`Writ.Facts`](facts.md#building-facts-from-application-data) module, and a date when the policy has no date field.

| The decision can return | Function | Returns |
| --- | --- | --- |
| A value every time | `rate(input)` | The value |
| `uncovered` or `not_applicable` for some facts | `fetch_rate(input)` | `{:ok, value}`, `:uncovered`, or `:not_applicable` |

`explain(:rate, input)` returns the full result with its evidence and revision. Adding the first `uncovered` or `not_applicable` row replaces `rate` with `fetch_rate`, so the compiler warns about every caller that expected a value.

Elixir infers the types of these functions from the compiled policy. It warns a caller that passes a facts struct with an atom outside the approved values, or that matches on a value the policy never returns. It can't check unapproved strings or integer ranges, and it doesn't warn about a value the caller forgot to handle; [the `:writ` compiler](#checking-callers) does. Compile with `--warnings-as-errors` to make these warnings fail the build.

These functions raise `ArgumentError` on facts outside the approved values. Keep `decide_checked` for untrusted data. A policy module can define a function with a decision's name itself, which replaces the generated one. Decisions can't be named `decide`, `decide_checked`, or `explain`, and a policy can't declare both `rate` and `fetch_rate`.

## Checking callers

Add the `:writ` compiler to `mix.exs` to check that callers handle every outcome of a policy:

```elixir
def project do
  [
    compilers: Mix.compilers() ++ [:writ],
    ...
  ]
end
```

A `case` on an answer function that forgets an outcome is then a compilation error:

```text
error: lib/checkout.ex:42: SalesTaxPolicy.fetch_treatment/1 can return {:ok, :holiday_exempt} or :uncovered, but this case doesn't handle them
```

The outcomes are the ones the policy’s rows really return, so a changed row can break a caller. Elixir doesn’t recompile a caller when only the policy changes, but this compiler does check it again. It keeps its results between compilations, and checks a function again only when the function, one that it calls, a policy or a protocol has changed. `mix compile --force` checks everything.

It checks a `case` on the call itself, on a pipe that ends in it, or on a variable that holds the result. A guard that Elixir’s type checker can’t decide gets a warning. It doesn’t follow a result into another function, a data structure, or a `with`, and it doesn’t check `decide` or `explain`. Integers, strings, and lists of values aren’t listed one by one, so a clause has to match all of them.

A catch-all clause handles every outcome, including ones added later. Set `writ: [catch_all: :warn]` in the project to get a warning that names the outcomes only such a clause handles. See `mix help compile.writ`.

## Checking GenServers

The same compiler holds a GenServer to its part of a [protocol](`Writ.Protocol`). The module names the protocol file with `@writs`, relative to its own source file, and the process it implements:

```elixir
defmodule MyApp.Cart do
  use GenServer
  @writs "checkout.md"
  use Writ.Protocol, process: :cart, state: :status
  ...
end
```

Compilation fails until the module covers every transition of that process:

```text
error: lib/checkout.md:47: MyApp.Cart has no clause for declined while paying
```

A catch-all clause doesn't count for a transition that the protocol acts on. Neither does a clause whose head has a condition that the protocol doesn’t know. Set `strict: false` to get a warning for those instead; a visible gap or disagreement stays an error. What a function body does can’t always be read, and then nothing is reported: [generated tests](protocols.md#generated-tests) check it by running each transition.

When a transition calls another process, each reply needs a branch that does what the protocol says for it. Writ ties branches to replies through `case`, `with`, `if`, matches, and helper functions, also when a client function makes the call:

```text
error: lib/cart.ex:18: MyApp.Cart has no branch for checkout while open, after charge → declined
```

The compiler also explores the protocol in every order of its messages, and fails when one can deadlock, wait forever for an answer, or go wrong in another way that `Writ.Protocol.check/2` finds. The error lists the steps that lead there. The result is kept until the protocol or a policy it names changes.

The check covers which messages, replies, next states, and sends the code has. It doesn’t check the data in them. The exploration [has limits](protocols.md#what-the-exploration-leaves-out), and it takes every process to behave as the protocol says, so it proves no more than that for a process without a checked module. Elixir warns about a module that names a protocol in a project without the `:writ` compiler.

## Comparing a draft

Use the same options and relative source names to compare a draft with a compiled release. Pass the actual Markdown contents as named strings. The tuples below refer to the files and modules in the [quick start](../README.md#decide-with-a-policy).

```elixir
fields = [
  region: ["NORTH", "SOUTH"],
  tax_code: [:general, :school_supplies, :digital],
  nexus: [:none, :unknown, :economic, :physical]
]

options = [
  fields: fields,
  approved: fields,
  date_field: :sold_on,
  decisions: [
    nexus_threshold_cents: {:scalar, :non_neg_integer},
    collection_treatment: {:scalar, {:enum, [:no_collection, :standard, :holiday_exempt]}}
  ]
]

paths = ["policy/common.md", "policy/north.md"]
sources = Enum.map(paths, &{&1, File.read!(Path.join("lib", &1))})

{:ok, draft} = Writ.compile(Sale, sources, options)
{:ok, preview} = Writ.decide(draft, :collection_treatment, sale)

File.write!("sales_tax_policy_preview.ex", Writ.emit_source(draft, SalesTaxPolicyPreview))
```

The runtime evaluator applies normalized rows. The emitted module dispatches directly to literal outcomes. Each result carries a revision digest of the source bundle and its contract. For historical replay, the application must retain the matching source bundle or release artifact and capture the relevant facts, especially the effective date. Writ supplies the revision and evidence. A host application owns persistence and review workflow.

## Why a bad build fails

| Change | What checks it |
| --- | --- |
| A new or removed enum value in the facts struct | The live schema must match the approved policy snapshot. |
| A necessary row disappears | Writ requires a result for every approved tuple in every effective-date band. |
| Scalar rules disagree | Writ reports the input tuple, date, and source rows. |
| A resolver is omitted or duplicated during code generation | The compiler callback compares the emitted heads with the expected set. |
| A generated resolver returns the wrong value, status, evidence, or revision | The compiler callback compares each clause’s literal result with the policy’s result for that case. |
| The emitter omits or reorders a date guard | The compiler callback compares the emitted bounds and order with the expected partition. |
| A typed caller passes a statically known invalid literal | The compiler can infer the guard domain and flag the call. Use warnings as errors where this should block a build. |

Dates partition the calendar at every start and end boundary. Membership in each rule is constant within a band, so a representative date suffices for a coverage calculation. The number of generated resolver clauses grows with the product of enum sizes, the decision count, and the date-band count. Keep policy decisions scoped to the facts that belong together.

The typespec describes the input shape and each decision’s output type. Explicit compile-time checks enforce totality over the approved domain. Use the guarded release API for known facts and the checked boundary for dynamic data.

## Scope of the verification

Run the test suite with:

```sh
mix test --warnings-as-errors
```

The tests compare full results and evidence between the reference evaluator and emitted clauses around date changes. They compile the exported source, reject enum drift and source gaps, and deliberately remove an emitted resolver, change its result, and remove a date guard to check that compilation fails.
