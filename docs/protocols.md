# Protocols

A protocol is a Markdown file that says which processes a system has, which messages they exchange, and what each does with them. This is what Writ checks with it:

| When | What is checked | How sure it is |
| --- | --- | --- |
| `mix compile` | In the protocol, no message arrives where no row handles it, no processes wait for each other, and none calls a stopped process | Every order of messages is explored, with [limits](#what-the-exploration-leaves-out) |
| `mix compile` | The GenServer takes every message in every state | Decided from its patterns and conditions, for the shapes in the protocol |
| `mix compile` | What the function bodies visibly do agrees with the protocol | Finds mistakes, but can't find all |
| `mix compile` | Every message that the project sends to the server is one that it takes | Decided from the shape of the message, where Writ can tell the receiver |
| `mix test` | Each transition gives the right reply, messages, and next state | Seen on the data you test with |

See [A new event on a PubSub topic](order_events.md) for a whole example, and `Writ.Protocol` for the Transitions table.

### What the exploration leaves out

- There is one instance of each process. Two shoppers with one cart can do more than one shopper can.
- Up to 3 messages can wait from one process to another. A protocol in which more can is an error, not a pass.
- Call timeouts, monitors, and crashes of a process aren't part of it, unless you write them down as messages.
- A run that goes on forever isn't compared with the Finished table. Only one that stops is.
- A message to a process that has stopped is lost, as on the BEAM. That's often fine, so `Writ.Protocol.check/2` reports it as a note, `:lost_message`, which doesn't fail and which `mix compile` doesn't print.

## Messages

A message is matched by its atom, or by the first element of its tuple: `declined` is `:declined` or `{:declined, reason}`. Which of them it is comes from the server's clauses, so a caller can't send `{:declined, reason}` to a server that only matches on `:declined`. When that isn't enough, add a `Pattern` column:

```markdown
| Message | Kind | From    | To   | Pattern                       | Replies    |
| ------- | ---- | ------- | ---- | ----------------------------- | ---------- |
| attach  | call | channel | view | `{:attach, _}`                | ok, in_use |
| render  | info | view    | view | `{MyApp.View, :render}`       |            |
| tick    | info | view    | view | `{MyApp.View, :tick, _}`      |            |
```

A pattern has atoms, modules, strings, numbers, tuples, `%{}` for any map or struct, and `_` for anything. A map with fields, such as `%{event: "sold_out"}`, has at least those, and `%MyApp.Event{id: integer}` is that struct. An empty cell keeps the name's own meaning. Two messages of the same kind to the same process can't have patterns that match the same value.

Replies and task results get theirs in a table of their own:

```markdown
## Patterns

| Name   | Pattern            |
| ------ | ------------------ |
| in_use | `{:error, :in_use}` |
```

A message that isn't always sent, because that depends on data, is `render or nothing → view` in `Send`.

## States

When one field of the server's data holds the state's name, pass that field as `state: :status`. Otherwise the protocol says what the data looks like in each state:

```markdown
## States of view

| State      | channel | assigns |
| ---------- | ------- | ------- |
| mounting   | pid     | nil     |
| attached   | pid     | map     |
| detached   | nil     | map     |
| impossible | nil     | nil     |
```

Each column is a field, `assigns.status` is a field within a field, and `self` is the whole state. A cell is `nil`, `set` for anything else, an atom such as `open`, a [type](#types) such as `pid`, or `_` when it doesn't matter. Name the type when the code asks for it: `set` doesn't satisfy `is_pid(channel)`. The table is a decision table: each combination must be exactly one state, and `impossible` marks those that never happen. A server with one state needs no table.

When the next state depends on something else, such as whether a timer's token is still current, list every one in the transition's `Next`, as in `stop or attached`. Writ explores each of them, the server has to be able to do each, and each gets a [generated test](#generated-tests). When a reply or a message goes with one of them, give each outcome a row of its own.

## Types

A pattern can name the type of a part. These words are types wherever a pattern or a cell of the States table has them: `pid`, `reference`, `boolean`, `integer`, `float`, `number`, `string`, `atom`, `list`, and `map`. Strings and numbers can be given too, and count as different from each other:

```markdown
| Message | Kind | From | To   | Pattern                    | Replies |
| ------- | ---- | ---- | ---- | -------------------------- | ------- |
| book    | call | page | desk | `{:book, string, integer}` | booked  |
| sort    | cast | page | desk | `{:sort, "newest"}`        |         |
```

In a pattern an atom needs its colon, so `:list` is the atom and `list` is the type. In a States table these words are always types.

## Clauses and conditions

Writ has no analysis of its own for what code does with a value. It writes each question into a copy of the code, as a `case`, and lets Elixir's type checker answer it: this always matches, never matches, or can't be told.

For each message in each state, the server must have a clause that takes it whatever else the data holds. A clause counts when it depends only on the message's pattern and the columns of the States table. These do:

```elixir
def handle_info({MyApp.View, :render}, %{channel: channel} = state) when is_pid(channel)
def handle_info({ref, result}, %{task: %{ref: ref}} = state)
```

The first is decided because the table says that `channel` is a `pid`. The second is how a server recognizes its own task.

This one depends on something that the protocol doesn't know, so it needs another clause for the rest:

```elixir
def handle_call(:await, from, state) when map_size(state.jobs) > 0
```

The message and the state can be checked in the body too. A `case`, `cond`, `if`, `unless`, or `with`, and the clauses of a function in the same module, count like heads:

```elixir
def handle_info(message, state) do
  case message do
    {MyApp.View, :render} when state.channel != nil -> render(state)
    {MyApp.View, :render} -> {:noreply, state}
    {MyApp.View, :tick, _token} -> tick(state)
  end
end
```

A message without a branch is an error, just as one without a clause is. A branch that a state rules out isn't held against that state: `render(state)` is only compared with the protocol where `channel` is set.

The functions of the same module are opened up where they're called. `if expired?(state)` is decided when `expired?` only asks about the message or those columns, as in `defp expired?(state), do: state.expiry == nil`.

It can't decide on a condition that asks about something else, such as the clock. When one such branch agrees with the protocol and another doesn't, Writ can't tell whether the second ever runs in that state, and it gives a warning, also in strict mode. A message that is passed on to another module may be handled there, which is a warning too, and an error in strict mode.

The same goes for a function that gets a part of the message, such as `label(status)`. When nothing in it takes this message, that's an error, or a warning when it's only called in some cases, as in a function given to `Enum.each`.

A catch-all clause or branch doesn't count when the protocol does something on the message.

## Messages from everywhere else

The compiler also reads every `GenServer.call`, `GenServer.cast`, and `send` in the project, and compares the shape of each message with the protocol of the server that gets it:

```text
error: lib/page.ex:12: Page.join/2 calls MyApp.View {:attach}, but lib/view.md has no such call to view; it has the call {:attach, _}
```

A message is followed back through the functions that pass it on. When `View.attach/2` calls a private `request/2`, which calls `GenServer.call/3`, the shape is read in `attach/2`. A `case` on a reply has to handle each one that the Messages table lists, also on the result of a client function.

A pid doesn't say which server it is. Writ knows it when:

- the code names the module, or got the pid from its `start_link`
- the call is in the server's own module, where client functions usually are
- only one server in the project takes such a message

Otherwise the call isn't compared. To allow only calls and casts that Writ has compared with a protocol, set `writ: [calls: :all]` in the project in `mix.exs`. A `send` to a process that Writ can't tell is never reported, since it may not be a GenServer.

A part that the pattern leaves as `_` can be anything. With a [type](#types) there, a message whose part has another type is an error, also when its other parts aren't known. A part of an unknown type can't be proven: `calls: :all` makes that an error, and otherwise Writ lets it pass. A guard proves it, as in `def book(desk, room) when is_binary(room)`.

## Topics

A broadcast doesn't name its receivers, so say who listens to which topic:

```markdown
## Topics

| Topic            | In              | To            |
| ---------------- | --------------- | ------------- |
| `"stock"`        | `Shop.PubSub`   | shelf         |
| `"stock:" <> _`  | `Shop.PubSub`   | shelf, report |
| `{:stock, _}`    | `Shop.Registry` | shelf         |
| `:stock`         | `:pg`           | shelf         |
```

`In` is the name of a `Phoenix.PubSub` or a `Registry`, or a scope of `:pg`, which is `:pg` for groups without one. A topic is a [pattern](#patterns), or the start of a string, as in the second row.

Whatever the project sends to a topic has to be a message of each server that listens there:

```text
error: lib/inventory.ex:4: Inventory.discontinue/1 sends Shelf {:stock, term(), :retired} on the topic "stock" in Shop.PubSub, but lib/stock.md has no such info to shelf; it has the info {:stock, string, :in_stock} and the info {:stock, string, :sold_out}
```

| Compared | Not compared |
| --- | --- |
| `broadcast`, `broadcast_from`, `local_broadcast`, and `direct_broadcast` of `Phoenix.PubSub` | A broadcast with a dispatcher of its own, and those of a Phoenix channel |
| `send`, `GenServer.cast`, and `GenServer.call` to a pid from `Registry.dispatch`, `Registry.lookup`, `:pg.get_members`, or `:pg.get_local_members`, also in a `for` or `Enum.each` | A pid that was stored, that came through other `Enum` functions, or that a guard such as `is_pid` checks first |
| `GenServer.cast` and `GenServer.call` to `{:via, Registry, {registry, key}}` | `Registry.select` and `Registry.match` |

A Phoenix endpoint, as in `MyAppWeb.Endpoint.broadcast("stock", "sold_out", %{id: 1})`, uses the PubSub that `pubsub_server` names in its configuration. Its listeners get a struct with the event, so give the message that Pattern:

```markdown
| Message  | Kind | From      | To   | Pattern                                                            |
| -------- | ---- | --------- | ---- | ------------------------------------------------------------------ |
| sold_out | info | inventory | page | `%Phoenix.Socket.Broadcast{event: "sold_out", payload: %{id: _}}` |
```

Writ reads the configuration when it compiles, so a `pubsub_server` that is only set in `runtime.exs` isn't known.

The topic's name can come from a function, such as `defp topic(id), do: "stock:#{id}"`, in the module that broadcasts.

What an Ash resource sends can depend on the options that it gives a module, such as `change {Announce, event: :closed}`. Writ reads the module's callbacks with the options of each such use, after its `init/1`:

```text
error: lib/shop/order.ex:41: Shop.Order uses Announce with event: :close, whose change/3 (lib/announce.ex:19) sends {:order, term(), :close} on the topic "orders" in Shop.PubSub, but 2 servers that listen there have no such info: OrderLive (lib/order_live.md), OrdersLive (lib/orders_live.md); among them they have the info {:order, _, :closed}
```

The error is at the line of the resource that has the option. If the message is wrong whatever the options are, it's at the broadcast in the module.

This works for changes, validations, preparations, generic actions, and manual creates, updates and destroys. An option is known when it's an atom, a string or a number, and the code takes it with `opts[:event]`, `Keyword.get`, or `Keyword.fetch!`.

A server has to join the topics that go to it, with `subscribe`, `Registry.register`, `:pg.join`, or by starting with a name in the Registry. It can't join others, because nothing says what arrives from those. That's an error, or a warning with `strict: false`.

A broadcast on a topic that no protocol has isn't compared, so a mistake in the topic's name passes. `writ: [calls: :all]` makes those errors as well.

## Dependencies

A server in a dependency can have a protocol too. Write down the messages that you exchange with it, and name the file in `mix.exs`:

```elixir
writ: [protocols: [{FileSystem.Worker, file: "protocols/files.md", process: :watcher}]]
```

Writ then compares three things: what your code sends to that server, what your own server or LiveView does with its messages, and the dependency's compiled code. The last is compared again after each upgrade:

```text
error: deps/file_system/lib/file_system/worker.ex:45: FileSystem.Worker sends the info {:file_event, _, _, :v2}, which the protocol doesn't have
```

The module that gets the messages names its process as usual, also when it's a LiveView:

```elixir
defmodule MyApp.FilesLive do
  use Phoenix.LiveView
  @writs "../protocols/files.md"
  use Writ.Protocol, process: :page
```

Of a LiveView, only `handle_info` and its other GenServer callbacks are compared, and its state in `socket.assigns` isn't. A server can't start by sending something, so write what `mount` sends as a client process of its own.

List every message that the dependency's server sends, also those to its own workers, or set `strict: false` to get warnings for them. Give a message without data a Pattern, such as `:halted`: a name without one also stands for each tuple that starts with it. A message that is built elsewhere and only passed on can't be read.

If a dependency has `use Writ.Protocol` itself and its package has the protocol file, your calls are compared with it without any configuration.

## Generated tests

`Writ.ProtocolCase` makes a test for every transition of a server. What a test expects comes from the protocol, never from the code:

```elixir
defmodule MyApp.CartTest do
  use Writ.ProtocolCase, server: MyApp.Cart, async: true

  def start(%{payment: payment, shopper: shopper}),
    do: MyApp.Cart.start_link({payment, shopper})

  def message(:declined), do: {:declined, :card_expired}
end
```

You provide how to start the server and the data in its messages. Stand-ins take the place of the other processes, and answer the server's calls in each way that the protocol allows.

### Random walks

With `walks: 100`, and StreamData among your dependencies, there is one more test. It takes the server along random ways through the protocol, so it also finds what goes wrong only the second time, or only for some data:

```elixir
use Writ.ProtocolCase, server: MyApp.Cart, walks: 100

def generate(:declined), do: {:declined, StreamData.string(:ascii)}
```

A pattern such as `{:book, string, integer}` needs no `generate`. A failure is shortened to a few steps that still show it, usually the fewest. A walk is a sample, not a proof. When all walks pass, the test prints the transitions that none of them took, so you can see what the sample left out.

## Proofs

A generated test runs each transition once. `Writ.LynxCase` explores every run of a limited length instead: each choice that the other processes can make, in every order that their messages can arrive. It uses [Lynx](https://hexdocs.pm/lynx), which translates the server's compiled code to Lean and checks it there:

```elixir
defmodule MyApp.CartLawTest do
  use Writ.LynxCase, server: MyApp.Cart

  # What the server's init/1 gets.
  def start(%{payment: payment, shopper: shopper}), do: {payment, shopper}

  def message(:declined), do: {:declined, :card_expired}
end
```

A failure lists the steps that lead to it, in the protocol's words. The proof covers the message values you give, one process of each kind, and at most `turns:` turns for each client, 3 unless you say otherwise. A transition that takes more turns to reach isn't checked, and Writ doesn't list it. The proof also relies on Lynx's translation, and on the small loop that Writ puts in place of the GenServer's.

This needs `{:lynx, "~> 0.4.0", only: :test}` and Lean. It suits servers that mostly decide something. One that uses ETS, `Registry` or much of the standard library often can't be translated. Use the generated tests for those.
