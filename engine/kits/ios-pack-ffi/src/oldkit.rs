// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 davdxpx

//! From the unpacked files of an older build kit (`kit-<title ID>-….zip`, the releases up to 0.2.2) to an unsigned
//! `.pnk` kit, which the app then imports like any other kit file (`OldKit`). Each file goes where peanuts-kits puts it
//! (its `kitctl import`), and `profile/runtime.toml` is made from the kit's game.tsv.

use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use pnk_format::{
    PnkError, TrustPolicy, build_pnk_zip, canonical_tree_digest, validate_zero_game_data,
};
use pnk_profile::RuntimeProfile;

/// The tables of the shader chain, which a kit carries in `shaders/base/` (PnkStore.SHADER_TABLES).
const SHADER_TABLES: [&str; 17] = [
    "shader_facts.tsv",
    "shader_facts_manual.tsv",
    "shader_map.tsv",
    "shader_map.tsv.conflicts.tsv",
    "shader_pairs.tsv",
    "shader_pairs_optional.tsv",
    "shader_files.tsv",
    "shader_optional.tsv",
    "pso_pairs.tsv",
    "pso_pairs_optional.tsv",
    "pso_manifest.tsv",
    "bf_want.tsv",
    "geo_mesh.tsv",
    "dual_want.tsv",
    "vk_delta.tsv",
    "vk_capture.tsv",
    "gl_capture.tsv",
];

/// Profile files that no build kit carries, old or new (build.gradle's nxKits leaves them out).
/// Ya plegado (r160-08.10): place()
/// replegaba cada nombre por entrada del
/// kit para compararlo con sub plegado.
const LEFT_OUT_PLEGADO: [&str; 4] = [
    "readme.md",
    "vk_prewarm.bin",
    "vk_programs.bin",
    "pc_build.tsv",
];

/// A kit whose file names no version; every released version counts as newer.
const NO_VERSION: &str = "0.0.0";

fn not_kit() -> PnkError {
    PnkError::new("not_kit", "Este archivo no es un kit de construcción que esta app pueda leer.")
}

fn not_converted() -> PnkError {
    PnkError::new(
        "convert",
        "Este kit antiguo no se puede convertir para esta versión de la app.",
    )
}

fn io_error(e: io::Error) -> PnkError {
    PnkError::new(
        "io",
        format!(
            "No se pudo leer o guardar el kit: {}",
            crate::motivo_io_es(&e)
        ),
    )
}

/// Abre sin seguir enlaces: walk() rechaza enlaces, pero un
/// archivo cambiado por un enlace entre el paseo y la lectura
/// metía en el .pnk convertido el contenido de fuera de la
/// carpeta (las claves del jugador bajo nombre de tabla).
pub(crate) fn abrir_sin_enlace(ruta: &Path) -> io::Result<fs::File> {
    #[cfg(any(target_os = "macos", target_os = "ios",
              target_os = "tvos", target_os = "watchos"))]
    const O_NOFOLLOW: i32 = 0x0100;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    const O_NOFOLLOW: i32 = 0o400000;
    #[cfg(not(any(target_os = "macos", target_os = "ios",
                  target_os = "tvos", target_os = "watchos",
                  target_os = "linux", target_os = "android")))]
    const O_NOFOLLOW: i32 = 0;
    #[cfg(any(target_os = "macos", target_os = "ios",
              target_os = "tvos", target_os = "watchos"))]
    const O_NONBLOCK: i32 = 0x0004;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    const O_NONBLOCK: i32 = 0o4000;
    #[cfg(not(any(target_os = "macos", target_os = "ios",
                  target_os = "tvos", target_os = "watchos",
                  target_os = "linux", target_os = "android")))]
    const O_NONBLOCK: i32 = 0;
    #[cfg(unix)]
    let archivo = {
        use std::os::unix::fs::OpenOptionsExt;
        fs::OpenOptions::new()
            .read(true)
            .custom_flags(O_NOFOLLOW | O_NONBLOCK)
            .open(ruta)?
    };
    #[cfg(not(unix))]
    let archivo = fs::File::open(ruta)?;
    // Un FIFO puesto en el sitio no cuelga ni se lee.
    if !archivo.metadata().is_ok_and(|m| m.is_file()) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "no es un archivo regular",
        ));
    }
    Ok(archivo)
}

/// Writes the unsigned `.pnk` of the older kit unpacked in `dir` to `out`, and answers
/// `{"ok":true,"title_id":…,"name":…,"version":…}` once the written file opens and holds every carried file unchanged.
/// On error a pre-existing `out` is left untouched: the conversion
/// writes a temporary sibling and renames it over `out` only once
/// verified (before, any failure deleted whatever file `out`
/// pointed at, including a file inside the kit folder itself).
pub fn pnk_from_folder(dir: &Path, out: &Path) -> Result<String, PnkError> {
    // Una salida que es un enlace no se sigue ni se borra: escribir
    // por él pisaba el archivo destino y el borrado de error se
    // llevaba el enlace, dejando el daño hecho.
    if fs::symlink_metadata(out).is_ok_and(|m| m.file_type().is_symlink()) {
        return Err(PnkError::new(
            "io",
            "El kit convertido no se puede guardar sobre un enlace.",
        ));
    }
    convert(dir, out)
}

