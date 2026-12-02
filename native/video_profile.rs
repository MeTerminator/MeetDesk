use base::message_proto::Message;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct VideoProfile {
    pub(crate) fixed_kbps: u32,
    pub(crate) fps: u32,
    pub(crate) hdr: bool,
    pub(crate) true_color: bool,
    pub(crate) software_decode: bool,
    pub(crate) automatic_fps: bool,
    auto_percent: u32,
    pub(crate) delivery_cap_kbps: u32,
    low_latency: bool,
    preset_long_edge: Option<u32>,
}

pub(crate) const MAX_VIDEO_FPS: u32 = 240;
pub(crate) const MAX_VIDEO_MBPS: u32 = 500;

impl VideoProfile {
    pub(crate) fn host_fps_message(lc: &mut crate::client::LoginConfigHandler) -> Option<Message> {
        if lc.get_option("custom-fps").parse::<u32>().is_ok() {
            return None;
        }
        let fps = Self::for_peer(lc).fps;
        Some(lc.set_custom_fps(fps as i32, false))
    }

    pub(crate) fn for_peer(lc: &crate::client::LoginConfigHandler) -> Self {
        let limit = lc
            .peer_info
            .as_ref()
            .and_then(|pi| pi.displays.get(pi.current_display as usize))
            .map(|display| display.meetdesk_physical_fps_limit)
            .unwrap_or(0);
        let mut profile = Self::from_options(&lc.image_quality, |key| {
            let value = lc.get_option(key);
            if key == "custom-fps" && value.parse::<u32>().is_err() {
                if limit >= 5 {
                    return limit.to_string();
                }
                if let Some(rate) = lc
                    .peer_info
                    .as_ref()
                    .and_then(|pi| pi.displays.get(pi.current_display as usize))
                    .map(|d| d.meetdesk_refresh_rate)
                    .filter(|r| *r >= 5)
                {
                    return rate.to_string();
                }
            }
            value
        });
        profile.automatic_fps = lc.get_option("custom-fps").parse::<u32>().is_err();
        if limit >= 5 {
            profile.fps = profile.fps.min(limit);
        }
        profile
    }

    pub(crate) fn from_options(quality: &str, option: impl Fn(&str) -> String) -> Self {
        let preset = option("meetdesk-bitrate-preset");
        let mbps = if preset == "custom" {
            option("meetdesk-bitrate-mbps").parse().unwrap_or(0)
        } else {
            preset.parse().unwrap_or(0)
        };
        let auto_percent = match (mbps, quality) {
            (0, "best") => 150,
            (0, "low") => 65,
            _ => 100,
        };
        let hdr = option("meetdesk-hdr") == "Y";
        Self {
            fixed_kbps: if preset == "500kbps" { 500 } else { mbps.min(MAX_VIDEO_MBPS) * 1000 },
            hdr,
            software_decode: option("meetdesk-software-decode") == "Y",
            true_color: !hdr && option("i444") == "Y",
            fps: option("custom-fps")
                .parse::<u32>()
                .unwrap_or(60)
                .clamp(5, MAX_VIDEO_FPS),
            automatic_fps: option("custom-fps").parse::<u32>().is_err(),
            auto_percent,
            delivery_cap_kbps: MAX_VIDEO_MBPS * 1000,
            low_latency: quality == "low",
            preset_long_edge: match preset.as_str() {
                "500kbps" => Some(640),
                "1" => Some(960),
                _ => None,
            },
        }
    }

    pub(crate) fn size(self, (w, h): (u32, u32)) -> (u32, u32) {
        // Scale the encoded image only. The remote desktop retains its geometry.
        let longest = w.max(h);
        let limit = self.preset_long_edge.unwrap_or(if self.low_latency { 2560 } else { longest });
        let scale = f64::from(longest.min(limit)) / f64::from(longest.max(1));
        (
            ((f64::from(w) * scale) as u32 & !1).max(2),
            ((f64::from(h) * scale) as u32 & !1).max(2),
        )
    }

    pub(crate) fn bitrate_kbps(self, (width, height): (u32, u32)) -> u32 {
        if self.fixed_kbps > 0 {
            self.fixed_kbps
        } else {
            let pixels = u64::from(width) * u64::from(height);
            let base = (pixels / 160).clamp(4000, 65_000);
            // Sublinear FPS scaling accounts for temporal prediction between frames.
            let fps_factor = (f64::from(self.fps) / 60.0).sqrt();
            let color_factor = if self.true_color { 1.5 } else { 1.0 };
            ((base as f64 * fps_factor * color_factor * f64::from(self.auto_percent) / 100.0)
                .round() as u32)
                .clamp(1000, self.delivery_cap_kbps)
        }
    }

    pub(crate) fn rustdesk_quality(kbps: u32, width: u32, height: u32) -> i32 {
        let base_kbps =
            scrap::codec::base_bitrate(width.clamp(1, 16384), height.clamp(1, 16384)).max(400);
        ((f64::from(kbps) * 50.0 / f64::from(base_kbps)).round() as i32).clamp(10, 2000)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_profile_preserves_saved_targets_and_bounds_untrusted_values() {
        let profile = VideoProfile::from_options("best", |key| match key {
            "meetdesk-bitrate-preset" => "custom".into(),
            "meetdesk-bitrate-mbps" => "14".into(),
            "custom-fps" => "144".into(),
            _ => String::new(),
        });
        assert_eq!(profile.fps, 144);
        assert_eq!(profile.bitrate_kbps((1280, 720)), 14_000);
        assert_eq!(profile.bitrate_kbps((1920, 1080)), 14_000);
        let maximum = VideoProfile::from_options("custom", |key| match key {
            "meetdesk-bitrate-preset" => "900".into(),
            "custom-fps" => "300".into(),
            _ => String::new(),
        });
        assert_eq!(maximum.fps, 240);
        assert_eq!(maximum.bitrate_kbps((3840, 2160)), 500_000);
        let auto = VideoProfile::from_options("balanced", |_| String::new());
        assert_eq!(auto.bitrate_kbps((640, 360)), 4000);
        assert_eq!(auto.bitrate_kbps((3840, 2160)), 51_840);
        assert!(VideoProfile { fps: 120, ..auto }.bitrate_kbps((3840, 2160)) > 51_840);
        let low = VideoProfile::from_options("low", |_| String::new());
        assert_eq!(low.bitrate_kbps((640, 360)), 2600);
        let portrait = (2160, 3840);
        assert_eq!(low.size(portrait), (1440, 2560));
        assert_eq!(low.size((3840, 2160)), (2560, 1440));
        assert_eq!(low.size((1920, 1080)), (1920, 1080));
        assert_eq!(auto.size(portrait), (2160, 3840));
        let weak = VideoProfile::from_options("custom", |key| {
            if key == "meetdesk-bitrate-preset" {
                "1".into()
            } else {
                String::new()
            }
        });
        assert_eq!(weak.size((2560, 1440)), (960, 540));
        assert_eq!(weak.size((1080, 1920)), (540, 960));
        assert_eq!(weak.size((640, 480)), (640, 480));
    }
}
