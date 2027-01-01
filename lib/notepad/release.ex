defmodule Notepad.Release do
  @moduledoc """
  Tasks run from the installed release, outside the app: no window and no web
  server, only the database.

  ## The support recovery tool (change request D)

  Gives an Admin a temporary password when nobody can sign in as an Admin.
  It needs the computer's administrator rights, which the wrappers
  (`packaging/osnotepad`, `packaging/windows/recover-admin.cmd`) check
  before they start `recover_admin/1`.

  With no arguments it asks which Admin to recover. For OSWORKS technical
  support only; how to use it is in the internal support guide, not here.

  ## The log

  `logs/1` shows the app's encrypted log (`Notepad.LogFile`) to an Admin. The
  wrappers (`packaging/osnotepad`, `packaging/windows/logs.cmd`) check for the
  computer's administrator rights too, and ask for the username and password.
  They pass these on through standard input, where no other program can see them.
  """

  alias Notepad.{Accounts, LocalTime, LogFile, Repo}
  alias Notepad.Accounts.User

  @doc """
  Runs the recovery tool and stops the VM with its exit code: 0 when a
  temporary password was set, 1 when not, 2 for a usage error.
  """
  @spec recover_admin([String.t()]) :: :ok | no_return()
  def recover_admin(argv) do
    case run_recover_admin(argv) do
      0 -> :ok
      code -> System.halt(code)
    end
  end

  @doc """
  The recovery tool without stopping the VM; returns the exit code. Reads
  answers from standard input and writes to standard output.
  """
  @spec run_recover_admin([String.t()]) :: non_neg_integer()
  def run_recover_admin(argv) do
    case parse(argv) do
      :help ->
        IO.puts(usage())
        0

      :error ->
        IO.puts(:stderr, usage())
        2

      mode ->
        with_database(fn -> recover(mode) end)
    end
  end

  # Runs `fun` with only the database started.
  defp with_database(fun) do
    Application.load(:notepad)

    if database_missing?() do
      not_set_up()
    else
      # As at app start: keep the database files writable by the osnotepad group.
      Notepad.DataFiles.prepare_installed()

      {:ok, result, _apps} =
        Ecto.Migrator.with_repo(
          Repo,
          fn repo ->
            # An update that was installed but not opened yet.
            Ecto.Migrator.run(repo, :up, all: true, log: false)
            if Repo.exists?(User), do: fun.(), else: not_set_up()
          end,
          pool_size: Repo.migration_pool_size()
        )

      result
    end
  end

  defp parse([]), do: :interactive
  defp parse(["--user", name]) when name != "", do: {:existing, name}
  defp parse(["--new", name]) when name != "", do: {:new, name}
  defp parse([flag]) when flag in ["--help", "-h", "help"], do: :help
  defp parse(_), do: :error

  defp usage do
    """
    Usage: osnotepad recover-admin [--user NAME | --new NAME]

    Gives an Admin a temporary password and signs everyone out.
      (no options)   ask which Admin
      --user NAME    the Admin called NAME; switched back on if switched off
      --new NAME     a new Admin called NAME, only when no Admin can sign in
    """
  end

  # SQLite would otherwise create an empty database file.
  defp database_missing? do
    case Application.get_env(:notepad, Repo, [])[:database] do
      path when is_binary(path) -> not File.exists?(path)
      _ -> false
    end
  end

  defp not_set_up do
    IO.puts("OSNotepad has not been set up yet. Open it and create the first Admin.")
    1
  end

  defp recover(:interactive) do
    admins = Accounts.list_admins()
    can_add? = not Enum.any?(admins, & &1.active)

    IO.puts("Admins on this computer:\n")

    admins
    |> Enum.with_index(1)
    |> Enum.each(fn {admin, i} ->
      status = if admin.active, do: "", else: "  (switched off)"
      IO.puts("  #{i}. #{admin.username}#{status}")
    end)

    if can_add?, do: IO.puts("  n. A new Admin")
    IO.puts("")

    choices =
      case {length(admins), can_add?} do
        {0, _} -> "n"
        {1, false} -> "1"
        {1, true} -> "1 or n"
        {count, false} -> "1-#{count}"
        {count, true} -> "1-#{count} or n"
      end

    answer = ask("Which one? [#{choices}] ")

    cond do
      can_add? and answer in ["n", "N"] ->
        case ask("Username for the new Admin: ") do
          "" -> cancelled()
          name -> confirm({:new, name}, "Create the Admin #{name}")
        end

      admin = pick(admins, answer) ->
        confirm({:existing, admin.username}, "Give #{admin.username} a temporary password")

      true ->
        cancelled()
    end
  end

  defp recover(target), do: apply_recovery(target)

  defp pick(admins, answer) do
    case Integer.parse(answer) do
      {i, ""} when i >= 1 -> Enum.at(admins, i - 1)
      _ -> nil
    end
  end

  defp confirm(target, question) do
    if ask("#{question} and sign everyone out? [y/N] ") in ["y", "Y", "yes", "Yes"],
      do: apply_recovery(target),
      else: cancelled()
  end

  defp ask(prompt) do
    case IO.gets(prompt) do
      answer when is_binary(answer) -> String.trim(answer)
      _ -> ""
    end
  end

  defp cancelled do
    IO.puts("Nothing was changed.")
    1
  end

  defp apply_recovery({_, name} = target) do
    case Accounts.recover_admin(target, os_user()) do
      {:ok, user, temp} ->
        IO.puts("""

        #{user.username}'s temporary password:

            #{temp}

        It works once, until #{LocalTime.format(user.temporary_password_until)}.
        Everyone has been signed out. Sign in as #{user.username} with it, then
        choose a new password. This is recorded in the Activity log.
        """)

        0

      {:error, :not_found} ->
        IO.puts("There is no user called #{name}. Nothing was changed.")
        1

      {:error, :not_admin} ->
        IO.puts("#{name} is not an Admin. Nothing was changed.")
        1

      {:error, :admin_active} ->
        IO.puts(
          "An Admin can still sign in, so no new Admin was made. Recover one of them instead."
        )

        1

      {:error, %Ecto.Changeset{} = changeset} ->
        IO.puts("Could not create #{name}: #{errors(changeset)}. Nothing was changed.")
        1
    end
  end

  @shown 200

  @doc """
  Shows the log and stops the VM with its exit code: 0 when it was shown, 1 when
  not, 2 for a usage error.
  """
  @spec logs([String.t()]) :: :ok | no_return()
  def logs(argv) do
    case run_logs(argv) do
      0 -> :ok
      code -> System.halt(code)
    end
  end

  @doc "`logs/1` without stopping the VM; returns the exit code."
  @spec run_logs([String.t()]) :: non_neg_integer()
  def run_logs(argv) do
    case argv do
      [] -> with_database(fn -> show_logs(:last) end)
      ["--all"] -> with_database(fn -> show_logs(:all) end)
      _ -> logs_usage()
    end
  rescue
    # No password can be checked without the database.
    error in [Exqlite.Error, DBConnection.ConnectionError] ->
      note("The notes could not be opened, so the password cannot be checked.")
      note("Why OSNotepad stopped is in stops.log: #{log_dir()}")
      note(Exception.message(error))
      1
  end

  defp logs_usage do
    note("""
    Usage: osnotepad logs [--all]

    Shows OSNotepad's log. It asks for the username and password of an Admin.
      (no options)   the last #{@shown} entries
      --all          everything; add "> file.txt" to save it in a file\
    """)

    2
  end

  defp show_logs(which) do
    {username, password} = read_login()
    details = %{"shown" => if(which == :all, do: "all", else: "last #{@shown}")}

    case Accounts.check_log_reader(username, password, details) do
      {:ok, _user} ->
        {entries, unreadable} = LogFile.read(log_dir())
        entries = if which == :all, do: entries, else: Enum.take(entries, -@shown)
        Enum.each(entries, &IO.write(printable(&1)))
        if entries == [], do: note("The log is empty.")
        if unreadable > 0, do: note("#{unreadable} entries could not be read.")
        0

      {:error, {:locked, until}} ->
        note("Too many wrong passwords. Try again after #{LocalTime.format(until)}.")
        1

      {:error, :refused} ->
        note("The log was not opened. It needs the username and password of an active Admin,")
        note("who has already chosen their own password.")
        1
    end
  end

  # The wrapper sends one line: a mark, then the username and the password in
  # Base64, so that every letter arrives as it was typed on every system. A
  # console may add something before it.
  defp read_login do
    with line when is_binary(line) <- IO.gets(""),
         [_, username, password] <-
           Regex.run(~r{osnotepad-login:([A-Za-z0-9+/=]*):([A-Za-z0-9+/=]*)}, line),
         {:ok, username} <- Base.decode64(username),
         {:ok, password} <- Base.decode64(password),
         true <- String.valid?(username) and String.valid?(password) do
      {username, password}
    else
      _ -> {"", ""}
    end
  end

  # Messages do not go into a file that the log is saved to.
  defp note(text), do: IO.puts(:stderr, text)

  # An entry could otherwise send commands to the terminal.
  defp printable(text), do: String.replace(text, ~r/[^\P{C}\n\t]/u, "?")

  defp log_dir, do: Application.get_env(:notepad, :log_dir, "logs")

  defp errors(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Enum.reduce(opts, msg, fn {key, value}, acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
    |> Enum.map_join("; ", fn {field, msgs} -> "#{field} #{Enum.join(msgs, ", ")}" end)
  end

  # The person who ran the tool, for the log (CR-D3).
  defp os_user do
    Enum.find_value(~w(SUDO_USER USERNAME USER), "unknown", fn var ->
      case System.get_env(var) do
        value when value in [nil, ""] -> nil
        value -> value
      end
    end)
  end
end
