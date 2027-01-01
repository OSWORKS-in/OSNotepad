defmodule Notepad.Desktop do
  @moduledoc """
  The link between the backend and the Tauri desktop shell.

  When the backend was started by the shell, `ElixirKit.PubSub` is connected.
  This process then tells the shell which port the web server really listens
  on (the release binds port 0, so the OS picks a free one) and stops the
  backend when the shell asks it to.

  The "ready" message also carries the launch token the shell gave us. The
  shell opens its window only when the token matches, so another local
  program that connects to the shell's PubSub port first cannot point the
  window at a server of its own.

  It also watches the link: when it closes, nobody is left to use the backend,
  so it stops. Why the backend stops is always written to the log, unless the
  person just closed the window. A new backend that takes the place of one that
  stopped is told by the shell how the old one ended, and logs that too. So does the
  backend of a window that was opened again after the one before it crashed.

  When the backend runs on its own (tests, `mix phx.server`), it does nothing.
  """

  use GenServer
  require Logger
  alias Notepad.LogFile

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    if Keyword.get(opts, :window?, false) do
      # Subscribing links us to the link's registry. When it goes, we must live on
      # to say why.
      Process.flag(:trap_exit, true)
      # Also says so when the link is already gone.
      link = Process.monitor(ElixirKit.PubSub)
      subscribe(["shutdown", "restarted", "reopened"])
      {:ok, port} = Keyword.get_lazy(opts, :port, &port/0)
      token = Application.get_env(:notepad, :launch_token)
      ElixirKit.PubSub.broadcast("ready", Jason.encode!(%{port: port, token: token}))
      Logger.info("desktop shell connected; web server on 127.0.0.1:#{port}")
      {:ok, %{link: link, stop: Keyword.get(opts, :stop, &System.stop/0)}}
    else
      :ignore
    end
  end

  defp subscribe(topics) do
    Enum.each(topics, &ElixirKit.PubSub.subscribe/1)
  rescue
    # The link closed a moment ago; the monitor says so next.
    ArgumentError -> :ok
  end

  @impl true
  def handle_info("shutdown", state) do
    Logger.info("desktop shell asked the backend to stop")
    stop(state)
  end

  def handle_info("restarted " <> how, state) do
    sentence = "started again, because the backend before this one stopped"
    LogFile.stop(:warning, "#{sentence} (#{short(how)})", sentence <> exit_status(how))
    {:noreply, state}
  end

  def handle_info("reopened", state) do
    sentence = "opened again, because the window before this one crashed"
    LogFile.stop(:warning, sentence, sentence)
    {:noreply, state}
  end

  def handle_info({:DOWN, link, :process, _pid, reason}, %{link: link} = state) do
    if not stopping?() do
      sentence = "the backend stops: the connection to the window closed"
      LogFile.stop(:warning, "#{sentence} (#{short(inspect(reason))})", sentence)
    end

    stop(state)
  end

  def handle_info(_other, state), do: {:noreply, state}

  defp stop(state) do
    Application.put_env(:notepad, :stopping, true)
    state.stop.()
    {:noreply, state}
  end

  @doc "True once this process has asked the backend to stop, and why is known."
  @spec stopping?() :: boolean()
  def stopping?, do: Application.get_env(:notepad, :stopping, false)

  # For the log that anyone with administrator rights can read: a number, or nothing.
  defp exit_status(how) do
    if how =~ ~r/\A(exit status|exit code|signal): [\w ():,-]{1,60}\z/, do: " (#{how})", else: ""
  end

  # One short line for the log.
  defp short(text), do: text |> String.replace(~r/[^\x20-\x7e]+/, " ") |> String.slice(0, 100)

  @doc """
  The desktop's system: `"windows"`, `"macos"` or `"linux"`. The backend always
  runs on the computer whose window shows it, so its own system is the answer.
  """
  @spec os() :: String.t()
  def os, do: os_name(:os.type())

  @doc false
  def os_name({:win32, _}), do: "windows"
  def os_name({:unix, :darwin}), do: "macos"
  def os_name({:unix, _}), do: "linux"

  @doc "Returns the port the web server is listening on."
  @spec port() :: {:ok, :inet.port_number()} | {:error, term()}
  def port do
    case NotepadWeb.Endpoint.server_info(:http) do
      {:ok, {_ip, port}} -> {:ok, port}
      other -> {:error, other}
    end
  end
end
