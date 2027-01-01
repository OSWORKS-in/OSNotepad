defmodule NotepadWeb.UpdatesLiveTest do
  @moduledoc "The page that looks for a new version, and what the sign-in page says after it."
  # Uses the one update process of the app.
  use NotepadWeb.ConnCase, async: false

  import Notepad.UpdateFixtures
  import Phoenix.LiveViewTest
  alias Notepad.Updates

  @installer String.duplicate("installer ", 1000)

  defp wait_for(view, status) do
    assert_receive {:updates, %{status: ^status}}, 2_000
    # The page gets the same message: this waits until it was handled.
    _ = :sys.get_state(view.pid)
    assert has_element?(view, "#update-status[data-status=#{status}]")
  end

  for {role, setup} <- [{"a User", :signed_in_user}, {"an Admin", :signed_in_admin}] do
    describe "as #{role}" do
      setup setup

      setup do
        Updates.subscribe()
        :ok
      end

      test "the menu leads to the page, which looks at once", %{conn: conn} do
        start_updates()
        serve_release("99.0.0", @installer)
        {:ok, view, _html} = live(conn, ~p"/")
        refute_received {:asked, _path}

        {:ok, view, _html} =
          view
          |> element("#account-menu #nav-updates")
          |> render_click()
          |> follow_redirect(conn)

        wait_for(view, :available)
        assert has_element?(view, "#account-menu #nav-updates[aria-current=page]")
        assert has_element?(view, "#update-available", "99.0.0")
        assert has_element?(view, "#update-notes li", "Something new")
        assert has_element?(view, "#update-install")
      end

      test "loading the page does not look", %{conn: conn} do
        start_updates()
        serve_release("99.0.0", @installer)
        {:ok, view, _html} = live(conn, ~p"/updates")
        assert has_element?(view, "#update-check")
        refute has_element?(view, "#update-install")
        refute_received {:asked, _path}
      end
    end
  end

  describe "the steps" do
    setup :signed_in_user

    setup do
      Updates.subscribe()
      start_updates()
      :ok
    end

    test "says that this is the newest version", %{conn: conn} do
      serve_release(Updates.running_version(), @installer)
      {:ok, view, _html} = live(conn, ~p"/updates")
      view |> element("#update-check") |> render_click()
      wait_for(view, :newest)
      assert has_element?(view, "#update-newest[data-kind=success]", Updates.running_version())
      assert has_element?(view, "#update-checked", "Today")
      refute has_element?(view, "#update-install")
    end

    test "says what went wrong, and lets you try again", %{conn: conn} do
      serve(%{})
      {:ok, view, _html} = live(conn, ~p"/updates")
      refute has_element?(view, "#update-checked")
      view |> element("#update-check") |> render_click()
      wait_for(view, :idle)
      assert has_element?(view, "#update-problem[data-kind=info]")
      assert has_element?(view, "#update-checked")
      assert has_element?(view, "#update-check:not([disabled])")
    end

    test "every press of the button can be seen", %{conn: conn} do
      test = self()

      # Without an answer until the test says so.
      wait = fn conn ->
        send(test, {:looking, self()})
        assert_receive :answer, 2_000
        Plug.Conn.send_resp(conn, 404, "no such file")
      end

      serve(%{"/latest/osnotepad-update.json" => wait})
      {:ok, view, _html} = live(conn, ~p"/updates")

      # The second time ends as the first one did.
      for label <- ["Check for updates", "Check again"] do
        assert has_element?(view, "#update-check:not([disabled])", label)
        view |> element("#update-check") |> render_click()
        assert_receive {:looking, pid}, 2_000
        wait_for(view, :checking)
        assert has_element?(view, "#update-check[disabled]", "Checking…")
        refute has_element?(view, "#update-problem")
        refute has_element?(view, "#update-checked")

        send(pid, :answer)
        wait_for(view, :idle)
        assert has_element?(view, "#update-problem")
      end
    end

    test "says so when it cannot look", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/updates")
      stop_supervised!(Updates)
      view |> element("#update-check") |> render_click()
      assert has_element?(view, "#update-problem[data-kind=warn]")
      assert has_element?(view, "#update-check:not([disabled])", "Check again")
    end

    test "shows the download, which can be stopped", %{conn: conn} do
      test = self()

      wait = fn _conn ->
        send(test, :downloading)
        Process.sleep(:infinity)
      end

      serve_release("99.0.0", @installer, %{"/latest/osnotepad_99.0.0.bin" => wait})
      {:ok, view, _html} = live(conn, ~p"/updates")
      view |> element("#update-check") |> render_click()
      wait_for(view, :available)
      view |> element("#update-install") |> render_click()
      assert_receive :downloading
      wait_for(view, :downloading)
      assert has_element?(view, "#update-progress[role=progressbar]")
      view |> element("#update-cancel") |> render_click()
      wait_for(view, :available)
    end

    test "every step and every problem has its text", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/updates")
      state = %{Updates.state() | version: "99.0.0"}

      for status <- [:asking, :closing, :manual] do
        send(view.pid, {:updates, %{state | status: status}})
        assert has_element?(view, "#update-#{status}")
      end

      assert has_element?(view, "#update-manual code", "sudo osnotepad update")

      # What a check can end with: each has a text of its own.
      texts =
        for {kind, problems} <- [
              info: ~w(nothing_yet not_set_up no_file)a,
              warn: ~w(offline service invalid failed)a
            ],
            problem <- problems do
          send(view.pid, {:updates, %{state | problem: problem}})
          assert has_element?(view, "#update-problem[data-kind=#{kind}]")
          view |> element("#update-problem") |> render()
        end

      assert texts == Enum.uniq(texts)

      # Nobody should read "Checked" when there was no answer.
      for {words, problems} <- [
            {"Checked", ~w(nothing_yet no_file invalid)a},
            {"Last try", ~w(not_set_up offline service failed)a}
          ],
          problem <- problems do
        send(view.pid, {:updates, %{state | problem: problem, checked_at: DateTime.utc_now()}})
        assert has_element?(view, "#update-checked", words <> ": Today")
      end

      # And why an installation stops.
      for problem <-
            ~w(offline service damaged disk backup refused open_elsewhere cancelled
               no_window failed)a do
        send(view.pid, {:updates, %{state | status: :available, problem: problem}})
        assert has_element?(view, "#update-problem")
        assert has_element?(view, "#update-install")
      end
    end
  end

  describe "the sign-in page after an update" do
    setup do
      start_updates()
      stop_supervised!(Updates)
      user_fixture()
      :ok
    end

    defp installed(pending) do
      dir = Path.join(folder(), "a")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "pending.json"), Jason.encode!(pending))
    end

    test "names the new version until someone signs in", %{conn: conn} do
      installed(%{"from" => "0.0.1", "to" => Updates.running_version()})
      start_supervised!(Updates)

      for _ <- 1..2, do: assert(has(get(conn, ~p"/login"), "#login-updated"))

      user = user_fixture()

      assert build_conn()
             |> post(~p"/login", %{
               "session" => %{"username" => user.username, "password" => valid_password()}
             })
             |> get_session("user_token")

      refute has(get(conn, ~p"/login"), "#login-updated")
    end

    test "says that it did not work", %{conn: conn} do
      installed(%{"from" => "0.0.1", "to" => "99.0.0"})
      pid = start_supervised!(Updates)
      refute has(get(conn, ~p"/login"), "#login-update-failed")

      ExUnit.CaptureLog.capture_log(fn ->
        send(pid, "failed install")
        _ = :sys.get_state(pid)
      end)

      assert has(get(conn, ~p"/login"), "#login-update-failed")
    end
  end

  defp has(conn, selector) do
    conn
    |> html_response(200)
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> Enum.any?()
  end
end
