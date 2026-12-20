use std::{io::Cursor, path::Path};

use image::{codecs::png::PngDecoder, DynamicImage, ImageDecoder, ImageOutputFormat};

const ICON_SIZE: u32 = 32;
const MAX_ICON_LENGTH: usize = 6144;

pub(super) fn encode(icon: DynamicImage) -> Option<String> {
    let icon = icon.thumbnail(ICON_SIZE, ICON_SIZE).into_rgba8();
    let mut square = image::RgbaImage::new(ICON_SIZE, ICON_SIZE);
    let left = (ICON_SIZE - icon.width()) / 2;
    let top = (ICON_SIZE - icon.height()) / 2;
    image::imageops::overlay(&mut square, &icon, left.into(), top.into());
    let mut png = Cursor::new(Vec::new());
    DynamicImage::ImageRgba8(square)
        .write_to(&mut png, ImageOutputFormat::Png)
        .ok()?;
    let encoded = crate::encode64(png.into_inner());
    (encoded.len() <= MAX_ICON_LENGTH).then_some(encoded)
}

pub(super) fn sanitize_wire_icon(encoded: &str) -> Option<String> {
    if encoded.len() > MAX_ICON_LENGTH {
        return None;
    }
    let png = crate::decode64(encoded).ok()?;
    let decoder = PngDecoder::new(Cursor::new(png)).ok()?;
    let (width, height) = decoder.dimensions();
    if !(1..=ICON_SIZE).contains(&width) || !(1..=ICON_SIZE).contains(&height) {
        return None;
    }
    encode(DynamicImage::from_decoder(decoder).ok()?)
}

#[cfg(target_os = "macos")]
pub(super) struct HostIcons;

#[cfg(target_os = "macos")]
impl HostIcons {
    pub(super) fn new() -> Option<Self> {
        (!crate::meetdesk_session::headless()).then_some(Self)
    }

    pub(super) fn icon(&self, path: &Path, computer: bool) -> Option<String> {
        use cocoa::{
            base::{id, nil},
            foundation::{NSPoint, NSRect, NSSize, NSString},
        };
        use objc::{class, msg_send, rc::autoreleasepool, sel, sel_impl};
        use std::ffi::c_void;

        autoreleasepool(|| unsafe {
            let mut icon: id = nil;
            if computer {
                let name = NSString::alloc(nil).init_str("NSComputer");
                let name: id = msg_send![name, autorelease];
                icon = msg_send![class!(NSImage), imageNamed: name];
            }
            if icon == nil {
                let workspace: id = msg_send![class!(NSWorkspace), sharedWorkspace];
                let name = NSString::alloc(nil).init_str(path.to_str()?);
                let name: id = msg_send![name, autorelease];
                icon = msg_send![workspace, iconForFile: name];
            }
            if icon == nil {
                return None;
            }
            let mut bounds = NSRect::new(
                NSPoint::new(0.0, 0.0),
                NSSize::new(ICON_SIZE as _, ICON_SIZE as _),
            );
            let cg_image: *const c_void =
                msg_send![icon, CGImageForProposedRect: &mut bounds context: nil hints: nil];
            if cg_image.is_null() {
                return None;
            }
            let bitmap: id = msg_send![class!(NSBitmapImageRep), alloc];
            let bitmap: id = msg_send![bitmap, initWithCGImage: cg_image];
            if bitmap == nil {
                return None;
            }
            let bitmap: id = msg_send![bitmap, autorelease];
            let options: id = msg_send![class!(NSDictionary), dictionary];
            let png: id = msg_send![bitmap, representationUsingType: 4usize properties: options];
            if png == nil {
                return None;
            }
            let len: usize = msg_send![png, length];
            let data: *const u8 = msg_send![png, bytes];
            if len == 0 || len > 1024 * 1024 || data.is_null() {
                return None;
            }
            encode(
                image::load_from_memory_with_format(
                    std::slice::from_raw_parts(data, len),
                    image::ImageFormat::Png,
                )
                .ok()?,
            )
        })
    }
}

#[cfg(target_os = "windows")]
pub(super) struct HostIcons;

