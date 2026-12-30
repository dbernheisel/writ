# Guarantees

A guarantee is a sentence about a function that has to be true for every argument it can get. You write them as a table in Markdown, and Writ makes a test of each row:

```markdown
## Guarantees

| Function             | For                                              | Always                        |
| -------------------- | ------------------------------------------------ | ----------------------------- |
| refund(paid, asked)  | paid: integer from 0, asked: integer             | result is from 0 to paid      |
| may_v2?(role, action) | role: :admin, :clerk, action: action            | same as may?(role, action)    |
| status(code(status)) | status: :draft, :open, :paid                     | result is status              |
```

```elixir
defmodule MyApp.BillingTest do
  @writs "../docs/billing.md"
  use Writ.GuaranteeCase, module: MyApp.Billing, async: true

  def values(:action), do: [:view, :send, :pay]
end
```

This is for modules with plain functions. For a GenServer, see [Protocols](protocols.md). See [The rules of a billing module](billing.md) for a whole example.

## How sure it is

Writ uses the strongest check that fits the row, and prints which one it was:

| Printed | When | What it means |
| --- | --- | --- |
| `checked all 15 cases` | The arguments have at most 10,000 combinations | Each one was run |
| `proven for all values` | The other arguments are integers, and the rule is simple | [Lynx](https://hexdocs.pm/lynx) translated the code, and Lean proved the row for every integer that `For` allows, with each of the listed values |
| `sampled with 1000 random values, not proven` | Anything else | It can still be wrong for a value that wasn't tried |

A row with integers is run on random values first. If one of them fails, the test shows it, made as small as possible:

```text
docs/billing.md:5: refund(paid, asked): result is from 0 to paid

refund(0, 1) returned 1
  should be from 0 to 0
```

To accept nothing less than a proof or a check of all cases, use `prove: :required`.

Sampling needs `{:stream_data, "~> 1.2", only: :test}`, and proofs need `{:lynx, "~> 0.4.0", only: :test}` and Lean. Without StreamData, a row that has too many cases for the first check fails: it's never passed over. Checking all cases needs neither.

## Function

A call to a function of the module, such as `refund(paid, asked)`. An argument can also be a value, as in `tax("NORTH", cents)`, or another call, as in `status(code(status))`. Name a function of another module in full: `MyApp.Money.round(cents)`.

## For

What each argument can be:

| Written as | Values |
| --- | --- |
| `integer`, `integer from 0`, `integer to 100`, `integer from 0 to 100` | Integers, with the limits included |
| `boolean` | `true` and `false` |
| `string` | Any string. It's always sampled |
| `:admin, :clerk` | These values: atoms, strings, numbers, tuples, and lists |
| `list of up to 5 :pay, :void` | Every list of at most 5 of them |
| `list of integer` | Lists of any length. It's always sampled |
| `action` or another name | What `values(:action)` in the test module returns: a list, a range, or a StreamData generator |

For the facts of a policy, `facts/3` lists every struct that its fields allow:

```elixir
def values(:sale), do: facts(Sale, [:region, :nexus], sold_on: ~D[2026-08-01])
```

## Always

| Written as | Holds when |
| --- | --- |
| `result is X` | It returns exactly that. `_` in it can be anything, as in `{:ok, _}` |
| `result is one of X, Y` | It returns one of these |
| `result is never X` | It returns, but not this |
| `result is from A to B`, `result is at least A`, `result is at most B` | It returns a number within the limits, which can use the arguments: `cents + 50` |
| `result is integer`, or another [type](protocols.md#types) | It returns a value of that type |
| `same as f(x)` | It returns what that call returns |
| `doesn't raise` | It returns |
| `raises ArgumentError` | It raises that exception |

Join several with `and`: `result is at least 0 and result is at most paid`. Except with `raises`, a function that raises, throws, or exits fails the row.

## What can be proven

Lean gets the same steps for every row: open the functions, take each branch, and settle the arithmetic. That works for functions that compare, add, subtract, and multiply or divide by a number. It doesn't work for:

- functions that call themselves, or that go through lists with `Enum`
- products or quotients of two arguments, such as `div(total, people)`
- a result with `_` in it, `raises`, and types other than `integer` and `boolean`
- arguments with more than 24 combinations besides the integers

Those rows are sampled, and the test says why they aren't proven.

A proof is as right as Lynx's translation of your code. The function that runs is still the one that Elixir compiled.

A limit such as `cap(kind)` has to be a number: a row in which it's `nil` fails.

A guarantee compares the code with your sentence. Whether the sentence is right is still up to you.
