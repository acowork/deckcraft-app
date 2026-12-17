//! `GET /fonts/{family}`: a system font this deck names, read from the machine
//! that runs the app.
//!
//! A `.pptx` carries typeface names, not glyphs, so a deck in 宋体 draws tofu
//! unless the app has that face. It cannot ship in the package — the licence for
//! 宋体 / 微软雅黑 does not allow redistribution — so the app reads the copy the
//! user already has, on the same origin it already serves `/ui/` and `/mcp` from.
//!
//! Lookup order:
//! 1. Small allowlist of common faces (fast path, known filenames).
//! 2. On Windows, the Fonts registry (any installed face the document names).
//!
//! Nothing is preloaded into wasm — only what `font.missing` asks for.

use std::path::{Path, PathBuf};

use axum::extract::Path as AxumPath;
use axum::http::{StatusCode, header};
use axum::response::{IntoResponse, Response};
use base64::Engine as _;

/// One family the app can serve, with the file names it ships under, in
/// preference order (a newer Windows renames `.ttf` to `.ttc`).
struct Candidate {
    family: &'static str,
    /// The other names this face is asked for by: a `.pptx` built in Word names 宋体,
    /// not `SimSun`, and the same face answers to both.
    aliases: &'static [&'static str],
    files: &'static [&'static str],
}

#[cfg(target_os = "windows")]
const CANDIDATES: &[Candidate] = &[
    Candidate { family: "SimSun", aliases: &["宋体", "NSimSun", "新宋体"], files: &["simsun.ttc", "simsun.ttf"] },
    Candidate { family: "SimHei", aliases: &["黑体", "中易黑体"], files: &["simhei.ttf"] },
    Candidate { family: "KaiTi", aliases: &["楷体", "楷体_GB2312"], files: &["simkai.ttf"] },
    Candidate { family: "FangSong", aliases: &["仿宋", "仿宋_GB2312"], files: &["simfang.ttf"] },
    Candidate { family: "DengXian", aliases: &["等线"], files: &["Deng.ttf", "DengXian.ttf"] },
    Candidate { family: "Microsoft YaHei", aliases: &["微软雅黑", "Microsoft YaHei UI"], files: &["msyh.ttc", "msyh.ttf"] },
    Candidate { family: "Segoe UI", aliases: &["Segoe UI Semibold", "Segoe UI Light"], files: &["segoeui.ttf", "segoeuil.ttf"] },
    Candidate { family: "Calibri", aliases: &[], files: &["calibri.ttf"] },
    Candidate { family: "Arial", aliases: &[], files: &["arial.ttf"] },
    Candidate { family: "Times New Roman", aliases: &[], files: &["times.ttf"] },
];

// 宋体 is "Songti SC"; 微软雅黑's role is taken by "PingFang SC".
#[cfg(target_os = "macos")]
const CANDIDATES: &[Candidate] = &[
    Candidate { family: "Songti SC", aliases: &["宋体", "SimSun", "STSong"], files: &["Songti.ttc", "Songti.ttf"] },
    Candidate { family: "Heiti SC", aliases: &["黑体", "SimHei"], files: &["STHeiti Medium.ttc", "Heiti.ttc"] },
    Candidate { family: "Kaiti SC", aliases: &["楷体", "KaiTi"], files: &["Kaiti.ttc"] },
    Candidate { family: "PingFang SC", aliases: &["微软雅黑", "Microsoft YaHei", "苹方-简"], files: &["PingFang.ttc"] },
    Candidate { family: "Hiragino Sans GB", aliases: &["冬青黑体"], files: &["Hiragino Sans GB.ttc"] },
    Candidate { family: "Helvetica", aliases: &[], files: &["Helvetica.ttc", "HelveticaNeue.ttc"] },
    Candidate { family: "Arial", aliases: &[], files: &["Arial.ttf"] },
    Candidate { family: "Times New Roman", aliases: &[], files: &["Times New Roman.ttf", "Times.ttc"] },
];

// No 宋体 on a stock Linux: Noto Serif CJK stands in for it, Noto Sans CJK for
// 微软雅黑, Liberation/DejaVu for the Latin roles.
#[cfg(all(unix, not(target_os = "macos")))]
const CANDIDATES: &[Candidate] = &[
    Candidate { family: "Noto Serif CJK SC", aliases: &["宋体", "SimSun"], files: &["NotoSerifCJK-Regular.ttc", "NotoSerifCJKsc-Regular.otf"] },
    Candidate { family: "Noto Sans CJK SC", aliases: &["微软雅黑", "Microsoft YaHei", "黑体", "SimHei"], files: &["NotoSansCJK-Regular.ttc", "NotoSansCJKsc-Regular.otf"] },
    Candidate { family: "Liberation Sans", aliases: &[], files: &["LiberationSans-Regular.ttf"] },
    Candidate { family: "Liberation Serif", aliases: &[], files: &["LiberationSerif-Regular.ttf"] },
    Candidate { family: "Arial", aliases: &[], files: &["LiberationSans-Regular.ttf"] },
    Candidate { family: "Times New Roman", aliases: &[], files: &["LiberationSerif-Regular.ttf"] },
    Candidate { family: "Noto Sans", aliases: &[], files: &["NotoSans-Regular.ttf"] },
    Candidate { family: "Noto Serif", aliases: &[], files: &["NotoSerif-Regular.ttf"] },
    Candidate { family: "DejaVu Sans", aliases: &[], files: &["DejaVuSans.ttf"] },
];

