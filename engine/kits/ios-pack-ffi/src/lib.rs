//! La librería Rust de kits de la app iOS, `libpeanuts_kits.a`: lee,
//! comprueba e instala kits `.pnk` (pnk-kits.md del original) a través de
//! los crates `pnk`. Fork de `crates/android-pack-jni` de Peanuts Native
//! 0.2.3-1 sin la capa JNI: la lógica (`trust`, `oldkit`, `feed` y las
//! funciones de este módulo) es la del original y la frontera con Swift es
//! la C ABI de `ffi.rs` / `include/PeanutsKits.h`, con los JSON de
//! `PnkNative` en Android salvo las desviaciones declaradas en
//! `engine/kits/README.md`:
//! `{"ok":false,"code":…,"error":…}` cuando algo falla.
//!
//! Reglas del original, intactas: un kit es solo datos, nunca código (un
//! `.py` dentro = kit rechazado, aunque venga firmado); `patches.tsv` solo
//! lo cambia un kit firmado; un kit sin firmar (tier 2) solo se instala con
//! el «sí» explícito del jugador; y nada se descarga aquí dentro — esta
//! librería no toca la red, solo archivos que la app ya tiene en local
//! porque el jugador permitió bajarlos o los importó a mano.

pub mod feed;
pub mod ffi;
pub mod oldkit;
pub mod trust;

use std::path::Path;

use pnk::AppSupport;
use pnk::ops::{self as kit_ops, to_json_string};
use pnk_format::{BaselineWindow, PnkError, TrustPolicy};

/// La versión de la librería: la del workspace (`engine/kits/Cargo.toml`).
pub fn pack_version() -> &'static str {
    env!("CARGO_PKG_VERSION")
}

/// La ventana de baselines de la app `[F .. E]` (`packer/env_switches.py`
/// `window()` del original): F la época más nueva de un default gate
/// retirado, E la más nueva de cualquiera. Un kit con `engine_baseline`
/// sobre E necesita una app más nueva; bajo F cuenta con defaults que ya no
/// existen. Los mismos valores que Android 0.2.3-1: la época es del motor y
/// de los perfiles, no de la plataforma.
pub const EPOCH_FLOOR: u32 = 0;
pub const EPOCH_CURRENT: u32 = 3;

/// Lo que esta app sabe hacer y un kit puede pedir en su `[abi] needs`. Un
/// kit que nombre algo que no está aquí espera a una app más nueva, se llame
/// como se llame esta versión; un nombre nunca se quita ni cambia de
/// significado (pnk-kits.md, «What a kit needs of the app»).
///
/// Adaptación iOS (audit/kits-packer.md §2 y §6): se heredan las dos del
/// original y se declaran los equivalentes de plataforma — gráficos Metal
/// (no Vulkan/Turnip) y companion como panel dentro del juego (no segunda
/// pantalla). LSFG no tiene equivalente iOS y queda fuera. Un kit que pida
/// `gfx.vulkan`, `driver.turnip`, `gfx.lsfg` o `companion.second-screen`
/// sale en `missing` al verificar y no se instala: se rechaza explicando
/// qué falta, no se finge que funciona.
pub const FEATURES: &[&str] = &[
    "kit.options",
    "kit.recommend",
    "gfx.metal",
    "companion.panel",
];

/// Lo que el original Android puede declarar y esta app no: se nombra para
/// que la ficha del kit explique el rechazo en español, no para aceptarlo.
pub const FEATURES_NO_IOS: &[&str] = &[
    "gfx.vulkan",
    "driver.turnip",
    "gfx.lsfg",
    "companion.second-screen",
];

fn app_support() -> AppSupport<'static> {
    AppSupport::new(EPOCH_FLOOR, EPOCH_CURRENT, FEATURES)
}

/// Motivo de un fallo de E/S en español (r206-08.1): el
/// `{e}` de `io::Error` sale en inglés («No such file or
/// directory (os error 2)») en medio del aviso en español
/// que Swift enseña tal cual. Solo el tipo, sin ruta.
pub(crate) fn motivo_io_es(e: &std::io::Error) -> &'static str {
    use std::io::ErrorKind;
    // ENOSPC/EDQUOT de Darwin: sin espacio no es un
    // genérico, es lo que el jugador puede arreglar.
    if matches!(e.raw_os_error(), Some(28) | Some(69)) {
        return "no queda espacio libre en el iPhone";
    }
    match e.kind() {
        ErrorKind::NotFound => "ya no está donde estaba",
        ErrorKind::PermissionDenied => "iOS no dio permiso",
        ErrorKind::AlreadyExists => "ya existe",
        ErrorKind::InvalidData | ErrorKind::InvalidInput => {
            "los datos no son válidos"
        }
        ErrorKind::Interrupted | ErrorKind::WouldBlock => {
            "se interrumpió; inténtalo otra vez"
        }
        _ => "iOS lo rechazó",
    }
}

/// Temporales de una sesión muerta a mitad (copia de kit,
/// profile.bin, .pnk convertido): sin poda quedaban junto al
/// destino para siempre, hasta 64-256 MB cada uno. Solo los
/// de otro proceso y con más de una hora: uno vivo de otra
/// instalación en curso no se toca.
/// Pid/seq de un temporal nuestro o del vendor: decimal
/// canónico (sin ceros a la izquierda), pid de proceso real
/// y seq que cabe en el contador. Un .pnk-copia-0-1 o
/// -000123-999... no es de ningún proceso y no se poda.
fn pid_seq_temporal(resto: &str, permitir_propio: bool) -> bool {
    let Some((pid, seq)) = resto.split_once('-') else {
        return false;
    };
    let canonico = |v: &str| {
        !v.is_empty()
            && v.bytes().all(|b| b.is_ascii_digit())
            && (v.len() == 1 || !v.starts_with('0'))
    };
    canonico(pid)
        && canonico(seq)
        // Seq del contador u64 de verdad: 19 dígitos por
        // encima de u64::MAX no salió de ningún contador y
        // no se poda como temporal de otro proceso.
        && seq.parse::<u64>().is_ok()
        && pid
            .parse::<u32>()
            .is_ok_and(|n| n >= 1 && n <= i32::MAX as u32)
        && (permitir_propio
            || pid.parse::<u32>().ok() != Some(std::process::id()))
}

pub(crate) fn podar_temporales(padre: &Path, prefijo: &str) {
    let Ok(entradas) = std::fs::read_dir(padre) else {
        return;
    };
    for entrada in entradas.flatten() {
        let nombre = entrada.file_name();
        let Some(resto) = nombre.to_str().and_then(|n| n.strip_prefix(prefijo))
        else {
            continue;
        };
        if !pid_seq_temporal(resto, false) {
            continue;
        }
        // symlink_metadata, no entrada.metadata()
        // (r215-08.1): DirEntry::metadata sigue el
        // enlace, así que el !is_symlink() de abajo
        // era código muerto y un enlace con nombre
        // de temporal a un archivo viejo se podaba
        // por la fecha del destino, no por la suya.
        let Ok(meta) = std::fs::symlink_metadata(entrada.path())
        else {
            continue;
        };
        let vieja = meta
            .modified()
            .ok()
            .and_then(|m| m.elapsed().ok())
            .is_some_and(|e| e.as_secs() > 3600);
        if vieja && meta.is_file() && !meta.file_type().is_symlink() {
            let _ = std::fs::remove_file(entrada.path());
        }
    }
}

