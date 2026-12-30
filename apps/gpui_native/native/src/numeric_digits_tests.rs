//! `Styled::tabular_nums` and `normal_nums` in the patched gpui (`compat/gpui`), the
//! `tabular-nums` and `normal-nums` classes: they set the width of digits and leave the
//! other font features as they are. gpui's own unit tests don't build in the patched copy.

use crate::gpui::{FontFeatures, Refineable, StyleRefinement, Styled, TextStyle};
use std::sync::Arc;

fn features(list: &[(&str, u32)]) -> FontFeatures {
    FontFeatures(Arc::new(
        list.iter()
            .map(|(tag, value)| (tag.to_string(), *value))
            .collect(),
    ))
}

/// The features text is shaped with inside elements styled `styles`, outermost first.
fn shaped(styles: &[StyleRefinement]) -> FontFeatures {
    let mut text = TextStyle::default();
    for style in styles {
        text.refine(&style.text);
    }
    assert_eq!(text.to_run(1).font, text.font());
    text.font().features
}

fn style() -> StyleRefinement {
    StyleRefinement::default()
}

#[test]
fn digits_of_one_width_keep_the_other_features_around_and_on_the_element() {
    let own = features(&[("calt", 0), ("ss01", 1)]);
    let both = features(&[("calt", 0), ("ss01", 1), ("tnum", 1)]);
    let around = [style().font_features(own.clone()), style().tabular_nums()];
    assert_eq!(shaped(&around), both);
    assert_eq!(
        shaped(&[style().font_features(own.clone()).tabular_nums()]),
        both
    );
    // Features set further in, or after the class, keep the class too.
    assert_eq!(
        shaped(&[style().tabular_nums(), style().font_features(own.clone())]),
        both
    );
    assert_eq!(shaped(&[style().tabular_nums().font_features(own)]), both);
    assert_eq!(shaped(&[style().tabular_nums()]), features(&[("tnum", 1)]));
}

#[test]
fn the_usual_digits_end_only_the_digits_of_one_width() {
    let own = features(&[("calt", 0), ("ss01", 1)]);
    let nested = [
        style().font_features(own.clone()),
        style().tabular_nums(),
        style().normal_nums(),
    ];
    assert_eq!(shaped(&nested), own);
    assert_eq!(
        shaped(&[style().font_features(own.clone()).normal_nums()]),
        own
    );
    // And the feature itself, given by its name.
    let named = features(&[("calt", 0), ("tnum", 1)]);
    assert_eq!(
        shaped(&[style().font_features(named), style().normal_nums()]),
        features(&[("calt", 0)])
    );
}

#[test]
fn one_width_overrides_the_feature_given_by_its_name_and_is_set_once() {
    let off = features(&[("tnum", 0), ("calt", 0)]);
    assert_eq!(
        shaped(&[style().font_features(off), style().tabular_nums()]),
        features(&[("calt", 0), ("tnum", 1)])
    );
}

#[test]
fn features_are_untouched_without_the_classes() {
    let own = features(&[("tnum", 1), ("calt", 0)]);
    assert_eq!(shaped(&[style().font_features(own.clone())]), own);
    assert_eq!(shaped(&[style()]), FontFeatures::default());
}

#[test]
fn a_font_is_made_of_the_features_there_are_when_they_already_fit() {
    let same = |a: &FontFeatures, b: &FontFeatures| Arc::ptr_eq(&a.0, &b.0);
    let font = |features: &FontFeatures, digits: fn(StyleRefinement) -> StyleRefinement| {
        shaped(&[digits(style().font_features(features.clone()))])
    };
    let plain = features(&[("calt", 0), ("ss01", 1)]);
    let tabular = features(&[("calt", 0), ("tnum", 1), ("ss01", 1)]);
    assert!(same(&font(&plain, |style| style), &plain));
    assert!(same(&font(&plain, Styled::normal_nums), &plain));
    assert!(same(&font(&tabular, Styled::tabular_nums), &tabular));

    // Merged once: later fonts share the set, for equal features made anew too.
    for digits in [Styled::tabular_nums, Styled::normal_nums] {
        let mixed = || features(&[("calt", 0), ("tnum", 0)]);
        let first = font(&mixed(), digits);
        assert!(same(&font(&mixed(), digits), &first));
        // Another set isn't taken for it.
        let other = features(&[("tnum", 0), ("ss02", 1)]);
        assert_ne!(font(&other, digits), first);
    }
}
