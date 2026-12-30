## What Writ is

Writ compiles Markdown decision tables into Elixir. A policy is a set of Markdown files (one scope per file, e.g. `# COMMON`, `# NORTH`), each with `## <decision>` headings followed by one table of rule rows. Writ checks the tables against a finite domain of fact values taken from a facts struct (a plain struct, an Ecto schema, or a `Writ.Schema` module). It then generates resolver clauses and returns `Writ.Result`s that carry the value, status, row evidence and a revision digest. The user-facing docs in `docs/` (`facts.md`, `policy-format.md`, `compilation.md`) define the intended behavior. Read them before you change semantics.

## Commands

The toolchain is pinned in `mise.toml` (Elixir 1.20.2 / OTP 29 / Lean 4.36.0). The library requires Elixir `~> 1.20`. Lynx is an optional dependency: applications that use Writ don't need it, but Writ's own first compile builds its Lean library, which takes a few minutes. Only `Writ.LynxCase` and `Writ.Law.*` use it, and without Lynx they don't exist. Keep Lean on the version that Lynx pins.

```sh
mix test --warnings-as-errors                 # full suite, as the docs prescribe
mix test test/writ_test.exs:42                # single test by line
mix format                                    # .formatter.exs covers lib, test, config
mix docs                                      # ExDoc; README is the Writ moduledoc
mix run examples/sales_tax/2026/run.exs       # run the research-backed 2026 example
```

## Architecture

