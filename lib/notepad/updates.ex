defmodule Notepad.Updates do
  @moduledoc """
  Updating OSNotepad from inside the app, for Admins and users.

    1. `check/1` looks for a new version. Nothing is ever looked up unless someone
       presses the button.
    2. `install/1` downloads the installer, checks it (`Notepad.Updates.Manifest`) and
       makes today's backup if there is none yet.
    3. The desktop window then starts the program that installs (src-tauri/updater).
       The computer asks for its administrator password; the window saves the open note
       and closes; the new version is installed and opened.

  The download waits in `updates/` in the data folder, in a folder of its own. A file
  next to it, `pending.json`, says who updates and from which version. The first start of
  the new version finds it there, and writes the update in the activity log.

  Each window has its own backend, so this is the state of one window. Every page that
  shows it gets `{:updates, state}` (`subscribe/0`). It goes on when that page is left.
  """

  use GenServer
  require Logger
  alias Notepad.{Audit, Authz}
  alias Notepad.Backup.Daily
  alias Notepad.Updates.{Download, Manifest}

  @topic "updates"
  # From and to the window (src-tauri/src/update.rs).
  @to_window "update"
  @from_window "update-state"
  # An update that was never finished is deleted after three days.
  @leftover_after_s 3 * 24 * 60 * 60

  @type problem ::
          Download.problem()
          | :backup
          | :refused
          | :open_elsewhere
          | :cancelled
          | :no_window
          | :failed

  @type state :: %{
          status:
            :idle | :checking | :newest | :available | :downloading | :asking | :closing | :manual,
          version: String.t() | nil,
          notes: [String.t()],
          size: non_neg_integer(),
          percent: 0..100,
          problem: problem() | nil,
          checked_at: DateTime.t() | nil
        }

  @type notice :: {:updated, String.t()} | :failed

  @start %{
    status: :idle,
    version: nil,
    notes: [],
    size: 0,
    percent: 0,
    problem: nil,
    checked_at: nil
  }

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The version that is running."
  @spec running_version() :: String.t()
  def running_version, do: :notepad |> Application.spec(:vsn) |> to_string()

  @doc "How far it is."
  @spec state() :: state()
  def state, do: call(:state, @start)

  @doc "Sends `{:updates, state}` to the calling process on every change."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Notepad.PubSub, @topic)

  @doc "Looks for a new version."
  @spec check(Notepad.Accounts.User.t()) :: :ok | {:error, :forbidden | :not_running}
  def check(user), do: allowed(user, :check)

  @doc "Downloads the version that was found, and installs it."
  @spec install(Notepad.Accounts.User.t()) :: :ok | {:error, :forbidden | :not_running}
  def install(user), do: allowed(user, {:install, %{id: user.id, username: user.username}})

  @doc "Stops the download."
  @spec cancel(Notepad.Accounts.User.t()) :: :ok | {:error, :forbidden | :not_running}
  def cancel(user), do: allowed(user, :cancel)

  @doc "What the sign-in page tells about the last update, until someone signs in."
  @spec notice() :: notice() | nil
  def notice, do: call(:notice, nil)

  @doc "Someone signed in, and has seen the notice."
  @spec seen() :: :ok
  def seen, do: call(:seen, :ok)

  defp allowed(user, request) do
    with :ok <- Authz.authorize(user, :update_app), do: call(request, {:error, :not_running})
  end

  # The app works as usual without this process.
  defp call(request, otherwise) do
    GenServer.call(__MODULE__, request)
  catch
    :exit, _reason -> otherwise
  end

  ## The process

  @impl true
  def init(opts) do
    window? = Keyword.get(opts, :window?, false)

    if window? do
      # Subscribing links us to the link's registry; Notepad.Desktop says so when it goes.
      Process.flag(:trap_exit, true)
      :ok = ElixirKit.PubSub.subscribe(@from_window)
    end

    {:ok,
     %{window?: window?, shown: @start, found: nil, dir: nil, by: nil, task: nil, notice: nil},
     {:continue, :finish}}
  end

  @impl true
  def handle_continue(:finish, data), do: {:noreply, finish_last(data)}

  @impl true
  def handle_call(:state, _from, data), do: {:reply, data.shown, data}
  def handle_call(:notice, _from, data), do: {:reply, data.notice, data}
  def handle_call(:seen, _from, data), do: {:reply, :ok, %{data | notice: nil}}

  def handle_call(:check, _from, %{shown: %{status: status}} = data)
      when status in [:idle, :newest, :available, :manual] do
    data = forget(data)
    {:reply, :ok, data |> run(&look/0, :check) |> show(%{@start | status: :checking})}
  end

  def handle_call({:install, by}, _from, %{shown: %{status: :available}} = data) do
    data = %{data | by: by, dir: data.dir || new_dir()}
    {{manifest, bytes, signature}, dir, me} = {data.found, data.dir, self()}

    work = fn ->
      with :ok <- Download.keep(dir, bytes, signature),
           :ok <- Download.installer(manifest, dir, &send(me, {:received, &1})),
           do: backup()
    end

    {:reply, :ok,
     data |> run(work, :install) |> show(%{status: :downloading, percent: 0, problem: nil})}
  end

  def handle_call(:cancel, _from, %{shown: %{status: :downloading}} = data) do
    Task.shutdown(elem(data.task, 0), :brutal_kill)
    {:reply, :ok, %{data | task: nil} |> delete_dir() |> show(%{status: :available})}
  end

  # A button that was pressed twice, or on an old page.
  def handle_call(_request, _from, data), do: {:reply, :ok, data}

  @impl true
  def handle_info({:received, bytes}, %{shown: %{status: :downloading} = shown} = data) do
    percent = min(100, div(bytes * 100, max(shown.size, 1)))
    {:noreply, if(percent == shown.percent, do: data, else: show(data, %{percent: percent}))}
  end

  def handle_info({ref, result}, %{task: {%Task{ref: ref}, kind}} = data) do
    Process.demonitor(ref, [:flush])
    {:noreply, done(kind, result, %{data | task: nil})}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: {%Task{ref: ref}, kind}} = data) do
    Logger.error("the update stopped (#{kind}): #{inspect(reason)}")
    {:noreply, done(kind, {:error, :failed}, %{data | task: nil})}
  end

  # The window tells how the installing goes.
  def handle_info("state " <> word, %{shown: %{status: status}} = data)
      when status in [:asking, :closing, :manual],
      do: {:noreply, from_window(word, data)}

  # The window was opened again after an update that did not work.
  def handle_info("failed " <> word, data) do
    {dir, pending} = Enum.find(pending(), {nil, %{}}, fn {_dir, p} -> p["manual"] != true end)
    log(:failed, who(pending), pending["to"], word)
    if dir, do: File.rm_rf(dir)
    {:noreply, %{data | notice: :failed}}
  end

  def handle_info(_message, data), do: {:noreply, data}

  ## Steps

  defp run(data, work, kind),
    do: %{data | task: {Task.Supervisor.async_nolink(Notepad.TaskSupervisor, work), kind}}

  # An answer can come at once, above all when there is no connection. Then the page would
  # change too fast to see that anything happened.
  defp look do
    ends = System.monotonic_time(:millisecond) + Application.fetch_env!(:notepad, :update_look_ms)
    result = Download.manifest()
    Process.sleep(max(0, ends - System.monotonic_time(:millisecond)))
    result
  end

  defp done(:check, {:ok, manifest, bytes, signature}, data) do
    if Manifest.newer?(manifest.version, running_version()) do
      show(%{data | found: {manifest, bytes, signature}}, %{
        status: :available,
        version: manifest.version,
        notes: manifest.notes,
        size: manifest.size,
        checked_at: DateTime.utc_now()
      })
    else
      show(data, %{status: :newest, checked_at: DateTime.utc_now()})
    end
  end

  defp done(:check, {:error, problem}, data),
    do: show(data, %{status: :idle, problem: problem, checked_at: DateTime.utc_now()})

  defp done(:install, :ok, %{window?: false} = data),
    do: show(data, %{status: :available, problem: :no_window})

  defp done(:install, :ok, data) do
    case hand_over(data, false) do
      :ok ->
        ElixirKit.PubSub.broadcast(
          @to_window,
          Jason.encode!(%{dir: data.dir, version: data.shown.version})
        )

        show(data, %{status: :asking, percent: 100})

      {:error, _reason} ->
        done(:install, {:error, :disk}, data)
    end
  end

  defp done(:install, {:error, problem}, data),
    do: data |> delete_dir() |> show(%{status: :available, problem: problem})

  # The data may be changed by the new version, so there is always a copy from today.
  defp backup do
    case Daily.run() do
      {:error, _reason} -> {:error, :backup}
      _ -> :ok
    end
  end

  defp from_window("closing", data), do: show(data, %{status: :closing})

  # No program on this computer can ask for the password: an administrator types a command.
  defp from_window("no-agent", data) do
    case hand_over(data, true) do
      :ok -> show(data, %{status: :manual})
      {:error, _reason} -> again(data, :disk)
    end
  end

  defp from_window("refused", data), do: again(data, :refused)
  defp from_window("open-elsewhere", data), do: again(data, :open_elsewhere)
  defp from_window("cancelled", data), do: again(data, :cancelled)

  defp from_window(word, data) do
    log(:failed, data.by, data.shown.version, word)
    problem = if word == "invalid", do: :damaged, else: :failed
    data |> delete_dir() |> show(%{status: :available, problem: problem})
  end

  # Nothing was changed. The download stays, for another try.
  defp again(data, problem) do
    File.rm(pending_file(data.dir))
    show(data, %{status: :available, problem: problem})
  end

  defp show(data, changes) do
    data = %{data | shown: Map.merge(data.shown, changes)}
    Phoenix.PubSub.local_broadcast(Notepad.PubSub, @topic, {:updates, data.shown})
    data
  end

  ## The folder of an update

  defp updates_dir, do: Path.join(Application.fetch_env!(:notepad, :data_dir), "updates")

  defp new_dir,
    do: Path.join(updates_dir(), Base.encode16(:crypto.strong_rand_bytes(8), case: :lower))

  defp pending_file(dir), do: Path.join(dir, "pending.json")

  # Before another check. What an administrator still has to install stays.
  defp forget(%{shown: %{status: :manual}} = data), do: %{data | dir: nil, found: nil}
  defp forget(data), do: %{delete_dir(data) | found: nil}

  defp delete_dir(%{dir: nil} = data), do: data

  defp delete_dir(data) do
    File.rm_rf(data.dir)
    %{data | dir: nil}
  end

  defp hand_over(%{by: by} = data, manual?) do
    File.write(
      pending_file(data.dir),
      Jason.encode!(%{
        user_id: by.id,
        username: by.username,
        from: running_version(),
        to: data.shown.version,
        manual: manual?
      })
    )
  end

  # The updates that wait to be installed, newest first.
  defp pending do
    for file <- Path.wildcard(pending_file(Path.join(updates_dir(), "*"))),
        {:ok, text} <- [File.read(file)],
        {:ok, %{"to" => to} = pending} <- [Jason.decode(text)],
        Manifest.version?(to) do
      {Path.dirname(file), pending}
    end
    |> Enum.sort_by(fn {dir, _} -> modified(dir) end, :desc)
  end

  defp modified(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> stat.mtime
      {:error, _reason} -> 0
    end
  end

  # After a start: is this the version that somebody updated to?
  defp finish_last(data) do
    done =
      Enum.filter(pending(), fn {_dir, %{"to" => to}} ->
        not Manifest.newer?(to, running_version())
      end)

    updated? =
      done
      |> Enum.map(fn {dir, pending} ->
        # Another window may start at the same moment: only one of them can delete it.
        mine? = File.rm(pending_file(dir)) == :ok
        File.rm_rf(dir)
        ours? = mine? and pending["to"] == running_version()
        if ours?, do: log(:updated, who(pending), pending["to"], pending["from"])
        ours?
      end)
      |> Enum.any?()

    for dir <- Path.wildcard(Path.join(updates_dir(), "*")),
        System.os_time(:second) - modified(dir) > @leftover_after_s,
        do: File.rm_rf(dir)

    if updated?, do: %{data | notice: {:updated, running_version()}}, else: data
  end

  defp who(%{"user_id" => id, "username" => name}) when is_integer(id) and is_binary(name),
    do: %{id: id, username: name}

  defp who(_pending), do: :system

  defp log(:updated, who, to, from) do
    from = if Manifest.version?(from), do: from
    Audit.log(who, "app_updated", details: %{"from" => from, "to" => to})
  end

  defp log(:failed, who, to, word) do
    Logger.error("the update to #{to} did not work: #{inspect(word)}")
    Audit.log(who, "app_update_failed", details: %{"from" => running_version(), "to" => to})
  end
end
