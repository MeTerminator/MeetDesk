#[cfg(target_os = "macos")]
use std::path::PathBuf;
use std::{path::Path, sync::OnceLock};

use hbb_common::directories_next::UserDirs;
use serde::Serialize;

#[path = "meetdesk_file_location_icons.rs"]
mod icons;

static LOCAL: OnceLock<String> = OnceLock::new();

#[derive(Serialize)]
pub(crate) struct Location {
    kind: &'static str,
    path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    icon: Option<String>,
}

impl Location {
    fn new(kind: &'static str, path: String, name: Option<String>) -> Self {
        Self {
            kind,
            path,
            name,
            icon: None,
        }
    }
}

pub(crate) fn list() -> Vec<Location> {
    let mut locations = vec![Location::new("computer", "/".to_owned(), None)];
    locations.extend(volumes());

    let home = base::fs::get_home_as_string();
    if !home.is_empty() && home != "/" {
        locations.push(Location::new("home", home, None));
    }

    if let Some(dirs) = UserDirs::new() {
        for (kind, path) in [
            ("desktop", dirs.desktop_dir()),
            ("downloads", dirs.download_dir()),
            ("documents", dirs.document_dir()),
            ("pictures", dirs.picture_dir()),
            ("music", dirs.audio_dir()),
            ("videos", dirs.video_dir()),
        ] {
            if let Some(path) = path.filter(|path| path.is_dir()).and_then(Path::to_str) {
                if !locations.iter().any(|location| location.path == path) {
                    locations.push(Location::new(kind, path.to_owned(), None));
                }
            }
        }
    }
    if let Some(icons) = icons::HostIcons::new() {
        for location in &mut locations {
            location.icon = icons.icon(Path::new(&location.path), location.kind == "computer");
        }
    }
    locations
}

pub(crate) fn prefetch_local() {
    std::thread::spawn(|| {
        let _ = LOCAL.set(serde_json::to_string(&list()).unwrap_or_else(|_| "[]".to_owned()));
    });
}

pub(crate) fn local() -> String {
    LOCAL.get().cloned().unwrap_or_default()
}

pub(crate) fn sanitize_remote(encoded: &str) -> Option<String> {
    use serde_json::Value;

    let mut locations: Vec<Value> = serde_json::from_str(encoded).ok()?;
    locations.truncate(48);
    for location in locations.iter_mut().filter_map(Value::as_object_mut) {
        if let Some(icon) = location
            .remove("icon")
            .as_ref()
            .and_then(Value::as_str)
            .and_then(icons::sanitize_wire_icon)
        {
            location.insert("icon".to_owned(), Value::String(icon));
        }
    }
    serde_json::to_string(&locations).ok()
}

#[cfg(target_os = "windows")]
fn volumes() -> Vec<Location> {
    base::fs::read_dir(Path::new("/"), false)
        .map(|listing| {
            listing
                .entries
                .into_iter()
                .map(|drive| {
                    let path = format!("{}\\", drive.name);
                    Location::new("drive", path, Some(drive.name))
                })
                .collect()
        })
        .unwrap_or_default()
}

#[cfg(target_os = "macos")]
fn volumes() -> Vec<Location> {
    let mut paths: Vec<PathBuf> = match std::fs::read_dir("/Volumes") {
        Ok(entries) => entries.flatten().map(|entry| entry.path()).collect(),
        Err(error) => {
            hbb_common::log::debug!("Could not list mounted volumes: {error}");
            return Vec::new();
        }
    };
    paths.sort_unstable();
    paths
        .into_iter()
        .filter(|path| path.is_dir())
        .take(32)
        .filter_map(|path| {
            let name = path.file_name()?.to_str()?;
            Some(Location::new(
                "drive",
                path.to_str()?.to_owned(),
                Some(name.to_owned()),
            ))
        })
        .collect()
}

#[cfg(not(any(target_os = "windows", target_os = "macos")))]
fn volumes() -> Vec<Location> {
    Vec::new()
}

// A repeated icon references a previous row, keeping large listings compact.
pub(crate) fn attach_entry_icons(folder: &Path, entries: &mut [base::message_proto::FileEntry]) {
    let Some(provider) = icons::HostIcons::new() else {
        return;
    };
    let mut known = std::collections::HashMap::new();
    let mut bytes = 0;
    for (index, entry) in entries.iter_mut().enumerate() {
        let path = if entry.entry_type.enum_value() == Ok(base::message_proto::FileType::DirDrive) {
            std::path::PathBuf::from(format!("{}\\", entry.name))
        } else {
            folder.join(&entry.name)
        };
        if let Some(icon) = provider.icon(&path, false) {
            if let Some(previous) = known.get(&icon) {
                entry.meetdesk_icon = format!("@{previous}");
            } else if bytes + icon.len() <= 1024 * 1024 {
                bytes += icon.len();
                known.insert(icon.clone(), index);
                entry.meetdesk_icon = icon;
            }
        }
    }
}
