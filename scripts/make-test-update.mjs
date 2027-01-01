// An update for the install tests: the installer in dist/, signed with a throwaway key,
// and an updater that knows this key and says that it belongs to version 0.0.1.
//
//   node scripts/make-test-update.mjs <new folder>
//
// It makes:
//   <folder>/osnotepad-updater[.exe]
//   <folder>/updates/good   the download, as OSNotepad keeps it
//   <folder>/updates-bad/bad   the same with a changed installer
//
// Everything is built in a copy. Nothing in the project or in dist/ changes, so the key
// never gets into what is released. Needs Rust and the installer of this system.
import { execFileSync } from "node:child_process"
import { generateKeyPairSync } from "node:crypto"
import { appendFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs"
import { tmpdir } from "node:os"
import { dirname, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const fail = (text) => {
  console.error(`ERROR: ${text}`)
  process.exit(1)
}

const root = dirname(dirname(fileURLToPath(import.meta.url)))
const out = resolve(process.argv[2] ?? fail("Usage: node scripts/make-test-update.mjs <new folder>"))
if (existsSync(out)) fail(`${out} exists already.`)

const SYSTEMS = {
  "linux x64": ["linux-x86_64", (v) => `osnotepad_${v}_amd64.deb`],
  "win32 x64": ["windows-x86_64", (v) => `osnotepad_${v}_x64-setup.exe`],
  "darwin arm64": ["macos-aarch64", (v) => `osnotepad_${v}_aarch64.pkg`],
  "darwin x64": ["macos-x86_64", (v) => `osnotepad_${v}_x64.pkg`]
}
const [system, installer] =
  SYSTEMS[`${process.platform} ${process.arch}`] ?? fail("OSNotepad is not made for this system.")

const copy = mkdtempSync(join(tmpdir(), "osnotepad-test-update-"))
try {
  for (const path of [
    "packaging/whats-new.txt",
    "scripts/make-update-manifest.mjs",
    "src-tauri/Cargo.lock",
    "src-tauri/updater"
  ]) {
    cpSync(join(root, path), join(copy, path), { recursive: true })
  }

  const config = JSON.parse(readFileSync(join(root, "src-tauri/tauri.conf.json"), "utf8"))
  const name = installer(config.version)
  writeFileSync(join(copy, "src-tauri/tauri.conf.json"), JSON.stringify({ ...config, version: "0.0.1" }))
  writeFileSync(
    join(copy, "src-tauri/Cargo.toml"),
    '[workspace]\nresolver = "2"\nmembers = ["updater"]\n'
  )
  const { publicKey, privateKey } = generateKeyPairSync("ed25519")
  const key = publicKey.export({ type: "spki", format: "der" }).subarray(-32).toString("base64")
  writeFileSync(join(copy, "packaging/update-key.pub"), `${key}\n`)

  execFileSync("cargo", ["build", "--release", "-p", "osnotepad-updater"], {
    cwd: join(copy, "src-tauri"),
    env: { ...process.env, CARGO_TARGET_DIR: join(copy, "target") },
    stdio: "inherit"
  })
  const program = process.platform === "win32" ? "osnotepad-updater.exe" : "osnotepad-updater"
  const good = join(out, "updates", "good")
  const bad = join(out, "updates-bad", "bad")
  mkdirSync(good, { recursive: true })
  cpSync(join(copy, "target/release", program), join(out, program))
  cpSync(join(root, "dist", name), join(good, name))

  execFileSync(
    process.execPath,
    [join(copy, "scripts/make-update-manifest.mjs"), config.version, good, system],
    {
      env: { ...process.env, UPDATE_SIGNING_KEY: privateKey.export({ type: "pkcs8", format: "pem" }) },
      stdio: "inherit"
    }
  )
  cpSync(good, bad, { recursive: true })
  appendFileSync(join(bad, name), "x")
} finally {
  rmSync(copy, { recursive: true, force: true })
}
