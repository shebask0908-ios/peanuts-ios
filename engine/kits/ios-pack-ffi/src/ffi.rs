//! La C ABI que sustituye al JNI de Android (`include/PeanutsKits.h`):
//! mismas operaciones que `PnkNative` y sus JSON salvo las desviaciones
//! declaradas en `engine/kits/README.md` (errores saneados/truncados,
//! códigos nuevos, `pnk_caracteristicas` extra, versión 0.1.0 de la
//! librería), para llamarla desde Swift. Ninguna función descarga nada ni toca la red: trabaja sobre
//! archivos locales que el jugador ya permitió bajar o importó a mano.
//! Un kit es solo datos, nunca código; eso lo impone el verificador
//! `pnk-format`, no esta capa.
//!
//! Contrato de memoria: cada función que devuelve `char *` entrega una
//! cadena UTF-8 terminada en NUL que el llamante libera con `pnk_liberar`.
//! La única excepción es `pnk_version`, que apunta a texto estático y no se
//! libera. Ninguna función retiene los punteros recibidos tras volver, y un
//! pánico nunca cruza la frontera: se responde
//! `{"ok":false,"code":"panic",…}`.

use std::borrow::Cow;
use std::ffi::CString;
#[cfg(test)]
use std::ffi::CStr;
use std::os::raw::{c_char, c_int, c_longlong};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;

use pnk::ops::error_json;
use pnk_format::PnkError;

use crate::{
    caracteristicas_json, compile_profile_file, diferencia_kit, instalar_kit, oldkit, pack_version,
    trust, verificar_kit, verify_and_filter_feed_trusted,
    verify_and_filter_feed_with_trust, with_ok,
};

const MAX_TRUST_FILE_BYTES: usize = 4 << 20;

fn error_answer(code: &str, error: &str) -> String {
    serde_json::json!({"ok": false, "code": code, "error": sanear_texto_error(error)})
        .to_string()
}

/// El error que sale a Swift puede enseñarse/compartirse: sin
/// rutas absolutas (contenedor del jugador; los errores del
/// vendor traen dest/staging enteros) ni hex largo que pueda
/// ser material de clave, y sin controles que forjen líneas.
/// Invisible o espacio Unicode de la lista común: pack_ios
/// colapsa cada racha de estos a un espacio antes de buscar
/// la huella agrupada (r65).
fn es_colapsable(c: char) -> bool {
    matches!(c,
        '\u{0}'..='\u{1f}' | '\u{7f}'..='\u{9f}'
        | '\u{a0}' | '\u{ad}' | '\u{1680}' | '\u{180e}'
        | '\u{2000}'..='\u{200f}' | '\u{2028}' | '\u{2029}'
        | '\u{202a}'..='\u{202e}' | '\u{202f}' | '\u{205f}'
        | '\u{2060}' | '\u{2066}'..='\u{2069}' | '\u{3000}'
        | '\u{feff}' | '\u{34f}' | '\u{61c}' | '\u{115f}'
        | '\u{1160}' | '\u{17b4}' | '\u{17b5}'
        | '\u{180b}'..='\u{180d}' | '\u{2061}'..='\u{2064}'
        | '\u{206a}'..='\u{206f}' | '\u{3164}' | '\u{ffa0}'
        | '\u{fff9}'..='\u{fffb}' | '\u{e0001}'
        | '\u{e0020}'..='\u{e007f}')
}

fn redactar_hex_separado(texto: &str) -> String {
    // La racha de invisibles/espacios Unicode se colapsa a
    // un espacio, como pack_ios antes de su regex (r65):
    // sin colapsar, 33 NBSP o 100 ZWSP entre grupos eran un
    // separador de 33/100 caracteres y la huella salía
    // entera aquí y en C mientras pack_ios la redactaba.
    let normalizado: std::borrow::Cow<'_, str> =
        if texto.chars().any(es_colapsable) {
            let mut salida = String::with_capacity(texto.len());
            let mut en_racha = false;
            for c in texto.chars() {
                if es_colapsable(c) {
                    if !en_racha {
                        salida.push(' ');
                    }
                    en_racha = true;
                } else {
                    salida.push(c);
                    en_racha = false;
                }
            }
            std::borrow::Cow::Owned(salida)
        } else {
            std::borrow::Cow::Borrowed(texto)
        };
    let texto = &*normalizado;
    // Grupos de 2 a 32 hex (también mezclados) con el mismo
    // separador y 32+ hex en total: cerrar solo 2/4/8 dejaba
    // la misma huella en grupos de 3/6/16 entera, cerrar solo
    // una lista de separadores la dejaba con # @ % ~ = ^
    // (r45), cerrar solo un signo la dejaba con «aa: bb:…»,
    // «aa::bb», NBSP o separadores Unicode (·, –) y cerrar la
    // racha a 4 la dejaba con «aa:::::bb» o cinco espacios
    // (r47). El separador es una racha de 1 a 32 caracteres
    // no alfanuméricos ASCII (signos, espacios o el UTF-8 de
    // ·/–/NBSP), la misma en toda la huella, como pack_ios/C.
    // Caracteres, no bytes (r64): 17 «é» son 34 bytes y
    // contar bytes dejaba esa huella entera aquí y en C
    // mientras pack_ios la redactaba.
    let bytes = texto.as_bytes();
    let racha_hex = |j: usize| {
        let mut n = 0;
        while j + n < bytes.len() && bytes[j + n].is_ascii_hexdigit() {
            n += 1;
        }
        n
    };
    let mut salida = String::with_capacity(texto.len());
    let mut i = 0;
    while i < bytes.len() {
        // La racha solo se mide al principio de una racha:
        // medirla en cada posición reescaneaba hasta el
        // final de una racha larga y el saneado era O(n²)
        // (40 000 hex tardaban 1,75 s; el error TOML de un
        // kit.toml de 1 MiB ecoa la línea entera y llegaba
        // aquí vía json_call, r52).
        if i == 0 || !bytes[i - 1].is_ascii_hexdigit() {
            let primero = racha_hex(i);
            if (2..=32).contains(&primero) {
                let ini_sep = i + primero;
                // Hasta 128 bytes: 32 caracteres de 4 bytes.
                // Se cuentan los bytes que no son continuación
                // UTF-8, que en un &str son los caracteres.
                let mut sep_len = 0;
                let mut sep_caracteres = 0;
                while ini_sep + sep_len < bytes.len()
                    && !bytes[ini_sep + sep_len].is_ascii_alphanumeric()
                    && sep_len <= 128
                {
                    if bytes[ini_sep + sep_len] & 0xC0 != 0x80 {
                        sep_caracteres += 1;
                    }
                    sep_len += 1;
                }
                if (1..=32).contains(&sep_caracteres)
                    && sep_len <= 128
                    && ini_sep + sep_len < bytes.len()
                    && bytes[ini_sep + sep_len].is_ascii_hexdigit()
                {
                    let sep = &bytes[ini_sep..ini_sep + sep_len];
                    let (mut j, mut total, mut grupos) =
                        (ini_sep, primero, 1usize);
                    while bytes[j..].starts_with(sep) {
                        let grupo = racha_hex(j + sep_len);
                        if !(2..=32).contains(&grupo) {
                            break;
                        }
                        total += grupo;
                        grupos += 1;
                        j += sep_len + grupo;
                    }
                    if grupos >= 2 && total >= 32 {
                        salida.push_str("[redactado]");
                        i = j;
                        continue;
                    }
                }
            }
        }
        let resto = &texto[i..];
        let c = resto.chars().next().unwrap_or('\0');
        salida.push(c);
        i += c.len_utf8();
    }
    salida
}

