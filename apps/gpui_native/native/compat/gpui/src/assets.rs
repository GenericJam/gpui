use crate::{size, DevicePixels, Pixels, Result, SharedString, Size};
use smallvec::SmallVec;

use image::{Delay, Frame};
use std::{
    borrow::Cow,
    fmt,
    hash::Hash,
    sync::atomic::{AtomicUsize, Ordering::SeqCst},
};

/// A source of assets for this app to use.
pub trait AssetSource: 'static + Send + Sync {
    /// Load the given asset from the source path.
    fn load(&self, path: &str) -> Result<Option<Cow<'static, [u8]>>>;

    /// List the assets at the given path.
    fn list(&self, path: &str) -> Result<Vec<SharedString>>;
}

impl AssetSource for () {
    fn load(&self, _path: &str) -> Result<Option<Cow<'static, [u8]>>> {
        Ok(None)
    }

    fn list(&self, _path: &str) -> Result<Vec<SharedString>> {
        Ok(vec![])
    }
}

/// A unique identifier for the image cache
#[derive(Copy, Clone, Debug, Eq, PartialEq, Ord, PartialOrd, Hash)]
pub struct ImageId(pub usize);

#[derive(PartialEq, Eq, Hash, Clone)]
#[expect(missing_docs)]
pub struct RenderImageParams {
    pub image_id: ImageId,
    pub frame_index: usize,
}

/// A cached and processed image, in BGRA format
pub struct RenderImage {
    /// The ID associated with this image
    pub id: ImageId,
    /// The scale factor of this image on render.
    pub(crate) scale_factor: f32,
    data: SmallVec<[Frame; 1]>,
}

impl PartialEq for RenderImage {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id
    }
}

impl Eq for RenderImage {}

impl RenderImage {
    /// Create a new image from the given data.
    pub fn new(data: impl Into<SmallVec<[Frame; 1]>>) -> Self {
        static NEXT_ID: AtomicUsize = AtomicUsize::new(0);

        Self {
            id: ImageId(NEXT_ID.fetch_add(1, SeqCst)),
            scale_factor: 1.0,
            data: data.into(),
        }
    }

    /// Convert this image into a byte slice.
    pub fn as_bytes(&self, frame_index: usize) -> Option<&[u8]> {
        self.data
            .get(frame_index)
            .map(|frame| frame.buffer().as_raw().as_slice())
    }

    /// Get the size of this image, in pixels.
    pub fn size(&self, frame_index: usize) -> Size<DevicePixels> {
        self.data
            .get(frame_index)
            .map(|frame| {
                let (width, height) = frame.buffer().dimensions();
                size(width.into(), height.into())
            })
            .unwrap_or_default()
    }

    // GPUI-ELIXIR PATCH: atlas edge texels. Linear filtering must clamp at the image's
    // edge, not sample the shared atlas texture's neighbouring texels. The upload is the
    // image with its edge pixels repeated one texel around it; `Window::paint_image`
    // paints only the inner tile, so the display size and UVs are unchanged. Public so
    // `gpui_nif` can unit-test it (`src/atlas_edge_tests.rs`).
    /// The frame's size and RGBA bytes as uploaded to the sprite atlas: the image with
    /// its edge pixels repeated one texel around it. `None` for a missing or empty frame.
    pub fn atlas_data(&self, frame_index: usize) -> Option<(Size<DevicePixels>, Vec<u8>)> {
        let frame = self.data.get(frame_index)?.buffer();
        let width = frame.width() as usize;
        let height = frame.height() as usize;
        if width == 0 || height == 0 {
            return None;
        }
        // An image at the texture limit already spans the atlas edge, where the sampler
        // clamps; it gets only the room that is left for its repeated edge.
        const TEXTURE_LIMIT: usize = 16_384;
        let atlas_width = width + TEXTURE_LIMIT.saturating_sub(width).min(2);
        let atlas_height = height + TEXTURE_LIMIT.saturating_sub(height).min(2);
        let left = (atlas_width - width) / 2;
        let top = (atlas_height - height) / 2;
        let stride = atlas_width * 4;
        let mut padded = vec![0; stride * atlas_height];
        for row in 0..atlas_height {
            let source_row = row.saturating_sub(top).min(height - 1);
            let source = &frame.as_raw()[source_row * width * 4..(source_row + 1) * width * 4];
            let target = &mut padded[row * stride..(row + 1) * stride];
            let start = left * 4;
            target[start..start + source.len()].copy_from_slice(source);
            if left > 0 {
                target[..4].copy_from_slice(&source[..4]);
            }
            if atlas_width > left + width {
                target[stride - 4..].copy_from_slice(&source[source.len() - 4..]);
            }
        }
        Some((
            size(
                DevicePixels(atlas_width as i32),
                DevicePixels(atlas_height as i32),
            ),
            padded,
        ))
    }

    /// Get the size of this image, in pixels for display, adjusted for the scale factor.
    pub(crate) fn render_size(&self, frame_index: usize) -> Size<Pixels> {
        self.size(frame_index)
            .map(|v| (v.0 as f32 / self.scale_factor).into())
    }

    /// Get the delay of this frame from the previous
    pub fn delay(&self, frame_index: usize) -> Delay {
        self.data
            .get(frame_index)
            .map(|frame| frame.delay())
            .unwrap_or(Delay::from_numer_denom_ms(100, 1))
    }

    /// Get the number of frames for this image.
    pub fn frame_count(&self) -> usize {
        self.data.len()
    }
}

impl fmt::Debug for RenderImage {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ImageData")
            .field("id", &self.id)
            .field("size", &self.data.first().map(|f| f.buffer().dimensions()))
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smallvec::SmallVec;

    #[test]
    fn empty_render_image_does_not_panic() {
        let image = RenderImage::new(SmallVec::new());
        assert_eq!(image.frame_count(), 0);
        assert_eq!(image.size(0), Size::default());
        assert_eq!(image.as_bytes(0), None);
        assert_eq!(image.render_size(0), Size::default());
        assert_eq!(image.delay(0), Delay::from_numer_denom_ms(100, 1));
        let _ = format!("{image:?}");
    }
}
