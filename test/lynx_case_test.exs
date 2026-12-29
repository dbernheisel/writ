# Lynx reads the code of a server, which it has to record if it isn't in a file.
{:ok, _} = Application.ensure_all_started(:lynx)
cart = File.read!(Path.expand("fixtures/cart.ex", __DIR__))

compile = fn source, name ->
  Code.compile_string(
    String.replace(
      source,
      "defmodule Cart do",
      "defmodule #{inspect(name)} do\n  use Lynx.Recorder"
    )
  )
end

compile.(cart, Writ.LynxCase.Cart)

defmodule Writ.LynxCase.CartTest do
  use Writ.LynxCase,
    server: Writ.LynxCase.Cart,
    file: "../examples/protocols/checkout.md",
    process: :cart,
    state: :status,
    async: true

  def start(%{payment: payment, shopper: shopper}), do: {payment, shopper}
  def message(:declined), do: {:declined, :card_expired}
end

# Each mistake is put into the cart, and the law has to find it and say what happened. They're
# in modules of their own, so that Lean checks them at the same time.
mistakes = [
  WrongState:
    {"{:noreply, %{state | status: :open}}", "{:noreply, %{state | status: :closed}}",
     [
       "cart moves from paying to closed",
       "On declined while paying, cart moved to closed",
       "* moves to open"
     ]},
  WrongReply:
    {"{:reply, :accepted,", "{:reply, :fine,",
     [
       "On checkout while open, cart moved to paying and replied fine",
       "* replies accepted, moves to paying"
     ]},
  ForgottenCast:
    {"    GenServer.cast(state.payment, {:pay, self()})\n", "",
     ["payment got nothing from cart, which isn't what the protocol says it sends there"]},
  ExtraSend:
    {"    send(state.shopper, :receipt)\n",
     "    send(state.shopper, :receipt)\n    send(state.shopper, :retry)\n",
     [
       "shopper got [{info, receipt}, {info, retry}] from cart",
       "which isn't what the protocol says it sends there"
     ]},
  WrongContent:
    {"{:pay, self()}", "{:paid, self()}",
     [
       "payment got [{cast, {paid, <cart>}}] from cart",
       "which isn't what the protocol says it sends there"
     ]}
]

for {name, {right, wrong, expected}} <- mistakes do
  true = cart =~ right
  server = Module.concat(Writ.LynxCase, "#{name}Cart")

  compile.(String.replace(cart, right, wrong), server)
  law = Module.concat(server, Test)

  defmodule law do
    use Writ.LynxCase,
      server: server,
      file: "../examples/protocols/checkout.md",
      process: :cart,
      state: :status,
      register: false

    def start(%{payment: payment, shopper: shopper}), do: {payment, shopper}
    def message(:declined), do: {:declined, :card_expired}
  end

  defmodule Module.concat(Writ.LynxCase, "#{name}Test") do
    use ExUnit.Case, async: true

    @tag timeout: 600_000
    test "a cart with a mistake doesn't follow its protocol" do
      [%{name: test}] = unquote(law).__ex_unit__().tests

      message =
        try do
          apply(unquote(law), test, [%{}])
          flunk("the mistake wasn't found")
        rescue
          error in ExUnit.AssertionError -> error.message
        end

      for part <- unquote(expected), do: assert(message =~ part)
    end
  end
end
