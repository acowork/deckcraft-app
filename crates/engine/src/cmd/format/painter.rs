use super::{
    Bullet, Effects, Fill, Line, ParaProps, Result, RunProps, Session, Shape, Strike, Value, bad, base64_decode, bool_or, current_para, current_run,
    ed, edit_shapes, format_run, has_text_or_shapes, ids_param, json, ok, resolve, str_param,
};

/// Formatting picked up by the Format Painter.
#[derive(Clone, Debug, Default)]
pub struct Painted {
    pub run: Option<RunProps>,
    pub para: Option<ParaProps>,
    pub fill: Option<Fill>,
    pub line: Option<Line>,
    pub effects: Option<Effects>,
    pub style: Option<deckcraft_model::ShapeStyle>,
}

/// Keeps disarming available when the source selection has gone away.
pub(super) fn painter_enabled(s: &Session) -> std::result::Result<(), String> {
    if s.painter.is_some() { Ok(()) } else { has_text_or_shapes(s) }
}

pub(super) fn painter_pick(s: &mut Session, p: &Value) -> Result<Value> {
    let st = s.doc()?;
    let mut painted = Painted::default();
    if let Some(t) = &st.selection.text {
        if let Some(b) = crate::cmd::text::body_of(st, t) {
            let a = t.ordered().0;
            painted.run = Some(ed::props_at(b, (a.0, a.1 + 1)));
            painted.para = b.paragraphs.get(a.0).map(|x| x.props.clone());
        }
    } else if let Some(sh) = st.selected_shapes().first() {
        painted.fill = sh.fill.clone();
        painted.line = sh.line.clone();
        painted.effects = sh.effects.clone();
        painted.style = sh.style.clone();
        painted.run = sh.text.as_ref().and_then(|t| t.paragraphs.first()).and_then(|p| p.runs.first()).map(|r| r.props.clone());
    }
    s.painter = Some((painted, bool_or(p, "sticky", false)));
    Ok(json!({"armed": true}))
}

pub(crate) fn apply_painted(sh: &mut Shape, p: &Painted) {
    if p.fill.is_some() || p.style.is_some() {
        sh.fill.clone_from(&p.fill);
        sh.line.clone_from(&p.line);
        sh.effects.clone_from(&p.effects);
        sh.style.clone_from(&p.style);
    }
    if let (Some(r), Some(t)) = (&p.run, sh.text.as_mut()) {
        ed::format_all(t, &|rp| *rp = r.clone());
    }
}

/// The paragraphs the text selection covers whole: it starts at or before their start and
/// reaches their end. A paragraph the selection only touches the start of (it ends at offset
/// 0, as after a triple-click) is not covered.
fn covered_paragraphs(s: &Session) -> Vec<usize> {
    let Ok(st) = s.doc() else { return vec![] };
    let Some(t) = &st.selection.text else { return vec![] };
    let Some(body) = crate::cmd::text::body_of(st, t) else { return vec![] };
    let (a, b) = t.ordered();
    // A hostile selection can point past the body: walk only the paragraphs it has.
    (a.0..=b.0.min(body.paragraphs.len().saturating_sub(1)))
        .filter(|&pi| {
            let Some(para) = body.paragraphs.get(pi) else { return false };
            let starts = pi > a.0 || a.1 == 0;
            let ends = if pi < b.0 {
                true
            } else if b.0 > a.0 && b.1 == 0 {
                false
            } else {
                b.1 >= para.char_len()
            };
            starts && ends
        })
        .collect()
}

pub(super) fn painter_apply(s: &mut Session, p: &Value) -> Result<Value> {
    let Some((painted, sticky)) = s.painter.clone() else { return Err(bad("format.painterApply", "pick formatting with the Format Painter first")) };
    if !sticky {
        s.painter = None;
    }
    if s.doc()?.selection.text.as_ref().is_some_and(|t| t.is_range()) && ids_param(p, "ids").is_none() {
        if let Some(r) = painted.run.clone() {
            format_run(s, &move |rp| *rp = r.clone())?;
        }
        // Paragraph formatting (bullets, alignment, spacing) goes only onto paragraphs the
        // selection covers whole; painting part of a bulleted line changes just its text.
        let covered = covered_paragraphs(s);
        if let (Some(pp), false) = (painted.para.clone(), covered.is_empty()) {
            crate::cmd::text::edit_text(s, |body, _| {
                for &pi in &covered {
                    if let Some(para) = body.paragraphs.get_mut(pi) {
                        para.props = pp.clone();
                    }
                }
            })?;
        }
        return ok();
    }
    edit_shapes(s, p, "format.painterApply", |sh| {
        apply_painted(sh, &painted);
        Ok(())
    })
}

pub(super) fn state(s: &mut Session, _p: &Value) -> Result<Value> {
    let r = current_run(s);
    let pp = current_para(s);
    let st = s.doc()?;
    let family = crate::cmd::text::ctx_for(&st.doc, &st.selection).map(|c| resolve::font_family(&c, &r)).unwrap_or_default();
    Ok(json!({
        "font": family,
        "fontRef": r.font,
        "size": r.size,
        "bold": r.bold.unwrap_or(false),
        "italic": r.italic.unwrap_or(false),
        "underline": r.underline.as_deref().is_some_and(|u| u != "none"),
        "strike": r.strike.is_some_and(|x| x != Strike::None),
        "superscript": r.baseline.unwrap_or(0.0) > 0.0,
        "subscript": r.baseline.unwrap_or(0.0) < 0.0,
        "align": pp.align.map(|a| a.xml()),
        "bullets": matches!(pp.bullet, Some(Bullet::Char { .. })),
        "numbering": matches!(pp.bullet, Some(Bullet::AutoNum { .. })),
        "lang": r.lang,
        "lineSpacing": serde_json::to_value(pp.line_spacing).unwrap_or_default(),
        "painter": s.painter.is_some(),
    }))
}

