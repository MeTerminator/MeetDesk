use super::ffi::*;
use super::Display;
use hbb_common::libc;
use std::{io, ptr, slice};

pub struct Capturer {
    display: Display,
    shmid: i32,
    xcbid: u32,
    buffer: *const u8,

    size: usize,
    previous: Option<usize>,
}

impl Capturer {
    pub fn new(display: Display) -> io::Result<Capturer> {
        // Calculate dimensions.

        let pixel_width = display.pixfmt().bytes_per_pixel();
        let rect = display.rect();
        let stride = (rect.w as usize * pixel_width).next_multiple_of(4);
        let size = stride
            .checked_mul(rect.h as usize)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "XShm frame too large"))?;

        // Alternate the destination of XShmGetImage. The other slot remains valid
        // for duplicate detection without copying the entire desktop each frame.
        let segment_size = size
            .checked_mul(2)
            .filter(|n| *n <= u32::MAX as usize)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "XShm frame too large"))?;
        // Create a shared memory segment.

        let shmid = unsafe {
            libc::shmget(
                libc::IPC_PRIVATE,
                segment_size,
                // Everyone can do anything.
                libc::IPC_CREAT | 0o777,
            )
        };

        if shmid == -1 {
            return Err(io::Error::last_os_error());
        }

        // Attach the segment to a readable address.

        let buffer = unsafe { libc::shmat(shmid, ptr::null(), libc::SHM_RDONLY) } as *mut u8;

        if buffer as isize == -1 {
            return Err(io::Error::last_os_error());
        }

        // Attach the segment to XCB.

        let server = display.server().raw();
        let xcbid = unsafe { xcb_generate_id(server) };
        unsafe {
            xcb_shm_attach(
                server,
                xcbid,
                shmid as u32,
                0, // False, i.e. not read-only.
            );
        }

        let c = Capturer {
            display,
            shmid,
            xcbid,
            buffer,
            size,
            previous: None,
        };
        Ok(c)
    }

    pub fn display(&self) -> &Display {
        &self.display
    }

    fn get_image(&self, offset: usize) -> io::Result<()> {
        let rect = self.display.rect();
        unsafe {
            let request = xcb_shm_get_image_unchecked(
                self.display.server().raw(),
                self.display.root(),
                rect.x,
                rect.y,
                rect.w,
                rect.h,
                !0,
                XCB_IMAGE_FORMAT_Z_PIXMAP,
                self.xcbid,
                offset as u32,
            );
            let response =
                xcb_shm_get_image_reply(self.display.server().raw(), request, ptr::null_mut());
            if response.is_null() {
                return Err(io::Error::new(io::ErrorKind::Other, "XShm capture failed"));
            }
            libc::free(response as *mut _);
            Ok(())
        }
    }

    pub fn frame<'b>(&'b mut self) -> std::io::Result<&'b [u8]> {
        let offset = if self.previous == Some(0) {
            self.size
        } else {
            0
        };
        self.get_image(offset)?;
        let result = unsafe { slice::from_raw_parts(self.buffer.add(offset), self.size) };
        if let Some(previous) = self.previous {
            let old = unsafe { slice::from_raw_parts(self.buffer.add(previous), self.size) };
            if old == result {
                return Err(io::ErrorKind::WouldBlock.into());
            }
        }
        self.previous = Some(offset);
        Ok(result)
    }
}

impl Drop for Capturer {
    fn drop(&mut self) {
        unsafe {
            // Detach segment from XCB.
            xcb_shm_detach(self.display.server().raw(), self.xcbid);
            // Detach segment from our space.
            libc::shmdt(self.buffer as *mut _);
            // Destroy the shared memory segment.
            libc::shmctl(self.shmid, libc::IPC_RMID, ptr::null_mut());
        }
    }
}
