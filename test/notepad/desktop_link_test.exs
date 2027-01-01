defmodule Notepad.DesktopLinkTest do
  # Uses the names of the real link and of the :stopping mark.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  alias Notepad.Desktop

  @shell __MODULE__.Shell

  setup do
    # Subscribing links this test to the stand-in for the window, which ends in it.
    Process.flag(:trap_exit, true)
    Application.put_env(:notepad, :launch_token, "a token")

    on_exit(fn ->
      Application.delete_env(:notepad, :launch_token)
      Application.delete_env(:notepad, :stopping)
    end)
  end

  # Stands in for the desktop shell, at the other end of a real link.
  defp start_shell do
    start_supervised!({ElixirKit.PubSub, listen: "tcp://127.0.0.1:0", name: @shell})
    ElixirKit.PubSub.subscribe(@shell, "ready")

    start_supervised!({ElixirKit.PubSub, connect: ElixirKit.PubSub.url(@shell)})
  end

  defp start_desktop do
    test = self()
    opts = [window?: true, port: {:ok, 4123}, stop: fn -> send(test, :stopped) end]
    start_supervised!({Desktop, opts})
  end

  test "says ready with the port and our token" do
    start_shell()
    start_desktop()

    assert_receive ready
    assert Jason.decode!(ready) == %{"port" => 4123, "token" => "a token"}
  end

  test "stops when the window asks, and logs nothing, also when the link closes then" do
    start_shell()

    log =
      capture_log(fn ->
        desktop = start_desktop()
        ElixirKit.PubSub.broadcast(@shell, "shutdown", "shutdown")
        assert_receive :stopped
        assert Desktop.stopping?()

        stop_supervised!(@shell)
        assert_receive :stopped
        _ = :sys.get_state(desktop)
      end)

    assert log == ""
  end

  test "stops when the link closes, and logs why" do
    start_shell()

    log =
      capture_log(fn ->
        start_desktop()
        stop_supervised!(@shell)
        assert_receive :stopped
      end)

    assert log =~ "the connection to the window closed"
    assert log =~ "tcp_closed"
  end

  test "stops when the link was gone before it started" do
    log =
      capture_log(fn ->
        start_desktop()
        assert_receive :stopped
      end)

    assert log =~ "the connection to the window closed (:noproc)"
  end

  test "logs how the backend before it ended, as one short line" do
    start_shell()

    log =
      capture_log(fn ->
        desktop = start_desktop()
        assert_receive _ready
        how = "exit status: 0\n[error] made up" <> String.duplicate("x", 500)
        ElixirKit.PubSub.broadcast(@shell, "restarted", "restarted " <> how)
        # The message comes through the link's own process first.
        _ = wait_for_log(desktop)
      end)

    assert log =~ "the backend before this one stopped (exit status: 0 [error] made up"
    refute log =~ String.duplicate("x", 200)
  end

  test "logs that the window before this one crashed" do
    start_shell()

    log =
      capture_log(fn ->
        desktop = start_desktop()
        assert_receive _ready
        ElixirKit.PubSub.broadcast(@shell, "reopened", "reopened")
        _ = wait_for_log(desktop)
      end)

    assert log =~ "opened again, because the window before this one crashed"
  end

  test "does nothing without a window" do
    assert Desktop.start_link(window?: false) == :ignore
  end

  describe "the backend's last line in the log" do
    test "says that something told it to stop" do
      assert last_line(%{window?: true, supervisor: self()}) =~ "told it to"
    end

    test "says that it gave up when its supervisor has already ended" do
      supervisor = start_supervised!({Task.Supervisor, name: __MODULE__.Ended})
      stop_supervised!(__MODULE__.Ended)

      assert last_line(%{window?: true, supervisor: supervisor}) =~ "gave up"
    end

    test "is not written when the reason is known, or without a window" do
      assert last_line(%{window?: false, supervisor: self()}) == ""

      Application.put_env(:notepad, :stopping, true)
      assert last_line(%{window?: true, supervisor: self()}) == ""
    end

    defp last_line(state) do
      capture_log(fn -> assert Notepad.Application.prep_stop(state) == state end)
    end
  end

  # "shutdown" goes the same way after it, so its answer means both were handled.
  defp wait_for_log(desktop) do
    ElixirKit.PubSub.broadcast(@shell, "shutdown", "shutdown")
    assert_receive :stopped
    :sys.get_state(desktop)
  end
end
