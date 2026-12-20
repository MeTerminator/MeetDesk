// Only the extra monitor created by this connection may produce frames or
// accept input. Numeric display slots can be recycled when a monitor unplugs.
use super::*;

fn contains(screen: &DisplayInfo, x: i32, y: i32) -> bool {
    x >= screen.x
        && x < screen.x.saturating_add(screen.width)
        && y >= screen.y
        && y < screen.y.saturating_add(screen.height)
}

impl Connection {
    pub(super) fn has_private_panel(&self) -> bool {
        #[cfg(target_os = "linux")]
        return self.private_panel.is_some();
        #[cfg(not(target_os = "linux"))]
        false
    }

    pub(super) fn is_wireless_display(&self) -> bool {
        self.meetdesk_grant
            .as_ref()
            .is_some_and(|g| g.wireless_display)
    }

    pub(super) fn wireless_screen(&self, index: usize) -> Option<DisplayInfo> {
        #[cfg(target_os = "linux")]
        if let Some(session) = &self.private_panel {
            return session.screen.clone().filter(|_| index == 0);
        }
        let name = self.wireless_monitor.as_ref()?;
        display_service::get_display_info(index).filter(|screen| screen.name == *name)
    }

    pub(super) fn wireless_frame(&self, index: usize, queued: Instant) -> bool {
        self.wireless_selected
            && self.display_idx == index
            && self.layout_published.is_some_and(|t| queued > t)
            && self.wireless_screen(index).is_some()
    }

    pub(super) fn accepts_display_message(&self, msg: &Message) -> bool {
        if !self.authorized
            || !self.stream.is_secured()
            || !self
                .meetdesk_grant
                .as_ref()
                .is_some_and(|g| crate::meetdesk_session::grant_live(&g.id))
        {
            return false;
        }
        if Self::is_render_broadcast_noop_compat_message(msg) {
            return true;
        }
        match msg.union.as_ref() {
            Some(message::Union::TestDelay(_)) => true,
            Some(message::Union::Misc(m)) => match m.union.as_ref() {
                Some(misc::Union::CloseReason(_) | misc::Union::VideoReceived(_)) => true,
                Some(misc::Union::ToggleVirtualDisplay(t)) => {
                    self.wireless_monitor.is_none() && t.on && t.display == 0
                }
                Some(misc::Union::SwitchDisplay(s)) => {
                    s.width == 0
                        && s.height == 0
                        && self.wireless_screen(s.display as usize).is_some()
                }
                _ => false,
            },
            Some(message::Union::MouseEvent(e)) => {
                self.wireless_selected
                    && matches!(e.mask, 0 | 9 | 10)
                    && e.modifiers.is_empty()
                    && self
                        .wireless_screen(self.display_idx)
                        .is_some_and(|d| contains(&d, e.x, e.y))
            }
            #[cfg(windows)]
            Some(message::Union::PointerDeviceEvent(p))
                if p.has_meetdesk_touch() && p.modifiers.is_empty() =>
            {
                let t = p.meetdesk_touch();
                self.wireless_selected
                    && self
                        .wireless_screen(self.display_idx)
                        .is_some_and(|d| contains(&d, t.x, t.y))
            }
            _ => false,
        }
    }

    #[cfg(target_os = "linux")]
    pub(super) async fn create_wireless_output(&mut self) {
        let result = self.attach_wireless_output().await;
        self.send_output_result(result).await;
    }

    #[cfg(target_os = "linux")]
    pub(super) async fn send_output_result(&mut self, result: Result<String, String>) {
        let mut reply = MessageBox::new();
        match result {
            Ok(name) => {
                reply.msgtype = "meetdesk-display-updated".into();
                reply.title = json!({(name): 1}).to_string();
                reply.text = "虚拟显示器已更新".into();
            }
            Err(detail) => {
                reply.msgtype = "meetdesk-virtual-display-error".into();
                reply.text = detail;
            }
        }
        let mut message = Message::new();
        message.set_message_box(reply);
        self.send(message).await;
    }

    #[cfg(target_os = "linux")]
    async fn attach_wireless_output(&mut self) -> Result<String, String> {
        let output = tokio::task::spawn_blocking(linux_display::Output::create)
            .await
            .map_err(|_| "无法创建虚拟输出")??;
        let name = output.name().to_owned();
        for _ in 0..12 {
            if let Ok((screens, _)) = display_service::update_get_sync_displays_on_login().await {
                if let Some(panel) = screens.iter().find(|d| d.name == name) {
                    let overlaps = screens.iter().filter(|d| d.name != name).any(|d| {
                        d.x < panel.x + panel.width
                            && panel.x < d.x + d.width
                            && d.y < panel.y + panel.height
                            && panel.y < d.y + d.height
                    });
                    if !overlaps && screens.len() > 1 {
                        self.wireless_output = Some(output);
                        self.wireless_monitor = Some(name.clone());
                        self.layout_published = Some(Instant::now());
                        self.send(display_service::displays_to_msg(screens)).await;
                        return Ok(name);
                    }
                }
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        Err("未检测到独立的 X11 扩展屏，请检查虚拟输出及显示器布局".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn confines_input_to_signed_monitor_bounds() {
        let d = DisplayInfo {
            x: -1920,
            y: -20,
            width: 1920,
            height: 1080,
            ..Default::default()
        };
        assert!(contains(&d, -1920, -20));
        assert!(contains(&d, -1, 1059));
        assert!(!contains(&d, 0, 20));
        assert!(!contains(&d, -2, 1060));
    }
}
