# A new event on a PubSub topic

This example is about processes that listen to events. In a Phoenix application, that's how most processes hear about each other: one part broadcasts, and whoever is interested subscribes. Nothing in Elixir connects the two, so a new event can break a listener that nobody thought of.

This page is all you need to follow it. The other pages of this section are the two protocol files.

## The scenario

A shop broadcasts what happens to its orders. Two processes listen: one keeps the list of orders to pack, the other counts the day's revenue.

```mermaid
flowchart LR
  place["Orders.place/2"] --> topic(["topic: orders"])
  ship["Orders.ship/1"] --> topic
  topic --> Packing
  topic --> Revenue
```

Now customers may cancel an order. You add a function that broadcasts it:

```elixir
def cancel(id, cents), do: broadcast({:cancelled, id, cents})
```

It compiles, and its own test passes. But neither `Packing` nor `Revenue` knows the event. Both crash on the first cancelled order, and start again with an empty list and no revenue. With a clause that ignores unknown messages it's worse: the shop packs an order that nobody wants, and reports money that it doesn't have.

## What each listener expects

With Writ, each listener has a protocol: a Markdown file that says what it can get. Before the change, the one for `Packing` had these messages:

```markdown
| Message   | Kind | From   | To      | Pattern                      | Replies |
| --------- | ---- | ------ | ------- | ---------------------------- | ------- |
| placed    | info | shop   | packing | `{:placed, string, integer}` |         |
| shipped   | info | shop   | packing | `{:shipped, string}`         |         |
| list      | call | packer | packing |                              | ids     |
```

It also says on which topic they arrive:

```markdown
| Topic      | In                     | To      |
| ---------- | ---------------------- | ------- |
| `"orders"` | `Writ.Examples.PubSub` | packing |
```

`Revenue` has a file like it. The listener names its file with `@writs`:

```elixir
use GenServer
@writs "packing.md"
use Writ.Protocol, process: :packing
```

## Writ finds the bug

With `cancel/2` added and nothing else, `mix compile` now fails where the event is sent, and names everyone who listens:

```text
error: lib/orders.ex:10: Writ.Examples.Orders.cancel/2 sends {:cancelled, term(), term()} on the topic "orders" in Writ.Examples.PubSub, but 2 servers that listen there have no such info: Writ.Examples.Packing (lib/packing.md), Writ.Examples.Revenue (lib/revenue.md); among them they have the info {:placed, string, integer} and the info {:shipped, string}
```

A clause that ignores unknown messages doesn't hide this, because the event is compared with the protocol and not with the clauses.

## Fix it

What should each listener do when an order is cancelled? That's a decision, so it goes in the protocols first. Both get the message, and a row that says it can arrive:

```markdown
| cancelled | info | shop | packing | `{:cancelled, string, integer}` | |

| packing | running | cancelled | | | |
```

Now the event is known, and the listeners are what's missing:

```text
error: lib/packing.md:46: Writ.Examples.Packing has no clause for cancelled while running
error: lib/revenue.md:45: Writ.Examples.Revenue has no clause for cancelled while running
```

The project compiles again once each of them has a clause. `Packing` takes the order off its list:

```elixir
def handle_info({:placed, id, _cents}, ids), do: {:noreply, [id | ids]}
def handle_info({:shipped, id}, ids), do: {:noreply, List.delete(ids, id)}
def handle_info({:cancelled, id, _cents}, ids), do: {:noreply, List.delete(ids, id)}
```

And `Revenue` takes the money off:

```elixir
def handle_info({:placed, _id, cents}, total), do: {:noreply, total + cents}
def handle_info({:shipped, _id}, total), do: {:noreply, total}
def handle_info({:cancelled, _id, cents}, total), do: {:noreply, total - cents}
```

> #### Leave out the clause for everything else {: .tip}
>
> The protocol lists all that can arrive, so a `handle_info(_message, state)` isn't needed. If `Packing` had one, Writ would take it as its answer to `cancelled`, because the row doesn't say that anything else happens.

## Use it

```elixir
iex> alias Writ.Examples.{Orders, Packing, Revenue}
iex> {:ok, packing} = Packing.start_link()
iex> {:ok, revenue} = Revenue.start_link()
iex> Orders.place("A1", 2_500)
iex> Orders.place("A2", 4_000)
iex> {Packing.list(packing), Revenue.total(revenue)}
{["A1", "A2"], 6_500}
iex> Orders.cancel("A1", 2_500)
iex> {Packing.list(packing), Revenue.total(revenue)}
{["A2"], 4_000}
iex> Orders.ship("A2")
iex> {Packing.list(packing), Revenue.total(revenue)}
{[], 4_000}
```

## Test it

Writ knows that each event has a clause, but not that the clause does the right thing with its data: `total + cents` for a cancelled order would compile. The example above is a test for that.

What Writ can add is a test for each row, which sends the message to the real server and checks that it goes on as the protocol says:

```elixir
defmodule PackingTest do
  use Writ.ProtocolCase, server: Writ.Examples.Packing

  setup_all do
    start_supervised!({Phoenix.PubSub, name: Writ.Examples.PubSub})
    :ok
  end

  def start(_processes), do: Writ.Examples.Packing.start_link()

  def message(:placed), do: {:placed, "A1", 2_500}
  def message(:shipped), do: {:shipped, "A1"}
  def message(:cancelled), do: {:cancelled, "A1", 2_500}
end
```

## In your application

This works the same for a LiveView that subscribes in `mount`, for `Phoenix.Endpoint.broadcast`, and for `Registry` and `:pg`. See [Topics](protocols.md#topics). The code is in [`examples/protocols`](https://github.com/dbernheisel/writ/tree/main/examples/protocols).
