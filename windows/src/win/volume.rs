//! The sound volume of the default output device (the volume step), through the endpoint's own volume control.

use crate::session::Vol;
use windows::Win32::Media::Audio::Endpoints::IAudioEndpointVolume;
use windows::Win32::Media::Audio::{eConsole, eRender, IMMDeviceEnumerator, MMDeviceEnumerator};
use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_ALL};

/// Up and down move it by 12 points, as on the Mac; a level unmutes too. The level afterwards (0..100).
pub fn change(v: Vol) -> Option<u32> {
    unsafe {
        let devices: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).ok()?;
        let out = devices.GetDefaultAudioEndpoint(eRender, eConsole).ok()?;
        let vol: IAudioEndpointVolume = out.Activate(CLSCTX_ALL, None).ok()?;
        let now = vol.GetMasterVolumeLevelScalar().ok()?;
        let none = std::ptr::null();
        match v {
            Vol::Up => {
                vol.SetMasterVolumeLevelScalar((now + 0.12).min(1.0), none).ok()?;
                vol.SetMute(false, none).ok()?;
            }
            Vol::Down => vol.SetMasterVolumeLevelScalar((now - 0.12).max(0.0), none).ok()?,
            Vol::Mute => vol.SetMute(true, none).ok()?,
            Vol::Unmute => vol.SetMute(false, none).ok()?,
            Vol::Set(n) => {
                vol.SetMasterVolumeLevelScalar(n.min(100) as f32 / 100.0, none).ok()?;
                if n > 0 {
                    vol.SetMute(false, none).ok()?;
                }
            }
        }
        Some((vol.GetMasterVolumeLevelScalar().ok()? * 100.0).round() as u32)
    }
}