/// Add a font from its bytes for this session (it then shows in the font menu and draws).
pub(super) fn font_add(s: &mut Session, p: &Value) -> Result<Value> {
    let data = str_param(p, "data").and_then(base64_decode).ok_or_else(|| bad("font.add", "missing or invalid base64 `data`"))?;
    if data.len() > 64 << 20 {
        return Err(bad("font.add", "font file larger than 64 MB"));
    }
    let db = deckcraft_fonts::FontDb::global();
    let faces = db.add_font(data.clone());
    if faces == 0 {
        // Parallel `/fonts` loads of the same TTC (微软雅黑 + Microsoft YaHei) hit this: the first
        // add wins, the second sees every face already present. That is success for the host, not
        // "refused".
        if deckcraft_fonts::FontDb::faces_in_font_file(&data) == 0 {
            return Err(bad("font.add", "not a font DeckCraft can read"));
        }
    }
    // The notice about fonts this computer lacks was computed when the document opened. The
    // face has just arrived, so recompute: leaving the stale list up tells the user the
    // opposite of what is drawn on the slide.
    if let Ok(st) = s.doc_mut() {
        st.missing_fonts = crate::fonts::missing_fonts(&st.doc);
    }
    Ok(json!({"faces": faces}))
}

/// Every family the app can draw. The ACowork host asks for this (`font.list`) before handing over
/// the system fonts a document names but this build lacks: a deck built for the web embeds only a
/// few faces, so a `.pptx` in 宋体 would draw tofu without them.
pub(super) fn font_list(_s: &mut Session, p: &Value) -> Result<Value> {
    let db = deckcraft_fonts::FontDb::global();
    // `all` adds the other languages' names, so a host comparing against what it can supply does not
    // resend 宋体 when the face is already here as SimSun.
    let families = if p.get("all").and_then(Value::as_bool).unwrap_or(false) {
        db.all_family_names()
    } else {
        db.families()
    };
    Ok(json!({"families": families}))
}

/// `等线 Light` → `等线`: a font name's trailing weight is not part of the family.
pub fn base_family(name: &str) -> Option<&str> {
    let (head, tail) = name.rsplit_once(' ')?;
    let weight = matches!(
        tail.to_ascii_lowercase().as_str(),
        "light" | "regular" | "medium" | "bold" | "semilight" | "semibold" | "thin" | "black"
    );
    (weight && !head.trim().is_empty()).then(|| head.trim())
}

/// Families this deck names that the app cannot draw. A `.pptx` carries typeface names, not
/// glyphs, so a deck built for the web (which embeds a few faces) asks for 宋体 and gets tofu.
/// The ACowork shell serves this machine's own copy at `/fonts/<family>`, so the deck loads
/// exactly the faces it names instead of every font the host happens to have.
pub(super) fn font_missing(s: &mut Session, _p: &Value) -> Result<Value> {
    let db = deckcraft_fonts::FontDb::global();
    let mut wanted: std::collections::BTreeMap<String, String> = std::collections::BTreeMap::new();
    let mut want = |name: &str| {
        let name = name.trim();
        // Empty is "inherit", and `+mj-lt` style entries point at the theme, which is read below.
        if name.is_empty() || name.starts_with('+') {
            return;
        }
        // `等线 Light` / `Comic Sans MS Bold` are weights of the base family: nothing left to fetch
        // once that family can draw.
        if db.has_family_for_document(name) {
            return;
        }
        wanted.entry(name.to_lowercase()).or_insert_with(|| name.to_string());
    };
    // `ready` tells the host the deck is parsed and laid out: an empty list before that means
    // "nothing to say yet", not "this deck needs no fonts".
    let Ok(state) = s.doc() else { return Ok(json!({"missing": [], "ready": false})) };
    let doc = &state.doc;
    for slide in &doc.slides {
        for shape in &slide.shapes {
            let Some(text) = shape.text.as_ref() else { continue };
            for para in &text.paragraphs {
                for run in &para.runs {
                    want(&run.props.font.clone().unwrap_or_default());
                    want(&run.props.font_ea.clone().unwrap_or_default());
                    want(&run.props.font_cs.clone().unwrap_or_default());
                }
            }
        }
    }
    // Theme typefaces live on the masters (`a:fontScheme`); a run that names nothing draws in them.
    //
    // Only the three script-neutral slots: the per-script list next to them is every language
    // PowerPoint knows (Angsana New, Gautami, Nyala, …), so it reported 26 faces a Chinese deck
    // never draws and buried the ones it does. A run that really sets a script face names it
    // itself, and that run is read above.
    // ponytail: per-script theme faces are not chased; if a deck's *only* font reference for some
    // script is the theme list, its glyphs fall back instead of being fetched — add the script's
    // `a:font` back here once a document shows the need.
    for master in &doc.masters {
        for set in [&master.theme.fonts.major, &master.theme.fonts.minor] {
            want(&set.latin);
            want(&set.ea);
            want(&set.cs);
        }
    }
    Ok(json!({"missing": wanted.into_values().collect::<Vec<_>>(), "ready": true}))
}

/// Catalog the installed fonts again, so fonts installed while DeckCraft runs appear.
pub(super) fn font_rescan(_s: &mut Session, _p: &Value) -> Result<Value> {
    let db = deckcraft_fonts::FontDb::global();
    #[cfg(not(target_arch = "wasm32"))]
    let faces = db.load_system_fonts();
    #[cfg(target_arch = "wasm32")]
    let faces = 0usize;
    Ok(json!({"faces": faces, "families": db.families().len()}))
}
