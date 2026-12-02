use super::{win_error, BackendError, Frame, Result};
use ::windows::{
    core::{Interface, RuntimeName, Type, HSTRING},
    Graphics::{
        Capture::*,
        DirectX::{Direct3D11::IDirect3DDevice, DirectXPixelFormat},
    },
    Win32::{
        Foundation::{HMODULE, HWND, RPC_E_CHANGED_MODE},
        Graphics::{
            Direct3D::*,
            Direct3D11::*,
            Dxgi::{Common::*, IDXGIDevice},
        },
        System::WinRT::{
            Direct3D11::*, Graphics::Capture::IGraphicsCaptureItemInterop, RoGetActivationFactory,
            RoInitialize, RoUninitialize, RO_INIT_MULTITHREADED, RO_INIT_SINGLETHREADED,
        },
    },
};
use std::{
    thread,
    time::{Duration, Instant},
};

struct Active {
    pool: Direct3D11CaptureFramePool,
    session: GraphicsCaptureSession,
}
impl Drop for Active {
    fn drop(&mut self) {
        let _ = self.session.Close();
        let _ = self.pool.Close();
    }
}

fn graphics_device() -> Result<(ID3D11Device, ID3D11DeviceContext)> {
    let (mut dev, mut ctx) = (None, None);
    for driver in [D3D_DRIVER_TYPE_HARDWARE, D3D_DRIVER_TYPE_WARP] {
        let create = unsafe {
            D3D11CreateDevice(
                None,
                driver,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut dev),
                None,
                Some(&mut ctx),
            )
        };
        if let (Ok(()), Some(d), Some(c)) = (create, dev.take(), ctx.take()) {
            return Ok((d, c));
        }
    }
    Err(BackendError::Failed(
        "D3D11 capture device unavailable".into(),
    ))
}
const MAX_BYTES: usize = 256 * 1024 * 1024;
fn size_ok(width: i32, height: i32) -> bool {
    width > 0
        && height > 0
        && width <= 16384
        && height <= 16384
        && i64::from(width) * i64::from(height) * 4 <= MAX_BYTES as i64
}

// These factories belong to this backend, not windows-rs's process-global
// static-method caches. Their COM references and the GPU interfaces are released
// before the matching RoUninitialize, including when several backends run in sequence.
struct Apartment;
impl Apartment {
    fn enter() -> Result<Self> {
        unsafe {
            match RoInitialize(RO_INIT_MULTITHREADED) {
                Err(e) if e.code() == RPC_E_CHANGED_MODE => RoInitialize(RO_INIT_SINGLETHREADED),
                other => other,
            }
            .map_err(win_error)?;
        }
        Ok(Self)
    }
}
impl Drop for Apartment {
    fn drop(&mut self) {
        unsafe { RoUninitialize() }
    }
}

