//! The microphone for ears: WASAPI shared mode, asking Windows for 16 kHz mono float directly (its own resampler
//! converts). The capture loop is adapted from Larynx for Windows (windows/src/win/audio.rs, MIT, same author).
//!
//! Like ears.swift: when another microphone becomes the default (a headset plugged in, Bluetooth connecting), the
//! open piece is closed and listening starts again on the new one, with a "ready" line marked "restarted"; if it
//! will not start, an "error" line says so, so the pill never says Listening while nothing is heard.

use crate::ears::{say, watch_stdin, Ears};
use serde_json::json;
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use windows::Win32::Devices::FunctionDiscovery::PKEY_Device_FriendlyName;
use windows::Win32::Media::Audio::*;
use windows::Win32::System::Com::StructuredStorage::PropVariantToStringAlloc;
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_ALL, COINIT_MULTITHREADED, STGM_READ};

const RATE: u32 = 16_000;

fn default_id(devices: &IMMDeviceEnumerator) -> Option<String> {
    unsafe {
        let id = devices.GetDefaultAudioEndpoint(eCapture, eConsole).ok()?.GetId().ok()?;
        let s = id.to_string().ok();
        CoTaskMemFree(Some(id.0 as *const _));
        s
    }
}

fn friendly_name(device: &IMMDevice) -> String {
    unsafe {
        let Ok(store) = device.OpenPropertyStore(STGM_READ) else { return "?".into() };
        let Ok(v) = store.GetValue(&PKEY_Device_FriendlyName) else { return "?".into() };
        match PropVariantToStringAlloc(&v) {
            Ok(p) => {
                let s = p.to_string().unwrap_or_else(|_| "?".into());
                CoTaskMemFree(Some(p.0 as *const _));
                s
            }
            Err(_) => "?".into(),
        }
    }
}

/// Why the microphone would not open, in words a person can act on.
fn explain(e: &windows::core::Error) -> String {
    // E_ACCESSDENIED: Settings > Privacy & security > Microphone is off for desktop apps.
    if e.code().0 as u32 == 0x8007_0005 {
        "Windows is not letting apps use the microphone (Settings > Privacy & security > Microphone: turn on \"Let desktop apps access your microphone\")".into()
    } else {
        format!("the microphone would not start: {}", e.message())
    }
}

struct Open {
    client: IAudioClient,
    cap: IAudioCaptureClient,
    name: String,
    id: Option<String>,
}

fn open(devices: &IMMDeviceEnumerator) -> Result<Open, String> {
    unsafe {
        let device = devices.GetDefaultAudioEndpoint(eCapture, eConsole).map_err(|_| "no microphone is connected".to_string())?;
        let client: IAudioClient = device.Activate(CLSCTX_ALL, None).map_err(|e| explain(&e))?;
        let format = WAVEFORMATEX { wFormatTag: 3, nChannels: 1, nSamplesPerSec: RATE, nAvgBytesPerSec: RATE * 4, nBlockAlign: 4,
                                    wBitsPerSample: 32, cbSize: 0 };
        client
            .Initialize(AUDCLNT_SHAREMODE_SHARED, AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                        1_000_000, 0, &format, None)
            .map_err(|e| explain(&e))?;
        let cap: IAudioCaptureClient = client.GetService().map_err(|e| explain(&e))?;
        client.Start().map_err(|e| explain(&e))?;
        Ok(Open { client, cap, name: friendly_name(&device), id: default_id(devices) })
    }
}

/// Reads what has arrived; Err when the device went away.
fn pump(o: &Open, ears: &Arc<Mutex<Ears>>) -> Result<(), String> {
    unsafe {
        loop {
            let n = o.cap.GetNextPacketSize().map_err(|e| e.message())?;
            if n == 0 {
                return Ok(());
            }
            let mut data: *mut u8 = std::ptr::null_mut();
            let (mut frames, mut flags) = (0u32, 0u32);
            o.cap.GetBuffer(&mut data, &mut frames, &mut flags, None, None).map_err(|e| e.message())?;
            let samples: Vec<f32> = if flags & (AUDCLNT_BUFFERFLAGS_SILENT.0 as u32) != 0 || data.is_null() {
                vec![0.0; frames as usize]
            } else {
                std::slice::from_raw_parts(data as *const f32, frames as usize).to_vec()
            };
            o.cap.ReleaseBuffer(frames).map_err(|e| e.message())?;
            ears.lock().unwrap().take(&samples);
        }
    }
}

/// Whether the microphone opens: Ok(its name) or Err(why, in words). Never prompts.
pub fn check() -> Result<String, String> {
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let devices: IMMDeviceEnumerator = CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).map_err(|e| e.message().to_string())?;
        let o = open(&devices).map_err(|e| e.to_string())?;
        let _ = o.client.Stop();
        Ok(o.name)
    }
}

/// `ears --status`: never prompts (Windows has no prompt for desktop apps); says whether the microphone opens.
pub fn status() -> i32 {
    match check() {
        Ok(name) => println!("authorized {name}"),
        Err(why) => println!("denied {why}"),
    }
    0
}

pub fn run_live(args: &[String], out_dir: &Path) -> i32 {
    if args.iter().any(|a| a == "--status") {
        return status();
    }
    let rules = crate::ears::rules_from(args);
    let pause = rules.pause_ms;
    let ears = Arc::new(Mutex::new(Ears::new(rules, out_dir)));
    watch_stdin(ears.clone());
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
    }
    let devices: IMMDeviceEnumerator = match unsafe { CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL) } {
        Ok(d) => d,
        Err(e) => {
            say(json!({"event": "error", "message": format!("Windows audio is not available: {}", e.message())}));
            return 4;
        }
    };
    let mut cur = match open(&devices) {
        Ok(o) => o,
        Err(e) => {
            say(json!({"event": "error", "message": e}));
            return 4;
        }
    };
    say(json!({"event": "ready", "source": "microphone", "pauseMs": pause, "device": cur.name}));
    let mut checked = Instant::now();
    loop {
        std::thread::sleep(Duration::from_millis(10));
        let lost = pump(&cur, &ears).is_err();
        let changed = checked.elapsed() > Duration::from_secs(1) && {
            checked = Instant::now();
            default_id(&devices) != cur.id
        };
        if lost || changed {
            // Start again on the new microphone, or say it failed.
            unsafe {
                let _ = cur.client.Stop();
            }
            {
                let mut e = ears.lock().unwrap();
                e.close();
                e.framer.reset();
            }
            let mut last = String::new();
            let mut reopened = None;
            for attempt in 0..5 {
                if attempt > 0 {
                    std::thread::sleep(Duration::from_millis(400)); // a new device can take a moment to settle
                }
                match open(&devices) {
                    Ok(o) => {
                        reopened = Some(o);
                        break;
                    }
                    Err(e) => last = e,
                }
            }
            match reopened {
                Some(o) => {
                    say(json!({"event": "ready", "source": "microphone", "pauseMs": pause, "device": o.name, "restarted": true}));
                    cur = o;
                }
                None => {
                    say(json!({"event": "error", "message": format!("the microphone changed and would not start again: {last}")}));
                    // Keep trying every 2 s, quietly: a headset may come back.
                    loop {
                        std::thread::sleep(Duration::from_secs(2));
                        if let Ok(o) = open(&devices) {
                            say(json!({"event": "ready", "source": "microphone", "pauseMs": pause, "device": o.name, "restarted": true}));
                            cur = o;
                            break;
                        }
                    }
                }
            }
        }
    }
}
