//! This device's services, reached as the built-in JIT reaches them: through the tunnel it
//! uses, which the iSH app brings up for this (/proc/ish/tunnel, app/BuiltinJIT.m), with its
//! pairing file, a RemotePairing one, and the tunnel to the services and their RSD handshake
//! made as StikJIT makes them (idevice's tunnel_create_rppairing). The device says its UDID
//! in that handshake, which an app is signed for: this device's only. The signed app is
//! installed as Feather's idevice installer installs it (DeviceInstaller): the bundle goes to
//! the device as it is and is installed as a Developer app, which replaces the app even while
//! it runs (iSH itself too). Its files go each mapped rather than read, AFC writing them a
//! megabyte at a time, so that a large binary is not held in memory.

use anyhow::{bail, Context, Result};
use idevice::afc::errors::AfcError;
use idevice::afc::opcode::AfcFopenMode;
use idevice::afc::AfcClient;
use idevice::installation_proxy::InstallationProxyClient;
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::adapter::Adapter;
use idevice::tcp::handle::AdapterHandle;
use idevice::{IdeviceError, IdeviceService, RsdService};
use std::fs::{self, File};
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use tokio::net::TcpStream;

const TUNNEL: &str = "/proc/ish/tunnel";

/// What the device is on now (app/DeviceStatus.m): its line "interfaces: " names them
const NETWORK: &str = "/proc/ish/network";

/// The iSH app's installer (app/AppInstaller.m): an app's guest path written, the app
/// uploads and installs it natively; a read says how far it got
const INSTALL: &str = "/proc/ish/install";

/// Where InstallationProxy installs an app from, in AFC's view of the device: the app is
/// uploaded there first
const PUBLIC_STAGING: &str = "PublicStaging";

/// The name this host gives the device as it verifies the pairing
const HOST_NAME: &str = "iSH";

/// The tunnel /proc/ish/tunnel brought up, and where it says the device's Remote Pairing
/// service is; `down` takes it down
pub struct Tunnel {
    address: IpAddr,
    port: u16,
}

/// The device's services: the tunnel to them, and the services they listed
struct Services {
    adapter: AdapterHandle,
    handshake: RsdHandshake,
}

/// The JIT's pairing file (BuiltinJIT's pairingFileURL), in the app's Documents, which
/// iSH mounts in the home directory
fn pairing_path() -> Result<PathBuf> {
    let home = std::env::var_os("HOME").context("HOME is not set")?;
    Ok(PathBuf::from(home).join("Documents/StikJIT/pairingFile.plist"))
}

/// Fails unless the device is on Wi-Fi: on cellular alone (2026-11-29) the device's Remote
/// Pairing service listens on loopback only, where it resets an app's connection, and refuses
/// one through the tunnel
fn require_wifi() -> Result<()> {
    let report =
        fs::read_to_string(NETWORK).with_context(|| format!("Unable to read {NETWORK}"))?;
    let interfaces = report
        .lines()
        .find_map(|line| line.strip_prefix("interfaces: "))
        .with_context(|| format!("{NETWORK} has no line \"interfaces: \":\n{report}"))?;
    if !interfaces.split(' ').any(|interface| interface == "wifi") {
        bail!(
            "The device is not on Wi-Fi (its interfaces: {interfaces}): its services are reached \
             through the tunnel only on Wi-Fi, so connect to Wi-Fi first"
        );
    }
    Ok(())
}

