use hbb_common::regex::Regex;
use std::sync::OnceLock;

mod ar;
mod az;
mod be;
mod bg;
mod ca;
mod cn;
mod cs;
mod da;
mod de;
mod el;
mod en;
mod eo;
mod es;
mod et;
mod eu;
mod fa;
mod gu;
mod fr;
mod he;
mod hi;
mod hr;
mod hu;
mod id;
mod it;
mod ja;
mod ko;
mod kz;
mod lt;
mod lv;
mod nb;
mod nl;
mod pl;
mod pt_BR;
mod pt_PT;
mod ro;
mod ru;
mod sc;
mod sk;
mod sl;
mod sq;
mod sr;
mod sv;
mod th;
mod tr;
mod tw;
mod uk;
mod ur;
mod vi;
mod ta;
mod ge;
mod fi;
mod ml;
mod gl;

pub const LANGS: &[(&str, &str)] = &[
    ("en", "English"),
    ("it", "Italiano"),
    ("fr", "Français"),
    ("de", "Deutsch"),
    ("nl", "Nederlands"),
    ("nb", "Norsk bokmål"),
    ("zh-cn", "简体中文"),
    ("zh-tw", "繁體中文"),
    ("pt-pt", "Português (Portugal)"),
    ("pt-br", "Português (Brasil)"),
    ("es", "Español"),
    ("et", "Eesti keel"),
    ("eu", "Euskara"),
    ("hu", "Magyar"),
    ("bg", "Български"),
    ("be", "Беларуская"),
    ("ru", "Русский"),
    ("sk", "Slovenčina"),
    ("id", "Indonesia"),
    ("cs", "Čeština"),
    ("da", "Dansk"),
    ("eo", "Esperanto"),
    ("tr", "Türkçe"),
    ("vi", "Tiếng Việt"),
    ("pl", "Polski"),
    ("ja", "日本語"),
    ("ko", "한국어"),
    ("kz", "Қазақ"),
    ("uk", "Українська"),
    ("ur", "اردو"),
    ("fa", "فارسی"),
    ("ca", "Català"),
    ("gl", "Galego"),
    ("el", "Ελληνικά"),
    ("sv", "Svenska"),
    ("sq", "Shqip"),
    ("sr", "Srpski"),
    ("th", "ภาษาไทย"),
    ("sl", "Slovenščina"),
    ("ro", "Română"),
    ("lt", "Lietuvių"),
    ("lv", "Latviešu"),
    ("ar", "العربية"),
    ("he", "עברית"),
    ("hr", "Hrvatski"),
    ("sc", "Sardu"),
    ("ta", "தமிழ்"),
    ("ge", "ქართული"),
    ("fi", "Suomi"),
    ("ml", "മലയാളം"),
    ("hi", "हिंदी"),
    ("gu", "ગુજરાતી"),
    ("az", "Azərbaycan dili"),
];

pub(crate) fn cjk_ui_unavailable() -> bool {
    cfg!(all(
        target_os = "linux",
        target_arch = "aarch64",
        feature = "flutter"
    ))
}

pub(crate) fn is_cjk_lang(lang_or_locale: &str) -> bool {
    let lang = lang_or_locale
        .split(|c| c == '-' || c == '_')
        .next()
        .unwrap_or_default()
        .to_lowercase();
    matches!(lang.as_str(), "zh" | "ja" | "ko")
}

