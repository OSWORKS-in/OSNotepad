defmodule Notepad.Application do
  @moduledoc false

  use Application
  alias Notepad.LogFile

  @impl true
  def start(_type, _args) do
    # The installed app's log of warnings and errors.
    LogFile.start()

    case start_backend() do
      {:ok, _pid, _state} = started ->
        started

      {:error, reason} = error ->
        could_not_start(inspect(reason), "a part of it failed")
        error
    end
  rescue
    error ->
      kind = error.__struct__ |> inspect() |> String.slice(0, 100)
      could_not_start(Exception.format(:error, error, __STACKTRACE__), kind <> reason(error))
      reraise error, __STACKTRACE__
  end

  # What SQLite says, such as "database disk image is malformed". It never holds
  # what a person wrote.
  defp reason(%module{message: message})
       when module in [Exqlite.Error, DBConnection.ConnectionError] and is_binary(message),
       do: ": " <> (message |> String.replace(~r/[^\x20-\x7e]+/, " ") |> String.slice(0, 200))

  defp reason(_error), do: ""

  # The VM halts next.
  defp could_not_start(message, sentence) do
    LogFile.stop(
      :error,
      "the backend could not start: #{message}",
      "the backend could not start (#{sentence})"
    )

    LogFile.sync()
  end

  defp start_backend do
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
      # Looks for a new version when someone asks, and hands it to the window.
      {Notepad.Updates, window?: window != nil},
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
        stop(:warning, "the backend stops: the system or another program told it to")

      true ->
        stop(:error, "the backend gave up: a part of it kept failing")
    end

    state
  end

  defp stop(level, sentence), do: LogFile.stop(level, sentence, sentence)

  @impl true
  def config_change(changed, _new, removed) do
    NotepadWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
