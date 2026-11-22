use std::{
    collections::BTreeMap,
    fs,
    path::{Path, PathBuf},
    sync::{mpsc, Arc},
    time::{Duration, Instant},
};

use anyhow::{anyhow, Result};
use eframe::egui::{self, Color32, Id, RichText, Stroke, Vec2};
use meetdesk::protocol::{Device, Mode};
use tokio::runtime::Handle;

use super::{Action, Panel, SignedIn, Snapshot};

const INK: Color32 = Color32::from_rgb(22, 37, 49);
const MUTED: Color32 = Color32::from_rgb(83, 104, 120);
const PAPER: Color32 = Color32::from_rgb(252, 253, 254);
const RAIL: Color32 = Color32::from_rgb(235, 242, 246);
const LINE: Color32 = Color32::from_rgb(215, 226, 232);
const TINT: Color32 = Color32::from_rgb(225, 241, 243);
const ACCENT: Color32 = Color32::from_rgb(16, 96, 112);
const ONLINE: Color32 = Color32::from_rgb(9, 133, 94);
const DANGER: Color32 = Color32::from_rgb(160, 42, 56);
const REFRESH: Duration = Duration::from_secs(8);

const TOOLS: [(Mode, &str); 4] = [
    (Mode::Control, "进入桌面"),
    (Mode::Files, "文件传输"),
    (Mode::View, "观看模式"),
    (Mode::Tunnel, "端口映射"),
];

pub(super) fn run(panel: Arc<Panel>, runtime: Handle, data: PathBuf) -> Result<()> {
    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_app_id("com.meetdesk.client")
            .with_inner_size([1030.0, 710.0])
            .with_min_inner_size([720.0, 520.0]),
        ..Default::default()
    };
    eframe::run_native(
        "MeetDesk",
        options,
        Box::new(move |context| Ok(Box::new(Desktop::new(context, panel, runtime, data)))),
    )
    .map_err(|error| anyhow!("无法打开 MeetDesk 窗口：{error}"))
}

enum Dialog {
    Settings,
    Details {
        device: String,
        name: String,
        confirm: bool,
    },
    Tools(String),
    Shortcuts {
        device: String,
        modes: Vec<Mode>,
    },
}

struct Completed {
    action_error: Option<String>,
    snapshot: Snapshot,
    refreshing: bool,
}

struct Desktop {
    panel: Arc<Panel>,
    runtime: Handle,
    receive: mpsc::Receiver<Completed>,
    send: mpsc::Sender<Completed>,
    account: Option<SignedIn>,
    devices: Vec<Device>,
    pending: bool,
    #[cfg(windows)]
    sunshine_running: bool,
    #[cfg(windows)]
    elevated: bool,
    #[cfg(windows)]
    elevating: Option<mpsc::Receiver<std::io::Result<bool>>>,
    last_refresh: Instant,
    notice: Option<String>,
    selected: Option<String>,
    dialog: Option<Dialog>,
    server: String,
    username: String,
    password: String,
    cover: Option<egui::TextureHandle>,
    shortcut_file: PathBuf,
    shortcuts: BTreeMap<String, Vec<Mode>>,
}

impl Desktop {
    fn new(
        context: &eframe::CreationContext<'_>,
        panel: Arc<Panel>,
        runtime: Handle,
        data: PathBuf,
    ) -> Self {
        let ctx = &context.egui_ctx;
        setup_style(ctx);
        let cover = image::load_from_memory(include_bytes!("../../../assets/desktop-cover.jpg"))
            .ok()
            .map(|image| {
                let pixels = image.into_rgba8();
                ctx.load_texture(
                    "MeetDesk desktop cover",
                    egui::ColorImage::from_rgba_unmultiplied(
                        [pixels.width() as usize, pixels.height() as usize],
                        pixels.as_raw(),
                    ),
                    egui::TextureOptions::LINEAR,
                )
            });
        let (send, receive) = mpsc::channel();
        let shortcut_file = data.join("desktop-shortcuts.json");
        let shortcuts = fs::read(&shortcut_file)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        Self {
            panel,
            runtime,
            send,
            receive,
            account: None,
            devices: Vec::new(),
            pending: false,
            #[cfg(windows)]
            sunshine_running: false,
            #[cfg(windows)]
            elevated: super::elevation::is_elevated(),
            #[cfg(windows)]
            elevating: None,
            last_refresh: Instant::now(),
            notice: None,
            selected: None,
            dialog: None,
            server: String::new(),
            username: String::new(),
            password: String::new(),
            cover,
            shortcut_file,
            shortcuts,
        }
    }

