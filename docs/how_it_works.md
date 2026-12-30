# How it works

Writ reads rules from Markdown, and compares your compiled code with them. This page explains how, for when you want to know what an error is based on, or how far to trust that there is none.

## The big picture

There are three kinds of Markdown files, and three moments at which Writ does something with them:

```mermaid
flowchart LR
  policy["Policy: decision tables"] --> build["While a module compiles"]
  protocol["Protocol: processes and messages"] --> after["After all modules compiled"]
  build --> after
  code["Your modules"] --> after
  protocol --> tests["In mix test"]
  guarantees["Guarantees: rules of functions"] --> tests
  code --> tests
```

- **While a module compiles**, `use Writ` turns a policy into functions.
- **After all modules compiled**, the `:writ` compiler compares the project's code with the policies and protocols.
- **In `mix test`**, Writ runs the code, for what can't be seen by reading it.

Nothing of this is left when your application runs, except the functions that a policy became. They don't read any Markdown.

## A policy becomes functions

```mermaid
flowchart TD
  tables["Tables in Markdown"] --> rows["Rows, each cell checked against the allowed values"]
  rows --> periods["Periods: the calendar, cut at every From and Until"]
  periods --> cases["Every combination of values, in every period"]
  cases --> none{"No row, or two that disagree?"}
  none -- yes --> error["Compile error, with the combination"]
  none -- no --> clauses["One function clause for each combination"]
```

A policy only works with facts that have a fixed list of values, such as a region or a kind of product. That's what makes the check complete: Writ goes through every combination, and nothing is estimated. Between two dates in the table nothing changes, so one day of each period stands for all of them.

The number of combinations is all values multiplied, so it grows fast. Keep the facts of a policy to those that belong together.

The functions are generated, so a mistake in Writ's generator would be a mistake in your application. That's why the finished module is compared once more with the result for each combination.

## A protocol is explored

A protocol says what each process does with each message. Writ plays it like a board game: from the start, it makes every move that is possible, and from each position again, until there are no new ones. A move is a process that sends something, a message that arrives, or a task that ends or crashes.

```mermaid
flowchart LR
  start(["start"]) --> a["order waits for the gateway"]
  a --> b["charged arrives"]
  a --> c["rejected arrives"]
  b --> done(["finished"])
  c --> stuck["no rule for it: error"]
```

Messages from one process to another keep their order, as on the BEAM. All others can overtake each other, and Writ tries each way. A position in which nobody can move, or a message that no row takes, becomes an error with the moves that led there.

This is about the protocol as it's written. That your code follows it is the next step.

## The code is compared with it

Elixir's compiler already has a type checker. Writ has none of its own, and puts its questions to that one.

Take the [order events](order_events.md) example. Can `Packing` handle a cancelled order? Before the fix, it had clauses for two messages. Writ copies them into a `case`, with the message in question on top, and `unknown()` for data that isn't known:

```elixir
case {:cancelled, unknown(), unknown()} do
  {:placed, _id, _cents} -> :first_clause
  {:shipped, _id} -> :second_clause
end
```

This copy never runs. Elixir's type checker reads it, and says what it would say about your own code:

```text
warning: the following clause will never match:

    {:placed, _id, _cents} ->
```

It says the same about the second clause, so nothing takes the message, and Writ reports that. There are three answers:

| The type checker says | So the message | Writ |
| --- | --- | --- |
| no clause can ever match | isn't handled | reports an error |
| the clauses take every such value | is handled | goes on |
| neither | can't be told | warns, or reports an error in strict mode, where it matters for the protocol |

The same question works in the other direction, for what the project sends:

```mermaid
sequenceDiagram
  participant W as Writ
  participant C as Your code
  participant T as Elixir's type checker
  W->>C: Who calls PubSub.broadcast?
  C-->>W: Orders.cancel/2, through broadcast/1
  W->>T: Which topic, and which message?
  T-->>W: "orders" and {:cancelled, term(), term()}
  W->>T: Is that one of Packing's messages?
  T-->>W: It never matches
  W->>W: Error at the line in Orders.cancel/2
```

To get there, Writ puts the body of a function where it's called. So it sees that `cancel/2` broadcasts, although the call is in a private function that `place/2` uses too.

### What it can't see

- **Data.** The checker knows that something is an integer, not which one. Whether you add or subtract is a question for tests.
- **Messages that come from elsewhere**, such as one read from a database or built by a library. Writ goes on without an error. With `calls: :all`, a call, a cast, or a send to a name that it can't prove is one.
- **Calls in disguise**, such as `apply(GenServer, :call, args)` or `:timer.send_interval`, and a `send` to a pid that could be any process.
- **Processes that no protocol names.** Writ only knows the system that the files describe.

## Only what changed is checked again

Writ keeps the result for each function, with everything that it looked at to get there: the functions that were called, the types of others, the protocol. After an edit, it only reads those functions again for which one of these changed. Code that only moved to another line keeps its result.

```mermaid
flowchart LR
  edit["You edit a function"] --> q{"Did anything change that a result is based on?"}
  q -- no --> keep["Keep the result"]
  q -- yes --> again["Read this function again"]
```

## Tests come from the same files

Reading the code can't show everything, so the test modules run it. What they expect comes from the Markdown, not from the code. Otherwise a mistake in the code would also be in its test.

| Module | What it does |
| --- | --- |
| `Writ.ProtocolCase` | Starts your server, plays the other processes, and makes a test for each row. With `walks:`, it also sends random series of messages. |
| `Writ.GuaranteeCase` | Runs a function for all cases if there are few, proves the rule if it's simple, and samples otherwise. It prints which one it was. |
| `Writ.LynxCase` | Has Lean go through all runs of a server for the data you give, up to a number of turns for each client. |

The last two use [Lynx](https://hexdocs.pm/lynx) for proofs. It translates compiled Elixir to Lean, a language for mathematical proofs, whose small core checks every step. You write no Lean, and don't need to read any.

## What you trust

When Writ reports nothing, you rely on this:

1. **The Markdown says what you want.** Writ can't know that a rule is wrong, only that the code doesn't follow it.
2. **Elixir's type checker is right.** It has no public interface yet, so Writ works with Elixir 1.20 only. It asks a few questions with known answers first, and stops if one is different.
3. **Writ itself**, in how it copies code and asks.
4. **For proofs, also Lynx's translation, Lean, and the loop that Writ puts in place of the GenServer's.**

[What is certain](../README.md#what-is-certain) in the quick start says for each check how far it goes.
