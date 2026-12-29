# Used by "mix format"
locals_without_parens = [facts_from: 2, fact: 3, band: 3, effective_on: 1]

[
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: locals_without_parens,
  export: [locals_without_parens: locals_without_parens]
]
