defmodule Notepad.UpdateFixtures do
  @moduledoc """
  Stands in for the download page with the updates, and for the key that signs them.
  The matching public key is set in config/test.exs.
  """

  @doc "Starts `Notepad.Updates` anew for one test, which must not be async."
  def start_updates(opts \\ []) do
    :ok = Supervisor.terminate_child(Notepad.Supervisor, Notepad.Updates)
    File.rm_rf!(folder())

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf!(folder())
      {:ok, _pid} = Supervisor.restart_child(Notepad.Supervisor, Notepad.Updates)
    end)

    ExUnit.Callbacks.start_supervised!({Notepad.Updates, opts})
  end

  @doc "The folder with the downloads."
  def folder, do: Path.join(Application.fetch_env!(:notepad, :data_dir), "updates")

  @doc "The signature of `bytes`, as in the `.sig` file."
  def sign(bytes) do
    secret = :crypto.hash(:sha256, "OSNotepad test key")
    Base.encode64(:crypto.sign(:eddsa, :none, bytes, [secret, :ed25519])) <> "\n"
  end

  @doc "The description of a release whose installer holds `installer`, as JSON."
  def manifest(version, installer, changes \\ %{}) do
    file = %{
      "name" => "osnotepad_#{version}.bin",
      "size" => byte_size(installer),
      "sha256" => Base.encode16(:crypto.hash(:sha256, installer), case: :lower)
    }

    %{
      "app" => "osnotepad",
      "version" => version,
      "notes" => ["Something new"],
      "files" => %{Notepad.Updates.Manifest.platform() => file}
    }
    |> Map.merge(changes)
    |> Jason.encode!()
  end

  @doc """
  Answers all requests of one test from `files`: a path to its content, or to a function
  of the connection. Each request is also sent to the test as `{:asked, path}`.
  """
  def serve(files) do
    test = self()
    Req.Test.set_req_test_to_shared()
    ExUnit.Callbacks.on_exit(fn -> Req.Test.set_req_test_to_private() end)

    Req.Test.stub(Notepad.Updates, fn conn ->
      send(test, {:asked, conn.request_path})

      case files[conn.request_path] do
        nil -> Plug.Conn.send_resp(conn, 404, "no such file")
        answer when is_function(answer) -> answer.(conn)
        content -> Plug.Conn.send_resp(conn, 200, content)
      end
    end)
  end

  @doc "Serves a whole, signed release."
  def serve_release(version, installer, changes \\ %{}) do
    manifest = manifest(version, installer)

    serve(
      Map.merge(
        %{
          "/latest/osnotepad-update.json" => manifest,
          "/latest/osnotepad-update.json.sig" => sign(manifest),
          "/latest/osnotepad_#{version}.bin" => installer
        },
        changes
      )
    )
  end
end