fn convert(dir: &Path, out: &Path) -> Result<String, PnkError> {
    // La salida dentro de la carpeta del kit se leería como un
    // archivo más del kit y, si algo falla, se borraría a sí misma
    // (o al kit.tsv si apuntaba ahí).
    let dir_canon = fs::canonicalize(dir).map_err(|_| not_kit())?;
    let out_abs = if out.is_absolute() {
        out.to_path_buf()
    } else {
        std::env::current_dir().map_err(io_error)?.join(out)
    };
    // La salida por un enlace de carpeta también entra: se
    // canonicaliza el padre si existe.
    let out_canon = out_abs
        .parent()
        .and_then(|padre| fs::canonicalize(padre).ok())
        .map(|padre| padre.join(out_abs.file_name().unwrap_or_default()))
        .unwrap_or_else(|| out_abs.clone());
    if out_abs.starts_with(&dir_canon) || out_canon.starts_with(&dir_canon) {
        return Err(PnkError::new(
            "io",
            "El kit convertido no se puede guardar dentro de la carpeta del kit antiguo.",
        ));
    }
    // kit.tsv acotado y archivo regular: sin tope, un kit.tsv de
    // gigabytes se leía entero antes de poder rechazarlo.
    let kit_tsv = dir.join("kit.tsv");
    let meta = fs::symlink_metadata(&kit_tsv).map_err(|_| not_kit())?;
    if !meta.is_file() || meta.len() > (1 << 20) {
        return Err(not_kit());
    }
    let head = {
        use io::Read;
        let mut texto = String::new();
        abrir_sin_enlace(&kit_tsv)
            .and_then(|f| f.take((1 << 20) + 1).read_to_string(&mut texto))
            .map_err(|_| not_kit())?;
        if texto.len() > (1 << 20) {
            return Err(not_kit());
        }
        texto
    };
    // Una fila repetida no se resuelve quedándose con la primera:
    // un kit.tsv con dos title_id/format convertía como el primero
    // y el segundo (otro juego, otro formato) no lo miraba nadie.
    // En una pasada (r161-08.9): contar
    // repetidas y leer las cuatro claves
    // recorría la cabecera (hasta 1 MiB)
    // ocho veces. Mismo rechazo por
    // duplicada y mismos valores recortados.
    let mut filas: [Option<&str>; 4] = [None; 4];
    let mut repetida = false;
    // BOM de editor de Windows y espacios junto al
    // tabulador (r249-08.3): la primera clave
    // («\u{feff}format» o «format ») no casaba y un
    // kit viejo válido leía como no-kit. El valor
    // ya se recortaba; la clave, ahora igual.
    let head_sin_bom = head
        .strip_prefix('\u{feff}')
        .unwrap_or(&head);
    for (k, v) in head_sin_bom
        .lines()
        .filter_map(|l| l.split_once('\t'))
    {
        let indice = match k.trim() {
            "format" => 0,
            "title_id" => 1,
            "kind" => 2,
            "version" => 3,
            _ => continue,
        };
        if filas[indice].is_some() {
            repetida = true;
        } else {
            filas[indice] = Some(v.trim());
        }
    }
    if repetida {
        return Err(not_kit());
    }
    let row = |key: &str| match key {
        "format" => filas[0],
        "title_id" => filas[1],
        "kind" => filas[2],
        _ => filas[3],
    };
    let id = row("title_id")
        .filter(|t| is_title_id(t))
        .ok_or_else(not_kit)?;
    // a mod kit has a kit.tsv too, with a kind row
    if row("format") != Some("1") || row("kind").is_some() {
        return Err(not_kit());
    }
    // Versión con «v» inicial (r249-08.4): el
    // comparador del constructor y pack_ios la
    // quitan, pero aquí «v0.2.2» no era semver y
    // el kit convertido quedaba como 0.0.0, el
    // más viejo de todos al elegir kit.
    let version_cruda = row("version").unwrap_or(NO_VERSION);
    let version_sin_v = match version_cruda
        .strip_prefix(['v', 'V'])
    {
        Some(resto)
            if resto
                .bytes()
                .next()
                .is_some_and(|b| b.is_ascii_digit()) =>
        {
            resto
        }
        _ => version_cruda,
    };
    let version = if is_semver(version_sin_v) {
        version_sin_v
    } else {
        NO_VERSION
    };

    let mut files = BTreeMap::new();
    let mut vistos = std::collections::HashSet::new();
    // Duplicado en APFS también con acentos: café NFC y café NFD
    // (o É/é) son el mismo archivo al instalar y to_ascii_lowercase
    // los dejaba pasar como dos entradas del .pnk.
    let mut total: u64 = 0;
    // Lo que place() deja fuera se nombra en la respuesta
    // (r102-08.9): descartarlo en silencio perdía archivos
    // del kit antiguo sin que el jugador lo supiera. El
    // kit.tsv no cuenta: es el manifiesto que se consume.
    let mut descartados: Vec<String> = Vec::new();
    let mut total_descartados: u64 = 0;
    // En flujo (r181-08.2): cada archivo se
    // procesa al encontrarlo, sin retener
    // el Vec de todos antes del primero.
    for entrada in paseo_kit(dir) {
        let (rel, path) = entrada.map_err(io_error)?;
        let Some(to) = place(&rel, id)? else {
            if !rel.eq_ignore_ascii_case("kit.tsv") {
                total_descartados += 1;
            }
            if !rel.eq_ignore_ascii_case("kit.tsv") {
                // Los 64 menores, no los 64
                // primeros del paseo
                // (r235-08.1): read_dir no
                // promete orden y con más de
                // 64 descartados la lista que
                // se enseña cambiaba entre
                // conversiones del mismo kit.
                let nombre: String =
                    sanear_texto_kit(&rel)
                        .chars()
                        .take(256)
                        .collect();
                if descartados.len() < 64 {
                    descartados.push(nombre);
                } else if let Some(mayor) =
                    descartados.iter_mut().max()
                    && nombre < *mayor
                {
                    *mayor = nombre;
                }
            }
            continue;
        };
        {
            if !vistos.insert(clave_ruta(&to)) {
                return Err(other_game());
            }
            // Tope por archivo según destino, como el
            // contenedor .pnk: un game.tsv de 200 MB se parseaba
            // entero para morir al final, y una tabla de más de
            // 64 MB no cabe en el .pnk que se está haciendo.
            let tope_archivo: u64 = if to == "profile/game.tsv"
                || to == "profile/patches.tsv"
            {
                16 * 1024 * 1024
            } else if to.starts_with("shaders/base/") {
                64 * 1024 * 1024
            } else {
                256 * 1024 * 1024
            };
            // Metadata una vez (r161-08.10):
            // dos lstat por archivo para la
            // misma longitud.
            let largo = fs::symlink_metadata(&path)
                .map_err(io_error)?
                .len();
            if largo > tope_archivo {
                return Err(PnkError::new(
                    "size",
                    "Este kit antiguo trae un archivo demasiado grande.",
                ));
            }
            if total + largo > 256 * 1024 * 1024 {
                return Err(PnkError::new(
                    "size",
                    "Este kit antiguo descomprime a más de 256 MB.",
                ));
            }
            // Acotado al leer y contado por lo leído: si crece entre
            // el stat y la lectura, el total de metadata no lo veía
            // y el mapa se comía más de 256 MB en RAM.
            use std::io::Read;
            let mut datos = Vec::new();
            abrir_sin_enlace(&path)
                .map_err(io_error)?
                // Solo lo que queda del tope total y del de
                // este archivo: crecer tras el stat pasaba el
                // tope por archivo aunque el total cupiera.
                .take((256 * 1024 * 1024 + 1 - total)
                    .min(tope_archivo + 1))
                .read_to_end(&mut datos)
                .map_err(io_error)?;
            if datos.len() as u64 > tope_archivo {
                return Err(PnkError::new(
                    "size",
                    "Este kit antiguo trae un archivo demasiado grande.",
                ));
            }
            total += datos.len() as u64;
            if total > 256 * 1024 * 1024 {
                return Err(PnkError::new(
                    "size",
                    "Este kit antiguo descomprime a más de 256 MB.",
                ));
            }
            files.insert(to, datos);
        }
    }
    let seed = "seeds/vk_prewarm.bin";
    if files.get(seed).is_some_and(Vec::is_empty) {
        files.remove(seed); // an old kit of a game without a seed has an empty one
    }
    let game_tsv = files.get("profile/game.tsv").ok_or_else(not_kit)?;
    let profile = pnk_profile::convert_game_tsv(id, game_tsv)
        .map_err(|_| not_converted())?
        .runtime;
    let meta = &profile.metadata;
    if meta.title_id != id || !(meta.program_id.is_empty() || meta.program_id == id) {
        return Err(other_game());
    }
    let runtime = pnk_profile::serialize_runtime_toml(&profile).map_err(|_| not_converted())?;
    // Un runtime.toml ya en el kit viejo se pisaba en silencio con
    // el generado y la verificacion comparaba contra el mapa ya
    // pisado: el archivo llevado no era el del kit. Con otra caja
    // (Runtime.toml) la guarda exacta no lo veía y solo lo paraba
    // el duplicado del vendor, con el código genérico de
    // conversión en vez de other_game: en APFS es el mismo
    // archivo que el generado, así que se compara por clave_ruta.
    // vistos ya trae la clave de cada
    // destino colocado (r161-08.10):
    // replegar cada clave de files para
    // buscar el runtime era otra pasada
    // entera; un runtime descartado por
    // place() no está en ninguno de los
    // dos, como antes.
    if vistos.contains(&clave_ruta("profile/runtime.toml")) {
        return Err(other_game());
    }
    files.insert("profile/runtime.toml".into(), runtime.into_bytes());

    let name = sanear_texto_kit(&meta.name);
    // Nombre sin tope: un game.tsv plantado con un nombre de
    // megabytes generaba un kit.toml que el verificador luego
    // rechazaba sin decir por qué; mejor no convertir con motivo.
    if name.len() > 512 {
        return Err(not_converted());
    }
    let kit_toml = kit_toml(id, &name, version, &profile, &files)?;
    let entries: Vec<(&str, &[u8], bool)> = files
        .iter()
        .map(|(p, b)| (p.as_str(), b.as_slice(), true))
        .collect();
    // La carpeta no cambió a mitad: kit.tsv leído al empezar
    // y archivos de después mezclaban título/versión de un
    // kit con el perfil de otro si se actualizaba convirtiendo.
    let head_ahora = {
        use io::Read;
        let mut texto = String::new();
        abrir_sin_enlace(&kit_tsv)
            .and_then(|f| f.take((1 << 20) + 1).read_to_string(&mut texto))
            .ok()
            .map(|_| texto)
    };
    if head_ahora.as_deref() != Some(head.as_str()) {
        return Err(PnkError::new(
            "io",
            "El kit antiguo cambió mientras se convertía. Inténtalo otra vez.",
        ));
    }
    let pnk = build_pnk_zip(kit_toml.as_bytes(), None, &entries).map_err(|_| not_converted())?;
    // El contenedor admite 64 MiB: convertir un kit viejo de
    // 100 MB incompresibles daba por bueno un .pnk que luego
    // verificar/instalar rechazaban por tamano.
    if pnk.len() > pnk_format::MAX_ARCHIVE_BYTES {
        return Err(PnkError::new(
            "size",
            "Este kit antiguo convertido pasa de 64 MB y no cabe como kit .pnk.",
        ));
    }
    // A un temporal hermano y rename al final: un fallo no borra
    // ni pisa el archivo que hubiera en `out`.
    static SECUENCIA: std::sync::atomic::AtomicU64 =
        std::sync::atomic::AtomicU64::new(0);
    let padre = out
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    crate::podar_temporales(padre, ".pnk-convertido-");
    let mut temporal = None;
    for _ in 0..16 {
        let candidato = padre.join(format!(
            ".pnk-convertido-{}-{}",
            std::process::id(),
            SECUENCIA.fetch_add(1, std::sync::atomic::Ordering::Relaxed)
        ));
        use std::io::Write;
        match fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&candidato)
        {
            Ok(mut f) => {
                // sync antes del rename: sin él un corte dejaba en
                // `out` un .pnk truncado dado por convertido.
                if let Err(e) = f.write_all(&pnk).and_then(|()| f.sync_all()) {
                    let _ = fs::remove_file(&candidato);
                    return Err(io_error(e));
                }
                temporal = Some(candidato);
                break;
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(io_error(e)),
        }
    }
    let temporal = temporal.ok_or_else(|| {
        io_error(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "sin nombre temporal libre",
        ))
    })?;
    let temporal_identidad = crate::identidad_temporal(&temporal);
    let verificar = (|| -> Result<(), PnkError> {
        // Desde los bytes ya en memoria, no releyendo el
        // temporal: era otra copia entera del .pnk (hasta
        // 256 MB) junto al mapa de archivos y el zip.
        let kit = pnk::load(&pnk, &TrustPolicy::default()).map_err(|_| not_converted())?;
        if files
            .iter()
            .any(|(path, bytes)| kit.container.get(path) != Some(bytes))
        {
            return Err(PnkError::new(
                "io",
                "El kit convertido no se guardó bien. Inténtalo otra vez.",
            ));
        }
        // El temporal sigue siendo el que se escribió, no un
        // enlace puesto en su sitio antes del rename.
        // Por contenido tambien: escrito en el sitio (mismo
        // inodo) el rename dejaba un .pnk no verificado.
        let contenido_ok = abrir_sin_enlace(&temporal)
            .and_then(|f| {
                use io::Read;
                let mut datos = Vec::new();
                f.take(pnk.len() as u64 + 1)
                    .read_to_end(&mut datos)
                    .map(|_| datos)
            })
            .is_ok_and(|datos| datos == pnk);
        if !crate::temporal_intacto(&temporal, temporal_identidad) || !contenido_ok {
            return Err(PnkError::new(
                "io",
                "El kit convertido cambió mientras se guardaba. Inténtalo otra vez.",
            ));
        }
        fs::rename(&temporal, out).map_err(io_error)?;
        // fsync de la carpeta tras el rename: sin él un corte
        // resucitaba el .pnk anterior (o ninguno) aunque el
        // temporal estuviera sincronizado. Si el fsync falla,
        // el .pnk nuevo ya está puesto y verificado: devolver
        // error hacía reintentar la conversión entera o dar
        // por malo lo que ya vale.
        #[cfg(unix)]
        {
            let padre = out
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or_else(|| Path::new("."));
            if let Ok(d) = fs::File::open(padre) {
                let _ = d.sync_all();
            }
        }
        Ok(())
    })();
    if verificar.is_err() {
        let _ = fs::remove_file(&temporal);
    }
    verificar?;
    // En orden, no en el del paseo
    // (r235-08.1, arriba).
    descartados.sort();
    let answer = serde_json::json!({
        "title_id": id,
        "name": name,
        "version": version,
        "descartados": descartados,
        "total_descartados": total_descartados,
    });
    Ok(crate::with_ok(answer.to_string()))
}

/// Clave de duplicado en APFS: minúsculas Unicode y letra latina
/// acentuada descompuesta en base + marca combinante, para que
/// NFC y NFD casen. Sin crate de normalización en el árbol.
fn clave_ruta(ruta: &str) -> String {
    // Vía ASCII (r179-08.7): la ruta normal
    // del kit es ASCII y se decodificaba
    // carácter a carácter con to_lowercase
    // por archivo (hasta 4 096); sin no
    // ASCII no hay descomposición ni
    // Hangul que aplicar y la clave es la
    // ruta en minúsculas ASCII. Misma clave.
    if ruta.is_ascii() {
        return ruta.to_ascii_lowercase();
    }
    let mut clave = String::with_capacity(ruta.len());
    for c in ruta.chars().flat_map(char::to_lowercase) {
        // Griega con tonos/diéresis y cirílica compuesta: la
        // tabla latina de abajo no las descomponía y ώ/ω+U+0301
        // (o й/и+U+0306) entraban como dos archivos del .pnk
        // que en APFS son el mismo al instalar. Espejo de
        // clave_ruta_apfs del constructor C.
        match c {
            '\u{3ac}' => { clave.push_str("\u{3b1}\u{301}"); continue; }
            '\u{3ad}' => { clave.push_str("\u{3b5}\u{301}"); continue; }
            '\u{3ae}' => { clave.push_str("\u{3b7}\u{301}"); continue; }
            '\u{3af}' => { clave.push_str("\u{3b9}\u{301}"); continue; }
            '\u{3cc}' => { clave.push_str("\u{3bf}\u{301}"); continue; }
            '\u{3cd}' => { clave.push_str("\u{3c5}\u{301}"); continue; }
            '\u{3ce}' => { clave.push_str("\u{3c9}\u{301}"); continue; }
            '\u{3ca}' => { clave.push_str("\u{3b9}\u{308}"); continue; }
            '\u{3cb}' => { clave.push_str("\u{3c5}\u{308}"); continue; }
            '\u{390}' => { clave.push_str("\u{3b9}\u{308}\u{301}"); continue; }
            '\u{3b0}' => { clave.push_str("\u{3c5}\u{308}\u{301}"); continue; }
            '\u{450}' => { clave.push_str("\u{435}\u{300}"); continue; }
            '\u{451}' => { clave.push_str("\u{435}\u{308}"); continue; }
            '\u{453}' => { clave.push_str("\u{433}\u{301}"); continue; }
            '\u{457}' => { clave.push_str("\u{456}\u{308}"); continue; }
            '\u{45c}' => { clave.push_str("\u{43a}\u{301}"); continue; }
            '\u{45d}' => { clave.push_str("\u{438}\u{300}"); continue; }
            '\u{45e}' => { clave.push_str("\u{443}\u{306}"); continue; }
            '\u{439}' => { clave.push_str("\u{438}\u{306}"); continue; }
            _ => {}
        }
        // Hangul: sílaba y jamo sueltos, el mismo archivo en
        // APFS; descomposición algorítmica U+AC00..D7A3.
        if ('\u{ac00}'..='\u{d7a3}').contains(&c) {
            let sidx = c as u32 - 0xac00;
            clave.push(char::from_u32(0x1100 + sidx / 588).unwrap_or(c));
            clave.push(char::from_u32(0x1161 + (sidx % 588) / 28).unwrap_or(c));
            if sidx % 28 != 0 {
                clave.push(char::from_u32(0x11a7 + sidx % 28).unwrap_or(c));
            }
            continue;
        }
        let (base, marca) = match c {
            'à' => ('a', '\u{300}'), 'á' => ('a', '\u{301}'),
            'â' => ('a', '\u{302}'), 'ã' => ('a', '\u{303}'),
            'ä' => ('a', '\u{308}'), 'å' => ('a', '\u{30a}'),
            'ç' => ('c', '\u{327}'),
            'è' => ('e', '\u{300}'), 'é' => ('e', '\u{301}'),
            'ê' => ('e', '\u{302}'), 'ë' => ('e', '\u{308}'),
            'ì' => ('i', '\u{300}'), 'í' => ('i', '\u{301}'),
            'î' => ('i', '\u{302}'), 'ï' => ('i', '\u{308}'),
            'ñ' => ('n', '\u{303}'),
            'ò' => ('o', '\u{300}'), 'ó' => ('o', '\u{301}'),
            'ô' => ('o', '\u{302}'), 'õ' => ('o', '\u{303}'),
            'ö' => ('o', '\u{308}'), 'ø' => ('o', '\u{338}'),
            'ù' => ('u', '\u{300}'), 'ú' => ('u', '\u{301}'),
            'û' => ('u', '\u{302}'), 'ü' => ('u', '\u{308}'),
            'ý' => ('y', '\u{301}'), 'ÿ' => ('y', '\u{308}'),
            'ā' => ('a', '\u{304}'), 'ă' => ('a', '\u{306}'),
            'ą' => ('a', '\u{328}'), 'ć' => ('c', '\u{301}'),
            'ĉ' => ('c', '\u{302}'), 'ċ' => ('c', '\u{307}'),
            'č' => ('c', '\u{30c}'), 'ď' => ('d', '\u{30c}'),
            'ē' => ('e', '\u{304}'), 'ĕ' => ('e', '\u{306}'),
            'ė' => ('e', '\u{307}'), 'ę' => ('e', '\u{328}'),
            'ě' => ('e', '\u{30c}'), 'ĝ' => ('g', '\u{302}'),
            'ğ' => ('g', '\u{306}'), 'ġ' => ('g', '\u{307}'),
            'ģ' => ('g', '\u{327}'), 'ĥ' => ('h', '\u{302}'),
            'ĩ' => ('i', '\u{303}'), 'ī' => ('i', '\u{304}'),
            'ĭ' => ('i', '\u{306}'), 'į' => ('i', '\u{328}'),
            'ĵ' => ('j', '\u{302}'), 'ķ' => ('k', '\u{327}'),
            'ĺ' => ('l', '\u{301}'), 'ļ' => ('l', '\u{327}'),
            'ľ' => ('l', '\u{30c}'), 'ń' => ('n', '\u{301}'),
            'ņ' => ('n', '\u{327}'), 'ň' => ('n', '\u{30c}'),
            'ō' => ('o', '\u{304}'), 'ŏ' => ('o', '\u{306}'),
            'ő' => ('o', '\u{30b}'), 'ŕ' => ('r', '\u{301}'),
            'ŗ' => ('r', '\u{327}'), 'ř' => ('r', '\u{30c}'),
            'ś' => ('s', '\u{301}'), 'ŝ' => ('s', '\u{302}'),
            'ş' => ('s', '\u{327}'), 'š' => ('s', '\u{30c}'),
            'ţ' => ('t', '\u{327}'), 'ť' => ('t', '\u{30c}'),
            'ũ' => ('u', '\u{303}'), 'ū' => ('u', '\u{304}'),
            'ŭ' => ('u', '\u{306}'), 'ů' => ('u', '\u{30a}'),
            'ű' => ('u', '\u{30b}'), 'ų' => ('u', '\u{328}'),
            'ŵ' => ('w', '\u{302}'), 'ŷ' => ('y', '\u{302}'),
            'ź' => ('z', '\u{301}'), 'ż' => ('z', '\u{307}'),
            'ž' => ('z', '\u{30c}'),
            // APFS también pliega ſ/ς/µ (como clave_ruta_apfs
            // del constructor C): to_lowercase los dejaba y
            // dualſcreen/dualscreen no colisionaban.
            'ſ' => ('s', '\0'), 'ς' => ('σ', '\0'),
            'µ' => ('μ', '\0'),
            _ => (c, '\0'),
        };
        clave.push(base);
        if marca != '\0' {
            clave.push(marca);
        }
    }
    clave
}

