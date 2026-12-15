//! Build 67: thumbnails for This PC like the iPhone app's.
//!
//! - 3D files (STL, OBJ, 3MF, STEP, IGES, small OpenSCAD files): drawn here, from the same view and
//!   light as the iPhone's `Model3DThumbnail` (turned 35°, tilted 25°, shaded, on light grey).
//! - PDF files: the first page, drawn by Windows (`Windows.Data.Pdf`).
//! - Everything else: the thumbnail File Explorer shows (`thumbs::thumbnail_jpeg`).
//!
//! 3D and PDF thumbnails are kept beside config.json in `thumbs`, keyed by the file's path, size,
//! date and the size asked for, so each is drawn once.

use std::collections::hash_map::DefaultHasher;
use std::fs;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use crate::model3d::{self, Mesh};
use crate::thumbs::{self, ThumbError};

const JPEG_QUALITY: u8 = 86;
/// Thumbnails kept at most; the oldest go first.
const CACHE_FILES: usize = 3000;
const NO_COLOR: u32 = 0xFFFF_FFFF;

fn ext_of(path: &Path) -> String {
    path.extension().map(|e| e.to_string_lossy().to_ascii_lowercase()).unwrap_or_default()
}

/// A JPEG thumbnail of `path` that fits in `px` × `px`.
pub fn thumbnail(path: &Path, px: u32) -> Result<Vec<u8>, ThumbError> {
    let ext = ext_of(path);
    if model3d::kind_of(path).is_some() {
        return cached(path, px, "3d", || {
            // A missing 3D reader or a slow file may work next time, so those aren't remembered.
            let (mesh, z_up) = model3d::read_for_thumbnail(path).map_err(|e| {
                if e.contains("nx-cad") || e.contains("too long") { ThumbError::Unsupported } else { ThumbError::Failed(e) }
            })?;
            let rgb = render(&mesh, z_up, px).ok_or(ThumbError::NoThumbnail)?;
            Ok(thumbs::encode_jpeg(&rgb, px, px, JPEG_QUALITY))
        });
    }
    if ext == "pdf" {
        let page = cached(path, px, "pdf", || pdf_first_page(path, px));
        if page.is_ok() {
            return page;
        }
    }
    thumbs::thumbnail_jpeg(path, px)
}

/* ---------- cache ---------- */

fn cache_dir() -> PathBuf {
    crate::config::AppConfig::default_config_path().with_file_name("thumbs")
}

fn cache_key(path: &Path, px: u32, kind: &str) -> Option<String> {
    let meta = fs::metadata(path).ok()?;
    let mtime = meta.modified().ok()?.duration_since(UNIX_EPOCH).ok()?.as_nanos();
    let mut h = DefaultHasher::new();
    path.to_string_lossy().to_lowercase().hash(&mut h);
    meta.len().hash(&mut h);
    mtime.hash(&mut h);
    px.hash(&mut h);
    kind.hash(&mut h);
    // Bump when the drawing changes, so old pictures aren't shown.
    1u8.hash(&mut h);
    Some(format!("{:016x}", h.finish()))
}

/// Answers from the cache, or draws with `make` and keeps the result. A file that has no
/// thumbnail is remembered too (an empty `.none` file), so it isn't read again on every scroll.
fn cached(path: &Path, px: u32, kind: &str, make: impl FnOnce() -> Result<Vec<u8>, ThumbError>) -> Result<Vec<u8>, ThumbError> {
    let Some(key) = cache_key(path, px, kind) else {
        return make();
    };
    let dir = cache_dir();
    let jpg = dir.join(format!("{key}.jpg"));
    let none = dir.join(format!("{key}.none"));
    if let Ok(data) = fs::read(&jpg) {
        if !data.is_empty() {
            return Ok(data);
        }
    }
    if none.exists() {
        return Err(ThumbError::NoThumbnail);
    }
    let made = make();
    let _ = fs::create_dir_all(&dir);
    match &made {
        Ok(data) => {
            let tmp = dir.join(format!("{key}.part"));
            if fs::write(&tmp, data).is_ok() {
                let _ = fs::rename(&tmp, &jpg);
            }
        }
        Err(ThumbError::Unsupported) => {}
        Err(_) => {
            let _ = fs::write(&none, b"");
        }
    }
    tidy(&dir);
    made
}

