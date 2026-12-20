//! VP8 video from a single portal-authorized output or an owned X11 monitor.

use gstreamer::{self as gst, prelude::*};
use gstreamer_app::AppSink;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc,
};

// Mutter creates the output when PipeWire negotiates the format. Keep the
// variable frame rate and request the mode on the source, before conversion.
const VIRTUAL_CAPS: &str = "video/x-raw,format=(string){BGRx,BGRA},width=1920,height=1080,\
                            framerate=0/1,max-framerate=30/1";

pub struct VirtualFrame {
    pub width: i32,
    pub height: i32,
    pub key: bool,
    pub data: Vec<u8>,
    pub pts: i64,
}

pub struct VirtualVideo {
    pipeline: gst::Pipeline,
    sink: AppSink,
    bus: gst::Bus,
    last_pts: Option<i64>,
    x11: Option<Arc<X11Crop>>,
}

struct X11Crop {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
    invalid: AtomicBool,
}

impl X11Crop {
    fn matches(&self, pad: &gst::Pad) -> bool {
        let (Some(source), Some(caps)) = (pad.get_parent_element(), pad.get_current_caps()) else {
            return false;
        };
        let Some(format) = caps.get_structure(0) else {
            return false;
        };
        if format.get_some::<i32>("width").ok() != Some(self.width)
            || format.get_some::<i32>("height").ok() != Some(self.height)
        {
            return false;
        }
        // ximagesrc silently resets an out-of-bounds crop to the full root
        // window. That window can have exactly the size of our former panel.
        let coordinate = |name: &str| {
            source
                .get_property(name)
                .ok()
                .and_then(|v| v.get_some::<u32>().ok())
        };
        coordinate("startx") == Some(self.x as u32)
            && coordinate("starty") == Some(self.y as u32)
            && coordinate("endx") == Some((self.x + self.width - 1) as u32)
            && coordinate("endy") == Some((self.y + self.height - 1) as u32)
    }
}

impl VirtualVideo {
    /// The caller owns the portal FD and keeps the session open until drop.
    /// Select only VIRTUAL with an embedded cursor before opening the stream.
    pub fn open(fd: i32, node: u32) -> Result<Self, String> {
        if fd < 0 || node == 0 || node == u32::MAX {
            return Err("无效的副屏视频源".into());
        }
        // KWin's shared-memory streams offer at most four buffers. The
        // pipewiresrc default minimum of eight exceeds that range.
        Self::start(&format!(
            "pipewiresrc fd={fd} path={node} min-buffers=3 max-buffers=4 always-copy=true keepalive-time=500 ! {VIRTUAL_CAPS}"
        ))
    }

    /// The caller keeps the XRandR lease and checks for topology changes
    /// before forwarding any frame (including reuse of the same rectangle).
    pub fn open_x11(x: i32, y: i32, width: i32, height: i32) -> Result<Self, String> {
        // VP8 dimensions are 14-bit and X11 coordinates are signed 16-bit.
        // ximagesrc uses inclusive ends, with zero meaning "to the edge".
        if !(2..=16383).contains(&width)
            || !(2..=16383).contains(&height)
            || !(0..=32768 - width).contains(&x)
            || !(0..=32768 - height).contains(&y)
        {
            return Err("X11 副屏区域无效".into());
        }
        let crop = Arc::new(X11Crop {
            x,
            y,
            width,
            height,
            invalid: AtomicBool::new(false),
        });
        Self::start_source(
            &format!(
                "ximagesrc name=panel use-damage=false show-pointer=true startx={x} starty={y} endx={} endy={} \
                 ! video/x-raw,width={width},height={height},framerate=30/1",
                x + width - 1,
                y + height - 1,
            ),
            Some(crop),
        )
    }

    fn start(source: &str) -> Result<Self, String> {
        Self::start_source(source, None)
    }

