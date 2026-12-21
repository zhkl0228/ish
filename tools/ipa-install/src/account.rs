//! The Apple Account: its sign-in, two-factor authentication included, and the session it
//! leaves, kept in ~/.config/ipa-install (which an update of the app keeps, as all of /root).

use anyhow::{bail, Context, Result};
use plume_core::auth::{Account, TwoFactorAction, TwoFactorMethod, TwoFactorRequest};
use plume_core::developer::qh::teams::Team;
use plume_core::developer::DeveloperSession;
use plume_core::AnisetteConfiguration;
use serde::{Deserialize, Serialize};
use std::fs;
use std::io::{self, BufRead, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::PathBuf;

/// What a sign-in leaves: the session Apple's developer services take, as Feather keeps it
/// (no password), and the team signed for last, which `--team` sets
#[derive(Serialize, Deserialize)]
struct Session {
    email: String,
    adsid: String,
    token: String,
    team: Option<String>,
}

/// ~/.config/ipa-install: the session, the anisette provisioning (omnisette's), and each team's
/// development key (plume_core's keys/<team>/key.pem, which picks the team's certificate)
pub fn config_dir() -> Result<PathBuf> {
    let base = match std::env::var_os("XDG_CONFIG_HOME") {
        Some(base) => PathBuf::from(base),
        None => PathBuf::from(std::env::var_os("HOME").context("HOME is not set")?).join(".config"),
    };
    let dir = base.join("ipa-install");
    fs::create_dir_all(&dir).with_context(|| format!("Unable to create {}", dir.display()))?;
    Ok(dir)
}

fn session_path() -> Result<PathBuf> {
    Ok(config_dir()?.join("session.json"))
}

/// The kept session; none before a sign-in
fn load_session() -> Result<Option<Session>> {
    let path = session_path()?;
    let text = match fs::read_to_string(&path) {
        Ok(text) => text,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => {
            return Err(error).with_context(|| format!("Unable to read {}", path.display()))
        }
    };
    serde_json::from_str(&text)
        .map(Some)
        .with_context(|| format!("Unable to read {}", path.display()))
}

fn save_session(session: &Session) -> Result<()> {
    let path = session_path()?;
    // The session signs as the account: for this user only
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&path)
        .with_context(|| format!("Unable to write {}", path.display()))?;
    file.write_all(serde_json::to_string_pretty(session)?.as_bytes())?;
    Ok(())
}

pub fn anisette() -> Result<AnisetteConfiguration> {
    Ok(AnisetteConfiguration::default().set_configuration_path(config_dir()?))
}

fn read_line(prompt: &str) -> io::Result<String> {
    eprint!("{prompt}");
    io::stderr().flush()?;
    let mut line = String::new();
    if io::stdin().lock().read_line(&mut line)? == 0 {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "standard input ended",
        ));
    }
    Ok(line.trim().to_string())
}

/// Asks for the code Apple sent, or (typing "sms") for one by text message instead, as
/// Feather's sign-in offers
fn two_factor(request: TwoFactorRequest) -> Result<TwoFactorAction, String> {
    let phones = &request.trusted_phone_numbers;
    let prompt = match request.method {
        TwoFactorMethod::Device if !phones.is_empty() => {
            "Verification code sent to your devices (or sms, to have one sent by text message): "
        }
        TwoFactorMethod::Device => "Verification code sent to your devices: ",
        TwoFactorMethod::Sms => "Verification code sent by text message: ",
    };
    let input = read_line(prompt).map_err(|error| error.to_string())?;
    if input != "sms" || phones.is_empty() {
        return Ok(TwoFactorAction::SubmitCode(input));
    }
    if phones.len() == 1 {
        return Ok(TwoFactorAction::SendSms(phones[0].id));
    }
    for (index, phone) in phones.iter().enumerate() {
        eprintln!("  {}. {}", index + 1, phone.number_with_dial_code);
    }
    let choice = read_line("Send it to: ").map_err(|error| error.to_string())?;
    let index: usize = choice
        .parse()
        .map_err(|_| format!("Not one of the numbers listed: {choice}"))?;
    let phone = index
        .checked_sub(1)
        .and_then(|index| phones.get(index))
        .ok_or_else(|| format!("Not one of the numbers listed: {choice}"))?;
    Ok(TwoFactorAction::SendSms(phone.id))
}