fn resolve_lang(saved_lang: &str, locale: &str, cjk_fallback: bool) -> String {
    let locale = locale.to_lowercase();
    let mut lang = saved_lang.to_lowercase();
    if cjk_fallback && is_cjk_lang(&lang) {
        return "en".to_owned();
    }
    if lang.is_empty() {
        // zh_CN on Linux, zh-Hans-CN on mac, zh_CN_#Hans on Android
        if locale.starts_with("zh") {
            lang = (if locale.contains("tw") {
                "zh-tw"
            } else {
                "zh-cn"
            })
            .to_owned();
            // Hong Kong, Macao and the Hant script use Traditional Chinese.
            if !locale.contains("hans") && ["hk", "mo", "hant"].iter().any(|x| locale.contains(x)) {
                lang = "zh-tw".to_owned();
            }
        }
    }
    if lang.is_empty() {
        // pt_PT on Linux, pt-PT on mac, pt_PT on Android.
        // Per CLDR locale inheritance, every Portuguese-speaking locale
        // besides bare "pt" and Brazil's own variants (pt-BR/pt_BR) has
        // pt-PT as its parent (Angola, Mozambique, Cape Verde, etc.),
        // so it should resolve to European Portuguese.
        if locale.starts_with("pt") {
            lang = (if locale == "pt" || locale.starts_with("pt-br") || locale.starts_with("pt_br") {
                "pt-br"
            } else {
                "pt-pt"
            })
            .to_owned();
        }
    }
    if lang.is_empty() {
        lang = locale
            .split("-")
            .next()
            .map(|x| x.split("_").next().unwrap_or_default())
            .unwrap_or_default()
            .to_owned();
        // The Kazakh and Georgian tables are keyed by country code, not by language code.
        if lang == "kk" {
            lang = "kz".to_owned();
        } else if lang == "ka" {
            lang = "ge".to_owned();
        }
        // Android 14 and older report Hebrew and Indonesian with their legacy codes (iw_IL, in_ID).
        if lang == "iw" {
            lang = "he".to_owned();
        } else if lang == "in" {
            lang = "id".to_owned();
        }
        // Norwegian also comes as the macrolanguage code (no_NO) or as Nynorsk (nn_NO);
        // the only Norwegian table is Bokmål.
        if lang == "no" || lang == "nn" {
            lang = "nb".to_owned();
        }
    }
    if cjk_fallback && is_cjk_lang(&lang) {
        "en".to_owned()
    } else {
        lang
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub fn translate(name: String) -> String {
    let locale = sys_locale::get_locale().unwrap_or_default();
    translate_locale(name, &locale)
}

pub fn translate_locale(name: String, locale: &str) -> String {
    let lang = resolve_lang(
        &hbb_common::config::LocalConfig::get_option("lang"),
        locale,
        cjk_ui_unavailable(),
    );
    #[inline]
    fn lookup(table: &[(&'static str, &'static str)], key: &str) -> Option<&'static str> {
        table
            .binary_search_by_key(&key, |&(k, _)| k)
            .ok()
            .map(|idx| table[idx].1)
    }
    #[cfg(debug_assertions)]
    {
        static LOCALES_SORTED_CHECK: std::sync::Once = std::sync::Once::new();
        LOCALES_SORTED_CHECK.call_once(|| {
            for (code, table) in ALL_LOCALE_TABLES {
                debug_assert!(
                    table.windows(2).all(|w| w[0].0 < w[1].0),
                    "locale table {code} must be strictly sorted for binary search"
                );
            }
        });
    }
    let m: &[(&'static str, &'static str)] = match lang.as_str() {
        "fr" => fr::T,
        "zh-cn" => cn::T,
        "it" => it::T,
        "zh-tw" => tw::T,
        "de" => de::T,
        "nb" => nb::T,
        "nl" => nl::T,
        "es" => es::T,
        "et" => et::T,
        "eu" => eu::T,
        "hu" => hu::T,
        "ru" => ru::T,
        "eo" => eo::T,
        "id" => id::T,
        "br" => pt_BR::T,
        "pt" => pt_BR::T,
        "pt-br" => pt_BR::T,
        "pt-pt" => pt_PT::T,
        "tr" => tr::T,
        "cs" => cs::T,
        "da" => da::T,
        "sk" => sk::T,
        "vi" => vi::T,
        "pl" => pl::T,
        "ja" => ja::T,
        "ko" => ko::T,
        "kz" => kz::T,
        "uk" => uk::T,
        "fa" => fa::T,
        "fi" => fi::T,
        "ca" => ca::T,
        "el" => el::T,
        "sv" => sv::T,
        "sq" => sq::T,
        "sr" => sr::T,
        "th" => th::T,
        "sl" => sl::T,
        "ro" => ro::T,
        "lt" => lt::T,
        "lv" => lv::T,
        "ar" => ar::T,
        "bg" => bg::T,
        "be" => be::T,
        "he" => he::T,
        "hr" => hr::T,
        "ur" => ur::T,
        "sc" => sc::T,
        "ta" => ta::T,
        "ge" => ge::T,
        "ml" => ml::T,
        "hi" => hi::T,
        "gu" => gu::T,
        "gl" => gl::T,
        "az" => az::T,
        _ => en::T,
    };
    let (name, placeholder_value) = extract_placeholder(&name);
    let replace = |s: &&str| {
        let mut s = s.to_string();
        if let Some(value) = placeholder_value.as_ref() {
            s = s.replace("{}", &value);
        }
        if !crate::is_rustdesk() {
            if s.contains("RustDesk")
                && !name.starts_with("upgrade_rustdesk_server_pro")
                && name != "powered_by_me"
            {
                let app_name = crate::get_app_name();
                if !app_name.contains("RustDesk") {
                    s = s.replace("RustDesk", &app_name);
                } else {
                    // https://github.com/rustdesk/rustdesk-server-pro/issues/845
                    // If app_name contains "RustDesk" (e.g., "RustDesk-Admin"), we need to avoid
                    // replacing "RustDesk" within the already-substituted app_name, which would
                    // cause duplication like "RustDesk-Admin" -> "RustDesk-Admin-Admin".
                    //
                    // app_name only contains alphanumeric and hyphen.
                    const PLACEHOLDER: &str = "#A-P-P-N-A-M-E#";
                    if !s.contains(PLACEHOLDER) {
                        s = s.replace(&app_name, PLACEHOLDER);
                        s = s.replace("RustDesk", &app_name);
                        s = s.replace(PLACEHOLDER, &app_name);
                    } else {
                        // It's very unlikely to reach here.
                        // Skip replacement to avoid incorrect result.
                    }
                }
            }
        }
        s
    };
    if let Some(v) = lookup(m, &name) {
        if !v.is_empty() {
            return replace(&v);
        }
    }
    if lang != "en" {
        if let Some(v) = lookup(en::T, &name) {
            if !v.is_empty() {
                return replace(&v);
            }
        }
    }
    replace(&name.as_str())
}

// Matching pattern is {}
// Write {value} in the UI and {} in the translation file
//
// Example:
// Write in the UI: translate("There are {24} hours in a day")
// Write in the translation file: ("There are {} hours in a day", "{} hours make up a day")
fn extract_placeholder(input: &str) -> (String, Option<String>) {
    static PLACEHOLDER_RE: OnceLock<Regex> = OnceLock::new();
    let re = PLACEHOLDER_RE.get_or_init(|| Regex::new(r#"\{(.*?)\}"#).unwrap());
    if let Some(captures) = re.captures(input) {
        if let Some(inner_match) = captures.get(1) {
            let name = re.replace(input, "{}").to_string();
            let value = inner_match.as_str().to_string();
            return (name, Some(value));
        }
    }
    (input.to_string(), None)
}

#[cfg(test)]
static ALL_LOCALE_TABLES: &[(&str, &[(&str, &str)])] = &[
    ("ar", ar::T),
    ("az", az::T),
    ("be", be::T),
    ("bg", bg::T),
    ("ca", ca::T),
    ("zh-cn", cn::T),
    ("cs", cs::T),
    ("da", da::T),
    ("de", de::T),
    ("el", el::T),
    ("en", en::T),
    ("eo", eo::T),
    ("es", es::T),
    ("et", et::T),
    ("eu", eu::T),
    ("fa", fa::T),
    ("fi", fi::T),
    ("fr", fr::T),
    ("ge", ge::T),
    ("gl", gl::T),
    ("gu", gu::T),
    ("he", he::T),
    ("hi", hi::T),
    ("hr", hr::T),
    ("hu", hu::T),
    ("id", id::T),
    ("it", it::T),
    ("ja", ja::T),
    ("ko", ko::T),
    ("kz", kz::T),
    ("lt", lt::T),
    ("lv", lv::T),
    ("ml", ml::T),
    ("nb", nb::T),
    ("nl", nl::T),
    ("pl", pl::T),
    ("pt-br", pt_BR::T),
    ("pt-pt", pt_PT::T),
    ("ro", ro::T),
    ("ru", ru::T),
    ("sc", sc::T),
    ("sk", sk::T),
    ("sl", sl::T),
    ("sq", sq::T),
    ("sr", sr::T),
    ("sv", sv::T),
    ("ta", ta::T),
    ("th", th::T),
    ("tr", tr::T),
    ("zh-tw", tw::T),
    ("uk", uk::T),
    ("ur", ur::T),
    ("vi", vi::T),
];

#[cfg(test)]
mod test {
    use super::*;
    use proptest::prelude::*;

    #[test]
    fn safety_all_53_locale_tables_strictly_sorted_and_searchable() {
        assert_eq!(ALL_LOCALE_TABLES.len(), 53);
        for &(code, table) in ALL_LOCALE_TABLES {
            assert!(!table.is_empty(), "locale {code} must not be empty");
            for pair in table.windows(2) {
                assert!(
                    pair[0].0 < pair[1].0,
                    "locale {code} out of strict sorted order: {:?} >= {:?}",
                    pair[0].0,
                    pair[1].0
                );
            }
            for &(key, val) in table {
                let idx = table
                    .binary_search_by_key(&key, |&(k, _)| k)
                    .expect("binary_search_by_key must find every entry");
                assert_eq!(table[idx].1, val);
            }
        }
    }

    #[test]
    fn safety_locale_placeholders_and_branding_spelling() {
        for table in [ru::T, sc::T, vi::T] {
            for (key, value) in table.iter() {
                if key.contains("{}") && !value.is_empty() {
                    assert!(value.contains("{}"), "{key:?} => {value:?}");
                }
            }
        }
        for table in [fa::T, nl::T, sc::T] {
            for (key, value) in table.iter() {
                if value.is_empty() {
                    continue;
                }
                let english = en::T
                    .binary_search_by_key(key, |&(k, _)| k)
                    .ok()
                    .map(|i| en::T[i].1)
                    .filter(|v| !v.is_empty())
                    .unwrap_or(key);
                assert_eq!(
                    english.matches("{}").count(),
                    value.matches("{}").count(),
                    "{key:?} => {value:?}"
                );
            }
        }
        let re = hbb_common::regex::Regex::new(r"(?i)\brus?t?desk\b").unwrap();
        for table in [da::T, el::T, es::T, nl::T, uk::T] {
            for (key, value) in table.iter() {
                for found in re.find_iter(value) {
                    assert_eq!(found.as_str(), "RustDesk", "{key:?} => {value:?}");
                }
            }
        }
        let query = hbb_common::regex::Regex::new(r"\?(\w+)=").unwrap();
        for table in [ca::T, da::T, es::T, hr::T] {
            for key in ["id_input_tip", "web_id_input_tip"] {
                let value = table
                    .binary_search_by_key(&key, |&(k, _)| k)
                    .map(|i| table[i].1)
                    .unwrap_or("");
                if value.is_empty() {
                    continue;
                }
                assert!(value.contains("?key="), "{key:?} => {value:?}");
                assert!(value.contains("<id>@public"), "{key:?} => {value:?}");
                for found in query.captures_iter(value) {
                    assert_eq!(&found[1], "key", "{key:?} => {value:?}");
                }
            }
        }
    }

    proptest! {
        #[test]
        fn prop_extract_placeholder_roundtrip(
            prefix in "[^{}\n]{0,24}",
            inner in "[^{}\n]{0,24}",
            suffix in "[^{}\n]{0,24}",
        ) {
            let input = format!("{prefix}{{{inner}}}{suffix}");
            let (template, extracted) = extract_placeholder(&input);
            prop_assert_eq!(extracted.as_deref(), Some(inner.as_str()));
            let braced = format!("{{{inner}}}");
            prop_assert_eq!(template.replacen("{}", &braced, 1), input);
        }

        #[test]
        fn prop_resolve_lang_total_and_cjk_fallback_enforced(
            saved in prop_oneof![
                Just("".to_string()),
                Just("zh-cn".to_string()),
                Just("zh-tw".to_string()),
                Just("ja".to_string()),
                Just("ko".to_string()),
                Just("en".to_string()),
                Just("de".to_string()),
                "[a-zA-Z0-9_\\-\\.]{0,20}",
            ],
            locale in prop_oneof![
                Just("zh_CN".to_string()),
                Just("zh-Hant-HK".to_string()),
                Just("zh-Hans-HK".to_string()),
                Just("zh_MO".to_string()),
                Just("ja-JP".to_string()),
                Just("ko_KR".to_string()),
                Just("pt-BR".to_string()),
                Just("pt-PT".to_string()),
                Just("pt-AO".to_string()),
                Just("kk_KZ.UTF-8".to_string()),
                Just("ka_GE.UTF-8".to_string()),
                Just("no_NO.UTF-8".to_string()),
                Just("nn-NO".to_string()),
                Just("iw_IL".to_string()),
                Just("in_ID".to_string()),
                "[a-zA-Z0-9_\\-\\.]{0,24}",
            ],
            cjk_fallback in any::<bool>(),
        ) {
            let resolved = resolve_lang(&saved, &locale, cjk_fallback);
            if cjk_fallback {
                prop_assert!(!is_cjk_lang(&resolved), "cjk_fallback must never yield CJK lang: {resolved}");
            }
            if saved.is_empty() && !cjk_fallback {
                let low = locale.to_lowercase();
                if low == "kk_kz.utf-8" {
                    prop_assert_eq!(&resolved, "kz");
                } else if low == "ka_ge.utf-8" {
                    prop_assert_eq!(&resolved, "ge");
                } else if low == "iw_il" {
                    prop_assert_eq!(&resolved, "he");
                } else if low == "in_id" {
                    prop_assert_eq!(&resolved, "id");
                } else if low == "no_no.utf-8" || low == "nn-no" {
                    prop_assert_eq!(&resolved, "nb");
                } else if low == "zh-hant-hk" || low == "zh_mo" {
                    prop_assert_eq!(&resolved, "zh-tw");
                } else if low == "zh-hans-hk" {
                    prop_assert_eq!(&resolved, "zh-cn");
                } else if low == "pt-ao" || low == "pt-pt" {
                    prop_assert_eq!(&resolved, "pt-pt");
                } else if low == "pt-br" {
                    prop_assert_eq!(&resolved, "pt-br");
                }
            }
        }
    }
}
