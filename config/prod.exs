import Config

# Digested static assets produced by `mix assets.deploy`.
config :notepad, NotepadWeb.Endpoint, cache_static_manifest: "priv/static/cache_manifest.json"

# The desktop edition serves plain HTTP on 127.0.0.1 only (NFR-08), so no force_ssl.
config :logger, level: :info

# Runtime production configuration is in config/runtime.exs.

# The installed app's two addresses are fixed when it is built, from .env (or the
# build's environment), and must be HTTPS: the registration service, and the folder
# with the updates.
for name <- ["NOTEPAD_REGISTRATION_URL", "NOTEPAD_UPDATE_URL"] do
  case System.get_env(name) do
    "https://" <> _ ->
      :ok

    # GitHub passes a repository variable that is not set as an empty value.
    missing when missing in [nil, ""] ->
      raise "#{name} is missing. Set it in .env (see .env.example) before building, " <>
              "or on GitHub as docs/releasing.md says."

    other ->
      raise "#{name} must start with https:// for a build, got: #{other}"
  end
end