    fn start_source(source: &str, x11: Option<Arc<X11Crop>>) -> Result<Self, String> {
        gst::init().map_err(|_| "无法初始化 GStreamer")?;
        // Discard stale raw frames before encoding. Dropping already encoded
        // frames would break VP8 references or lose the initial keyframe.
        let pipeline = gst::parse_launch(&format!(
            "{source} ! queue max-size-buffers=1 max-size-bytes=0 max-size-time=0 leaky=downstream \
             ! videoconvert ! video/x-raw,format=I420 \
             ! vp8enc deadline=1 cpu-used=8 threads=4 lag-in-frames=0 keyframe-max-dist=60 target-bitrate=5000000 \
             ! appsink name=video max-buffers=1 drop=false sync=false async=false wait-on-eos=false enable-last-sample=false"
        ))
        .map_err(|_| match x11 {
            Some(_) => "无法创建 X11 副屏视频管线，请检查 ximagesrc 和 VP8 插件",
            None => "无法创建副屏视频管线，请检查 PipeWire 和 VP8 插件",
        })?
        .dynamic_cast::<gst::Pipeline>()
        .map_err(|_| "无效的副屏视频管线")?;
        if let Some(crop) = x11.clone() {
            // Check on the source thread before the queue and the encoder.
            // Once the source loses its crop, never resume this pipeline.
            let pad = pipeline
                .get_by_name("panel")
                .and_then(|source| source.get_static_pad("src"))
                .ok_or("无法检查 X11 副屏视频源")?;
            pad.add_probe(
                gst::PadProbeType::BUFFER | gst::PadProbeType::BUFFER_LIST,
                move |pad, _| {
                    if crop.invalid.load(Ordering::Acquire) || !crop.matches(pad) {
                        crop.invalid.store(true, Ordering::Release);
                        gst::PadProbeReturn::Drop
                    } else {
                        gst::PadProbeReturn::Ok
                    }
                },
            )
            .ok_or("无法检查 X11 副屏采集区域")?;
        }
        let sink = pipeline
            .get_by_name("video")
            .and_then(|element| element.dynamic_cast::<AppSink>().ok())
            .ok_or("无法打开副屏视频输出")?;
        let bus = pipeline.get_bus().ok_or("无法获取副屏视频总线")?;
        let video = Self {
            pipeline,
            sink,
            bus,
            last_pts: None,
            x11,
        };
        video
            .pipeline
            .set_state(gst::State::Playing)
            .map_err(|_| "无法启动副屏视频")?;
        Ok(video)
    }

    // A static virtual desktop may have finished its first repaint before
    // the consumer was ready. Reactivate the same node to request a repaint
    // without changing sources or asking the user for a second authorization.
    pub fn request_first_frame(&mut self) -> Result<(), String> {
        if self.last_pts.is_none() {
            self.pipeline
                .set_state(gst::State::Paused)
                .map_err(|_| "无法暂停副屏视频")?;
            std::thread::sleep(std::time::Duration::from_millis(120));
            self.pipeline
                .set_state(gst::State::Playing)
                .map_err(|_| "无法恢复副屏视频")?;
        }
        Ok(())
    }

    pub fn next_frame(&mut self, timeout_ms: u32) -> Result<Option<VirtualFrame>, String> {
        let sample = self
            .sink
            .try_pull_sample(gst::ClockTime::from_mseconds(timeout_ms.into()));
        if self
            .x11
            .as_ref()
            .is_some_and(|crop| crop.invalid.load(Ordering::Acquire))
        {
            return Err("X11 副屏采集区域已变化".into());
        }
        if let Some(message) = self
            .bus
            .pop_filtered(&[gst::MessageType::Error, gst::MessageType::Eos])
        {
            match message.view() {
                gst::MessageView::Error(_) => return Err("副屏采集或编码失败".into()),
                // A final encoded frame can still be queued when EOS arrives.
                gst::MessageView::Eos(_) if sample.is_none() => return Err("副屏视频已结束".into()),
                _ => {}
            }
        }
        let sample = match sample {
            Some(sample) => sample,
            None if self.sink.is_eos() => return Err("副屏视频已结束".into()),
            None => return Ok(None),
        };
        let caps = sample
            .get_caps()
            .and_then(|caps| caps.get_structure(0))
            .ok_or("缺少副屏视频格式")?;
        let width = caps.get_some::<i32>("width").map_err(|_| "副屏宽度无效")?;
        let height = caps.get_some::<i32>("height").map_err(|_| "副屏高度无效")?;
        if self
            .x11
            .as_ref()
            .is_some_and(|crop| (width, height) != (crop.width, crop.height))
        {
            return Err("X11 副屏视频尺寸已变化".into());
        }
        let buffer = sample.get_buffer().ok_or("缺少副屏视频帧")?;
        let key = !buffer.get_flags().contains(gst::BufferFlags::DELTA_UNIT);
        if !key && self.last_pts.is_none() {
            return Err("副屏缺少首个关键帧".into());
        }
        let data = buffer.map_readable().map_err(|_| "无法读取副屏视频帧")?;
        if data.is_empty() {
            return Err("副屏视频帧为空".into());
        }
        let pts = (buffer.get_pts().mseconds().unwrap_or(0) as i64)
            .max(self.last_pts.map_or(0, |last| last + 1));
        self.last_pts = Some(pts);
        Ok(Some(VirtualFrame {
            width,
            height,
            key,
            data: data.to_vec(),
            pts,
        }))
    }
}

