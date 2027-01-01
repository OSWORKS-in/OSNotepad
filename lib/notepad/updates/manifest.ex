defmodule Notepad.Updates.Manifest do
  @moduledoc """
  The signed description of a release, `osnotepad-update.json`: its version, what is
  new, and the name, size and SHA-256 of the installer for each system.

  `osnotepad-update.json.sig` holds the Ed25519 signature over the exact bytes of that
  file. The public key (`packaging/update-key.pub`) is built into the app. Whoever takes
  over the download page still cannot make a file that passes `read/2`.

  The program that installs the update checks all of this again, on its own copies
  (src-tauri/updater).
  """

  @key_file Path.expand("../../../packaging/update-key.pub", __DIR__)
  @external_resource @key_file

  @file_key @key_file
            |> File.read!()
            |> String.split(["\r\n", "\n"])
            |> Enum.map(&String.trim/1)
            |> Enum.find(&(&1 != "" and not String.starts_with?(&1, "#")))

  # Only config/test.exs sets another one.
  @key (case Application.compile_env(:notepad, :update_key, @file_key) do
          nil -> nil
          text -> <<_::binary-size(32)>> = Base.decode64!(text)
        end)

  @enforce_keys [:version, :notes, :name, :size, :sha256]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          version: String.t(),
          notes: [String.t()],
          name: String.t(),
          size: pos_integer(),
          sha256: binary()
        }

  @max_size 500_000_000
  @max_notes 30

  @doc "True when this build knows a key to check updates with."
  @spec key?() :: boolean()
  def key?, do: @key != nil

  @doc """
  Checks the signature, and then reads the part for this computer. The signature is the
  text of the `.sig` file. Anything that is not right is `{:error, :invalid}`; a release
  without an installer for this computer is `{:error, :no_file}`.
  """
  @spec read(binary(), binary(), String.t()) :: {:ok, t()} | {:error, :invalid | :no_file}
  def read(bytes, signature, platform \\ platform()) do
    with true <- signed?(bytes, signature),
         {:ok, %{"app" => "osnotepad", "version" => version, "notes" => notes, "files" => files}}
         when is_map(files) <- Jason.decode(bytes),
         true <- version?(version) and notes?(notes) do
      case files do
        %{^platform => file} -> file(file, version, notes)
        _ -> {:error, :no_file}
      end
    else
      _ -> {:error, :invalid}
    end
  end

  defp file(%{"name" => name, "size" => size, "sha256" => sha256}, version, notes)
       when is_binary(name) and is_integer(size) and size in 1..@max_size and is_binary(sha256) do
    # A plain file name: it becomes part of a path and of an address.
    with true <- name =~ ~r/\A[A-Za-z0-9_][A-Za-z0-9._-]{0,99}\z/,
         {:ok, <<hash::binary-size(32)>>} <- Base.decode16(sha256, case: :lower) do
      {:ok,
       %__MODULE__{
         version: version,
         notes: Enum.take(notes, @max_notes),
         name: name,
         size: size,
         sha256: hash
       }}
    else
      _ -> {:error, :invalid}
    end
  end

  defp file(_file, _version, _notes), do: {:error, :invalid}

  defp signed?(bytes, signature) do
    case Base.decode64(String.trim(signature)) do
      {:ok, <<signature::binary-size(64)>>} when @key != nil ->
        :crypto.verify(:eddsa, :none, bytes, signature, [@key, :ed25519])

      _ ->
        false
    end
  end

  defp notes?(notes),
    do: is_list(notes) and Enum.all?(notes, &(is_binary(&1) and String.length(&1) <= 500))

  @doc "True for `1.2.3`: three numbers, nothing else."
  @spec version?(term()) :: boolean()
  def version?(version),
    do: is_binary(version) and version =~ ~r/\A(0|[1-9]\d{0,5})(\.(0|[1-9]\d{0,5})){2}\z/

  @doc "True when version `a` is newer than version `b`."
  @spec newer?(String.t(), String.t()) :: boolean()
  def newer?(a, b), do: Version.compare(a, b) == :gt

  @doc "This computer, as the file names it: `\"linux-x86_64\"`, `\"macos-aarch64\"`…"
  @spec platform() :: String.t()
  def platform do
    processor = :system_architecture |> :erlang.system_info() |> to_string()
    arm? = String.starts_with?(processor, ["aarch64", "arm64"])

    "#{Notepad.Desktop.os()}-#{if arm?, do: "aarch64", else: "x86_64"}"
  end
end