/// Núcleo base64/base64url largo dentro de un token, con la
/// puntuación pegada fuera («clave <b64>.», «(<b64>)»,
/// «clave:<b64>»): exigir que el token entero fuera base64
/// dejaba esas formas enteras, mientras pack_ios redacta el
/// núcleo con su regex (r48). Mismo criterio que pack_ios:
/// 40+ sin el relleno y especial, relleno final o
/// mayúsculas+minúsculas+dígitos.
fn redactar_b64_largo(texto: &str) -> String {
    let bytes = texto.as_bytes();
    let es_b64 = |b: u8| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/' | b'-' | b'_' | b'=');
    let mut salida = String::with_capacity(texto.len());
    let mut i = 0;
    while i < bytes.len() {
        if es_b64(bytes[i]) {
            let inicio = i;
            while i < bytes.len() && es_b64(bytes[i]) {
                i += 1;
            }
            let run = &texto[inicio..i];
            let nucleo = run.trim_end_matches('=');
            if nucleo.len() >= 40
                && (run.bytes().any(|b| matches!(b, b'+' | b'/' | b'-' | b'_'))
                    || run.ends_with('=')
                    || (nucleo.bytes().any(|b| b.is_ascii_uppercase())
                        && nucleo.bytes().any(|b| b.is_ascii_lowercase())
                        && nucleo.bytes().any(|b| b.is_ascii_digit())))
            {
                salida.push_str("[redactado]");
            } else {
                salida.push_str(run);
            }
        } else {
            let c = texto[i..].chars().next().unwrap_or('\0');
            salida.push(c);
            i += c.len_utf8();
        }
    }
    salida
}

/// Saneado solo del prefijo que puede salir
/// (r181-08.3): redactar_hex_separado copiaba
/// el mensaje entero (un error TOML puede
/// ecoar ~1 MiB) y el bucle por tokens
/// cortaba a 2 048: trabajo y copia del
/// mensaje entero para enseñar 2 KiB. Se
/// sanea un prefijo acabado en blanco (sin
/// partir un token) y solo se acepta si la
/// salida ya pasa del tope con un margen
/// mayor que lo que una huella separada que
/// cruce el corte podría encogerla al
/// redactarse entera (grupos con total <32:
/// como mucho ~1 951 bytes emitidos; si ya
/// suma 32, el prefijo ya la redacta y solo
/// faltan 11 bytes de «[redactado]»); así
/// nada redactado se filtra ni cambia el
/// texto final. Si no llega, el prefijo
/// crece (paso doble) hasta el mensaje
/// entero, que es el camino de siempre.
pub(crate) fn sanear_texto_error(texto: &str) -> String {
    const PREFIJO: usize = 8192;
    const MARGEN: usize = 4096;
    if texto.len() <= PREFIJO {
        return sanear_texto_error_nucleo(texto).0;
    }
    let mut limite = PREFIJO;
    let mut paso = PREFIJO;
    loop {
        if limite >= texto.len() {
            return sanear_texto_error_nucleo(texto).0;
        }
        // Corte en el primer blanco desde el
        // límite, incluido: ningún token
        // queda partido entre prefijo y resto.
        let mut corte = limite;
        while !texto.is_char_boundary(corte) {
            corte += 1;
        }
        match texto[corte..].find(char::is_whitespace) {
            Some(i) => {
                let blanco = texto[corte + i..]
                    .chars()
                    .next()
                    .expect("blanco encontrado");
                corte += i + blanco.len_utf8();
            }
            None => {
                return sanear_texto_error_nucleo(texto).0;
            }
        }
        if corte >= texto.len() {
            return sanear_texto_error_nucleo(texto).0;
        }
        let (salida, largo) =
            sanear_texto_error_nucleo(&texto[..corte]);
        if largo > 2048 + MARGEN {
            return salida;
        }
        paso = paso.saturating_mul(2);
        limite = corte.saturating_add(paso);
    }
}