/// Texto del kit viejo que entra en kit.toml/respuesta:
/// sin controles, bidi ni invisibles de formato que
/// falsifiquen la ficha (name/marker ya; builds no).
fn sanear_texto_kit(texto: &str) -> Cow<'_, str> {
    // Sin copia si nada se sanea
    // (r193-08.8): replace asignaba y
    // copiaba el texto entero también
    // limpio, que es lo normal, por
    // campo de cada build (hasta
    // 1.024) y por nombre/marker. Con
    // algo que sanear manda el
    // replace de siempre; el texto
    // saneado es el mismo.
    fn se_sanea(c: char) -> bool {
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
    // Una pasada (r195-08.10): any
    // escaneaba y replace reescaneaba
    // desde el principio. Se copia el
    // prefijo limpio solo al primer
    // carácter saneable; limpio sigue
    // prestado. Mismo texto saneado.
    let mut salida: Option<String> = None;
    for (i, c) in texto.char_indices() {
        if se_sanea(c) {
            match &mut salida {
                Some(s) => s.push(' '),
                None => {
                    let mut s =
                        String::with_capacity(texto.len());
                    s.push_str(&texto[..i]);
                    s.push(' ');
                    salida = Some(s);
                }
            }
        } else if let Some(s) = &mut salida {
            s.push(c);
        }
    }
    match salida {
        Some(s) => Cow::Owned(s),
        None => Cow::Borrowed(texto),
    }
}

fn other_game() -> PnkError {
    PnkError::new(
        "other_game",
        "Este kit trae archivos que no son de su juego.",
    )
}

fn is_title_id(s: &str) -> bool {
    s.len() == 16
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'A'..=b'F').contains(&b))
}

/// `X.Y.Z`, with a pre-release or build part or without.
fn is_semver(v: &str) -> bool {
    if v.len() > 64 {
        return false;
    }
    // Build tras el primer '+': otro '+' dentro, segmentos
    // vacíos o prerelease numérico con ceros a la izquierda
    // («1.2.3+build+extra», «1.2.3-01») no son semver y el
    // .pnk convertido moría al abrir en vez de caer a 0.0.0.
    let (sin_build, build) = match v.split_once('+') {
        Some((a, b)) => (a, Some(b)),
        None => (v, None),
    };
    let ids_ok = |parte: &str, numerico_sin_ceros: bool| {
        // Una pasada por id (r164-08.10): los
        // bytes se recorrían dos veces (clase
        // y todo-dígitos).
        !parte.is_empty()
            && parte.split('.').all(|id| {
                if id.is_empty() {
                    return false;
                }
                let mut todo_digitos = true;
                for b in id.bytes() {
                    if !(b.is_ascii_alphanumeric() || b == b'-') {
                        return false;
                    }
                    todo_digitos &= b.is_ascii_digit();
                }
                !(numerico_sin_ceros
                    && todo_digitos
                    && id.len() > 1
                    && id.starts_with('0'))
            })
    };
    if build.is_some_and(|b| !ids_ok(b, false)) {
        return false;
    }
    let (nucleo, pre) = match sin_build.split_once('-') {
        Some((a, b)) => (a, Some(b)),
        None => (sin_build, None),
    };
    if pre.is_some_and(|p| !ids_ok(p, true)) {
        return false;
    }
    // Sin Vec ni siete contains
    // (r164-08.10): el núcleo se
    // materializaba en un Vec y cada par
    // prohibido reescaneaba la versión por
    // kit juzgado; contar partes y mirar
    // los pares en la misma pasada de
    // clase dice lo mismo.
    let mut partes_nucleo = 0usize;
    let nucleo_ok = nucleo.split('.').all(|n| {
        partes_nucleo += 1;
        // Semver de verdad: sin ceros a la izquierda en
        // el nucleo («01.2.3» no abria como version).
        !n.is_empty()
            && n.bytes().all(|b| b.is_ascii_digit())
            && (n.len() == 1 || !n.starts_with('0'))
    }) && partes_nucleo == 3;
    let mut anterior = 0u8;
    let clase_y_pares_ok = v.bytes().all(|b| {
        let par_malo = matches!(
            (anterior, b),
            (b'.', b'.')
                | (b'-', b'.')
                | (b'.', b'-')
                | (b'-', b'+')
                | (b'+', b'-')
                | (b'+', b'.')
                | (b'.', b'+')
        );
        anterior = b;
        !par_malo
            && (b.is_ascii_alphanumeric() || b".-+".contains(&b))
    });
    nucleo_ok
        && clase_y_pares_ok
        // Prerelease/build no vacíos ni con segmentos vacíos:
        // «1.2.3-» pasaba y el .pnk convertido no abría.
        && !v.ends_with(['-', '+', '.'])
}

/// Every file below `dir`, by its path relative to `dir` with `/` separators,
/// en flujo (r181-08.2): walk retenía el Vec de todos los archivos (hasta
/// 4 096 parejas rel/PathBuf) y la cola de carpetas antes de procesar el
/// primero, también cuando el primer archivo ya rechazaba. Mismo orden de
/// paseo (carpeta a carpeta, subcarpetas en pila como antes), mismos topes
/// de carpetas/archivos/ruta y mismos rechazos por entrada.
struct PaseoKit {
    dirs: Vec<(String, PathBuf)>,
    actual: Option<(String, fs::ReadDir)>,
    carpetas: usize,
    archivos: usize,
    terminado: bool,
}

fn paseo_kit(dir: &Path) -> PaseoKit {
    PaseoKit {
        dirs: vec![(String::new(), dir.to_path_buf())],
        actual: None,
        carpetas: 0,
        archivos: 0,
        terminado: false,
    }
}

impl Iterator for PaseoKit {
    type Item = io::Result<(String, PathBuf)>;

    fn next(&mut self) -> Option<Self::Item> {
        loop {
            if self.terminado {
                return None;
            }
            if self.actual.is_none() {
                let (prefix, d) = self.dirs.pop()?;
                self.carpetas += 1;
                // Sin tope de carpetas, un millón de carpetas vacías
                // retenían la conversión; el de archivos no las contaba.
                if self.carpetas > 4096 {
                    self.terminado = true;
                    return Some(Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "demasiadas carpetas en el kit",
                    )));
                }
                match fs::read_dir(d) {
                    Ok(entradas) => {
                        self.actual = Some((prefix, entradas));
                    }
                    Err(e) => {
                        self.terminado = true;
                        return Some(Err(e));
                    }
                }
                continue;
            }
            // Entrada siguiente sin retener el
            // préstamo de la carpeta actual al
            // mutar el paseo después.
            let siguiente = self
                .actual
                .as_mut()
                .expect("actual presente")
                .1
                .next();
            let entry = match siguiente {
                None => {
                    self.actual = None;
                    continue;
                }
                Some(Err(e)) => {
                    self.terminado = true;
                    return Some(Err(e));
                }
                Some(Ok(entry)) => entry,
            };
            // Nombre no UTF-8: lossy lo renombraba y podía colisionar
            // con otro archivo o colocar mal el suyo.
            let nombre = match entry.file_name().into_string() {
                Ok(nombre) => nombre,
                Err(_) => {
                    self.terminado = true;
                    return Some(Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "nombre no UTF-8 en el kit",
                    )));
                }
            };
            // Controles/bidi en el nombre: entraban en el
            // .pnk y al instalar creaban archivos que
            // falsifican listas (pack_ios los rechaza).
            if nombre.chars().any(|c| {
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
            }) {
                self.terminado = true;
                return Some(Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "nombre con controles en el kit",
                )));
            }
            // Relativa montada una vez, con sitio
            // para la barra de carpeta: format!
            // por entrada y rel + "/" copiaban
            // el prefijo dos veces.
            let mut rel = {
                let prefix = &self
                    .actual
                    .as_ref()
                    .expect("actual presente")
                    .0;
                let mut rel = String::with_capacity(
                    prefix.len() + nombre.len() + 1,
                );
                rel.push_str(prefix);
                rel.push_str(&nombre);
                rel
            };
            let tipo = match entry.file_type() {
                Ok(tipo) => tipo,
                Err(e) => {
                    self.terminado = true;
                    return Some(Err(e));
                }
            };
            // Un enlace se leía siguiendo su destino fuera de la
            // carpeta, y un FIFO bloqueaba la lectura para siempre.
            if tipo.is_symlink() || (!tipo.is_dir() && !tipo.is_file()) {
                self.terminado = true;
                return Some(Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "enlace o archivo especial en el kit",
                )));
            }
            if rel.len() > 512 {
                // Ruta imposible en el .pnk (512 bytes): sin
                // tope, un árbol profundo construía prefijos
                // cada vez más largos (cuadrático en memoria).
                self.terminado = true;
                return Some(Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "ruta demasiado larga en el kit",
                )));
            }
            if tipo.is_dir() {
                // La cola también cuenta: un millón de carpetas
                // en una sola se encolaban enteras antes de que
                // el tope de carpetas mirara ninguna.
                if self.dirs.len() + self.carpetas > 4096 {
                    self.terminado = true;
                    return Some(Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "demasiadas carpetas en el kit",
                    )));
                }
                rel.push('/');
                self.dirs.push((rel, entry.path()));
            } else {
                self.archivos += 1;
                if self.archivos > 4096 {
                    self.terminado = true;
                    return Some(Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "demasiadas entradas en el kit",
                    )));
                }
                return Some(Ok((rel, entry.path())));
            }
        }
    }
}