/// Keeps the cache under `CACHE_FILES` files, now and then.
fn tidy(dir: &Path) {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static CALLS: AtomicUsize = AtomicUsize::new(0);
    if CALLS.fetch_add(1, Ordering::Relaxed) % 200 != 0 {
        return;
    }
    let Ok(rd) = fs::read_dir(dir) else { return };
    let mut files: Vec<(std::time::SystemTime, PathBuf)> = rd
        .flatten()
        .filter_map(|e| Some((e.metadata().ok()?.modified().ok()?, e.path())))
        .collect();
    if files.len() <= CACHE_FILES {
        return;
    }
    files.sort();
    let extra = files.len() - CACHE_FILES;
    for (_, p) in files.into_iter().take(extra) {
        let _ = fs::remove_file(p);
    }
}

/* ---------- 3D ---------- */

/// Draws the model as the iPhone does, in an RGB square of `side` pixels, or `None` when there's
/// nothing to draw. Drawn at twice the size with a depth buffer, then halved, for smooth edges.
pub fn render(mesh: &Mesh, z_up: bool, side: u32) -> Option<Vec<u8>> {
    let side = side.max(8) as usize;
    let big = side * 2;
    let tris = &mesh.tris;
    let total = tris.len() / 9;
    if total == 0 {
        return None;
    }
    // Same view and light as the iPhone's thumbnails.
    let (yaw, pitch) = (0.610_865_f32, 0.436_332_f32);
    let (cy, sy, cp, sp) = (yaw.cos(), yaw.sin(), pitch.cos(), pitch.sin());
    let (lx, ly, lz) = (0.45_f32, 0.70_f32, 0.55_f32);
    let ll = (lx * lx + ly * ly + lz * lz).sqrt();
    let (dlx, dly, dlz) = (lx / ll, ly / ll, lz / ll);
    let view = |o: usize| -> (f32, f32, f32) {
        let (px, py, pz) = (tris[o], tris[o + 1], tris[o + 2]);
        let x = px;
        let y = if z_up { pz } else { py };
        let z = if z_up { -py } else { pz };
        let rx = x * cy + z * sy;
        let rz = -x * sy + z * cy;
        (rx, y * cp - rz * sp, y * sp + rz * cp)
    };

    // Very large models: every n-th triangle, as the iPhone does.
    let stride = (total / 3_000_000).max(1);
    let (mut min_x, mut max_x, mut min_y, mut max_y) = (f32::INFINITY, f32::NEG_INFINITY, f32::INFINITY, f32::NEG_INFINITY);
    for t in (0..total).step_by(stride) {
        for k in 0..3 {
            let (x, y, _) = view(t * 9 + k * 3);
            if x.is_finite() && y.is_finite() {
                min_x = min_x.min(x);
                max_x = max_x.max(x);
                min_y = min_y.min(y);
                max_y = max_y.max(y);
            }
        }
    }
    if !(min_x < max_x || min_y < max_y) {
        return None;
    }
    let pad = big as f32 * 0.10;
    let span = (max_x - min_x).max(max_y - min_y).max(1e-6);
    let scale = (big as f32 - pad * 2.0) / span;
    let (mx, my, mid) = ((min_x + max_x) / 2.0, (min_y + max_y) / 2.0, big as f32 / 2.0);

    // Colours by triangle, from the file's groups (3MF colours), else the iPhone's teal.
    let mut group_end: Vec<(usize, (f32, f32, f32))> = Vec::new();
    for g in &mesh.groups {
        let c = if g.color == NO_COLOR {
            (0.20, 0.58, 0.72)
        } else {
            (((g.color >> 16) & 255) as f32 / 255.0, ((g.color >> 8) & 255) as f32 / 255.0, (g.color & 255) as f32 / 255.0)
        };
        group_end.push(((g.start + g.count) / 9, c));
    }

    let bg = [242u8, 242, 242];
    let mut rgb = vec![0f32; big * big * 3];
    for px in rgb.chunks_mut(3) {
        px[0] = bg[0] as f32;
        px[1] = bg[1] as f32;
        px[2] = bg[2] as f32;
    }
    let mut depth = vec![f32::NEG_INFINITY; big * big];
    let mut gi = 0;
    for t in (0..total).step_by(stride) {
        while gi < group_end.len() && t >= group_end[gi].0 {
            gi += 1;
        }
        let base = group_end.get(gi).map(|g| g.1).unwrap_or((0.20, 0.58, 0.72));
        let a = view(t * 9);
        let b = view(t * 9 + 3);
        let c = view(t * 9 + 6);
        if ![a.0, a.1, a.2, b.0, b.1, b.2, c.0, c.1, c.2].iter().all(|v| v.is_finite()) {
            continue;
        }
        let (ux, uy, uz) = (b.0 - a.0, b.1 - a.1, b.2 - a.2);
        let (vx, vy, vz) = (c.0 - a.0, c.1 - a.1, c.2 - a.2);
        let (nx, ny, nz) = (uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx);
        let nl = (nx * nx + ny * ny + nz * nz).sqrt();
        let dot = if nl > 1e-12 { ((nx * dlx + ny * dly + nz * dlz) / nl).abs() } else { 0.5 };
        let shade = 0.34 + 0.66 * dot;
        let col = [base.0 * shade * 255.0, base.1 * shade * 255.0, base.2 * shade * 255.0];
        let to = |p: (f32, f32, f32)| (mid + (p.0 - mx) * scale, mid - (p.1 - my) * scale, p.2);
        fill(to(a), to(b), to(c), col, big, &mut rgb, &mut depth);
    }

    // Halve: each output pixel is the mean of four.
    let mut out = vec![0u8; side * side * 3];
    for y in 0..side {
        for x in 0..side {
            for ch in 0..3 {
                let s = rgb[((2 * y) * big + 2 * x) * 3 + ch]
                    + rgb[((2 * y) * big + 2 * x + 1) * 3 + ch]
                    + rgb[((2 * y + 1) * big + 2 * x) * 3 + ch]
                    + rgb[((2 * y + 1) * big + 2 * x + 1) * 3 + ch];
                out[(y * side + x) * 3 + ch] = (s / 4.0).round().clamp(0.0, 255.0) as u8;
            }
        }
    }
    Some(out)
}

