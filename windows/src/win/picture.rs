//! A picture of ONE window, as JPEG, at the size the elements were measured in. Nothing else on the screen is
//! captured: the window draws itself into our bitmap (PrintWindow with PW_RENDERFULLCONTENT, which also works for
//! browsers and Store apps), even when other windows cover it.

use windows::core::GUID;
use windows::Win32::Foundation::{HGLOBAL, HWND, RECT};
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::Graphics::Imaging::*;
use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
use windows::Win32::System::Com::StructuredStorage::{CreateStreamOnHGlobal, GetHGlobalFromStream, IPropertyBag2};
use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER, STREAM_SEEK_CUR};
use windows::Win32::System::Memory::{GlobalLock, GlobalUnlock};
use windows::Win32::UI::WindowsAndMessaging::GetWindowRect;

const PW_RENDERFULLCONTENT: PRINT_WINDOW_FLAGS = PRINT_WINDOW_FLAGS(2);

struct Dib {
    dc: HDC,
    bmp: HBITMAP,
    old: HGDIOBJ,
    bits: *mut u8,
    w: i32,
    h: i32,
}

impl Dib {
    fn new(screen: HDC, w: i32, h: i32) -> Option<Dib> {
        unsafe {
            let info = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER { biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32, biWidth: w, biHeight: -h, biPlanes: 1,
                                              biBitCount: 32, biCompression: BI_RGB.0, ..Default::default() },
                ..Default::default()
            };
            let dc = CreateCompatibleDC(Some(screen));
            let mut bits: *mut core::ffi::c_void = std::ptr::null_mut();
            let bmp = CreateDIBSection(Some(dc), &info, DIB_RGB_COLORS, &mut bits, None, 0).ok()?;
            let old = SelectObject(dc, bmp.into());
            Some(Dib { dc, bmp, old, bits: bits as *mut u8, w, h })
        }
    }
}

impl Drop for Dib {
    fn drop(&mut self) {
        unsafe {
            SelectObject(self.dc, self.old);
            let _ = DeleteObject(self.bmp.into());
            let _ = DeleteDC(self.dc);
        }
    }
}

/// The window at `w` x `h` pixels, cropped to `frame` (its visible bounds in screen pixels), as JPEG.
pub fn window_jpeg(hwnd: HWND, frame: RECT, w: u32, h: u32) -> Option<Vec<u8>> {
    unsafe {
        let mut wr = RECT::default();
        GetWindowRect(hwnd, &mut wr).ok()?;
        let (ww, wh) = (wr.right - wr.left, wr.bottom - wr.top);
        if ww <= 0 || wh <= 0 || w == 0 || h == 0 {
            return None;
        }
        let screen = GetDC(None);
        let whole = Dib::new(screen, ww, wh);
        let small = Dib::new(screen, w as i32, h as i32);
        ReleaseDC(None, screen);
        let (whole, small) = (whole?, small?);
        if !PrintWindow(hwnd, whole.dc, PW_RENDERFULLCONTENT).as_bool() {
            return None;
        }
        // The window rectangle includes an invisible resize border on Windows 10 and 11: keep only the visible frame.
        let (fx, fy) = (frame.left - wr.left, frame.top - wr.top);
        let (fw, fh) = (frame.right - frame.left, frame.bottom - frame.top);
        SetStretchBltMode(small.dc, HALFTONE);
        let _ = SetBrushOrgEx(small.dc, 0, 0, None);
        let _ = StretchBlt(small.dc, 0, 0, small.w, small.h, Some(whole.dc), fx, fy, fw, fh, SRCCOPY);
        // BGRA top-down to BGR rows.
        let px = std::slice::from_raw_parts(small.bits, (small.w * small.h * 4) as usize);
        let stride = (w * 3) as usize;
        let mut bgr = vec![0u8; stride * h as usize];
        for (i, p) in px.chunks_exact(4).enumerate() {
            bgr[i * 3..i * 3 + 3].copy_from_slice(&p[..3]);
        }
        encode_jpeg(&bgr, w, h)
    }
}

fn encode_jpeg(bgr: &[u8], w: u32, h: u32) -> Option<Vec<u8>> {
    unsafe {
        let factory: IWICImagingFactory = CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER).ok()?;
        let stream = CreateStreamOnHGlobal(HGLOBAL::default(), true).ok()?;
        let encoder = factory.CreateEncoder(&GUID_ContainerFormatJpeg, std::ptr::null()).ok()?;
        encoder.Initialize(&stream, WICBitmapEncoderNoCache).ok()?;
        let mut frame: Option<IWICBitmapFrameEncode> = None;
        let mut props: Option<IPropertyBag2> = None;
        encoder.CreateNewFrame(&mut frame, &mut props).ok()?;
        let frame = frame?;
        // TODO(windows): VD_JPEG_Q (ImageQuality in the property bag); WIC's default quality is used for now.
        frame.Initialize(props.as_ref()).ok()?;
        frame.SetSize(w, h).ok()?;
        let mut fmt: GUID = GUID_WICPixelFormat24bppBGR;
        frame.SetPixelFormat(&mut fmt).ok()?;
        frame.WritePixels(h, w * 3, bgr).ok()?;
        frame.Commit().ok()?;
        encoder.Commit().ok()?;
        let mut size = 0u64;
        stream.Seek(0, STREAM_SEEK_CUR, Some(&mut size)).ok()?;
        let g = GetHGlobalFromStream(&stream).ok()?;
        let p = GlobalLock(g) as *const u8;
        if p.is_null() {
            return None;
        }
        let out = std::slice::from_raw_parts(p, size as usize).to_vec();
        let _ = GlobalUnlock(g);
        Some(out)
    }
}