/// El paseo entero recogido, solo para los tests que lo juzgan así.
#[cfg(test)]
fn walk(dir: &Path) -> io::Result<Vec<(String, PathBuf)>> {
    paseo_kit(dir).collect()
}

/// Minúsculas con el plegado APFS que to_lowercase no hace
/// (ſ->s, ς->σ, µ->μ): evil.ſo/prod.keyſ son evil.so/
/// prod.keys en el iPhone y la guarda ASCII los dejaba pasar
/// a profile/ del .pnk convertido.
pub(crate) fn plegar_caso_apfs(s: &str) -> Cow<'_, str> {
    // Vía rápida ASCII (r162-08.10): sin
    // mayúsculas ASCII ni caracteres no
    // ASCII (ſ/ς/µ incluidos) el plegado
    // es la propia cadena, y chars() +
    // to_lowercase la decodificaba entera
    // por archivo (hasta 4 096, y trust
    // juzga cada entrada con ella).
    // Prestada si no cambia (r196-08.1):
    // to_string() la copiaba igual en
    // esa vía, que es la normal, y los
    // llamadores solo la leen.
    if s.bytes()
        .all(|b| b < 128 && !b.is_ascii_uppercase())
    {
        return Cow::Borrowed(s);
    }
    Cow::Owned(
        s.chars()
            .flat_map(char::to_lowercase)
            .map(|c| match c {
                'ſ' => 's',
                'ς' => 'σ',
                'µ' => 'μ',
                _ => c,
            })
            .collect(),
    )
}