    fn dispatch(&mut self, ctx: &egui::Context, action: Action) {
        if self.pending {
            return;
        }
        self.pending = true;
        let refreshing = matches!(action, Action::Refresh);
        if !refreshing {
            self.notice = None;
        }
        let panel = self.panel.clone();
        let send = self.send.clone();
        let ctx = ctx.clone();
        self.runtime.spawn(async move {
            let action_error = panel
                .perform(action)
                .await
                .err()
                .map(|error| error.to_string());
            let snapshot = panel.snapshot().await;
            let _ = send.send(Completed {
                action_error,
                snapshot,
                refreshing,
            });
            ctx.request_repaint();
        });
    }

    #[cfg(windows)]
    fn elevation_button(&mut self, ui: &mut egui::Ui) {
        if self.elevated {
            return;
        }
        let button = egui::Button::new("以管理员身份重启");
        if ui
            .add_enabled(!self.pending && self.elevating.is_none(), button)
            .on_hover_text("将结束当前会话，重启后需重新登录")
            .clicked()
        {
            let (send, receive) = mpsc::channel();
            let ctx = ui.ctx().clone();
            self.elevating = Some(receive);
            self.runtime.spawn_blocking(move || {
                let _ = send.send(super::elevation::relaunch());
                ctx.request_repaint();
            });
        }
    }

    fn tick(&mut self, ctx: &egui::Context) {
        #[cfg(windows)]
        if let Some(result) = self
            .elevating
            .as_ref()
            .and_then(|receive| receive.try_recv().ok())
        {
            self.elevating = None;
            match result {
                Ok(true) => {
                    self.pending = true;
                    ctx.send_viewport_cmd(egui::ViewportCommand::Close);
                    return;
                }
                Ok(false) => {}
                Err(error) => self.notice = Some(format!("无法以管理员身份重启：{error}")),
            }
        }
        while let Ok(result) = self.receive.try_recv() {
            self.pending = false;
            self.last_refresh = Instant::now();
            if !result.refreshing || result.action_error.is_some() {
                self.notice = result.action_error;
            }
            let Snapshot {
                account,
                devices,
                expired,
                #[cfg(windows)]
                sunshine_running,
            } = result.snapshot;
            #[cfg(windows)]
            {
                self.sunshine_running = sunshine_running;
            }
            if expired {
                self.notice = Some("会话已过期，请重新登录。".into());
            }
            if account.is_none() {
                self.selected = None;
                self.dialog = None;
            }
            match devices {
                Ok(devices) => {
                    if self
                        .selected
                        .as_ref()
                        .is_some_and(|id| !devices.iter().any(|d| &d.id == id))
                    {
                        self.selected = None;
                    }
                    self.devices = devices;
                }
                Err(error) => {
                    let same_account = self
                        .account
                        .as_ref()
                        .zip(account.as_ref())
                        .is_some_and(|(old, new)| old.welcome.device_id == new.welcome.device_id);
                    if !same_account {
                        self.devices.clear();
                    }
                    self.notice
                        .get_or_insert_with(|| format!("无法刷新设备列表：{error}"));
                }
            }
            self.account = account;
        }
        if self.account.is_some() && !self.pending {
            if self.last_refresh.elapsed() >= REFRESH {
                self.dispatch(ctx, Action::Refresh);
            } else {
                ctx.request_repaint_after(REFRESH.saturating_sub(self.last_refresh.elapsed()));
            }
        }
    }

