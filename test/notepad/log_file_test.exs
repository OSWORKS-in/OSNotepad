defmodule Notepad.LogFileTest do
  # Adds its own handlers to the one logger, and removes the default one for a moment.
  use ExUnit.Case, async: false

  import Notepad.Fixtures, only: [tmp_folder: 1]
  require Logger
  alias Notepad.LogFile

  setup do
    dir = tmp_folder("logs")
    {:ok, default} = :logger.get_handler_config(:default)

    on_exit(fn ->
      for id <- [:notepad_file, :notepad_stops], do: :logger.remove_handler(id)
      {module, default} = Map.pop!(default, :module)
      :logger.add_handler(:default, module, default)
    end)

    %{dir: dir}
  end

  defp file(dir, name), do: File.read!(Path.join(dir, name))

  test "nothing in the file can be read, and read/1 shows it", %{dir: dir} do
    LogFile.start(dir)
    Logger.warning("could not save: disk full\nsecond line")
    Logger.info("not a problem")
    LogFile.sync()

    data = file(dir, "notepad.elog")
    refute data =~ "could not"
    refute data =~ "warning"
    assert [line] = String.split(data, "\n", trim: true)
    refute Base.decode64!(line) =~ "disk"

    assert {[entry], 0} = LogFile.read(dir)
    assert entry =~ ~r/^\d{4}-\d\d-\d\d .* \[warning\] could not save: disk full\nsecond line\n$/
  end

  test "the app no longer prints the log itself", %{dir: dir} do
    LogFile.start(dir)
    assert {:error, {:not_found, :default}} = :logger.get_handler_config(:default)
  end

  test "stops.log has the time and the fixed sentence only", %{dir: dir} do
    LogFile.start(dir)
    Logger.error("a name in here: ravi")
    LogFile.stop(:error, "it stopped (exit status: 0, ravi)", "it stopped")
    LogFile.sync()

    assert file(dir, "stops.log") =~ ~r/^\S+ \S+ \[error\] it stopped\n$/
    assert {[_, stopped], 0} = LogFile.read(dir)
    assert stopped =~ "it stopped (exit status: 0, ravi)"
  end

  test "changed, damaged and foreign lines are counted, not shown", %{dir: dir} do
    LogFile.start(dir)
    for n <- 1..3, do: Logger.warning("line #{n}")
    LogFile.sync()

    path = Path.join(dir, "notepad.elog")
    [one, two, three] = path |> File.read!() |> String.split("\n", trim: true)
    <<first, rest::binary>> = Base.decode64!(two)
    changed = Base.encode64(<<Bitwise.bxor(first, 1), rest::binary>>)
    File.write!(path, Enum.join([one, changed, three, "2026 [error] made up"], "\n"))

    assert {[a, b], 2} = LogFile.read(dir)
    assert a =~ "line 1"
    assert b =~ "line 3"
  end

  test "text that is not valid does not reach the file as it is", %{dir: dir} do
    LogFile.start(dir)
    Logger.warning(["broken ", 255, <<0xFF, 0xFE>>, " text"])
    LogFile.sync()

    refute file(dir, "notepad.elog") =~ "broken"
    assert {[entry], 0} = LogFile.read(dir)
    assert entry =~ "broken"
  end

  test "the plain log of an earlier version is encrypted, then deleted", %{dir: dir} do
    File.write!(Path.join(dir, "notepad.log.0"), "older 1\nolder 2\n")
    File.write!(Path.join(dir, "notepad.log"), "newer\n")
    LogFile.start(dir)
    Logger.warning("newest")
    LogFile.sync()

    assert dir |> File.ls!() |> Enum.sort() == ["notepad.elog", "notepad.elog.0", "stops.log"]
    for name <- File.ls!(dir), do: refute(file(dir, name) =~ "older")

    assert {["older 1\n", "older 2\n", "newer\n", newest], 0} = LogFile.read(dir)
    assert newest =~ "newest"
  end

  test "a full file is put aside, and its entries are still shown", %{dir: dir} do
    LogFile.start(dir)
    for n <- 1..200, do: Logger.warning("#{n} " <> String.duplicate("x", 7_000))
    LogFile.sync()

    assert File.exists?(Path.join(dir, "notepad.elog.0"))
    {entries, 0} = LogFile.read(dir)
    assert length(entries) == 200
    assert List.first(entries) =~ "[warning] 1 x"
    assert List.last(entries) =~ "[warning] 200 x"
  end

  test "does nothing without a folder" do
    assert LogFile.start(nil) == :ok
    assert {:ok, _} = :logger.get_handler_config(:default)
  end
end