/// Where a file of the older kit goes in the `.pnk`, or None when no `.pnk` carries it. Its compiled profile.bin stays
/// behind, as the app compiles its own, and so do the shader programs, which the app brings.
/// Claves/código/datos por componente (r89): «prod.keys »,
/// «prod.keys.», «prod.keys/datos», «prod.keys.txt» y
/// «evil.py » pasaban el ends_with exacto y entraban en
/// profile/ del .pnk convertido. Prefijos por punto,
/// como _nombre_prohibido_kit del packer. La tilde de
/// backup tampoco disfraza (r90): «prod.keys~» y
/// «evil.py~» pasaban aquí y en el packer. La usa
/// también la prevalidación de entradas .pnk de
/// trust.rs, porque el guard del vendor es exacto.
pub(crate) fn nombre_prohibido(lower: &str) -> bool {
    // Barra invertida como separador, como el packer:
    // «profile\main» o «profile\romfs\datos.bin» no
    // casaban por componentes aquí (r95).
    // Sin barra no hay copia (r159-08.10):
    // replace asignaba el nombre entero por
    // entrada (4 096, y trust juzga central
    // y local de cada una).
    let con_barras;
    let lower = if lower.contains('\\') {
        con_barras = lower.replace('\\', "/");
        &con_barras
    } else {
        lower
    };
    // Particiones de firmware sin extensión (r95).
    const NOMBRES: &[&str] = &[
        "prod.keys", "title.keys", "dev.keys", "main.npdm",
        "package1", "package2", "boot0", "boot1", "prodinfo",
        "cal0", "rawnand", "bct", "firmware.bin",
        // Secretos/carpetas de credenciales y build sin
        // extensión (r96, espejo del packer): .env,
        // id_rsa, credentials.json o .ssh/config
        // entraban en profile/ del .pnk convertido y,
        // vía trust, en el árbol instalado.
        ".env", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
        "credentials", "authorized_keys", "known_hosts",
        ".netrc", ".npmrc", ".pypirc", ".git-credentials",
        ".htpasswd", "wallet", "cookies", "token.json",
        "auth.json", ".ssh", ".git", ".aws", ".gnupg",
        ".kube", "makefile", "dockerfile", "gemfile",
        "rakefile", "justfile", "cmakelists", "package.json",
        // Secretos sin extension (r98, espejo del
        // packer): shadow/passwd, .pgpass,
        // .gitmodules, kubeconfig o .envrc entraban
        // en profile/ del .pnk convertido y, via
        // trust, en el arbol instalado.
        "shadow", "passwd", "gshadow", ".pgpass",
        ".gitmodules", ".gitconfig", ".dockercfg",
        ".terraformrc", ".my.cnf", "kubeconfig", ".envrc",
        // Historial/navegador/clave (r99, espejo
        // del packer): history, logins.json,
        // deploy_key, password o .codex/config
        // entraban en profile/ del .pnk y, via
        // trust, en el arbol instalado.
        "history", "bookmarks", "logins.json", "login data", "deploy_key",
        "privkey", "signing-key", "password", "secret", "id_ed25519_sk",
        "id_ecdsa_sk", "id_xmss", ".codex", ".claude", ".vault-token",
        ".bash_history", ".python_history", ".zsh_history",
    ];
    // Claves sin extensión o con sufijo (r95),
    // por primera letra abajo (r197-08.7).
    // Como _nombre_prohibido_kit (r91): la lista del
    // vendor dejaba pasar ticket/cert/nacp/cnmt/npdm
    // (datos y clave del juego) y elf/ips/dll/exe/kip
    // y pyw/pyd/pth (código) al .pnk convertido y, vía
    // trust::revisar_nombres_kit, al árbol instalado.
    // Como _nombre_prohibido_kit (r94): contenedores/
    // imágenes del juego (.img/.sarc/.pack…), scripts
    // (.sh/.wasm/.jar…) y archivos anidados (.zip/
    // .pnk… con claves/código/datos dentro) pasaban
    // al .pnk convertido y, vía trust, al instalado.
    // El .gz a secas no: el pso_manifest.tsv.gz del
    // perfil es legítimo.
    // Como _nombre_prohibido_kit (r95): juego de otra
    // consola, contenedor de clave, anidado comprimido
    // o código de otro lenguaje pasaban el .pnk y
    // oldkit aunque el empaquetador ya vetaba casi
    // todos en tools.zip.
    const EXT: &[&str] = &[
        ".nsp", ".nsz", ".xci", ".xcz", ".nca", ".ncz", ".nso", ".nro",
        ".nup", ".keys", ".key", ".pem", ".p12", ".minisign", ".py",
        ".pyc", ".so", ".dylib", ".tik", ".cert", ".nacp", ".cnmt",
        ".npdm", ".kip", ".elf", ".ips", ".ips32", ".dll", ".exe",
        ".pyw", ".pyd", ".pth", ".img", ".iso", ".rom", ".wad",
        ".pak", ".nrr", ".sarc", ".pack", ".sh", ".command", ".bat",
        ".cmd", ".ps1", ".wasm", ".jar", ".zip", ".tar", ".tgz",
        ".7z", ".rar", ".pnk", ".apk", ".ipa", ".3ds", ".3dsx",
        ".cia", ".cci", ".cxi", ".nds", ".dsi", ".gb", ".gba",
        ".gbc", ".nes", ".sfc", ".smc", ".n64", ".z64", ".v64",
        ".wbfs", ".rvz", ".gcm", ".gcz", ".cso", ".chd", ".nkit",
        ".wud", ".wux", ".rpx", ".dol", ".self", ".sprx", ".vpk",
        ".pbp", ".ciso", ".wia", ".pfx", ".gpg", ".pgp", ".asc",
        ".crt", ".cer", ".der", ".jks", ".keystore", ".ppk",
        ".ovpn", ".kdbx", ".age", ".bks", ".p7b", ".pkcs12",
        ".keytab", ".krb5cc", ".jwk", ".xz", ".bz2", ".zst",
        ".lz4", ".cab", ".dmg", ".deb", ".rpm", ".msi",
        ".appimage", ".crx", ".whl", ".egg", ".gem", ".nupkg",
        ".aab", ".xapk", ".apks", ".snap", ".flatpak", ".tbz2",
        ".txz", ".br", ".sz", ".zpaq", ".lzh", ".arj", ".ace",
        ".zoo", ".arc", ".sit", ".hqx", ".js", ".mjs", ".cjs",
        ".ts", ".tsx", ".jsx", ".rb", ".pl", ".pm", ".lua",
        ".php", ".vbs", ".wsf", ".hta", ".scpt", ".applescript",
        ".psm1", ".psd1", ".zsh", ".fish", ".ksh", ".csh",
        ".bash", ".cs", ".swift", ".kt", ".kts", ".java",
        ".class", ".dex", ".aar", ".a", ".o", ".obj", ".lib",
        ".res", ".tlb", ".ocx", ".cpl", ".drv", ".efi", ".sys",
        ".com", ".scr", ".lnk", ".url", ".desktop", ".service",
        ".workflow", ".action",
        // Fuente nativa, bundles Apple y resto de otra
        // consola/licencia (r96, espejo del packer): el
        // .c/.rs/.go/.metal, un evil.app/…/evil, un
        // .pkg/.rap/.cue o un pickle/.db/.token pasaban
        // el .pnk y oldkit aunque .js/.lua ya caían.
        ".c", ".h", ".cpp", ".cc", ".cxx", ".c++", ".hpp",
        ".hh", ".hxx", ".h++", ".inc", ".inl", ".ipp", ".tpp",
        ".m", ".mm", ".rs", ".go", ".asm", ".s", ".cu", ".cuh",
        ".zig", ".nim", ".d", ".scala", ".sc", ".groovy",
        ".gradle", ".hs", ".lhs", ".ml", ".mli", ".clj",
        ".cljs", ".cljc", ".ex", ".exs", ".erl", ".hrl",
        ".jl", ".r", ".v", ".sv", ".vhdl", ".vhd", ".f90",
        ".f95", ".for", ".pas", ".dpr", ".metal", ".glsl",
        ".hlsl", ".wgsl", ".vert", ".frag", ".geom", ".tesc",
        ".tese", ".pyx", ".pxd", ".pxi", ".ipynb", ".cmake",
        ".mk", ".bc", ".ll", ".def", ".exp", ".pdb", ".ko",
        ".vxd", ".app", ".framework", ".kext", ".xpc",
        ".appex", ".plugin", ".bundle", ".prefpane",
        ".qlgenerator", ".saver", ".component", ".driver",
        ".dext", ".systemextension", ".wdgt", ".xcodeproj",
        ".xcworkspace", ".playground", ".xcplayground",
        ".pkg", ".pup", ".rap", ".rif", ".cetk", ".sfo",
        ".xex", ".xbe", ".cue", ".ccd", ".mds", ".dsk",
        ".adf", ".atr", ".gdi", ".cdi", ".nrg", ".smdh",
        ".mai", ".xcp", ".odex", ".vdex", ".art", ".apkm",
        ".appx", ".msix", ".mpkg", ".edat", ".sdat", ".psarc",
        ".pk3", ".pk4", ".bsp", ".uasset", ".umap", ".unity",
        ".prefab", ".assets", ".pickle", ".pkl", ".joblib",
        ".npy", ".npz", ".db", ".sqlite", ".sqlite3", ".sql",
        ".duckdb", ".mdb", ".accdb", ".onnx", ".pt", ".ckpt",
        ".safetensors", ".gguf", ".env", ".token", ".agekey",
        ".mobileprovision", ".provisionprofile", ".keychain",
        ".keychain-db", ".cred", ".credentials", ".secret",
        ".secrets", ".passwd", ".auth", ".cookie", ".cookies",
        ".session", ".otp", ".totp", ".mnemonic", ".bip39",
        ".xprv", ".wif", ".keyfile", ".keyring", ".jceks",
        ".cacerts", ".truststore", ".p8", ".p10", ".csr",
        ".crl", ".srl", ".rnd", ".lha", ".lz", ".lzo", ".zz",
        ".z01", ".par2", ".torrent", ".aria2", ".crdownload",
        ".download", ".part", ".sparseimage", ".qcow",
        ".qcow2", ".vdi", ".vhd", ".vhdx", ".vmdk", ".ova",
        ".ovf", ".box", ".hdd", ".pvm", ".utm",
        // Activos del juego, media, guardado y config
        // ejecutable (r97, espejo del packer): el
        // .bfres/.bntx/.szs, la media .png/.wav/.mp4,
        // el guardado .sav/.state, el .plist/
        // .mobileconfig/.terminal o el .pdf/.fbx
        // entraban en profile/ del .pnk convertido
        // y, via trust, en el arbol instalado.
        ".bfres", ".bntx", ".szs", ".byaml", ".byml", ".msbt",
        ".msbp", ".bflim", ".bfstm", ".bcstm", ".bfsar", ".bfarc",
        ".bars", ".bwav", ".lopus", ".rstb", ".bftex", ".g1t",
        ".g1m", ".bfcha", ".bfcln", ".bffnt", ".bfrsd", ".yaz0",
        ".tex", ".anim", ".png", ".jpg", ".jpeg", ".gif",
        ".webp", ".bmp", ".tga", ".dds", ".ktx", ".astc",
        ".wav", ".mp3", ".ogg", ".flac", ".aac", ".opus",
        ".m4a", ".mp4", ".mov", ".mkv", ".webm", ".avi",
        ".wmv", ".mpg", ".mpeg", ".mid", ".midi", ".ttf",
        ".otf", ".woff", ".woff2", ".sav", ".srm", ".state",
        ".save", ".slot", ".dsv", ".duc", ".m3u", ".cht",
        ".eep", ".mpk", ".mcr", ".gci", ".plist", ".mobileconfig",
        ".terminal", ".webloc", ".inetloc", ".wflow", ".alfredworkflow", ".xml",
        ".yaml", ".yml", ".ini", ".cfg", ".conf", ".properties",
        ".reg", ".inf", ".pdf", ".doc", ".docx", ".docm",
        ".xls", ".xlsx", ".xlsm", ".ppt", ".pptx", ".pptm",
        ".odt", ".epub", ".mobi", ".azw3", ".cbz", ".cbr",
        ".psd", ".ai", ".blend", ".fbx", ".gltf", ".glb",
        ".usdz", ".swf", ".air", ".appxbundle", ".msixbundle", ".eappx",
        ".xap", ".unity3d", ".pck",
        // Layout/audio que quedaba, web ejecutable,
        // motor ajeno, retro, archivo, firmware y
        // media/documento que quedaba (r98, espejo
        // del packer): el .bflyt/.acb/.wem, la
        // pagina .html/.svg, el atajo .shortcut, el
        // .utoc/.rpa/.rgssad, la ROM .d64/.a26, el
        // .cpio/.wim, el firmware .hex/.dfu, el
        // volcado .dmp/.har, la foto .heic, el
        // correo .eml/.pst o el 3D .stl entraban en
        // profile/ del .pnk convertido y, via
        // trust, en el arbol instalado.
        ".bflyt", ".bflan", ".bfma", ".bgsh", ".acb",
        ".awb", ".hca", ".adx", ".vag", ".at3", ".xma",
        ".wem", ".bnk", ".fsb", ".scd", ".strm",
        ".brstm", ".brsar", ".brfnt", ".tpl", ".bti",
        ".bmd", ".bdl", ".gtx", ".gsh", ".nut", ".pvr",
        ".pkm", ".etc2", ".html", ".htm", ".xhtml",
        ".svg", ".css", ".scss", ".sass", ".less",
        ".vue", ".svelte", ".astro", ".shortcut",
        ".scptd", ".service", ".socket", ".timer",
        ".mount", ".automount", ".swap", ".target",
        ".path", ".slice", ".scope", ".device",
        ".nspawn", ".container", ".volume", ".network",
        ".kube", ".quadlet", ".directory", ".link",
        ".node", ".wat", ".wast", ".wit", ".xaml",
        ".axml", ".storyboard", ".xib", ".entitlements",
        ".apns", ".tscn", ".tres", ".rpy", ".gd",
        ".qml", ".ui", ".utoc", ".ucas", ".upk",
        ".rpa", ".rpyc", ".rgssad", ".rgss2a",
        ".rgss3a", ".rvdata2", ".obb", ".tipa",
        ".cpio", ".xar", ".wim", ".esd", ".swm",
        ".shar", ".sitx", ".sea", ".s19", ".dfu",
        ".ota", ".nand", ".emmc", ".hex", ".srec",
        ".fw", ".dump", ".dmp", ".core", ".mdmp",
        ".hprof", ".har", ".pcap", ".pcapng", ".etl",
        ".evtx", ".crash", ".trace", ".t64", ".a26",
        ".a52", ".a78", ".j64", ".mx1", ".mx2", ".ws",
        ".ngc", ".arduboy", ".fds", ".unf", ".unif",
        ".swc", ".fig", ".mgd", ".agb", ".32x", ".gen",
        ".smd", ".d64", ".prg", ".tzx", ".pce", ".lnx",
        ".jag", ".tap", ".sna", ".z80", ".trd", ".scl",
        ".fdi", ".hdf", ".adz", ".ipf", ".dms", ".wsc",
        ".ngp", ".vb", ".sms", ".gg", ".heic", ".heif",
        ".avif", ".icns", ".ico", ".cur", ".ani",
        ".flv", ".3gp", ".m4v", ".wma", ".aiff", ".aif",
        ".caf", ".amr", ".dts", ".eac3", ".ac3", ".ape",
        ".wv", ".dsf", ".dff", ".mka", ".ogv", ".eml",
        ".mbox", ".msg", ".ics", ".vcf", ".vcs", ".pst",
        ".ost", ".olm", ".emlx", ".rtf", ".ods", ".ots",
        ".ott", ".pages", ".numbers", ".keynote",
        ".wpd", ".lwp", ".sxw", ".abw", ".hwp", ".hwpx",
        ".stl", ".dae", ".dwg", ".dxf", ".step", ".stp",
        ".iges", ".igs", ".3mf", ".amf", ".gcode",
        ".scad", ".skp", ".max", ".lwo", ".lws", ".ply",
        ".x3d", ".wrl", ".vrml", ".3dm", ".rvt", ".ifc",
        ".tfstate", ".tfvars", ".tfplan", ".bak",
        ".swp", ".tmp", ".sig", ".minisig", ".parquet",
        ".arrow", ".avro", ".orc", ".feather", ".h5",
        ".hdf5", ".tflite", ".mlmodel", ".mlpackage",
        ".coreml", ".ggml", ".litertlm", ".jsonl",
        ".geojson", ".kml", ".gpx", ".log",
        // Nintendo/media/secreto/codigo que
        // quedaba (r99, espejo del packer): el
        // .brres/.bcsar/.sharc/.tmd/.wup, el
        // .ktx2/.exr/.bik/.srt/.mod, el
        // .bios/.enc/.kdb/.wal/.vault y el
        // .awk/.coffee/.php3/.sln/.patch/.ear/
        // .chm/.usd entraban en profile/ del
        // .pnk convertido y, via trust, en el
        // arbol instalado.
        ".bfgrp", ".sharc", ".sharcb", ".bphcl", ".ainb", ".baev", ".bxml",
        ".brres", ".bres", ".brmdl", ".brtex", ".brlan", ".brlyt",
        ".brseq", ".brbnk", ".brwar", ".rwav", ".rseq", ".rbnk", ".rwar",
        ".rlyt", ".rlan", ".rfnt", ".rres", ".rmdl", ".rtex", ".szp",
        ".yaz", ".tmd", ".icn", ".bnr", ".bcsar", ".bcfnt", ".bclim",
        ".bcres", ".bctex", ".bclyt", ".bclan", ".cfa", ".3dz", ".wua",
        ".wuhb", ".wup", ".rpl", ".zso", ".trp", ".xdbf", ".gpd", ".stfs",
        ".xiso", ".ktx2", ".basis", ".exr", ".hdr", ".tiff", ".tif",
        ".jp2", ".jxl", ".qoi", ".pcx", ".xbm", ".xpm", ".ppm", ".pgm",
        ".pbm", ".pnm", ".dng", ".cr2", ".nef", ".arw", ".psb", ".xcf",
        ".kra", ".ora", ".sai", ".bik", ".bk2", ".roq", ".mve", ".pss",
        ".sfd", ".fev", ".aax", ".m4b", ".m4p", ".ra", ".rm", ".voc",
        ".gsm", ".mmf", ".srt", ".ass", ".vtt", ".f4v", ".m2ts", ".mts",
        ".vob", ".asf", ".rmvb", ".mod", ".xm", ".it", ".s3m", ".spc",
        ".bios", ".enc", ".encrypted", ".kdb", ".wal", ".shm", ".journal",
        ".ldf", ".mdf", ".ndf", ".dd", ".mem", ".sst", ".ldb", ".sdf",
        ".dbf", ".ccache", ".1pux", ".psafe3", ".kirbi", ".vault",
        ".wallet", ".apikey", ".creds", ".hmac", ".rsa", ".ecdsa",
        ".ed25519", ".priv", ".private", ".p7", ".p7c", ".p7m", ".p7r",
        ".p7s", ".pkcs7", ".pkcs8", ".x509", ".certificate", ".snk",
        ".mar", "history", ".awk", ".bas", ".coffee", ".php3", ".php4",
        ".php5", ".phps", ".phtml", ".jsp", ".asp", ".aspx", ".erb",
        ".ejs", ".sln", ".slnx", ".xcconfig", ".ninja", ".ld", ".patch",
        ".diff", ".map", ".dwp", ".ear", ".war", ".zipx", ".uha", ".pea",
        ".dar", ".lzx", ".kgb", ".alz", ".gadget", ".scf", ".shb", ".shs",
        ".vbe", ".jse", ".wsh", ".application", ".xbap", ".vsix",
        ".snupkg", ".chm", ".lit", ".opf", ".fb2", ".djvu", ".xps",
        ".oxps", ".prc", ".azw", ".cbt", ".usd", ".shp", ".shx", ".prj",
        ".eot", ".ttc", ".dfont", ".fon", ".fnt", ".bdf", ".pcf", ".props",
        ".targets", ".fsx", ".fsi", ".fsproj", ".vbproj",
        // Evento Nintendo, firmware Apple, disco,
        // extension, playlist, documento y proyecto
        // (r100, espejo del packer).
        ".bfevfl", ".bfevtm", ".blarc", ".bfseq", ".gma", ".vdf", ".grf", ".dem", ".ipsw", ".ipcc", ".sparsebundle", ".daa", ".uif", ".toast", ".cdr", ".xpi", ".safariextz", ".oex", ".nex", ".msp", ".mst", ".msm", ".m3u8", ".pls", ".idx", ".sub", ".nfo", ".diz", ".rmd", ".qmd", ".org", ".adoc", ".rst", ".sty", ".cls", ".bib", ".dtx", ".cts", ".tf", ".hcl", ".nix", ".lock", ".opvault", ".agilekeychain", ".vcxproj", ".wixproj", ".wxs", ".wxi", ".suo", ".ipch", ".tlog", ".pch", ".gch", ".ilk", ".rc",
    ];
    // Módulos exefs sin extensión (r92): main/rtld/sdk/
    // subsdkN son el código NSO del juego y la guarda por
    // extensión no los veía; entraban en profile/ del .pnk
    // convertido y, vía trust, en el árbol instalado.
    // Solo el componente final: sdk/ o main/ con tablas
    // dentro es carpeta de perfil, no un módulo.
    // Último tramo sin partir entero
    // (r189-08.2): split+filter recorría
    // la ruta entera y montaba el
    // iterador por entrada juzgada
    // (trust juzga central y local de
    // cada una, 4 096). Quitar las
    // barras finales y tomar tras la
    // última da el mismo último
    // componente no vacío. Mismo
    // veredicto.
    let sin_barras = lower.trim_end_matches('/');
    let ultimo = sin_barras
        .rsplit('/')
        .next()
        .unwrap_or("")
        .trim_end_matches([' ', '.', '~']);
    if matches!(ultimo, "main" | "rtld" | "sdk")
        || ultimo
            .strip_prefix("subsdk")
            .is_some_and(|n| {
                !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())
            })
    {
        return true;
    }
    // Índices de la guarda (r143-08.13, espejo del
    // packer): prefijos por punto × ~1033 extensiones
    // seguía siendo cuadrático dentro del tope de 512
    // bytes de r142 —un nombre de solo puntos y una
    // letra probaba 511 prefijos contra toda la lista,
    // y trust juzga central y local de cada entrada—.
    // Casi toda extensión empieza por punto y ninguna
    // trae otro punto dentro, así que solo puede casar
    // empezando en un punto del nombre y acabando en
    // otro punto o al final: basta probar esos
    // candidatos (≤17 bytes) en un conjunto. La única
    // sin punto inicial («history») se prueba aparte y
    // los nombres exactos solo en prefijos no más
    // largos que el nombre prohibido más largo. Misma
    // semántica que prefijos × extensiones.
    // Nombres exactos en conjunto
    // (r180-08.5): NOMBRES.contains
    // escaneaba la lista entera por punto
    // de cada componente juzgado (4.096
    // entradas, central y local en trust).
    // Mismo veredicto.
    static DATOS: std::sync::OnceLock<(
        std::collections::HashSet<&'static str>,
        usize,
        Vec<&'static str>,
        usize,
        std::collections::HashSet<&'static str>,
    )> = std::sync::OnceLock::new();
    // nombre_max también una vez
    // (r159-08.10): se recorría NOMBRES
    // entero por entrada juzgada.
    let (ext_set, ext_max, sin_punto, nombre_max,
         nombres_set) =
        DATOS.get_or_init(|| {
        (
            EXT.iter().copied().collect(),
            EXT.iter()
                .filter(|e| {
                    e.starts_with('.') && !e[1..].contains('.')
                })
                .map(|e| e.len())
                .max()
                .unwrap_or(0),
            EXT.iter()
                .copied()
                .filter(|e| {
                    !e.starts_with('.') || e[1..].contains('.')
                })
                .collect(),
            NOMBRES.iter().map(|n| n.len()).max().unwrap_or(0),
            NOMBRES.iter().copied().collect(),
        )
    });
    lower.split('/').any(|comp| {
        let pelada = comp.trim_end_matches([' ', '.', '~']);
        // romfs/exefs/firmware a secas, no por prefijo
        // de punto: romfs.tsv es del perfil (r95).
        if matches!(pelada, "romfs" | "exefs" | "firmware")
            // Prefijos por primera letra
            // (r197-08.7): los once
            // starts_with se probaban por
            // componente de cada entrada
            // juzgada (4 096, central y
            // local en trust). Mismos
            // prefijos y mismo veredicto.
            || (match pelada.as_bytes().first() {
                Some(b'm') => {
                    pelada.starts_with("master_key")
                        || pelada.starts_with("masterkey")
                        || pelada.starts_with("master-key")
                }
                Some(b't') => {
                    pelada.starts_with("titlekey")
                        || pelada.starts_with("title_key")
                        || pelada.starts_with("tsec_key")
                }
                Some(b'k') => {
                    pelada.starts_with("keyblob")
                }
                Some(b'b') => {
                    pelada.starts_with("biskey")
                        || pelada.starts_with("bis_key")
                }
                Some(b'c') => {
                    pelada.starts_with("console_key")
                }
                Some(b'd') => {
                    pelada.starts_with("device_key")
                }
                _ => false,
            })
        {
            return true;
        }
        // Puntos en una pasada (r162-08.9,
        // r181-08.9): puntos() se recreaba
        // tres veces por componente y, en
        // sin_punto, por cada extensión sin
        // punto probando ends_with por punto
        // (trust juzga central y local de
        // cada entrada, 4 096). Nombres,
        // extensiones y sin_punto se juzgan
        // en la misma pasada sobre los
        // puntos; mismo veredicto.
        // Puntos por bytes (r194-08.10):
        // char_indices decodificaba cada
        // carácter del componente y el
        // contains('.') del candidato lo
        // reescaneaba por largo probado, en
        // cada entrada juzgada (4 096,
        // central y local en trust). El
        // punto es ASCII: su byte solo es
        // él, y como fin crece de uno en
        // uno, un segundo punto en el
        // candidato es justo el byte final
        // al entrar (antes ya se paró).
        for d in pelada.bytes().enumerate().filter_map(
            |(d, b)| (b == b'.').then_some(d),
        ) {
            if d <= *nombre_max
                && nombres_set.contains(&pelada[..d])
            {
                return true;
            }
            if sin_punto
                .iter()
                .any(|e| pelada[..d].ends_with(e))
            {
                return true;
            }
            let mut fin = d + 2;
            while fin <= pelada.len() && fin - d <= *ext_max {
                if !pelada.is_char_boundary(fin) {
                    fin += 1;
                    continue;
                }
                let candidato = &pelada[d..fin];
                if pelada.as_bytes()[fin - 1] == b'.' {
                    // Todo candidato más largo desde
                    // este punto también trae ese
                    // segundo punto.
                    break;
                }
                if ext_set.contains(candidato)
                    && (fin == pelada.len()
                        || pelada[fin..].starts_with('.'))
                {
                    return true;
                }
                fin += 1;
            }
        }
        if pelada.len() <= *nombre_max
            && nombres_set.contains(pelada)
        {
            return true;
        }
        sin_punto
            .iter()
            .any(|e| pelada.ends_with(e))
    })
}