/// Identidad (dispositivo, inodo) de un temporal recién creado:
/// si entre crearlo y usarlo alguien lo cambia por un enlace u
/// otro archivo, el rename/instalación no debe seguirlo.
#[cfg(unix)]
pub(crate) fn identidad_temporal(ruta: &Path) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    std::fs::symlink_metadata(ruta)
        .ok()
        .filter(|m| m.is_file())
        .map(|m| (m.dev(), m.ino()))
}

#[cfg(not(unix))]
pub(crate) fn identidad_temporal(ruta: &Path) -> Option<(u64, u64)> {
    std::fs::symlink_metadata(ruta)
        .ok()
        .filter(|m| m.is_file())
        .map(|_| (0, 0))
}

pub(crate) fn temporal_intacto(ruta: &Path, identidad: Option<(u64, u64)>) -> bool {
    identidad.is_some() && identidad_temporal(ruta) == identidad
}

/// La identidad no ve una escritura en el sitio (mismo
/// inodo): la copia verificada se compara por huella antes
/// de instalar/comparar, o un kit cambiado en su temporal
/// se instalaba con la política/ficha del de antes.
fn temporal_con_huella(ruta: &Path, huella: &str) -> bool {
    crate::trust::read_kit(ruta)
        .is_ok_and(|bytes| pnk_format::sha256_hex(&bytes) == huella)
}

/// El instalador del vendor crea su staging con nombre
/// predecible (.pnk-install-<pid>-<seq>) y create_dir_all: un
/// enlace plantado con ese nombre hacía que desempaquetara el
/// kit fuera del destino. Los enlaces con ese patrón se retiran
/// antes de instalar (una carpeta real de otro proceso, no).
/// Staging/respaldo del vendor de una sesión muerta a mitad de
/// instalar: podar_temporales solo retira archivos y
/// retirar_staging_enlace solo enlaces, así que las carpetas
/// .pnk-install-*/.pnk-bak-* (hasta el kit entero) quedaban
/// junto al destino para siempre. Solo otro proceso y >1 h,
/// como los temporales.
fn podar_staging_vendor(padre: &Path) {
    let Ok(entradas) = std::fs::read_dir(padre) else {
        return;
    };
    for entrada in entradas.flatten() {
        let nombre = entrada.file_name();
        let Some(nombre) = nombre.to_str() else { continue };
        let Some(resto) = nombre
            .strip_prefix(".pnk-install-")
            .or_else(|| nombre.strip_prefix(".pnk-bak-"))
        else {
            continue;
        };
        if !pid_seq_temporal(resto, false) {
            continue;
        }
        // symlink_metadata, no entrada.metadata()
        // (r215-08.1): DirEntry::metadata sigue el
        // enlace, así que el !is_symlink() de abajo
        // era código muerto y un enlace con nombre
        // de staging a una carpeta vieja se podaba
        // por la fecha del destino, no por la suya.
        let Ok(meta) = std::fs::symlink_metadata(entrada.path())
        else { continue };
        let vieja = meta
            .modified()
            .ok()
            .and_then(|m| m.elapsed().ok())
            .is_some_and(|e| e.as_secs() > 3600);
        if vieja && meta.is_dir() && !meta.file_type().is_symlink() {
            let _ = std::fs::remove_dir_all(entrada.path());
        }
    }
}

fn retirar_staging_enlace(padre: &Path) {
    let Ok(entradas) = std::fs::read_dir(padre) else {
        return;
    };
    for entrada in entradas.flatten() {
        let nombre = entrada.file_name();
        let Some(nombre) = nombre.to_str() else { continue };
        // Solo el patrón pid-seq del vendor: un enlace del
        // usuario .pnk-install-mio no se retira como staging.
        let resto = nombre
            .strip_prefix(".pnk-install-")
            .or_else(|| nombre.strip_prefix(".pnk-bak-"));
        if resto.is_some_and(|r| pid_seq_temporal(r, true))
            && entrada
                .file_type()
                .is_ok_and(|t| t.is_symlink())
        {
            let _ = std::fs::remove_file(entrada.path());
        }
    }
}

pub(crate) fn app_baseline_window() -> BaselineWindow {
    BaselineWindow::new(EPOCH_FLOOR, EPOCH_CURRENT)
}

/// `{"ok":true,…}`: los campos del resultado `pnk` tras la bandera que la
/// app lee primero.
pub(crate) fn with_ok(mut json: String) -> String {
    // Solo un objeto JSON entero: un texto que empieza por
    // { sin cerrar salía con ok:true delante de basura.
    if !json.ends_with('}') || !json.starts_with('{') {
        return json;
    }
    // Ya trae ok: anteponer otro dejaba claves duplicadas
    // (Swift se queda con la última, el packer las rechaza).
    // ok en cualquier clave de primer nivel, no solo la
    // primera: {"a":1,"ok":false} recibía otro ok delante
    // y las claves duplicadas volvían. Sin parsear el JSON
    // entero a Value (r181-08.10): se escanean las claves
    // de primer nivel saltando valores (cadenas con sus
    // escapes y anidados) sin asignar; un "ok" dentro de
    // un texto o anidado no cuenta, como al parsear.
    if trae_ok_primer_nivel(&json) {
        return json;
    }
    // Antepuesto en el sitio, sin copiar el
    // resto a otra cadena con format!.
    if json == "{}" {
        json.insert_str(1, "\"ok\":true");
    } else {
        json.insert_str(1, "\"ok\":true,");
    }
    json
}

