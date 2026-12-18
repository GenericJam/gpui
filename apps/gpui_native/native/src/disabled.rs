use rustler::{NifResult, Term};

#[derive(Clone, Copy, Debug, Eq, PartialEq, rustler::NifUnitEnum)]
pub(crate) enum Theme {
    Light,
    Dark,
}

/// `GPUI.Stream` handles exist only with real GPUI; the type keeps the NIF signatures.
pub(crate) struct StreamResource;

#[rustler::resource_impl]
impl rustler::Resource for StreamResource {}

pub(crate) fn real_gpui_disabled<'a>() -> NifResult<Term<'a>> {
    Err(rustler::Error::Term(Box::new("real_gpui_disabled")))
}
