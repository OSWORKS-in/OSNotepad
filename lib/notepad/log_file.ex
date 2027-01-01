defmodule Notepad.LogFile do
  @moduledoc """
  The installed app's log of warnings and errors (a save that failed, and why).
  There is one for the computer, in the data folder, and it never holds the text
  of a note.

  There are two files:

    * `notepad.elog` has everything, and is encrypted. `osnotepad logs` shows it
      to an Admin who types their OSNotepad username and password
      (`Notepad.Release.logs/1`). Each entry is one line: a random nonce, the tag
      and the text, sealed with AES-256-GCM. The key is made from the app's own
      secret, because the app also writes here when nobody is signed in.
    * `stops.log` is plain text, and has only the time and a fixed sentence for
      each time the backend stopped or could not start (`stop/3`). Without it,
      nobody could find out why the notes do not open, because then no password
      can be checked either.

  Both are kept small: at most 4 files of 1 MB and of 100 kB.

  Up to 0.7.1 the log was plain text, `notepad.log`. Those files are encrypted
  and added when the app starts.
  """

  require Logger

  @name "notepad.elog"
  @old_name "notepad.log"
  @stops "stops.log"
  # The oldest first. `:logger_std_h` renames a full file to .0, .0 to .1 and so on.
  @suffixes [".2", ".1", ".0", ""]

  @key {__MODULE__, :key}
  @context "osnotepad log 1"
  @nonce 12
  @tag 16

  @handlers %{log: :notepad_file, stops: :notepad_stops}

  @doc """
  Starts writing to the files in `dir`, by default the installed app's folder.
  Does nothing without one, as in development.

  From then on the app no longer prints its log, which would be a plain copy.
  """
  @spec start(Path.t() | nil) :: :ok
  def start(dir \\ Application.get_env(:notepad, :log_dir)) do
    if dir && File.mkdir_p(dir) == :ok do
      use_key()
      take_over_old(dir)

      with :ok <- add(:log, dir, @name, 1_000_000, %{}),
           :ok <- add(:stops, dir, @stops, 100_000, %{filters: [stops: {&only_stops/2, nil}]}) do
        :logger.remove_handler(:default)
      else
        {:error, reason} -> Logger.error("the log file could not be opened: #{inspect(reason)}")
      end
    end

    :ok
  end

  defp add(kind, dir, name, max_bytes, more) do
    plain = Logger.Formatter.new(format: "$date $time [$level] $message\n")

    config = %{
      level: :warning,
      formatter: {__MODULE__, %{kind: kind, plain: plain}},
      config: %{
        file: String.to_charlist(Path.join(dir, name)),
        max_no_bytes: max_bytes,
        max_no_files: 3,
        compress_on_rotate: false
      }
    }

    :logger.add_handler(@handlers[kind], :logger_std_h, Map.merge(config, more))
  end

  @doc """
  Logs that the backend stopped or could not start. `message` goes to the
  encrypted log, `sentence` to the plain one too: it must not hold a name, a
  path or anything a person typed.
  """
  @spec stop(Logger.level(), String.t(), String.t()) :: :ok
  def stop(level, message, sentence), do: Logger.log(level, message, stop: sentence)

  @doc "Waits until all that was logged is in the files, before the VM halts."
  @spec sync() :: :ok
  def sync do
    Enum.each(Map.values(@handlers), &:logger_std_h.filesync/1)
  end

  @doc false
  def only_stops(%{meta: %{stop: sentence}} = event, _) when is_binary(sentence), do: event
  def only_stops(_event, _), do: :stop

  # Called by Erlang's logger for each event. It must not raise: the logger would
  # then write the event itself, as plain text.
  @doc false
  def format(%{meta: meta} = event, %{kind: :stops, plain: {module, config}}) do
    module.format(%{event | msg: {:string, meta.stop}}, config)
  end

  def format(event, %{kind: :log, plain: {module, config}}) do
    text =
      case :unicode.characters_to_binary(module.format(event, config)) do
        text when is_binary(text) -> text
        other -> inspect(other)
      end

    [seal(text), ?\n]
  rescue
    _ -> ""
  catch
    _, _ -> ""
  end

  @doc """
  The entries of the log in `dir`, the oldest first, and how many lines could not
  be read: damaged, changed, or written with the secret of an earlier install.
  """
  @spec read(Path.t()) :: {[String.t()], non_neg_integer()}
  def read(dir) do
    use_key()
    take_over_old(dir)

    lines =
      Enum.flat_map(@suffixes, fn suffix ->
        case File.read(Path.join(dir, @name <> suffix)) do
          {:ok, data} -> String.split(data, "\n", trim: true)
          {:error, _} -> []
        end
      end)

    entries = Enum.map(lines, &open/1)
    {Enum.reject(entries, &(&1 == :error)), Enum.count(entries, &(&1 == :error))}
  end

  # The plain log of 0.7.1 and before. Each file is deleted only once its lines
  # are in the encrypted one.
  defp take_over_old(dir) do
    for suffix <- @suffixes, old = Path.join(dir, @old_name <> suffix), File.regular?(old) do
      with {:ok, data} <- File.read(old),
           lines = String.split(data, "\n", trim: true),
           sealed = Enum.map(lines, &[seal(&1 <> "\n"), ?\n]),
           :ok <- File.write(Path.join(dir, @name <> suffix), sealed, [:append, :sync]),
           :ok <- File.rm(old) do
        :ok
      else
        {:error, reason} ->
          Logger.warning("could not take over the log #{old}: #{inspect(reason)}")
      end
    end

    :ok
  end

  # The key is kept out of the handler's settings, which Erlang prints when a
  # handler fails.
  defp use_key do
    secret = Application.fetch_env!(:notepad, NotepadWeb.Endpoint)[:secret_key_base]
    :persistent_term.put(@key, :crypto.mac(:hmac, :sha256, secret, @context))
  end

  defp seal(text) do
    key = :persistent_term.get(@key)
    nonce = :crypto.strong_rand_bytes(@nonce)

    {sealed, tag} =
      :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, text, @context, @tag, true)

    Base.encode64(nonce <> tag <> sealed)
  end

  defp open(line) do
    key = :persistent_term.get(@key)

    with {:ok, <<nonce::binary-@nonce, tag::binary-@tag, sealed::binary>>} <- Base.decode64(line),
         text when is_binary(text) <-
           :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, sealed, @context, tag, false) do
      text
    else
      _ -> :error
    end
  end
end