fn place(rel: &str, id: &str) -> Result<Option<String>, PnkError> {
    let lower = plegar_caso_apfs(rel);
    // Metadatos de macOS al re-zipar el kit viejo
    // (r249-08.1): __MACOSX/, .DS_Store y los
    // AppleDouble «._» en la raíz o dentro de la
    // carpeta no casaban con profiles/ ni dm/games/
    // y rechazaban la conversión entera como de
    // otro juego. Se dejan fuera y se nombran en
    // descartados, como ya filtra ModKits; nunca
    // entran en el .pnk.
    let base_previa = lower.rsplit('/').next().unwrap_or(&lower);
    if base_previa.starts_with("._")
        || lower
            .split('/')
            .any(|p| p == "__macosx" || p == ".ds_store")
    {
        return Ok(None);
    }
    // .so/.dylib y barra invertida también: el .pnk convertido
    // los llevaba y el packer lo rechazaba entero al colocarlo
    // (un kit es solo datos, como el zip local).
    if nombre_prohibido(&lower)
        || rel.contains('\\')
        || validate_zero_game_data(&lower).is_err()
    {
        return Err(PnkError::new(
            "code",
            "Este kit trae código o archivos del juego, y un kit no puede traerlos.",
        ));
    }
    // En otra caja también es el manifiesto
    // (r249-08.2): en APFS convert() lo lee como
    // kit.tsv aunque se llame KIT.TSV, y place()
    // lo rechazaba como de otro juego.
    if lower == "kit.tsv" {
        return Ok(None);
    }
    // Prefijos sin caja ASCII (r249-08.2): un kit
    // re-zipado con DM/GAMES/<id>/ o Profiles/
    // es el mismo kit en APFS, como ya se
    // juzgaban sin caja las tablas y lo que se
    // deja fuera; la comparación exacta lo
    // rechazaba entero. El id en minúsculas en
    // la carpeta también casa.
    fn prefijo_sin_caja<'a>(
        rel: &'a str,
        prefijo: &str,
    ) -> Option<&'a str> {
        rel.get(..prefijo.len())
            .filter(|cabeza| {
                cabeza.eq_ignore_ascii_case(prefijo)
            })
            .map(|_| &rel[prefijo.len()..])
    }
    if let Some(play) = prefijo_sin_caja(rel, "profiles/")
        .and_then(|r| prefijo_sin_caja(r, id))
        .and_then(|r| r.strip_prefix('.'))
    {
        return match plegar_caso_apfs(play).as_str() {
            "seed" => Ok(Some("seeds/vk_prewarm.bin".into())), // the profile's vk_prewarm.bin, byte for byte
            "profile.bin" | "programs" => Ok(None),
            _ => Err(other_game()),
        };
    }
    let sub = prefijo_sin_caja(rel, "dm/games/")
        .and_then(|r| prefijo_sin_caja(r, id))
        .and_then(|r| r.strip_prefix('/'))
        .ok_or_else(other_game)?;
    // Base desde el plegado entero
    // (r160-08.10): se replegaba la base y
    // luego sub entero, y LEFT_OUT y cada
    // componente se replegaban por entrada
    // (4 096), aunque lower ya trae la ruta
    // plegada tramo a tramo (el plegado es
    // por carácter y «/» no cambia).
    let base = lower.rsplit('/').next().unwrap_or(&lower);
    // Sin caso en lo que se deja fuera o va a shaders/base:
    // en APFS VK_PREWARM.BIN/Shader_Map.tsv/pc_build.tsv son
    // el archivo que el host/packer abre por el nombre en
    // minúsculas, y con la comparación exacta entraban como
    // profile/ saltándose el «se queda fuera» del original.
    // sub plegado sin replegar: es la cola de
    // lower tras el prefijo plegado; el
    // prefijo «dm/games/<id>/» es ASCII y el
    // id ya viene en mayúsculas, así que su
    // plegado mide lo mismo en bytes.
    let sub_lower = &lower[rel.len() - sub.len()..];
    // Game.tsv en la raíz es el game.tsv del kit
    // (r249-08.2): sub != base exacto lo rechazaba
    // como de otro juego aunque en APFS es el
    // mismo archivo; en subcarpeta sigue fuera.
    if sub.contains(':')
        || ((base == "game.tsv" || base == "patches.tsv")
            && sub_lower != base)
    {
        return Err(other_game());
    }
    let build_output = |p: &str| {
        ["__pycache__", ".ds_store", "bin", "obj"].contains(&p)
    };
    Ok(
        if LEFT_OUT_PLEGADO.contains(&sub_lower)
            || sub_lower.starts_with("mod_ports/")
            || sub_lower.split('/').any(build_output)
        {
            None
        } else if sub_lower == "game.tsv"
            || sub_lower == "patches.tsv"
        {
            // Nombre canónico en el .pnk, como las
            // tablas de shaders de abajo.
            Some(format!("profile/{sub_lower}"))
        } else if SHADER_TABLES.contains(&sub_lower.as_str()) {
            Some(format!("shaders/base/{sub_lower}"))
        } else {
            Some(format!("profile/{sub}"))
        },
    )
}

/// Text as a TOML string: JSON's escapes are TOML's too, and `s` has no control characters (DEL is the one that differs).
/// Escapado en el sitio (r181-08.8): se
/// montaba un serde_json::Value, se
/// serializaba a String y replace copiaba
/// la cadena entera otra vez, también sin
/// ningún DEL que reemplazar (3-4 llamadas
/// por build, 1 024, más nombre y marcador
/// al montar kit.toml). Mismos escapes que
/// serde_json (comillas, barra, \b \t \n
/// \f \r y \u00XX en minúsculas para el
/// resto de controles) y DEL como
/// \\u007F: JSON lo deja crudo y TOML lo
/// prohíbe en una cadena básica, un
/// display/main con DEL daba un kit.toml
/// que no abre. Mismo kit.toml byte a byte.
fn escribir_toml_str(salida: &mut String, s: &str) {
    // Por tramos de bytes (r195-08.10):
    // chars() decodificaba y push
    // recodificaba cada carácter, y los
    // escapes son solo ASCII. El tramo
    // sin escapes (multibyte incluido)
    // se copia tal cual. Mismos escapes.
    salida.push('"');
    let bytes = s.as_bytes();
    let mut inicio = 0;
    for (i, &b) in bytes.iter().enumerate() {
        let escape: Option<&str> = match b {
            b'"' => Some("\\\""),
            b'\\' => Some("\\\\"),
            8 => Some("\\b"),
            b'\t' => Some("\\t"),
            b'\n' => Some("\\n"),
            12 => Some("\\f"),
            b'\r' => Some("\\r"),
            0x7f => Some("\\u007F"),
            _ => None,
        };
        if escape.is_some() || b < 0x20 {
            salida.push_str(&s[inicio..i]);
            match escape {
                Some(e) => salida.push_str(e),
                None => {
                    use std::fmt::Write as _;
                    let _ = write!(salida, "\\u{:04x}", b);
                }
            }
            inicio = i + 1;
        }
    }
    salida.push_str(&s[inicio..]);
    salida.push('"');
}