fn se_sanea_error(c: char) -> bool {
    c.is_control()
        || ('\u{200b}'..='\u{200f}').contains(&c)
        || matches!(c, '\u{00ad}' | '\u{180e}' | '\u{2060}' | '\u{feff}')
        || ('\u{202a}'..='\u{202e}').contains(&c)
        || ('\u{2066}'..='\u{2069}').contains(&c)
        // r50: ALM bidi, invisibles U+2061-2064,
        // formato obsoleto U+206A-206F, tags
        // U+E0001/E0020-E007F y demás invisibles
        // que escapaban a la lista común.
        || ('\u{180b}'..='\u{180d}').contains(&c)
        || ('\u{2061}'..='\u{2064}').contains(&c)
        || ('\u{206a}'..='\u{206f}').contains(&c)
        || ('\u{fff9}'..='\u{fffb}').contains(&c)
        || ('\u{e0020}'..='\u{e007f}').contains(&c)
        || matches!(c, '\u{034f}' | '\u{061c}' | '\u{115f}'
            | '\u{1160}' | '\u{17b4}' | '\u{17b5}'
            | '\u{3164}' | '\u{ffa0}' | '\u{e0001}')
        || c == '\u{2028}' || c == '\u{2029}'
}

/// Núcleo del saneado; devuelve también el
/// largo de la salida antes del tope de
/// 2 048, para juzgar el prefijo de arriba.
/// El bucle para pasado el tope más el
/// margen: lo anexado después del tope se
/// recorta igual al final, así que el texto
/// entregado es el mismo que parando en el
/// tope.
fn sanear_texto_error_nucleo(
    texto: &str,
) -> (String, usize) {
    // Huella con separadores que incluyen espacio/punto/
    // guion_bajo: por tokens cada grupo de dos escapaba.
    let texto = &redactar_hex_separado(texto);
    let mut salida = String::with_capacity(texto.len().min(2048));
    for token in texto.split_inclusive(char::is_whitespace) {
        let (nucleo, cola) = match token.find(char::is_whitespace) {
            Some(i) => token.split_at(i),
            None => (token, ""),
        };
        // Bidi/formato también: is_control solo cubre Cc y
        // un U+202E en el error invertía visualmente la
        // ficha, como ya sanean pack_ios y Swift.
        // Sin copia si el token ya viene
        // limpio (r193-08.9): el map +
        // collect asignaba una cadena
        // por token del error, también
        // sin controles ni invisibles,
        // que es lo normal. Con algo que
        // sanear manda el map de
        // siempre; mismo token limpio.
        let limpio: Cow<'_, str> =
            if nucleo.chars().any(se_sanea_error) {
                Cow::Owned(
                    nucleo
                        .chars()
                        .map(|c| {
                            if se_sanea_error(c) {
                                ' '
                            } else {
                                c
                            }
                        })
                        .collect(),
                )
            } else {
                Cow::Borrowed(nucleo)
            };
        // Ruta tras = o file:// o entre comillas/paréntesis:
        // el token no empieza por '/' y la ruta entera salía.
        let tras_igual = limpio
            .split_once('=')
            .map(|(_, resto)| resto)
            .unwrap_or(&limpio);
        // Recorte una vez (r193-08.9):
        // sin file:// se recortaba el
        // prefijo dos veces por token.
        let recortado = tras_igual
            .trim_start_matches(['(', '[', '{', '\'', '"', ':']);
        let sin_prefijo = recortado
            .strip_prefix("file://")
            .unwrap_or(recortado);
        // Ruta relativa con carpetas tambien: «var/mobile/
        // Containers/.../prod.keys» sin barra inicial salia
        // entera. Dos barras o mas en el token es una ruta,
        // no una version ni una fraccion.
        // Conteos y recorte una vez (r148-08.7):
        // un token ecoado enorme se reescaneaba
        // en cada matches()/trim_end_matches()
        // antes de que el tope de salida cortara.
        let barras = sin_prefijo.matches('/').count();
        let barras_inv = sin_prefijo.matches('\\').count();
        let sin_relleno = limpio.trim_end_matches('=');
        let ruta_relativa = !sin_prefijo.starts_with('/')
            && barras >= 2
            && sin_prefijo
                .chars()
                .next()
                .is_some_and(|c| c.is_alphanumeric() || c == '.' || c == '~');
        if (sin_prefijo.starts_with('/') && barras > 1)
            || ruta_relativa
            || barras_inv >= 2
        {
            // El basename también saneado: a/b/<64 hex> o
            // C:\\x\\<base64> lo copiaba crudo, como ya
            // redactaba C en la ruta absoluta.
            salida.push_str(&sanear_texto_error(
                sin_prefijo
                    .rsplit(['/', '\\'])
                    .next()
                    .unwrap_or("ruta"),
            ));
        } else if sin_relleno.len() >= 40
            && sin_relleno
                .chars()
                .all(|c| {
                    c.is_ascii_alphanumeric()
                        || matches!(c, '+' | '/' | '-' | '_')
                })
            && (limpio.chars().any(|c| matches!(c, '+' | '/' | '-' | '_'))
                || limpio.ends_with('=')
                || (limpio.chars().any(|c| c.is_ascii_uppercase())
                    && limpio.chars().any(|c| c.is_ascii_lowercase())
                    && limpio.chars().any(|c| c.is_ascii_digit())))
        {
            // Base64 largo (firma/clave ecoada): no es hex y
            // salia entero. Un token asi en un error no es
            // un nombre que el jugador necesite leer.
            salida.push_str("[redactado]");
        } else {
            // Hex con separadores (aa:bb:...): cada grupo de
            // dos escapaba a la racha de 32 y la huella/clave
            // salía entera.
            let mut limpio = redactar_b64_largo(&limpio);
            {
                let bytes = limpio.as_bytes();
                let mut i = 0;
                while i + 2 < bytes.len() {
                    let grupo = |j: usize| {
                        j + 1 < bytes.len()
                            && bytes[j].is_ascii_hexdigit()
                            && bytes[j + 1].is_ascii_hexdigit()
                    };
                    if grupo(i)
                        && (bytes[i + 2] == b':' || bytes[i + 2] == b'-')
                    {
                        let sep = bytes[i + 2];
                        let mut j = i;
                        let mut grupos = 0;
                        while grupo(j) {
                            grupos += 1;
                            j += 2;
                            if j < bytes.len() && bytes[j] == sep {
                                j += 1;
                            } else {
                                break;
                            }
                        }
                        if grupos >= 16 {
                            let fin = if j > i && bytes[j - 1] == sep {
                                j - 1
                            } else {
                                j
                            };
                            limpio = format!(
                                "{}[redactado]{}",
                                &limpio[..i],
                                &limpio[fin..]
                            );
                            break;
                        }
                    }
                    i += 1;
                }
            }
            let limpio = limpio.as_str();
            // Cualquier racha hex de 32+ dentro del token
            // (clave=<hex> escapaba: el recorte de no-hex se
            // paraba en las letras hex de «clave»).
            let mut resto = limpio;
            loop {
                let inicio = resto.find(|c: char| c.is_ascii_hexdigit());
                let Some(inicio) = inicio else {
                    salida.push_str(resto);
                    break;
                };
                let fin = resto[inicio..]
                    .find(|c: char| !c.is_ascii_hexdigit())
                    .map(|i| inicio + i)
                    .unwrap_or(resto.len());
                if fin - inicio >= 32 {
                    salida.push_str(&resto[..inicio]);
                    salida.push_str("[redactado]");
                } else {
                    salida.push_str(&resto[..fin]);
                }
                resto = &resto[fin..];
            }
        }
        // Cola normalizada a un espacio: la cruda llevaba
        // saltos y separadores Unicode que forjaban líneas.
        if !cola.is_empty() {
            salida.push(' ');
        }
        if salida.len() > 2048 + 4096 {
            break;
        }
    }
    let largo = salida.len();
    // Tope total sin partir un carácter.
    while salida.len() > 2048 {
        salida.pop();
    }
    (salida.trim_end().to_string(), largo)
}


