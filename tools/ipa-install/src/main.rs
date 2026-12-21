//! ipa-install: an .ipa signed with an Apple Account for this device, and installed on it,
//! in iSH.
//!
//! Feather's Apple Account signing (its Plume library) and its idevice installer as a command:
//! the account signs in once (`ipa-install login`, two-factor authentication included) and its
//! session is kept; `ipa-install <ipa>` registers the app's targets with the team (the
//! development certificate, this device, an App ID for the app and each extension, their
//! capabilities and App Groups), embeds each target's own provisioning profile, signs every
//! target, as Feather does, and installs the app, as Feather's idevice installer does. An app
//! is signed for this device only, the one iSH runs on, whose UDID the device says as its
//! services are reached through the tunnel the built-in JIT uses (/proc/ish/tunnel).

mod account;
mod bundle;
mod device;
mod ipa;
mod register;

use anyhow::Result;
use clap::{Args, Parser, Subcommand, ValueEnum};
use std::path::PathBuf;

#[derive(Parser)]
#[command(
    name = "ipa-install",
    version,
    about = "Sign an .ipa with an Apple Account for this device, and install it on this device",
    arg_required_else_help = true,
    args_conflicts_with_subcommands = true,
    subcommand_negates_reqs = true
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Command>,
    #[command(flatten)]
    install: InstallArgs,
}

#[derive(Subcommand)]
enum Command {
    /// Sign in to an Apple Account, and keep its session for signing
    Login {
        /// Apple Account email (press Enter at the prompt to reuse the last signed-in account)
        email: Option<String>,
        /// Its password (asked for, not echoed, when not given)
        #[arg(long)]
        password: Option<String>,
    },
    /// Forget the kept session
    Logout,
    /// List the account's developer teams
    Teams,
}

#[derive(Args)]
pub struct InstallArgs {
    /// The .ipa to sign and install
    #[arg(required = true)]
    pub ipa: Option<PathBuf>,
    /// The team to sign for, kept for the next time (default: the team signed for last, else
    /// the account's company team)
    #[arg(long)]
    pub team: Option<String>,
    /// The name the device is registered with, when the team does not have it yet
    #[arg(long, default_value = "iPhone")]
    pub device_name: String,
    /// Who uploads and installs the signed app: this program, or the iSH app natively
    /// (/proc/ish/install) (default: by the size of the app to upload, the iSH app from
    /// 300 MB on)
    #[arg(long, value_enum)]
    pub uploader: Option<Uploader>,
}

#[derive(Clone, Copy, PartialEq, Eq, ValueEnum)]
pub enum Uploader {
    /// ipa-install, through the tunnel under iSH's emulation
    Guest,
    /// The iSH app, natively (/proc/ish/install)
    Host,
}

#[tokio::main]
async fn main() -> Result<()> {
    rustls::crypto::ring::default_provider()
        .install_default()
        .expect("no other rustls provider is installed before main");
    let cli = Cli::parse();
    match cli.command {
        Some(Command::Login { email, password }) => account::login(email, password).await,
        Some(Command::Logout) => account::logout(),
        Some(Command::Teams) => account::teams().await,
        None => register::install(cli.install).await,
    }
}