impl Tunnel {
    /// The tunnel brought up, and what /proc/ish/tunnel then says: its first line
    /// "tunnel: up", and the lines "address: " and "remote pairing port: ". On Wi-Fi only,
    /// where the device's services take its connections.
    pub fn up() -> Result<Self> {
        require_wifi()?;
        if let Err(error) = fs::write(TUNNEL, "up") {
            if error.kind() == io::ErrorKind::NotFound {
                bail!("This iSH app has no {TUNNEL}, which reaches the device's services: it is older than ipa-install");
            }
            let report = fs::read_to_string(TUNNEL).with_context(|| {
                format!("Unable to read {TUNNEL} after it failed to come up ({error})")
            })?;
            bail!("The tunnel to the device's services did not come up ({error}):\n{report}");
        }
        let report =
            fs::read_to_string(TUNNEL).with_context(|| format!("Unable to read {TUNNEL}"))?;
        if report.lines().next() != Some("tunnel: up") {
            bail!("{TUNNEL} says the tunnel is not up, after it was brought up:\n{report}");
        }
        let field = |key: &str| {
            report
                .lines()
                .find_map(|line| line.strip_prefix(key))
                .with_context(|| format!("{TUNNEL} has no line {key:?}:\n{report}"))
        };
        let address = field("address: ")?;
        let port = field("remote pairing port: ")?;
        Ok(Self {
            address: address
                .parse()
                .with_context(|| format!("{TUNNEL}'s address is not one: {address:?}"))?,
            port: port
                .parse()
                .with_context(|| format!("{TUNNEL}'s remote pairing port is not one: {port:?}"))?,
        })
    }

    pub fn down(self) -> Result<()> {
        fs::write(TUNNEL, "down")
            .with_context(|| format!("Unable to take the tunnel down ({TUNNEL})"))
    }

    pub fn describe(&self) -> String {
        format!(
            "the Remote Pairing service at {}:{}",
            self.address, self.port
        )
    }

    /// The JIT's pairing verified, the tunnel to the services made, and their RSD handshake
    async fn services(&self) -> Result<Services> {
        let path = pairing_path()?;
        let bytes = fs::read(&path).with_context(|| {
            format!(
                "Unable to read the JIT's pairing file, {}: pair in iSH's Settings › JIT",
                path.display()
            )
        })?;
        let mut pairing = RpPairingFile::from_bytes(&bytes)
            .with_context(|| format!("{} is not a RemotePairing pairing file", path.display()))?;

        let address = SocketAddr::new(self.address, self.port);
        let stream = TcpStream::connect(address).await.with_context(|| {
            format!("Unable to reach the device's Remote Pairing service at {address}")
        })?;
        let mut client = RemotePairingClient::new(RpPairingSocket::new(stream), HOST_NAME);
        // RemotePairingClient::connect without its fallback, a pairing made anew: the pairing
        // is the JIT's, made already, and one the device no longer takes is made again in
        // Settings
        client
            .attempt_pair_verify()
            .await
            .context("The device's Remote Pairing service did not start its verification")?;
        client
            .validate_pairing(&mut pairing)
            .await
            .with_context(|| {
                format!(
                    "The device did not take the pairing file {}: pair again in iSH's Settings › JIT",
                    path.display()
                )
            })?;

        let listener = client
            .create_tcp_listener()
            .await
            .context("The device made no tunnel to its services")?;
        let stream = TcpStream::connect(SocketAddr::new(self.address, listener))
            .await
            .with_context(|| {
                format!(
                    "Unable to reach the device's tunnel at {}:{listener}",
                    self.address
                )
            })?;
        let tunnel = connect_tls_psk_tunnel_native(stream, client.encryption_key())
            .await
            .context("Unable to open the tunnel to the device's services")?;
        let client_address: IpAddr = tunnel.info.client_address.parse().with_context(|| {
            format!(
                "The tunnel's client address is not one: {:?}",
                tunnel.info.client_address
            )
        })?;
        let server_address: IpAddr = tunnel.info.server_address.parse().with_context(|| {
            format!(
                "The tunnel's server address is not one: {:?}",
                tunnel.info.server_address
            )
        })?;
        let mtu = tunnel.info.mtu as usize;
        let rsd_port = tunnel.info.server_rsd_port;
        let mut adapter = Adapter::new(
            Box::new(tunnel.into_inner()),
            client_address,
            server_address,
        );
        // Segments as large as the tunnel takes (its MTU, 16000 on iOS 27, less IPv6's and TCP's
        // headers), each one TLS record: idevice's FFI capped them at 8192, and the upload ran
        // a third slower for the twice as many records and writes
        adapter.set_mss(mtu - 60);
        let mut adapter = adapter.to_async_handle();
        let rsd = adapter
            .connect(rsd_port)
            .await
            .context("Unable to reach the device's service list (RSD)")?;
        let handshake = RsdHandshake::new(rsd)
            .await
            .context("The device's service list (RSD) did not answer")?;
        Ok(Services { adapter, handshake })
    }

