ExUnit.start()

Code.require_file("support/fixture_builder.ex", __DIR__)

# Fixtures compile and load arbitrary modules. They are intentionally
# separate from the library's own modules so they can be loaded multiple
# times to create old/current versions.
ExUnit.configure(exclude: [:skip])