fn toml_str(s: &str) -> String {
    let mut salida = String::with_capacity(s.len() + 2);
    escribir_toml_str(&mut salida, s);
    salida
}

/// kit.toml as peanuts-kits writes it for the same profile, without what the older file does not say: no authors, licence,
/// release date or source.
fn kit_toml(
    id: &str,
    name: &str,
    version: &str,
    profile: &RuntimeProfile,
    files: &BTreeMap<String, Vec<u8>>,
) -> Result<String, PnkError> {
    let meta = &profile.metadata;
    // Nombre escapado sobre la salida
    // (r181-08.8), sin cadena intermedia.
    // Sin format! intermedio (r194-08.9):
    // cada t += &format! asignaba la línea
    // para copiarla a la salida, y el id
    // en minúsculas asignaba otra cadena.
    // Mismo kit.toml.
    use std::fmt::Write as _;
    let mut t = String::new();
    t += "format = \"pnk/1\"\nid = \"peanuts/";
    if id.is_ascii() {
        for b in id.bytes() {
            t.push(b.to_ascii_lowercase() as char);
        }
    } else {
        t += &id.to_ascii_lowercase();
    }
    let _ = write!(t, "\"\ntitle_id = \"{id}\"\nname = ");
    escribir_toml_str(&mut t, name);
    let _ = write!(
        t,
        "\nversion = \"{version}\"\n\n[abi]\ncore_api = 2\nmin_app = \"0.2.3\"\nprofile_schema = 8\nshader_chain = 2\n"
    );
    if meta.baseline > 0 {
        let _ = write!(t, "engine_baseline = {}\n", meta.baseline);
    }
    let engine = match profile.engine.family.as_str() {
        "nintendo_sead" => "nintendo",
        "ue4" => "ue4",
        "ue5" => "ue5",
        f if f.starts_with("unity") => "unity",
        _ => "custom",
    };
    let _ = write!(t, "\n[game]\nprogram_id = \"{id}\"\nengine = \"{engine}\"\n");
    if !meta.romfs_marker.is_empty() {
        let marker = sanear_texto_kit(&meta.romfs_marker);
        if marker.len() > 512 {
            return Err(not_converted());
        }
        t += "romfs_marker = ";
        escribir_toml_str(&mut t, &marker);
        t.push('\n');
    }
    // Builds acotados: miles de filas build con la misma
    // display hacían crecer la clave generada sin tope
    // (cuadrático) y el kit.toml resultante no abría.
    if meta.builds.len() > 1024 {
        return Err(not_converted());
    }
    let mut seen = BTreeSet::new();
    let mut seen_keys = BTreeSet::new();
    // Una pasada por build y escritura en
    // el sitio (r180-08.10): cols
    // materializaba los campos y main=/sdk=
    // reescaneaban la fila, y cada línea
    // se montaba en un format! intermedio
    // antes de anexarla (1.024 builds).
    // Mismo kit.toml.
    for build in &meta.builds {
        let mut tag_crudo = "";
        let mut display_crudo = "";
        let mut main_crudo = None;
        let mut sdk_crudo = None;
        for (i, c) in build.split('\t').enumerate() {
            if i == 0 {
                tag_crudo = c;
            } else if i == 1 {
                display_crudo = c;
            }
            if main_crudo.is_none() {
                main_crudo = c.strip_prefix("main=");
            }
            if sdk_crudo.is_none() {
                sdk_crudo = c.strip_prefix("sdk=");
            }
        }
        let tag_saneado = sanear_texto_kit(tag_crudo);
        let tag = &*tag_saneado;
        let display_saneado = sanear_texto_kit(display_crudo);
        let display = &*display_saneado;
        let main_saneado = sanear_texto_kit(
            main_crudo.ok_or_else(not_converted)?);
        let main = &*main_saneado;
        if tag.len() > 256 || display.len() > 256 || main.len() > 256 {
            return Err(not_converted());
        }
        // a display version two builds share (or none) is told apart by the build's own tag
        // Sin clonar la repetida
        // (r192-08.9): insert clonaba la
        // display (hasta 256 bytes)
        // también cuando ya estaba, en
        // hasta 1.024 builds. El conjunto
        // queda igual: la vacía no entra
        // y la nueva entra una vez.
        let repetida = !display.is_empty()
            && seen.contains(display);
        if !display.is_empty() && !repetida {
            seen.insert(display.to_string());
        }
        let mut key = if display.is_empty() || repetida {
            // Recorte en el sitio (r194-08.9):
            // trim().to_string() copiaba la
            // clave montada otra vez por build
            // repetida/vacía (hasta 1 024). Los
            // paréntesis quedan siempre, así
            // que el recorte no la vacía.
            let mut k = format!("{display} ({tag})");
            let inicio = k.len() - k.trim_start().len();
            let fin = k.trim_end().len();
            if inicio > 0 {
                k.replace_range(..inicio, "");
            }
            k.truncate(fin - inicio);
            k
        } else {
            display.to_string()
        };
        // Una display literal «1.0.0 (1)» chocaba con la clave
        // generada para la segunda «1.0.0»: [builds] duplicado y
        // el kit convertido no abría.
        // Sin clonar la clave que choca
        // (r193-08.7): insert clonaba la
        // clave (hasta 512 bytes) en
        // cada vuelta del bucle de
        // choque, en hasta 1.024 builds.
        // Contains primero y clon solo
        // al insertar la que vale; el
        // conjunto y la clave final son
        // los mismos, y el tope se juzga
        // igual tras cada crecimiento.
        while seen_keys.contains(&key) {
            key = format!("{key} ({tag})");
            // Tope de clave: 1024 builds con la misma display
            // la hacían crecer cuadrática hasta MiB.
            if key.len() > 512 {
                return Err(not_converted());
            }
        }
        seen_keys.insert(key.clone());
        t += "\n[builds.";
        escribir_toml_str(&mut t, &key);
        t += "]\nmain = ";
        escribir_toml_str(&mut t, main);
        t.push('\n');
        if let Some(sdk) = sdk_crudo {
            if sdk.len() > 256 {
                return Err(not_converted());
            }
            t += "sdk = ";
            escribir_toml_str(
                &mut t, &sanear_texto_kit(sdk));
            t.push('\n');
        }
        t += "status = \"supported\"\nshaders = \"base\"\n";
    }
    t += "\n[capabilities]\nruntime_tuning = true\n\n[modules]\n";
    let refs: Vec<(&str, &[u8])> = files
        .iter()
        .map(|(p, b)| (p.as_str(), b.as_slice()))
        .collect();
    for (module, digest) in canonical_tree_digest(&refs).map_err(|_| not_converted())? {
        let impact = match module.as_str() {
            "profile" => "code",
            "shaders" => "shaders",
            _ => "play", // seeds
        };
        let _ = write!(
            t,
            "{module} = {{ sha256 = \"{digest}\", impact = \"{impact}\" }}\n");
    }
    Ok(t)
}

#[cfg(test)]
mod tests {
    use super::*;

    const ID: &str = "0100000000010000";
    const GAME_TSV: &str = "title_id\t0100000000010000\nname\tA \"Test\" Game\npackage\ttest\nbaseline\t2\n\
        romfs_marker\tSoundData/a.aras\nbuild\t0\t1.0.0\tmain=aa11\tsdk=bb22\nbuild\t1\t1.0.0\tmain=cc33\n";

    /// An older kit's folder with one file more or changed, and the `.pnk` path beside it; both go with the value.
    struct Kit(PathBuf);

    impl Kit {
        fn new(test: &str, extra: &[(&str, &str)]) -> Self {
            let root =
                std::env::temp_dir().join(format!("pn-oldkit-{}-{test}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let kit = Self(root);
            kit.put(
                "kit.tsv",
                &format!("format\t1\ntitle_id\t{ID}\nversion\t1.2.3\n"),
            );
            kit.put(&format!("dm/games/{ID}/game.tsv"), GAME_TSV);
            kit.put(&format!("dm/games/{ID}/shader_map.tsv"), "a\tb\n");
            kit.put(&format!("dm/games/{ID}/speedfix/a.bin"), "\0\r\n");
            kit.put(&format!("profiles/{ID}.profile.bin"), "compiled");
            kit.put(&format!("profiles/{ID}.seed"), "seed");
            for (rel, text) in extra {
                kit.put(rel, text);
            }
            kit
        }
        fn put(&self, rel: &str, text: &str) {
            let p = self.0.join("kit").join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, text).unwrap();
        }
        fn out(&self) -> PathBuf {
            self.0.join("out.pnk")
        }
        fn convert(&self) -> Result<String, PnkError> {
            fs::write(self.out(), "an earlier file").unwrap();
            pnk_from_folder(&self.0.join("kit"), &self.out())
        }
        /// The code it is refused with; the file that was at `out`
        /// before must be left exactly as it was.
        fn refused(&self) -> String {
            let code = self.convert().unwrap_err().code;
            assert_eq!(fs::read_to_string(self.out()).unwrap(), "an earlier file");
            code
        }
    }

