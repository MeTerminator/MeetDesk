//! Low-delay H.264 for Linux hosts with the system GStreamer x264 plugin.
use super::codec::{
    base_bitrate, Encoder, EncoderApi, EncoderCfg, EncodingUpdate, ENCODE_NEED_SWITCH,
};
use crate::{EncodeInput, EncodeYuvFormat, Pixfmt};
use base::message_proto::{EncodedVideoFrame, EncodedVideoFrames, VideoFrame};
use gst::prelude::*;
use gstreamer as gst;
use gstreamer_app::{AppSink, AppSrc};
use hbb_common::{anyhow::anyhow, bail, log, ResultType};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    OnceLock,
};

static USABLE: AtomicBool = AtomicBool::new(true);
static INSTALLED: OnceLock<bool> = OnceLock::new();

pub fn available() -> bool {
    USABLE.load(Ordering::Relaxed)
        && *INSTALLED
            .get_or_init(|| gst::init().is_ok() && gst::ElementFactory::find("x264enc").is_some())
}

pub struct LinuxH264 {
    pipeline: gst::Pipeline,
    source: AppSrc,
    sink: AppSink,
    encoder: gst::Element,
    layout: EncodeYuvFormat,
    size: usize,
    kbps: u32,
}

impl LinuxH264 {
    fn rate(w: usize, h: usize, quality: f32) -> u32 {
        ((base_bitrate(w as _, h as _) as f32 * quality) as u32).clamp(1, 2_048_000)
    }

    fn encode(&self, input: &[u8], ms: i64) -> ResultType<VideoFrame> {
        let pixels = input
            .get(..self.size)
            .ok_or_else(|| anyhow!("short I420 frame"))?;
        let mut buffer = gst::Buffer::from_mut_slice(pixels.to_vec());
        buffer
            .get_mut()
            .unwrap()
            .set_pts(gst::ClockTime::from_mseconds(ms.max(0) as u64));
        self.source.push_buffer(buffer)?;
        let sample = self
            .sink
            .try_pull_sample(gst::ClockTime::from_mseconds(500))
            .ok_or_else(|| anyhow!("H.264 encoder timed out"))?;
        let output = sample
            .get_buffer()
            .ok_or_else(|| anyhow!("empty H.264 sample"))?;
        let bytes = output.map_readable()?;
        let frame = EncodedVideoFrame {
            data: bytes.as_slice().to_vec().into(),
            key: !output.get_flags().contains(gst::BufferFlags::DELTA_UNIT),
            pts: ms,
            ..Default::default()
        };
        let mut message = VideoFrame::new();
        message.set_h264s(EncodedVideoFrames {
            frames: vec![frame],
            ..Default::default()
        });
        Ok(message)
    }
}

impl EncoderApi for LinuxH264 {
    fn new(cfg: EncoderCfg, _: bool) -> ResultType<Self> {
        let EncoderCfg::LinuxH264 {
            width,
            height,
            quality,
            fps,
        } = cfg
        else {
            bail!("incorrect H.264 configuration")
        };
        if width == 0 || height == 0 || width % 2 != 0 || height % 2 != 0 {
            bail!("x264 I420 requires even display dimensions");
        }
        gst::init()?;
        let kbps = Self::rate(width, height, quality);
        let fps = fps.clamp(1, 144);
        let threads = std::thread::available_parallelism()
            .map_or(1, |n| n.get())
            .clamp(1, 6);
        let pipeline = gst::parse_launch(&format!(
            "appsrc name=capture is-live=true format=time ! video/x-raw,format=I420,width={width},height={height},framerate={fps}/1 ! \
             x264enc name=codec tune=zerolatency speed-preset=ultrafast sliced-threads=true threads={threads} bitrate={kbps} vbv-buf-capacity=120 key-int-max={} byte-stream=true ! \
             video/x-h264,stream-format=byte-stream,alignment=au,profile=constrained-baseline ! appsink name=packets sync=false async=false enable-last-sample=false", fps*2
        ))?.downcast::<gst::Pipeline>().map_err(|_| anyhow!("invalid x264 pipeline"))?;
        let element = |name| {
            pipeline
                .get_by_name(name)
                .ok_or_else(|| anyhow!("missing pipeline element {name}"))
        };
        let source = element("capture")?
            .downcast::<AppSrc>()
            .map_err(|_| anyhow!("invalid appsrc"))?;
        let sink = element("packets")?
            .downcast::<AppSink>()
            .map_err(|_| anyhow!("invalid appsink"))?;
        let encoder = element("codec")?;
        let info = gstreamer_video::VideoInfo::builder(
            gstreamer_video::VideoFormat::I420,
            width as _,
            height as _,
        )
        .build()?;
        let layout = EncodeYuvFormat {
            pixfmt: Pixfmt::I420,
            w: width,
            h: height,
            stride: info.stride().iter().map(|s| *s as usize).collect(),
            u: info.offset()[1],
            v: info.offset()[2],
        };
        let result = Self {
            pipeline,
            source,
            sink,
            encoder,
            layout,
            size: info.size(),
            kbps,
        };
        result.pipeline.set_state(gst::State::Playing)?;
        Ok(result)
    }
    fn encode_to_message(&mut self, input: EncodeInput, ms: i64) -> ResultType<VideoFrame> {
        self.encode(input.yuv()?, ms).map_err(|err| {
            log::warn!("Linux H.264 encoding failed: {err}");
            anyhow!(ENCODE_NEED_SWITCH)
        })
    }
    fn yuvfmt(&self) -> EncodeYuvFormat {
        self.layout.clone()
    }
    fn set_quality(&mut self, ratio: f32) -> ResultType<()> {
        let kbps = Self::rate(self.layout.w, self.layout.h, ratio);
        self.encoder.set_property("bitrate", &kbps)?;
        self.kbps = kbps;
        Ok(())
    }
    fn bitrate(&self) -> u32 {
        self.kbps
    }
    fn support_changing_quality(&self) -> bool {
        true
    }
    fn latency_free(&self) -> bool {
        true
    }
    fn is_hardware(&self) -> bool {
        false
    }
    #[cfg(feature = "vram")]
    fn input_texture(&self) -> bool {
        false
    }
    fn disable(&self) {
        USABLE.store(false, Ordering::Relaxed);
        Encoder::update(EncodingUpdate::Check);
    }
}
impl Drop for LinuxH264 {
    fn drop(&mut self) {
        let _ = self.pipeline.set_state(gst::State::Null);
    }
}