/// Entrega el JSON como `char *` propio del llamante (liberar con
/// `pnk_liberar`). El JSON nunca lleva un NUL interior (serde lo escapa);
/// si aun así no cupiera, se responde el error fijo.
fn entregar(json: String) -> *mut c_char {
    match CString::new(json) {
        Ok(s) => s.into_raw(),
        Err(_) => CString::new(error_answer("json", "la respuesta no es texto válido"))
            .expect("fixed text has no NUL")
            .into_raw(),
    }
}

/// Una llamada de kit y su JSON; un pánico responde error, no cruza a Swift.
fn json_call(call: impl FnOnce() -> Result<String, PnkError>) -> *mut c_char {
    let json = catch_unwind(AssertUnwindSafe(|| {
        call().unwrap_or_else(|mut e| {
            e.message = sanear_texto_error(&e.message);
            error_json(&e)
        })
    }))
    .unwrap_or_else(|_| error_answer("panic", "fallo interno de la librería de kits"));
    entregar(json)
}

/// El texto de un argumento `const char *` UTF-8.
///
/// # Safety
/// `s` es NULL o apunta a una cadena UTF-8 terminada en NUL válida durante
/// la llamada, como declara `PeanutsKits.h`.
unsafe fn texto(s: *const c_char, nombre: &str) -> Result<String, PnkError> {
    unsafe { texto_con_tope(s, nombre, 1 << 20) }
}

/// Como [`texto`] con tope de bytes: el feed y los instalados son
/// JSON grandes legítimos, pero sin tope una cadena de gigabytes
/// se copiaba entera antes de poder rechazarla.
///
/// # Safety
/// Como [`texto`].
unsafe fn texto_con_tope(
    s: *const c_char,
    nombre: &str,
    maximo: usize,
) -> Result<String, PnkError> {
    if s.is_null() {
        return Err(PnkError::new(
            "argumento",
            format!("falta el argumento {nombre}"),
        ));
    }
    // Escaneo acotado al tope: CStr::from_ptr recorría
    // entera una cadena desbocada antes de poder rechazarla.
    // Leer hasta maximo es seguro: o hay NUL antes o el byte
    // en maximo existe y ya pasa del tope.
    let mut longitud = 0usize;
    while longitud <= maximo && unsafe { *s.add(longitud) } != 0 {
        longitud += 1;
    }
    if longitud > maximo {
        return Err(PnkError::new(
            "size",
            format!("{nombre} pasa de {maximo} bytes"),
        ));
    }
    let crudo = unsafe {
        std::slice::from_raw_parts(s.cast::<u8>(), longitud)
    };
    std::str::from_utf8(crudo)
        .map(str::to_string)
        .map_err(|_| {
            PnkError::new(
                "argumento",
                format!("{nombre} no es texto UTF-8 válido"),
            )
        })
}

