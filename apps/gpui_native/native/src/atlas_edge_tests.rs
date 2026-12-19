//! The patched gpui's atlas edge texels (`compat/gpui`, `RenderImage::atlas_data`): what an
//! image uploads to the sprite atlas, its edge repeated one texel around it so linear
//! filtering never samples a neighbouring tile. gpui's own unit tests don't build in the
//! patched copy, so these run here.

use crate::gpui::{size, DevicePixels, RenderImage};
use image::{Frame, Rgba, RgbaImage};

fn image(frames: Vec<RgbaImage>) -> RenderImage {
    RenderImage::new(frames.into_iter().map(Frame::new).collect::<Vec<_>>())
}

#[test]
fn a_single_pixel_is_repeated_without_changing_the_display_size() {
    let pixel = [49, 120, 198, 255];
    let image = image(vec![RgbaImage::from_pixel(1, 1, Rgba(pixel))]);
    let (atlas_size, bytes) = image.atlas_data(0).unwrap();
    assert_eq!(atlas_size, size(DevicePixels(3), DevicePixels(3)));
    assert_eq!(bytes, pixel.repeat(9));
    assert_eq!(image.size(0), size(DevicePixels(1), DevicePixels(1)));
    assert_eq!(image.as_bytes(0), Some(pixel.as_slice()));
    assert!(image.atlas_data(1).is_none());
}

#[test]
fn corners_and_transparency_are_preserved_for_each_frame() {
    let (a, b, c, d) = (
        [1, 2, 3, 255],
        [4, 5, 6, 128],
        [7, 8, 9, 0],
        [10, 11, 12, 255],
    );
    let frame = RgbaImage::from_raw(2, 2, [a, b, c, d].concat()).unwrap();
    let image = image(vec![frame.clone(), frame]);
    for index in 0..2 {
        let (atlas_size, bytes) = image.atlas_data(index).unwrap();
        assert_eq!(atlas_size, size(DevicePixels(4), DevicePixels(4)));
        assert_eq!(
            bytes,
            [a, a, b, b, a, a, b, b, c, c, d, d, c, c, d, d].concat()
        );
    }
}

#[test]
fn images_at_the_texture_limit_stay_within_it() {
    for (width, height) in [(16_383, 1), (16_384, 1), (1, 16_383), (1, 16_384)] {
        let pixel = Rgba([12, 34, 56, 78]);
        let image = image(vec![RgbaImage::from_pixel(width, height, pixel)]);
        let (atlas_size, bytes) = image.atlas_data(0).unwrap();
        assert!(atlas_size.width.0 <= 16_384 && atlas_size.height.0 <= 16_384);
        assert_eq!(
            bytes.len(),
            atlas_size.width.0 as usize * atlas_size.height.0 as usize * 4
        );
        assert!(bytes.chunks_exact(4).all(|chunk| chunk == pixel.0));
    }
}

#[test]
fn an_empty_image_uploads_nothing() {
    assert!(image(vec![]).atlas_data(0).is_none());
    assert!(image(vec![RgbaImage::new(0, 4)]).atlas_data(0).is_none());
}
