//! The .ipa: a zip of Payload/<name>.app, unpacked to be signed and installed.

use anyhow::{bail, Context, Result};
use std::fs::{self, File};
use std::io::{self, BufReader};
use std::path::{Path, PathBuf};
use zip::ZipArchive;

/// Unpacks the .ipa into `directory`, and gives its app: the one .app in Payload
pub fn unpack(ipa: &Path, directory: &Path) -> Result<PathBuf> {
    let file = File::open(ipa).with_context(|| format!("Unable to open {}", ipa.display()))?;
    ZipArchive::new(BufReader::new(file))
        .and_then(|mut archive| archive.extract(directory))
        .with_context(|| format!("Unable to unpack {}", ipa.display()))?;
    let payload = directory.join("Payload");
    let entries = fs::read_dir(&payload)
        .with_context(|| format!("{} has no Payload directory", ipa.display()))?
        .map(|entry| entry.map(|entry| entry.path()))
        .collect::<io::Result<Vec<_>>>()?;
    let apps: Vec<&PathBuf> = entries
        .iter()
        .filter(|path| path.extension().is_some_and(|extension| extension == "app"))
        .collect();
    if apps.len() != 1 {
        bail!(
            "{}'s Payload holds {} apps, where an .ipa holds one: {:?}",
            ipa.display(),
            apps.len(),
            entries
        );
    }
    Ok(apps[0].clone())
}