/// ¿Trae «ok» como clave de primer nivel?
/// Escaneo acotado a la estructura: claves
/// de primer nivel una a una y valores
/// saltados sin parsearlos. Ante algo que
/// no casa con la forma de un objeto JSON
/// se responde que no, como el parseo que
/// fallaba y dejaba anteponer el ok.
fn trae_ok_primer_nivel(json: &str) -> bool {
    let bytes = json.as_bytes();
    let mut i = 0usize;
    let saltar_blancos = |i: &mut usize| {
        while *i < bytes.len()
            && matches!(bytes[*i], b' ' | b'\t' | b'\n' | b'\r')
        {
            *i += 1;
        }
    };
    // Salta una cadena JSON desde su comilla
    // inicial; devuelve si es exactamente
    // «ok» ya desescapada y deja i tras la
    // comilla final. None si no cierra.
    fn saltar_cadena(
        bytes: &[u8],
        i: &mut usize,
    ) -> Option<bool> {
        if bytes.get(*i) != Some(&b'"') {
            return None;
        }
        *i += 1;
        // «ok» desescapado, sin asignar: se
        // cuentan los caracteres y se guardan
        // los dos primeros.
        let mut cuenta = 0usize;
        let mut primeros = [0u32; 2];
        let mut anotar = |c: u32| {
            if cuenta < 2 {
                primeros[cuenta] = c;
            }
            cuenta += 1;
        };
        loop {
            let b = *bytes.get(*i)?;
            match b {
                b'"' => {
                    *i += 1;
                    return Some(
                        cuenta == 2
                            && primeros == [b'o' as u32, b'k' as u32],
                    );
                }
                b'\\' => {
                    let escape = *bytes.get(*i + 1)?;
                    *i += 2;
                    match escape {
                        b'"' => anotar(b'"' as u32),
                        b'\\' => anotar(b'\\' as u32),
                        b'/' => anotar(b'/' as u32),
                        b'b' => anotar(8),
                        b'f' => anotar(12),
                        b'n' => anotar(b'\n' as u32),
                        b'r' => anotar(b'\r' as u32),
                        b't' => anotar(b'\t' as u32),
                        b'u' => {
                            let hex = bytes.get(*i..*i + 4)?;
                            let mut valor = 0u32;
                            for h in hex {
                                valor = valor * 16
                                    + (*h as char).to_digit(16)?;
                            }
                            *i += 4;
                            // Pareja sustituta: un
                            // carácter fuera del BMP,
                            // nunca «o» ni «k».
                            let pareja = (0xD800..0xDC00)
                                .contains(&valor)
                                && bytes.get(*i) == Some(&b'\\')
                                && bytes.get(*i + 1) == Some(&b'u')
                                && bytes
                                    .get(*i + 2..*i + 6)
                                    .is_some_and(|hex| {
                                        hex.iter().all(|h| {
                                            (*h as char)
                                                .is_ascii_hexdigit()
                                        })
                                    });
                            if pareja {
                                *i += 6;
                                anotar(0x110000);
                            } else {
                                anotar(valor);
                            }
                        }
                        _ => return None,
                    }
                }
                _ => {
                    // Carácter UTF-8 entero: su
                    // primer byte manda el largo;
                    // para «ok» solo importa si es
                    // o/k ASCII de un byte.
                    let largo = if b < 0x80 {
                        1
                    } else if b >= 0xF0 {
                        4
                    } else if b >= 0xE0 {
                        3
                    } else {
                        2
                    };
                    if *i + largo > bytes.len() {
                        return None;
                    }
                    anotar(if largo == 1 {
                        b as u32
                    } else {
                        0x110000
                    });
                    *i += largo;
                }
            }
        }
    }
    saltar_blancos(&mut i);
    if bytes.get(i) != Some(&b'{') {
        return false;
    }
    i += 1;
    loop {
        saltar_blancos(&mut i);
        match bytes.get(i) {
            Some(b'}') => return false,
            Some(b'"') => {}
            _ => return false,
        }
        let Some(es_ok) = saltar_cadena(bytes, &mut i) else {
            return false;
        };
        if es_ok {
            return true;
        }
        saltar_blancos(&mut i);
        if bytes.get(i) != Some(&b':') {
            return false;
        }
        i += 1;
        // Saltar el valor sin parsearlo:
        // cadenas enteras y anidados por
        // profundidad; un primitivo acaba en
        // coma o llave de primer nivel.
        let mut profundidad = 0usize;
        loop {
            saltar_blancos(&mut i);
            match bytes.get(i) {
                None => return false,
                Some(b'"') => {
                    if saltar_cadena(bytes, &mut i).is_none() {
                        return false;
                    }
                }
                Some(b'{') | Some(b'[') => {
                    profundidad += 1;
                    i += 1;
                }
                Some(b'}') | Some(b']') => {
                    if profundidad == 0 {
                        return false;
                    }
                    profundidad -= 1;
                    i += 1;
                    if profundidad == 0 {
                        break;
                    }
                }
                Some(b',') => {
                    if profundidad == 0 {
                        break;
                    }
                    i += 1;
                }
                Some(_) => {
                    // Primitivo o signo de un
                    // anidado: hasta el siguiente
                    // separador estructural.
                    while let Some(b) = bytes.get(i) {
                        if matches!(
                            b,
                            b',' | b'}' | b']' | b'"'
                                | b'{' | b'[' | b' '
                                | b'\t' | b'\n' | b'\r'
                        ) {
                            break;
                        }
                        i += 1;
                    }
                }
            }
            if profundidad == 0 {
                saltar_blancos(&mut i);
                if matches!(bytes.get(i), Some(b',') | Some(b'}')) {
                    break;
                }
            }
        }
        saltar_blancos(&mut i);
        match bytes.get(i) {
            Some(b',') => i += 1,
            Some(b'}') => return false,
            _ => return false,
        }
    }
}

/// Lista de textos estricta: un elemento no texto en
/// needs/missing se descartaba en silencio y el kit parecía
/// no pedir nada (missing []).
fn missing_features_json(
    valor: Option<&serde_json::Value>,
) -> Option<Vec<String>> {
    // Sin clonar los needs presentes
    // (r192-08.8): textos_estrictos
    // clonaba cada need de la ficha y
    // missing_features clonaba otra vez
    // los que faltan, al verificar y al
    // instalar. Se juzga en el sitio y
    // solo se clona lo que falta; un
    // elemento no texto sigue
    // rechazando la ficha entera,
    // también tras un missing.
    let lista = valor?.as_array()?;
    let mut missing = Vec::new();
    for v in lista {
        let need = v.as_str()?;
        if !FEATURES.contains(&need) {
            missing.push(need.to_string());
        }
    }
    Some(missing)
}

/// Las características de `needs` que esta app no tiene.
fn missing_features(needs: &[String]) -> Vec<String> {
    let lacks = |n: &&String| !FEATURES.contains(&n.as_str());
    needs.iter().filter(lacks).cloned().collect()
}

/// Qué declara esta app: versión, ventana de baselines y FEATURES, para la
/// ficha de kits y para explicar un rechazo sin adivinar.
pub fn caracteristicas_json() -> String {
    serde_json::json!({
        "ok": true,
        "version": pack_version(),
        "epoch_floor": EPOCH_FLOOR,
        "epoch_current": EPOCH_CURRENT,
        "features": FEATURES,
        "features_no_ios": FEATURES_NO_IOS,
    })
    .to_string()
}

/// Qué es un kit `.pnk` y qué puede hacer (nivel de confianza, capacidades,
/// módulos, baseline), leído y comprobado sin instalarlo, bajo la confianza
/// activa. Añade `missing`: lo que el kit pide en `[abi] needs` y esta app
/// no tiene (en Android ese campo solo salía sin confianza cargada; aquí
/// sale siempre, para que la ficha pueda decir la verdad).
pub fn verificar_kit(pnk_path: &Path) -> Result<String, PnkError> {
    let json = trust::probe_kit_file_trusted(pnk_path)?;
    // Sin el detalle de serde en inglés (r207-08.4):
    // Swift enseña este error tal cual en la ficha.
    let mut answer: serde_json::Value = serde_json::from_str(&json)
        .map_err(|_| PnkError::new("json", "la ficha del kit no es JSON legible"))?;
    // Sin objeto no hay donde poner missing: asignarlo a un
    // valor que no es objeto panica en serde_json y la ficha
    // salía como error interno en vez de motivo en español.
    if !answer.is_object() {
        return Err(PnkError::new(
            "json",
            "la ficha del kit no es un objeto JSON",
        ));
    }
    let missing = missing_features_json(answer.get("needs")).ok_or_else(|| {
        PnkError::new("json", "la ficha del kit trae needs que no son textos")
    })?;
    answer["missing"] = missing.into();
    to_json_string(&answer)
}

/// Lo mismo sin confianza cargada (todo kit es tier 2), como el
/// `probe_kit_file` del original; lo usan los tests y el ejemplo.
pub fn probe_kit_file(pnk_path: &Path, policy: &TrustPolicy) -> Result<String, PnkError> {
    // Nombres disfrazados fuera también sin confianza
    // cargada (r90): el guard del vendor es exacto.
    trust::revisar_nombres_kit(&trust::read_kit(pnk_path)?)?;
    let probe = kit_ops::probe_kit_file(pnk_path, policy, Some(app_baseline_window()))?;
    let missing = missing_features(&probe.needs);
    let mut answer = serde_json::to_value(&probe)
        .map_err(|_| PnkError::new("json", "la ficha del kit no es JSON legible"))?;
    answer["missing"] = missing.into();
    to_json_string(&answer).map(with_ok)
}

