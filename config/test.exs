import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
case System.get_env("NOTEPAD_DB", "sqlite") do
  "sqlite" ->
    config :notepad, Notepad.Repo,
      database:
        Path.expand("../tmp/test/notepad_test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
      pool_size: 5,
      journal_mode: :wal,
      synchronous: :full,
      busy_timeout: 5_000,
      default_transaction_mode: :immediate,
      pool: Ecto.Adapters.SQL.Sandbox

  "postgres" ->
    config :notepad, Notepad.Repo,
      url:
        (System.get_env("TEST_DATABASE_URL") ||
           raise("TEST_DATABASE_URL is missing: set it in .env (see .env.example)")) <>
          (System.get_env("MIX_TEST_PARTITION") || ""),
      pool_size: System.schedulers_online() * 2,
      pool: Ecto.Adapters.SQL.Sandbox
end

# One for each test partition, as the database above.
config :notepad,
       :data_dir,
       Path.expand("../tmp/test/data#{System.get_env("MIX_TEST_PARTITION")}", __DIR__)

config :notepad,
  auto_backup_enabled: false,
  registration_outbox_retry: false,
  edit_sweeper_enabled: false,
  snapshot_isolation: false

# The registration service is never called from tests: Req.Test stands in.
config :notepad,
  registration_url: "http://registration.test",
  registration_req_options: [plug: {Req.Test, Notepad.Registration.Client}]

# Nor is the place with the updates. The tests sign with a key of their own, which
# they can make again (Notepad.UpdateFixtures).
{test_update_key, _secret} =
  :crypto.generate_key(:eddsa, :ed25519, :crypto.hash(:sha256, "OSNotepad test key"))

config :notepad,
  update_url: "https://updates.test/latest/",
  update_req_options: [plug: {Req.Test, Notepad.Updates}],
  update_key: Base.encode64(test_update_key),
  update_look_ms: 0

# Fast password hashing in tests only.
config :bcrypt_elixir, :log_rounds, 4

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :notepad, NotepadWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  # A new random secret for each test run: nothing to keep.
  secret_key_base: Base.encode64(:crypto.strong_rand_bytes(48)),
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# The PDF export tool (src-tauri/pdf), where cargo builds it. An installed copy
# uses the one in the release's bin folder instead.
config :notepad,
       :pdf_tool,
       Path.expand("../src-tauri/target/release/osnotepad-pdf", __DIR__)
