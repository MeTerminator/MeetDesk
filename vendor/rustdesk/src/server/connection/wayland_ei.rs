//! A libei sender for a portal virtual stream with a mapping ID but no size.
//! No input is sent until a resumed absolute device owns the matching region.
use super::linux_display::wayland_layout::Rect;
use dbus::arg::OwnedFd;
use hbb_common::libloading::Library;
use std::{
    ffi::{c_char, c_void, CStr},
    os::unix::io::IntoRawFd,
    ptr,
};

const POINTER_ABSOLUTE: u32 = 1 << 1;
const BUTTON: u32 = 1 << 5;
const BTN_LEFT: u32 = 0x110;
const DISCONNECT: u32 = 2;
const SEAT_ADDED: u32 = 3;
const DEVICE_REMOVED: u32 = 6;
const DEVICE_PAUSED: u32 = 7;
const DEVICE_RESUMED: u32 = 8;
const NO_LIB: &str = "请安装 libei 1.1 或更高版本以启用副屏触控";
const NO_DEVICE: &str = "无法确认副屏触控区域";

// These are opaque libei handles, never dereferenced by Rust.
enum Context {}
enum Seat {}
enum Device {}
enum Region {}
enum Event {}

// Resolve the complete libei-1.0/libei.h subset before taking ownership of
// the portal FD. The library outlives every call, including Drop.
macro_rules! api {
    ($($symbol:ident: $signature:ty),+ $(,)?) => {
        struct Api {
            $($symbol: $signature,)+
            _library: Library,
        }
        impl Api {
            fn load() -> Result<Self, String> {
                unsafe {
                    let library = Library::new("libei.so.1").map_err(|_| NO_LIB)?;
                    Ok(Self {
                        $($symbol: *library.get::<$signature>(
                            concat!(stringify!($symbol), "\0").as_bytes()
                        ).map_err(|_| NO_LIB)?,)+
                        _library: library,
                    })
                }
            }
        }
    };
}

api! {
    ei_new_sender: unsafe extern "C" fn(*mut c_void) -> *mut Context,
    ei_configure_name: unsafe extern "C" fn(*mut Context, *const c_char),
    ei_setup_backend_fd: unsafe extern "C" fn(*mut Context, i32) -> i32,
    ei_dispatch: unsafe extern "C" fn(*mut Context),
    ei_now: unsafe extern "C" fn(*mut Context) -> u64,
    ei_unref: unsafe extern "C" fn(*mut Context) -> *mut Context,
    ei_get_event: unsafe extern "C" fn(*mut Context) -> *mut Event,
    ei_event_unref: unsafe extern "C" fn(*mut Event) -> *mut Event,
    ei_event_get_type: unsafe extern "C" fn(*mut Event) -> u32,
    ei_event_get_seat: unsafe extern "C" fn(*mut Event) -> *mut Seat,
    ei_event_get_device: unsafe extern "C" fn(*mut Event) -> *mut Device,
    ei_seat_bind_capabilities: unsafe extern "C" fn(*mut Seat, ...),
    ei_device_ref: unsafe extern "C" fn(*mut Device) -> *mut Device,
    ei_device_unref: unsafe extern "C" fn(*mut Device) -> *mut Device,
    ei_device_has_capability: unsafe extern "C" fn(*mut Device, u32) -> bool,
    ei_device_get_region: unsafe extern "C" fn(*mut Device, usize) -> *mut Region,
    ei_device_get_region_at: unsafe extern "C" fn(*mut Device, f64, f64) -> *mut Region,
    ei_region_get_mapping_id: unsafe extern "C" fn(*mut Region) -> *const c_char,
    ei_region_get_x: unsafe extern "C" fn(*mut Region) -> u32,
    ei_region_get_y: unsafe extern "C" fn(*mut Region) -> u32,
    ei_region_get_width: unsafe extern "C" fn(*mut Region) -> u32,
    ei_region_get_height: unsafe extern "C" fn(*mut Region) -> u32,
    ei_device_start_emulating: unsafe extern "C" fn(*mut Device, u32),
    ei_device_stop_emulating: unsafe extern "C" fn(*mut Device),
    ei_device_pointer_motion_absolute: unsafe extern "C" fn(*mut Device, f64, f64),
    ei_device_button_button: unsafe extern "C" fn(*mut Device, u32, bool),
    ei_device_frame: unsafe extern "C" fn(*mut Device, u64),
}

