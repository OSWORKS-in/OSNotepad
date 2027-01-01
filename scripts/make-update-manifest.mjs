// Makes and signs the description of a release: osnotepad-update.json and its .sig.
// OSNotepad reads them when someone presses "Check for updates".
//
//   UPDATE_SIGNING_KEY="$(cat key.pem)" \
//     node scripts/make-update-manifest.mjs <version> <folder with the installers> [system…]
//
// The release workflow runs it for all systems. The update tests name only their own,
// such as linux-x86_64. What is new comes from packaging/whats-new.txt.
//
// It stops when the secret key does not belong to packaging/update-key.pub: installed
// apps would refuse the update. lib/notepad/updates/manifest.ex and
// src-tauri/updater/src/release.rs read what it writes.
import { createHash, createPrivateKey, createPublicKey, sign } from "node:crypto"
import { readFileSync, writeFileSync } from "node:fs"
import { join } from "node:path"

const INSTALLERS = {
  "linux-x86_64": (v) => `osnotepad_${v}_amd64.deb`,
  "windows-x86_64": (v) => `osnotepad_${v}_x64-setup.exe`,
  "macos-aarch64": (v) => `osnotepad_${v}_aarch64.pkg`,
  "macos-x86_64": (v) => `osnotepad_${v}_x64.pkg`
}

const fail = (text) => {
  console.error(process.env.GITHUB_ACTIONS ? `::error::${text}` : `ERROR: ${text}`)
  process.exit(1)
}
const packaging = (name) =>
  readFileSync(new URL(`../packaging/${name}`, import.meta.url), "utf8")
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line !== "" && !line.startsWith("#"))

const [version, folder, ...only] = process.argv.slice(2)
if (!/^\d+\.\d+\.\d+$/.test(version ?? "") || !folder) {
  fail("Usage: node scripts/make-update-manifest.mjs <version> <folder> [system…]")
}

// --- The key ---
const [publicKey] = packaging("update-key.pub")
if (!publicKey) fail("packaging/update-key.pub has no key yet. See docs/releasing.md.")
if (!process.env.UPDATE_SIGNING_KEY) {
  fail("The secret UPDATE_SIGNING_KEY is missing. See docs/releasing.md.")
}
let secretKey
try {
  secretKey = createPrivateKey(process.env.UPDATE_SIGNING_KEY)
} catch {
  // Not the reason: it could show a part of the key.
  fail("UPDATE_SIGNING_KEY is not a key. Copy the whole file, with its first and last line.")
}
if (secretKey.asymmetricKeyType !== "ed25519") fail("UPDATE_SIGNING_KEY is not an Ed25519 key.")
const ours = createPublicKey(secretKey).export({ type: "spki", format: "der" }).subarray(-32)
if (ours.toString("base64") !== publicKey) {
  fail("UPDATE_SIGNING_KEY does not belong to packaging/update-key.pub.")
}

// --- What is new ---
const [describes, ...lines] = packaging("whats-new.txt")
if (describes !== version) {
  fail(`packaging/whats-new.txt is about version ${describes}, not ${version}.`)
}
const notes = lines.map((line) => line.replace(/^- /, ""))
if (notes.length === 0) fail("packaging/whats-new.txt does not say what is new.")
if (notes.length > 30 || notes.some((note) => note.length > 500)) {
  fail("packaging/whats-new.txt is too long: at most 30 lines of 500 characters.")
}

// --- The installers ---
const files = {}
for (const system of only.length > 0 ? only : Object.keys(INSTALLERS)) {
  if (!Object.hasOwn(INSTALLERS, system)) fail(`There is no installer for "${system}".`)
  const name = INSTALLERS[system](version)
  let bytes
  try {
    bytes = readFileSync(join(folder, name))
  } catch {
    fail(`${name} is not in ${folder}.`)
  }
  files[system] = {
    name,
    size: bytes.length,
    sha256: createHash("sha256").update(bytes).digest("hex")
  }
}

const description = Buffer.from(
  JSON.stringify({ app: "osnotepad", version, notes, files }, null, 2) + "\n"
)
const signature = sign(null, description, secretKey).toString("base64")
writeFileSync(join(folder, "osnotepad-update.json"), description)
writeFileSync(join(folder, "osnotepad-update.json.sig"), signature + "\n")
console.log(`Signed the update to ${version} for ${Object.keys(files).join(", ")}.`)