    fn login(&mut self, ui: &mut egui::Ui) {
        ui.vertical_centered(|ui| {
            ui.add_space((ui.available_height() * 0.13).clamp(24.0, 100.0));
            ui.label(RichText::new("MeetDesk").size(35.0).strong());
            ui.label(RichText::new("登录你的自托管账号").size(15.0).color(MUTED));
            ui.add_space(24.0);
            egui::Frame::new()
                .fill(Color32::WHITE)
                .corner_radius(16)
                .stroke(Stroke::new(1.0, LINE))
                .inner_margin(24)
                .show(ui, |ui| {
                    ui.set_width(330.0);
                    ui.with_layout(egui::Layout::top_down(egui::Align::Min), |ui| {
                        ui.label("服务器地址");
                        ui.add(
                            egui::TextEdit::singleline(&mut self.server)
                                .id_salt("server")
                                .desired_width(f32::INFINITY)
                                .hint_text("desk.example.com:8443"),
                        );
                        ui.add_space(8.0);
                        ui.label("账号");
                        ui.add(
                            egui::TextEdit::singleline(&mut self.username)
                                .desired_width(f32::INFINITY),
                        );
                        ui.add_space(8.0);
                        ui.label("密码");
                        let password = ui.add(
                            egui::TextEdit::singleline(&mut self.password)
                                .password(true)
                                .desired_width(f32::INFINITY),
                        );
                        ui.add_space(12.0);
                        let valid = !self.pending
                            && !self.server.trim().is_empty()
                            && !self.username.trim().is_empty()
                            && !self.password.is_empty();
                        let enter = password.lost_focus()
                            && ui.input(|input| input.key_pressed(egui::Key::Enter));
                        if ui
                            .add_enabled(
                                valid,
                                primary(if self.pending {
                                    "正在登录…"
                                } else {
                                    "登录"
                                })
                                .min_size(egui::vec2(ui.available_width(), 35.0)),
                            )
                            .clicked()
                            || valid && enter
                        {
                            let action = Action::Login {
                                server: self.server.clone(),
                                username: self.username.trim().to_owned(),
                                password: std::mem::take(&mut self.password),
                            };
                            self.dispatch(ui.ctx(), action);
                        }
                        #[cfg(windows)]
                        self.elevation_button(ui);
                        self.show_notice(ui);
                    });
                });
        });
    }