pub async fn login(email: Option<String>, password: Option<String>) -> Result<()> {
    let previous = load_session()?;
    let email = match (email, &previous) {
        (Some(email), _) => email,
        (None, Some(session)) => {
            let input = read_line(&format!("Apple Account email [{}]: ", session.email))?;
            if input.is_empty() {
                session.email.clone()
            } else {
                input
            }
        }
        (None, None) => read_line("Apple Account email: ")?,
    };
    let password = match password {
        Some(password) => password,
        None => rpassword::prompt_password("Password: ")?,
    };
    let account = Account::login(
        || Ok((email.clone(), password.clone())),
        two_factor,
        anisette()?,
    )
    .await
    .context("Unable to sign in")?;
    let developer = DeveloperSession::using_account(account)
        .await
        .context("Unable to open the developer session")?;
    // The team signed for last is kept when the account signs in again
    let team = previous
        .filter(|previous| previous.email == email)
        .and_then(|previous| previous.team);
    let session = Session {
        email: email.clone(),
        adsid: developer.adsid().clone(),
        token: developer.xcode_gs_token().clone(),
        team,
    };
    save_session(&session)?;
    eprintln!("Signed in as {email}");
    print_teams(&developer.qh_list_teams().await?.teams, &session.team);
    Ok(())
}

pub fn logout() -> Result<()> {
    let path = session_path()?;
    match fs::remove_file(&path) {
        Ok(()) => {
            eprintln!("Signed out");
            Ok(())
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => bail!("Not signed in"),
        Err(error) => Err(error).with_context(|| format!("Unable to remove {}", path.display())),
    }
}

/// The kept session, which DeveloperSession::new checks by listing its teams, as Feather does
/// before it signs
pub async fn restore() -> Result<DeveloperSession> {
    let session = load_session()?.context("Not signed in: sign in with ipa-install login first")?;
    DeveloperSession::new(session.adsid, session.token, anisette()?)
        .await
        .with_context(|| {
            format!(
                "The session of {} was not taken: unless the network failed, sign in again with ipa-install login",
                session.email
            )
        })
}

fn print_teams(teams: &[Team], last: &Option<String>) {
    for team in teams {
        let mark = if last.as_ref() == Some(&team.team_id) {
            "  (signed for last)"
        } else {
            ""
        };
        println!(
            "{}  {} ({}, {}){mark}",
            team.team_id, team.name, team._type, team.status
        );
    }
}

pub async fn teams() -> Result<()> {
    let developer = restore().await?;
    let last = load_session()?.and_then(|session| session.team);
    print_teams(&developer.qh_list_teams().await?.teams, &last);
    Ok(())
}

/// The kind of team a company's is, as the account's teams list says it
const COMPANY: &str = "Company/Organization";

/// The team to sign for: the one named, which has to be the account's; else the one signed
/// for last; else the account's company team, or its only team. The team signed for is kept
/// for the next time.
pub async fn team(developer: &DeveloperSession, named: Option<String>) -> Result<String> {
    let teams = developer.qh_list_teams().await?.teams;
    let listed = || {
        teams
            .iter()
            .map(|team| format!("{} ({}, {})", team.team_id, team.name, team._type))
            .collect::<Vec<_>>()
            .join(", ")
    };
    let has = |id: &String| teams.iter().any(|team| &team.team_id == id);
    let mut session =
        load_session()?.context("Not signed in: sign in with ipa-install login first")?;
    let last = match (&named, &session.team) {
        (None, Some(last)) if !has(last) => {
            eprintln!("The team signed for last, {last}, is the account's no more");
            None
        }
        (None, last) => last.clone(),
        (Some(_), _) => None,
    };
    let companies: Vec<&String> = teams
        .iter()
        .filter(|team| team._type == COMPANY)
        .map(|team| &team.team_id)
        .collect();
    let team = match (named, last) {
        (Some(named), _) if has(&named) => named,
        (Some(named), _) => bail!("The account has no team {named}: its teams are {}", listed()),
        (None, Some(last)) => last,
        (None, None) if companies.len() == 1 => companies[0].clone(),
        (None, None) if teams.len() == 1 => teams[0].team_id.clone(),
        (None, None) => bail!(
            "The account has {} teams, {} of them a company's: name one with --team, which is kept for the next time ({})",
            teams.len(),
            companies.len(),
            listed()
        ),
    };
    if session.team.as_ref() != Some(&team) {
        session.team = Some(team.clone());
        save_session(&session)?;
    }
    Ok(team)
}