    /// This device's UDID, as the device says it in its RSD handshake
    pub async fn udid(&self) -> Result<String> {
        let services = self.services().await?;
        let properties = &services.handshake.properties;
        Ok(properties
            .get("UniqueDeviceID")
            .and_then(plist::Value::as_string)
            .with_context(|| {
                format!("The device's RSD handshake has no UniqueDeviceID string: {properties:?}")
            })?
            .to_string())
    }

    /// Installs the signed app at `app`: uploaded to PublicStaging, in place of an earlier
    /// upload of the same name, whose files would otherwise stay in the bundle, and installed
    /// from there as a Developer app
    pub async fn install(&self, app: &Path, step: &dyn Fn(&str)) -> Result<()> {
        let Services {
            mut adapter,
            mut handshake,
        } = self.services().await?;
        let name = app
            .file_name()
            .and_then(|name| name.to_str())
            .with_context(|| format!("The app's name is not UTF-8: {}", app.display()))?;
        let remote = format!("{PUBLIC_STAGING}/{name}");

        let mut afc = AfcClient::connect_rsd(&mut adapter, &mut handshake)
            .await
            .context("Unable to reach the device's file service (AFC)")?;
        if exists(&mut afc, PUBLIC_STAGING).await? {
            if exists(&mut afc, &remote).await? {
                afc.remove_all(&remote)
                    .await
                    .with_context(|| format!("Unable to remove the earlier upload {remote}"))?;
            }
        } else {
            afc.mk_dir(PUBLIC_STAGING)
                .await
                .with_context(|| format!("Unable to make {PUBLIC_STAGING} on the device"))?;
        }
        let (files, bytes) = upload(&mut afc, app, &remote).await?;
        afc.shutdown()
            .await
            .context("Unable to close the device's file service (AFC)")?;
        step(&format!(
            "Uploaded {files} files, {:.1} MB, to {remote}",
            bytes as f64 / 1e6
        ));

        let mut proxy = InstallationProxyClient::connect_rsd(&mut adapter, &mut handshake)
            .await
            .context("Unable to reach the device's installer (installation_proxy)")?;
        let mut options = plist::Dictionary::new();
        options.insert("PackageType".to_string(), "Developer".into());
        proxy
            .upgrade_with_callback(
                remote,
                Some(plist::Value::Dictionary(options)),
                |(percent, ())| async move { eprintln!("  installing: {percent}%") },
                (),
            )
            .await
            .context("Unable to install the app")?;
        proxy
            .shutdown()
            .await
            .context("Unable to close the device's installer (installation_proxy)")
    }
}

/// Whether `path` is on the device, in AFC's view of it: AFC says "object not found" of one
/// that is not
async fn exists(afc: &mut AfcClient, path: &str) -> Result<bool> {
    match afc.get_file_info(path).await {
        Ok(_) => Ok(true),
        Err(IdeviceError::Afc(AfcError::ObjectNotFound)) => Ok(false),
        Err(error) => Err(error).with_context(|| format!("Unable to look up {path} on the device")),
    }
}

