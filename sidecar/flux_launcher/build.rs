//! Draws a stylized **flux capacitor** icon procedurally (three glowing spokes in
//! the classic ⅄ arrangement radiating from a bright core, on a dark navy disc),
//! writes it as a multi-size `.ico`, embeds it as the exe icon on Windows, and
//! also emits a PNG preview. Generating from code keeps the icon reproducible.

use std::path::Path;

fn main() {
    let out = std::env::var("OUT_DIR").unwrap();
    let ico_path = Path::new(&out).join("flux_capacitor.ico");
    let png_path = Path::new(&out).join("flux_capacitor.png");

    // Multi-resolution .ico for the tray + Explorer.
    let mut dir = ico::IconDir::new(ico::ResourceType::Icon);
    for size in [16u32, 20, 24, 32, 48, 64, 128, 256] {
        let rgba = draw(size);
        let image = ico::IconImage::from_rgba_data(size, size, rgba);
        dir.add_entry(ico::IconDirEntry::encode(&image).unwrap());
    }
    dir.write(std::fs::File::create(&ico_path).unwrap())
        .unwrap();

    // A 256×256 PNG preview (so the design can be eyeballed off-Windows).
    write_png(&png_path, 256, &draw(256));

    // Embed as the app icon on Windows (needs a resource compiler; best-effort).
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let mut res = winresource::WindowsResource::new();
        res.set_icon_with_id(ico_path.to_str().unwrap(), "1");
        if let Err(e) = res.compile() {
            println!("cargo:warning=flux_launcher icon embed skipped ({e})");
        }
    }
}

/// Draw the icon at `size`×`size` into an RGBA buffer.
fn draw(size: u32) -> Vec<u8> {
    let s = size as f32;
    let mut buf = vec![0u8; (size * size * 4) as usize];

    // Geometry in normalised coords (−0.5..0.5). Three spokes 120° apart in the
    // classic flux-capacitor ⅄: one down, two up-and-out.
    let center = (0.0f32, 0.0f32);
    let r_spoke = 0.33f32;
    let endpoints: Vec<(f32, f32)> = [90.0f32, 210.0, 330.0]
        .iter()
        .map(|deg| {
            let r = deg.to_radians();
            (r_spoke * r.cos(), r_spoke * r.sin())
        })
        .collect();
    let spoke_w = 0.052f32;
    let center_r = 0.085f32;
    let bulb_r = 0.06f32;
    let disc_r = 0.48f32;

    for y in 0..size {
        for x in 0..size {
            let fx = (x as f32 + 0.5) / s - 0.5;
            let fy = (y as f32 + 0.5) / s - 0.5;
            let dc = (fx * fx + fy * fy).sqrt();

            // Dark navy disc background with a soft edge.
            let disc = 1.0 - ((dc - (disc_r - 0.03)) / 0.03).clamp(0.0, 1.0);
            let (mut r, mut g, mut b) = (0.03f32, 0.07f32, 0.15f32);
            let mut a = disc;

            // Additive electric-cyan glow from spokes, end bulbs and the core.
            let mut glow = 0.0f32;
            for ep in &endpoints {
                glow += neon(dist_to_seg((fx, fy), center, *ep), spoke_w);
                let db = ((fx - ep.0).powi(2) + (fy - ep.1).powi(2)).sqrt();
                glow += neon(db, bulb_r);
            }
            glow += 1.5 * neon(dc, center_r);

            if glow > 0.0 {
                let gg = glow.min(1.7);
                r = (r + 0.18 * gg + (gg - 1.0).max(0.0)).min(1.0);
                g = (g + 0.78 * gg).min(1.0);
                b = (b + 1.0 * gg).min(1.0);
                a = a.max(gg.min(1.0));
            }

            let i = ((y * size + x) * 4) as usize;
            buf[i] = (r * 255.0) as u8;
            buf[i + 1] = (g * 255.0) as u8;
            buf[i + 2] = (b * 255.0) as u8;
            buf[i + 3] = (a * 255.0) as u8;
        }
    }
    buf
}

/// Neon falloff: bright at the centre-line, fading to 0 at width `w` (plus a
/// little halo).
fn neon(d: f32, w: f32) -> f32 {
    let core = (1.0 - (d / w).clamp(0.0, 1.0)).max(0.0);
    (core * core * 1.25).min(1.5)
}

fn dist_to_seg(p: (f32, f32), a: (f32, f32), b: (f32, f32)) -> f32 {
    let (dx, dy) = (b.0 - a.0, b.1 - a.1);
    let l2 = dx * dx + dy * dy;
    if l2 == 0.0 {
        return ((p.0 - a.0).powi(2) + (p.1 - a.1).powi(2)).sqrt();
    }
    let t = (((p.0 - a.0) * dx + (p.1 - a.1) * dy) / l2).clamp(0.0, 1.0);
    let (cx, cy) = (a.0 + t * dx, a.1 + t * dy);
    ((p.0 - cx).powi(2) + (p.1 - cy).powi(2)).sqrt()
}

fn write_png(path: &Path, size: u32, rgba: &[u8]) {
    let file = std::fs::File::create(path).unwrap();
    let mut enc = png::Encoder::new(std::io::BufWriter::new(file), size, size);
    enc.set_color(png::ColorType::Rgba);
    enc.set_depth(png::BitDepth::Eight);
    enc.write_header().unwrap().write_image_data(rgba).unwrap();
}