struct Target {
    device: *mut Device,
    region: usize,
    down: bool,
}

pub(super) struct Input {
    api: Api,
    context: *mut Context,
    mapping: String,
    target: Option<Target>,
    sequence: u32,
}

impl Input {
    pub(super) fn open(fd: OwnedFd, mapping: String) -> Result<Self, String> {
        if mapping.is_empty() {
            return Err(NO_DEVICE.into());
        }
        let api = Api::load()?;
        // libei owns the FD after setup, including on error. The context is
        // private to this worker and is released after all its devices.
        unsafe {
            let context = (api.ei_new_sender)(ptr::null_mut());
            if context.is_null() {
                return Err(NO_DEVICE.into());
            }
            (api.ei_configure_name)(context, b"MeetDesk\0".as_ptr().cast());
            if (api.ei_setup_backend_fd)(context, fd.into_raw_fd()) != 0 {
                (api.ei_unref)(context);
                return Err("无法连接副屏输入服务".into());
            }
            Ok(Self {
                api,
                context,
                mapping,
                target: None,
                sequence: 0,
            })
        }
    }

    pub(super) fn ready(&self) -> bool {
        self.target.is_some()
    }

    pub(super) fn dragging(&self) -> bool {
        self.target.as_ref().is_some_and(|t| t.down)
    }

    pub(super) fn region(&self) -> Option<Rect> {
        let target = self.target.as_ref()?;
        let api = &self.api;
        // The device reference and its matched region are owned by this
        // worker until poll() processes DEVICE_PAUSED or DEVICE_REMOVED.
        unsafe {
            let r = (api.ei_device_get_region)(target.device, target.region);
            if r.is_null() {
                return None;
            }
            Some(Rect {
                x: (api.ei_region_get_x)(r).try_into().ok()?,
                y: (api.ei_region_get_y)(r).try_into().ok()?,
                width: (api.ei_region_get_width)(r).try_into().ok()?,
                height: (api.ei_region_get_height)(r).try_into().ok()?,
            })
        }
    }

    pub(super) fn poll(&mut self) -> Result<(), String> {
        // Every event, including unknown ones and failures, owns one ref.
        unsafe {
            (self.api.ei_dispatch)(self.context);
            loop {
                let event = (self.api.ei_get_event)(self.context);
                if event.is_null() {
                    return Ok(());
                }
                let result = self.handle(event);
                (self.api.ei_event_unref)(event);
                result?;
            }
        }
    }

