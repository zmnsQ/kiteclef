use super::display::{selected, Output};
use anyhow::{ensure, Context, Result};
use std::time::Duration;
use windows::{
    core::{factory, Interface},
    Graphics::{
        Capture::*,
        DirectX::{Direct3D11::IDirect3DDevice, DirectXPixelFormat},
    },
    Win32::{
        Foundation::HMODULE,
        Graphics::{
            Direct3D::*,
            Direct3D11::*,
            Dxgi::{Common::*, *},
        },
        System::WinRT::{Direct3D11::*, Graphics::Capture::IGraphicsCaptureItemInterop},
    },
};

enum Source {
    Dxgi(IDXGIOutputDuplication),
    Wgc {
        pool: Direct3D11CaptureFramePool,
        session: GraphicsCaptureSession,
        device: IDirect3DDevice,
        size: windows::Graphics::SizeInt32,
        arrived: std::sync::mpsc::Receiver<()>,
        token: i64,
    },
}
pub struct Capture {
    dev: ID3D11Device,
    ctx: ID3D11DeviceContext,
    source: Source,
    staging: Option<(u32, u32, ID3D11Texture2D)>,
    pub rotation: i64,
}
impl Capture {
    pub fn automatic(id: Option<&str>) -> Result<Self> {
        Self::at_rate(id, 60)
    }
    pub fn at_rate(id: Option<&str>, fps: u32) -> Result<Self> {
        match std::env::var("RD_WINDOWS_CAPTURE").as_deref() {
            Ok("wgc") => Self::open(id, true, fps),
            Ok("dxgi") => Self::open(id, false, fps),
            _ => Self::open(id, false, fps).or_else(|_| Self::open(id, true, fps)),
        }
    }
    fn open(id: Option<&str>, wgc: bool, fps: u32) -> Result<Self> {
        super::input::interactive().context("display capture requires the active desktop")?;
        unsafe {
            let Output {
                dxgi,
                monitor,
                info,
            } = selected(id)?;
            let (mut dev, mut ctx) = (None, None);
            let adapter = dxgi
                .as_ref()
                .map(|p| p.0.cast::<IDXGIAdapter>())
                .transpose()?;
            D3D11CreateDevice(
                adapter.as_ref(),
                if adapter.is_some() {
                    D3D_DRIVER_TYPE_UNKNOWN
                } else {
                    D3D_DRIVER_TYPE_HARDWARE
                },
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut dev),
                None,
                Some(&mut ctx),
            )?;
            let dev = dev.context("no D3D device")?;
            let ctx = ctx.context("no D3D context")?;
            let source = if wgc {
                ensure!(GraphicsCaptureSession::IsSupported()?, "WGC unavailable");
                let f: IGraphicsCaptureItemInterop = factory::<GraphicsCaptureItem, _>()?;
                let item: GraphicsCaptureItem = f.CreateForMonitor(monitor)?;
                let device: IDirect3DDevice =
                    CreateDirect3D11DeviceFromDXGIDevice(&dev.cast::<IDXGIDevice>()?)?.cast()?;
                let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(
                    &device,
                    DirectXPixelFormat::B8G8R8A8UIntNormalized,
                    2,
                    item.Size()?,
                )?;
                let session = pool.CreateCaptureSession(&item)?;
                // Older WGC runtimes lack the cadence setting and retain their OS default.
                if fps > 60 {
                    let interval = windows::Foundation::TimeSpan {
                        Duration: 10_000_000 / i64::from(fps),
                    };
                    if let Err(error) = session.SetMinUpdateInterval(interval) {
                        if error.code() != windows::Win32::Foundation::E_NOINTERFACE {
                            return Err(error.into());
                        }
                    }
                }
                let (tx, arrived) = std::sync::mpsc::sync_channel(1);
                let token = pool.FrameArrived(&windows::Foundation::TypedEventHandler::new(
                    move |_, _| {
                        let _ = tx.try_send(());
                        Ok(())
                    },
                ))?;
                session.StartCapture()?;
                Source::Wgc {
                    pool,
                    session,
                    arrived,
                    token,
                    size: item.Size()?,
                    device,
                }
            } else {
                Source::Dxgi(
                    dxgi.context("DXGI output unavailable")?
                        .1
                        .cast::<IDXGIOutput1>()?
                        .DuplicateOutput(&dev)?,
                )
            };
            Ok(Self {
                dev,
                ctx,
                source,
                staging: None,
                rotation: if wgc {
                    0
                } else {
                    info["rotation"].as_i64().unwrap_or(0)
                },
            })
        }
    }
    pub fn frame(&mut self) -> Result<Option<(u32, u32, Vec<u8>)>> {
        self.frame_with_timeout(Duration::from_millis(8))
    }
    pub fn frame_with_timeout(&mut self, timeout: Duration) -> Result<Option<(u32, u32, Vec<u8>)>> {
        unsafe {
            let (texture, acquired, held) = match &mut self.source {
                Source::Dxgi(d) => {
                    let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
                    let mut resource = None;
                    match d.AcquireNextFrame(timeout.as_millis() as u32, &mut info, &mut resource) {
                        Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => return Ok(None),
                        other => other?,
                    }
                    let lease = FrameLease(d.clone());
                    (
                        resource
                            .context("no DXGI resource")?
                            .cast::<ID3D11Texture2D>()?,
                        Some(lease),
                        None,
                    )
                }
                Source::Wgc {
                    pool,
                    device,
                    size,
                    arrived,
                    ..
                } => {
                    if arrived.recv_timeout(timeout).is_err() {
                        return Ok(None);
                    }
                    let frame = match pool.TryGetNextFrame() {
                        Ok(f) => f,
                        Err(e) if e == windows::core::Error::empty() => return Ok(None),
                        Err(e) => return Err(e.into()),
                    };
                    let current = frame.ContentSize()?;
                    if current.Width <= 0 || current.Height <= 0 {
                        return Ok(None);
                    }
                    if current != *size {
                        drop(frame);
                        pool.Recreate(
                            &*device,
                            DirectXPixelFormat::B8G8R8A8UIntNormalized,
                            2,
                            current,
                        )?;
                        *size = current;
                        return Ok(None);
                    }
                    let t = frame
                        .Surface()?
                        .cast::<IDirect3DDxgiInterfaceAccess>()?
                        .GetInterface::<ID3D11Texture2D>()?;
                    (t, None, Some(frame))
                }
            };
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            texture.GetDesc(&mut desc);
            let (w, h) = (desc.Width, desc.Height);
            ensure!(
                w > 0
                    && h > 0
                    && w <= 16384
                    && h <= 16384
                    && desc.Format == DXGI_FORMAT_B8G8R8A8_UNORM,
                "unexpected capture texture"
            );
            if self.staging.as_ref().map(|v| (v.0, v.1)) != Some((w, h)) {
                desc.Usage = D3D11_USAGE_STAGING;
                desc.BindFlags = 0;
                desc.MiscFlags = 0;
                desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
                let mut staging = None;
                self.dev.CreateTexture2D(&desc, None, Some(&mut staging))?;
                self.staging = Some((w, h, staging.unwrap()));
            }
            let dst = &self.staging.as_ref().unwrap().2;
            self.ctx.CopyResource(dst, &texture);
            drop(acquired);
            drop(held);
            let mut map = D3D11_MAPPED_SUBRESOURCE::default();
            self.ctx.Map(dst, 0, D3D11_MAP_READ, 0, Some(&mut map))?;
            let len = w as usize * 4;
            let mut bytes = Vec::with_capacity(len * h as usize);
            for y in 0..h as usize {
                bytes.extend_from_slice(std::slice::from_raw_parts(
                    map.pData.cast::<u8>().add(y * map.RowPitch as usize),
                    len,
                ));
            }
            self.ctx.Unmap(dst, 0);
            Ok(Some((w, h, bytes)))
        }
    }
}
struct FrameLease(IDXGIOutputDuplication);
impl Drop for FrameLease {
    fn drop(&mut self) {
        unsafe {
            let _ = self.0.ReleaseFrame();
        }
    }
}
impl Drop for Capture {
    fn drop(&mut self) {
        if let Source::Wgc {
            pool,
            session,
            token,
            ..
        } = &self.source
        {
            let _ = pool.RemoveFrameArrived(*token);
            let _ = session.Close();
            let _ = pool.Close();
        }
    }
}