/// Fills one triangle where it is nearer than what's drawn (larger depth is nearer).
fn fill(a: (f32, f32, f32), b: (f32, f32, f32), c: (f32, f32, f32), col: [f32; 3], n: usize, rgb: &mut [f32], depth: &mut [f32]) {
    let area = (b.0 - a.0) * (c.1 - a.1) - (b.1 - a.1) * (c.0 - a.0);
    if area.abs() < 1e-9 {
        return;
    }
    let x0 = a.0.min(b.0).min(c.0).floor().max(0.0) as i64;
    let x1 = a.0.max(b.0).max(c.0).ceil().min(n as f32 - 1.0) as i64;
    let y0 = a.1.min(b.1).min(c.1).floor().max(0.0) as i64;
    let y1 = a.1.max(b.1).max(c.1).ceil().min(n as f32 - 1.0) as i64;
    if x0 > x1 || y0 > y1 {
        return;
    }
    for y in y0..=y1 {
        let py = y as f32 + 0.5;
        for x in x0..=x1 {
            let px = x as f32 + 0.5;
            let w0 = ((b.0 - px) * (c.1 - py) - (b.1 - py) * (c.0 - px)) / area;
            let w1 = ((c.0 - px) * (a.1 - py) - (c.1 - py) * (a.0 - px)) / area;
            let w2 = 1.0 - w0 - w1;
            if w0 < -1e-4 || w1 < -1e-4 || w2 < -1e-4 {
                continue;
            }
            let z = w0 * a.2 + w1 * b.2 + w2 * c.2;
            let i = y as usize * n + x as usize;
            if z > depth[i] {
                depth[i] = z;
                rgb[i * 3] = col[0];
                rgb[i * 3 + 1] = col[1];
                rgb[i * 3 + 2] = col[2];
            }
        }
    }
}

/* ---------- PDF ---------- */

#[cfg(not(windows))]
fn pdf_first_page(_path: &Path, _px: u32) -> Result<Vec<u8>, ThumbError> {
    Err(ThumbError::Unsupported)
}

