# Making a release

A release puts the OSNotepad installers on the
[Releases page](https://github.com/OSWORKS-in/Notepad/releases), where anyone can
download them. Pushing a version tag starts the **Release** workflow
([`.github/workflows/release.yml`](../.github/workflows/release.yml)). It builds
every installer on GitHub and publishes them; no Windows PC or Mac is needed.

## What gets published

| File | For |
| --- | --- |
| `osnotepad_<version>_amd64.deb` | Debian 12/13, Ubuntu (64-bit PC) |
| `osnotepad_<version>_x64-setup.exe` | Windows 10/11 (64-bit) |
| `osnotepad_<version>_aarch64.pkg` | Macs with Apple Silicon |
| `osnotepad_<version>_x64.pkg` | Intel Macs |
| `install.sh` | Linux: one command that downloads, checks and installs the `.deb` ([`scripts/install.sh`](../scripts/install.sh)) |

| `osnotepad-update.json`, `osnotepad-update.json.sig` | **Check for updates** inside OSNotepad: the version, what is new, the name, size and checksum of each installer, and the signature. People don't download them |

Each installer also gets a `.sha256` checksum file. GitHub adds the source code
(zip and tar.gz) by itself. The release text comes from
[`.github/release-notes.md`](../.github/release-notes.md), followed by the list of
pull requests merged since the last release.

## Before the first release

The installers are built with the registration service's address in them. Set it once on GitHub: **Settings →
Secrets and variables → Actions → Variables → New repository variable**, name `NOTEPAD_REGISTRATION_URL`, value the
service's `https://` address. The Linux, Windows and macOS builds all read this one variable. Without it, each of them
stops at its first step, "Check the registration address". Local builds read it from `.env` instead (see
`.env.example`).

### The key that signs updates

From 0.8.0, OSNotepad updates itself from the newest release. It installs only what is signed with one secret key, so a
changed file on the Releases page is refused. Make the key once:

1. On your own computer, in this folder:

   ```sh
   scripts/make-update-key.sh ~/osnotepad-update-key.pem
   ```

   It writes the public half into `packaging/update-key.pub`. Commit that file; it is not a secret.
2. On GitHub: **Settings → Environments → New environment**, name `release`. Under **Deployment branches and tags**, choose
   **Selected branches and tags** and add the branch `main` and the tags `v*`. Then **Add environment secret**, name
   `UPDATE_SIGNING_KEY`, value: everything in the `.pem` file, with its first and last line.
3. Copy the `.pem` file to a USB drive and lock it away. GitHub never shows a secret again. Then delete the file from the
   computer.

Never put the secret key in this repository, in `.env` or in an email.

- **If the key is lost,** installed apps cannot be updated from inside any more. Make a new one
  (`scripts/make-update-key.sh --replace <file>`), release, and ask everyone to install that version by hand once.
- **If someone else may have it,** do the same at once: they could sign an update that installed apps accept.

## Steps

1. **Set the new version.** Each release needs a higher version number; apt and
   the installers treat the same number as the same app.

   ```sh
   scripts/set-version.sh 0.2.1
   ```

   This changes `mix.exs`, `src-tauri/tauri.conf.json`, `src-tauri/Cargo.toml`,
   `src-tauri/Cargo.lock` and the README badge. It also puts the version in
   `packaging/whats-new.txt`. Write there what is new, one short line for each thing:
   OSNotepad shows these lines before someone updates. Commit it all, open a pull
   request and merge it into `main`.

2. **Tag that commit of `main` and push the tag.**

   ```sh
   git fetch upstream
   git tag v0.2.1 upstream/main
   git push upstream v0.2.1
   ```

3. **Wait about 30–60 minutes.** Follow it in the Actions tab → **Release**. When
   it finishes, the release is at
   `https://github.com/OSWORKS-in/Notepad/releases/tag/v0.2.1`, and
   `…/releases/latest` points to it.

## The workflow refuses a tag when

- it is not in the form `v1.2.3`;
- its commit is not on `main`;
- its version differs from `mix.exs`, `tauri.conf.json` or `Cargo.toml` (run
  step 1 first);
- `packaging/whats-new.txt` has no text for this version;
- there is no key in `packaging/update-key.pub`.

Nothing is published unless all four installers build and the update is signed. Signing
stops when `UPDATE_SIGNING_KEY` is missing, or is not the other half of
`packaging/update-key.pub`.

## When something goes wrong

- **A build failed** (for example a GitHub runner problem): Actions → the failed
  **Release** run → **Re-run failed jobs**.
- **Build the same tag again:** Actions → **Release** → **Run workflow**, and type
  the tag (for example `v0.2.1`). The files and text of that release are
  replaced.
- **A release has a bug:** don't move the tag. Fix it, then release the next
  version (`0.2.2`). Until then, **Check for updates** offers the version on
  `…/releases/latest`. On the page of an earlier release, **Edit → Set as the latest
  release** stops that. Computers that updated already keep the newer version, because
  OSNotepad never goes back to an older one.
- **Delete a release** made by mistake: on its page, **Delete**. Then delete the
  tag too: `git push upstream --delete v0.2.1`.

## Warnings users will see

The Windows and macOS installers are not yet signed, so:

- **Windows** shows "Windows protected your PC": **More info → Run anyway**.
  Removing it needs a code-signing certificate.
- **macOS** says it cannot verify the package the first time: **System Settings →
  Privacy & Security → Open Anyway**. Removing it needs an Apple Developer ID
  (Apple Developer Program) to sign and notarize the package.
- **Linux** shows no warning with the install command in the README and the release text, or when the `.deb` is
  installed from `/tmp`. Only `apt install` straight from a private home folder ends with "Download is performed
  unsandboxed as root". The install is complete then too, but people read it as an error, so give them the
  command. apt decides this before it opens the package, so nothing in the `.deb` can prevent it.

  **Check for updates** inside OSNotepad, or running the command again, installs an
  update; `apt upgrade` does not find it, because OSNotepad has no apt repository yet.
