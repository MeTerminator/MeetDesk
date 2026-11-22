use std::ffi::OsString;

#[cfg(windows)]
use std::{io, path::Path};

const DEFAULT_PORT: u16 = 47989;

pub(super) fn base_port(config: &str, arguments: &[OsString]) -> Option<u16> {
    fn port_setting(line: &str) -> Option<&str> {
        let (key, value) = line.split('#').next()?.split_once('=')?;
        (key.trim() == "port").then_some(value.trim())
    }

    // Custom config files and Sunshine subcommands own their startup arguments.
    let overrides = arguments
        .iter()
        .map(|argument| {
            argument
                .to_str()
                .filter(|argument| !argument.starts_with('-') && argument.contains('='))
        })
        .collect::<Option<Vec<_>>>()?;
    let setting = overrides
        .into_iter()
        .rev()
        .find_map(port_setting)
        .or_else(|| config.lines().find_map(port_setting));
    let port = match setting {
        Some(value) => value.parse().ok()?,
        None => DEFAULT_PORT,
    };
    (port > 5 && port <= u16::MAX - 21).then_some(port)
}

#[cfg(windows)]
pub(super) fn allow_lan(
    program: &Path,
    config_dir: &Path,
    arguments: &[OsString],
) -> io::Result<bool> {
    use std::{fs, os::windows::process::CommandExt, process::Command};

    use sha2::{Digest as _, Sha256};

    let config = match fs::read_to_string(config_dir.join("sunshine.conf")) {
        Ok(config) => config,
        Err(error) if error.kind() == io::ErrorKind::NotFound => String::new(),
        Err(error) => return Err(error),
    };
    let Some(port) = base_port(&config, arguments) else {
        return Ok(false);
    };
    let program = program
        .to_str()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "Invalid Sunshine path"))?;
    let digest = format!("{:x}", Sha256::digest(program.as_bytes()));
    let group = format!("MeetDesk-Sunshine-LAN-{}-{port}", &digest[..16]);
    let tcp = format!("{},{},{}", port - 5, port, port + 21);
    let udp = format!("{},{},{}", port + 9, port + 10, port + 11);

    let rules = format!(
        r#"
$ErrorActionPreference = 'Stop'
$program = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('{program}'))
foreach ($rule in @(@{{ Kind = 'TCP'; Ports = '{tcp}' }}, @{{ Kind = 'UDP'; Ports = '{udp}' }})) {{
    $name = '{group}-' + $rule.Kind
    if (-not (Get-NetFirewallRule -Name $name -PolicyStore PersistentStore -ErrorAction SilentlyContinue)) {{
        New-NetFirewallRule -Name $name -DisplayName ('MeetDesk Sunshine LAN (' + $rule.Kind + ')') -Group 'MeetDesk Sunshine LAN' -Direction Inbound -Action Allow -Profile Private -RemoteAddress LocalSubnet -Program $program -Protocol $rule.Kind -LocalPort ($rule.Ports -split ',') -PolicyStore PersistentStore | Out-Null
    }}
}}
"#,
        program = encoded(program),
    );
    fn encoded(script: &str) -> String {
        use base64::Engine as _;
        base64::engine::general_purpose::STANDARD.encode(
            script
                .encode_utf16()
                .flat_map(u16::to_le_bytes)
                .collect::<Vec<_>>(),
        )
    }
    let encoded_rules = encoded(&rules);
    let bootstrap = format!(
        r#"
$ErrorActionPreference = 'Stop'
$existing = @(Get-NetFirewallRule -Name '{group}-TCP','{group}-UDP' -PolicyStore PersistentStore -ErrorAction SilentlyContinue)
if ($existing.Count -eq 2) {{ exit 0 }}
if (([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {{
    {rules}
    exit 0
}}
$child = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -WindowStyle Hidden -Wait -PassThru -ArgumentList '-NoLogo','-NoProfile','-NonInteractive','-EncodedCommand','{encoded_rules}'
exit $child.ExitCode
"#,
    );
    let system = std::env::var_os("SystemRoot")
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "Missing Windows system path"))?;
    let status =
        Command::new(Path::new(&system).join(r"System32\WindowsPowerShell\v1.0\powershell.exe"))
            .creation_flags(0x08000000) // CREATE_NO_WINDOW
            .args([
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-EncodedCommand",
            ])
            .arg(encoded(&bootstrap))
            .status()?;
    if status.success() {
        Ok(true)
    } else {
        Err(io::Error::other(format!(
            "Windows firewall setup exited with {status}"
        )))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn firewall_uses_sunshine_ports_and_skips_other_commands() {
        assert_eq!(base_port("", &[]), Some(47989));
        assert_eq!(base_port(" port = 48010 # TV", &[]), Some(48010));
        assert_eq!(
            base_port("port = 48010", &["port=48100".into()]),
            Some(48100)
        );
        for argument in ["--help", "--creds", "custom.conf", "port=65535"] {
            assert_eq!(base_port("", &[argument.into()]), None);
        }
    }
}
