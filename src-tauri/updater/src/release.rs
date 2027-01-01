//! The signed description of a release, and the installer that belongs to it.
//!
//! The same rules as in lib/notepad/updates/manifest.ex. They are checked again here
//! because whoever can change the download must not get anything installed.

use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::Path;

use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use ed25519_compact::{PublicKey, Signature};
use serde::Deserialize;
use sha2::{Digest, Sha256};

const MANIFEST: &str = "osnotepad-update.json";
const SIGNATURE: &str = "osnotepad-update.json.sig";
const MAX_MANIFEST: u64 = 64 * 1024;
const MAX_SIGNATURE: u64 = 1024;
const MAX_INSTALLER: u64 = 500_000_000;

pub type Version = [u32; 3];

/// A release that passed every check.
#[derive(Debug, PartialEq)]
pub struct Release {
    pub version: Version,
    name: String,
    size: u64,
    sha256: String,
}

#[derive(Debug)]
pub enum Problem {
    /// Not ours, damaged, or not newer than what is installed.
    Invalid(&'static str),
    Io(io::Error),
}

impl From<io::Error> for Problem {
    fn from(error: io::Error) -> Self {
        Self::Io(error)
    }
}

#[derive(Deserialize)]
struct Manifest {
    app: String,
    version: String,
    files: HashMap<String, Installer>,
}

#[derive(Deserialize)]
struct Installer {
    name: String,
    size: u64,
    sha256: String,
}

/// The version of OSNotepad that this program belongs to, so the one that is installed.
pub fn installed_version() -> Version {
    #[derive(Deserialize)]
    struct Config {
        version: String,
    }
    serde_json::from_str::<Config>(include_str!("../../tauri.conf.json"))
        .ok()
        .and_then(|config| version(&config.version))
        .expect("tauri.conf.json has a version")
}

/// The public key that is built into OSNotepad, or `None` in a build without one.
pub fn key() -> Option<PublicKey> {
    read_key(include_str!("../../../packaging/update-key.pub"))
}

fn read_key(text: &str) -> Option<PublicKey> {
    let line = text
        .lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.starts_with('#'))?;
    PublicKey::from_slice(&BASE64.decode(line).ok()?).ok()
}

/// Reads and checks the release that was downloaded into `dir`.
pub fn read(dir: &Path, key: &PublicKey, installed: Version) -> Result<Release, Problem> {
    let bytes = small_file(&dir.join(MANIFEST), MAX_MANIFEST)?;
    let signature = small_file(&dir.join(SIGNATURE), MAX_SIGNATURE)?;
    let signature = std::str::from_utf8(&signature)
        .ok()
        .and_then(|text| BASE64.decode(text.trim()).ok())
        .and_then(|bytes| Signature::from_slice(&bytes).ok())
        .ok_or(Problem::Invalid("the signature cannot be read"))?;
    // Nothing of the file is looked at before this.
    key.verify(&bytes, &signature)
        .map_err(|_| Problem::Invalid("the signature is not right"))?;

    let mut manifest: Manifest = serde_json::from_slice(&bytes)
        .map_err(|_| Problem::Invalid("the description cannot be read"))?;
    if manifest.app != "osnotepad" {
        return Err(Problem::Invalid("the description is of another app"));
    }
    let version =
        version(&manifest.version).ok_or(Problem::Invalid("the version cannot be read"))?;
    if version <= installed {
        return Err(Problem::Invalid("the version is not newer"));
    }
    let file = manifest
        .files
        .remove(&platform())
        .ok_or(Problem::Invalid("there is no installer for this computer"))?;
    if !plain_name(&file.name) || file.size == 0 || file.size > MAX_INSTALLER {
        return Err(Problem::Invalid("the installer is not described well"));
    }
    Ok(Release {
        version,
        name: file.name,
        size: file.size,
        sha256: file.sha256,
    })
}

impl Release {
    /// Copies the installer from `dir` to `to`, which only administrators can change,
    /// and checks what was copied. A wrong copy is deleted.
    pub fn take(&self, dir: &Path, to: &Path) -> Result<(), Problem> {
        let from = open(&dir.join(&self.name))?;
        let mut copy = OpenOptions::new().write(true).create_new(true).open(to)?;
        let checked = self.copy(from, &mut copy);
        drop(copy);
        if checked.is_err() {
            let _ = std::fs::remove_file(to);
        }
        checked
    }

