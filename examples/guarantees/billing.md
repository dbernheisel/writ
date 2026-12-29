# Billing

What the functions of the billing module always do.

## Guarantees

| Function                     | For                                                                                 | Always                                       |
| ---------------------------- | ----------------------------------------------------------------------------------- | -------------------------------------------- |
| refund(paid, asked)          | paid: integer from 0, asked: integer                                                | result is from 0 to paid                     |
| tax(region, nexus, cents)    | region: "NORTH", "SOUTH", nexus: :none, :unknown, :physical, cents: integer from 0 to 100 | result is one of {:ok, _}, :review      |
| tax(region, :unknown, cents) | region: "NORTH", "SOUTH", cents: integer from 0                                     | result is :review                            |
| run(:void, events)           | events: list of up to 5 event                                                       | result is :void                              |
| may_v2?(role, action)        | role: :admin, :clerk, :guest, action: :view, :send, :pay, :void, :refund            | same as may?(role, action)                   |
| status(code(status))         | status: :draft, :open, :paid, :void, :refunded                                      | result is status                             |
| total(cents)                 | cents: list of integer from 0                                                       | result is at least 0                         |
