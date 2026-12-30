# Writ

Writ checks your Elixir code against business rules written in Markdown, when the project compiles and in its tests. It covers three kinds:

- A **policy** is a set of decision tables: which facts lead to which answer. Writ checks that every combination has exactly one answer, and generates the functions that give it.
- A **protocol** says which processes a system has, what they send each other, and what each does next. Writ explores it for deadlocks and for messages that nothing handles, checks your GenServers against it, and generates their tests.
- A **guarantee** is a sentence about a function that has to be true for every argument. Writ runs every case, proves it, or samples it, and says which.

## Install

Writ requires Elixir 1.20. It isn't on Hex yet, so add it from GitHub:

```elixir
def deps do
  [
    {:writ, github: "dbernheisel/writ"},

    # Optional, and only for tests
    {:stream_data, "~> 1.2", only: :test},
    {:lynx, "~> 0.4.0", only: :test, runtime: false}
  ]
end
```

Writ itself has no required dependencies. Everything that runs when your project compiles works without the two optional ones, which add to your tests:

- [StreamData](https://hexdocs.pm/stream_data) makes random data for `walks:` and for guarantees with too many cases to run them all.
- [Lynx](https://hexdocs.pm/lynx) is for proofs. It needs [Lean](https://lean-lang.org), and its first compile takes a few minutes.

Writ reads the enums of your Ecto schemas if your application has Ecto.

The example below is an order in a shop. A policy decides how it is taxed, and a protocol describes how it is paid.

## Decide with a policy

The fictional sales-tax example shows how the same sale can receive standard treatment or qualify for a tax holiday on a particular date. Copy [common.md](https://github.com/dbernheisel/writ/blob/main/examples/sales_tax/common.md) and [north.md](https://github.com/dbernheisel/writ/blob/main/examples/sales_tax/north.md) to `lib/policy` in the consuming application. A rule is a row, and rows in a region's file win over the common ones:

```markdown
| Rule | Tax Code | Nexus | From | Until | Output | Evidence |
| --- | --- | --- | --- | --- | --- | --- |
| north-holiday-economic | school_supplies | economic | 2027-08-06 | 2027-08-09 | holiday_exempt | fictional North school supplies holiday |
```

Put these modules in `lib/sales_tax_policy.ex`.

```elixir
defmodule Sale do
  defstruct [:region, :tax_code, :nexus, :sold_on, :seller_id]
end

defmodule SalesTaxPolicy do
  @fields [
    region: ["NORTH", "SOUTH"],
    tax_code: [:general, :school_supplies, :digital],
    nexus: [:none, :unknown, :economic, :physical]
  ]

  @writs ["policy/common.md", "policy/north.md"]
  use Writ,
    facts: Sale,
    fields: @fields,
    date_field: :sold_on,
    approved: @fields,
    decisions: [
      nexus_threshold_cents: {:scalar, :non_neg_integer},
      collection_treatment: {:scalar, {:enum, [:no_collection, :standard, :holiday_exempt]}}
    ]
end
```

`approved:` is what the rules were written for. A plain struct has no list of its own to compare it with. With an [Ecto schema](docs/facts.md), leave out `fields:` and write out `approved:`, and a value that someone adds to an enum stops the compilation until a rule covers it.

Each decision becomes a function with a typed result. This one is named `fetch_` because some of its rows are `uncovered`, which means that a person has to decide:

```elixir
sale = %Sale{
  region: "NORTH",
  tax_code: :school_supplies,
  nexus: :economic,
  sold_on: ~D[2027-08-07]
}

SalesTaxPolicy.fetch_collection_treatment(sale)
# {:ok, :holiday_exempt}

SalesTaxPolicy.fetch_collection_treatment(%{sale | sold_on: ~D[2027-08-09]})
# {:ok, :standard}

SalesTaxPolicy.fetch_collection_treatment(%{sale | nexus: :unknown})
# :uncovered

result = SalesTaxPolicy.explain(:collection_treatment, sale)
Enum.map(result.evidence, & &1.rule)
# ["north-holiday-economic"]
```

Use `decide_checked/2` or `decide_checked/3` for facts received at runtime. For a draft, call `Writ.compile/3` with named Markdown strings and evaluate the returned policy with `Writ.decide/3` or `Writ.decide/4`.

## Check the callers

Add the `:writ` compiler in `mix.exs`:

```elixir
def project do
  [
    app: :shop,
    version: "0.1.0",
    compilers: Mix.compilers() ++ [:writ],
    deps: deps()
  ]
end
```

It reports a `case` that misses one of the policy's outcomes. If the server below had no `:uncovered` clause, `mix compile` would fail with:

```text
error: lib/order.ex:14: SalesTaxPolicy.fetch_collection_treatment/1 can return :uncovered, but this case doesn't handle it
```

## Describe the processes

Put this in `lib/order.md`:

```markdown
# Order

## Processes

| Process | Kind   | States                      | Starts in |
| ------- | ------ | --------------------------- | --------- |
| shopper | client | shopping, waiting, finished | shopping  |
| order   | server | open, charging, closed      | open      |
| gateway | server | ready                       | ready     |

## Messages

| Message  | Kind | From    | To      | Pattern        | Replies                       |
| -------- | ---- | ------- | ------- | -------------- | ----------------------------- |
| pay      | call | shopper | order   |                | receipt, declined, unreviewed |
| charge   | cast | order   | gateway | `{:charge, _}` |                               |
| charged  | info | gateway | order   |                |                               |
| rejected | info | gateway | order   |                |                               |

## Transitions

| Process | In       | On                                     | Reply          | Send                        | Next     |
| ------- | -------- | -------------------------------------- | -------------- | --------------------------- | -------- |
| shopper | shopping |                                        |                | pay → order                 | waiting  |
| shopper | waiting  | pay → receipt or declined or unreviewed |               |                             | finished |
| order   | open     | pay                                    | unreviewed     |                             | closed   |
| order   | open     | pay                                    | later          | charge → gateway            | charging |
| order   | charging | charged                                | pay → receipt  |                             | closed   |
| order   | charging | rejected                               | pay → declined |                             | closed   |
| gateway | ready    | charge                                 |                | charged or rejected → order |          |

## Finished

| Process | In       |
| ------- | -------- |
| shopper | finished |
```

`later` means that the shopper keeps waiting, and a later row answers. Writ tries every order in which the messages can arrive. If the `rejected` row were missing, `mix compile` would show the steps that lead there:

```text
error: lib/order.md:18: order can receive rejected from gateway while charging, but no rule handles it
  1. shopper (shopping): calls order with pay, becomes waiting (line 24)
  2. order (open) receives the call pay from shopper: will answer later, sends charge to gateway, becomes charging (line 27)
  3. gateway (ready) receives charge from order: sends rejected to order (line 29)
  4. gateway delivers rejected to order (charging)
```

## Write the server

The server is a plain GenServer in `lib/order.ex` that names its protocol file with `@writs`, above the `use` line. A short protocol can also be [in the module itself](docs/compilation.md), with `~WRIT`:

```elixir
defmodule Order do
  use GenServer
  @writs "order.md"
  use Writ.Protocol, process: :order, state: :status

  def start_link({sale, gateway}), do: GenServer.start_link(__MODULE__, {sale, gateway})
  def pay(order), do: GenServer.call(order, :pay)

  @impl true
  def init({sale, gateway}),
    do: {:ok, %{status: :open, sale: sale, gateway: gateway, shopper: nil}}

  @impl true
  def handle_call(:pay, from, %{status: :open} = state) do
    case SalesTaxPolicy.fetch_collection_treatment(state.sale) do
      {:ok, treatment} ->
        GenServer.cast(state.gateway, {:charge, treatment})
        {:noreply, %{state | status: :charging, shopper: from}}

      :uncovered ->
        {:reply, :unreviewed, %{state | status: :closed}}
    end
  end

  @impl true
  def handle_info(message, %{status: :charging} = state) do
    case message do
      :charged -> GenServer.reply(state.shopper, :receipt)
      :rejected -> GenServer.reply(state.shopper, :declined)
    end

    {:noreply, %{state | status: :closed}}
  end
end
```

Writ checks that it takes every message in every state, in a function head or in a `case`, `cond`, or `if` in the body. A server that forgets `:rejected` doesn't compile:

```text
error: lib/order.ex:25: Order has no branch for rejected while charging
```

It checks the other side as well. Where Writ can tell that a `GenServer.call`, `GenServer.cast`, or `send` in the project goes to the order, it has to be something that the protocol has. If `pay/1` sent `:pya`, and a page forgot that a payment can be declined, `mix compile` would fail with:

```text
error: lib/order.ex:6: Order.pay/1 calls Order :pya, but lib/order.md has no such call to order
error: lib/page.ex:3: GenServer.call/2 can return :declined, but this case doesn't handle it
```

For broadcasts through `Phoenix.PubSub`, `Registry`, or `:pg`, a `Topics` table in the protocol says which servers listen. See [Topics](docs/protocols.md#topics).

## Generate the tests

Compiling can't show that the right branch runs for your data, so `Writ.ProtocolCase` makes a test for each of the server's transitions. What they expect comes from the protocol, not from the code. Put this in `test/order_test.exs`:

```elixir
defmodule OrderTest do
  use Writ.ProtocolCase, server: Order, async: true

  # An unknown nexus is what needs a review.
  def start(%{gateway: gateway}, step) do
    nexus = if step.reply == :unreviewed, do: :unknown, else: :economic
    sale = %Sale{region: "NORTH", tax_code: :digital, nexus: nexus, sold_on: ~D[2027-08-07]}
    Order.start_link({sale, gateway})
  end
end
```

`mix test --trace` lists them:

```text
  * test charging: charged → moves to closed
  * test charging: rejected → moves to closed
  * test open: pay → replies later, moves to charging
  * test open: pay → replies unreviewed, moves to closed
```

### Random walks

Each of those tests tries one transition. With `{:stream_data, "~> 1.2", only: :test}` in your dependencies, `walks: 100` also takes the server along 100 random ways through its protocol, and shortens a failure to a few steps that still show it:

```elixir
use Writ.ProtocolCase, server: Order, walks: 100, async: true
```

When the walks pass, the test prints the transitions that none of them took. Here it's because `start` gives a walk a sale with an economic nexus:

```text
order: 1 of 4 transitions weren't reached in 100 random walks
  open: pay → replies unreviewed, moves to closed (lib/order.md:26)
```

## Prove the server

Walks are a sample. `Writ.LynxCase` follows every run of up to three turns of the shopper: each choice that the shopper and the gateway can make, in every order that their messages can arrive. Add `{:lynx, "~> 0.4.0", only: :test}`, install Lean, and put this in `test/order_law_test.exs`:

```elixir
defmodule OrderLawTest do
  use Writ.LynxCase, server: Order

  def start(%{gateway: gateway}) do
    sale = %Sale{region: "NORTH", tax_code: :digital, nexus: :economic, sold_on: ~D[2027-08-07]}
    {sale, gateway}
  end
end
```

Lynx translates the compiled server, with the policy that it asks, and Lean checks the result. The proof is for this sale, with one process of each kind. What takes the shopper more than three turns isn't checked, unless you raise `turns:`. It suits servers that mostly decide something; one that uses ETS or `Registry` often can't be translated.

## Guarantee a function

For a module with plain functions, write down what is always true. Put this in `lib/refund.ex`:

```elixir
defmodule Refund do
  def amount(paid, asked), do: asked |> max(0) |> min(paid)
  def allowed?(:manager, _status), do: true
  def allowed?(:clerk, status), do: status == :paid
end
```

And this in `lib/refund.md`:

```markdown
# Refunds

## Guarantees

| Function               | For                                   | Always                   |
| ---------------------- | ------------------------------------- | ------------------------ |
| amount(paid, asked)    | paid: integer from 0, asked: integer  | result is from 0 to paid |
| allowed?(role, status) | role: :manager, :clerk, status: :paid | result is true           |
```

`test/refund_test.exs` makes a test of each row:

```elixir
defmodule RefundTest do
  @writs "../lib/refund.md"
  use Writ.GuaranteeCase, module: Refund, async: true
end
```

Each one prints how it was checked:

```text
lib/refund.md:7: amount(paid, asked): result is from 0 to paid · proven for all values
lib/refund.md:8: allowed?(role, status): result is true · checked all 2 cases
```

The first needs Lynx. With StreamData alone it says `sampled with 1000 random values, not proven`. With neither, that row fails instead of being passed over.

## Check a dependency's server

A GenServer in a dependency can have a protocol too. Name the file in `mix.exs`:

```elixir
writ: [protocols: [{FileSystem.Worker, file: "protocols/files.md", process: :watcher}]]
```

Writ compares it with your calls and with the dependency's compiled code, so an upgrade that sends a new message stops the compilation. See [Dependencies](docs/protocols.md#dependencies).

## What is certain

| Check | How sure it is |
| --- | --- |
| A policy has an answer, and only one, for all approved facts | Every combination is checked |
| Callers handle each outcome of a policy | In a `case` on the result, an outcome that no clause can match is an error, and one that Elixir's type checker can't decide is a warning. `with`, `=`, and function heads aren't checked |
| In a protocol, no message arrives where no row handles it, no processes wait for each other, and each call can be answered | Every order of messages is explored, for one instance of each process and up to 3 waiting messages from one process to another; more is an error. Call timeouts, monitors, and crashes aren't part of it |
| A server takes every message in every state | Decided by Elixir's type checker, for the shapes in the protocol; what it can't decide fails strict mode, the default. The code after that can still raise |
| A message to a server is one that it takes | Decided by Elixir's type checker, when Writ can tell which server gets it. `writ: [calls: :all]` makes a call, a cast, or a send to a name that isn't proven an error. Writ doesn't see `apply(GenServer, …)` or `:timer.send_interval`, and only notes a `send` to a pid that it doesn't know |
| A broadcast is one that each listener takes | As for other messages, for the topics in the protocol's `Topics` table |
| A server's replies, messages, and next states | The compiler finds visible contradictions; the generated tests check the data that you give them, and walks a random sample |
| A server follows its protocol in every run, with `Writ.LynxCase` | Proven by Lean, for one instance of each process, the data in `start` and `message`, and a limited number of turns. It relies on Lynx's translation, and on Writ's stand-in for the GenServer loop |
| A guarantee about a function | The test prints it: all cases checked, proven, or only sampled. All three are for the values that `For` allows |

Writ doesn't have a type system of its own. It asks Elixir's, which has no public interface yet, so Writ is tied to Elixir 1.20. It checks at the start that the type checker answers a few known questions as expected, and stops the compilation if not.

A protocol describes your system as you wrote it. Writ can't know about a process or a message that the file leaves out, unless a server that it checks uses it.

## Guides

- [How it works](docs/how_it_works.md)
- [Existing structs and Ecto schemas](docs/facts.md)
- [Markdown format and matching rules](docs/policy-format.md)
- [Compilation and replay](docs/compilation.md)
- [Protocols, servers, and generated tests](docs/protocols.md)
- [Guarantees about functions](docs/guarantees.md)
- [A complex decision table: sales tax in three states](docs/sales_tax_2026.md)
- [Protocols: a new event on a PubSub topic](docs/order_events.md)
- [Guarantees: the rules of a billing module](docs/billing.md)

## Contributing

[mise](https://mise.jdx.dev) installs the versions of Elixir, Erlang, and Lean in `mise.toml`. Then `mix deps.get` and `mix test --warnings-as-errors` run everything. The first run builds Lynx's Lean library, which takes a few minutes. `mix docs` builds the documentation.

## License

[MIT](LICENSE)
