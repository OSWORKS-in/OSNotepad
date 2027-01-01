defmodule Notepad.ReleaseTest do
  @moduledoc "The support recovery tool (change request D)."
  use Notepad.DataCase

  import ExUnit.CaptureIO

  alias Notepad.{Accounts, Release, Repo}
  alias Notepad.Accounts.{TempPassword, User}
  alias Notepad.Audit.Entry

  defp run(argv, input \\ "") do
    capture_io(input, fn -> send(self(), {:code, Release.run_recover_admin(argv)}) end)
    |> then(fn out ->
      assert_received {:code, code}
      {code, out}
    end)
  end

  defp temp_in(out) do
    [temp] = Regex.run(~r/[A-Z]{4,6}-[2-9]{4}-[A-Z]{4,6}/, out)
    temp
  end

  test "says so when OSNotepad has not been set up" do
    assert {1, out} = run(["--user", "anyone"])
    assert out =~ "has not been set up yet"
  end

  test "--user gives that Admin a temporary password" do
    admin = admin_fixture(%{"username" => "boss"})
    Repo.update_all(from(u in User, where: u.id == ^admin.id), set: [active: false])

    assert {0, out} = run(["--user", "boss"])
    temp = temp_in(out)
    assert temp =~ TempPassword.format()
    assert out =~ "Everyone has been signed out."
    assert {:ok, %User{active: true}} = Accounts.authenticate("boss", temp)
    assert Repo.get_by!(Entry, action: "admin_recovery").details["username"] == "boss"
  end

  test "refuses a user who is not an Admin" do
    admin_fixture()
    user_fixture(%{"username" => "ravi"})
    assert {1, out} = run(["--user", "ravi"])
    assert out =~ "not an Admin"
    refute Repo.get_by!(User, username: "ravi").must_change_password
  end

  test "--new is refused while an Admin is active" do
    admin_fixture()
    assert {1, out} = run(["--new", "rescue"])
    assert out =~ "An Admin can still sign in"
    refute Repo.get_by(User, username: "rescue")
  end

  test "asks which Admin, then for confirmation" do
    admin_fixture(%{"username" => "anu"})
    admin_fixture(%{"username" => "boss"})

    assert {0, out} = run([], "2\ny\n")
    assert out =~ "1. anu"
    assert out =~ "2. boss"
    # A new Admin is offered only when no Admin can sign in.
    refute out =~ "n. A new Admin"
    assert {:ok, %User{username: "boss"}} = Accounts.authenticate("boss", temp_in(out))
  end

  test "changes nothing unless confirmed" do
    admin_fixture(%{"username" => "boss"})
    assert {1, out} = run([], "1\n\n")
    assert out =~ "Nothing was changed."
    refute Repo.get_by!(User, username: "boss").must_change_password
  end

  test "offers a new Admin when every Admin is switched off" do
    admin = admin_fixture(%{"username" => "boss"})
    Repo.update_all(from(u in User, where: u.id == ^admin.id), set: [active: false])

    assert {0, out} = run([], "n\nrescue\ny\n")
    assert out =~ "boss  (switched off)"
    assert {:ok, %User{role: :admin}} = Accounts.authenticate("rescue", temp_in(out))
  end

  test "explains its options" do
    assert {0, out} = run(["--help"])
    assert out =~ "Usage: osnotepad recover-admin"

    err =
      capture_io(:stderr, fn -> send(self(), {:code, Release.run_recover_admin(["--what"])}) end)

    assert_received {:code, 2}
    assert err =~ "Usage:"
  end

  describe "logs" do
    setup do
      dir = tmp_folder("release-logs")
      Application.put_env(:notepad, :log_dir, dir)
      on_exit(fn -> Application.delete_env(:notepad, :log_dir) end)
      # An earlier version's plain log is taken over when it is read.
      File.write!(Path.join(dir, "notepad.log"), Enum.map(1..250, &"entry #{&1}\n"))
      :ok
    end

    defp login(username, password) do
      "osnotepad-login:#{Base.encode64(username)}:#{Base.encode64(password)}\n"
    end

    # {exit code, the log, the messages}
    defp logs(argv, input) do
      err =
        capture_io(:stderr, fn ->
          out = capture_io(input, fn -> send(self(), {:code, Release.run_logs(argv)}) end)
          send(self(), {:out, out})
        end)

      assert_received {:code, code}
      assert_received {:out, out}
      {code, out, err}
    end

    test "an Admin sees the last entries, or all of them" do
      admin_fixture(%{"username" => "boss"})

      assert {0, out, ""} = logs([], login("Boss", valid_password()))
      assert out |> String.split("\n", trim: true) |> length() == 200
      assert out =~ "entry 250\n"
      refute out =~ "entry 50\n"

      # Something a console added before the line does no harm.
      assert {0, out, ""} = logs(["--all"], "***" <> login("boss", valid_password()))
      assert out =~ "entry 1\n"

      assert ["all", "last 200"] =
               Repo.all(from(e in Entry, where: e.action == "logs_opened"))
               |> Enum.map(& &1.details["shown"])
               |> Enum.sort()
    end

    test "nobody else sees anything, and all get the same message" do
      admin_fixture(%{"username" => "boss"})
      user_fixture(%{"username" => "ravi"})
      old = admin_fixture(%{"username" => "old"})
      Repo.update_all(from(u in User, where: u.id == ^old.id), set: [active: false])

      answers =
        for input <- [
              login("boss", "wrong"),
              login("ravi", valid_password()),
              login("old", valid_password()),
              login("nobody", valid_password()),
              "",
              "boss\n"
            ] do
          logs([], input)
        end

      assert [{1, "", message}] = Enum.uniq(answers)
      assert message =~ "The log was not opened."

      reasons =
        Repo.all(
          from(e in Entry, where: e.action == "logs_refused", select: {e.username, e.details})
        )
        |> Map.new(fn {name, details} -> {name, details["reason"]} end)

      assert %{"boss" => "wrong password", "ravi" => "not an Admin", "old" => "deactivated"} =
               reasons
    end

    test "a temporary password does not open it, and still signs in" do
      admin = admin_fixture(%{"username" => "boss"})
      {:ok, _, temp} = Accounts.recover_admin({:existing, admin.username}, "tech")

      assert {1, "", _} = logs([], login("boss", temp))
      assert {:ok, %User{}} = Accounts.authenticate("boss", temp)
    end

    test "wrong passwords count together with those at sign-in" do
      admin_fixture(%{"username" => "boss"})
      for _ <- 1..3, do: Accounts.authenticate("boss", "wrong")
      assert {1, "", _} = logs([], login("boss", "wrong"))
      assert {1, "", message} = logs([], login("boss", "wrong"))
      assert message =~ "Too many wrong passwords."

      assert {1, "", ^message} = logs([], login("boss", valid_password()))
      assert {:error, {:locked, _}} = Accounts.authenticate("boss", valid_password())
    end

    test "explains its options, and asks for nothing" do
      assert {2, "", message} = logs(["--what"], "")
      assert message =~ "Usage: osnotepad logs"
    end

    test "an entry cannot send commands to the terminal" do
      admin_fixture(%{"username" => "boss"})
      dir = Application.get_env(:notepad, :log_dir)
      File.write!(Path.join(dir, "notepad.log"), "red \e[31m\ttext \u202E é\n")
      assert {0, "red ?[31m\ttext ? é\n", ""} = logs([], login("boss", valid_password()))
    end
  end

  # CR-D1: the wrapper refuses to run without administrator rights.
  test "osnotepad recover-admin and logs need administrator rights" do
    {uid, 0} = System.cmd("id", ["-u"])

    if String.trim(uid) != "0" do
      script = Path.expand("../../packaging/osnotepad", __DIR__)

      for command <- ["recover-admin", "logs"] do
        assert {out, 1} = System.cmd("sh", [script, command], stderr_to_stdout: true)
        assert out =~ "Run it with administrator rights"
      end
    end
  end
end
