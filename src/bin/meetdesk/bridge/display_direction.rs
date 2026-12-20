//! Linux wireless display preferences stay on the computer hosting the display.
use std::{
    os::{fd::OwnedFd, unix::net::UnixStream as Socket},
    path::Path,
    process::Stdio,
    time::{Duration, Instant},
};

use anyhow::{ensure, Context, Result};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines},
    net::UnixStream,
    process::{Child, Command},
    task::spawn_blocking,
};

use super::{
    linux_display::{self, Direction},
    Panel, State,
};

// Only the GUI host gets a duplex stdin. Keep stdout private to the engine,
// and retain the original EOF shutdown behavior without a listening socket.
pub(crate) struct HostInput {
    replies: Lines<BufReader<UnixStream>>,
    sequence: u64,
}

impl HostInput {
    pub(crate) async fn spawn(
        mut command: Command,
        settings: &impl serde::Serialize,
    ) -> Result<(Child, Self)> {
        let (core, engine) = Socket::pair()?;
        core.set_nonblocking(true)?;
        let mut socket = UnixStream::from_std(core)?;
        let child = command.stdin(Stdio::from(OwnedFd::from(engine))).spawn()?;
        let mut line = serde_json::to_vec(settings)?;
        line.push(b'\n');
        socket.write_all(&line).await?;
        Ok((child, Self::new(socket)))
    }

    fn new(socket: UnixStream) -> Self {
        Self {
            replies: BufReader::new(socket).lines(),
            sequence: 0,
        }
    }

    async fn layout(&mut self, direction: Option<Direction>) -> Result<bool> {
        self.sequence += 1;
        let result = tokio::time::timeout(Duration::from_secs(4), async {
            let mut line = serde_json::to_vec(&(self.sequence, direction))?;
            line.push(b'\n');
            self.replies.get_mut().write_all(&line).await?;
            // A late reply after a timeout cannot acknowledge the next choice.
            while let Some(line) = self.replies.next_line().await? {
                let (id, result): (u64, Result<Option<bool>, String>) =
                    serde_json::from_str(&line)?;
                if id == self.sequence {
                    return Ok::<_, anyhow::Error>(result);
                }
            }
            anyhow::bail!("本机引擎连接已关闭")
        })
        .await
        .context("等待本机引擎调整副屏方向超时")?
        .context("无法与本机引擎确认副屏方向")?;
        result
            .map(|supported| supported.unwrap_or(false))
            .map_err(anyhow::Error::msg)
    }
}

fn preferred(path: &Path) -> Option<Direction> {
    let saved = std::fs::read(path)
        .ok()
        .and_then(|data| serde_json::from_slice(&data).ok());
    if linux_display::is_wayland() {
        return linux_display::preferred_direction(saved);
    }
    saved
        .and_then(|dir| linux_display::preferred_direction(Some(dir)))
        .or_else(|| linux_display::preferred_direction(None))
}

impl Panel {
    async fn display_layout(&self, direction: Option<Direction>) -> Result<bool> {
        let mut active = self.host.lock().await;
        let host = active.as_mut().context("请先登录")?;
        ensure!(!host.account.locked(), "客户端已锁定，请先解锁");
        host.input
            .as_mut()
            .context("本机引擎正在重连")?
            .layout(direction)
            .await
    }
}

impl State {
    fn display_phase(&self) -> Option<&str> {
        self.devices
            .iter()
            .filter_map(|device| device.wireless_display.as_ref())
            .map(|status| status.state.as_str())
            .find(|phase| matches!(*phase, "pending" | "connecting" | "connected"))
    }

    pub(super) fn clear_display_direction(&mut self) {
        self.display_direction = None;
        self.direction_checked = None;
    }

    pub(super) async fn refresh_display_direction(&mut self, panel: &Panel) {
        if self.account.is_none() {
            self.clear_display_direction();
        } else if !self.devices_stale
            && self.display_phase() == Some("connected")
            && self.display_direction.is_some()
            && linux_display::is_wayland()
        {
            // The actual virtual output and input mapping only exist after
            // consent. Hide the picker if the engine could not bind them.
            if self.direction_checked.is_none() {
                if panel.display_layout(None).await.unwrap_or(false) {
                    self.direction_checked = Some(Instant::now());
                } else {
                    self.clear_display_direction();
                }
            }
        } else if self.devices_stale || self.display_phase().is_some() {
            // A driver output that was idle at invitation time is now occupied.
            // Never reinterpret that as a reason to switch to a logical screen.
            self.direction_checked = None;
        } else if !self
            .direction_checked
            .is_some_and(|t| t.elapsed() < Duration::from_secs(10))
        {
            let path = panel.direction_path.clone();
            self.display_direction = spawn_blocking(move || preferred(&path))
                .await
                .unwrap_or_default();
            self.direction_checked = Some(Instant::now());
        }
    }