/// Comprueba y desempaqueta el kit en `dest_dir` y compila su
/// `profile.bin`; un kit tier 2 (local o sin firmar) solo con
/// `allow_tier2`, que es el «sí» del jugador en su ficha. Un kit que pida
/// una característica que esta app no tiene no se instala aunque el jugador
/// diga que sí a sus datos: el sí es para datos, no para fingir funciones.
pub fn instalar_kit(
    pnk_path: &Path,
    dest_dir: &Path,
    allow_tier2: bool,
) -> Result<String, PnkError> {
    // Dos instalaciones a la vez sobre el mismo destino se
    // mezclaban archivo a archivo (el vendor desempaqueta en
    // el destino, no en staging): kit de una con el registro
    // de la otra. Instalar es raro: se serializa entero.
    static INSTALANDO: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _cerrojo = INSTALANDO
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    // Un destino enlace instalaba el kit fuera de su carpeta
    // siguiendo el enlace, como oldkit ya rechaza al guardar.
    if std::fs::symlink_metadata(dest_dir)
        .is_ok_and(|m| m.file_type().is_symlink())
    {
        return Err(PnkError::new(
            "io",
            "el kit no se puede instalar sobre un enlace",
        ));
    }
    // Una sola lectura y una copia de trabajo junto al destino:
    // verificar el archivo y luego instalarlo por ruta dejaba una
    // ventana para que cambiara entre medias (otro kit, con otras
    // funciones pedidas, instalado con el visto bueno del primero).
    let bytes = trust::read_kit(pnk_path)?;
    let padre = dest_dir
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(padre).map_err(|e| {
        PnkError::new("io", format!("no se pudo preparar la instalación: {}", motivo_io_es(&e)))
    })?;
    podar_temporales(padre, ".pnk-copia-");
    podar_staging_vendor(padre);
    static SECUENCIA: std::sync::atomic::AtomicU64 =
        std::sync::atomic::AtomicU64::new(0);
    // create_new con reintento de nombre: un enlace plantado con el
    // nombre predecible de la copia hacía que write siguiera el
    // enlace y escribiera el kit sobre otro archivo, y una copia
    // vieja de un corte hacía fallar la instalación sin motivo.
    let mut copia = None;
    for _ in 0..16 {
        let candidata = padre.join(format!(
            ".pnk-copia-{}-{}",
            std::process::id(),
            SECUENCIA.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        use std::io::Write;
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidata)
        {
            Ok(mut f) => {
                if let Err(e) = f.write_all(&bytes).and_then(|()| f.sync_all()) {
                    let _ = std::fs::remove_file(&candidata);
                    return Err(PnkError::new(
                        "io",
                        format!("no se pudo preparar la instalación: {}", motivo_io_es(&e)),
                    ));
                }
                copia = Some(candidata);
                break;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => {
                return Err(PnkError::new(
                    "io",
                    format!("no se pudo preparar la instalación: {}", motivo_io_es(&e)),
                ))
            }
        }
    }
    let copia = copia.ok_or_else(|| {
        PnkError::new("io", "no se pudo preparar la instalación: sin nombre libre")
    })?;
    let copia_identidad = identidad_temporal(&copia);
    retirar_staging_enlace(padre);
    // catch_unwind propio: si verificar/instalar panica, la copia
    // de trabajo no queda tirada junto al destino (el catch de la
    // FFI llega tarde para limpiarla).
    // La política y la ficha salen de los bytes ya leídos; la
    // copia solo la necesita el instalador del vendor. Soltar
    // los bytes antes de instalar libera hasta 64 MB mientras
    // el kit se desempaqueta (hasta 256 MB).
    let previo = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        trust::policy_y_probe_kit_bytes(&bytes)
    }));
    let (policy, probe_json) = match previo {
        Ok(v) => v,
        Err(panico) => {
            let _ = std::fs::remove_file(&copia);
            std::panic::resume_unwind(panico);
        }
    };
    let huella_copia = pnk_format::sha256_hex(&bytes);
    drop(bytes);
    let resultado = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        let probe_json = probe_json?;
        let probe: serde_json::Value = serde_json::from_str(&probe_json)
            .map_err(|_| PnkError::new("json", "la ficha del kit no es JSON legible"))?;
        // La ficha del probe trae `needs`; `missing` lo calcula
        // verificar_kit y aquí no viene: leerlo rechazaba toda
        // instalación como «respuesta sin missing legible» (r49).
        let missing = missing_features_json(probe.get("needs")).ok_or_else(|| {
            PnkError::new("json", "la ficha del kit trae needs que no son textos")
        })?;
        if !missing.is_empty() {
            return Err(PnkError::new(
                "needs_newer_app",
                format!(
                    "este kit necesita funciones que esta app no tiene: {}",
                    missing.join(", ")
                ),
            ));
        }
        // La copia es la de los bytes verificados, no un enlace
        // u otro kit puesto en su sitio entre medias.
        if !temporal_intacto(&copia, copia_identidad)
            || !temporal_con_huella(&copia, &huella_copia)
        {
            return Err(PnkError::new(
                "io",
                "el kit cambió mientras se instalaba: inténtalo otra vez",
            ));
        }
        retirar_staging_enlace(padre);
        // El destino pudo cambiarse por un enlace mientras se
        // leía/verificaba el kit: instalar seguiría el enlace
        // fuera de su carpeta.
        if std::fs::symlink_metadata(dest_dir)
            .is_ok_and(|m| m.file_type().is_symlink())
        {
            return Err(PnkError::new(
                "io",
                "el kit no se puede instalar sobre un enlace",
            ));
        }
        // Nombres ya revisados sobre
        // los bytes en memoria en
        // policy_y_probe (r182-08.8) y
        // la huella garantiza que la
        // copia es el mismo kit:
        // install_kit_file la releía
        // entera (hasta 64 MB) solo
        // para revisar_nombres_kit
        // antes de que el vendor la
        // lea otra vez.
        install_kit_file_revisado(
            &copia, dest_dir, &policy, allow_tier2)
    }));
    let _ = std::fs::remove_file(&copia);
    match resultado {
        Ok(r) => r,
        Err(panico) => std::panic::resume_unwind(panico),
    }
}

/// La instalación del original, con la política ya cortada para el kit.
pub fn install_kit_file(
    pnk_path: &Path,
    dest_dir: &Path,
    policy: &TrustPolicy,
    allow_tier2: bool,
) -> Result<String, PnkError> {
    // Antes de desempaquetar (r90): un prod.keys.txt o
    // un evil.py no quedan en el árbol instalado.
    trust::revisar_nombres_kit(&trust::read_kit(pnk_path)?)?;
    install_kit_file_revisado(
        pnk_path, dest_dir, policy, allow_tier2)
}

/// Instalar con los nombres ya
/// revisados sobre los bytes en
/// memoria (r182-08.8): sin releer
/// el kit entero para
/// revisar_nombres_kit.
fn install_kit_file_revisado(
    pnk_path: &Path,
    dest_dir: &Path,
    policy: &TrustPolicy,
    allow_tier2: bool,
) -> Result<String, PnkError> {
    to_json_string(&kit_ops::install_kit_file(
        pnk_path,
        dest_dir,
        policy,
        allow_tier2,
    )?)
    .map(with_ok)
}