/// Copia un documento de confianza opcional (NULL = ausente), con el mismo
/// tope de 4 MiB que el `byte[]` del JNI original.
///
/// # Safety
/// `datos` es NULL o apunta a `len` bytes válidos durante la llamada.
unsafe fn documento(
    datos: *const u8,
    len: usize,
    nombre: &str,
) -> Result<Option<Vec<u8>>, PnkError> {
    if datos.is_null() {
        if len == 0 {
            return Ok(None);
        }
        return Err(PnkError::new(
            "argumento",
            format!("{nombre} viene vacío pero con longitud"),
        ));
    }
    if len > MAX_TRUST_FILE_BYTES {
        return Err(PnkError::new("size", "el documento de confianza pasa de 4 MiB"));
    }
    Ok(Some(unsafe { std::slice::from_raw_parts(datos, len) }.to_vec()))
}

/// La versión de la librería (texto estático, no liberar).
#[unsafe(no_mangle)]
pub extern "C" fn pnk_version() -> *const c_char {
    const VERSION: &str = concat!(env!("CARGO_PKG_VERSION"), "\0");
    VERSION.as_ptr() as *const c_char
}

/// Qué declara esta app (versión, baselines, FEATURES iOS) en JSON.
#[unsafe(no_mangle)]
pub extern "C" fn pnk_caracteristicas() -> *mut c_char {
    json_call(|| Ok(caracteristicas_json()))
}

/// `PnkNative.nativeProbeKit`: qué es este `.pnk` y si se puede usar,
/// sin instalarlo. Incluye `missing` contra las FEATURES iOS.
///
/// # Safety
/// Como [`texto`]: `ruta_pnk` es NULL o UTF-8 terminado en NUL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_verificar(ruta_pnk: *const c_char) -> *mut c_char {
    // Lectura del cerrojo de confianza (r108-08.12):
    // también cuando entra el packer por ctypes, sin
    // pasar por el cerrojo de Swift, espera a que acabe
    // la sección de sincronizar en vez de juzgar el
    // tier con la confianza a medias.
    trust::con_cerrojo_lectura(|| {
        json_call(|| {
            let ruta = unsafe { texto(ruta_pnk, "ruta_pnk")? };
            verificar_kit(Path::new(&ruta))
        })
    })
}

/// `PnkNative.nativeInstallKit`: comprueba y desempaqueta el kit en
/// `directorio_destino`. `permitir_sin_firmar` distinto de 0 es el «sí»
/// explícito del jugador a un kit tier 2; sin él, un kit sin firmar se
/// rechaza. Nunca descarga: `ruta_pnk` ya está en local.
///
/// # Safety
/// Como [`texto`] para las dos rutas.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_instalar(
    ruta_pnk: *const c_char,
    directorio_destino: *const c_char,
    permitir_sin_firmar: c_int,
) -> *mut c_char {
    trust::con_cerrojo_lectura(|| {
        json_call(|| {
            let ruta = unsafe { texto(ruta_pnk, "ruta_pnk")? };
            let destino = unsafe { texto(directorio_destino, "directorio_destino")? };
            instalar_kit(
                Path::new(&ruta),
                Path::new(&destino),
                permitir_sin_firmar != 0,
            )
        })
    })
}

/// `PnkNative.nativeCompileProfile`: `profile/runtime.toml` -> `profile.bin`.
///
/// # Safety
/// Como [`texto`] para las dos rutas.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_compilar_perfil(
    ruta_runtime_toml: *const c_char,
    ruta_profile_bin: *const c_char,
) -> *mut c_char {
    json_call(|| {
        let rt = unsafe { texto(ruta_runtime_toml, "ruta_runtime_toml")? };
        let out = unsafe { texto(ruta_profile_bin, "ruta_profile_bin")? };
        compile_profile_file(Path::new(&rt), Path::new(&out))
    })
}

/// `PnkNative.nativeDiffKitImpact`: qué pasos de build pediría este kit
/// sobre el pack ya desempaquetado en `directorio_pack_actual`.
///
/// # Safety
/// Como [`texto`] para las dos rutas.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_diferencia(
    ruta_pnk: *const c_char,
    directorio_pack_actual: *const c_char,
) -> *mut c_char {
    trust::con_cerrojo_lectura(|| {
        json_call(|| {
            let ruta = unsafe { texto(ruta_pnk, "ruta_pnk")? };
            let actual = unsafe { texto(directorio_pack_actual, "directorio_pack_actual")? };
            diferencia_kit(Path::new(&ruta), Path::new(&actual))
        })
    })
}

/// `PnkNative.nativePnkFromFolder`: un kit zip viejo ya desempaquetado se
/// convierte en un `.pnk` sin firmar en el propio dispositivo.
///
/// # Safety
/// Como [`texto`] para las dos rutas.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_desde_carpeta(
    directorio: *const c_char,
    ruta_salida: *const c_char,
) -> *mut c_char {
    json_call(|| {
        let dir = unsafe { texto(directorio, "directorio")? };
        let out = unsafe { texto(ruta_salida, "ruta_salida")? };
        oldkit::pnk_from_folder(Path::new(&dir), Path::new(&out))
    })
}