impl Drop for VirtualVideo {
    fn drop(&mut self) {
        let _ = self.pipeline.set_state(gst::State::Null);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn x11_rejects_coordinates_that_can_wrap_or_mean_full_screen() {
        for (x, y, w, h) in [
            (-1, 0, 640, 480),
            (0, -1, 640, 480),
            (0, 0, 1, 480),
            (0, 0, 640, 1),
            (0, 0, 16384, 480),
            (0, 0, 640, 16384),
            (i32::MAX, 0, 1920, 1080),
            (0, 0, 1920, i32::MAX),
        ] {
            assert!(VirtualVideo::open_x11(x, y, w, h).is_err());
        }
    }

    #[test]
    #[ignore = "requires an isolated 3840x1080 Xorg display, left half red and right half blue"]
    fn x11_first_keyframe_contains_only_the_selected_panel() {
        for (x, expected) in [(0, 0), (1920, 2)] {
            let mut video = VirtualVideo::open_x11(x, 0, 1920, 1080).unwrap();
            let frame = video.next_frame(3000).unwrap().unwrap();
            assert!(frame.key);
            assert_eq!((frame.width, frame.height), (1920, 1080));
            let decoder = gst::parse_launch(
                "appsrc name=input caps=video/x-vp8 format=time ! vp8dec ! videoconvert \
                 ! video/x-raw,format=RGB ! appsink name=rgb sync=false",
            )
            .unwrap()
            .dynamic_cast::<gst::Pipeline>()
            .unwrap();
            let input = decoder
                .get_by_name("input")
                .unwrap()
                .dynamic_cast::<gstreamer_app::AppSrc>()
                .unwrap();
            let output = decoder
                .get_by_name("rgb")
                .unwrap()
                .dynamic_cast::<AppSink>()
                .unwrap();
            decoder.set_state(gst::State::Playing).unwrap();
            input
                .push_buffer(gst::Buffer::from_slice(frame.data))
                .unwrap();
            input.end_of_stream().unwrap();
            let sample = output
                .try_pull_sample(gst::ClockTime::from_seconds(3))
                .unwrap();
            decoder.set_state(gst::State::Null).unwrap();
            let rgb = sample.get_buffer().unwrap().map_readable().unwrap();
            assert_eq!(rgb.len(), 1920 * 1080 * 3);
            for (px, py) in [(1, 1), (1918, 1), (960, 540), (1, 1078), (1918, 1078)] {
                let offset = (py * 1920 + px) * 3;
                assert!(rgb[offset + expected] > 210);
                assert!(rgb[offset + 2 - expected] < 35);
            }
        }
        // The raw dimensions still match if ximagesrc falls back to the full
        // display here. No such frame may pass the source pad.
        if let Ok(mut video) = VirtualVideo::open_x11(1, 0, 3840, 1080) {
            assert!(video.next_frame(1500).is_err());
        }
    }

    #[test]
    fn virtual_mode_starts_with_vp8_keyframe_and_drains_eos() {
        let mut video = VirtualVideo::start(&format!(
            "videotestsrc num-buffers=1 pattern=black ! {VIRTUAL_CAPS}"
        ))
        .unwrap();
        let frame = video.next_frame(3000).unwrap().unwrap();
        assert_eq!((frame.width, frame.height), (1920, 1080));
        assert!(frame.key);
        assert_eq!(&frame.data[3..6], &[0x9d, 0x01, 0x2a]);
        assert!(video.next_frame(1000).is_err());
    }

    #[test]
    fn idle_stream_times_out_and_can_be_dropped() {
        let mut video = VirtualVideo::start("videotestsrc is-live=true ! valve drop=true").unwrap();
        assert!(video.next_frame(30).unwrap().is_none());
        video.request_first_frame().unwrap();
        assert!(video.next_frame(30).unwrap().is_none());
    }

    #[test]
    fn pipeline_error_is_not_an_idle_frame() {
        let mut video =
            VirtualVideo::start("videotestsrc is-live=true ! identity error-after=1").unwrap();
        assert!(matches!(video.next_frame(500), Err(error) if error == "副屏采集或编码失败"));
    }

    #[test]
    fn video_timestamps_are_in_milliseconds() {
        let mut video = VirtualVideo::start(
            "videotestsrc is-live=true ! video/x-raw,width=320,height=180,framerate=10/1",
        )
        .unwrap();
        let first = video.next_frame(3000).unwrap().unwrap();
        let next = video.next_frame(3000).unwrap().unwrap();
        assert!(first.key && next.pts > first.pts);
        assert_eq!((next.pts - first.pts) % 100, 0);
    }
}