#[cfg(target_os = "windows")]
impl HostIcons {
    pub(super) fn new() -> Option<Self> {
        use std::ptr::null_mut;
        use winapi::um::{combaseapi::CoInitializeEx, objbase::COINIT_APARTMENTTHREADED};

        if crate::meetdesk_session::headless() {
            return None;
        }
        (unsafe { CoInitializeEx(null_mut(), COINIT_APARTMENTTHREADED) } >= 0).then(|| Self)
    }

    pub(super) fn icon(&self, path: &Path, computer: bool) -> Option<String> {
        use std::{mem::size_of, os::windows::ffi::OsStrExt, ptr::null_mut};

        use winapi::um::{
            combaseapi::CoTaskMemFree,
            shellapi::{SHGetFileInfoW, SHFILEINFOW, SHGFI_ICON, SHGFI_PIDL, SHGFI_SMALLICON},
            shlobj::{SHGetSpecialFolderLocation, CSIDL_DRIVES},
            winuser::DestroyIcon,
        };

        unsafe {
            let mut info: SHFILEINFOW = std::mem::zeroed();
            let flags = SHGFI_ICON | SHGFI_SMALLICON;
            let len = size_of::<SHFILEINFOW>() as u32;
            let result = if computer {
                let mut id = null_mut();
                if SHGetSpecialFolderLocation(null_mut(), CSIDL_DRIVES, &mut id) < 0 || id.is_null()
                {
                    return None;
                }
                let result = SHGetFileInfoW(id.cast(), 0, &mut info, len, flags | SHGFI_PIDL);
                CoTaskMemFree(id.cast());
                result
            } else {
                let path: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
                SHGetFileInfoW(path.as_ptr(), 0, &mut info, len, flags)
            };
            if result == 0 || info.hIcon.is_null() {
                return None;
            }
            let pixels = crate::platform::windows::get_cursor_data(info.hIcon as u64);
            DestroyIcon(info.hIcon);
            let pixels = pixels.ok()?;
            let rgba = image::RgbaImage::from_raw(
                pixels.width as u32,
                pixels.height as u32,
                pixels.colors.to_vec(),
            )?;
            encode(DynamicImage::ImageRgba8(rgba))
        }
    }
}

#[cfg(target_os = "windows")]
impl Drop for HostIcons {
    fn drop(&mut self) {
        unsafe { winapi::um::combaseapi::CoUninitialize() };
    }
}

#[cfg(target_os = "linux")]
pub(super) struct HostIcons(gtk::IconTheme);

#[cfg(target_os = "linux")]
impl HostIcons {
    pub(super) fn new() -> Option<Self> {
        use gtk::{glib::translate::from_glib_full, prelude::IconThemeExt};

        if crate::meetdesk_session::headless() {
            return None;
        }
        // A private theme can resolve files without initializing a GTK display in the host process.
        let theme: Option<gtk::IconTheme> =
            unsafe { from_glib_full(gtk::ffi::gtk_icon_theme_new()) };
        let theme = theme?;
        let settings = gtk::glib::user_config_dir().join("gtk-3.0/settings.ini");
        let name = std::fs::read_to_string(settings).ok().and_then(|settings| {
            settings.lines().find_map(|line| {
                let (key, name) = line.split_once('=')?;
                (key.trim() == "gtk-icon-theme-name").then(|| name.trim().to_owned())
            })
        });
        theme.set_custom_theme(Some(name.as_deref().unwrap_or("Adwaita")));
        Some(Self(theme))
    }

    pub(super) fn icon(&self, path: &Path, computer: bool) -> Option<String> {
        use gtk::{gio, prelude::*};

        let icon = if computer {
            gio::ThemedIcon::new("computer").upcast::<gio::Icon>()
        } else {
            gio::File::for_path(path)
                .query_info(
                    "standard::icon",
                    gio::FileQueryInfoFlags::NONE,
                    gio::Cancellable::NONE,
                )
                .ok()?
                .icon()?
        };
        let png = self
            .0
            .lookup_by_gicon(&icon, ICON_SIZE as i32, gtk::IconLookupFlags::FORCE_SIZE)?
            .load_icon()
            .ok()?
            .save_to_bufferv("png", &[])
            .ok()?;
        encode(image::load_from_memory_with_format(&png, image::ImageFormat::Png).ok()?)
    }
}
