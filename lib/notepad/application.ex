defmodule Notepad.Application do
  @moduledoc false

  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    # The installed app's warning and error log file (config/runtime.exs).
    Logger.add_handlers(:notepad)
    NotepadWeb.DesktopGuard.setup()
    # Before the Repo opens the file, so SQLite does not create it as 0640.
    Notepad.DataFiles.prepare_installed()
    # Migrations run on start only inside a release (the installed app).
    if System.get_env("RELEASE_NAME"), do: Notepad.Repo.migrate()

    # Set by the desktop window that started this backend.
    window = System.get_env("ELIXIRKIT_PUBSUB")

    children = [
      NotepadWeb.Telemetry,
      Notepad.Repo,
      {Phoenix.PubSub, name: Notepad.PubSub},
      {Task.Supervisor, name: Notepad.TaskSupervisor},
      Notepad.Backup.Daily,
      Notepad.Notes.EditSweeper,
      # Emails a recovery key still owed, at start and every 5 minutes (CR-C4).
      Notepad.Registration.Outbox,
      # Talks to the Tauri shell when started from it; does nothing otherwise.
      # No `on_exit` here: it would also run when this supervisor gives up, and
      # make that look like a normal stop. Notepad.Desktop watches the link.
      {ElixirKit.PubSub, connect: window || :ignore},
      # Asks the window for the person's files on Windows; not needed elsewhere.
      Notepad.UserFiles.Window,
      NotepadWeb.Endpoint,
      # Last, so the endpoint is already listening when the shell hears "ready".
      {Notepad.Desktop, window?: window != nil}
    ]

    opts = [strategy: :one_for_one, name: Notepad.Supervisor]

    with {:ok, pid} <- Supervisor.start_link(children, opts) do
      {:ok, pid, %{window?: window != nil, supervisor: pid}}
    end
  end

  # Runs when the backend is asked to stop, and also after it failed. Only then is
  # the supervisor already gone.
  @impl true
  def prep_stop(state) do
    cond do
      not state.window? or Notepad.Desktop.stopping?() ->
        :ok

      Process.alive?(state.supervisor) ->
        Logger.warning("the backend stops: the system or another program told it to")

      true ->
        Logger.error("the backend gave up: a part of it kept failing (see the lines above)")
    end

    state
  end

  @impl true
  def config_change(changed, _new, removed) do
    NotepadWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