    fn workspace(&mut self, ctx: &egui::Context) {
        let local = self
            .account
            .as_ref()
            .map(|account| account.welcome.device_id.clone())
            .unwrap_or_default();
        egui::SidePanel::left("device-navigation")
            .exact_width(210.0)
            .resizable(false)
            .show_separator_line(false)
            .frame(
                egui::Frame::new()
                    .fill(RAIL)
                    .inner_margin(15)
                    .stroke(Stroke::new(1.0, LINE)),
            )
            .show(ctx, |ui| {
                ui.label(RichText::new("MeetDesk").size(24.0).strong().color(ACCENT));
                ui.add_space(23.0);
                if navigation(ui, "全部设备", self.selected.is_none()) {
                    self.selected = None;
                }
                ui.add_space(17.0);
                ui.label(RichText::new("我的设备").color(MUTED).size(12.0).strong());
                ui.add_space(6.0);
                egui::ScrollArea::vertical().show(ui, |ui| {
                    for device in self.devices.iter().filter(|d| d.id != local) {
                        ui.horizontal(|ui| {
                            status_dot(ui, device.online);
                            if navigation(
                                ui,
                                &device.name,
                                self.selected.as_deref() == Some(&device.id),
                            ) {
                                self.selected = Some(device.id.clone());
                            }
                        });
                    }
                });
            });
        let selected = self
            .selected
            .as_ref()
            .and_then(|id| self.devices.iter().find(|device| &device.id == id))
            .cloned();
        egui::TopBottomPanel::top("workspace-header")
            .show_separator_line(false)
            .frame(
                egui::Frame::new()
                    .fill(Color32::WHITE)
                    .inner_margin(egui::Margin::symmetric(25, 14))
                    .stroke(Stroke::new(1.0, LINE)),
            )
            .show(ctx, |ui| {
                ui.horizontal(|ui| {
                    ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                        if ui.button("设置").clicked() {
                            self.dialog = Some(Dialog::Settings);
                        }
                        #[cfg(windows)]
                        self.elevation_button(ui);
                        let refresh = ui.add_enabled(!self.pending, egui::Button::new("刷新"));
                        if refresh.clicked() {
                            self.dispatch(ctx, Action::Refresh);
                        }
                        ui.with_layout(egui::Layout::left_to_right(egui::Align::Center), |ui| {
                            let title =
                                selected.as_ref().map_or("全部设备", |d| d.name.as_str());
                            ui.add(
                                egui::Label::new(RichText::new(title).size(19.0).strong())
                                    .truncate(),
                            );
                            if let Some(device) = &selected {
                                if ui.small_button("详情").clicked() {
                                    self.dialog = Some(details(device));
                                }
                            }
                        });
                    });
                });
            });
        egui::CentralPanel::default()
            .frame(
                egui::Frame::new()
                    .fill(PAPER)
                    .inner_margin(egui::Margin::symmetric(27, 23)),
            )
            .show(ctx, |ui| {
                egui::ScrollArea::vertical().show(ui, |ui| {
                    ui.set_width(ui.available_width());
                    self.show_notice(ui);
                    if let Some(device) = &selected {
                        self.device(ui, device);
                    } else {
                        self.device_list(ui, &local);
                    }
                });
            });
    }

    fn show_notice(&mut self, ui: &mut egui::Ui) {
        if let Some(notice) = &self.notice {
            ui.label(RichText::new(notice).color(DANGER));
            ui.add_space(8.0);
        }
    }

    fn device_list(&mut self, ui: &mut egui::Ui, local: &str) {
        if self.devices.is_empty() {
            ui.label("在另一台设备登录同一账号后，设备会显示在这里。");
        }
        for (group, title) in [(0, "电脑"), (1, "手机和平板"), (2, "电视"), (3, "其他设备")]
        {
            let devices: Vec<_> = self
                .devices
                .iter()
                .filter(|d| platform_group(&d.platform) == group)
                .collect();
            if devices.is_empty() {
                continue;
            }
            ui.horizontal(|ui| {
                ui.label(RichText::new(title).size(16.0).strong());
                ui.label(RichText::new(devices.len().to_string()).color(MUTED));
            });
            ui.add_space(6.0);
            for device in devices {
                card().show(ui, |ui| {
                    ui.horizontal(|ui| {
                        platform_tile(ui, device);
                        ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                            if ui.button("详情").clicked() {
                                self.dialog = Some(details(device));
                            }
                            if device.id != local && ui.button("打开").clicked() {
                                self.selected = Some(device.id.clone());
                            }
                            status(ui, device.online);
                            if device.id == local {
                                ui.label(RichText::new("本机").color(ACCENT));
                            }
                            ui.with_layout(
                                egui::Layout::left_to_right(egui::Align::Center),
                                |ui| {
                                    let name =
                                        egui::Label::new(RichText::new(&device.name).strong())
                                            .truncate();
                                    let name = if device.id == local {
                                        name
                                    } else {
                                        name.sense(egui::Sense::click())
                                    };
                                    if ui.add(name).clicked() && device.id != local {
                                        self.selected = Some(device.id.clone());
                                    }
                                },
                            );
                        });
                    });
                });
                ui.add_space(7.0);
            }
            ui.add_space(15.0);
        }
    }

    fn device(&mut self, ui: &mut egui::Ui, device: &Device) {
        let ready = can_connect(device);
        let width = ui.available_width();
        let (rect, _) = ui.allocate_exact_size(
            egui::vec2(width, (width * 0.36).clamp(175.0, 265.0)),
            egui::Sense::hover(),
        );
        ui.painter()
            .rect_filled(rect, 14, Color32::from_rgb(15, 42, 62));
        if let Some(cover) = &self.cover {
            let image_aspect = cover.aspect_ratio();
            let ratio = (rect.aspect_ratio() / image_aspect).min(1.0);
            let uv = egui::Rect::from_min_max(
                egui::pos2((1.0 - ratio) / 2.0, 0.0),
                egui::pos2((1.0 + ratio) / 2.0, 1.0),
            );
            egui::Image::new(cover)
                .uv(uv)
                .corner_radius(14)
                .paint_at(ui, rect);
        }
        let controls = egui::Rect::from_min_max(
            egui::pos2(rect.left() + 23.0, rect.top() + 21.0),
            egui::pos2(rect.right() - 23.0, rect.bottom() - 20.0),
        );
        ui.scope_builder(egui::UiBuilder::new().max_rect(controls), |ui| {
            status(ui, device.online);
            ui.add_space(5.0);
            ui.add(
                egui::Label::new(
                    RichText::new("远程桌面")
                        .size(26.0)
                        .strong()
                        .color(Color32::WHITE),
                )
                .truncate(),
            );
            if !ready {
                ui.label(
                    RichText::new(if device.online {
                        "该设备尚未开启同账号访问"
                    } else {
                        "设备离线"
                    })
                    .color(Color32::WHITE),
                );
            }
            ui.with_layout(egui::Layout::bottom_up(egui::Align::Min), |ui| {
                if ui
                    .add_enabled(
                        ready && !self.pending,
                        primary("进入桌面  →").min_size(egui::vec2(120.0, 37.0)),
                    )
                    .clicked()
                {
                    self.launch(ui.ctx(), device, Mode::Control);
                }
            });
        });
        ui.add_space(9.0);
        card().show(ui, |ui| {
            ui.horizontal(|ui| {
                for (mode, label) in TOOLS.into_iter().skip(1) {
                    if ui
                        .add_enabled(
                            ready && !self.pending,
                            egui::Button::new(label).min_size(egui::vec2(100.0, 33.0)),
                        )
                        .clicked()
                    {
                        self.launch(ui.ctx(), device, mode);
                    }
                }
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    if ui.button("更多工具").clicked() {
                        self.dialog = Some(Dialog::Tools(device.id.clone()));
                    }
                });
            });
        });

        ui.add_space(22.0);
        ui.label(RichText::new("快速启动").size(17.0).strong());
        ui.add_space(7.0);
        let pinned = self.shortcuts.get(&device.id).cloned().unwrap_or_default();
        card().show(ui, |ui| {
            ui.set_width(ui.available_width());
            if pinned.is_empty() {
                let button = egui::Button::new(RichText::new("+  添加快捷入口").color(ACCENT))
                    .frame(false)
                    .min_size(egui::vec2(ui.available_width(), 80.0));
                ui.with_layout(egui::Layout::top_down(egui::Align::Center), |ui| {
                    if ui.add(button).clicked() {
                        self.dialog = Some(Dialog::Shortcuts {
                            device: device.id.clone(),
                            modes: pinned,
                        });
                    }
                });
                return;
            }
            ui.horizontal_wrapped(|ui| {
                for (mode, label) in TOOLS.into_iter().filter(|(mode, _)| pinned.contains(mode)) {
                    if ui
                        .add_enabled(
                            ready && !self.pending,
                            egui::Button::new(label).min_size(egui::vec2(108.0, 36.0)),
                        )
                        .clicked()
                    {
                        self.launch(ui.ctx(), device, mode);
                    }
                }
                if ui.button("编辑快捷入口").clicked() {
                    self.dialog = Some(Dialog::Shortcuts {
                        device: device.id.clone(),
                        modes: pinned,
                    });
                }
            });
        });
    }

    fn launch(&mut self, ctx: &egui::Context, device: &Device, mode: Mode) {
        if can_connect(device) {
            self.dispatch(
                ctx,
                Action::Launch {
                    device: device.id.clone(),
                    mode,
                },
            );
        }
    }

    fn show_dialog(&mut self, ctx: &egui::Context) {
        let Some(mut dialog) = self.dialog.take() else {
            return;
        };
        let mut close = false;
        let response = egui::Modal::new(Id::new("meetdesk-dialog"))
            .frame(card().corner_radius(16).inner_margin(20))
            .backdrop_color(Color32::from_black_alpha(102))
            .show(ctx, |ui| {
                ui.set_width(410.0);
                match &mut dialog {
                    Dialog::Settings => close = self.settings(ui),
                    Dialog::Details {
                        device,
                        name,
                        confirm,
                    } => {
                        let current = self.devices.iter().find(|d| &d.id == device).cloned();
                        close = current
                            .is_none_or(|device| self.edit_device(ui, &device, name, confirm));
                    }
                    Dialog::Tools(id) => {
                        let device = self.devices.iter().find(|d| &d.id == id).cloned();
                        if let Some(device) = device {
                            ui.heading("更多工具");
                            ui.add_space(10.0);
                            for (mode, label) in TOOLS.into_iter().skip(1) {
                                let button = egui::Button::new(label)
                                    .min_size(egui::vec2(ui.available_width(), 46.0));
                                if ui
                                    .add_enabled(can_connect(&device) && !self.pending, button)
                                    .clicked()
                                {
                                    self.launch(ctx, &device, mode);
                                    close = true;
                                }
                            }
                        } else {
                            close = true;
                        }
                    }
                    Dialog::Shortcuts { device, modes } => {
                        ui.heading("编辑快捷入口");
                        ui.add_space(10.0);
                        for (mode, label) in TOOLS {
                            let mut selected = modes.contains(&mode);
                            if ui.checkbox(&mut selected, label).changed() {
                                if selected {
                                    modes.push(mode);
                                } else {
                                    modes.retain(|value| value != &mode);
                                }
                            }
                        }
                        ui.add_space(8.0);
                        if ui.button("保存").clicked() {
                            let mut shortcuts = self.shortcuts.clone();
                            shortcuts.insert(device.clone(), modes.clone());
                            match save_shortcuts(&self.shortcut_file, &shortcuts) {
                                Ok(()) => {
                                    self.shortcuts = shortcuts;
                                    close = true;
                                }
                                Err(error) => {
                                    self.notice = Some(format!("无法保存快捷入口：{error}"))
                                }
                            }
                        }
                    }
                }
                ui.add_space(8.0);
                self.show_notice(ui);
                ui.with_layout(egui::Layout::right_to_left(egui::Align::Center), |ui| {
                    close |= ui.button("关闭").clicked();
                });
            });
        if !close && !response.should_close() {
            self.dialog = Some(dialog);
        }
    }

    fn settings(&mut self, ui: &mut egui::Ui) -> bool {
        ui.heading("设置");
        let Some(account) = &self.account else {
            return true;
        };
        ui.add_space(10.0);
        ui.label(RichText::new(&account.username).strong());
        ui.label(format!("账号服务器  {}", account.server));
        ui.label(format!("信令  {}", account.welcome.transport.rendezvous));
        ui.label(format!("中继  {}", account.welcome.transport.relay));
        ui.separator();
        let local = self
            .devices
            .iter()
            .find(|device| device.id == account.welcome.device_id);
        let mut enabled = local.is_some_and(|device| device.sharing);
        if ui
            .add_enabled(
                !self.pending && (enabled || local.is_some_and(|device| device.online)),
                egui::Checkbox::new(&mut enabled, "允许同账号设备访问本机"),
            )
            .changed()
        {
            self.dispatch(ui.ctx(), Action::SetSharing(enabled));
        }
        #[cfg(windows)]
        {
            ui.add_space(8.0);
            let installed = meetdesk::streaming_paths::sunshine().is_some();
            let label = if self.sunshine_running {
                "停止 Sunshine"
            } else {
                "启动 Sunshine 局域网串流"
            };
            if ui
                .add_enabled(!self.pending && installed, egui::Button::new(label))
                .clicked()
            {
                self.dispatch(ui.ctx(), Action::SetSunshine(!self.sunshine_running));
            }
            if !installed {
                ui.label("本机缺少内置 Sunshine 组件");
            } else if self.sunshine_running {
                ui.hyperlink_to("打开本机 Sunshine 管理页", "https://localhost:47990");
            }
        }
        ui.add_space(10.0);
        if ui
            .add_enabled(
                !self.pending,
                egui::Button::new(RichText::new("退出登录").color(DANGER)),
            )
            .clicked()
        {
            self.dispatch(ui.ctx(), Action::Logout);
            return true;
        }
        false
    }

    fn edit_device(
        &mut self,
        ui: &mut egui::Ui,
        device: &Device,
        name: &mut String,
        confirm: &mut bool,
    ) -> bool {
        ui.heading("设备详情");
        ui.add_space(10.0);
        ui.horizontal(|ui| {
            platform_tile(ui, device);
            ui.label(format!(
                "{}  {}",
                platform_name(&device.platform),
                device.arch
            ));
            status(ui, device.online);
        });
        ui.add_space(10.0);
        ui.label("设备名称");
        ui.add(
            egui::TextEdit::singleline(name)
                .char_limit(64)
                .desired_width(f32::INFINITY),
        );
        if ui
            .add_enabled(
                !self.pending && !name.trim().is_empty() && name.trim() != device.name,
                egui::Button::new("保存名称"),
            )
            .clicked()
        {
            self.dispatch(
                ui.ctx(),
                Action::Rename {
                    device: device.id.clone(),
                    name: name.trim().to_owned(),
                },
            );
        }
        if self
            .account
            .as_ref()
            .is_some_and(|account| account.welcome.device_id != device.id)
        {
            ui.separator();
            if *confirm {
                ui.label("移除后，该设备的登录和远控会话将失效。");
                if ui
                    .add_enabled(
                        !self.pending,
                        egui::Button::new(RichText::new("确认移除").color(DANGER)),
                    )
                    .clicked()
                {
                    self.dispatch(ui.ctx(), Action::Remove(device.id.clone()));
                    *confirm = false;
                }
                if ui.button("取消移除").clicked() {
                    *confirm = false;
                }
            } else if ui
                .add_enabled(
                    !self.pending,
                    egui::Button::new(RichText::new("移除设备").color(DANGER)),
                )
                .clicked()
            {
                *confirm = true;
            }
        }
        false
    }
}

