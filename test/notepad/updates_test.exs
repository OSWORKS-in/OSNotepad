defmodule Notepad.UpdatesTest do
  # Uses the one process of the app, and the name of the real link.
  use Notepad.DataCase, async: false

  import ExUnit.CaptureLog
  import Notepad.UpdateFixtures
  alias Notepad.{Audit.Entry, Updates}

  @shell __MODULE__.Shell
  @installer String.duplicate("installer ", 1000)

  setup do
    Updates.subscribe()
    %{user: user_fixture()}
  end

  # Stands in for the desktop window, at the other end of a real link.
  defp start_with_window do
    Process.flag(:trap_exit, true)
    start_supervised!({ElixirKit.PubSub, listen: "tcp://127.0.0.1:0", name: @shell})
    ElixirKit.PubSub.subscribe(@shell, "update")
    start_supervised!({ElixirKit.PubSub, connect: ElixirKit.PubSub.url(@shell)})
    start_updates(window?: true)
  end

  defp say(word), do: ElixirKit.PubSub.broadcast(@shell, "update-state", word)

  defp wait_for(status) do
    assert_receive {:updates, %{status: ^status} = state}, 2_000
    state
  end

  defp found(user) do
    :ok = Updates.check(user)
    wait_for(:available)
  end

  # Up to the moment when the computer asks for its password.
  defp asking(user) do
    start_with_window()
    serve_release("99.0.0", @installer)
    found(user)
    :ok = Updates.install(user)
    wait_for(:asking)
    assert_receive json when is_binary(json)
    Jason.decode!(json)
  end

  defp entries(action), do: Repo.all(from e in Entry, where: e.action == ^action)

  defp waiting_update(name, changes) do
    dir = Path.join(folder(), name)
    File.mkdir_p!(dir)

    pending =
      Map.merge(
        %{"from" => "0.0.1", "to" => Updates.running_version(), "manual" => false},
        changes
      )

    File.write!(Path.join(dir, "pending.json"), Jason.encode!(pending))
    dir
  end

  describe "looking for a new version" do
    test "connects to nothing until someone asks", %{user: user} do
      serve_release("99.0.0", @installer)
      start_updates()
      assert Updates.state().status == :idle
      refute_received {:asked, _path}

      state = found(user)
      assert %{version: "99.0.0", notes: ["Something new"], problem: nil} = state
      assert_received {:asked, "/latest/osnotepad-update.json"}
      assert_received {:asked, "/latest/osnotepad-update.json.sig"}
      refute_received {:asked, _path}, "the installer is not downloaded yet"
    end

    test "offers neither the same version nor an older one", %{user: user} do
      start_updates()

      for version <- [Updates.running_version(), "0.0.1"] do
        serve_release(version, @installer)
        Updates.check(user)
        wait_for(:newest)
        Updates.install(user)
        assert Updates.state().status == :newest
      end
    end

    test "says what is wrong", %{user: user} do
      start_updates()
      manifest = manifest("99.0.0", @installer)
      there = "/latest/osnotepad-update.json"

      for {files, problem} <- [
            {%{}, :nothing_yet},
            {%{there => &Plug.Conn.send_resp(&1, 500, "an error")}, :service},
            {%{there => manifest}, :service},
            {%{there => manifest, (there <> ".sig") => sign("another")}, :invalid},
            {%{there => String.duplicate("a", 70_000)}, :damaged},
            {%{there => &Req.Test.transport_error(&1, :econnrefused)}, :offline}
          ] do
        serve(files)
        Updates.check(user)
        assert %{problem: nil, checked_at: nil} = wait_for(:checking)
        assert %{problem: ^problem, checked_at: %DateTime{}} = wait_for(:idle)
      end
    end

    test "says when it looked, whatever it found", %{user: user} do
      start_updates()
      assert %{checked_at: nil} = Updates.state()

      for {version, status} <- [{"99.0.0", :available}, {Updates.running_version(), :newest}] do
        serve_release(version, @installer)
        Updates.check(user)
        assert %{checked_at: nil} = wait_for(:checking)
        assert %{checked_at: %DateTime{}} = wait_for(status)
      end
    end

    test "looks long enough to be seen, also when the answer comes at once", %{user: user} do
      Application.put_env(:notepad, :update_look_ms, 150)
      on_exit(fn -> Application.put_env(:notepad, :update_look_ms, 0) end)
      start_updates()
      serve(%{})

      Updates.check(user)
      wait_for(:checking)
      started = System.monotonic_time(:millisecond)
      wait_for(:idle)
      assert System.monotonic_time(:millisecond) - started >= 100
    end

    test "says so when it cannot start", %{user: user} do
      start_updates()
      stop_supervised!(Updates)

      for request <- [&Updates.check/1, &Updates.install/1, &Updates.cancel/1],
          do: assert(request.(user) == {:error, :not_running})
    end

    test "follows the page to another address, but only over HTTPS", %{user: user} do
      start_updates()
      manifest = manifest("99.0.0", @installer)

      moved = fn to ->
        &(&1 |> Plug.Conn.put_resp_header("location", to) |> Plug.Conn.send_resp(302, "moved"))
      end

      files = %{
        "/latest/osnotepad-update.json" => moved.("https://files.test/a.json"),
        "/latest/osnotepad-update.json.sig" => moved.("/latest/b.sig"),
        "/latest/b.sig" => sign(manifest),
        "/a.json" => manifest
      }

      serve(files)
      found(user)

      serve(%{
        files
        | "/latest/osnotepad-update.json" => moved.("http://files.test/a.json")
      })

      Updates.check(user)
      assert %{problem: :service} = wait_for(:idle)

      serve(%{"/latest/osnotepad-update.json" => moved.("/latest/osnotepad-update.json")})
      Updates.check(user)
      assert %{problem: :service} = wait_for(:idle)
    end

    test "is for active people only", %{user: user} do
      start_updates()
      serve_release("99.0.0", @installer)
      off = %{user | active: false}

      for request <- [&Updates.check/1, &Updates.install/1, &Updates.cancel/1],
          do: assert(request.(off) == {:error, :forbidden})

      refute_received {:asked, _path}
    end
  end

  describe "installing" do
    test "hands the checked download to the window", %{user: user} do
      assert %{"dir" => dir, "version" => "99.0.0"} = asking(user)
      assert Path.dirname(dir) == folder()
      assert File.read!(Path.join(dir, "osnotepad_99.0.0.bin")) == @installer

      json = File.read!(Path.join(dir, "osnotepad-update.json"))
      assert File.read!(Path.join(dir, "osnotepad-update.json.sig")) == sign(json)

      pending = dir |> Path.join("pending.json") |> File.read!() |> Jason.decode!()
      assert pending["user_id"] == user.id
      assert pending["from"] == Updates.running_version()
      assert pending["to"] == "99.0.0"

      say("state closing")
      wait_for(:closing)
    end

    test "makes today's backup first", %{user: user} do
      asking(user)
      assert Repo.get(Notepad.Setting, "last_auto_backup_date")
    end

    test "changes nothing when the password is refused, and can be tried again", %{user: user} do
      %{"dir" => dir} = asking(user)
      say("state refused")
      assert %{problem: :refused} = wait_for(:available)
      refute File.exists?(Path.join(dir, "pending.json"))
      assert entries("app_update_failed") == []

      # The file that is there already is used again.
      forget_requests()
      Updates.install(user)
      wait_for(:asking)
      refute_received {:asked, _path}
    end

    test "names the other reasons why nothing was changed", %{user: user} do
      asking(user)

      for {word, problem} <- [{"open-elsewhere", :open_elsewhere}, {"cancelled", :cancelled}] do
        say("state " <> word)
        assert %{problem: ^problem} = wait_for(:available)
        Updates.install(user)
        wait_for(:asking)
      end
    end

    test "leaves it to an administrator when no window can ask", %{user: user} do
      %{"dir" => dir} = asking(user)
      say("state no-agent")
      wait_for(:manual)
      assert File.read!(Path.join(dir, "pending.json")) =~ ~s("manual":true)

      # Another look does not take it away.
      Updates.check(user)
      wait_for(:available)
      assert File.exists?(Path.join(dir, "pending.json"))
    end

    test "logs an update that did not work", %{user: user} do
      %{"dir" => dir} = asking(user)

      log =
        capture_log(fn ->
          say("state invalid")
          assert %{problem: :damaged} = wait_for(:available)
        end)

      assert log =~ "99.0.0"
      refute File.exists?(dir)
      assert [%{user_id: id}] = entries("app_update_failed")
      assert id == user.id
    end

    test "refuses a file that is not the signed one, or is too long or too short", %{user: user} do
      start_updates()

      for content <- [
            String.replace(@installer, "i", "j"),
            @installer <> "more",
            "short"
          ] do
        serve_release("99.0.0", @installer, %{"/latest/osnotepad_99.0.0.bin" => content})
        found(user)
        Updates.install(user)
        wait_for(:downloading)
        assert %{problem: :damaged} = wait_for(:available)
        assert File.ls(folder()) in [{:ok, []}, {:error, :enoent}]
      end
    end

    test "can be stopped while it downloads", %{user: user} do
      start_updates()
      test = self()

      wait = fn _conn ->
        send(test, :downloading)
        Process.sleep(:infinity)
      end

      serve_release("99.0.0", @installer, %{"/latest/osnotepad_99.0.0.bin" => wait})
      found(user)
      Updates.install(user)
      assert_receive :downloading
      Updates.cancel(user)
      assert %{problem: nil} = wait_for(:available)
      assert File.ls(folder()) == {:ok, []}
    end

    test "needs the window", %{user: user} do
      start_updates()
      serve_release("99.0.0", @installer)
      found(user)
      Updates.install(user)
      wait_for(:downloading)
      assert %{problem: :no_window} = wait_for(:available)
    end
  end

  describe "the first start after an update" do
    # Makes the folder before the process starts.
    defp start_after(name, changes) do
      start_updates()
      stop_supervised!(Updates)
      dir = waiting_update(name, changes)
      start_supervised!(Updates)
      dir
    end

    test "logs it once, and says so until someone signs in", %{user: user} do
      dir = start_after("a", %{"user_id" => user.id, "username" => user.username})
      version = Updates.running_version()

      assert Updates.notice() == {:updated, version}
      assert [entry] = entries("app_updated")
      assert entry.user_id == user.id
      assert entry.details == %{"from" => "0.0.1", "to" => version}
      refute File.exists?(dir)

      Updates.seen()
      assert Updates.notice() == nil

      stop_supervised!(Updates)
      start_supervised!(Updates)
      assert Updates.notice() == nil
    end

    test "leaves an update that is not installed yet" do
      dir = start_after("b", %{"to" => "99.0.0", "manual" => true})
      assert Updates.notice() == nil
      assert File.exists?(dir)
      assert entries("app_updated") == []
    end

    test "deletes old leftovers" do
      start_updates()
      stop_supervised!(Updates)
      old = waiting_update("old", %{"to" => "99.0.0"})
      File.touch!(old, System.os_time(:second) - 4 * 24 * 60 * 60)
      start_supervised!(Updates)
      assert Updates.notice() == nil
      refute File.exists?(old)
    end

    test "is told by the window when it did not work", %{user: user} do
      start_with_window()

      dir =
        waiting_update("c", %{
          "to" => "99.0.0",
          "user_id" => user.id,
          "username" => user.username
        })

      capture_log(fn ->
        say("failed install")
        _ = wait_until(fn -> Updates.notice() == :failed end)
      end)

      assert [%{user_id: id, details: %{"to" => "99.0.0"}}] = entries("app_update_failed")
      assert id == user.id
      refute File.exists?(dir)
    end
  end

  # The message comes over a socket: asks again until it has arrived.
  defp wait_until(check, tries \\ 200) do
    cond do
      check.() ->
        :ok

      tries == 0 ->
        flunk("it did not happen")

      true ->
        receive do
        after
          10 -> wait_until(check, tries - 1)
        end
    end
  end

  # Forgets the requests so far.
  defp forget_requests do
    receive do
      {:asked, _path} -> forget_requests()
    after
      0 -> :ok
    end
  end
end
