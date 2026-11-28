//! The app made ready to sign with an Apple Account, as Feather's SigningHandler makes it
//! before it signs with one: its signatures and profile removed, and its bundle identifiers
//! made the team's, as Impactor makes them (the team ID added: an identifier is registered
//! to one team only).

use anyhow::{Context, Result};
use plist::{Dictionary, Value};
use std::fs;
use std::path::Path;
use walkdir::WalkDir;

fn read_info(bundle: &Path) -> Result<Dictionary> {
    let path = bundle.join("Info.plist");
    Value::from_file(&path)
        .with_context(|| format!("Unable to read {}", path.display()))?
        .into_dictionary()
        .with_context(|| format!("{} is not a dictionary", path.display()))
}

fn write_info(bundle: &Path, info: Dictionary) -> Result<()> {
    let path = bundle.join("Info.plist");
    Value::Dictionary(info)
        .to_file_xml(&path)
        .with_context(|| format!("Unable to write {}", path.display()))
}

/// Replaces `old` with `new` in the string at `key`; whether it changed
fn rename(dictionary: &mut Dictionary, key: &str, old: &str, new: &str) -> bool {
    let Some(Value::String(value)) = dictionary.get_mut(key) else {
        return false;
    };
    let renamed = value.replace(old, new);
    if renamed == *value {
        return false;
    }
    *value = renamed;
    true
}

/// Feather's _removePresetFiles: what a signature before left, which signing makes again
fn remove_preset_files(app: &Path) -> Result<()> {
    let mut paths: Vec<_> = [
        "_CodeSignature",
        "embedded.mobileprovision",
        "com.apple.WatchPlaceholder",
        "SignedByEsign",
    ]
    .iter()
    .map(|name| app.join(name))
    .collect();
    for entry in WalkDir::new(app).min_depth(1) {
        let entry = entry?;
        if entry.file_type().is_dir() && entry.file_name() == "_CodeSignature" {
            paths.push(entry.into_path());
        }
    }
    for path in paths {
        let removed = match fs::symlink_metadata(&path) {
            Ok(metadata) if metadata.is_dir() => fs::remove_dir_all(&path),
            Ok(_) => fs::remove_file(&path),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => Err(error),
        };
        removed.with_context(|| format!("Unable to remove {}", path.display()))?;
    }
    Ok(())
}

/// Feather's _modifyPluginIdentifiers: each bundle in the app (its extensions, a watch app)
/// named for the app's new identifier, and what of theirs names the app
fn rename_plugins(app: &Path, old: &str, new: &str) -> Result<()> {
    for entry in WalkDir::new(app).min_depth(1) {
        let entry = entry?;
        let path = entry.path();
        let bundle = path
            .extension()
            .is_some_and(|extension| extension == "app" || extension == "appex");
        if !entry.file_type().is_dir() || !bundle {
            continue;
        }
        let mut info = read_info(path)?;
        let mut changed = rename(&mut info, "CFBundleIdentifier", old, new);
        changed |= rename(&mut info, "WKCompanionAppBundleIdentifier", old, new);
        if let Some(Value::Dictionary(extension)) = info.get_mut("NSExtension") {
            if let Some(Value::Dictionary(attributes)) = extension.get_mut("NSExtensionAttributes")
            {
                changed |= rename(attributes, "WKAppBundleIdentifier", old, new);
            }
            changed |= rename(extension, "NSExtensionFileProviderDocumentGroup", old, new);
        }
        if changed {
            write_info(path, info)?;
        }
    }
    Ok(())
}

/// Makes the app ready to sign for `team_id`; gives its bundle identifier
pub fn prepare(app: &Path, team_id: &str) -> Result<String> {
    let mut info = read_info(app)?;
    let old = info
        .get("CFBundleIdentifier")
        .and_then(Value::as_string)
        .with_context(|| {
            format!(
                "{} has no CFBundleIdentifier",
                app.join("Info.plist").display()
            )
        })?
        .to_string();
    let suffix = format!(".{team_id}");
    let new = if old.ends_with(&suffix) {
        old.clone()
    } else {
        format!("{old}{suffix}")
    };
    if new != old {
        rename_plugins(app, &old, &new)?;
        // Feather's _modifyDict: the background tasks named after the identifier are listed
        // with the new one too, as iOS registers only those the Info.plist lists
        if let Some(Value::Array(permitted)) = info.get_mut("BGTaskSchedulerPermittedIdentifiers") {
            let renamed: Vec<Value> = permitted
                .iter()
                .filter_map(Value::as_string)
                .map(|identifier| Value::String(identifier.replace(&old, &new)))
                .filter(|identifier| !permitted.contains(identifier))
                .collect();
            permitted.extend(renamed);
        }
        info.insert("CFBundleIdentifier".to_string(), Value::String(new.clone()));
    }
    info.remove("UISupportedDevices");
    write_info(app, info)?;
    remove_preset_files(app)?;
    Ok(new)
}