impl eframe::App for Desktop {
    fn on_exit(&mut self, _: Option<&eframe::glow::Context>) {
        self.runtime.block_on(self.panel.logout());
    }

    fn update(&mut self, ctx: &egui::Context, _: &mut eframe::Frame) {
        self.tick(ctx);
        if self.account.is_some() {
            self.workspace(ctx);
            self.show_dialog(ctx);
        } else {
            egui::CentralPanel::default()
                .frame(egui::Frame::new().fill(RAIL))
                .show(ctx, |ui| self.login(ui));
        }
    }
}

fn details(device: &Device) -> Dialog {
    Dialog::Details {
        device: device.id.clone(),
        name: device.name.clone(),
        confirm: false,
    }
}

fn can_connect(device: &Device) -> bool {
    device.online && device.sharing
}

fn card() -> egui::Frame {
    egui::Frame::new()
        .fill(Color32::WHITE)
        .corner_radius(10)
        .stroke(Stroke::new(1.0, LINE))
        .inner_margin(egui::Margin::symmetric(12, 9))
}

fn primary(label: &str) -> egui::Button<'_> {
    egui::Button::new(RichText::new(label).strong().color(Color32::WHITE)).fill(ACCENT)
}

fn navigation(ui: &mut egui::Ui, label: &str, selected: bool) -> bool {
    ui.add(
        egui::Button::new(label)
            .min_size(egui::vec2(ui.available_width(), 35.0))
            .truncate()
            .corner_radius(8)
            .frame_when_inactive(selected)
            .fill(if selected { TINT } else { RAIL })
            .stroke(Stroke::NONE),
    )
    .on_hover_text(label)
    .clicked()
}

