//! Signing with an Apple Account, as Feather's Plume library does it (Plume/src/signing.rs):
//! every target found, the team's development certificate, this device and each target's App
//! ID, capabilities and App Groups registered with Apple, each target's own provisioning
//! profile downloaded and embedded, and every target signed, the deepest first.

use crate::device::{self, Tunnel};
use crate::{account, bundle, ipa, InstallArgs, Uploader};
use anyhow::{bail, Context, Result};
use futures::future::try_join_all;
use plist::{Dictionary, Value};
use plume_core::developer::DeveloperSession;
use plume_core::{
    CertificateIdentity, MachO, MobileProvision, SettingsScope, SigningSettings, UnifiedSigner,
};
use std::collections::{BTreeSet, HashMap};
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::time::Instant;

#[derive(Clone, Copy, PartialEq, Eq)]
enum TargetKind {
    App,
    AppExtension,
    Framework,
    Dylib,
}

impl TargetKind {
    fn from_path(path: &Path) -> Option<Self> {
        if path.is_file() && matches!(path.extension()?.to_str()?, "dylib" | "so") {
            return Some(Self::Dylib);
        }
        match path.extension()?.to_str()? {
            "app" => Some(Self::App),
            "appex" => Some(Self::AppExtension),
            "framework" => Some(Self::Framework),
            _ => None,
        }
    }

    fn needs_profile(self) -> bool {
        matches!(self, Self::App | Self::AppExtension)
    }
}

struct Target {
    path: PathBuf,
    kind: TargetKind,
    identifier: Option<String>,
    name: Option<String>,
    executable: Option<PathBuf>,
    /// The entitlements signed into an app's or extension's binary; `None` when the binary
    /// is unsigned (an ipa built with CODE_SIGNING_ALLOWED=NO), and for other kinds.
    entitlements: Option<Dictionary>,
}

struct RegisteredAppId {
    identifier: String,
    app_id_id: String,
}

fn executable_for(path: &Path, info: Option<&Dictionary>, kind: TargetKind) -> Option<PathBuf> {
    if let Some(executable) = info
        .and_then(|dictionary| dictionary.get("CFBundleExecutable"))
        .and_then(Value::as_string)
    {
        return Some(path.join(executable));
    }
    if kind == TargetKind::Framework {
        return path
            .file_stem()
            .and_then(|name| name.to_str())
            .map(|name| path.join(name));
    }
    None
}

fn target_from_path(path: &Path, kind: TargetKind) -> Result<Target> {
    let info_path = path.join("Info.plist");
    let info = if info_path.exists() {
        Some(
            Value::from_file(&info_path)
                .with_context(|| format!("Unable to read {}", info_path.display()))?
                .into_dictionary()
                .with_context(|| format!("Invalid bundle dictionary: {}", info_path.display()))?,
        )
    } else {
        None
    };
    let identifier = info
        .as_ref()
        .and_then(|dictionary| dictionary.get("CFBundleIdentifier"))
        .and_then(Value::as_string)
        .map(str::to_string);
    if kind.needs_profile() && identifier.is_none() {
        bail!("Missing CFBundleIdentifier in {}", info_path.display());
    }
    let name = info.as_ref().and_then(|dictionary| {
        dictionary
            .get("CFBundleName")
            .or_else(|| dictionary.get("CFBundleDisplayName"))
            .and_then(Value::as_string)
            .map(str::to_string)
    });
    let executable = executable_for(path, info.as_ref(), kind);
    if executable.is_none() && kind != TargetKind::Dylib {
        bail!("Missing executable in {}", path.display());
    }
    let entitlements = if kind.needs_profile() {
        let executable = executable.as_ref().expect("validated executable");
        // Mapped, not read: a large binary is not held in memory for its entitlements
        MachO::entitlements_of(executable)
            .with_context(|| format!("Unable to read entitlements for {}", path.display()))?
    } else {
        None
    };
    Ok(Target {
        path: path.to_path_buf(),
        kind,
        identifier,
        name,
        executable,
        entitlements,
    })
}

/// The app and everything in it that is signed, the deepest first
fn collect_targets(app_path: &Path) -> Result<Vec<Target>> {
    let mut targets = vec![target_from_path(app_path, TargetKind::App)?];
    visit_directory(app_path, &mut targets)?;
    targets.sort_by(|left, right| {
        right
            .path
            .components()
            .count()
            .cmp(&left.path.components().count())
            .then_with(|| left.path.cmp(&right.path))
    });
    Ok(targets)
}