    // The caller keeps the event alive for the duration of this call.
    unsafe fn handle(&mut self, event: *mut Event) -> Result<(), String> {
        let api = &self.api;
        match (api.ei_event_get_type)(event) {
            DISCONNECT => return Err("副屏输入服务已断开".into()),
            SEAT_ADDED => {
                let seat = (api.ei_event_get_seat)(event);
                if !seat.is_null() {
                    (api.ei_seat_bind_capabilities)(
                        seat,
                        POINTER_ABSOLUTE,
                        BUTTON,
                        ptr::null::<c_void>(),
                    );
                }
            }
            DEVICE_PAUSED | DEVICE_REMOVED => {
                let device = (api.ei_event_get_device)(event);
                if self.target.as_ref().is_some_and(|t| t.device == device) {
                    // Paused and removed devices no longer accept events.
                    self.target = None;
                    (api.ei_device_unref)(device);
                }
            }
            DEVICE_RESUMED => {
                let device = (api.ei_event_get_device)(event);
                if device.is_null()
                    || !(api.ei_device_has_capability)(device, POINTER_ABSOLUTE)
                    || !(api.ei_device_has_capability)(device, BUTTON)
                {
                    return Ok(());
                }
                let mut matched = None;
                for index in 0.. {
                    let region = (api.ei_device_get_region)(device, index);
                    if region.is_null() {
                        break;
                    }
                    let id = (api.ei_region_get_mapping_id)(region);
                    if !id.is_null() && CStr::from_ptr(id).to_bytes() == self.mapping.as_bytes() {
                        if matched.is_some()
                            || self.target.is_some()
                            || (api.ei_region_get_width)(region) == 0
                            || (api.ei_region_get_height)(region) == 0
                        {
                            return Err(NO_DEVICE.into());
                        }
                        matched = Some(index);
                    }
                }
                if let Some(region) = matched {
                    self.sequence = self.sequence.wrapping_add(1);
                    let device = (api.ei_device_ref)(device);
                    (api.ei_device_start_emulating)(device, self.sequence);
                    self.target = Some(Target {
                        device,
                        region,
                        down: false,
                    });
                }
            }
            _ => {}
        }
        Ok(())
    }

    pub(super) fn pointer(
        &mut self,
        mask: i32,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
    ) -> Result<(), String> {
        let t = self.target.as_mut().ok_or(NO_DEVICE)?;
        match mask {
            9 if t.down => return Ok(()),
            10 if !t.down => return Ok(()),
            0 | 9 | 10 => {}
            _ => return Err(NO_DEVICE.into()),
        }
        // Region indices are stable for the life of the retained device.
        // Verify the resulting logical point belongs to that same region.
        let api = &self.api;
        unsafe {
            let region = (api.ei_device_get_region)(t.device, t.region);
            if region.is_null() {
                return Err(NO_DEVICE.into());
            }
            let x = coordinate(
                x,
                width,
                (api.ei_region_get_x)(region),
                (api.ei_region_get_width)(region),
            )?;
            let y = coordinate(
                y,
                height,
                (api.ei_region_get_y)(region),
                (api.ei_region_get_height)(region),
            )?;
            if (api.ei_device_get_region_at)(t.device, x, y) != region {
                return Err(NO_DEVICE.into());
            }
            (api.ei_device_pointer_motion_absolute)(t.device, x, y);
            if mask != 0 {
                t.down = mask == 9;
                (api.ei_device_button_button)(t.device, BTN_LEFT, t.down);
            }
            (api.ei_device_frame)(t.device, (api.ei_now)(self.context));
        }
        Ok(())
    }
}

fn coordinate(value: i32, pixels: i32, origin: u32, units: u32) -> Result<f64, String> {
    if !(0..pixels).contains(&value) || units == 0 {
        return Err(NO_DEVICE.into());
    }
    Ok(origin as f64 + value as f64 * units as f64 / pixels as f64)
}

impl Drop for Input {
    fn drop(&mut self) {
        let api = &self.api;
        unsafe {
            if let Some(t) = self.target.take() {
                if t.down {
                    (api.ei_device_button_button)(t.device, BTN_LEFT, false);
                    (api.ei_device_frame)(t.device, (api.ei_now)(self.context));
                }
                (api.ei_device_stop_emulating)(t.device);
                (api.ei_device_unref)(t.device);
            }
            (api.ei_unref)(self.context);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn absolute_position_is_local_to_scaled_region() {
        assert_eq!(coordinate(0, 1920, 1440, 1280).unwrap(), 1440.);
        assert_eq!(coordinate(960, 1920, 1440, 1280).unwrap(), 2080.);
        assert!(coordinate(1919, 1920, 1440, 1280).unwrap() < 2720.);
        assert!(coordinate(1920, 1920, 1440, 1280).is_err());
        assert!(coordinate(-1, 1920, 1440, 1280).is_err());
        assert!(coordinate(0, 0, 1440, 1280).is_err());
    }
}