/// The folders this platform keeps fonts in.
fn font_dirs() -> Vec<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        let windir = std::env::var("WINDIR").unwrap_or_else(|_| r"C:\Windows".into());
        let mut out = vec![PathBuf::from(windir).join("Fonts")];
        if let Ok(local) = std::env::var("LOCALAPPDATA") {
            out.push(PathBuf::from(local).join(r"Microsoft\Windows\Fonts"));
        }
        out
    }
    #[cfg(target_os = "macos")]
    {
        let mut out = vec![PathBuf::from("/System/Library/Fonts"), PathBuf::from("/Library/Fonts")];
        if let Some(home) = std::env::var_os("HOME") {
            out.push(PathBuf::from(home).join("Library/Fonts"));
        }
        out
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        let mut out = vec![PathBuf::from("/usr/share/fonts"), PathBuf::from("/usr/local/share/fonts")];
        if let Some(home) = std::env::var_os("HOME") {
            let home = PathBuf::from(home);
            out.push(home.join(".fonts"));
            out.push(home.join(".local/share/fonts"));
        }
        out
    }
}

/// Find a font file by name under the platform font folders. Distributions nest
/// by vendor (`/usr/share/fonts/truetype/…`), and Linux file names are
/// case-sensitive, so both are handled.
fn find_file(names: &[&str]) -> Option<PathBuf> {
    for dir in font_dirs() {
        let nested: Vec<PathBuf> = std::fs::read_dir(&dir)
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.is_dir())
            .collect();
        for name in names {
            let direct = dir.join(name);
            if direct.is_file() {
                return Some(direct);
            }
            // Case-insensitive match in the top-level Fonts folder (Windows).
            if let Ok(children) = std::fs::read_dir(&dir) {
                for child in children.flatten() {
                    if child.file_name().to_string_lossy().eq_ignore_ascii_case(name)
                        && child.path().is_file()
                    {
                        return Some(child.path());
                    }
                }
            }
            for sub in &nested {
                let candidate = sub.join(name);
                if candidate.is_file() {
                    return Some(candidate);
                }
                if let Ok(children) = std::fs::read_dir(sub) {
                    for child in children.flatten() {
                        if child.file_name().to_string_lossy().eq_ignore_ascii_case(name) {
                            return Some(child.path());
                        }
                    }
                }
            }
        }
    }
    None
}

/// Strip trailing style weight so `等线 Light` / `Segoe UI Bold` still resolve.
fn base_family(family: &str) -> &str {
    family
        .rsplit_once(' ')
        .map(|(head, tail)| match tail.to_ascii_lowercase().as_str() {
            "light" | "regular" | "medium" | "bold" | "semilight" | "semibold" | "thin"
            | "black" | "italic" | "oblique" => head.trim(),
            _ => family,
        })
        .unwrap_or(family)
}

fn answers_to(candidate: &Candidate, name: &str) -> bool {
    candidate.family.eq_ignore_ascii_case(name)
        || candidate.aliases.iter().any(|a| a.eq_ignore_ascii_case(name))
}

/// Allowlist fast path: known family → known filename under Fonts.
fn find_allowlist(family: &str) -> Option<PathBuf> {
    let name = family.trim();
    let base = base_family(name);
    for candidate in CANDIDATES {
        let matches = answers_to(candidate, name) || (base != name && answers_to(candidate, base));
        if matches {
            if let Some(path) = find_file(candidate.files) {
                return Some(path);
            }
        }
    }
    None
}

/// Registry value name → face label before ` (` / ` &`.
/// `"Segoe UI (TrueType)"` → `"Segoe UI"`; `"方正黑体_GBK & 方正黑体_GBK (TrueType)"` → first face.
pub fn registry_face_label(value_name: &str) -> &str {
    let before_paren = value_name.split(" (").next().unwrap_or(value_name).trim();
    before_paren.split(" & ").next().unwrap_or(before_paren).trim()
}

fn faces_match(want: &str, label: &str) -> bool {
    want.eq_ignore_ascii_case(label)
}

