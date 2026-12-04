//! Missing-font notices posted once per opened presentation.

use crate::SlideApp;

/// Seconds to wait after a deck still reports missing fonts, so background
/// `font.add` can clear installable system faces before this toast fires.
const FONT_NOTICE_SETTLE_SECS: f64 = 1.2;

/// The notice for fonts a presentation uses that aren't installed, or `None` when all are.
pub fn missing_fonts_message(fonts: &[String]) -> Option<String> {
    let names = match fonts {
        [] => return None,
        [a] => a.clone(),
        [a, b] => format!("{a} and {b}"),
        [a, b, c] => format!("{a}, {b} and {c}"),
        [a, b, c, rest @ ..] => format!("{a}, {b}, {c} and {} more", rest.len()),
    };
    let (it, them) = if fonts.len() == 1 { ("isn't", "it") } else { ("aren't", "them") };
    Some(format!("{names} {it} installed on this computer. Text that uses {them} is shown in a similar font."))
}

/// Notify about the active presentation's missing fonts, once per opened document.
///
/// Waits briefly while the list is non-empty: the ACowork bridge loads system faces via
/// `font.add` after open, which clears `missing_fonts`. Toast only if they stay missing.
pub fn note_missing_fonts(app: &mut SlideApp) {
    let Some(d) = app.session.active() else { return };
    let uid = d.uid;
    if app.fonts_noted.contains(&uid) {
        return;
    }
    if d.missing_fonts.is_empty() {
        // Host font.add (or a deck that needed nothing) — never toast for this open.
        if app.fonts_missing_since.remove(&uid).is_some() {
            app.fonts_noted.insert(uid);
        }
        return;
    }
    let now = app.clock.now();
    let start = *app.fonts_missing_since.entry(uid).or_insert(now);
    if now - start < FONT_NOTICE_SETTLE_SECS {
        return;
    }
    app.fonts_noted.insert(uid);
    app.fonts_missing_since.remove(&uid);
    if let Some(text) = missing_fonts_message(&d.missing_fonts) {
        app.notify(text);
    }
}