pub(super) struct CaptureDevice {
    interop: IGraphicsCaptureItemInterop,
    pools: IDirect3D11CaptureFramePoolStatics2,
    device: IDirect3DDevice,
    dev: ID3D11Device,
    ctx: ID3D11DeviceContext,
    _apartment: Apartment,
}
impl CaptureDevice {
    pub(super) fn open() -> Result<Self> {
        let apartment = Apartment::enter()?;
        let supported: IGraphicsCaptureSessionStatics =
            unsafe { RoGetActivationFactory(&HSTRING::from(GraphicsCaptureSession::NAME)) }
                .map_err(win_error)?;
        let mut value = false;
        unsafe { (supported.vtable().IsSupported)(supported.as_raw(), &mut value) }
            .ok()
            .map_err(win_error)?;
        if !value {
            return Err(BackendError::Unsupported);
        }
        let interop = unsafe { RoGetActivationFactory(&HSTRING::from(GraphicsCaptureItem::NAME)) }
            .map_err(win_error)?;
        let pools =
            unsafe { RoGetActivationFactory(&HSTRING::from(Direct3D11CaptureFramePool::NAME)) }
                .map_err(win_error)?;
        let (dev, ctx) = graphics_device()?;
        let dxgi: IDXGIDevice = dev.cast().map_err(win_error)?;
        let device = unsafe { CreateDirect3D11DeviceFromDXGIDevice(&dxgi) }
            .map_err(win_error)?
            .cast()
            .map_err(win_error)?;
        Ok(Self {
            interop,
            pools,
            device,
            dev,
            ctx,
            _apartment: apartment,
        })
    }
    pub(super) fn frame(&self, hwnd: HWND) -> Result<Frame> {
        let item: GraphicsCaptureItem =
            unsafe { self.interop.CreateForWindow(hwnd) }.map_err(win_error)?;
        let mut size = item.Size().map_err(win_error)?;
        if !size_ok(size.Width, size.Height) {
            return Err(BackendError::Unsupported);
        }
        let format = DirectXPixelFormat::B8G8R8A8UIntNormalized;
        let mut raw = std::ptr::null_mut();
        let pool: Direct3D11CaptureFramePool = unsafe {
            (self.pools.vtable().CreateFreeThreaded)(
                self.pools.as_raw(),
                self.device.as_raw(),
                format,
                2,
                size,
                &mut raw,
            )
            .and_then(|| Type::from_abi(raw))
        }
        .map_err(win_error)?;
        let session = pool.CreateCaptureSession(&item).map_err(win_error)?;
        // Frames contain the selected surface, independently of cursor movement or overlapping windows.
        let _ = session.SetIsCursorCaptureEnabled(false);
        let active = Active { pool, session };
        active.session.StartCapture().map_err(win_error)?;
        let until = Instant::now() + Duration::from_secs(5);
        loop {
            if Instant::now() >= until {
                return Err(BackendError::Failed("WGC window frame timeout".into()));
            }
            let frame = match active.pool.TryGetNextFrame() {
                Ok(f) => f,
                Err(e) if e == ::windows::core::Error::empty() => {
                    thread::sleep(Duration::from_millis(4));
                    continue;
                }
                Err(e) => return Err(win_error(e)),
            };
            let actual = frame.ContentSize().map_err(win_error)?;
            if !size_ok(actual.Width, actual.Height) {
                return Err(BackendError::Unsupported);
            }
            if actual != size {
                drop(frame);
                active
                    .pool
                    .Recreate(&self.device, format, 2, actual)
                    .map_err(win_error)?;
                size = actual;
                continue;
            }
            let access = frame
                .Surface()
                .map_err(win_error)?
                .cast::<IDirect3DDxgiInterfaceAccess>()
                .map_err(win_error)?;
            let texture: ID3D11Texture2D = unsafe { access.GetInterface() }.map_err(win_error)?;
            return read_texture(
                &self.dev,
                &self.ctx,
                &texture,
                actual.Width as u32,
                actual.Height as u32,
            );
        }
    }
}

fn read_texture(
    dev: &ID3D11Device,
    ctx: &ID3D11DeviceContext,
    src: &ID3D11Texture2D,
    width: u32,
    height: u32,
) -> Result<Frame> {
    unsafe {
        let mut desc = D3D11_TEXTURE2D_DESC::default();
        src.GetDesc(&mut desc);
        if desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM || desc.Width < width || desc.Height < height {
            return Err(BackendError::Unsupported);
        }
        desc.Width = width;
        desc.Height = height;
        desc.Usage = D3D11_USAGE_STAGING;
        desc.BindFlags = 0;
        desc.MiscFlags = 0;
        desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
        let mut dst = None;
        dev.CreateTexture2D(&desc, None, Some(&mut dst))
            .map_err(win_error)?;
        let dst = dst.ok_or_else(|| BackendError::Failed("missing readback texture".into()))?;
        let region = D3D11_BOX {
            left: 0,
            top: 0,
            front: 0,
            right: width,
            bottom: height,
            back: 1,
        };
        ctx.CopySubresourceRegion(&dst, 0, 0, 0, 0, src, 0, Some(&region));
        let stride = width * 4;
        let mut bgra = vec![0u8; stride as usize * height as usize];
        let mut map = D3D11_MAPPED_SUBRESOURCE::default();
        ctx.Map(&dst, 0, D3D11_MAP_READ, 0, Some(&mut map))
            .map_err(win_error)?;
        if map.pData.is_null() || map.RowPitch < stride {
            ctx.Unmap(&dst, 0);
            return Err(BackendError::Failed("invalid BGRA row pitch".into()));
        }
        for (y, row) in bgra.chunks_exact_mut(stride as usize).enumerate() {
            let source = map.pData.cast::<u8>().add(y * map.RowPitch as usize);
            row.copy_from_slice(std::slice::from_raw_parts(source, stride as usize));
        }
        ctx.Unmap(&dst, 0);
        Ok(Frame {
            width,
            height,
            stride,
            bgra,
        })
    }
}
