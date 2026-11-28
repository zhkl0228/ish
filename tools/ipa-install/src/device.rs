//! This device's services, reached as the built-in JIT reaches them: through the tunnel it
//! uses, which the iSH app brings up for this (/proc/ish/tunnel, app/BuiltinJIT.m), with its
//! pairing file, a RemotePairing one, and the tunnel to the services and their RSD handshake
//! made as StikJIT makes them (idevice's tunnel_create_rppairing). The device says its UDID
//! in that handshake, which an app is signed for: this device's only. The signed app is
//! installed as Feather's idevice installer installs it (DeviceInstaller): the bundle goes to
//! the device as it is and is installed as a Developer app, which replaces the app even while
//! it runs (iSH itself too).

use anyhow::{bail, Context, Result};
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket,
};
use idevice::rsd::RsdHandshake;
use idevice::tcp::adapter::Adapter;
use idevice::tcp::handle::AdapterHandle;
use idevice::utils::installation::install_package_with_callback_rsd;
use std::fs;
use std::io;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use tokio::net::TcpStream;

const TUNNEL: &str = "/proc/ish/tunnel";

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

impl Tunnel {
    /// The tunnel brought up, and what /proc/ish/tunnel then says: its first line
    /// "tunnel: up", and the lines "address: " and "remote pairing port: "
    pub fn up() -> Result<Self> {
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
        adapter.set_mss(mtu.min(8192) - 60);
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

    /// Installs the signed app at `app`
    pub async fn install(&self, app: &Path) -> Result<()> {
        let Services {
            mut adapter,
            mut handshake,
        } = self.services().await?;
        install_package_with_callback_rsd(
            &mut adapter,
            &mut handshake,
            app,
            None,
            |(percent, ())| async move { eprintln!("  installing: {percent}%") },
            (),
        )
        .await
        .context("Unable to install the app")
    }
}
