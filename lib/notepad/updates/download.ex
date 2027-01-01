defmodule Notepad.Updates.Download do
  @moduledoc false
  # Gets files from the address with the updates, only over HTTPS. The download page
  # sends us on to another address, so we follow it ourselves: Req would also follow it
  # to plain HTTP.

  alias Notepad.Updates.Manifest

  @manifest "osnotepad-update.json"
  @signature "osnotepad-update.json.sig"
  @max_manifest 64 * 1024
  @max_signature 1024
  @max_hops 5

  @type problem ::
          :not_set_up
          | :nothing_yet
          | :offline
          | :service
          | :invalid
          | :no_file
          | :damaged
          | :disk

  @doc "The signed description of the newest release, as the two files and as read."
  @spec manifest() :: {:ok, Manifest.t(), binary(), binary()} | {:error, problem()}
  def manifest do
    if Manifest.key?(), do: signed_manifest(), else: {:error, :not_set_up}
  end

  defp signed_manifest do
    with {:ok, bytes} <- small(@manifest, @max_manifest),
         {:ok, signature} <- small(@signature, @max_signature),
         {:ok, manifest} <- Manifest.read(bytes, signature),
         do: {:ok, manifest, bytes, signature}
  end

  @doc "Puts the two files of `manifest/0` into `dir`, for the program that installs."
  @spec keep(Path.t(), binary(), binary()) :: :ok | {:error, :disk}
  def keep(dir, bytes, signature) do
    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(Path.join(dir, @manifest), bytes),
         :ok <- File.write(Path.join(dir, @signature), signature) do
      :ok
    else
      {:error, _reason} -> {:error, :disk}
    end
  end

  @doc """
  Downloads the installer into `dir` and checks its size and SHA-256. Calls `progress`
  with the bytes so far. Nothing is downloaded when the right file is already there.
  """
  @spec installer(Manifest.t(), Path.t(), (non_neg_integer() -> any())) ::
          :ok | {:error, problem()}
  def installer(%Manifest{} = manifest, dir, progress) do
    path = Path.join(dir, manifest.name)
    if right?(path, manifest), do: :ok, else: download(manifest, path, progress)
  end

  defp download(manifest, path, progress) do
    case File.open(path, [:write, :raw, :binary], &receive_into(&1, manifest, progress)) do
      {:ok, :ok} ->
        :ok

      {:ok, {:error, _problem} = error} ->
        File.rm(path)
        error

      {:error, _reason} ->
        {:error, :disk}
    end
  end

  defp receive_into(file, %Manifest{size: size, sha256: sha256} = manifest, progress) do
    write = fn data, {hash, sofar} ->
      case :file.write(file, data) do
        :ok ->
          sofar = sofar + byte_size(data)
          progress.(sofar)
          {:ok, {:crypto.hash_update(hash, data), sofar}}

        {:error, _reason} ->
          {:error, :disk}
      end
    end

    case get(manifest.name, size, {:crypto.hash_init(:sha256), 0}, write) do
      {:ok, {hash, ^size}} ->
        cond do
          :crypto.hash_final(hash) != sha256 -> {:error, :damaged}
          :file.sync(file) != :ok -> {:error, :disk}
          true -> :ok
        end

      {:ok, _too_short} ->
        {:error, :damaged}

      error ->
        error
    end
  end

  defp right?(path, %Manifest{size: size, sha256: sha256}) do
    match?({:ok, %File.Stat{type: :regular, size: ^size}}, File.lstat(path)) and
      path
      |> File.stream!(1024 * 1024)
      |> Enum.reduce(:crypto.hash_init(:sha256), &add/2)
      |> :crypto.hash_final() == sha256
  end

  defp add(data, hash), do: :crypto.hash_update(hash, data)

  defp small(name, max) do
    with {:ok, data} <- get(name, max, [], &{:ok, [&2, &1]}), do: {:ok, IO.iodata_to_binary(data)}
  end

  # Runs `fun` on each piece of the file `name`, with what it returned before.
  defp get(name, max, acc, fun) do
    case Application.get_env(:notepad, :update_url) do
      "https://" <> _ = base ->
        (String.trim_trailing(base, "/") <> "/" <> name)
        |> follow(max, acc, fun, @max_hops)
        |> missing(name)

      _ ->
        {:error, :not_set_up}
    end
  end

  # The newest release was made without an update, or there is no release yet. When only
  # another file is missing, the release is not complete.
  defp missing({:error, :missing}, @manifest), do: {:error, :nothing_yet}
  defp missing({:error, :missing}, _name), do: {:error, :service}
  defp missing(result, _name), do: result

  defp follow("https://" <> _ = url, max, acc, fun, hops) when hops > 0 do
    options =
      [
        url: url,
        redirect: false,
        retry: false,
        raw: true,
        compressed: false,
        receive_timeout: 30_000,
        connect_options: [timeout: 10_000],
        into: &piece(&1, &2, max, acc, fun)
      ]
      |> Keyword.merge(Application.get_env(:notepad, :update_req_options, []))

    case Req.get(options) do
      {:ok, %Req.Response{status: 200} = response} ->
        case received(response, acc) do
          {:error, _problem} = error -> error
          {acc, _size} -> {:ok, acc}
        end

      {:ok, %Req.Response{status: status} = response} when status in [301, 302, 303, 307, 308] ->
        case Req.Response.get_header(response, "location") do
          [location | _] ->
            url |> URI.merge(location) |> to_string() |> follow(max, acc, fun, hops - 1)

          [] ->
            {:error, :service}
        end

      {:ok, %Req.Response{status: 404}} ->
        {:error, :missing}

      {:ok, _response} ->
        {:error, :service}

      {:error, _exception} ->
        {:error, :offline}
    end
  end

  defp follow(_url, _max, _acc, _fun, _hops), do: {:error, :service}

  defp piece({:data, data}, {request, %{status: 200} = response}, max, acc, fun) do
    {acc, size} = received(response, acc)
    size = size + byte_size(data)

    with true <- size <= max,
         {:ok, acc} <- fun.(data, acc) do
      {:cont, {request, Req.Response.put_private(response, :received, {acc, size})}}
    else
      false -> halt(request, response, :damaged)
      {:error, problem} -> halt(request, response, problem)
    end
  end

  # The page of an error or of a "moved to": not used.
  defp piece({:data, _data}, {request, response}, _max, _acc, _fun),
    do: {:cont, {request, response}}

  defp halt(request, response, problem),
    do: {:halt, {request, Req.Response.put_private(response, :received, {:error, problem})}}

  defp received(response, acc), do: Req.Response.get_private(response, :received, {acc, 0})
end
