defmodule Notepad.Updates.ManifestTest do
  use ExUnit.Case, async: true

  import Notepad.UpdateFixtures
  alias Notepad.Updates.Manifest

  test "reads a signed release" do
    json = manifest("9.8.7", "the installer")

    assert {:ok, %Manifest{} = release} = Manifest.read(json, sign(json))
    assert release.version == "9.8.7"
    assert release.notes == ["Something new"]
    assert release.name == "osnotepad_9.8.7.bin"
    assert release.size == 13
    assert release.sha256 == :crypto.hash(:sha256, "the installer")
  end

  test "refuses a file that was changed, or has another signature" do
    json = manifest("9.8.7", "the installer")
    {_public, other} = :crypto.generate_key(:eddsa, :ed25519)
    false_signature = Base.encode64(:crypto.sign(:eddsa, :none, json, [other, :ed25519]))

    assert Manifest.read(json <> " ", sign(json)) == {:error, :invalid}
    assert Manifest.read(json, false_signature) == {:error, :invalid}

    for signature <- ["", "not base64", Base.encode64("short")],
        do: assert(Manifest.read(json, signature) == {:error, :invalid})
  end

  test "refuses a signed file that it cannot use" do
    file = fn changes ->
      good = %{"name" => "a.deb", "size" => 5, "sha256" => String.duplicate("a", 64)}
      %{"files" => %{Manifest.platform() => Map.merge(good, changes)}}
    end

    read = fn changes ->
      json = manifest("9.8.7", "x", changes)
      Manifest.read(json, sign(json))
    end

    assert {:ok, _} = read.(file.(%{}))

    for name <- ["../a.deb", "a/b", "-o", ".hidden", "", "a b", "a\n", String.duplicate("a", 101)],
        do: assert(read.(file.(%{"name" => name})) == {:error, :invalid}, name)

    for changes <- [
          file.(%{"size" => 0}),
          file.(%{"size" => 600_000_000}),
          file.(%{"size" => "5"}),
          file.(%{"sha256" => "aa"}),
          %{"app" => "another"},
          %{"version" => "1.2"},
          %{"version" => "1.2.3-rc1"},
          %{"notes" => "text"},
          %{"notes" => [1]},
          %{"files" => []}
        ],
        do: assert(read.(changes) == {:error, :invalid}, inspect(changes))

    assert read.(%{"files" => %{"other-computer" => %{}}}) == {:error, :no_file}
  end

  test "knows which version is newer" do
    assert Manifest.newer?("0.10.0", "0.9.9")
    refute Manifest.newer?("0.8.0", "0.8.0")
    refute Manifest.newer?("0.7.9", "0.8.0")
  end

  test "names this computer" do
    assert Manifest.platform() =~ ~r/\A(linux|macos|windows)-(x86_64|aarch64)\z/
  end
end