/// Resolve a relative registry filename into an existing font file under font dirs.
fn resolve_font_file_ref(file_ref: &str) -> Option<PathBuf> {
    let trimmed = file_ref.trim().trim_matches('"');
    if trimmed.is_empty() {
        return None;
    }
    let as_path = Path::new(trimmed);
    if as_path.is_absolute() {
        return as_path.is_file().then(|| as_path.to_path_buf());
    }
    // Registry usually stores bare filenames (`segoeui.ttf`).
    find_file(&[trimmed])
}

/// Windows Fonts registry: any installed face the document names.
#[cfg(target_os = "windows")]
fn find_via_registry(family: &str) -> Option<PathBuf> {
    use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE, KEY_READ};
    use winreg::RegKey;

    let want = family.trim();
    let want_base = base_family(want);
    let hives = [
        (HKEY_LOCAL_MACHINE, r"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts"),
        (HKEY_CURRENT_USER, r"SOFTWARE\Microsoft\Windows NT\CurrentVersion\Fonts"),
    ];

    // Prefer an exact Regular face over Bold/Italic variants when both match.
    let mut fallback: Option<PathBuf> = None;
    for (hive, subkey) in hives {
        let root = RegKey::predef(hive);
        let Ok(key) = root.open_subkey_with_flags(subkey, KEY_READ) else {
            continue;
        };
        for (name, _) in key.enum_values().flatten() {
            let label = registry_face_label(&name);
            let exact = faces_match(want, label);
            let base_hit = !exact && want_base != want && faces_match(want_base, label);
            if !exact && !base_hit {
                continue;
            }
            let Ok(file_ref): Result<String, _> = key.get_value(&name) else {
                continue;
            };
            let Some(path) = resolve_font_file_ref(&file_ref) else {
                continue;
            };
            if exact {
                return Some(path);
            }
            if fallback.is_none() {
                fallback = Some(path);
            }
        }
    }
    fallback
}

#[cfg(not(target_os = "windows"))]
fn find_via_registry(_family: &str) -> Option<PathBuf> {
    None
}

/// Allowlist first, then (Windows) any installed face via the Fonts registry.
fn resolve_font_path(family: &str) -> Option<PathBuf> {
    find_allowlist(family).or_else(|| find_via_registry(family))
}

fn path_under_font_dirs(path: &Path) -> bool {
    let Ok(canon) = path.canonicalize() else {
        return false;
    };
    for dir in font_dirs() {
        let Ok(dir_canon) = dir.canonicalize() else {
            continue;
        };
        if canon.starts_with(&dir_canon) {
            return true;
        }
    }
    false
}

/// `GET /fonts/{family}` → the file's base64 (what `font.add` takes), or 404
/// when this machine has no such face.
pub async fn serve(AxumPath(family): AxumPath<String>) -> Response {
    let Some(path) = resolve_font_path(family.trim()) else {
        return (StatusCode::NOT_FOUND, "no such family").into_response();
    };
    // Defence in depth: never serve a path outside the platform font folders.
    if !path_under_font_dirs(&path) {
        return (StatusCode::NOT_FOUND, "font path rejected").into_response();
    }
    let Ok(bytes) = std::fs::read(&path) else {
        return (StatusCode::INTERNAL_SERVER_ERROR, "could not read the font file").into_response();
    };
    let data = base64::engine::general_purpose::STANDARD.encode(bytes);
    ([(header::CONTENT_TYPE, "text/plain; charset=utf-8")], data).into_response()
}

/// `GET /fonts` → allowlist families this machine can serve (not the full system
/// catalogue — open path uses on-demand registry lookup).
pub async fn list() -> Response {
    let mut out = Vec::new();
    for candidate in CANDIDATES {
        if find_file(candidate.files).is_some() {
            out.push(candidate.family.to_string());
            for alias in candidate.aliases {
                out.push((*alias).to_string());
            }
        }
    }
    axum::Json(out).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registry_face_label_strips_truetype_suffix() {
        assert_eq!(registry_face_label("Segoe UI (TrueType)"), "Segoe UI");
        assert_eq!(registry_face_label("方正黑体_GBK (TrueType)"), "方正黑体_GBK");
    }

    #[test]
    fn registry_face_label_takes_first_linked_face() {
        assert_eq!(
            registry_face_label("Arial & Arial Baltic (TrueType)"),
            "Arial"
        );
    }

    #[test]
    fn base_family_strips_weight_suffix() {
        assert_eq!(base_family("Segoe UI Bold"), "Segoe UI");
        assert_eq!(base_family("等线 Light"), "等线");
        assert_eq!(base_family("方正黑体_GBK"), "方正黑体_GBK");
    }
}