fn status_dot(ui: &mut egui::Ui, online: bool) {
    let (rect, _) = ui.allocate_exact_size(Vec2::splat(8.0), egui::Sense::hover());
    ui.painter()
        .circle_filled(rect.center(), 3.5, if online { ONLINE } else { MUTED });
}

fn status(ui: &mut egui::Ui, online: bool) {
    let (color, background) = if online {
        (ONLINE, Color32::from_rgb(226, 247, 236))
    } else {
        (MUTED, RAIL)
    };
    egui::Frame::new()
        .fill(background)
        .corner_radius(9)
        .inner_margin(egui::Margin::symmetric(8, 3))
        .show(ui, |ui| {
            ui.label(
                RichText::new(if online { "在线" } else { "离线" })
                    .size(12.0)
                    .strong()
                    .color(color),
            )
        });
}

fn platform_tile(ui: &mut egui::Ui, device: &Device) {
    let (rect, _) = ui.allocate_exact_size(Vec2::splat(34.0), egui::Sense::hover());
    ui.painter().rect_filled(rect, 9, TINT);
    ui.painter().text(
        rect.center(),
        egui::Align2::CENTER_CENTER,
        platform_mark(&device.platform),
        egui::FontId::proportional(16.0),
        ACCENT,
    );
}

fn platform_group(platform: &str) -> u8 {
    match platform {
        "windows" | "macos" | "darwin" | "linux" => 0,
        "ios" | "ipados" | "android" => 1,
        "tvos" | "androidtv" | "tv" => 2,
        _ => 3,
    }
}