/// Uploads the directory `local` to `remote`, which is not there yet, each file mapped: AFC
/// writes it from the mapping a megabyte at a time. Gives how many files, and bytes, went.
async fn upload(afc: &mut AfcClient, local: &Path, remote: &str) -> Result<(usize, u64)> {
    let mut files = 0;
    let mut bytes = 0;
    let mut directories = vec![(local.to_path_buf(), remote.to_string())];
    while let Some((local, remote)) = directories.pop() {
        afc.mk_dir(&remote)
            .await
            .with_context(|| format!("Unable to make {remote} on the device"))?;
        let mut entries = fs::read_dir(&local)
            .with_context(|| format!("Unable to read {}", local.display()))?
            .collect::<io::Result<Vec<_>>>()?;
        entries.sort_by_key(|entry| entry.file_name());
        for entry in entries {
            let path = entry.path();
            let name = entry.file_name();
            let name = name
                .to_str()
                .with_context(|| format!("A name that is not UTF-8: {}", path.display()))?;
            let child = format!("{remote}/{name}");
            let file_type = entry.file_type()?;
            if file_type.is_dir() {
                directories.push((path, child));
            } else if file_type.is_file() {
                let file = File::open(&path)
                    .with_context(|| format!("Unable to open {}", path.display()))?;
                let length = file.metadata()?.len();
                let mut descriptor = afc
                    .open(&child, AfcFopenMode::WrOnly)
                    .await
                    .with_context(|| format!("Unable to make {child} on the device"))?;
                // An empty file has nothing to map (mmap takes no length 0)
                let written = if length == 0 {
                    Ok(())
                } else {
                    // Safety: the signed app is not written while it is uploaded.
                    let data = unsafe { memmap2::Mmap::map(&file)? };
                    descriptor.write_entire(&data).await
                };
                // Closed even when the write failed, or the device keeps the file open
                let closed = descriptor.close().await;
                written
                    .and(closed)
                    .with_context(|| format!("Unable to upload {}", path.display()))?;
                files += 1;
                bytes += length;
            } else {
                bail!(
                    "Not uploaded, being neither a file nor a directory (a symbolic link?): {}",
                    path.display()
                );
            }
        }
    }
    Ok((files, bytes))
}

/// Installs the signed app at `app` by way of the iSH app, which uploads and installs it
/// natively through the tunnel, which is up (/proc/ish/install): the write returns once it
/// is installed, and what a read says meanwhile is told as it changes. The app reads the
/// files where the root keeps them, where a symbolic link is a file: one fails here first.
pub fn install_by_host(app: &Path, step: &dyn Fn(&str)) -> Result<()> {
    for entry in walkdir::WalkDir::new(app) {
        let entry = entry?;
        if entry.file_type().is_symlink() {
            bail!(
                "Not installed by the iSH app, being a symbolic link: {}",
                entry.path().display()
            );
        }
    }
    let path =
        fs::canonicalize(app).with_context(|| format!("Unable to resolve {}", app.display()))?;
    let path = path
        .to_str()
        .with_context(|| format!("A path that is not UTF-8: {}", path.display()))?
        .to_string();
    let mut installer = match fs::OpenOptions::new().write(true).open(INSTALL) {
        Ok(installer) => installer,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            bail!("This iSH app has no {INSTALL}, which installs an app natively: it is older than ipa-install")
        }
        Err(error) => return Err(error).with_context(|| format!("Unable to open {INSTALL}")),
    };
    let done = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let watcher = {
        let done = done.clone();
        std::thread::spawn(move || {
            let mut last = String::new();
            while !done.load(std::sync::atomic::Ordering::Relaxed) {
                if let Ok(report) = fs::read_to_string(INSTALL) {
                    let progress: Vec<&str> = report
                        .lines()
                        .filter(|line| {
                            line.starts_with("state: ")
                                || line.starts_with("uploaded: ")
                                || line.starts_with("installed: ")
                        })
                        .collect();
                    let progress = progress.join(", ");
                    if progress != last {
                        eprintln!("  {progress}");
                        last = progress;
                    }
                }
                std::thread::sleep(std::time::Duration::from_millis(500));
            }
        })
    };
    use std::io::Write;
    let written = installer.write_all(path.as_bytes());
    done.store(true, std::sync::atomic::Ordering::Relaxed);
    watcher.join().expect("the progress thread does not panic");
    let report =
        fs::read_to_string(INSTALL).with_context(|| format!("Unable to read {INSTALL}"))?;
    if let Err(error) = written {
        bail!("The iSH app did not install {path} ({error}):\n{report}");
    }
    for line in report.lines() {
        if line.starts_with("upload took: ") || line.starts_with("install took: ") {
            step(line);
        }
    }
    if report.lines().next() != Some("state: installed") {
        bail!("{INSTALL} says the app is not installed, after it was:\n{report}");
    }
    Ok(())
}