/// `PnkNative.nativeSetTrust`: carga las claves raíz empaquetadas y los
/// documentos firmados de delegaciones/revocaciones. Sin esto, todo kit es
/// tier 2 y pide el «sí» del jugador, como en el original. Cada documento
/// es NULL (ausente) o bytes con su longitud, máximo 4 MiB.
///
/// # Safety
/// Como [`documento`] para los tres documentos.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_fijar_confianza(
    claves_raiz: *const u8,
    claves_raiz_len: usize,
    delegaciones: *const u8,
    delegaciones_len: usize,
    revocaciones: *const u8,
    revocaciones_len: usize,
    min_serial_delegaciones: c_longlong,
    min_serial_revocaciones: c_longlong,
) -> *mut c_char {
    trust::con_cerrojo_escritura(|| {
        json_call(|| {
            let root = unsafe { documento(claves_raiz, claves_raiz_len, "claves_raiz")? };
            let del = unsafe { documento(delegaciones, delegaciones_len, "delegaciones")? };
            let rev = unsafe { documento(revocaciones, revocaciones_len, "revocaciones")? };
            // Un serial negativo no es 0: recortarlo desactivaba la
            // protección anti-rollback sin decir nada.
            if min_serial_delegaciones < 0 || min_serial_revocaciones < 0 {
                return Err(PnkError::new(
                    "argumento",
                    "el serial mínimo de confianza no puede ser negativo",
                ));
            }
            trust::set_trust(
                root.as_deref(),
                del.as_deref(),
                rev.as_deref(),
                min_serial_delegaciones as u64,
                min_serial_revocaciones as u64,
            )
        })
    })
}

/// `PnkNative.nativeVerifyAndFilterFeed`: verifica la firma del feed ya
/// descargado (con permiso del jugador) y lo filtra contra las FEATURES
/// iOS y la ventana de baselines. No descarga nada.
///
/// # Safety
/// Como [`texto`] para los cuatro argumentos.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_verificar_feed(
    feed_json: *const c_char,
    firma_hex: *const c_char,
    clave_publica_hex: *const c_char,
    instalados_json: *const c_char,
) -> *mut c_char {
    trust::con_cerrojo_lectura(|| {
        json_call(|| {
            let feed = unsafe { texto_con_tope(feed_json, "feed_json", 16 << 20)? };
            let sig = unsafe { texto(firma_hex, "firma_hex")? };
            let pubkey = unsafe { texto(clave_publica_hex, "clave_publica_hex")? };
            let installed = unsafe { texto_con_tope(instalados_json, "instalados_json", 4 << 20)? };
            Ok(verify_and_filter_feed_trusted(
                &feed, &sig, &pubkey, &installed,
            ))
        })
    })
}

/// Verifica el feed contra una confianza candidata sin
/// activarla (r108-08.11): los documentos se juzgan contra
/// los suelos y lo ya aceptado, pero la confianza vigente
/// no se toca; solo si el feed pasa, el llamador la activa
/// con `pnk_fijar_confianza`. Documentos rechazados salen
/// con `code: "confianza_rechazada"`. No descarga nada.
///
/// # Safety
/// Como [`texto`] para los textos y [`documento`] para los
/// tres documentos.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_verificar_feed_con_confianza(
    feed_json: *const c_char,
    firma_hex: *const c_char,
    instalados_json: *const c_char,
    claves_raiz: *const u8,
    claves_raiz_len: usize,
    delegaciones: *const u8,
    delegaciones_len: usize,
    revocaciones: *const u8,
    revocaciones_len: usize,
    min_serial_delegaciones: c_longlong,
    min_serial_revocaciones: c_longlong,
) -> *mut c_char {
    trust::con_cerrojo_escritura(|| {
        json_call(|| {
            let feed = unsafe { texto_con_tope(feed_json, "feed_json", 16 << 20)? };
            let sig = unsafe { texto(firma_hex, "firma_hex")? };
            let installed = unsafe { texto_con_tope(instalados_json, "instalados_json", 4 << 20)? };
            let root = unsafe { documento(claves_raiz, claves_raiz_len, "claves_raiz")? };
            let del = unsafe { documento(delegaciones, delegaciones_len, "delegaciones")? };
            let rev = unsafe { documento(revocaciones, revocaciones_len, "revocaciones")? };
            if min_serial_delegaciones < 0 || min_serial_revocaciones < 0 {
                return Err(PnkError::new(
                    "argumento",
                    "el serial mínimo de confianza no puede ser negativo",
                ));
            }
            Ok(verify_and_filter_feed_with_trust(
                &feed,
                &sig,
                &installed,
                root.as_deref(),
                del.as_deref(),
                rev.as_deref(),
                min_serial_delegaciones as u64,
                min_serial_revocaciones as u64,
            ))
        })
    })
}

/// Toma el cerrojo de la transacción de confianza en
/// escritura para una sección entera (r108-08.12): quien
/// aplica/juzga/guardar en secuencia desde Swift lo
/// mantiene y ningún juicio suelto —el packer por ctypes
/// incluido— entra a mitad. Recursivo por hilo; cada
/// tomar pide su `pnk_soltar_cerrojo_confianza` en el
/// mismo hilo.
#[unsafe(no_mangle)]
pub extern "C" fn pnk_tomar_cerrojo_confianza() {
    trust::tomar_cerrojo_confianza();
}

/// Suelta una toma de `pnk_tomar_cerrojo_confianza`.
#[unsafe(no_mangle)]
pub extern "C" fn pnk_soltar_cerrojo_confianza() {
    trust::soltar_cerrojo_confianza();
}

/// `PnkNative.nativeGpu`, adaptado: la GPU Apple y Metal, sin driver de
/// terceros que nombrar.
///
/// # Safety
/// Como [`texto`]: `nombre_gpu` es NULL o UTF-8 terminado en NUL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_gpu_metal(nombre_gpu: *const c_char) -> *mut c_char {
    json_call(|| {
        let nombre = unsafe { texto_con_tope(nombre_gpu, "nombre_gpu", 512)? };
        Ok(with_ok(crate::gpu_metal_json(&nombre)))
    })
}