**Two evaluation paths must agree.** The core of the tests checks this:
- *Draft/runtime path*: `Writ.compile/3` → `Writ.Policy.prepare!/4` returns a `%Writ.Policy{}`, and `Writ.decide/3,4` (`Policy.decide`) evaluates normalized rows in memory.
- *Release path*: `use Writ` (macro in `lib/writ.ex`) reads the files that `@writs` or `files:` names (`Writ.Source`, also for the protocol and test modules: a string is always a path, and `Writ.Sigil`'s `~WRIT` is Markdown in the code) at compile time and registers them as `@external_resource`. It calls `Policy.prepare!` and then `Code.eval_quoted(Writ.Emitter.ast(policy))`, which defines `decide/2,3`, `decide_checked/2,3`, and `revision/0` in the caller. The release path does no Markdown loading at runtime. `Writ.emit_source/2` writes the same AST out as formatted source.

**Pipeline modules** (most are `@moduledoc false` internals):
- `Writ.Schema` reflects field domains from a struct, Ecto schema or `Writ.Schema`. It also builds typespec AST and normalizes facts into enum tuples. Ecto support is optional reflection only; Ecto is not a dependency.
- `Writ.Facts` (`facts_from`, `fact`, `band`, `effective_on`) builds a facts struct from application data. `Writ.Answers` backs the `rate/1`, `fetch_rate/1` and `explain/2` functions that `Writ.Emitter` generates for each decision.
- `Writ.Contract` turns the `decisions:` option into output types (`{:scalar, type}` / `{:collect, {:enum, ...}}`) and parses `Output` cells, including the `uncovered` and `not_applicable` statuses.
- `Writ.Markdown` parses one source into rows. It enforces the raw cell count, the header order (`Rule`, the non-scope facts in declared order, `From`, `Until`, `Output`, `Evidence`), and skips fenced code blocks.
- `Writ.Policy` does validation:
  - It checks the approved snapshot against the live schema, so enum drift is a build error.
  - It splits the calendar into date bands at every From/Until boundary.
  - It enumerates every (decision × fact tuple × band) case for totality, which is where coverage gaps are caught.
  - It applies scalar precedence (a regional scope beats `common`) and raises when rules disagree within a scope. Collect decisions take the union of values instead.
  - It computes the revision digest.
- `Writ.Emitter` generates one `writ_resolve` clause per case and the `writ_band` date-guard clauses. Dates are compared as `{year, month, day}`. Each answer function has three clauses: valid facts, a facts struct that isn't valid, and any other input. Only the last two reach `Writ.Answers.check!/6` and `facts!/2`, so valid facts call nothing outside the policy module, which keeps it translatable by Lynx. The second must stay without a guard, or Elixir stops warning about wrong values in a struct.
- `Writ.ClauseCheck` is installed as `@on_definition` / `@before_compile` in the generated module. It compares the emitted resolver heads, their literal results, and the date bands with the expected set, so a mistake in the emitter fails compilation. Tests deliberately break the emitter to exercise this check.
- `Writ.Callers` backs the opt-in `:writ` Mix compiler (`Mix.Tasks.Compile.Writ`). It reads the project's `.beam` files, copies each function that leads to a policy's answer function or to a GenServer call, and reports a `case` that misses an outcome or a reply, and a message that the receiving server's protocol lacks. A policy lists its outcomes in the persisted `@writ_outcomes` attribute.
  - `protocol.topics` says which servers listen to a topic of `Phoenix.PubSub`, `Registry`, or `:pg`. A lookup gives a list with a mark for the topic's pids, and `Types.Copy` with `each?` turns `for`, `Enum.each`, and `Registry.dispatch` into a `case` on that list, because the type checker doesn't follow items any other way. The Mix compiler gives `Callers` the PubSub of each Phoenix endpoint, from the project's configuration.
  - `@configured` in `Callers` lists the callbacks that get the options a module is used with, as in `change {Announce, event: :closed}`. `Calls` finds the uses in the compiled code, and the callback is read once for each.
- `Writ.Protocol.Servers` is the other half of that compiler. `use Writ.Protocol` persists a `@writ_protocol` attribute, and each compilation reads the protocol file again, explores it with `Protocol.Explorer`, and runs `Protocol.Conformance` on the module, strictly by default. `Writ.Beams` reads the `.beam` files for both.
- A server of a dependency gets its protocol from `writ: [protocols: ...]` in `mix.exs`, or from its own `@writ_protocol` if the package has the file. `Mix.Tasks.Compile.Writ` marks its module map with `dependency?: true`. A named one is compared with `sends: :declared`, so a message that it newly sends is an error; a shipped one only serves to compare the project's calls.
- `Writ.Cache` keeps the results of both in the compiler's manifest, those of callers by function. A result is kept with each question that was asked about code, also its own (`note/1`), and is good while the answers are the same: a question is about one function wherever possible, so that an edit next to it doesn't matter. Lines in a kept result are places in a function (`Types.Copy.place/1`), since code moves; only `Calls.located/2` turns them into lines. So whatever newly reads something of another module has to note it, or a stale result can hide an error. `Writ.Calls` reads only the project and the dependencies' servers that have a protocol, since nearly all code leads to some `GenServer.call` in a dependency. It finds the functions that lead to a call of interest, and keeps each module's calls in the same way.
- `Writ.Diagnostic` is the exception for source and coverage problems. `compile/3` rescues it into `{:error, diagnostic}`. Invalid application configuration raises `ArgumentError` instead.

Generated clause count = product of enum sizes × decisions × date bands. Keep this in mind when adding fields to fixtures or examples.

**Protocols, guarantees, and what both build on:**
- `Writ.Protocol` parses a controlled-English Markdown protocol of processes, tasks and messages (`Protocol.Markdown`). `Protocol.Explorer` explores every message interleaving and reports unhandled messages, deadlocks, unbounded inboxes and similar problems as `Finding`s collected in a `Report`. `Protocol.Mermaid` renders a flowchart. See `examples/protocols/checkout.md`. The guide is `docs/protocols.md`.
- `Writ.Types` is the only thing that decides whether a value matches. It writes a question as a `case` into a copy of the code, runs Elixir's own type checker on it (`Module.Types`, `Module.ParallelChecker`: private, so tied to Elixir 1.20 and self-tested by `start!/0`), and reads the answer from its warnings: `:yes`, `:no` or `:maybe`. Don't add an analysis of patterns, guards or types next to it. If it can't tell, the answer is `:maybe`. When you change what is asked, add a case that must not be `:yes`: a check that passes too much is worse than one that complains.
- `Writ.Types.Copy` prepares those copies: it opens up functions where they're called, and turns `with`, `cond`, comparisons and structs into forms that the type checker decides on. Strings and numbers that a protocol or clause names become atoms, because the checker doesn't tell them apart. So a guard such as `is_atom` has to leave those atoms out, and a binary pattern only decides if it is `"text" <> rest`. `Protocol.Conformance` (`Writ.Protocol.check_module/4`) puts each message and state into a copy of a callback and compares what it returns with the server's transitions.
- `Writ.Process.Effects` lists what code does besides returning a value (sends, tasks, monitors, timers). It's a catalog of functions, not a judgment about types. Compile tracers can't replace any of this: they don't get arguments.
- `Writ.ProtocolCase` generates one ExUnit test per transition, and `Protocol.Runner` runs it with stand-ins and a trace session. Expectations come only from the protocol. `Protocol.Steps` lists a server's transitions for both this and `Conformance`.
- `Protocol.Walk` (`walks:` in `Writ.ProtocolCase`) takes the server along random ways with StreamData, an optional dependency. A move is only numbers, and gets its meaning from the state the server is in, so any shorter list is a walk too. The trace shows where each callback starts and with which data, which divides what the server did into steps, also those it sent itself. `Protocol.Runner` divides its trace the same way, so a step ends where the next callback starts. Passing walks print the `plan.steps` that none of them took.
- `Writ.GuaranteeCase` makes an ExUnit test of each row in a `## Guarantees` table (`docs/guarantees.md`), for modules with plain functions. `Writ.Guarantees` reads the cells into data and never runs them as code. `Guarantees.Check` runs all combinations when there are few, `Guarantees.Sample` (StreamData) random ones, and `Guarantees.Proof` (Lynx) proves simple rules about integers with one fixed recipe. The last two modules exist only with their optional dependency. What a row prints must never claim more than was done: only `Proof` may lead to "proven".
- `Writ.LynxCase` generates a Lynx law from the protocol: `Writ.Law.Server` wraps the server's callbacks, `Writ.Law.StandIn` plays the other processes from data, `Writ.Law.Check` decides what's allowed, and `Writ.Law.Trace` puts Lynx's failing run into the protocol's words. This code runs in Lean's kernel, so it can't use mutual recursion, or recursion on something it just made. Lynx 0.4.0 doesn't record sends, so the server tells each stand-in what it should have got (`:writ_expect`). What Lynx can't translate is left out one function at a time; a run that reaches it fails.

## Tests, examples, and docs

- `test/fixtures/*.md` mirror the fictional quick-start policy in `examples/sales_tax/{common,north}.md`. Keep them in sync when you change the format.
- `test/sales_tax_2026_test.exs` runs `Code.require_file`s on `examples/sales_tax/2026/sales_tax.exs`, so the example `.exs` modules are part of the test suite. Those policies carry sourced real-world rules (TX, MA, OR).
- Each kind of file has one example page in `docs/` (`sales_tax_2026.md`, `order_events.md`, `billing.md`) that explains the scenario and shows the functions. The first page of its ExDoc group has to be enough on its own. Its `iex>` lines are doctests, and `test/example_pages_test.exs` compares the code and rows that it shows with `examples/`.
- Example Markdown files are ExDoc extras listed explicitly in `mix.exs` `docs/0`. Register a new guide or example policy there.
- `lib/writ.ex` builds its moduledoc from `README.md`, so README edits change the API docs.