fn is_macho(path: &Path) -> io::Result<bool> {
    let mut magic = [0u8; 4];
    match fs::File::open(path)?.read_exact(&mut magic) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => return Ok(false),
        Err(error) => return Err(error),
    }
    Ok(matches!(
        magic,
        [0xfe, 0xed, 0xfa, 0xce]
            | [0xce, 0xfa, 0xed, 0xfe]
            | [0xfe, 0xed, 0xfa, 0xcf]
            | [0xcf, 0xfa, 0xed, 0xfe]
            | [0xca, 0xfe, 0xba, 0xbe]
            | [0xbe, 0xba, 0xfe, 0xca]
            | [0xca, 0xfe, 0xba, 0xbf]
            | [0xbf, 0xba, 0xfe, 0xca]
    ))
}

fn visit_directory(directory: &Path, targets: &mut Vec<Target>) -> Result<()> {
    for entry in fs::read_dir(directory)? {
        let entry = entry?;
        let file_type = entry.file_type()?;
        if file_type.is_symlink() {
            continue;
        }
        let path = entry.path();
        if let Some(kind) = TargetKind::from_path(&path) {
            if file_type.is_dir() || (kind == TargetKind::Dylib && is_macho(&path)?) {
                targets.push(target_from_path(&path, kind)?);
            }
        }
        if file_type.is_dir() {
            visit_directory(&path, targets)?;
        }
    }
    Ok(())
}

/// The team's development certificate: the one whose key is kept (keys/<team>/key.pem in
/// ~/.config/ipa-install) while Apple still lists it, otherwise a new one. A team with as many
/// as Apple allows gets a new one only once one is revoked, which is asked first.
async fn certificate(
    developer: &DeveloperSession,
    team_id: &String,
) -> Result<CertificateIdentity> {
    let mut ask = || {
        eprint!(
            "The team has as many development certificates as Apple allows. Revoke one to make \
             ipa-install's? Apps signed with it stop launching until they are signed again. [y/N] "
        );
        let mut answer = String::new();
        io::stdin().read_line(&mut answer).is_ok() && answer.trim().eq_ignore_ascii_case("y")
    };
    CertificateIdentity::new_with_session(
        developer,
        account::config_dir()?,
        Some("iSH".to_string()),
        team_id,
        false,
        Some(&mut ask),
    )
    .await
    .context("Unable to prepare a development certificate")
}

/// Registers a target's App ID, and the capabilities its entitlements ask for
async fn register_app_id(
    developer: &DeveloperSession,
    team_id: &String,
    target: &Target,
) -> Result<RegisteredAppId> {
    let identifier = target.identifier.as_ref().expect("validated identifier");
    let name = target.name.as_ref().unwrap_or(identifier);
    let app_id = developer
        .qh_ensure_app_id(team_id, name, identifier)
        .await
        .with_context(|| format!("Unable to register App ID {identifier}"))?;
    // As Impactor does: only a binary that carries entitlements asks for capabilities and
    // App Groups. An unsigned one gets what its App ID has on the developer portal, through
    // its profile.
    if let Some(entitlements) = &target.entitlements {
        developer
            .v1_request_capabilities_for_entitlements(team_id, identifier, entitlements)
            .await
            .with_context(|| format!("Unable to enable capabilities for {identifier}"))?;
    }
    Ok(RegisteredAppId {
        identifier: identifier.clone(),
        app_id_id: app_id.app_id_id,
    })
}