/// The first page of a PDF, drawn by Windows on white and fitted in `px` × `px`.
#[cfg(windows)]
fn pdf_first_page(path: &Path, px: u32) -> Result<Vec<u8>, ThumbError> {
    use windows::core::HSTRING;
    use windows::Data::Pdf::{PdfDocument, PdfPageRenderOptions};
    use windows::Graphics::Imaging::{
        BitmapAlphaMode, BitmapDecoder, BitmapPixelFormat, BitmapTransform, ColorManagementMode, ExifOrientationMode,
    };
    use windows::Storage::StorageFile;
    use windows::Storage::Streams::InMemoryRandomAccessStream;
    use windows::Win32::System::WinRT::{RoInitialize, RO_INIT_MULTITHREADED};

    let bad = |e: windows::core::Error| ThumbError::Failed(format!("Windows couldn't draw this PDF: {}", e.message()));
    unsafe {
        let _ = RoInitialize(RO_INIT_MULTITHREADED);
    }
    let file = StorageFile::GetFileFromPathAsync(&HSTRING::from(path.as_os_str())).and_then(|op| op.get()).map_err(bad)?;
    let doc = PdfDocument::LoadFromFileAsync(&file).and_then(|op| op.get()).map_err(bad)?;
    if doc.PageCount().map_err(bad)? == 0 {
        return Err(ThumbError::NoThumbnail);
    }
    let page = doc.GetPage(0).map_err(bad)?;
    let size = page.Size().map_err(bad)?;
    let (pw, ph) = (size.Width.max(1.0) as f64, size.Height.max(1.0) as f64);
    let fit = px as f64 / pw.max(ph);
    let (w, h) = (((pw * fit).round() as u32).max(1), ((ph * fit).round() as u32).max(1));
    let opts = PdfPageRenderOptions::new().map_err(bad)?;
    opts.SetDestinationWidth(w).map_err(bad)?;
    opts.SetDestinationHeight(h).map_err(bad)?;
    let stream = InMemoryRandomAccessStream::new().map_err(bad)?;
    page.RenderWithOptionsToStreamAsync(&stream, &opts).and_then(|op| op.get()).map_err(bad)?;
    stream.Seek(0).map_err(bad)?;
    let decoder = BitmapDecoder::CreateAsync(&stream).and_then(|op| op.get()).map_err(bad)?;
    let (dw, dh) = (decoder.PixelWidth().map_err(bad)?, decoder.PixelHeight().map_err(bad)?);
    let pixels = decoder
        .GetPixelDataTransformedAsync(
            BitmapPixelFormat::Rgba8,
            BitmapAlphaMode::Straight,
            &BitmapTransform::new().map_err(bad)?,
            ExifOrientationMode::IgnoreExifOrientation,
            ColorManagementMode::DoNotColorManage,
        )
        .and_then(|op| op.get())
        .map_err(bad)?;
    let rgba = pixels.DetachPixelData().map_err(bad)?;
    if rgba.len() < (dw * dh * 4) as usize {
        return Err(ThumbError::NoThumbnail);
    }
    // On white, where the page is see-through.
    let mut rgb = Vec::with_capacity((dw * dh * 3) as usize);
    for p in rgba.chunks_exact(4).take((dw * dh) as usize) {
        let a = p[3] as u32;
        for ch in 0..3 {
            rgb.push(((p[ch] as u32 * a + 255 * (255 - a)) / 255) as u8);
        }
    }
    Ok(thumbs::encode_jpeg(&rgb, dw, dh, JPEG_QUALITY))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cube() -> Mesh {
        // A unit cube as 12 triangles.
        let v = |x: f32, y: f32, z: f32| [x, y, z];
        let q = [
            [v(0., 0., 0.), v(1., 0., 0.), v(1., 1., 0.), v(0., 1., 0.)],
            [v(0., 0., 1.), v(1., 0., 1.), v(1., 1., 1.), v(0., 1., 1.)],
            [v(0., 0., 0.), v(1., 0., 0.), v(1., 0., 1.), v(0., 0., 1.)],
            [v(0., 1., 0.), v(1., 1., 0.), v(1., 1., 1.), v(0., 1., 1.)],
            [v(0., 0., 0.), v(0., 1., 0.), v(0., 1., 1.), v(0., 0., 1.)],
            [v(1., 0., 0.), v(1., 1., 0.), v(1., 1., 1.), v(1., 0., 1.)],
        ];
        let mut tris = Vec::new();
        for f in q {
            for t in [[0, 1, 2], [0, 2, 3]] {
                for i in t {
                    tris.extend_from_slice(&f[i]);
                }
            }
        }
        Mesh { tris, ..Default::default() }
    }

    #[test]
    fn draws_a_cube_in_the_middle_on_grey() {
        let rgb = render(&cube(), true, 64).expect("a picture");
        assert_eq!(rgb.len(), 64 * 64 * 3);
        let at = |x: usize, y: usize| &rgb[(y * 64 + x) * 3..(y * 64 + x) * 3 + 3];
        assert_eq!(at(1, 1), &[242, 242, 242], "the corner is the background");
        let c = at(32, 32);
        assert!(c[2] > c[0], "the middle is the model's teal, got {c:?}");
        // At least three shades: the cube shows three faces.
        let mut shades: Vec<[u8; 3]> = rgb.chunks(3).map(|p| [p[0], p[1], p[2]]).filter(|p| p != &[242, 242, 242]).collect();
        shades.sort();
        shades.dedup();
        assert!(shades.len() >= 3);
    }

    #[test]
    fn nothing_to_draw_gives_none() {
        assert!(render(&Mesh::default(), true, 32).is_none());
    }
}
