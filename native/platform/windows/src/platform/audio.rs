use anyhow::Result;
use std::{
    io::{self, Write},
    thread,
    time::Duration,
};
use windows::Win32::{
    Media::Audio::{Endpoints::IAudioEndpointVolume, *},
    System::Com::*,
};
fn endpoint(flow: EDataFlow) -> Result<IMMDevice> {
    unsafe {
        let enumerator: IMMDeviceEnumerator =
            CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
        Ok(enumerator.GetDefaultAudioEndpoint(flow, eConsole)?)
    }
}
fn device_id(device: &IMMDevice) -> Result<String> {
    unsafe {
        let id = device.GetId()?;
        let text = id.to_string();
        CoTaskMemFree(Some(id.0.cast()));
        Ok(text?)
    }
}

/// Inspect active WASAPI endpoints without opening a capture stream.
pub fn devices() -> Result<serde_json::Value> {
    unsafe {
        let enumerator: IMMDeviceEnumerator =
            CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL)?;
        let mut devices = Vec::new();
        for (flow, kind) in [(eCapture, "microphone"), (eRender, "playback")] {
            let list = enumerator.EnumAudioEndpoints(flow, DEVICE_STATE_ACTIVE)?;
            let default = enumerator
                .GetDefaultAudioEndpoint(flow, eConsole)
                .ok()
                .and_then(|d| device_id(&d).ok());
            for i in 0..list.GetCount()? {
                let id = device_id(&list.Item(i)?)?;
                devices.push(serde_json::json!({
                    "kind":kind, "id":id, "default":default.as_ref() == Some(&id)
                }));
            }
        }
        Ok(serde_json::json!({"devices":devices}))
    }
}

pub fn capture(microphone: bool) -> Result<()> {
    unsafe {
        let (flow, extra_flags) = if microphone {
            (eCapture, 0)
        } else {
            (eRender, AUDCLNT_STREAMFLAGS_LOOPBACK)
        };
        let client: IAudioClient = endpoint(flow)?.Activate(CLSCTX_ALL, None)?;
        let format = WAVEFORMATEX {
            wFormatTag: 1,
            nChannels: 1,
            nSamplesPerSec: 48000,
            nAvgBytesPerSec: 96000,
            nBlockAlign: 2,
            wBitsPerSample: 16,
            cbSize: 0,
        };
        client.Initialize(
            AUDCLNT_SHAREMODE_SHARED,
            extra_flags
                | AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
                | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
            1_000_000,
            0,
            &format,
            None,
        )?;
        let input: IAudioCaptureClient = client.GetService()?;
        client.Start()?;
        let mut out = io::stdout().lock();
        out.write_all(b"RDA1")?;
        out.flush()?;
        loop {
            if input.GetNextPacketSize()? == 0 {
                thread::sleep(Duration::from_millis(3));
                continue;
            }
            let (mut ptr, mut count, mut flags) = (std::ptr::null_mut::<u8>(), 0, 0);
            input.GetBuffer(&mut ptr, &mut count, &mut flags, None, None)?;
            let len = count as usize * 2;
            let data = if flags & AUDCLNT_BUFFERFLAGS_SILENT.0 as u32 != 0 || ptr.is_null() {
                vec![0; len]
            } else {
                std::slice::from_raw_parts(ptr, len).to_vec()
            };
            input.ReleaseBuffer(count)?;
            out.write_all(&data)?;
            out.flush()?;
        }
    }
}
pub fn mute_available() -> Result<bool> {
    unsafe {
        let volume: IAudioEndpointVolume = endpoint(eRender)?.Activate(CLSCTX_ALL, None)?;
        Ok(volume.GetMute().is_ok())
    }
}
pub fn mute() -> Result<()> {
    unsafe {
        let volume: IAudioEndpointVolume = endpoint(eRender)?.Activate(CLSCTX_ALL, None)?;
        let prior = volume.GetMute()?;
        volume.SetMute(true, std::ptr::null())?;
        let wait = (|| -> std::io::Result<()> {
            writeln!(io::stdout(), "{{\"ready\":true}}")?;
            io::stdin().read_line(&mut String::new())?;
            Ok(())
        })();
        volume.SetMute(prior.as_bool(), std::ptr::null())?;
        wait?;
        Ok(())
    }
}