    fn copy(&self, from: File, to: &mut File) -> Result<(), Problem> {
        // One byte more, to see that there is more.
        let mut from = from.take(self.size + 1);
        let mut hash = Sha256::new();
        let mut size = 0;
        let mut buffer = vec![0; 256 * 1024];
        loop {
            let read = from.read(&mut buffer)?;
            if read == 0 {
                break;
            }
            hash.update(&buffer[..read]);
            to.write_all(&buffer[..read])?;
            size += read as u64;
        }
        let hash: String = hash.finalize().iter().map(|b| format!("{b:02x}")).collect();
        if size != self.size || hash != self.sha256 {
            return Err(Problem::Invalid("the installer is not the signed one"));
        }
        to.sync_all()?;
        Ok(())
    }

    pub fn version_text(&self) -> String {
        let [a, b, c] = self.version;
        format!("{a}.{b}.{c}")
    }
}

/// This computer, as the description names it.
fn platform() -> String {
    format!("{}-{}", std::env::consts::OS, std::env::consts::ARCH)
}

/// `1.2.3`: three numbers, nothing else.
fn version(text: &str) -> Option<Version> {
    let number = |part: &str| {
        let digits = part.bytes().all(|b| b.is_ascii_digit());
        let plain =
            digits && (1..=6).contains(&part.len()) && (part == "0" || !part.starts_with('0'));
        plain.then(|| part.parse().ok()).flatten()
    };
    let parts: Vec<u32> = text.split('.').map(number).collect::<Option<_>>()?;
    parts.try_into().ok()
}

/// A file name that can never lead to another folder.
fn plain_name(name: &str) -> bool {
    let good = |b: u8| b.is_ascii_alphanumeric() || b"._-".contains(&b);
    (1..=100).contains(&name.len()) && name.bytes().all(good) && !name.starts_with(['.', '-'])
}

