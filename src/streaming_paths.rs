use std::path::{Path, PathBuf};

pub fn moonlight() -> Option<PathBuf> {
    component(
        "Moonlight.app/Contents/MacOS/Moonlight",
        "moonlight/Moonlight.exe",
        "moonlight/moonlight",
    )
}

pub fn sunshine() -> Option<PathBuf> {
    component(
        "Sunshine.app/Contents/MacOS/Sunshine",
        "sunshine/sunshine.exe",
        "sunshine/bin/sunshine",
    )
}

fn component(mac: &str, windows: &str, unix: &str) -> Option<PathBuf> {
    let executable = std::env::current_exe().ok()?;
    let directory = executable.parent()?;
    let relative = if cfg!(target_os = "macos") {
        mac
    } else if cfg!(windows) {
        windows
    } else {
        unix
    };
    let bundled = directory
        .parent()
        .filter(|path| {
            cfg!(target_os = "macos") && path.file_name().is_some_and(|name| name == "Contents")
        })
        .map(|contents| contents.join("Helpers").join(relative));
    bundled
        .into_iter()
        .chain([directory.join("streaming").join(relative)])
        .find(|path| Path::is_file(path))
}