    impl Drop for Kit {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[cfg(unix)]
    #[test]
    fn abrir_sin_enlace_rechaza_enlace_a_fuera() {
        let dir = std::env::temp_dir().join(format!(
            "pnk-oldkit-enlace-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("prod.keys"), b"secreto").unwrap();
        std::os::unix::fs::symlink(
            dir.join("prod.keys"),
            dir.join("shader_map.tsv"),
        )
        .unwrap();
        assert!(abrir_sin_enlace(&dir.join("shader_map.tsv")).is_err());
        assert!(abrir_sin_enlace(&dir.join("prod.keys")).is_ok());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn extremos_de_carpeta_se_rechazan() {
        // Miles de carpetas en una sola: la cola cuenta, no
        // solo las ya paseadas.
        let kit = Kit::new("muchas", &[]);
        let base = kit.0.join("kit").join("dm/games").join(ID);
        for i in 0..4200 {
            fs::create_dir(base.join(format!("d{i}"))).unwrap();
        }
        assert!(walk(&kit.0.join("kit")).is_err());
        // Versión imposible de larga no es semver.
        assert!(!is_semver(&format!("1.2.{}", "3".repeat(100))));
        assert!(is_semver("1.2.3"));
        // Variantes de caso de lo que se queda fuera / va a
        // shaders/base: en APFS son el mismo archivo.
        for rel in ["VK_PREWARM.BIN", "pc_build.TSV", "BIN/x.tsv",
                    "MOD_PORTS/x.tsv", "readme.md",
                    // ſ es s en APFS: lo que se queda fuera con
                    // grafía larga también se queda fuera.
                    "pc_build.t\u{17f}v", "vk_program\u{17f}.bin",
                    "mod_port\u{17f}/x.tsv", ".d\u{17f}_store/x.tsv"] {
            assert_eq!(
                place(&format!("dm/games/{ID}/{rel}"), ID).unwrap(),
                None,
                "{rel}"
            );
        }
        assert_eq!(
            place(&format!("dm/games/{ID}/Shader_Map.tsv"), ID)
                .unwrap()
                .as_deref(),
            Some("shaders/base/shader_map.tsv")
        );
        assert_eq!(
            place(&format!("dm/games/{ID}/\u{17f}hader_map.tsv"), ID)
                .unwrap()
                .as_deref(),
            Some("shaders/base/shader_map.tsv")
        );
    }

    #[test]
    fn toml_str_escapa_del() {
        assert_eq!(toml_str("a\u{7f}b"), "\"a\\u007Fb\"");
    }

    #[test]
    fn an_older_kit_becomes_an_unsigned_pnk() {
        let kit = Kit::new("round", &[]);
        let answer: serde_json::Value = serde_json::from_str(&kit.convert().unwrap()).unwrap();
        assert_eq!(
            answer,
            serde_json::json!({"ok": true, "title_id": ID, "name": "A \"Test\" Game", "version": "1.2.3"})
        );
        let pnk = pnk::load(&fs::read(kit.out()).unwrap(), &TrustPolicy::default()).unwrap();
        let paths: Vec<&str> = pnk.container.entries.keys().map(String::as_str).collect();
        assert_eq!(
            paths,
            [
                "kit.toml",
                "profile/game.tsv",
                "profile/runtime.toml",
                "profile/speedfix/a.bin",
                "seeds/vk_prewarm.bin",
                "shaders/base/shader_map.tsv"
            ]
        );
        assert_eq!(
            pnk.container.get("profile/speedfix/a.bin"),
            Some(&b"\0\r\n"[..])
        );
        assert_eq!(pnk.verification.state, pnk_format::SignatureState::Unsigned);
        assert_eq!(pnk.manifest.abi.engine_baseline, 2);
        assert_eq!(pnk.manifest.source, None);
        let builds: Vec<&str> = pnk.manifest.builds.keys().map(String::as_str).collect();
        assert_eq!(builds, ["1.0.0", "1.0.0 (1)"]);
    }

    #[test]
    fn a_display_that_looks_generated_does_not_duplicate_builds() {
        let rel = format!("dm/games/{ID}/game.tsv");
        let text = format!("{GAME_TSV}build\t2\t1.0.0 (1)\tmain=dd44\n");
        let kit = Kit::new("builds", &[(&rel, &text)]);
        kit.convert().unwrap();
        let pnk = pnk::load(&fs::read(kit.out()).unwrap(), &TrustPolicy::default()).unwrap();
        let builds: Vec<&str> = pnk.manifest.builds.keys().map(String::as_str).collect();
        assert_eq!(builds, ["1.0.0", "1.0.0 (1)", "1.0.0 (1) (2)"]);
    }

    #[test]
    fn a_kit_without_version_or_seed_has_none() {
        let seed = format!("profiles/{ID}.seed");
        let tsv = format!("format\t1\ntitle_id\t{ID}\nversion\t1.2.3 unsigned\n");
        let kit = Kit::new("bare", &[("kit.tsv", &tsv), (&seed, "")]);
        assert!(kit.convert().unwrap().contains("\"version\":\"0.0.0\""));
        let pnk = pnk::load(&fs::read(kit.out()).unwrap(), &TrustPolicy::default()).unwrap();
        assert_eq!(pnk.container.get("seeds/vk_prewarm.bin"), None);
    }

    #[test]
    fn a_runtime_toml_already_there_is_refused() {
        // También con otra caja: en APFS Runtime.toml es el
        // runtime.toml generado, y el rechazo debe ser el mismo
        // (other_game), no el genérico del duplicado del vendor.
        for name in ["runtime.toml", "Runtime.toml", "RUNTIME.TOML"] {
            let rel = format!("dm/games/{ID}/{name}");
            assert_eq!(
                Kit::new("runtime", &[(&rel, "format = \"pnk-runtime/1\"\n")]).refused(),
                "other_game",
                "{name}"
            );
        }
    }

    #[test]
    fn code_and_game_files_are_refused() {
        for name in [
            "patches.py",
            "__pycache__/patches.pyc",
            "main.nso",
            "evil.so",
            "evil.dylib",
            // Grafía larga: en APFS son evil.so/prod.keys/juego.nsp.
            "evil.\u{17f}o",
            "prod.key\u{17f}",
            "juego.n\u{17f}p",
            "sub\\evil.tsv",
            // Espacio/punto final, carpeta y doble
            // extensión no disfrazan (r89).
            "prod.keys ",
            "prod.keys.",
            "prod.keys/datos",
            "prod.keys.txt",
            "evil.py ",
            "juego.nsp ",
            // Tilde de backup tampoco disfraza (r90).
            "prod.keys~",
            "evil.py~",
            "juego.nsp~",
            // Datos/clave y código fuera de la lista del
            // vendor (r91).
            "title.tik",
            "title.cert",
            "control.nacp",
            "meta.cnmt",
            "otro.npdm",
            "evil.elf",
            "evil.ips",
            "evil.dll",
            "evil.pyw",
            "evil.pth",
            // Módulos exefs sin extensión (r92).
            "main",
            "rtld",
            "sdk",
            "subsdk0",
            "subsdk12",
            "MAIN",
            "main ",
            "subsdk1~",
            // Contenedores del juego, scripts y
            // anidados (r94).
            "romfs.img",
            "juego.iso",
            "main.nrr",
            "ui.sarc",
            "ui.pack",
            "evil.sh",
            "evil.command",
            "evil.ps1",
            "evil.wasm",
            "evil.jar",
            "anidado.zip",
            "anidado.pnk",
            "evil.apk",
            "evil.ipa",
            // Divergencia y firmware (r95).
            "juego.3ds",
            "juego.cia",
            "clave.pfx",
            "clave.kdbx",
            "anidado.xz",
            "anidado.dmg",
            "evil.js",
            "evil.lua",
            "evil.class",
            "master_key_00",
            "titlekey",
            "keyblob",
            "package1",
            "boot0",
            "prodinfo",
            "romfs/datos.bin",
            "exefs/datos.bin",
            "firmware/datos.bin",
            // Fuente nativa, bundle, secreto y otra
            // consola (r96).
            "evil.c",
            "evil.rs",
            "evil.go",
            "evil.metal",
            "Makefile",
            "evil.app/Contents/MacOS/evil",
            "evil.framework/evil",
            ".env",
            "id_rsa",
            "credentials.json",
            ".ssh/config",
            "juego.pkg",
            "licencia.rap",
            "disco.cue",
            "evil.pickle",
            "evil.db",
            "secreto.token",
            // Activo/media/guardado/config (r97).
            "modelo.bfres", "textura.bntx", "ui.szs",
            "datos.byaml", "texto.msbt", "audio.bfstm",
            "foto.png", "musica.wav", "video.mp4",
            "fuente.ttf", "partida.sav", "partida.state",
            "config.plist", "perfil.mobileconfig",
            "evil.terminal", "datos.xml", "doc.pdf",
            "modelo.fbx", "evil.swf", "evil.pck",
            // Layout/audio, web, motor ajeno, retro,
            // archivo, firmware y secreto (r98).
            "ui.bflyt", "audio.acb", "audio.wem",
            "pagina.html", "icono.svg", "evil.shortcut",
            "juego.utoc", "juego.rpa", "juego.rgssad",
            "juego.d64", "juego.a26", "anidado.cpio",
            "anidado.wim", "firmware.hex", "volcado.dmp",
            "foto.heic", "correo.eml", "buzon.pst",
            "modelo.stl", "shadow", ".gitmodules",
            "kubeconfig", "estado.tfstate",
            // Nintendo/media/secreto/codigo (r99).
            "modelo.brres", "audio.bcsar",
            "datos.sharc", "control.tmd",
            "juego.wup", "juego.rpl",
            "textura.ktx2", "foto.exr",
            "video.bik", "subs.srt", "musica.mod",
            "bios.bios", "clave.enc", "bd.kdb",
            "bd.wal", "vault.1pux", "history",
            "logins.json", "deploy_key",
            ".codex/config.toml", "evil.awk",
            "evil.coffee", "evil.php3",
            "evil.phtml", "proyecto.sln",
            "cambio.patch", "anidado.ear",
            "doc.chm", "modelo.usd", "fuente.eot",
            // Evento/firmware/disco/extension (r100).
            "evento.bfevfl", "datos.blarc", "mod.gma",
            "firmware.ipsw", "disco.daa", "ext.xpi",
            "lista.m3u8", "subs.idx", "doc.rst",
            "evil.cts", "infra.tf", "proyecto.vcxproj",
        ] {
            let rel = format!("dm/games/{ID}/{name}");
            assert_eq!(Kit::new("code", &[(&rel, "x")]).refused(), "code", "{name}");
        }
    }

    #[test]
    fn files_of_another_game_are_refused() {
        let other = GAME_TSV.replace(ID, "0100000000020000");
        let own = format!("dm/games/{ID}/game.tsv");
        for (rel, text) in [
            ("dm/games/0100000000020000/game.tsv", GAME_TSV),
            ("profiles/0100000000020000.seed", "x"),
            (own.as_str(), other.as_str()),
        ] {
            assert_eq!(
                Kit::new("other", &[(rel, text)]).refused(),
                "other_game",
                "{rel}"
            );
        }
    }

    #[test]
    fn unicode_duplicates_are_refused() {
        // café NFC y café NFD: dos archivos en Linux, el mismo
        // en APFS al instalar el .pnk convertido.
        let kit = Kit::new(
            "unicode",
            &[
                (&format!("dm/games/{ID}/caf\u{e9}.tsv"), "x"),
                (&format!("dm/games/{ID}/cafe\u{301}.tsv"), "y"),
            ],
        );
        assert_eq!(kit.refused(), "other_game");
        // dualſcreen/dualscreen: el mismo archivo en APFS.
        let kit = Kit::new(
            "unicode2",
            &[
                (&format!("dm/games/{ID}/dual\u{17f}creen.tsv"), "x"),
                (&format!("dm/games/{ID}/dualscreen.tsv"), "y"),
            ],
        );
        assert_eq!(kit.refused(), "other_game");
        // Griego/hangul/cirílico compuestos contra su forma
        // descompuesta: la misma clave APFS (r83).
        assert_eq!(clave_ruta("\u{38f}.tsv"), clave_ruta("\u{3ce}.tsv"));
        assert_eq!(
            clave_ruta("\u{3ce}.tsv"),
            clave_ruta("\u{3c9}\u{301}.tsv")
        );
        assert_eq!(
            clave_ruta("\u{390}.tsv"),
            clave_ruta("\u{3b9}\u{308}\u{301}.tsv")
        );
        assert_eq!(
            clave_ruta("\u{ac00}.tsv"),
            clave_ruta("\u{1100}\u{1161}.tsv")
        );
        assert_eq!(
            clave_ruta("\u{439}.tsv"),
            clave_ruta("\u{438}\u{306}.tsv")
        );
    }

    #[test]
    fn semver_de_verdad_o_no_version() {
        assert!(is_semver("1.2.3"));
        assert!(is_semver("1.2.3-alpha.1+build.5"));
        assert!(!is_semver("1.2.3+build+extra"));
        assert!(!is_semver("1.2.3-01"));
        assert!(!is_semver("1.2.3-alpha..1"));
        assert!(!is_semver("01.2.3"));
    }

    #[test]
    fn what_is_no_kit_is_refused() {
        for tsv in [
            "",
            "format\t2\ntitle_id\t0100000000010000\n",
            "format\t1\ntitle_id\t../../x\n",
            "format\t1\nkind\tmod\ntitle_id\t0100000000010000\n",
            "format\t1\ntitle_id\t0100000000010000\ntitle_id\t0100000000020000\n",
            "format\t1\nformat\t2\ntitle_id\t0100000000010000\n",
        ] {
            assert_eq!(
                Kit::new("not", &[("kit.tsv", tsv)]).refused(),
                "not_kit",
                "{tsv}"
            );
        }
        for gone in ["kit.tsv".to_string(), format!("dm/games/{ID}/game.tsv")] {
            let kit = Kit::new("gone", &[]);
            fs::remove_file(kit.0.join("kit").join(&gone)).unwrap();
            assert_eq!(kit.refused(), "not_kit", "{gone}");
        }
    }

    #[test]
    fn settings_that_do_not_convert_are_refused() {
        let rel = format!("dm/games/{ID}/game.tsv");
        for row in ["no_such_key\t1\n", "build\t2\t1.1.0\tsdk=aa\n"] {
            let text = format!("{GAME_TSV}{row}");
            assert_eq!(
                Kit::new("convert", &[(&rel, &text)]).refused(),
                "convert",
                "{row}"
            );
        }
    }
}