/// Registers the App Groups the targets' entitlements list, `<group>.<team>`, and each such
/// target's own `group.<identifier>.<team>`, and assigns them to the targets' App IDs. A group
/// several targets share is registered once: two requests adding it would race.
async fn register_app_groups(
    developer: &DeveloperSession,
    team_id: &String,
    targets: &[&Target],
    app_ids: &[RegisteredAppId],
) -> Result<()> {
    let mut assignments = Vec::new();
    for (target, app_id) in targets.iter().zip(app_ids) {
        let Some(entitlements) = &target.entitlements else {
            continue;
        };
        let groups = entitlements
            .get("com.apple.security.application-groups")
            .and_then(Value::as_array)
            .map(|groups| {
                groups
                    .iter()
                    .filter_map(Value::as_string)
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        if groups.is_empty() {
            continue;
        }
        let mut names = Vec::with_capacity(groups.len() + 1);
        for group in groups {
            if !group.starts_with("group.") {
                bail!("Invalid App Group identifier: {group}");
            }
            names.push(format!("{group}.{team_id}"));
        }
        names.push(format!("group.{}.{team_id}", app_id.identifier));
        assignments.push((app_id, names));
    }
    let unique: BTreeSet<&String> = assignments.iter().flat_map(|(_, names)| names).collect();
    let registered: HashMap<&String, String> =
        try_join_all(unique.into_iter().map(|name| async move {
            let group = developer
                .qh_ensure_app_group(team_id, name, name)
                .await
                .with_context(|| format!("Unable to register App Group {name}"))?;
            Ok::<_, anyhow::Error>((name, group.application_group))
        }))
        .await?
        .into_iter()
        .collect();
    try_join_all(assignments.iter().map(|(app_id, names)| {
        let group_ids: Vec<String> = names.iter().map(|name| registered[name].clone()).collect();
        async move {
            developer
                .qh_assign_app_group(team_id, &app_id.app_id_id, &group_ids)
                .await
                .with_context(|| format!("Unable to assign App Groups to {}", app_id.identifier))
        }
    }))
    .await?;
    Ok(())
}

/// Downloads a target's profile, checks it is the target's and holds the entitlements the
/// target's binary carries, and embeds it. A profile is downloaded on every signing: it has
/// what the App ID has on the developer portal now.
async fn download_profile(
    developer: &DeveloperSession,
    team_id: &String,
    target: &Target,
    app_ids: &[RegisteredAppId],
) -> Result<()> {
    let identifier = target.identifier.as_ref().expect("validated identifier");
    let app_id = app_ids
        .iter()
        .find(|app_id| &app_id.identifier == identifier)
        .expect("every target with a profile has its App ID registered");
    let profile = developer
        .qh_get_profile(team_id, &app_id.app_id_id)
        .await
        .with_context(|| format!("Unable to download a profile for {identifier}"))?
        .provisioning_profile;
    let provision = MobileProvision::load_with_bytes(profile.encoded_profile.as_ref().to_vec())
        .with_context(|| format!("Invalid provisioning profile for {identifier}"))?;
    if provision.bundle_id().as_deref() != Some(identifier.as_str()) {
        bail!("Apple returned a profile that does not match {identifier}");
    }
    for key in target.entitlements.iter().flat_map(Dictionary::keys) {
        if matches!(
            key.as_str(),
            "application-identifier"
                | "com.apple.developer.team-identifier"
                | "keychain-access-groups"
        ) {
            continue;
        }
        if !provision.entitlements().contains_key(key) {
            bail!("The profile for {identifier} is missing the required entitlement {key}");
        }
    }
    let path = target.path.join("embedded.mobileprovision");
    fs::write(&path, profile.encoded_profile.as_ref())
        .with_context(|| format!("Unable to write {}", path.display()))
}

fn plist_xml(value: &Value) -> Result<String> {
    let mut bytes = Vec::new();
    value.to_writer_xml(&mut bytes)?;
    Ok(String::from_utf8(bytes)?)
}

/// Signs every target, the deepest first: an app or extension with its own profile's
/// entitlements (merged with its binary's, when it has any), the others with none
fn sign_targets(targets: &[Target], identity: &CertificateIdentity) -> Result<()> {
    let mut settings = SigningSettings::default();
    identity.load_into_signing_settings(&mut settings)?;
    settings.set_for_notarization(false);
    settings.set_shallow(true);
    let empty_entitlements = plist_xml(&Value::Dictionary(Dictionary::new()))?;
    for target in targets {
        let mut entitlements = empty_entitlements.clone();
        if target.kind.needs_profile() {
            let identifier = target.identifier.as_ref().expect("validated identifier");
            let profile_path = target.path.join("embedded.mobileprovision");
            let mut profile = MobileProvision::load_with_path(&profile_path)
                .with_context(|| format!("Missing profile for {identifier}"))?;
            if profile.bundle_id().as_deref() != Some(identifier.as_str()) {
                bail!("The embedded profile does not match {identifier}");
            }
            // As Impactor does: the profile's entitlements, merged with the binary's when it
            // has any; an unsigned binary is signed with the profile's as they are.
            if target.entitlements.is_some() {
                let executable = target.executable.clone().expect("validated executable");
                profile
                    .merge_entitlements(executable, identifier)
                    .with_context(|| format!("Unable to merge the entitlements of {identifier}"))?;
            }
            entitlements = plist_xml(&Value::Dictionary(profile.entitlements().clone()))?;
        }
        settings.set_entitlements_xml(SettingsScope::Main, entitlements)?;
        UnifiedSigner::new(settings.clone())
            .sign_path_in_place(&target.path)
            .with_context(|| format!("Unable to sign {}", target.path.display()))?;
    }
    identity
        .key
        .as_ref()
        .expect("load_into_signing_settings took the key")
        .finish()?;
    Ok(())
}

/// From this many bytes to upload, the iSH app uploads and installs the app natively
/// (/proc/ish/install), where ipa-install's own upload runs the tunnel's TCP and TLS under
/// emulation. On 860 (2026-11-29), a 315 MB app: 2.5 s from upload to installed against
/// 4.3 (1.4 s to upload against 3.4); a 7 KB one, 1 s either way.
const HOST_UPLOAD_FROM: u64 = 300_000_000;

/// The bytes of the files in the app, what goes to the device
fn app_bytes(app: &Path) -> Result<u64> {
    let mut bytes = 0;
    for entry in walkdir::WalkDir::new(app) {
        let entry = entry?;
        if entry.file_type().is_file() {
            bytes += entry.metadata()?.len();
        }
    }
    Ok(bytes)
}

fn step(start: Instant, what: &str) {
    eprintln!("[{:6.1} s] {what}", start.elapsed().as_secs_f64());
}

/// Signs the .ipa for this device, and installs it on this device: the tunnel to the
/// device's services up from the first to the last, as long as it all takes
pub async fn install(args: InstallArgs) -> Result<()> {
    let start = Instant::now();
    let tunnel = Tunnel::up()?;
    step(start, &format!("The tunnel is up: {}", tunnel.describe()));
    let installed = sign_and_install(&tunnel, args, start).await;
    // Not seen after an install of iSH itself, which ends iSH as iOS replaces it
    let down = tunnel.down();
    installed?;
    down
}

async fn sign_and_install(tunnel: &Tunnel, args: InstallArgs, start: Instant) -> Result<()> {
    let ipa = args
        .ipa
        .expect("clap asks for the .ipa when no command is given");
    // This device's UDID, as the device says it: the app is signed for it only
    let udid = tunnel.udid().await?;
    let developer = account::restore().await?;
    let team_id = account::team(&developer, args.team).await?;
    step(start, &format!("Signing for team {team_id}, device {udid}"));

    let work = tempfile::Builder::new()
        .prefix("ipa-install-")
        .tempdir()
        .context("Unable to make a working directory")?;
    let app = ipa::unpack(&ipa, work.path())?;
    let identifier = bundle::prepare(&app, &team_id)?;
    let targets = collect_targets(&app)?;
    let profiled: Vec<&Target> = targets
        .iter()
        .filter(|target| target.kind.needs_profile())
        .collect();
    step(
        start,
        &format!(
            "Unpacked {identifier}: {} targets, {} with a profile",
            targets.len(),
            profiled.len()
        ),
    );

    // The certificate, the device and the App IDs do not depend on each other, and are done
    // at the same time; the profiles, which list the certificate and the device, come after.
    let device = async {
        developer
            .qh_ensure_device(&team_id, &args.device_name, &udid)
            .await
            .context("Unable to register the device")
    };
    let app_ids = try_join_all(
        profiled
            .iter()
            .map(|target| register_app_id(&developer, &team_id, target)),
    );
    let (identity, device, app_ids) =
        futures::join!(certificate(&developer, &team_id), device, app_ids);
    device?;
    let app_ids = app_ids?;
    let identity = identity?;
    register_app_groups(&developer, &team_id, &profiled, &app_ids).await?;
    step(
        start,
        &format!(
            "Registered: the device, {} App IDs, the {} certificate",
            app_ids.len(),
            if identity.new { "new" } else { "kept" }
        ),
    );

    try_join_all(
        profiled
            .iter()
            .map(|target| download_profile(&developer, &team_id, target, &app_ids)),
    )
    .await?;
    step(start, &format!("Embedded {} profiles", profiled.len()));

    sign_targets(&targets, &identity)?;
    step(start, &format!("Signed {} targets", targets.len()));

    let bytes = app_bytes(&app)?;
    let uploader = args.uploader.unwrap_or(if bytes >= HOST_UPLOAD_FROM {
        Uploader::Host
    } else {
        Uploader::Guest
    });
    step(
        start,
        &format!(
            "Installing, {:.1} MB, uploaded by {}",
            bytes as f64 / 1e6,
            match uploader {
                Uploader::Guest => "ipa-install",
                Uploader::Host => "the iSH app",
            }
        ),
    );
    match uploader {
        // The device's services reached anew through the tunnel: the connection the UDID
        // came by is not kept idle for as long as a large app takes to sign
        Uploader::Guest => {
            tunnel
                .install(&app, &|what: &str| step(start, what))
                .await?
        }
        // Through the same tunnel, which stays up for it
        Uploader::Host => device::install_by_host(&app, &|what: &str| step(start, what))?,
    }
    step(start, &format!("Installed {identifier}"));
    Ok(())
}