fn small_file(path: &Path, max: u64) -> Result<Vec<u8>, Problem> {
    let mut bytes = Vec::new();
    open(path)?.take(max + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > max {
        return Err(Problem::Invalid("a file is too large"));
    }
    Ok(bytes)
}

/// Opens a file that somebody else made: never a link, a device or a pipe.
fn open(path: &Path) -> Result<File, Problem> {
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    let file = options.open(path)?;
    if !file.metadata()?.is_file() {
        return Err(Problem::Invalid("it is not a file"));
    }
    Ok(file)
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use ed25519_compact::{KeyPair, Seed};
    use std::fs;
    use std::path::PathBuf;

    /// A new empty folder, deleted at the end of the test.
    pub struct Folder(pub PathBuf);

    impl Folder {
        pub fn new() -> Self {
            let dir = std::env::temp_dir()
                .join(format!("OSNotepad-updater-test-{}", crate::random_hex(8)));
            fs::create_dir(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for Folder {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    pub fn keys() -> KeyPair {
        KeyPair::from_seed(Seed::new([7; 32]))
    }

    pub fn description(version: &str, installer: &[u8]) -> String {
        let sha256: String = Sha256::digest(installer)
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        serde_json::json!({
            "app": "osnotepad",
            "version": version,
            "notes": ["Something new"],
            "files": {platform(): {"name": "new.bin", "size": installer.len(), "sha256": sha256}}
        })
        .to_string()
    }

    /// Puts a signed release into `dir`.
    pub fn download(dir: &Path, description: &str, installer: &[u8]) {
        let signature = keys().sk.sign(description, None);
        fs::create_dir_all(dir).unwrap();
        fs::write(dir.join(MANIFEST), description).unwrap();
        fs::write(dir.join(SIGNATURE), BASE64.encode(*signature) + "\n").unwrap();
        fs::write(dir.join("new.bin"), installer).unwrap();
    }

    fn why<T: std::fmt::Debug>(result: Result<T, Problem>) -> &'static str {
        match result {
            Err(Problem::Invalid(why)) => why,
            other => panic!("{other:?}"),
        }
    }

    #[test]
    fn a_signed_newer_release_is_taken() {
        let dir = Folder::new();
        download(&dir.0, &description("1.3.0", b"installer"), b"installer");
        let release = read(&dir.0, &keys().pk, [1, 2, 9]).unwrap();
        assert_eq!(release.version_text(), "1.3.0");
        let copy = dir.0.join("copy");
        release.take(&dir.0, &copy).unwrap();
        assert_eq!(fs::read(copy).unwrap(), b"installer");
    }

    #[test]
    fn only_our_signature_counts() {
        let dir = Folder::new();
        let good = description("1.3.0", b"installer");
        download(&dir.0, &good, b"installer");
        let other = KeyPair::from_seed(Seed::new([8; 32])).pk;
        assert_eq!(
            why(read(&dir.0, &other, [1, 0, 0])),
            "the signature is not right"
        );

        fs::write(dir.0.join(MANIFEST), good + " ").unwrap();
        assert_eq!(
            why(read(&dir.0, &keys().pk, [1, 0, 0])),
            "the signature is not right"
        );

        for unusable in ["", "no base64!", "c2hvcnQ="] {
            fs::write(dir.0.join(SIGNATURE), unusable).unwrap();
            assert_eq!(
                why(read(&dir.0, &keys().pk, [1, 0, 0])),
                "the signature cannot be read"
            );
        }
    }

    #[test]
    fn the_same_or_an_older_version_is_refused() {
        let dir = Folder::new();
        download(&dir.0, &description("1.3.0", b"x"), b"x");
        for installed in [[1, 3, 0], [1, 3, 1], [1, 10, 0], [2, 0, 0]] {
            assert_eq!(
                why(read(&dir.0, &keys().pk, installed)),
                "the version is not newer"
            );
        }
    }

    #[test]
    fn an_installer_that_was_swapped_is_refused_and_deleted() {
        let dir = Folder::new();
        for other in [&b"INSTALLER"[..], b"installer and more", b"short", b""] {
            download(&dir.0, &description("1.3.0", b"installer"), other);
            let release = read(&dir.0, &keys().pk, [1, 0, 0]).unwrap();
            let copy = dir.0.join("copy");
            assert_eq!(
                why(release.take(&dir.0, &copy)),
                "the installer is not the signed one"
            );
            assert!(!copy.exists());
        }
    }

    #[test]
    fn a_signed_description_that_cannot_be_used_is_refused() {
        let dir = Folder::new();
        let good = description("1.3.0", b"x");
        for (from, to) in [
            ("\"app\":\"osnotepad\"", "\"app\":\"other\""),
            ("1.3.0", "1.3"),
            ("1.3.0", "1.3.0-rc1"),
            ("new.bin", "../new.bin"),
            ("\"size\":1", "\"size\":0"),
            ("\"size\":1", "\"size\":600000000"),
            ("\"size\":1", "\"size\":-1"),
            (&platform(), "another-computer"),
        ] {
            assert!(good.contains(from), "{from}");
            download(&dir.0, &good.replace(from, to), b"x");
            why(read(&dir.0, &keys().pk, [1, 0, 0]));
        }
    }

    #[cfg(unix)]
    #[test]
    fn a_link_or_a_pipe_is_not_followed() {
        let dir = Folder::new();
        download(&dir.0, &description("1.3.0", b"x"), b"x");
        let release = read(&dir.0, &keys().pk, [1, 0, 0]).unwrap();
        let (file, copy) = (dir.0.join("new.bin"), dir.0.join("copy"));
        fs::rename(&file, dir.0.join("real")).unwrap();
        std::os::unix::fs::symlink("real", &file).unwrap();
        assert!(release.take(&dir.0, &copy).is_err());
        fs::remove_file(&file).unwrap();
        fs::create_dir(&file).unwrap();
        assert!(release.take(&dir.0, &copy).is_err());
    }

    #[test]
    fn reads_versions_like_the_app() {
        assert_eq!(version("0.10.2"), Some([0, 10, 2]));
        for bad in [
            "", "1", "1.2", "1.2.3.4", "1.2.x", "01.2.3", "+1.2.3", "1.2.3 ", "1..3",
        ] {
            assert_eq!(version(bad), None, "{bad}");
        }
        assert!(installed_version() > [0, 0, 0]);
    }

    #[test]
    fn reads_the_key_file() {
        let key = BASE64.encode(*keys().pk);
        assert_eq!(
            read_key(&format!("# A comment\r\n\r\n{key}\r\n")),
            Some(keys().pk)
        );
        assert_eq!(read_key("# Only a comment\n"), None);
        assert_eq!(read_key("no key"), None);
    }
}