    pub(super) async fn prepare_display(&mut self, panel: &Panel) -> Result<()> {
        ensure!(self.display_phase().is_none(), "本机已在使用无线副屏");
        let path = panel.direction_path.clone();
        let direction = spawn_blocking(move || {
            linux_display::available()?;
            Ok::<_, String>(preferred(&path))
        })
        .await?
        .map_err(anyhow::Error::msg)?;
        if direction.is_some()
            && !panel.display_layout(direction).await?
            && linux_display::is_wayland()
        {
            // Older engines only understand X11. A null status request
            // would close their parent pipe and interrupt the session.
            self.clear_display_direction();
            return Ok(());
        }
        self.display_direction = direction;
        self.direction_checked = None;
        Ok(())
    }

    pub(super) async fn set_display_direction(
        &mut self,
        panel: &Panel,
        direction: Direction,
    ) -> Result<()> {
        ensure!(self.account.is_some(), "请先登录");
        ensure!(!self.locked(), "客户端已锁定，请先解锁");
        ensure!(
            self.display_direction.is_some(),
            "当前显示器不支持调整副屏方向"
        );
        let phase = self.display_phase();
        if matches!(phase, None | Some("pending")) {
            let allowed =
                spawn_blocking(move || linux_display::preferred_direction(Some(direction))).await?;
            ensure!(allowed == Some(direction), "当前显示器布局不支持所选方向");
        }
        let path = &panel.direction_path;
        let mut file =
            tempfile::NamedTempFile::new_in(path.parent().context("副屏设置目录不可用")?)
                .context("无法写入副屏方向设置")?;
        if phase.is_some() {
            panel.display_layout(Some(direction)).await?;
            // On a disk error the UI must still describe the running monitor.
            self.display_direction = Some(direction);
        }
        serde_json::to_writer(file.as_file_mut(), &direction).context("无法写入副屏方向设置")?;
        file.persist(path).context("无法保存副屏方向设置")?;
        self.display_direction = Some(direction);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::Request;
    use serde_json::json;

    #[test]
    fn direction_is_local_and_hidden_when_unavailable() {
        let mut state = State::default();
        for value in ["right", "left", "above", "below"] {
            let request = json!({"action":"setDisplayDirection", "direction":value});
            let Request::SetDisplayDirection { direction } =
                serde_json::from_value(request).unwrap()
            else {
                panic!("unexpected bridge request")
            };
            state.display_direction = Some(direction);
            assert_eq!(
                serde_json::to_value(&state).unwrap()["displayDirection"],
                value
            );
        }
        state.clear_display_direction();
        assert!(serde_json::to_value(state)
            .unwrap()
            .get("displayDirection")
            .is_none());
        assert!(serde_json::from_value::<Request>(
            json!({"action":"setDisplayDirection","direction":"diagonal"})
        )
        .is_err());
    }

    #[tokio::test]
    async fn host_socket_preserves_startup_and_eof_and_ignores_stale_replies() -> Result<()> {
        let mut command = Command::new("/bin/sh");
        command
            .arg("-c")
            .arg(
                r#"
            IFS= read -r settings && [ "$settings" = '{"test":true}' ] || exit 1
            IFS= read -r first && [ "$first" = '[1,"left"]' ] || exit 2
            printf '%s\n' '[1,{"Ok":null}]' >&0
            IFS= read -r second && [ "$second" = '[2,"above"]' ] || exit 3
            printf '%s\n' '[1,{"Ok":null}]' '[2,{"Err":"busy"}]' >&0
            IFS= read -r status && [ "$status" = '[3,null]' ] || exit 4
            printf '%s\n' '[3,{"Ok":true}]' >&0
            if IFS= read -r extra; then exit 5; fi
        "#,
            )
            .kill_on_drop(true);
        let (mut child, mut input) = HostInput::spawn(command, &json!({"test":true})).await?;
        assert!(!input.layout(Some(Direction::Left)).await?);
        assert_eq!(
            input
                .layout(Some(Direction::Above))
                .await
                .unwrap_err()
                .to_string(),
            "busy"
        );
        assert!(input.layout(None).await?);
        drop(input);
        assert!(tokio::time::timeout(Duration::from_secs(2), child.wait())
            .await??
            .success());
        Ok(())
    }
}