/// Compila el `profile/runtime.toml` de un kit a `profile.bin`.
pub fn compile_profile_file(
    runtime_toml: &Path,
    out_profile_bin: &Path,
) -> Result<String, PnkError> {
    if std::fs::symlink_metadata(out_profile_bin)
        .is_ok_and(|m| m.file_type().is_symlink())
    {
        return Err(PnkError::new(
            "io",
            "el profile.bin no se puede guardar sobre un enlace",
        ));
    }
    // A un temporal hermano y rename con fsync: el vendor
    // borra la salida antes de renombrar la suya y no hace
    // fsync, así que morir en ese hueco dejaba sin profile.bin
    // (o con uno truncado tras un corte) el que ya valía.
    let padre = out_profile_bin
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(padre).map_err(|e| {
        PnkError::new("io", format!("no se pudo preparar profile.bin: {}", motivo_io_es(&e)))
    })?;
    podar_temporales(padre, ".profile-bin-");
    // Una sola lectura acotada sin seguir enlaces y compilación
    // en memoria: el vendor escribía el temporal por ruta, y un
    // temporal cambiado por un enlace entre crearlo y escribir
    // hacía que profile.bin cayera sobre otro archivo (las
    // claves del jugador, si el enlace apuntaba ahí).
    let bytes = {
        use std::io::Read;
        let meta = std::fs::symlink_metadata(runtime_toml).map_err(|e| {
            PnkError::new("io", format!("no se pudo leer el perfil: {}", motivo_io_es(&e)))
        })?;
        if !meta.is_file() || meta.len() > pnk_format::MAX_MANIFEST_BYTES as u64 {
            return Err(PnkError::new(
                "size",
                "el perfil no es un archivo válido para compilar",
            ));
        }
        // Sin seguir enlaces ni bloquear: symlink_metadata +
        // File::open dejaba sustituirlo por un FIFO (cuelgue)
        // o un enlace entre medias.
        let mut archivo = crate::oldkit::abrir_sin_enlace(runtime_toml)
            .map_err(|e| {
                PnkError::new("io", format!("no se pudo leer el perfil: {}", motivo_io_es(&e)))
            })?;
        if !archivo.metadata().is_ok_and(|m| m.is_file()) {
            return Err(PnkError::new(
                "io",
                "el perfil no es un archivo válido para compilar",
            ));
        }
        let mut datos = Vec::new();
        archivo
            .by_ref()
            .take(pnk_format::MAX_MANIFEST_BYTES as u64 + 1)
            .read_to_end(&mut datos)
            .map_err(|e| {
                PnkError::new(
                    "io",
                    format!("no se pudo leer el perfil: {}", motivo_io_es(&e)),
                )
            })?;
        if datos.len() > pnk_format::MAX_MANIFEST_BYTES {
            return Err(PnkError::new(
                "size",
                "el perfil pasa del tamaño admitido para compilar",
            ));
        }
        datos
    };
    let runtime = pnk_profile::parse_runtime_toml(&bytes)?;
    let baseline = runtime.metadata.baseline;
    let bin = pnk_profile::compile_profile_bin(&runtime, baseline);
    let hdr = pnk_profile::verify_profile_bin(&bin).map_err(|_| {
        PnkError::new("profile", "el profile.bin compilado no se pudo comprobar")
    })?;
    static SECUENCIA: std::sync::atomic::AtomicU64 =
        std::sync::atomic::AtomicU64::new(0);
    let mut temporal = None;
    for _ in 0..16 {
        let candidata = padre.join(format!(
            ".profile-bin-{}-{}",
            std::process::id(),
            SECUENCIA.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        use std::io::Write;
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidata)
        {
            Ok(mut f) => {
                // Por el descriptor ya abierto, nunca por ruta.
                if let Err(e) = f.write_all(&bin).and_then(|()| f.sync_all()) {
                    let _ = std::fs::remove_file(&candidata);
                    return Err(PnkError::new(
                        "io",
                        format!("no se pudo preparar profile.bin: {}", motivo_io_es(&e)),
                    ));
                }
                temporal = Some(candidata);
                break;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => {
                return Err(PnkError::new(
                    "io",
                    format!("no se pudo preparar profile.bin: {}", motivo_io_es(&e)),
                ));
            }
        }
    }
    let temporal = temporal.ok_or_else(|| {
        PnkError::new("io", "no se pudo preparar profile.bin: sin nombre libre")
    })?;
    let identidad = identidad_temporal(&temporal);
    let resultado = (|| -> Result<String, PnkError> {
        // Por contenido tambien: escrito en el sitio (mismo
        // inodo) renombraba un profile.bin no verificado.
        let contenido_ok = crate::oldkit::abrir_sin_enlace(&temporal)
            .and_then(|f| {
                use std::io::Read;
                let mut datos = Vec::new();
                f.take(bin.len() as u64 + 1)
                    .read_to_end(&mut datos)
                    .map(|_| datos)
            })
            .is_ok_and(|datos| datos == bin);
        if !temporal_intacto(&temporal, identidad) || !contenido_ok {
            return Err(PnkError::new(
                "io",
                "profile.bin cambió mientras se compilaba: inténtalo otra vez",
            ));
        }
        std::fs::rename(&temporal, out_profile_bin)
            .map_err(|e| {
                PnkError::new(
                    "io",
                    format!(
                        "no se pudo guardar profile.bin: {}",
                        motivo_io_es(&e)
                    ),
                )
            })?;
        // Rename hecho: profile.bin nuevo ya está puesto y
        // verificado; el fsync de la carpeta es durabilidad,
        // no motivo para devolver error con lo nuevo en su
        // sitio (el llamante reintentaba o lo daba por malo).
        #[cfg(unix)]
        {
            if let Ok(dir) = std::fs::File::open(padre) {
                let _ = dir.sync_all();
            }
        }
        Ok(with_ok(
            serde_json::json!({
                "title_id": hdr.title_id,
                "engine_preset": hdr.engine_preset,
                "engine_baseline": baseline,
                "bytes_written": bin.len(),
                "rule_count": hdr.rule_count,
                "option_count": hdr.option_count,
            })
            .to_string(),
        ))
    })();
    if resultado.is_err() {
        let _ = std::fs::remove_file(&temporal);
    }
    resultado
}

/// Qué cambia instalar el kit sobre el ya desempaquetado en
/// `current_pack_dir`: solo jugar, o los shaders o el código a reconstruir.
pub fn diff_kit_impact_files(
    pnk_path: &Path,
    current_pack_dir: &Path,
    policy: &TrustPolicy,
) -> Result<String, PnkError> {
    trust::revisar_nombres_kit(&trust::read_kit(pnk_path)?)?;
    diff_kit_impact_files_revisado(
        pnk_path, current_pack_dir, policy)
}

/// Diferencia con los nombres ya
/// revisados sobre los bytes en
/// memoria (r182-08.8).
fn diff_kit_impact_files_revisado(
    pnk_path: &Path,
    current_pack_dir: &Path,
    policy: &TrustPolicy,
) -> Result<String, PnkError> {
    to_json_string(&kit_ops::diff_kit_impact_files(
        pnk_path,
        current_pack_dir,
        policy,
    )?)
    .map(with_ok)
}

/// La diferencia bajo la confianza activa, como hacía el JNI del original.
pub fn diferencia_kit(pnk_path: &Path, current_pack_dir: &Path) -> Result<String, PnkError> {
    // Una sola lectura: la política salía del kit de antes y
    // la diferencia se calculaba sobre el archivo de después
    // si el kit se actualizaba entre medias (política de un
    // juego aplicada a otro). La diferencia va sobre una
    // copia temporal de los bytes ya leídos.
    let bytes = trust::read_kit(pnk_path)?;
    let policy = trust::policy_for_kit_bytes(&bytes);
    let padre = std::env::temp_dir();
    podar_temporales(&padre, ".pnk-diferencia-");
    static SECUENCIA: std::sync::atomic::AtomicU64 =
        std::sync::atomic::AtomicU64::new(0);
    let mut copia = None;
    for _ in 0..16 {
        let candidata = padre.join(format!(
            ".pnk-diferencia-{}-{}",
            std::process::id(),
            SECUENCIA.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        use std::io::Write;
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidata)
        {
            Ok(mut f) => {
                if f.write_all(&bytes).is_err() {
                    let _ = std::fs::remove_file(&candidata);
                    return Err(PnkError::new(
                        "io",
                        "no se pudo preparar la comparación del kit",
                    ));
                }
                copia = Some(candidata);
                break;
            }
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(_) => {
                return Err(PnkError::new(
                    "io",
                    "no se pudo preparar la comparación del kit",
                ))
            }
        }
    }
    let copia = copia.ok_or_else(|| {
        PnkError::new("io", "no se pudo preparar la comparación del kit")
    })?;
    let huella_copia = pnk_format::sha256_hex(&bytes);
    // Nombres sobre los bytes en
    // memoria (r182-08.8): la
    // diferencia releía la copia
    // entera solo para
    // revisar_nombres_kit. El
    // veredicto se usa tras juzgar
    // identidad y huella de la copia,
    // que garantizan que es el mismo
    // kit; mismo orden de errores.
    let nombres = trust::revisar_nombres_kit(&bytes);
    // Los bytes ya están en la copia: soltarlos libera hasta
    // 64 MB mientras el vendor compara.
    drop(bytes);
    let copia_identidad = identidad_temporal(&copia);
    // catch_unwind propio, como instalar_kit: si la diferencia
    // panica, la copia (hasta 64 MB en temp) no queda tirada;
    // la poda la salta por ser de este proceso.
    let resultado = std::panic::catch_unwind(
        std::panic::AssertUnwindSafe(|| {
            if temporal_intacto(&copia, copia_identidad)
                && temporal_con_huella(&copia, &huella_copia)
            {
                nombres?;
                diff_kit_impact_files_revisado(
                    &copia, current_pack_dir, &policy)
            } else {
                Err(PnkError::new(
                    "io",
                    "el kit cambió mientras se comparaba: inténtalo otra vez",
                ))
            }
        }),
    );
    let _ = std::fs::remove_file(&copia);
    match resultado {
        Ok(r) => r,
        Err(panico) => std::panic::resume_unwind(panico),
    }
}

/// La GPU bajo los nombres que usan los informes de prueba. En iOS el
/// driver es Metal y el grupo es Apple: no hay Turnip ni drivers de terceros
/// que nombrar, y decir otra cosa sería mentir en el informe.
fn gpu_metal_json(name: &str) -> String {
    serde_json::json!({"gpu": name, "group": "apple", "driver": "metal"}).to_string()
}

/// Verifica y filtra un feed JSON contra una clave pública explícita o
/// (si viene vacía) contra todas las claves de feed de confianza activas
/// cargadas con `pnk_fijar_confianza`. Una clave explícita solo vale si
/// sigue entre las activas: pasarla a mano no resucita una clave
/// revocada, caducada o nunca delegada. Verificar el feed no descarga
/// nada: el JSON ya lo trajo la app con permiso del jugador.
pub fn verify_and_filter_feed_trusted(
    feed_json: &str,
    sig_hex: &str,
    pubkey_hex: &str,
    installed_json: &str,
) -> String {
    // Sin copiar la ya recortada y en
    // minúsculas (r184-08.8):
    // to_ascii_lowercase copiaba la
    // clave explícita entera en cada
    // verificación, también en la
    // forma normal. Misma clave.
    let recortada = pubkey_hex.trim();
    let trimmed: std::borrow::Cow<str> =
        if recortada
            .bytes()
            .any(|b| b.is_ascii_uppercase())
        {
            std::borrow::Cow::Owned(
                recortada.to_ascii_lowercase(),
            )
        } else {
            std::borrow::Cow::Borrowed(recortada)
        };
    if !trimmed.is_empty() {
        if !trust::active_feed_pubkeys_hex()
            .iter()
            .any(|k| k.as_str() == &*trimmed)
        {
            return serde_json::json!({
                "ok": false,
                "error": "la clave del feed no está entre las de confianza activas",
                "signature_verified": false,
                "channel": "",
                "generated_at": "",
                "entries": []
            })
            .to_string();
        }
        let respuesta = verify_and_filter_feed_with_keys(
            feed_json,
            sig_hex,
            // Sin clonar la clave
            // (r183-08.2): el slice de una
            // la toma prestada.
            std::slice::from_ref(&trimmed),
            installed_json,
        );
        // Como la rama sin clave: si la confianza cambió
        // mientras se verificaba y la clave ya no está
        // activa, el feed no vale con la de antes.
        if !trust::active_feed_pubkeys_hex()
            .iter()
            .any(|k| k.as_str() == &*trimmed)
        {
            return serde_json::json!({
                "ok": false,
                "error": "la confianza del feed cambió mientras se verificaba: inténtalo otra vez",
                "signature_verified": false,
                "channel": "",
                "generated_at": "",
                "entries": []
            })
            .to_string();
        }
        return respuesta;
    }
    // Si la confianza cambia a mitad (revocación cargada
    // mientras se verifica), el feed no vale con las claves
    // de antes: se reverifica con las de ahora, una vez.
    for _ in 0..2 {
        let keys = trust::active_feed_pubkeys_hex();
        let respuesta =
            verify_and_filter_feed_with_keys(feed_json, sig_hex, &keys, installed_json);
        // Mismo Arc, mismas claves
        // (r191-08.6): la igualdad
        // comparaba el hex de cada clave
        // (hasta 10 001) tras verificar,
        // también sin cambio, que es lo
        // normal. Si el Arc cambió manda
        // la igualdad de siempre.
        let claves_ahora =
            trust::active_feed_pubkeys_hex();
        if std::sync::Arc::ptr_eq(
            &claves_ahora, &keys)
            || claves_ahora == keys
        {
            return respuesta;
        }
    }
    serde_json::json!({
        "ok": false,
        "error": "la confianza del feed cambió mientras se verificaba: inténtalo otra vez",
        "signature_verified": false,
        "channel": "",
        "generated_at": "",
        "entries": []
    })
    .to_string()
}

/// Verifica y filtra el feed contra una confianza candidata
/// sin activarla (r108-08.11): los documentos se juzgan
/// contra los suelos y lo ya aceptado en el proceso, pero
/// ACTIVE/MEMORIA no se tocan. Si el feed se rechaza, la
/// confianza vigente sigue siendo la anterior y no hay nada
/// que restaurar; solo si pasa, el llamador la activa con
/// `pnk_fijar_confianza`. Documentos rechazados salen con
/// `code: "confianza_rechazada"`, no como fallo de firma.
pub fn verify_and_filter_feed_with_trust(
    feed_json: &str,
    sig_hex: &str,
    installed_json: &str,
    root_keys_toml: Option<&[u8]>,
    delegations: Option<&[u8]>,
    revocations: Option<&[u8]>,
    min_delegations_serial: u64,
    min_revocations_serial: u64,
) -> String {
    let candidata = trust::tienda_candidata(
        root_keys_toml,
        delegations,
        revocations,
        min_delegations_serial,
        min_revocations_serial,
    );
    match candidata {
        Ok(tienda) => {
            // Compartidas por Arc
            // (r183-08.1), como las activas.
            let keys = tienda
                .map(|s| s.claves_feed_hex(&trust::today_utc()))
                .unwrap_or_default();
            verify_and_filter_feed_with_keys(
                feed_json,
                sig_hex,
                &keys,
                installed_json,
            )
        }
        Err(e) => serde_json::json!({
            "ok": false,
            "code": "confianza_rechazada",
            "error": crate::ffi::sanear_texto_error(&e.message),
            "signature_verified": false,
            "channel": "",
            "generated_at": "",
            "entries": []
        })
        .to_string(),
    }
}

fn verify_and_filter_feed_with_keys<K: AsRef<str>>(
    feed_json: &str,
    sig_hex: &str,
    keys: &[K],
    installed_json: &str,
) -> String {
    if keys.is_empty() {
        return serde_json::json!({
            "ok": false,
            "error": "no hay claves de confianza del feed cargadas",
            "signature_verified": false,
            "channel": "",
            "generated_at": "",
            "entries": []
        })
        .to_string();
    }
    let mut last_err =
        "la firma del feed no verifica con ninguna clave de confianza activa".to_string();
    for key in keys {
        let res = feed::verify_and_evaluate_feed(
            feed_json,
            sig_hex,
            key.as_ref(),
            installed_json,
            &app_support(),
        );
        if res.signature_verified {
            return serde_json::to_string(&res).unwrap_or_else(|_| {
                serde_json::json!({
                    "ok": false,
                    "error": "no se pudo escribir la respuesta",
                    "signature_verified": false,
                    "channel": "",
                    "generated_at": "",
                    "entries": []
                })
                .to_string()
            });
        }
        if let Some(err) = res.error {
            last_err = crate::ffi::sanear_texto_error(&err);
        }
    }
    serde_json::json!({
        "ok": false,
        "error": last_err,
        "signature_verified": false,
        "channel": "",
        "generated_at": "",
        "entries": []
    })
    .to_string()
}
#[cfg(test)]
mod tests {
    use super::*;
    use pnk::ops::error_json;

    #[test]
    fn la_gpu_ios_es_metal_y_apple() {
        assert_eq!(
            gpu_metal_json("Apple A19 Pro"),
            r#"{"driver":"metal","gpu":"Apple A19 Pro","group":"apple"}"#
        );
    }

    #[test]
    fn las_features_ios_no_declaran_vulkan_turnip_lsfg_ni_segunda_pantalla() {
        for no in FEATURES_NO_IOS {
            assert!(!FEATURES.contains(no), "{no}");
            assert_eq!(missing_features(&[no.to_string()]), [*no]);
        }
        let v: serde_json::Value = serde_json::from_str(&caracteristicas_json()).unwrap();
        assert_eq!(v["ok"], true);
        assert_eq!(v["epoch_current"], EPOCH_CURRENT);
    }

    #[test]
    fn version_is_three_numbers() {
        let parts: Vec<&str> = pack_version().split('.').collect();
        assert_eq!(parts.len(), 3, "{}", pack_version());
        assert!(
            parts
                .iter()
                .all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_digit())),
            "{}",
            pack_version()
        );
    }

    #[test]
    fn answers_put_ok_first() {
        assert_eq!(with_ok("{}".into()), "{\"ok\":true}");
        assert_eq!(with_ok("{\"a\":1}".into()), "{\"ok\":true,\"a\":1}");
        assert_eq!(
            with_ok("{\"a\":1,\"ok\":false}".into()),
            "{\"a\":1,\"ok\":false}"
        );
    }

    #[test]
    fn features_are_names_and_a_kit_learns_what_is_missing() {
        let own: Vec<String> = FEATURES.iter().map(|f| f.to_string()).collect();
        pnk_format::check_needs(&own).unwrap();
        assert!(missing_features(&own).is_empty());
        assert_eq!(
            missing_features(&["kit.options".into(), "kit.next".into()]),
            ["kit.next"]
        );
    }

    #[test]
    fn clave_explicita_de_feed_fuera_de_confianza_no_verifica() {
        // Una clave pasada a mano que no está entre las activas
        // (revocada/caducada/nunca delegada) no da signature_verified.
        let respuesta = verify_and_filter_feed_trusted(
            "{}",
            "00",
            &"ab".repeat(32),
            "{}",
        );
        let valor: serde_json::Value = serde_json::from_str(&respuesta).unwrap();
        assert_eq!(valor["ok"], false);
        assert_eq!(valor["signature_verified"], false);
    }

    #[cfg(unix)]
    #[test]
    fn staging_enlace_se_retira_y_temporal_cambiado_no_vale() {
        let dir = std::env::temp_dir().join(format!(
            "pnk-staging-enlace-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("fuera")).unwrap();
        std::os::unix::fs::symlink(
            dir.join("fuera"),
            dir.join(".pnk-install-123-1"),
        )
        .unwrap();
        std::fs::create_dir_all(dir.join(".pnk-install-123-2")).unwrap();
        retirar_staging_enlace(&dir);
        assert!(!dir.join(".pnk-install-123-1").exists());
        assert!(dir.join(".pnk-install-123-2").is_dir());

        let temporal = dir.join(".profile-bin-1-0");
        std::fs::write(&temporal, b"bin").unwrap();
        let identidad = identidad_temporal(&temporal);
        assert!(temporal_intacto(&temporal, identidad));
        std::fs::remove_file(&temporal).unwrap();
        std::os::unix::fs::symlink(dir.join("fuera"), &temporal).unwrap();
        assert!(!temporal_intacto(&temporal, identidad));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[cfg(unix)]
    #[test]
    fn instalar_y_compilar_rechazan_destino_enlace() {
        let dir = std::env::temp_dir().join(format!(
            "pnk-destino-enlace-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(dir.join("real")).unwrap();
        std::os::unix::fs::symlink(dir.join("real"), dir.join("enlace"))
            .unwrap();
        std::fs::write(dir.join("real/profile.bin"), b"antes").unwrap();
        std::os::unix::fs::symlink(
            dir.join("real/profile.bin"),
            dir.join("profile.bin"),
        )
        .unwrap();
        assert_eq!(
            instalar_kit(
                Path::new("no/such.pnk"),
                &dir.join("enlace"),
                true,
            )
            .unwrap_err()
            .code,
            "io"
        );
        assert_eq!(
            compile_profile_file(
                Path::new("no/runtime.toml"),
                &dir.join("profile.bin"),
            )
            .unwrap_err()
            .code,
            "io"
        );
        assert_eq!(
            std::fs::read(dir.join("real/profile.bin")).unwrap(),
            b"antes"
        );
        // Instalar de verdad un kit sin firmar con el sí: la
        // ficha del probe trae `needs`, no `missing` (eso lo
        // añade verificar_kit), y leer `missing` aquí rechazaba
        // toda instalación como «respuesta sin missing legible»
        // (r49).
        let viejo = dir.join("viejo");
        let id = "0100000000010000";
        for (rel, texto) in [
            (
                "kit.tsv",
                format!("format\t1\ntitle_id\t{id}\nversion\t1.2.3\n"),
            ),
            (
                &format!("dm/games/{id}/game.tsv"),
                format!(
                    "title_id\t{id}\nname\tJuego\npackage\ttest\n\
                     baseline\t2\nbuild\t0\t1.0.0\tmain=aa11\n"
                ),
            ),
            (&format!("dm/games/{id}/shader_map.tsv"), "a\tb\n".into()),
        ] {
            let ruta = viejo.join(rel);
            std::fs::create_dir_all(ruta.parent().unwrap()).unwrap();
            std::fs::write(ruta, texto).unwrap();
        }
        let pnk = dir.join("kit.pnk");
        crate::oldkit::pnk_from_folder(&viejo, &pnk).unwrap();
        let destino = dir.join("instalado");
        let respuesta = instalar_kit(&pnk, &destino, true).unwrap();
        assert!(respuesta.contains("\"ok\":true"), "{respuesta}");
        assert!(destino.join("profile/game.tsv").is_file());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn podar_temporales_solo_viejos_de_otro_proceso() {
        let dir = std::env::temp_dir().join(format!(
            "pnk-poda-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let vieja = dir.join(".pnk-copia-999999-0");
        let reciente = dir.join(".pnk-copia-999998-0");
        let nuestra = dir.join(format!(".pnk-copia-{}-0", std::process::id()));
        for f in [&vieja, &reciente, &nuestra] {
            std::fs::write(f, b"x").unwrap();
        }
        for f in [&vieja, &nuestra] {
            std::process::Command::new("touch")
                .args(["-t", "202001010000"])
                .arg(f)
                .status()
                .unwrap();
        }
        podar_temporales(&dir, ".pnk-copia-");
        assert!(!vieja.exists());
        assert!(reciente.exists());
        assert!(nuestra.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn podar_staging_vendor_solo_carpetas_viejas_de_otro_proceso() {
        let dir = std::env::temp_dir().join(format!(
            "pnk-poda-staging-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let vieja = dir.join(".pnk-install-999999-0");
        let bak_vieja = dir.join(".pnk-bak-999999-0");
        let reciente = dir.join(".pnk-install-999998-0");
        let nuestra = dir.join(format!(
            ".pnk-bak-{}-0",
            std::process::id()
        ));
        for d in [&vieja, &bak_vieja, &reciente, &nuestra] {
            std::fs::create_dir_all(d).unwrap();
            std::fs::write(d.join("kit.bin"), b"x").unwrap();
        }
        for d in [&vieja, &bak_vieja, &nuestra] {
            std::process::Command::new("touch")
                .args(["-t", "202001010000"])
                .arg(d)
                .status()
                .unwrap();
        }
        podar_staging_vendor(&dir);
        assert!(!vieja.exists());
        assert!(!bak_vieja.exists());
        assert!(reciente.exists());
        assert!(nuestra.exists());
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_missing_kit_is_an_error_answer() {
        let err = probe_kit_file(Path::new("no/such.pnk"), &TrustPolicy::default()).unwrap_err();
        assert!(
            error_json(&err).starts_with("{\"ok\":false,"),
            "{}",
            error_json(&err)
        );
    }

    #[test]
    fn verify_and_filter_feed_trusted_enforces_active_keys_and_accepts_fixes_size() {
        use base64::Engine;
        use ed25519_dalek::{Signer, SigningKey};
        use pnk_format::{
            DelegationEntry, DelegationRole, RevocationEntry, format_delegations_toml,
            format_revocations_toml, key_id_hex, sign_signed_toml,
        };

        fn pk(seed: &[u8; 32]) -> [u8; 32] {
            SigningKey::from_bytes(seed).verifying_key().to_bytes()
        }
        fn b64(b: &[u8]) -> String {
            base64::engine::general_purpose::STANDARD.encode(b)
        }
        fn hex_bytes(b: &[u8]) -> String {
            let mut s = String::with_capacity(b.len() * 2);
            for x in b {
                use std::fmt::Write;
                let _ = write!(&mut s, "{x:02x}");
            }
            s
        }
        fn sig_hex(seed: &[u8; 32], msg: &[u8]) -> String {
            let sig = SigningKey::from_bytes(seed).sign(msg);
            hex_bytes(&sig.to_bytes())
        }
        fn del_entry(
            seed: &[u8; 32],
            role: DelegationRole,
            scope: &[&str],
            expires_at: Option<&str>,
        ) -> DelegationEntry {
            let mut e = DelegationEntry::new(pk(seed), role);
            e.scope_title_ids = scope.iter().map(|s| s.to_string()).collect();
            e.expires_at = expires_at.map(str::to_string);
            e
        }

        let root_seed = [0x11u8; 32];
        let official_seed = [0x22u8; 32];
        let ci_seed = [0x33u8; 32];
        let maint_seed = [0x44u8; 32];
        let scoped_seed = [0x55u8; 32];
        let expired_seed = [0x66u8; 32];
        let revoked_seed = [0x77u8; 32];

        let root_pk = pk(&root_seed);
        let root_toml = format!(
            "[root_keys]\n{} = \"{}\"\n",
            key_id_hex(&root_pk),
            b64(&root_pk)
        );
        let del_entries = [
            del_entry(&official_seed, DelegationRole::OfficialCatalog, &[], None),
            del_entry(&ci_seed, DelegationRole::TrustedCi, &[], None),
            del_entry(&maint_seed, DelegationRole::Maintainer, &[], None),
            del_entry(
                &scoped_seed,
                DelegationRole::OfficialCatalog,
                &["01000000000abc10"],
                None,
            ),
            del_entry(
                &expired_seed,
                DelegationRole::OfficialCatalog,
                &[],
                Some("2020-01-01"),
            ),
            del_entry(&revoked_seed, DelegationRole::OfficialCatalog, &[], None),
        ];
        let del_toml = sign_signed_toml(
            &root_seed,
            format_delegations_toml(1, &del_entries).as_bytes(),
        )
        .unwrap();
        let rev_toml = sign_signed_toml(
            &root_seed,
            format_revocations_toml(1, &[RevocationEntry::new(key_id_hex(&pk(&revoked_seed)))])
                .as_bytes(),
        )
        .unwrap();

        let store =
            trust::TrustStore::load(root_toml.as_bytes(), Some(&del_toml), Some(&rev_toml), 0, 0)
                .unwrap();
        let active_keys = store.feed_pubkeys_hex("2026-12-20");

        let feed = serde_json::json!({
            "version": 1,
            "channel": "stable",
            "generated_at": "2026-12-20T12:00:00Z",
            "kits": [
                {
                    "title_id": "fixes",
                    "name": "Fixes",
                    "kit_version": "1.0.0",
                    "tier": "official",
                    "engine_baseline": 1,
                    "core_api": 2,
                    "sha256": "a".repeat(64),
                    "download_url": "https://example.com/fixes.pnk",
                    "size": 12345
                }
            ]
        })
        .to_string();

        // Authorized signers: root, unscoped official_catalog, unscoped trusted_ci.
        for seed in [&root_seed, &official_seed, &ci_seed] {
            let out = verify_and_filter_feed_with_keys(
                &feed,
                &sig_hex(seed, feed.as_bytes()),
                &active_keys,
                "[]",
            );
            let v: serde_json::Value = serde_json::from_str(&out).unwrap();
            assert_eq!(v["ok"], true, "expected ok: {out}");
            assert_eq!(v["signature_verified"], true, "expected verified: {out}");
            assert_eq!(v["entries"][0]["title_id"], "fixes");
            assert_eq!(v["entries"][0]["size"], 12345);
        }

        // Rejected signers: maintainer, title-scoped, expired, revoked.
        for seed in [&maint_seed, &scoped_seed, &expired_seed, &revoked_seed] {
            let out = verify_and_filter_feed_with_keys(
                &feed,
                &sig_hex(seed, feed.as_bytes()),
                &active_keys,
                "[]",
            );
            let v: serde_json::Value = serde_json::from_str(&out).unwrap();
            assert_eq!(v["ok"], false, "expected rejection: {out}");
            assert_eq!(v["signature_verified"], false, "expected unverified: {out}");
        }

        // Empty active key list fails closed.
        let out_empty = verify_and_filter_feed_with_keys(
            &feed,
            &sig_hex(&root_seed, feed.as_bytes()),
            &[],
            "[]",
        );
        let v_empty: serde_json::Value = serde_json::from_str(&out_empty).unwrap();
        assert_eq!(v_empty["ok"], false);
        assert_eq!(v_empty["signature_verified"], false);
    }
}