/// Libera un JSON devuelto por cualquier `pnk_*` (nunca `pnk_version`).
/// NULL no hace nada.
///
/// # Safety
/// `json` es NULL o un puntero devuelto por esta librería y aún no liberado.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn pnk_liberar(json: *mut c_char) {
    if !json.is_null() {
        drop(unsafe { CString::from_raw(json) });
    }
}

/// La versión también como texto Rust, para tests del propio crate.
pub fn version() -> &'static str {
    pack_version()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn la_c_abi_responde_json_y_se_libera() {
        let v = unsafe { CStr::from_ptr(pnk_version()) }.to_str().unwrap();
        assert_eq!(v, pack_version());
        let json = pnk_caracteristicas();
        assert!(!json.is_null());
        let text = unsafe { CStr::from_ptr(json) }.to_str().unwrap().to_string();
        assert!(text.contains("\"gfx.metal\""), "{text}");
        assert!(text.contains("\"companion.panel\""), "{text}");
        unsafe { pnk_liberar(json) };
        unsafe { pnk_liberar(std::ptr::null_mut()) };
    }

    #[test]
    fn el_error_no_lleva_rutas_ni_hex_largo() {
        let saneado = sanear_texto_error(
            "no se pudo escribir /private/var/mobile/Containers/Data/prod.keys: \
             clave 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
        );
        assert!(!saneado.contains("/private"), "{saneado}");
        assert!(saneado.contains("prod.keys"), "{saneado}");
        assert!(saneado.contains("[redactado]"), "{saneado}");
        assert_eq!(sanear_texto_error("fallo en /a/b/kit.pnk"), "fallo en kit.pnk");
        // Ruta entre paréntesis y bidi: no salen tal cual.
        let saneado = sanear_texto_error(
            "fallo (/private/var/mobile/kit.pnk) \u{202e}otro",
        );
        assert!(!saneado.contains("/private"), "{saneado}");
        assert!(!saneado.contains('\u{202e}'), "{saneado}");
        // Ruta tras = y hex tras clave= tampoco salen, y la
        // cola con salto se normaliza a un espacio.
        let saneado = sanear_texto_error(
            "destino=/private/var/mobile/kit.pnk\nclave=0123456789abcdef0123456789abcdef",
        );
        assert!(!saneado.contains("/private"), "{saneado}");
        assert!(!saneado.contains("0123456789abcdef"), "{saneado}");
        assert!(!saneado.contains('\n'), "{saneado}");
        // Ruta relativa, huella con separadores y base64 largo.
        let saneado = sanear_texto_error(
            "en var/mobile/Containers/Data/prod.keys huella \
             aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99 \
             firma dGVzdA==",
        );
        assert!(!saneado.contains("var/mobile"), "{saneado}");
        assert!(!saneado.contains("aa:bb"), "{saneado}");
        let b64 = "aB3+".repeat(12);
        let saneado = sanear_texto_error(&format!("clave {b64}"));
        assert!(!saneado.contains(&b64), "{saneado}");
        // Base64url, huella con espacios/puntos y ruta Windows.
        let b64url = "aB3-".repeat(12);
        assert!(!sanear_texto_error(&format!("clave {b64url}"))
            .contains(&b64url));
        // Base64 no hex con puntuación pegada (punto final de
        // frase, paréntesis, clave:, basename de ruta): el
        // token entero no era base64 y salía entero, mientras
        // pack_ios redacta el núcleo (r48).
        let b64nh = "gH7+".repeat(12);
        for forma in [
            format!("clave {b64nh}."),
            format!("clave ({b64nh})"),
            format!("clave:{b64nh}."),
            format!("en a/b/{b64nh}"),
        ] {
            assert!(!sanear_texto_error(&forma).contains(&b64nh), "{forma}");
        }
        let huella = vec!["aa"; 16].join(" ");
        assert!(!sanear_texto_error(&format!("huella {huella}"))
            .contains("aa aa"));
        let huella = vec!["aa"; 16].join(".");
        assert!(!sanear_texto_error(&format!("huella {huella}"))
            .contains("aa.aa"));
        let saneado =
            sanear_texto_error(r"en C:\Users\sebas\prod.keys");
        assert!(!saneado.contains("Users"), "{saneado}");
        // Huella en grupos de 4 y basename hex de ruta relativa.
        let huella4 = vec!["abcd"; 8].join(":");
        assert!(!sanear_texto_error(&format!("huella {huella4}"))
            .contains("abcd"));
        let hex64 = "ab".repeat(32);
        assert!(!sanear_texto_error(&format!("en a/b/{hex64}"))
            .contains(&hex64));
        assert!(!sanear_texto_error("clave\u{200b}oculta")
            .contains('\u{200b}'));
        // r50: ALM bidi, tag invisible y formato obsoleto
        // tampoco salen (escapaban a la lista común).
        for forma in ["clave\u{061c}oculta", "clave\u{e0041}oculta",
                      "clave\u{206a}oculta", "clave\u{2061}oculta",
                      "clave\u{3164}oculta", "clave\u{9b}oculta"] {
            let saneado = sanear_texto_error(forma);
            assert_eq!(saneado, "clave oculta", "{forma:?} -> {saneado:?}");
        }
        // Grupos de 3/6/16 y separadores ; | ,: la misma
        // huella con otra agrupación tampoco sale.
        for (grupo, veces, sep) in
            [("abc", 11, ";"), ("abcdef", 6, "|"), ("0123456789abcdef", 2, ","),
             ("a1b2c3d4", 8, "#"), ("a1b2c3d4", 8, "@"),
             ("a1b2c3d4", 8, "~"), ("a1b2c3d4", 8, "="),
             // Separador de varios signos/espacios o Unicode
             // y NBSP: la misma huella tampoco sale (r46).
             ("a1", 32, ": "), ("a1", 32, "::"),
             ("a1b2c3d4", 8, "\u{a0}"), ("a1", 32, "·"),
             ("abcd", 8, "–"), ("a1b2c3d4", 8, " - "),
             // Separador de más de 4 signos/espacios: la
             // misma huella tampoco sale (r47).
             ("a1b2c3d4", 8, ":::::"), ("a1b2c3d4", 8, "     "),
             ("a1b2c3d4", 8, " : : ")]
        {
            let huella = vec![grupo; veces].join(sep);
            assert!(
                !sanear_texto_error(&format!("huella {huella}"))
                    .contains(grupo),
                "{huella}"
            );
        }
        // Grupos mezclados (10:10:12…) tampoco salen, y el
        // texto normal con fechas no se redacta.
        let huella = "0123456789:abcdef0123:456789abcdef:\
                      0123456789:abcdef0123:456789abcdef";
        assert!(!sanear_texto_error(&format!("huella {huella}"))
            .contains("0123456789"));
        assert_eq!(
            sanear_texto_error("kit #1234 de 2026-12-28"),
            "kit #1234 de 2026-12-28"
        );
        // El tope del separador cuenta caracteres, no bytes
        // (r64): 17 «é» son 17 caracteres y 34 bytes; contar
        // bytes dejaba la huella entera aquí y en C mientras
        // pack_ios, que cuenta caracteres, la redactaba.
        for sep in ["é".repeat(17), "é".repeat(32),
                    "\u{a0}".repeat(17), "😀".repeat(9)] {
            let huella = format!("{}{sep}{}", "a".repeat(16),
                                 "b".repeat(16));
            assert_eq!(
                sanear_texto_error(&format!("huella {huella}")),
                "huella [redactado]",
                "{huella}"
            );
        }
        // La racha de invisibles/espacios Unicode se
        // colapsa a un espacio antes de la huella agrupada
        // (r65): 33 NBSP/ZWSP redactaban en pack_ios y
        // salían enteros aquí y en C, que contaban cada
        // invisible como un carácter del separador.
        for huella in [
            format!("{}{}{}", "a".repeat(16),
                    "\u{a0}".repeat(33), "b".repeat(16)),
            format!("{}{}{}", "a".repeat(16),
                    "\u{200b}".repeat(100), "b".repeat(16)),
            format!("{}{}{}{}", "a".repeat(16),
                    "\u{a0}".repeat(20), ":".repeat(20),
                    "b".repeat(16)),
            format!("{}{}{}{}{}", "a".repeat(16),
                    "\u{a0}".repeat(40), "b".repeat(16),
                    "\u{200b}".repeat(40), "c".repeat(16)),
        ] {
            assert_eq!(
                sanear_texto_error(&format!("huella {huella}")),
                "huella [redactado]",
                "{huella}"
            );
        }
        // Huella agrupada como basename o con barras de
        // separador (r66): aquí ya se redactaba antes que la
        // ruta; en C el basename agrupado salía entero y en
        // pack_ios la ruta enseñaba la última mitad.
        for forma in [
            format!("en a/b/{}:{}", "a".repeat(16), "b".repeat(16)),
            format!("en /a/b/{}:{}", "a".repeat(16), "b".repeat(16)),
            format!("huella {}", vec!["a".repeat(16); 3].join("/")),
        ] {
            let saneado = sanear_texto_error(&format!("{forma} fallo"));
            assert!(!saneado.contains(&"a".repeat(16)),
                    "{forma} -> {saneado}");
        }
        // Palabra hex antes de la huella (r67): aquí ya se
        // redactaba avanzando carácter a carácter; en
        // pack_ios la coincidencia corta («ac aa», «cafe
        // <16>») se consumía y la huella salía entera.
        for forma in [
            format!("mac {} fin",
                    ["aa", "bb", "cc", "dd", "ee", "ff", "00",
                     "11", "22", "33", "44", "55", "66", "77",
                     "88", "99"].join(":")),
            format!("cafe {}:{} fin", "a".repeat(16),
                    "b".repeat(16)),
            format!("en cafe/{}:{} fallo", "a".repeat(16),
                    "b".repeat(16)),
        ] {
            let saneado = sanear_texto_error(&forma);
            assert!(saneado.contains("[redactado]"),
                    "{forma} -> {saneado}");
            assert!(!saneado.contains(&"a".repeat(16)),
                    "{forma} -> {saneado}");
        }
        // Ruta tras puntuación pegada (; , < |): el token no
        // empieza por '/' ni por letra y la ruta entera salía,
        // mientras pack_ios y el backend C dejan el basename
        // (r49).
        for forma in [
            "error;/private/var/mobile/Containers/prod.keys",
            "error,/private/var/mobile/kit.pnk",
            "error</private/var/mobile/kit.pnk>",
            "error;var/mobile/Containers/prod.keys",
            "error|/private/var/mobile/kit.pnk",
        ] {
            let saneado = sanear_texto_error(forma);
            assert!(!saneado.contains("/private"), "{forma} -> {saneado}");
            assert!(!saneado.contains("var/mobile"), "{forma} -> {saneado}");
        }
    }

    #[test]
    fn un_argumento_nulo_es_error_json_no_crash() {
        let json = unsafe { pnk_verificar(std::ptr::null()) };
        let text = unsafe { CStr::from_ptr(json) }.to_str().unwrap().to_string();
        assert!(text.starts_with("{\"ok\":false,"), "{text}");
        unsafe { pnk_liberar(json) };
    }
}
