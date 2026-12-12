# :known_gap tests document behavior that fails until an upstream fix lands;
# run them with `mix test --include known_gap`.
ExUnit.start(exclude: [:live, :known_gap])
Code.require_file("../../../test/support/down_assertions.exs", __DIR__)
Code.require_file("../../../test/support/backend_conformance.exs", __DIR__)
Code.require_file("support/claude_errors.exs", __DIR__)
