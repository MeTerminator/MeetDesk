use super::*;
use arboard::{GetExtLinux, LinuxClipboardKind, SetExtLinux};
use std::time::Instant;

// Shift+Insert can read either selection. Keep them independent, and let
// the target request the data asynchronously before attempting a restore.
const SELECTIONS: [LinuxClipboardKind; 2] =
    [LinuxClipboardKind::Clipboard, LinuxClipboardKind::Primary];
const QUIET: Duration = Duration::from_millis(750);

pub(super) struct Pending {
    marker: Vec<u8>,
    original: [Option<String>; 2],
    deadline: Instant,
}

impl ClipboardContext {
    fn owns_paste(&mut self, kind: LinuxClipboardKind, marker: &[u8]) -> bool {
        let format = ClipboardFormat::Special(RUSTDESK_CLIPBOARD_OWNER_FORMAT);
        matches!(
            self.inner.get().clipboard(kind).formats(&[format]).as_deref(),
            Ok([ClipboardData::Special((_, bytes))]) if bytes == marker
        )
    }

    pub(super) fn paste_text(&mut self, text: &str, side: ClipboardSide) -> ResultType<()> {
        let _lock = ARBOARD_MTX.lock().unwrap();
        let start_worker = self.paste.is_none();
        let mut pending = self.paste.take().unwrap_or_else(|| {
            let mut marker = side.get_owner_data();
            marker.extend_from_slice(uuid::Uuid::new_v4().as_bytes());
            Pending {
                marker,
                original: [None, None],
                deadline: Instant::now(),
            }
        });
        let data = [
            ClipboardData::Text(text.to_owned()),
            ClipboardData::Special((
                RUSTDESK_CLIPBOARD_OWNER_FORMAT.into(),
                pending.marker.clone(),
            )),
        ];
        for (i, kind) in SELECTIONS.into_iter().enumerate() {
            if start_worker || !self.owns_paste(kind, &pending.marker) {
                // A local copy between commits supersedes the earlier snapshot.
                pending.original[i] = self
                    .inner
                    .get()
                    .clipboard(kind)
                    .text()
                    .ok()
                    .filter(|s| s.len() <= 1024 * 1024);
            }
            if let Err(err) = self.inner.set().clipboard(kind).formats(&data) {
                if i == 0 {
                    if !start_worker {
                        self.paste = Some(pending);
                    }
                    return Err(err.into());
                }
                log::warn!("Failed to set PRIMARY clipboard for paste: {}", err);
            }
        }
        pending.deadline = Instant::now() + QUIET;
        self.paste = Some(pending);
        if start_worker {
            std::thread::spawn(restore_after_paste);
        }
        Ok(())
    }
}

fn restore_after_paste() {
    let mut delay = QUIET;
    loop {
        std::thread::sleep(delay);
        let mut ctx = CLIPBOARD_CTX.lock().unwrap();
        let Some(ctx) = ctx.as_mut() else { return };
        let Some(pending) = ctx.paste.as_ref() else {
            return;
        };
        delay = pending.deadline.saturating_duration_since(Instant::now());
        if !delay.is_zero() {
            continue;
        }
        let pending = ctx.paste.take().unwrap();
        let _lock = ARBOARD_MTX.lock().unwrap();
        for (kind, text) in SELECTIONS.into_iter().zip(pending.original) {
            let Some(text) = text else { continue };
            if !ctx.owns_paste(kind, &pending.marker) {
                continue;
            }
            // Suppress clipboard sync for the local text we put back.
            let data = append_owner_marker(vec![ClipboardData::Text(text)], ClipboardSide::Host);
            if let Err(err) = ctx.inner.set().clipboard(kind).formats(&data) {
                log::warn!("Failed to restore text after paste: {}", err);
            }
        }
        return;
    }
}
