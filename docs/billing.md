# The rules of a billing module

This example is about plain functions. A billing module calculates refunds and taxes, moves invoices from one status to the next, and says who may do what. Each has a rule that must never be broken, whatever the arguments are.

This page is all you need to follow it. The other page of this section is the whole table.

## The scenario

These are the rules, as the person who answers for billing would say them:

1. We never refund more than was paid, or less than nothing.
2. If we don't know whether a tax applies, someone reviews it.
3. A void invoice stays void, whatever happens to it.
4. The rewrite of the permissions allows the same as before.
5. An invoice's status is still the same after it was saved and loaded.

A test with a few examples can pass while one of these is broken. A guarantee is about all arguments.

## The guarantees

Each rule is a row in a Markdown file. `For` says what the arguments can be, and `Always` what has to be true:

| Function | For | Always |
| --- | --- | --- |
| refund(paid, asked) | paid: integer from 0, asked: integer | result is from 0 to paid |
| tax(region, :unknown, cents) | region: "NORTH", "SOUTH", cents: integer from 0 | result is :review |
| run(:void, events) | events: list of up to 5 event | result is :void |
| may_v2?(role, action) | role: :admin, :clerk, :guest, action: :view, :send, :pay, :void, :refund | same as may?(role, action) |
| status(code(status)) | status: :draft, :open, :paid, :void, :refunded | result is status |

The code stays as it is. It doesn't know about the table:

```elixir
def refund(paid, asked) when asked > paid, do: paid
def refund(_paid, asked) when asked < 0, do: 0
def refund(_paid, asked), do: asked
```

```elixir
iex> alias Writ.Examples.Billing
iex> Billing.refund(5_000, 9_000)
5_000
iex> Billing.refund(5_000, -1)
0
iex> Billing.tax("SOUTH", :unknown, 9_999)
:review
iex> Billing.run(:draft, [:send, :pay, :refund])
:refunded
iex> Billing.run(:void, [:send, :pay])
:void
iex> Billing.may_v2?(:clerk, :refund)
false
```

## Test it

The test module names the file and the module. `values(:event)` lists what the word `event` in the table stands for:

```elixir
defmodule BillingTest do
  @writs "../lib/billing.md"
  use Writ.GuaranteeCase, module: Writ.Examples.Billing, async: true

  def values(:event), do: [:send, :pay, :void, :refund]
end
```

`mix test` prints how sure each one is:

```text
refund(paid, asked): result is from 0 to paid · proven for all values
tax(region, :unknown, cents): result is :review · proven for all values
run(:void, events): result is :void · checked all 1365 cases
may_v2?(role, action): same as may?(role, action) · checked all 15 cases
status(code(status)): result is status · checked all 5 cases
total(cents): result is at least 0 · sampled with 1000 random values, not proven: no argument is an integer; it has endless cases
```

There are three ways, and Writ takes the surest one that fits:

- **Checked:** there are few enough cases to run each of them.
- **Proven:** there are endless integers, so [Lynx](https://hexdocs.pm/lynx) and Lean prove it.
- **Sampled:** neither works, as for a list of any length. It can still be wrong for a value that wasn't tried, and the test says so.

## When a rule is broken

If the first clause of `refund` gave back what was asked for, the test would show the smallest example:

```text
refund(0, 1) returned 1
  should be from 0 to 0
```

## Change it

When the rewrite allows clerks to send reminders, change `may?/2` or the row, and the test says which cases differ. The code is in [`examples/guarantees`](https://github.com/dbernheisel/writ/tree/main/examples/guarantees), and [Guarantees](guarantees.md) lists all that a row can say.