fn platform_name(platform: &str) -> &str {
    match platform {
        "windows" => "Windows",
        "macos" | "darwin" => "macOS",
        "linux" => "Linux",
        "ios" => "iOS",
        "ipados" => "iPadOS",
        "android" => "Android",
        "tvos" => "tvOS",
        _ => platform,
    }
}

fn platform_mark(platform: &str) -> &str {
    match platform {
        "windows" => "W",
        "macos" | "darwin" => "M",
        "linux" => "L",
        _ => "◻",
    }
}

fn save_shortcuts(path: &Path, shortcuts: &BTreeMap<String, Vec<Mode>>) -> Result<()> {
    let mut file =
        tempfile::NamedTempFile::new_in(path.parent().unwrap_or_else(|| Path::new(".")))?;
    serde_json::to_writer(file.as_file_mut(), shortcuts)?;
    file.persist(path)?;
    Ok(())
}

fn setup_style(ctx: &egui::Context) {
    let mut fonts = egui::FontDefinitions::default();
    if let Some(font) = chinese_font() {
        fonts.font_data.insert(
            "system-cjk".into(),
            Arc::new(egui::FontData::from_owned(font)),
        );
        for fallbacks in fonts.families.values_mut() {
            fallbacks.push("system-cjk".into());
        }
        ctx.set_fonts(fonts);
    }

    let mut style = egui::Style {
        visuals: egui::Visuals::light(),
        ..Default::default()
    };
    style.spacing.item_spacing = egui::vec2(8.0, 7.0);
    style.spacing.interact_size.y = 28.0;
    style.spacing.button_padding = egui::vec2(9.0, 5.0);
    style
        .text_styles
        .insert(egui::TextStyle::Body, egui::FontId::proportional(14.0));
    style
        .text_styles
        .insert(egui::TextStyle::Button, egui::FontId::proportional(14.0));
    style.visuals.override_text_color = Some(INK);
    style.visuals.window_fill = PAPER;
    style.visuals.text_edit_bg_color = Some(PAPER);
    style.visuals.selection.bg_fill = TINT;
    style.visuals.selection.stroke = Stroke::new(1.0, ACCENT);
    style.visuals.widgets.inactive.weak_bg_fill = RAIL;
    style.visuals.widgets.inactive.bg_stroke = Stroke::new(1.0, LINE);
    style.visuals.widgets.hovered.weak_bg_fill = TINT;
    style.visuals.widgets.hovered.bg_stroke = Stroke::new(1.0, ACCENT);
    style.visuals.widgets.active.weak_bg_fill = TINT;
    ctx.set_theme(egui::ThemePreference::Light);
    ctx.set_style_of(egui::Theme::Light, style);
}

fn chinese_font() -> Option<Vec<u8>> {
    #[cfg(target_os = "macos")]
    let paths = [
        PathBuf::from("/System/Library/Fonts/PingFang.ttc"),
        PathBuf::from("/System/Library/Fonts/STHeiti Light.ttc"),
    ];
    #[cfg(target_os = "windows")]
    let paths = {
        let fonts =
            PathBuf::from(std::env::var_os("WINDIR").unwrap_or_else(|| "C:\\Windows".into()))
                .join("Fonts");
        [fonts.join("msyh.ttc"), fonts.join("simsun.ttc")]
    };
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    let paths = [
        PathBuf::from("/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"),
        PathBuf::from("/usr/share/fonts/noto-cjk/NotoSansCJK-Regular.ttc"),
    ];
    let font = paths.into_iter().find_map(|path| fs::read(path).ok());
    #[cfg(target_os = "linux")]
    return font.or_else(|| {
        let output = std::process::Command::new("fc-match")
            .args(["-f", "%{file}", "sans-serif:lang=zh-cn"])
            .output()
            .ok()?;
        let path = std::str::from_utf8(&output.stdout).ok()?;
        fs::read(path).ok()
    });
    #[cfg(not(target_os = "linux"))]
    font
}
