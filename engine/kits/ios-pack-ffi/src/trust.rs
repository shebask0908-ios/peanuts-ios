// SPDX-License-Identifier: GPL-3.0-only
// Copyright (C) 2026 davdxpx

//! The app's `.pnk` trust: the bundled root keys and the root-signed `delegations.toml` / `revocations.toml`
//! (pnk-format `delegation.rs`), turned into a [`TrustPolicy`] for each kit and active feed signing keys.
//! Loaded through `nativeSetTrust`; without root keys every call keeps `TrustPolicy::default()` (signed kits stay tier 2).

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError, RwLock, RwLockWriteGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use pnk::ops::{ProbeKitResult, probe_kit_bytes as pnk_probe_kit_bytes, to_json_string};
use pnk_format::{
    DelegationEntry, DelegationRole, MAX_ARCHIVE_BYTES, PnkError, TrustPolicy, TrustTier,
    check_date_window, check_serial_not_rolled_back, open_container, parse_and_verify_delegations,
    parse_and_verify_revocations, parse_kit_manifest, parse_root_keys_bytes,
};

/// Verified trust documents; a kit's policy is cut from them per title and per day ([`TrustStore::policy_for`]).
// Sin Debug derivado (r182-08.5): la
// caché de políticas no debe exigir
// Debug a TrustPolicy del vendor.
pub struct TrustStore {
    root_keys: HashMap<String, [u8; 32]>,
    delegations: Vec<DelegationEntry>,
    // Índice de delegaciones por
    // title ID y las globales aparte
    // (r182-08.5), construido al
    // cargar: delegations_for
    // recorría hasta 10 000
    // delegaciones juzgando ventana
    // y scope (hasta 1 000 title IDs
    // por delegación, uno a uno) en
    // cada verificación/instalación.
    // Índices en orden original; la
    // fusión de globales y del título
    // conserva ese orden (el último
    // con el mismo key_id manda,
    // como antes).
    delegaciones_globales: Vec<usize>,
    delegaciones_por_titulo:
        HashMap<String, Vec<usize>>,
    delegations_root: String,
    revoked: HashSet<String>,
    // Políticas ya cortadas por
    // (title ID, día), compartidas
    // por Arc (r182-08.5): policy_for
    // clonaba root_keys y el conjunto
    // revoked entero (hasta 10 000)
    // en cada verificación. La
    // política devuelta es la misma;
    // acotar revoked a las claves de
    // la política cambiaría el error
    // «revoked» de una delegada
    // revocada, que el vendor juzga
    // por el firmante. Se limpia si
    // delegaciones/revocadas se
    // sustituyen tras cargar.
    // Por día y dentro por título
    // (r191-08.5): la clave tupla
    // obligaba a copiar título y día
    // para mirar la caché, también en
    // acierto, en cada verificación.
    // Mismas políticas cacheadas.
    cache_politicas: Mutex<
        HashMap<String,
                HashMap<String,
                        Arc<TrustPolicy>>>>,
    // Claves del feed ya cortadas por
    // día, compartidas por Arc
    // (r183-08.1): feed_pubkeys_hex
    // ordenaba las raíces, montaba el
    // hex de cada clave y juzgaba la
    // ventana de cada delegación
    // global en cada llamada, y la
    // verificación del feed la pide
    // dos veces (antes y después, para
    // detectar un cambio de confianza)
    // y hasta cuatro si reverifica.
    // Mismas claves y mismo orden; se
    // limpia donde se limpia la de
    // políticas si delegaciones o
    // revocadas se sustituyen.
    cache_claves_feed: Mutex<
        Option<(String, Arc<Vec<String>>)>>,
    pub delegations_serial: u64,
    pub revocations_serial: u64,
}

impl Clone for TrustStore {
    fn clone(&self) -> Self {
        Self {
            root_keys: self.root_keys.clone(),
            delegations: self.delegations.clone(),
            delegaciones_globales:
                self.delegaciones_globales.clone(),
            delegaciones_por_titulo: self
                .delegaciones_por_titulo
                .clone(),
            delegations_root:
                self.delegations_root.clone(),
            revoked: self.revoked.clone(),
            // Caché nueva: la copia puede
            // mutarse por documentos
            // (memoria) sin que una
            // política de la original
            // valga para ella.
            cache_politicas:
                Mutex::new(HashMap::new()),
            cache_claves_feed: Mutex::new(None),
            delegations_serial:
                self.delegations_serial,
            revocations_serial:
                self.revocations_serial,
        }
    }
}

/// Globales y por title ID (en
/// minúsculas ASCII, como el
/// eq_ignore_ascii_case del scope).
fn indice_delegaciones(
    delegations: &[DelegationEntry],
) -> (Vec<usize>, HashMap<String, Vec<usize>>) {
    let mut globales = Vec::new();
    let mut por_titulo: HashMap<String, Vec<usize>> =
        HashMap::new();
    for (i, e) in delegations.iter().enumerate() {
        if e.scope_title_ids.is_empty() {
            globales.push(i);
        } else {
            for titulo in &e.scope_title_ids {
                // Sin copiar el ya en
                // minúsculas ni el ya indexado
                // (r186-08.10): entry copiaba
                // el título en cada scope
                // (hasta 10 000 delegaciones
                // por 1 000 títulos), también
                // en la forma normal y con la
                // clave ya presente. Mismo
                // índice y mismo orden.
                let titulo_bajo;
                let clave: &str = if titulo
                    .bytes()
                    .any(|b| b.is_ascii_uppercase())
                {
                    titulo_bajo =
                        titulo.to_ascii_lowercase();
                    &titulo_bajo
                } else {
                    titulo
                };
                // Un hash en acierto
                // (r195-08.9): contains_key
                // más get_mut hasheaban el
                // título dos veces por scope
                // ya indexado (y tres al
                // estrenarlo). Mismo índice
                // y mismo orden.
                if let Some(indices) =
                    por_titulo.get_mut(clave)
                {
                    indices.push(i);
                } else {
                    por_titulo.insert(
                        clave.to_string(), vec![i]);
                }
            }
        }
    }
    (globales, por_titulo)
}

impl TrustStore {
    /// Verifies the documents against `root_keys_toml`. A document is refused (`rollback`) when its serial is below
    /// the highest one the app accepted before; a missing document counts as serial 0.
    pub fn load(
        root_keys_toml: &[u8],
        delegations: Option<&[u8]>,
        revocations: Option<&[u8]>,
        min_delegations_serial: u64,
        min_revocations_serial: u64,
    ) -> Result<Self, PnkError> {
        let root_keys = parse_root_keys_bytes(root_keys_toml)?;
        // Tope de raíces: un documento de 4 MiB con miles de
        // claves se clonaba en cada política y verificar el
        // feed probaba miles de claves. El empaquetado trae una.
        if root_keys.len() > 64 {
            return Err(PnkError::new(
                "size",
                "demasiadas claves raíz en el documento de confianza",
            ));
        }
        let revocations = revocations
            .map(|b| parse_and_verify_revocations(b, &root_keys, &HashSet::new()))
            .transpose()?;
        let revocations_serial = revocations.as_ref().map_or(0, |d| d.serial);
        check_serial_not_rolled_back(
            revocations_serial,
            min_revocations_serial,
            "revocations.toml",
        )?;
        let revoked = revocations
            .as_ref()
            .map(|d| d.key_id_set())
            .unwrap_or_default();
        // The list was checked against no revocations; a list whose only signers it revokes cannot vouch for itself.
        // Note: with a single bundled root key this blocks self-revocation; if a second root key is added later,
        // tighten this check to require at least one unrevoked root signer.
        if let Some(d) = &revocations
            && d.signed_by_root_key_ids
                .iter()
                .all(|id| revoked.contains(id))
        {
            return Err(PnkError::new(
                "revoked",
                "revocations.toml solo lo firman claves raíz que él mismo revoca",
            ));
        }

        let delegations = delegations
            .map(|b| parse_and_verify_delegations(b, &root_keys, &revoked))
            .transpose()?;
        let delegations_serial = delegations.as_ref().map_or(0, |d| d.serial);
        check_serial_not_rolled_back(
            delegations_serial,
            min_delegations_serial,
            "delegations.toml",
        )?;
        // Topes de confianza: los documentos admiten 4 MiB y
        // decenas de miles de revocaciones/delegaciones se
        // clonaban en cada policy_for (cada verificación de kit
        // en el hilo principal). Ninguna confianza real se
        // acerca a estos números.
        if revoked.len() > 10_000 {
            return Err(PnkError::new(
                "size",
                "demasiadas revocaciones en el documento de confianza",
            ));
        }
        if let Some(d) = &delegations
            && (d.entries.len() > 10_000
                || d.entries
                    .iter()
                    .any(|e| e.scope_title_ids.len() > 1000))
        {
            return Err(PnkError::new(
                "size",
                "demasiadas delegaciones en el documento de confianza",
            ));
        }
        let (delegations, delegations_root) = delegations
            .map(|d| {
                (
                    d.entries,
                    d.signed_by_root_key_ids
                        .into_iter()
                        .next()
                        .unwrap_or_default(),
                )
            })
            .unwrap_or_default();

        let (delegaciones_globales,
             delegaciones_por_titulo) =
            indice_delegaciones(&delegations);
        Ok(Self {
            root_keys,
            delegations,
            delegaciones_globales,
            delegaciones_por_titulo,
            delegations_root,
            revoked,
            cache_politicas:
                Mutex::new(HashMap::new()),
            cache_claves_feed: Mutex::new(None),
            delegations_serial,
            revocations_serial,
        })
    }

    /// Root key IDs, sorted.
    pub fn root_key_ids(&self) -> Vec<String> {
        // Ordenar prestados y clonar al
        // final (r196-08.4): se clonaba
        // cada id antes de ordenar.
        let mut ids: Vec<&String> =
            self.root_keys.keys().collect();
        ids.sort();
        ids.into_iter().cloned().collect()
    }

    /// Hex-encoded Ed25519 public keys authorized to sign the global kit feed on `today`:
    /// unrevoked root keys plus unrevoked, unexpired `official_catalog` / `trusted_ci` delegated keys
    /// (unscoped or global scope).
    pub fn feed_pubkeys_hex(&self, today: &str) -> Vec<String> {
        (*self.claves_feed_hex(today)).clone()
    }

    /// Las claves del feed compartidas
    /// y cacheadas por día
    /// (r183-08.1, arriba): quien solo
    /// las lee o las compara no clona
    /// el hex de cada clave.
    pub fn claves_feed_hex(
        &self,
        today: &str,
    ) -> Arc<Vec<String>> {
        if let Some((dia, claves)) = self
            .cache_claves_feed
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .as_ref()
            && dia == today
        {
            return Arc::clone(claves);
        }
        let claves =
            Arc::new(self.cortar_claves_feed(today));
        *self
            .cache_claves_feed
            .lock()
            .unwrap_or_else(PoisonError::into_inner) =
            Some((today.to_string(),
                  Arc::clone(&claves)));
        claves
    }

    fn cortar_claves_feed(
        &self,
        today: &str,
    ) -> Vec<String> {
        // Reloj no válido (centinela): ninguna delegación vale,
        // ni siquiera una con valid_from futuro lejano que el
        // centinela pondría en ventana. Quedan las raíces.
        let mut keys = Vec::new();
        // Vistas por clave, no por hex
        // (r179-08.6): cada hex se clonaba
        // para el conjunto y otra vez para la
        // lista; el hex es inyectivo, así que
        // deduplicar por los 32 bytes da la
        // misma lista y el hex solo se monta
        // para la clave que entra.
        let mut vistas = HashSet::new();
        // Parejas ordenadas (r196-08.4):
        // root_keys[id] rehasheaba cada
        // raíz tras recoger sus ids.
        let mut raices: Vec<(&String, &[u8; 32])> =
            self.root_keys.iter().collect();
        raices.sort_by(|a, b| a.0.cmp(b.0));
        for (id, clave_ref) in raices {
            if !self.revoked.contains(id) {
                let clave = *clave_ref;
                if vistas.insert(clave) {
                    keys.push(bytes_to_hex(&clave));
                }
            }
        }
        // Solo las globales del índice
        // (r182-08.5), en orden original.
        // Reloj no válido fuera del bucle
        // (r183-08.1): se juzgaba por
        // delegación global.
        if today == RELOJ_NO_VALIDO {
            return keys;
        }
        for &i in &self.delegaciones_globales {
            let e = &self.delegations[i];
            if !matches!(
                e.role,
                DelegationRole::OfficialCatalog | DelegationRole::TrustedCi
            ) {
                continue;
            }
            if self.revoked.contains(&e.key_id) {
                continue;
            }
            if check_date_window(
                e.valid_from.as_deref(),
                e.expires_at.as_deref(),
                Some(today),
                "delegation",
            )
            .is_err()
            {
                continue;
            }
            if vistas.insert(e.pubkey) {
                keys.push(bytes_to_hex(&e.pubkey));
            }
        }
        keys
    }

    /// The delegated keys that may sign `title_id` on `today` (unrevoked, in their date window, in their scope),
    /// recorridas sin materializar la lista (r184-08.1): annotate
    /// montaba el Vec entero (hasta 10 000) para quedarse con la
    /// primera que casa, y policy_for otro para insertarlas.
    /// `cuerpo` devuelve false para parar; mismo orden y mismas
    /// delegaciones que la lista de antes.
    fn recorrer_delegaciones<'a>(
        &'a self,
        title_id: &str,
        today: &str,
        cuerpo: &mut dyn FnMut(&'a DelegationEntry) -> bool,
    ) {
        if today == RELOJ_NO_VALIDO {
            return;
        }
        let globales = &self.delegaciones_globales;
        // Título ya en minúsculas ASCII
        // (r183-08.2): policy_for lo
        // bajaba para la clave de caché
        // y aquí se bajaba otra vez por
        // verificación; annotate lo baja
        // una vez al llamar. Mismo
        // índice y mismas delegaciones.
        let del_titulo = self
            .delegaciones_por_titulo
            .get(title_id)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        // Fusión en orden original; un
        // scope con el título repetido
        // indexa la entrada varias veces
        // seguidas y se salta el
        // duplicado, como el filtro de
        // antes la daba una vez.
        let (mut a, mut b) = (0usize, 0usize);
        let mut previo: Option<usize> = None;
        while a < globales.len() || b < del_titulo.len()
        {
            let i = if b >= del_titulo.len()
                || (a < globales.len()
                    && globales[a] < del_titulo[b])
            {
                let i = globales[a];
                a += 1;
                i
            } else {
                let i = del_titulo[b];
                b += 1;
                i
            };
            if previo == Some(i) {
                continue;
            }
            previo = Some(i);
            let e = &self.delegations[i];
            if !self.revoked.contains(&e.key_id)
                && check_date_window(
                    e.valid_from.as_deref(),
                    e.expires_at.as_deref(),
                    Some(today),
                    "delegation",
                )
                .is_ok()
                && !cuerpo(e)
            {
                return;
            }
        }
    }

    /// The policy for one kit: official_catalog / trusted_ci keys as official, maintainer keys as trusted creators.
    pub fn policy_for(
        &self,
        title_id: &str,
        today: &str,
    ) -> Arc<TrustPolicy> {
        // Compartida por (title ID en
        // minúsculas ASCII —el scope
        // casa sin caso—, día)
        // (r182-08.5). Sin copiar en
        // acierto (r191-08.5): título ya
        // en minúsculas se toma prestado
        // y la caché se mira por día y
        // título prestados; las copias
        // solo nacen al guardar.
        let titulo_bajo;
        let titulo: &str = if title_id
            .bytes()
            .any(|b| b.is_ascii_uppercase())
        {
            titulo_bajo =
                title_id.to_ascii_lowercase();
            &titulo_bajo
        } else {
            title_id
        };
        if let Some(policy) = self
            .cache_politicas
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .get(today)
            .and_then(|por_titulo| {
                por_titulo.get(titulo)
            })
        {
            return Arc::clone(policy);
        }
        let mut policy = TrustPolicy::default();
        // Con el reloj fuera de rango no hay fecha que a la vez
        // caduque lo caducado y no active lo futuro: el
        // centinela pondría en ventana un certificado de kit
        // con valid_from lejano. Sin claves, el kit queda
        // tier 2 hasta que el reloj vuelva a ser creíble.
        if today != RELOJ_NO_VALIDO {
            // Raíces revocadas fuera también aquí
            // (r139-08.11), como en feed_pubkeys_hex:
            // la política las llevaba enteras y solo
            // el revoked_key_ids de abajo las paraba
            // si el vendor lo mira en cada vía.
            policy.root_keys = self
                .root_keys
                .iter()
                .filter(|(id, _)| !self.revoked.contains(*id))
                .map(|(id, clave)| (id.clone(), *clave))
                .collect();
        }
        policy.revoked_key_ids = self.revoked.clone();
        policy.now_utc_date =
            Some(today.to_string());
        self.recorrer_delegaciones(
            titulo,
            today,
            &mut |e| {
                let keys = match e.role.tier() {
                    TrustTier::Official => {
                        &mut policy.official_keys
                    }
                    TrustTier::TrustedCreator => {
                        &mut policy
                            .trusted_creator_keys
                    }
                    // a role this app does not
                    // know trusts nothing
                    _ => return true,
                };
                keys.insert(
                    e.key_id.clone(), e.pubkey);
                true
            },
        );
        let policy = Arc::new(policy);
        let mut cache = self
            .cache_politicas
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        // Tope de políticas, no de días
        // (r191-08.5): se cuentan las de
        // todos los días, como el len de
        // la tupla de antes.
        if cache.values().map(HashMap::len).sum::<usize>()
            >= 64
        {
            cache.clear();
        }
        // Sin copiar el día si ya está
        // (r196-08.3): entry(today
        // .to_string()) copiaba y
        // hasheaba el día en cada
        // política nueva de un día ya
        // cacheado.
        match cache.get_mut(today) {
            Some(por_titulo) => {
                por_titulo.insert(
                    titulo.to_string(),
                    Arc::clone(&policy));
            }
            None => {
                cache.insert(
                    today.to_string(),
                    HashMap::from([(
                        titulo.to_string(),
                        Arc::clone(&policy),
                    )]));
            }
        }
        policy
    }

    /// Names the root and role behind a kit verified through `delegations.toml`.
    fn annotate(&self, res: &mut ProbeKitResult, today: &str) {
        // Fuera antes de cortar
        // delegaciones (r183-08.3): sin
        // raíz nombrada o sin claves
        // verificadas la búsqueda de
        // abajo nunca anotaba, pero
        // delegations_for montaba la
        // lista entera igual. Mismo
        // resultado.
        if res.delegated_by_root.is_some()
            || self.delegations_root.is_empty()
            || res.verified_key_ids.is_empty()
        {
            return;
        }
        // Solo roles que conceden nivel
        // (r139-08.12): policy_for ignora el rol
        // desconocido, pero annotate lo nombraba
        // como la delegación que verificó el kit.
        // Primera que casa, parando ahí
        // (r184-08.1): la lista entera se
        // montaba aunque la primera ya
        // anotara. Misma entrada.
        // Verificadas en conjunto si son
        // muchas (r196-08.2): contains
        // lineal por delegación recorrida
        // (hasta 10 000) contra cada id
        // verificado. Con pocas manda la
        // lista, como antes; el conjunto
        // dice lo mismo.
        let verificadas: Option<HashSet<&str>> =
            if res.verified_key_ids.len() > 8 {
                Some(
                    res.verified_key_ids
                        .iter()
                        .map(String::as_str)
                        .collect(),
                )
            } else {
                None
            };
        let mut entry = None;
        // Sin copiar el ya en minúsculas
        // ASCII (r185-08.8):
        // to_ascii_lowercase copiaba el
        // title ID en cada anotación,
        // también en la forma normal.
        // Mismo índice.
        let titulo_bajo;
        let titulo: &str = if res
            .title_id
            .bytes()
            .any(|b| b.is_ascii_uppercase())
        {
            titulo_bajo =
                res.title_id.to_ascii_lowercase();
            &titulo_bajo
        } else {
            &res.title_id
        };
        self.recorrer_delegaciones(
            titulo,
            today,
            &mut |e| {
                if matches!(
                    e.role.tier(),
                    TrustTier::Official
                        | TrustTier::TrustedCreator
                ) && match &verificadas {
                    Some(conjunto) => {
                        conjunto.contains(e.key_id.as_str())
                    }
                    None => res
                        .verified_key_ids
                        .contains(&e.key_id),
                } {
                    entry = Some(e);
                    return false;
                }
                true
            },
        );
        // Sin raíz nombrada no se anota (r140-08.12):
        // delegations_root nace de unwrap_or_default y
        // un documento sin firmante raíz anotaba
        // delegated_by_root = "" como si una raíz
        // hubiera delegado.
        if let Some(e) = entry {
            res.delegated_by_root = Some(self.delegations_root.clone());
            res.delegation_role = Some(e.role.as_str().to_string());
        }
    }
}

fn bytes_to_hex(bytes: &[u8; 32]) -> String {
    // Por tabla (r180-08.9): write! montaba
    // el formato por byte de cada clave del
    // feed. Mismo hex.
    const HEX: &[u8; 16] = b"0123456789abcdef";
    // Por bytes (r197-08.8): push de
    // char codificaba cada nibble de
    // cada clave del feed. Mismo hex.
    let mut out = Vec::with_capacity(64);
    for b in bytes {
        out.push(HEX[(b >> 4) as usize]);
        out.push(HEX[(b & 0x0f) as usize]);
    }
    String::from_utf8(out).unwrap_or_default()
}

static ACTIVE: RwLock<Option<TrustStore>> = RwLock::new(None);
/// Lo más nuevo aceptado en este proceso, aunque la confianza se
/// limpie después: limpiar y cargar otra raíz (o seriales más
/// viejos) saltaba el anti-rollback y el cambio de raíz de R10.
static MEMORIA: RwLock<Option<TrustStore>> = RwLock::new(None);

/// Cerrojo de la transacción de confianza (r108-08.12): quien
/// aplica/juzga en secuencia desde Swift lo toma en escritura
/// (`pnk_tomar_cerrojo_confianza`) y cada juicio suelto que
/// entra por la C ABI —incluido el packer por ctypes, que no
/// pasa por el cerrojo de Swift— toma la lectura, así que
/// ningún tier se juzga a mitad de una sincronización. Es
/// recursivo por hilo en escritura: las llamadas de dentro de
/// la sección lo vuelven a pedir y no se bloquean consigo
/// mismas. Orden de cerrojos: este, luego ACTIVE, luego
/// MEMORIA; nadie los toma al revés.
static CERROJO_CONFIANZA: RwLock<()> = RwLock::new(());

thread_local! {
    static PROFUNDIDAD_CERROJO: Cell<usize> = Cell::new(0);
    static GUARDA_CERROJO: RefCell<Option<RwLockWriteGuard<'static, ()>>> =
        RefCell::new(None);
}

/// Al salir, también si hay pánico: sin esto la profundidad
/// quedaba subida y las siguientes llamadas se saltaban el
/// cerrojo para siempre en ese hilo.
struct SalidaCerrojo;

impl Drop for SalidaCerrojo {
    fn drop(&mut self) {
        PROFUNDIDAD_CERROJO.with(|p| p.set(p.get().saturating_sub(1)));
    }
}

/// Toma el cerrojo en escritura para una sección entera
/// (Swift: aplicar/verificar/guardar). Recursivo por hilo;
/// cada tomar pide su soltar en el mismo hilo.
pub fn tomar_cerrojo_confianza() {
    let profundidad = PROFUNDIDAD_CERROJO.with(|p| {
        let actual = p.get();
        p.set(actual + 1);
        actual
    });
    if profundidad == 0 {
        let guarda = CERROJO_CONFIANZA
            .write()
            .unwrap_or_else(PoisonError::into_inner);
        GUARDA_CERROJO.with(|g| *g.borrow_mut() = Some(guarda));
    }
}

/// Suelta una toma de [`tomar_cerrojo_confianza`]. Soltar sin
/// haber tomado no hace nada.
pub fn soltar_cerrojo_confianza() {
    let profundidad = PROFUNDIDAD_CERROJO.with(|p| {
        let actual = p.get();
        if actual > 0 {
            p.set(actual - 1);
        }
        actual
    });
    if profundidad == 1 {
        GUARDA_CERROJO.with(|g| {
            drop(g.borrow_mut().take());
        });
    }
}

/// `cuerpo` con el cerrojo en escritura: si este hilo ya lo
/// tiene (sección de Swift), no se vuelve a tomar.
pub fn con_cerrojo_escritura<T>(cuerpo: impl FnOnce() -> T) -> T {
    if PROFUNDIDAD_CERROJO.with(|p| p.get()) > 0 {
        PROFUNDIDAD_CERROJO.with(|p| p.set(p.get() + 1));
        let _salida = SalidaCerrojo;
        return cuerpo();
    }
    let _guarda = CERROJO_CONFIANZA
        .write()
        .unwrap_or_else(PoisonError::into_inner);
    PROFUNDIDAD_CERROJO.with(|p| p.set(1));
    let _salida = SalidaCerrojo;
    cuerpo()
}

/// `cuerpo` con el cerrojo en lectura: un juicio suelto
/// (verificar/instalar/diferencia/feed) espera a que acabe
/// la sección en escritura. Si este hilo ya tiene la
/// escritura, juzga dentro de ella sin tomar la lectura.
pub fn con_cerrojo_lectura<T>(cuerpo: impl FnOnce() -> T) -> T {
    if PROFUNDIDAD_CERROJO.with(|p| p.get()) > 0 {
        return cuerpo();
    }
    let _guarda = CERROJO_CONFIANZA
        .read()
        .unwrap_or_else(PoisonError::into_inner);
    cuerpo()
}

/// Carga los documentos sin juzgarlos contra lo aceptado:
/// sin claves raíz no hay tienda, y documentos sin raíz se
/// rechazan en vez de ignorarse en silencio.
fn preparar_tienda(
    root_keys_toml: Option<&[u8]>,
    delegations: Option<&[u8]>,
    revocations: Option<&[u8]>,
    min_delegations_serial: u64,
    min_revocations_serial: u64,
) -> Result<Option<TrustStore>, PnkError> {
    if root_keys_toml.is_none() && (delegations.is_some() || revocations.is_some()) {
        // Sin claves raíz los documentos se ignoraban en silencio
        // y la confianza quedaba limpia fingiendo haber cargado.
        return Err(PnkError::new(
            "argumento",
            "documentos de confianza sin claves raíz: no se cargan",
        ));
    }
    root_keys_toml
        .map(|r| {
            TrustStore::load(
                r,
                delegations,
                revocations,
                min_delegations_serial,
                min_revocations_serial,
            )
        })
        .transpose()
}

/// Juzga una tienda cargada contra lo ya aceptado en el
/// proceso (el suelo): raíz distinta, serial menor o mismo
/// serial con otro contenido es rollback, y omitir
/// revocaciones no las retira. Lo comparten activar
/// ([`set_trust`]) y la candidata sin activar
/// ([`tienda_candidata`]), para que verificar el feed con la
/// candidata y activarla después juzguen lo mismo.
fn juzgar_contra_suelo(
    loaded: &mut Option<TrustStore>,
    delegations: Option<&[u8]>,
    revocations: Option<&[u8]>,
    suelo: Option<&TrustStore>,
) -> Result<(), PnkError> {
    // Anti-rollback tambien dentro del proceso: cargar documentos
    // mas viejos que los ya aceptados (serial menor) no rebaja la
    // confianza aunque el llamante pase min_serial 0; el suelo es
    // el store activo. Limpiar (sin claves raiz) sigue valiendo.
    // Cambiar las claves raiz en proceso tampoco vale, aunque
    // el serial sea el mismo: un store firmado por otra raiz
    // sustituia la confianza aceptada sin bajar seriales. Se
    // compara el material, no solo los id (truncados a 64
    // bits). La rotacion de raiz llega con la app.
    if let (Some(nuevo), Some(activo)) = (&*loaded, suelo)
        && nuevo.root_keys != activo.root_keys
    {
        return Err(PnkError::new(
            "rollback",
            "claves raiz distintas de las ya aceptadas: no se cargan",
        ));
    }
    // Sin documento no hay rollback que valga: cargar solo la
    // raíz deja las delegaciones fuera (fail-closed). Con
    // documento, un serial menor que el ya aceptado sí es
    // rollback aunque la confianza se hubiera limpiado.
    if let (Some(nuevo), Some(activo)) = (&*loaded, suelo)
        && ((delegations.is_some()
             && nuevo.delegations_serial < activo.delegations_serial)
            || (revocations.is_some()
                && nuevo.revocations_serial < activo.revocations_serial))
    {
        return Err(PnkError::new(
            "rollback",
            "documentos de confianza mas viejos que los ya aceptados: no se cargan",
        ));
    }
    // El mismo serial con otro contenido tampoco sustituye:
    // una revocacion desaparecia o una delegacion cambiaba
    // sin subir el serial, y el anti-rollback no lo veia.
    // Cambiar el contenido exige un serial mayor.
    if let (Some(nuevo), Some(activo)) = (&*loaded, suelo)
        && ((delegations.is_some()
             && nuevo.delegations_serial == activo.delegations_serial
             && (nuevo.delegations != activo.delegations
                 || nuevo.delegations_root != activo.delegations_root))
            || (revocations.is_some()
                && nuevo.revocations_serial == activo.revocations_serial
                && nuevo.revoked != activo.revoked))
    {
        return Err(PnkError::new(
            "rollback",
            "documentos de confianza con el mismo serial y otro contenido: no se cargan",
        ));
    }
    // Y las delegaciones de esa recarga se verificaron en
    // load() sin revocaciones (el documento no venía): si las
    // firma solo una raíz que las revocaciones recordadas
    // revocan, la carga completa las rechazaba y la parcial
    // las concedía con las revocaciones restauradas debajo.
    // Se reverifican contra el conjunto recordado.
    if revocations.is_none()
        && let Some(bytes) = delegations
        && let Some(activo) = suelo
        && !activo.revoked.is_empty()
        && let Some(nuevo) = loaded
    {
        let doc = parse_and_verify_delegations(
            bytes,
            &nuevo.root_keys,
            &activo.revoked,
        )?;
        nuevo.delegations_root = doc
            .signed_by_root_key_ids
            .into_iter()
            .next()
            .unwrap_or_default();
    }
    // Omitir revocaciones en una recarga parcial no las retira:
    // cargar solo delegaciones nuevas dejaba el store activo sin
    // revocaciones y una clave revocada volvía a ser de confianza
    // hasta la siguiente carga completa. Retirarlas exige un
    // documento de revocaciones con serial mayor (o limpiar la
    // confianza entera). Omitir delegaciones sí es fail-closed.
    // También tras limpiar: la memoria recuerda las
    // revocaciones aunque el store activo esté vacío, y cargar
    // solo delegaciones tras un clear las perdía igual que la
    // recarga parcial de R14 (clave revocada de confianza).
    if revocations.is_none()
        && let Some(nuevo) = loaded
        && let Some(activo) = suelo
        && (activo.revocations_serial > 0 || !activo.revoked.is_empty())
    {
        nuevo.revoked = activo.revoked.clone();
        nuevo.revocations_serial = activo.revocations_serial;
        nuevo
            .cache_politicas
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clear();
        *nuevo
            .cache_claves_feed
            .lock()
            .unwrap_or_else(PoisonError::into_inner) =
            None;
    }
    Ok(())
}

/// La tienda candidata de unos documentos, juzgada contra
/// los suelos y lo ya aceptado pero SIN activarla
/// (r108-08.11): verificar el feed con ella no toca ACTIVE
/// ni MEMORIA, así que un feed rechazado no deja la
/// confianza nueva vigente ni sube el suelo que haría
/// imposible volver a la anterior. Solo cuando el feed
/// pasa, el llamador la activa con [`set_trust`], que la
/// vuelve a juzgar contra el suelo de ese momento.
pub fn tienda_candidata(
    root_keys_toml: Option<&[u8]>,
    delegations: Option<&[u8]>,
    revocations: Option<&[u8]>,
    min_delegations_serial: u64,
    min_revocations_serial: u64,
) -> Result<Option<TrustStore>, PnkError> {
    let mut loaded = preparar_tienda(
        root_keys_toml,
        delegations,
        revocations,
        min_delegations_serial,
        min_revocations_serial,
    )?;
    let activo = ACTIVE.read().unwrap_or_else(PoisonError::into_inner);
    let memoria = MEMORIA.read().unwrap_or_else(PoisonError::into_inner);
    let suelo = memoria.as_ref().or(activo.as_ref());
    juzgar_contra_suelo(&mut loaded, delegations, revocations, suelo)?;
    Ok(loaded)
}

/// Installs the process-wide trust (`nativeSetTrust`). Without root keys trust is cleared (every kit tier 2).
/// A refused update leaves the previously accepted store untouched so a bad remote refresh cannot downgrade trust;
/// if no store was loaded yet, trust remains empty.
pub fn set_trust(
    root_keys_toml: Option<&[u8]>,
    delegations: Option<&[u8]>,
    revocations: Option<&[u8]>,
    min_delegations_serial: u64,
    min_revocations_serial: u64,
) -> Result<String, PnkError> {
    let mut loaded = preparar_tienda(
        root_keys_toml,
        delegations,
        revocations,
        min_delegations_serial,
        min_revocations_serial,
    )?;
    let mut slot = ACTIVE.write().unwrap_or_else(PoisonError::into_inner);
    let mut memoria = MEMORIA.write().unwrap_or_else(PoisonError::into_inner);
    let suelo = memoria.as_ref().or(slot.as_ref());
    juzgar_contra_suelo(&mut loaded, delegations, revocations, suelo)?;
    let json = serde_json::json!({
        "ok": true,
        "root_key_ids": loaded.as_ref().map(TrustStore::root_key_ids).unwrap_or_default(),
        "delegations_serial": loaded.as_ref().map_or(0, |s| s.delegations_serial),
        "revocations_serial": loaded.as_ref().map_or(0, |s| s.revocations_serial),
    });
    // Memoria por documento: cargar solo delegaciones
    // nuevas (sin revocaciones) no actualizaba la
    // memoria entera y, tras limpiar, las delegaciones
    // anteriores volvían como si nunca hubiera habido
    // unas más nuevas (rollback entre documentos).
    if let Some(nuevo) = &loaded {
        match memoria.as_mut() {
            None => *memoria = Some(nuevo.clone()),
            Some(m) => {
                if delegations.is_some()
                    && nuevo.delegations_serial
                        >= m.delegations_serial
                {
                    m.delegations = nuevo.delegations.clone();
                    // Índices clonados, no
                    // reconstruidos (r184-08.4):
                    // indice_delegaciones volvía
                    // a bajar a minúsculas cada
                    // title ID de cada scope
                    // (hasta 10 000×1 000) para
                    // el mismo índice que la
                    // tienda nueva ya trae.
                    m.delegaciones_globales = nuevo
                        .delegaciones_globales
                        .clone();
                    m.delegaciones_por_titulo = nuevo
                        .delegaciones_por_titulo
                        .clone();
                    m.cache_politicas
                        .lock()
                        .unwrap_or_else(
                            PoisonError::into_inner)
                        .clear();
                    *m.cache_claves_feed
                        .lock()
                        .unwrap_or_else(
                            PoisonError::into_inner) =
                        None;
                    m.delegations_root =
                        nuevo.delegations_root.clone();
                    m.delegations_serial =
                        nuevo.delegations_serial;
                }
                if revocations.is_some()
                    && nuevo.revocations_serial
                        >= m.revocations_serial
                {
                    m.revoked = nuevo.revoked.clone();
                    m.cache_politicas
                        .lock()
                        .unwrap_or_else(
                            PoisonError::into_inner)
                        .clear();
                    *m.cache_claves_feed
                        .lock()
                        .unwrap_or_else(
                            PoisonError::into_inner) =
                        None;
                    m.revocations_serial =
                        nuevo.revocations_serial;
                }
            }
        }
    }
    *slot = loaded;
    Ok(json.to_string())
}

/// Active hex-encoded Ed25519 public keys authorized to verify the global kit feed right now.
/// Compartidas por Arc y cacheadas
/// por día en la tienda (r183-08.1):
/// compararlas antes/después de
/// verificar ya no remonta ni clona
/// el hex de cada clave.
pub fn active_feed_pubkeys_hex(
) -> Arc<Vec<String>> {
    let guard = ACTIVE.read().unwrap_or_else(PoisonError::into_inner);
    let today = today_utc();
    guard
        .as_ref()
        .map(|s| s.claves_feed_hex(&today))
        .unwrap_or_default()
}

/// Fecha centinela de reloj no válido: ninguna delegación ni
/// certificado fechado vale con ella (ver `policy_for`).
pub(crate) const RELOJ_NO_VALIDO: &str = "9999-12-31";

/// Today's UTC date as `YYYY-MM-DD` from the device clock.
/// Un reloj fuera de [2026-01-01, 2100-01-01) no es una fecha en
/// la que confiar: antes de la época daba 1970-01-01 y una
/// delegación caducada sin valid_from volvía a valer atrasando
/// el reloj. Fuera de rango se responde el centinela y quien lo
/// recibe no concede delegaciones ni certificados (una fecha
/// lejana activaría lo que tiene valid_from futuro).
pub fn today_utc() -> String {
    fecha_utc(SystemTime::now().duration_since(UNIX_EPOCH).ok()
        .map(|d| d.as_secs() / 86_400))
}

fn fecha_utc(days: Option<u64>) -> String {
    // 2026-01-01 = día 20454; 2100-01-01 = día 47482.
    match days {
        Some(d) if (20_454..47_482).contains(&d) => {
            civil_date(d as i64)
        }
        _ => RELOJ_NO_VALIDO.to_string(),
    }
}

/// Days since 1970-01-01 to `YYYY-MM-DD` (proleptic Gregorian, civil_from_days).
fn civil_date(days: i64) -> String {
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let y = yoe + era * 400 + i64::from(m <= 2);
    format!("{y:04}-{m:02}-{d:02}")
}

pub(crate) fn read_kit(path: &Path) -> Result<Vec<u8>, PnkError> {
    use std::io::Read;
    // Sin la ruta en el error: sale en JSON a Swift y puede
    // enseñarse/compartirse con el contenedor entero.
    let io = |e: std::io::Error| {
        PnkError::new(
            "io",
            format!("no se pudo leer el kit: {}", crate::motivo_io_es(&e)),
        )
    };
    // Sin seguir enlaces, como el packer y oldkit: un kit
    // por enlace se verificaba/instalaba como el destino
    // aunque el registrado era otro archivo.
    let meta = fs::symlink_metadata(path).map_err(io)?;
    // Un FIFO/dispositivo bloqueaba la lectura para siempre y una
    // carpeta no es un kit: solo archivo regular.
    if !meta.is_file() {
        return Err(PnkError::new(
            "io",
            "el kit no es un archivo".to_string(),
        ));
    }
    if meta.len() > MAX_ARCHIVE_BYTES as u64 {
        return Err(PnkError::new(
            "size",
            format!("el kit pasa de {MAX_ARCHIVE_BYTES} bytes"),
        ));
    }
    // Acotado al leer, no solo al medir: si el archivo crece entre
    // el stat y la lectura, fs::read se lo comía entero.
    let mut bytes = Vec::new();
    // Sin bloquear al abrir: entre el stat y el open, el archivo
    // podía cambiarse por un FIFO y la lectura colgaba para
    // siempre. O_NONBLOCK y fstat sobre el descriptor abierto.
    #[cfg(any(target_os = "macos", target_os = "ios",
              target_os = "tvos", target_os = "watchos"))]
    const O_NONBLOCK: i32 = 0x0004;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    const O_NONBLOCK: i32 = 0o4000;
    #[cfg(not(any(target_os = "macos", target_os = "ios",
                  target_os = "tvos", target_os = "watchos",
                  target_os = "linux", target_os = "android")))]
    const O_NONBLOCK: i32 = 0;
    #[cfg(any(target_os = "macos", target_os = "ios",
              target_os = "tvos", target_os = "watchos"))]
    const O_NOFOLLOW: i32 = 0x0100;
    #[cfg(any(target_os = "linux", target_os = "android"))]
    const O_NOFOLLOW: i32 = 0o400000;
    #[cfg(not(any(target_os = "macos", target_os = "ios",
                  target_os = "tvos", target_os = "watchos",
                  target_os = "linux", target_os = "android")))]
    const O_NOFOLLOW: i32 = 0;
    #[cfg(unix)]
    let archivo = {
        use std::os::unix::fs::OpenOptionsExt;
        fs::OpenOptions::new()
            .read(true)
            .custom_flags(O_NONBLOCK | O_NOFOLLOW)
            .open(path)
            .map_err(io)?
    };
    #[cfg(not(unix))]
    let archivo = fs::File::open(path).map_err(io)?;
    if !archivo.metadata().map_err(io)?.is_file() {
        return Err(PnkError::new(
            "io",
            "el kit no es un archivo".to_string(),
        ));
    }
    archivo
        .take(MAX_ARCHIVE_BYTES as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(io)?;
    if bytes.len() > MAX_ARCHIVE_BYTES {
        return Err(PnkError::new(
            "size",
            format!("el kit pasa de {MAX_ARCHIVE_BYTES} bytes"),
        ));
    }
    Ok(bytes)
}

/// Prevalidación de nombres del .pnk en nuestra capa
/// (r90, residual de r89): el guard del vendor
/// (pnk-format/guard.rs) mira el nombre final exacto o
/// el sufijo, así que «profile/prod.keys.txt»,
/// «profile/prod.keys/datos», «profile/juego.nsp.txt»
/// y hasta «profile/evil.py» verificaban e instalaban
/// y quedaban en el árbol instalado, aunque el packer
/// ya no los colocara. Corregirlo en vendor rompe el
/// checksum de cargo vendoring; aquí se miran los
/// nombres (sin descomprimir otra vez el kit entero)
/// con la misma regla por componente de oldkit/packer.
///
/// r102-08.4: antes solo se juzgaba el contenedor
/// canónico (EOCD exacto sin comentario, directorio
/// central, nombres UTF-8) y cualquier otra forma
/// devolvía Ok sin juzgar: si el vendor acepta un
/// EOCD con comentario, un ZIP64, un nombre no UTF-8
/// o una cabecera local distinta de la central, la
/// guarda entera quedaba saltada. Ahora esas formas
/// también se juzgan (central y local, nombre con
/// pérdida si no es UTF-8: las extensiones prohibidas
/// son ASCII y sobreviven a la pérdida). No se rechaza
/// la forma en sí, solo el nombre prohibido, para no
/// romper un kit benigno que el original acepte. Un
/// contenedor tan malformado que ni el directorio se
/// puede recorrer sigue sin juzgarse aquí: devuelve
/// Ok y el vendor da su error, como antes.
pub(crate) fn revisar_nombres_kit(bytes: &[u8]) -> Result<(), PnkError> {
    let le16 = |b: &[u8], en: usize| -> Option<usize> {
        b.get(en..en + 2)
            .map(|s| u16::from_le_bytes([s[0], s[1]]) as usize)
    };
    let le32 = |b: &[u8], en: usize| -> Option<usize> {
        b.get(en..en + 4)
            .map(|s| u32::from_le_bytes([s[0], s[1], s[2], s[3]]) as usize)
    };
    let le64 = |b: &[u8], en: usize| -> Option<usize> {
        b.get(en..en + 8).and_then(|s| {
            usize::try_from(u64::from_le_bytes([
                s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
            ]))
            .ok()
        })
    };
    fn prohibido(nombre: &[u8]) -> bool {
        let texto = String::from_utf8_lossy(nombre);
        crate::oldkit::nombre_prohibido(
            &crate::oldkit::plegar_caso_apfs(&texto),
        )
    }
    let error = || {
        PnkError::new(
            "code",
            "Este kit trae código o archivos del juego, y un kit no puede traerlos.",
        )
    };
    // EOCD al final, con o sin comentario: el comentario
    // cierra el archivo (una firma PK\x05\x06 dentro del
    // comentario no es el EOCD si su longitud no casa).
    if bytes.len() < 22 {
        return Ok(());
    }
    let desde = bytes.len().saturating_sub(22 + 65535);
    let mut pos = bytes.len() - 22;
    let eocd = loop {
        if &bytes[pos..pos + 4] == b"PK\x05\x06"
            && le16(bytes, pos + 20)
                .is_some_and(|comentario| pos + 22 + comentario == bytes.len())
        {
            break pos;
        }
        if pos == desde {
            return Ok(());
        }
        pos -= 1;
    };
    let (Some(mut total), Some(mut cd_tam), Some(mut cd_off)) = (
        le16(bytes, eocd + 10),
        le32(bytes, eocd + 12),
        le32(bytes, eocd + 16),
    ) else {
        return Ok(());
    };
    // Dónde acaba el directorio central: en el EOCD, o en
    // el registro ZIP64 que va delante de él.
    let mut fin_cd = eocd;
    if total == 0xFFFF || cd_tam == 0xFFFF_FFFF || cd_off == 0xFFFF_FFFF {
        // Localizador ZIP64 (PK\x06\x07) justo antes del
        // EOCD y registro ZIP64 (PK\x06\x06) donde apunta.
        let Some(loc) = eocd.checked_sub(20) else {
            return Ok(());
        };
        if &bytes[loc..loc + 4] != b"PK\x06\x07" {
            return Ok(());
        }
        let Some(registro) = le64(bytes, loc + 8) else {
            return Ok(());
        };
        if registro.checked_add(56).is_none_or(|fin| fin > loc)
            || &bytes[registro..registro + 4] != b"PK\x06\x06"
        {
            return Ok(());
        }
        let (Some(total64), Some(cd_tam64), Some(cd_off64)) = (
            le64(bytes, registro + 32),
            le64(bytes, registro + 40),
            le64(bytes, registro + 48),
        ) else {
            return Ok(());
        };
        total = total64;
        cd_tam = cd_tam64;
        cd_off = cd_off64;
        fin_cd = registro;
    }
    if cd_off.checked_add(cd_tam) != Some(fin_cd) {
        return Ok(());
    }
    // Todo el directorio, no solo `total` entradas
    // (r140-08.13): un EOCD con el total rebajado
    // dejaba fuera de la guarda las entradas del
    // central que van detrás, y un lector que recorre
    // el directorio hasta su fin las aterrizaba.
    let _ = total;
    let mut pos = cd_off;
    let mut entradas = 0usize;
    while pos < fin_cd {
        if pos.checked_add(46).is_none_or(|fin| fin > fin_cd)
            || &bytes[pos..pos + 4] != b"PK\x01\x02"
        {
            return Ok(());
        }
        let (Some(nombre_len), Some(extra_len), Some(comentario_len)) = (
            le16(bytes, pos + 28),
            le16(bytes, pos + 30),
            le16(bytes, pos + 32),
        ) else {
            return Ok(());
        };
        let nombre_ini = pos + 46;
        let Some(nombre_fin) = nombre_ini.checked_add(nombre_len) else {
            return Ok(());
        };
        let Some(extra_fin) = nombre_fin.checked_add(extra_len) else {
            return Ok(());
        };
        let Some(siguiente) = extra_fin.checked_add(comentario_len) else {
            return Ok(());
        };
        if siguiente > fin_cd {
            return Ok(());
        }
        // Tope de entradas juzgadas (r143-08.13): el
        // directorio se recorre entero sin mirar el
        // total declarado (r140-08.13) y en 64 MiB
        // caben ~120 000 entradas mínimas con nombre
        // de 512 bytes; juzgar central y local de
        // todas retenía la verificación antes de que
        // el vendor rechazara por MAX_ENTRIES. 4096 es
        // ese máximo del contenedor .pnk (el
        // MAX_ENTRADAS_ZIP del packer): un kit con más
        // ya no es un kit válido que el original
        // acepte, así que se rechaza aquí con el mismo
        // veredicto y en español.
        entradas += 1;
        if entradas > 4096 {
            return Err(PnkError::new(
                "size",
                "Este kit trae más de 4096 entradas y no cabe como kit .pnk.",
            ));
        }
        // Ruta que no cabe en el formato .pnk (512
        // bytes, como _revisar_entrada_zip del packer
        // y walk de oldkit): sin tope, un nombre
        // central artesanal de 64 KiB lleno de puntos
        // hacía la guarda de nombres cuadrática
        // (prefijos por punto × lista de extensiones)
        // por entrada, y mil entradas así retenían la
        // verificación minutos antes de que el vendor
        // pudiera rechazarlo (r142-08.13).
        if nombre_len > 512 {
            return Err(PnkError::new(
                "size",
                "Este kit trae una ruta demasiado larga y no cabe como kit .pnk.",
            ));
        }
        if prohibido(&bytes[nombre_ini..nombre_fin]) {
            return Err(error());
        }
        // La cabecera local de la misma entrada: si el
        // vendor lee por locales (o central y local
        // divergen), el nombre que aterriza puede ser
        // este y no el del directorio.
        let mut local_off = le32(bytes, pos + 42);
        if local_off == Some(0xFFFF_FFFF) {
            // Desplazamiento real en el extra ZIP64
            // (0x0001): van, en orden, solo los campos
            // con centinela (sin comprimir, comprimido,
            // desplazamiento, disco).
            local_off = None;
            let mut extra = nombre_fin;
            while extra + 4 <= extra_fin {
                let (Some(id), Some(largo)) =
                    (le16(bytes, extra), le16(bytes, extra + 2))
                else {
                    break;
                };
                let datos = extra + 4;
                if datos.checked_add(largo).is_none_or(|fin| fin > extra_fin) {
                    break;
                }
                if id == 0x0001 {
                    let mut salto = 0usize;
                    if le32(bytes, pos + 24) == Some(0xFFFF_FFFF) {
                        salto += 8;
                    }
                    if le32(bytes, pos + 20) == Some(0xFFFF_FFFF) {
                        salto += 8;
                    }
                    local_off = le64(bytes, datos + salto)
                        .filter(|_| salto + 8 <= largo);
                    break;
                }
                extra = datos + largo;
            }
        }
        if let Some(local) = local_off
            && local.checked_add(30).is_some_and(|fin| fin <= bytes.len())
            && &bytes[local..local + 4] == b"PK\x03\x04"
            && let Some(local_len) = le16(bytes, local + 26)
            && let Some(local_fin) = (local + 30).checked_add(local_len)
            && local_fin <= bytes.len()
        {
            // El mismo tope en la cabecera local
            // (r142-08.13): un nombre local de 64 KiB
            // con el central corto retenía igual.
            if local_len > 512 {
                return Err(PnkError::new(
                    "size",
                    "Este kit trae una ruta demasiado larga y no cabe como kit .pnk.",
                ));
            }
            if prohibido(&bytes[local + 30..local_fin]) {
                return Err(error());
            }
        }
        pos = siguiente;
    }
    Ok(())
}

fn kit_title_id(bytes: &[u8]) -> String {
    open_container(bytes)
        .and_then(|c| parse_kit_manifest(c.kit_toml()))
        .map(|m| m.title_id)
        .unwrap_or_default()
}

/// The active policy for an in-memory kit (`TrustPolicy::default()` when no trust is loaded).
pub fn policy_for_kit_bytes(
    bytes: &[u8],
) -> Arc<TrustPolicy> {
    let guard = ACTIVE.read().unwrap_or_else(PoisonError::into_inner);
    guard.as_ref().map_or_else(
        || Arc::new(TrustPolicy::default()),
        |s| s.policy_for(&kit_title_id(bytes), &today_utc()),
    )
}

/// Política y ficha de un kit bajo UNA sola foto de la
/// confianza activa: pedirlas por separado dejaba una ventana
/// para que una revocación cargada entre medias juzgara la
/// ficha con la confianza nueva e instalara con la política
/// vieja (clave revocada todavía oficial al instalar).
pub fn policy_y_probe_kit_bytes(
    bytes: &[u8],
) -> (Arc<TrustPolicy>, Result<String, PnkError>) {
    let guard = ACTIVE.read().unwrap_or_else(PoisonError::into_inner);
    let today = today_utc();
    let policy = guard.as_ref().map_or_else(
        || Arc::new(TrustPolicy::default()),
        |s| s.policy_for(&kit_title_id(bytes), &today),
    );
    let probe = revisar_nombres_kit(bytes).and_then(|()| {
        pnk_probe_kit_bytes(bytes, &policy, Some(crate::app_baseline_window()))
            .and_then(|mut res| {
                if let Some(store) = guard.as_ref() {
                    store.annotate(&mut res, &today);
                }
                to_json_string(&res).map(crate::with_ok)
            })
    });
    (policy, probe)
}

/// [`policy_for_kit_bytes`] for a kit file.
pub fn policy_for_kit_file(
    path: &Path,
) -> Result<Arc<TrustPolicy>, PnkError> {
    let guard = ACTIVE.read().unwrap_or_else(PoisonError::into_inner);
    let Some(store) = guard.as_ref() else {
        return Ok(Arc::new(TrustPolicy::default()));
    };
    Ok(store.policy_for(&kit_title_id(&read_kit(path)?), &today_utc()))
}

/// `nativeProbeKit` under the active trust, naming the root behind a `delegations.toml` key.
pub fn probe_kit_file_trusted(path: &Path) -> Result<String, PnkError> {
    probe_kit_bytes_trusted(&read_kit(path)?)
}

/// Lo mismo desde los bytes ya leídos: instalar leía el kit,
/// escribía la copia y lo releía entero para verificarlo.
pub fn probe_kit_bytes_trusted(bytes: &[u8]) -> Result<String, PnkError> {
    revisar_nombres_kit(bytes)?;
    let guard = ACTIVE.read().unwrap_or_else(PoisonError::into_inner);
    let today = today_utc();
    let policy = guard.as_ref().map_or_else(
        || Arc::new(TrustPolicy::default()),
        |s| s.policy_for(&kit_title_id(bytes), &today),
    );
    let mut res = pnk_probe_kit_bytes(bytes, &policy, Some(crate::app_baseline_window()))?;
    if let Some(s) = guard.as_ref() {
        s.annotate(&mut res, &today);
    }
    to_json_string(&res).map(crate::with_ok)
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine;
    use ed25519_dalek::SigningKey;
    use pnk_format::{
        RevocationEntry, build_pnk_zip_with_cert, canonical_module_digest, format_delegations_toml,
        format_revocations_toml, key_id_hex, sign_kit_cert, sign_kit_toml, sign_signed_toml,
    };

    const TITLE: &str = "01000000000abc10";
    const OTHER: &str = "01000000000abc20";
    const TODAY: &str = "2026-12-17";
    const ROOT: [u8; 32] = [0x11; 32];
    const OFFICIAL: [u8; 32] = [0x22; 32];
    const MAINTAINER: [u8; 32] = [0x33; 32];
    const SCOPED: [u8; 32] = [0x44; 32];
    const EXPIRED: [u8; 32] = [0x55; 32];

    fn pk(seed: &[u8; 32]) -> [u8; 32] {
        SigningKey::from_bytes(seed).verifying_key().to_bytes()
    }

    fn root_keys_toml() -> Vec<u8> {
        let pk = pk(&ROOT);
        format!(
            "[root_keys]\n{} = \"{}\"\n",
            key_id_hex(&pk),
            base64_std(&pk)
        )
        .into_bytes()
    }

    fn base64_std(b: &[u8]) -> String {
        base64::engine::general_purpose::STANDARD.encode(b)
    }

    fn entry(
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

    fn delegations(serial: u64) -> Vec<u8> {
        let entries = [
            entry(&OFFICIAL, DelegationRole::OfficialCatalog, &[], None),
            entry(&MAINTAINER, DelegationRole::Maintainer, &[], None),
            entry(&SCOPED, DelegationRole::TrustedCi, &[TITLE], None),
            entry(
                &EXPIRED,
                DelegationRole::OfficialCatalog,
                &[],
                Some("2026-01-01"),
            ),
        ];
        sign_signed_toml(&ROOT, format_delegations_toml(serial, &entries).as_bytes()).unwrap()
    }

    fn revocations(serial: u64, seeds: &[&[u8; 32]]) -> Vec<u8> {
        let entries: Vec<RevocationEntry> = seeds
            .iter()
            .map(|s| RevocationEntry::new(key_id_hex(&pk(s))))
            .collect();
        sign_signed_toml(&ROOT, format_revocations_toml(serial, &entries).as_bytes()).unwrap()
    }

    fn kit(title_id: &str, signer: &[u8; 32], cert: Option<&[u8]>) -> Vec<u8> {
        let rt = b"format = \"pnk-runtime/1\"\n[engine]\nfamily = \"custom\"\npreset = \"custom_v1\"\n[metadata]\nbaseline = 1\n";
        let sha = canonical_module_digest(&[("profile/runtime.toml", rt)]);
        let kit_toml = format!(
            "format = \"pnk/1\"\nid = \"peanuts/{title_id}\"\ntitle_id = \"{title_id}\"\nname = \"Test\"\nversion = \"1.0.0\"\n\
             signers = [\"{}\"]\n[abi]\ncore_api = 2\nmin_app = \"0.3.0\"\nprofile_schema = 8\nshader_chain = 2\nengine_baseline = 1\n\
             [game]\nprogram_id = \"{title_id}\"\nengine = \"custom\"\n[capabilities]\nruntime_tuning = true\n\
             [modules]\nprofile = {{ sha256 = \"{sha}\", impact = \"play\" }}\n",
            base64_std(&pk(signer))
        );
        let sig = sign_kit_toml(signer, kit_toml.as_bytes());
        build_pnk_zip_with_cert(
            kit_toml.as_bytes(),
            Some(&sig),
            cert,
            &[("profile/runtime.toml", rt, false)],
        )
        .unwrap()
    }

    fn tier(store: &TrustStore, kit: &[u8]) -> Result<TrustTier, PnkError> {
        let title = parse_kit_manifest(open_container(kit).unwrap().kit_toml())
            .unwrap()
            .title_id;
        pnk::load(kit, &store.policy_for(&title, TODAY)).map(|k| k.verification.tier)
    }

    fn store(revoked: &[&[u8; 32]]) -> TrustStore {
        TrustStore::load(
            &root_keys_toml(),
            Some(&delegations(2)),
            Some(&revocations(1, revoked)),
            0,
            0,
        )
        .unwrap()
    }

    #[test]
    fn delegated_keys_give_official_and_trusted_creator_tiers() {
        let s = store(&[]);
        assert_eq!(s.root_key_ids(), vec![key_id_hex(&pk(&ROOT))]);
        assert_eq!(
            tier(&s, &kit(TITLE, &OFFICIAL, None)).unwrap(),
            TrustTier::Official
        );
        assert_eq!(
            tier(&s, &kit(TITLE, &MAINTAINER, None)).unwrap(),
            TrustTier::TrustedCreator
        );
        assert_eq!(
            tier(&s, &kit(TITLE, &[0x66; 32], None)).unwrap(),
            TrustTier::LocalUnsigned
        );

        let mut res = pnk_probe_kit_bytes(
            &kit(TITLE, &OFFICIAL, None),
            &s.policy_for(TITLE, TODAY),
            None,
        )
        .unwrap();
        s.annotate(&mut res, TODAY);
        assert_eq!(
            res.delegated_by_root.as_deref(),
            Some(key_id_hex(&pk(&ROOT)).as_str())
        );
        assert_eq!(res.delegation_role.as_deref(), Some("official_catalog"));
    }

    #[test]
    fn feed_pubkeys_include_root_and_unscoped_official_only() {
        let s = store(&[]);
        let keys = s.feed_pubkeys_hex(TODAY);
        assert!(keys.contains(&bytes_to_hex(&pk(&ROOT))));
        assert!(keys.contains(&bytes_to_hex(&pk(&OFFICIAL))));
        assert!(!keys.contains(&bytes_to_hex(&pk(&MAINTAINER))));
        assert!(!keys.contains(&bytes_to_hex(&pk(&SCOPED))));
        assert!(!keys.contains(&bytes_to_hex(&pk(&EXPIRED))));

        let revoked_store = store(&[&OFFICIAL]);
        let rkeys = revoked_store.feed_pubkeys_hex(TODAY);
        assert!(rkeys.contains(&bytes_to_hex(&pk(&ROOT))));
        assert!(!rkeys.contains(&bytes_to_hex(&pk(&OFFICIAL))));
    }

    #[test]
    fn a_delegation_scope_holds_and_an_expired_delegation_lapses() {
        let s = store(&[]);
        assert_eq!(
            tier(&s, &kit(TITLE, &SCOPED, None)).unwrap(),
            TrustTier::Official
        );
        assert_eq!(
            tier(&s, &kit(&TITLE.to_ascii_uppercase(), &SCOPED, None)).unwrap(),
            TrustTier::Official
        );
        assert_eq!(
            tier(&s, &kit(OTHER, &SCOPED, None)).unwrap(),
            TrustTier::LocalUnsigned
        );
        assert_eq!(
            tier(&s, &kit(TITLE, &EXPIRED, None)).unwrap(),
            TrustTier::LocalUnsigned
        );
        assert!(
            s.policy_for(TITLE, "2025-12-31")
                .official_keys
                .contains_key(&key_id_hex(&pk(&EXPIRED)))
        );
    }

    #[test]
    fn a_revoked_delegated_key_is_refused() {
        let s = store(&[&OFFICIAL]);
        assert_eq!(
            tier(&s, &kit(TITLE, &OFFICIAL, None)).unwrap_err().code,
            "revoked"
        );
        assert_eq!(
            tier(&s, &kit(TITLE, &MAINTAINER, None)).unwrap(),
            TrustTier::TrustedCreator
        );
    }

    #[test]
    fn kit_cert_scope_and_root_come_from_the_bundled_root() {
        let s = TrustStore::load(&root_keys_toml(), None, None, 0, 0).unwrap();
        let signer = [0x77; 32];
        let cert = sign_kit_cert(
            &ROOT,
            &pk(&signer),
            DelegationRole::Maintainer,
            &[TITLE],
            None,
            Some("2027-01-01"),
        )
        .unwrap();
        assert_eq!(
            tier(&s, &kit(TITLE, &signer, Some(&cert))).unwrap(),
            TrustTier::TrustedCreator
        );
        assert_eq!(
            tier(&s, &kit(OTHER, &signer, Some(&cert)))
                .unwrap_err()
                .code,
            "scope"
        );
        let kit = kit(TITLE, &signer, Some(&cert));
        assert_eq!(
            pnk::load(&kit, &TrustPolicy::default())
                .unwrap()
                .verification
                .tier,
            TrustTier::LocalUnsigned
        );
    }

    #[test]
    fn older_documents_and_foreign_signatures_are_refused() {
        let root = root_keys_toml();
        let d = delegations(2);
        let r = revocations(1, &[]);
        let s = TrustStore::load(&root, Some(&d), Some(&r), 2, 1).unwrap();
        assert_eq!((s.delegations_serial, s.revocations_serial), (2, 1));
        assert_eq!(
            TrustStore::load(&root, Some(&d), Some(&r), 3, 0)
                .unwrap_err()
                .code,
            "rollback"
        );
        assert_eq!(
            TrustStore::load(&root, Some(&d), Some(&r), 0, 2)
                .unwrap_err()
                .code,
            "rollback"
        );
        assert_eq!(
            TrustStore::load(&root, None, Some(&r), 1, 0)
                .unwrap_err()
                .code,
            "rollback"
        );

        let self_revoking = revocations(3, &[&ROOT]);
        assert_eq!(
            TrustStore::load(&root, None, Some(&self_revoking), 0, 0)
                .unwrap_err()
                .code,
            "revoked"
        );

        let foreign =
            sign_signed_toml(&[0x99; 32], format_delegations_toml(5, &[]).as_bytes()).unwrap();
        assert_eq!(
            TrustStore::load(&root, Some(&foreign), None, 0, 0)
                .unwrap_err()
                .code,
            "signature"
        );
        let mut tampered = d.clone();
        tampered[30] ^= 1;
        assert!(TrustStore::load(&root, Some(&tampered), None, 0, 0).is_err());
    }

    #[test]
    fn reloj_no_valido_no_activa_delegaciones_ni_certificados() {
        // Delegación con valid_from futuro lejano y sin caducidad:
        // el centinela la pondría en ventana si solo se mirara la
        // fecha. Sin reloj creíble no vale ninguna delegación y
        // la política va sin claves (certificado futuro tampoco).
        let mut futura = entry(&OFFICIAL, DelegationRole::OfficialCatalog, &[], None);
        futura.valid_from = Some("9000-01-01".to_string());
        let doc = sign_signed_toml(
            &ROOT,
            format_delegations_toml(7, &[futura]).as_bytes(),
        )
        .unwrap();
        let s = TrustStore::load(&root_keys_toml(), Some(&doc), None, 0, 0).unwrap();
        let feed = s.feed_pubkeys_hex(RELOJ_NO_VALIDO);
        assert!(feed.contains(&bytes_to_hex(&pk(&ROOT))));
        assert!(!feed.contains(&bytes_to_hex(&pk(&OFFICIAL))));
        let policy = s.policy_for(TITLE, RELOJ_NO_VALIDO);
        assert!(policy.root_keys.is_empty());
        assert!(policy.official_keys.is_empty());
        assert!(policy.trusted_creator_keys.is_empty());
    }

    #[test]
    fn read_kit_no_ensena_la_ruta_en_el_error() {
        let ruta = Path::new("/private/var/mobile/Containers/secreto/kit.pnk");
        let error = read_kit(ruta).unwrap_err();
        assert!(!error.message.contains("/private"), "{}", error.message);
        assert!(!error.message.contains("secreto"), "{}", error.message);
    }

    #[test]
    fn set_trust_preserves_valid_store_on_refusal_and_clears_when_none() {
        let json = set_trust(Some(&root_keys_toml()), Some(&delegations(2)), None, 0, 0).unwrap();
        assert!(json.contains("\"delegations_serial\":2"), "{json}");
        assert!(
            !policy_for_kit_bytes(&kit(TITLE, &OFFICIAL, None))
                .official_keys
                .is_empty()
        );
        assert!(set_trust(Some(&root_keys_toml()), Some(&delegations(2)), None, 3, 0).is_err());
        // Rollback dentro del proceso: serial 1 tras el 2 aceptado
        // no rebaja la confianza aunque min_serial sea 0.
        assert_eq!(
            set_trust(Some(&root_keys_toml()), Some(&delegations(1)), None, 0, 0)
                .unwrap_err()
                .code,
            "rollback"
        );
        // El mismo serial con otro contenido tampoco sustituye.
        let vacias =
            sign_signed_toml(&ROOT, format_delegations_toml(2, &[]).as_bytes()).unwrap();
        assert_eq!(
            set_trust(Some(&root_keys_toml()), Some(&vacias), None, 0, 0)
                .unwrap_err()
                .code,
            "rollback"
        );
        assert!(
            !policy_for_kit_bytes(&kit(TITLE, &OFFICIAL, None))
                .official_keys
                .is_empty()
        );
        set_trust(None, None, None, 0, 0).unwrap();
        assert!(
            policy_for_kit_bytes(&kit(TITLE, &OFFICIAL, None))
                .root_keys
                .is_empty()
        );
        // Otra raiz con el mismo serial no sustituye la aceptada.
        set_trust(Some(&root_keys_toml()), None, None, 0, 0).unwrap();
        let otra = pk(&[0x99; 32]);
        let otra_toml = format!(
            "[root_keys]\n{} = \"{}\"\n",
            key_id_hex(&otra),
            base64_std(&otra)
        );
        assert_eq!(
            set_trust(Some(otra_toml.as_bytes()), None, None, 0, 0)
                .unwrap_err()
                .code,
            "rollback"
        );
        // Limpiar no olvida: tras el clear, otra raíz o un
        // serial viejo siguen siendo rollback en este proceso.
        set_trust(None, None, None, 0, 0).unwrap();
        assert_eq!(
            set_trust(Some(otra_toml.as_bytes()), None, None, 0, 0)
                .unwrap_err()
                .code,
            "rollback"
        );
        assert_eq!(
            set_trust(Some(&root_keys_toml()), Some(&delegations(1)), None, 0, 0)
                .unwrap_err()
                .code,
            "rollback"
        );
        // Avanzar solo un documento también se recuerda: con
        // delegaciones 3 y sin revocaciones, limpiar y volver
        // a las 2 es rollback aunque la memoria guardara un
        // serial de revocaciones mayor que el del store nuevo.
        set_trust(
            Some(&root_keys_toml()),
            Some(&delegations(2)),
            Some(&revocations(1, &[])),
            0,
            0,
        )
        .unwrap();
        set_trust(Some(&root_keys_toml()), Some(&delegations(3)), None, 0, 0).unwrap();
        set_trust(None, None, None, 0, 0).unwrap();
        assert_eq!(
            set_trust(Some(&root_keys_toml()), Some(&delegations(2)), None, 0, 0)
                .unwrap_err()
                .code,
            "rollback"
        );
        // Recarga parcial sin revocaciones: las revocadas no
        // vuelven a ser de confianza por omitir el documento.
        set_trust(
            Some(&root_keys_toml()),
            Some(&delegations(3)),
            Some(&revocations(2, &[&OFFICIAL])),
            0,
            0,
        )
        .unwrap();
        let json =
            set_trust(Some(&root_keys_toml()), Some(&delegations(4)), None, 0, 0).unwrap();
        assert!(json.contains("\"revocations_serial\":2"), "{json}");
        assert!(
            !policy_for_kit_bytes(&kit(TITLE, &OFFICIAL, None))
                .official_keys
                .contains_key(&key_id_hex(&pk(&OFFICIAL)))
        );
        // Y tras limpiar: cargar solo delegaciones nuevas no
        // resucita la clave revocada que la memoria recuerda.
        set_trust(None, None, None, 0, 0).unwrap();
        let json =
            set_trust(Some(&root_keys_toml()), Some(&delegations(5)), None, 0, 0).unwrap();
        assert!(json.contains("\"revocations_serial\":2"), "{json}");
        assert!(
            !policy_for_kit_bytes(&kit(TITLE, &OFFICIAL, None))
                .official_keys
                .contains_key(&key_id_hex(&pk(&OFFICIAL)))
        );
        // Candidata sin activar (r108-08.11): delegaciones 6
        // con revocaciones 3 vacías se juzgan y darían la
        // clave oficial por buena, pero ni ACTIVE ni la
        // memoria se mueven: la vigente sigue siendo la
        // guardada (oficial revocada) y volver a cargar
        // las delegaciones 5 no es rollback, porque el
        // serial 6 nunca se aceptó. Una candidata vieja
        // sí se rechaza como rollback.
        let candidata = tienda_candidata(
            Some(&root_keys_toml()),
            Some(&delegations(6)),
            Some(&revocations(3, &[])),
            0,
            0,
        )
        .unwrap()
        .unwrap();
        assert_eq!(
            (candidata.delegations_serial,
             candidata.revocations_serial),
            (6, 3)
        );
        assert!(
            candidata
                .feed_pubkeys_hex(TODAY)
                .contains(&bytes_to_hex(&pk(&OFFICIAL)))
        );
        assert!(
            !policy_for_kit_bytes(&kit(TITLE, &OFFICIAL, None))
                .official_keys
                .contains_key(&key_id_hex(&pk(&OFFICIAL)))
        );
        assert_eq!(
            tienda_candidata(
                Some(&root_keys_toml()),
                Some(&delegations(4)),
                None,
                0,
                0,
            )
            .unwrap_err()
            .code,
            "rollback"
        );
        set_trust(Some(&root_keys_toml()), Some(&delegations(5)), None, 0, 0).unwrap();
        // El cerrojo de transacción es recursivo en el
        // mismo hilo (r108-08.12): tomar, juzgar dentro y
        // volver a pedir escritura no se bloquea.
        tomar_cerrojo_confianza();
        con_cerrojo_lectura(|| {});
        con_cerrojo_escritura(|| {});
        tomar_cerrojo_confianza();
        soltar_cerrojo_confianza();
        soltar_cerrojo_confianza();
        set_trust(None, None, None, 0, 0).unwrap();
    }

    #[test]
    fn the_bundled_root_key_file_loads() {
        let bundled = include_bytes!("../../trust/root_keys.toml");
        let s = TrustStore::load(bundled, None, None, 0, 0).unwrap();
        assert_eq!(s.root_key_ids(), vec!["4a264e92aec74b19".to_string()]);
    }

    #[cfg(unix)]
    #[test]
    fn read_kit_rechaza_un_fifo_sin_colgarse() {
        let dir = std::env::temp_dir().join(format!(
            "pnk-read-kit-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let fifo = dir.join("kit.pnk");
        assert!(std::process::Command::new("mkfifo")
            .arg(&fifo)
            .status()
            .unwrap()
            .success());
        assert_eq!(read_kit(&fifo).unwrap_err().code, "io");
        let regular = dir.join("regular.pnk");
        fs::write(&regular, b"kit").unwrap();
        assert_eq!(read_kit(&regular).unwrap(), b"kit");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn nombres_disfrazados_del_pnk_se_rechazan_en_nuestra_capa() {
        // El guard del vendor es exacto/sufijo (r89/r90):
        // estos verificaban e instalaban y quedaban en
        // el árbol instalado. build_pnk_zip los acepta
        // igual que el vendor al abrirlos.
        for nombre in [
            "profile/prod.keys.txt",
            "profile/prod.keys/datos",
            "profile/juego.nsp.txt",
            "profile/evil.py",
            "profile/evil.py/datos",
            // Fuera de la lista del vendor (r91): ticket
            // y nacp verificaban e instalaban igual.
            "profile/title.tik",
            "profile/control.nacp",
            // Módulo exefs sin extensión (r92).
            "profile/main",
            "profile/subsdk0",
            // Contenedor del juego, script y anidado
            // (r94): verificaban e instalaban igual.
            "profile/romfs.img",
            "profile/evil.sh",
            "profile/anidado.zip",
            // Divergencia y firmware (r95).
            "profile/juego.3ds",
            "profile/clave.pfx",
            "profile/anidado.xz",
            "profile/evil.js",
            "profile/master_key_00",
            "profile/package1",
            "profile/romfs/datos.bin",
            // Fuente nativa, bundle Apple, secreto sin
            // extensión y otra consola (r96).
            "profile/evil.c",
            "profile/evil.rs",
            "profile/evil.metal",
            "profile/evil.app/Contents/MacOS/evil",
            "profile/.env",
            "profile/id_rsa",
            "profile/credentials.json",
            "profile/.ssh/config",
            "profile/juego.pkg",
            "profile/licencia.rap",
            "profile/evil.pickle",
            "profile/secreto.token",
            // Activo/media/guardado/config (r97).
            "profile/modelo.bfres",
            "profile/textura.bntx",
            "profile/foto.png",
            "profile/video.mp4",
            "profile/partida.sav",
            "profile/config.plist",
            "profile/evil.terminal",
            "profile/doc.pdf",
            "profile/evil.pck",
            // Layout/audio, web, motor ajeno, retro,
            // archivo, firmware y secreto (r98).
            "profile/ui.bflyt",
            "profile/audio.acb",
            "profile/pagina.html",
            "profile/evil.shortcut",
            "profile/juego.utoc",
            "profile/juego.rpa",
            "profile/juego.d64",
            "profile/anidado.cpio",
            "profile/firmware.hex",
            "profile/foto.heic",
            "profile/correo.eml",
            "profile/modelo.stl",
            "profile/shadow",
            "profile/.gitmodules",
            // Nintendo/media/secreto/codigo (r99).
            "profile/modelo.brres",
            "profile/audio.bcsar",
            "profile/datos.sharc",
            "profile/juego.wup",
            "profile/textura.ktx2",
            "profile/video.bik",
            "profile/musica.mod",
            "profile/bios.bios",
            "profile/clave.enc",
            "profile/bd.wal",
            "profile/history",
            "profile/logins.json",
            "profile/.codex/config.toml",
            "profile/evil.awk",
            "profile/evil.php3",
            "profile/cambio.patch",
            "profile/anidado.ear",
            "profile/doc.chm",
            "profile/modelo.usd",
            // Evento/firmware/disco/extension (r100).
            "profile/evento.bfevfl",
            "profile/firmware.ipsw",
            "profile/ext.xpi",
            "profile/lista.m3u8",
            "profile/evil.cts",
        ] {
            let pnk = build_pnk_zip_with_cert(
                b"format = \"pnk/1\"\n",
                None,
                None,
                &[(nombre, b"x", false)],
            )
            .unwrap();
            assert_eq!(
                revisar_nombres_kit(&pnk).unwrap_err().code,
                "code",
                "{nombre}"
            );
            assert_eq!(
                probe_kit_bytes_trusted(&pnk).unwrap_err().code,
                "code",
                "{nombre}"
            );
        }
        for nombre in [
            "profile/game.tsv",
            "profile/patches.tsv",
            "shaders/base/shader_map.tsv",
            "seeds/vk_prewarm.bin",
            // Carpeta sdk/ con tabla: dato, no módulo (r92).
            "profile/sdk/datos.tsv",
            "profile/main.tsv",
            // El manifiesto .tsv.gz es legítimo (r94).
            "profile/pso_manifest.tsv.gz",
            // romfs.tsv es tabla del perfil, no la
            // carpeta romfs/ del juego (r95).
            "profile/romfs.tsv",
        ] {
            let pnk = build_pnk_zip_with_cert(
                b"format = \"pnk/1\"\n",
                None,
                None,
                &[(nombre, b"x", false)],
            )
            .unwrap();
            assert!(revisar_nombres_kit(&pnk).is_ok(), "{nombre}");
        }
        // Malformado: no se juzga aquí, el vendor da su error.
        assert!(revisar_nombres_kit(b"no es un zip").is_ok());

        // Formas no canónicas (r102-08.4): comentario en el
        // EOCD, nombre no UTF-8, cabecera local distinta de
        // la central y ZIP64 también se juzgan; la forma
        // benigna sigue pasando.
        fn zip_manual(
            local: &[u8],
            central: &[u8],
            comentario: &[u8],
            zip64: bool,
        ) -> Vec<u8> {
            let mut z = Vec::new();
            let mut u16le = |z: &mut Vec<u8>, v: u16| {
                z.extend_from_slice(&v.to_le_bytes())
            };
            let mut u32le = |z: &mut Vec<u8>, v: u32| {
                z.extend_from_slice(&v.to_le_bytes())
            };
            // Cabecera local + dato «x».
            u32le(&mut z, 0x0403_4B50);
            u16le(&mut z, 20);
            u16le(&mut z, 0x0800);
            u16le(&mut z, 0);
            u16le(&mut z, 0);
            u16le(&mut z, 0x21);
            u32le(&mut z, 0);
            u32le(&mut z, 1);
            u32le(&mut z, 1);
            u16le(&mut z, local.len() as u16);
            u16le(&mut z, 0);
            z.extend_from_slice(local);
            z.push(b'x');
            let cd_off = z.len();
            // Directorio central, una entrada.
            u32le(&mut z, 0x0201_4B50);
            u16le(&mut z, 20);
            u16le(&mut z, 20);
            u16le(&mut z, 0x0800);
            u16le(&mut z, 0);
            u16le(&mut z, 0);
            u16le(&mut z, 0x21);
            u32le(&mut z, 0);
            u32le(&mut z, 1);
            u32le(&mut z, 1);
            u16le(&mut z, central.len() as u16);
            u16le(&mut z, 0);
            u16le(&mut z, 0);
            u16le(&mut z, 0);
            u16le(&mut z, 0);
            u32le(&mut z, 0);
            u32le(&mut z, 0);
            z.extend_from_slice(central);
            let cd_tam = z.len() - cd_off;
            if zip64 {
                let registro = z.len();
                u32le(&mut z, 0x0606_4B50);
                z.extend_from_slice(&44u64.to_le_bytes());
                u16le(&mut z, 45);
                u16le(&mut z, 45);
                u32le(&mut z, 0);
                u32le(&mut z, 0);
                z.extend_from_slice(&1u64.to_le_bytes());
                z.extend_from_slice(&1u64.to_le_bytes());
                z.extend_from_slice(&(cd_tam as u64).to_le_bytes());
                z.extend_from_slice(&(cd_off as u64).to_le_bytes());
                u32le(&mut z, 0x0607_4B50);
                u32le(&mut z, 0);
                z.extend_from_slice(&(registro as u64).to_le_bytes());
                u32le(&mut z, 1);
            }
            u32le(&mut z, 0x0605_4B50);
            u16le(&mut z, 0);
            u16le(&mut z, 0);
            if zip64 {
                u16le(&mut z, 0xFFFF);
                u16le(&mut z, 0xFFFF);
                u32le(&mut z, 0xFFFF_FFFF);
                u32le(&mut z, 0xFFFF_FFFF);
            } else {
                u16le(&mut z, 1);
                u16le(&mut z, 1);
                u32le(&mut z, cd_tam as u32);
                u32le(&mut z, cd_off as u32);
            }
            u16le(&mut z, comentario.len() as u16);
            z.extend_from_slice(comentario);
            z
        }
        let bueno = b"profile/game.tsv";
        let malo = b"profile/evil.py";
        for (local, central, comentario, zip64, pasa) in [
            (bueno.as_slice(), bueno.as_slice(), b"hola".as_slice(), false, true),
            (malo.as_slice(), malo.as_slice(), b"hola".as_slice(), false, false),
            (bueno.as_slice(), malo.as_slice(), b"".as_slice(), false, false),
            (malo.as_slice(), bueno.as_slice(), b"".as_slice(), false, false),
            (bueno.as_slice(), bueno.as_slice(), b"".as_slice(), true, true),
            (malo.as_slice(), malo.as_slice(), b"".as_slice(), true, false),
        ] {
            let z = zip_manual(local, central, comentario, zip64);
            assert_eq!(revisar_nombres_kit(&z).is_ok(), pasa);
        }
        // Nombre no UTF-8 con extensión prohibida ASCII.
        let no_utf8 = b"profile/\xffevil.py";
        let z = zip_manual(no_utf8, no_utf8, b"", false);
        assert!(revisar_nombres_kit(&z).is_err());
    }

    #[test]
    fn civil_dates() {
        assert_eq!(civil_date(0), "1970-01-01");
        assert_eq!(civil_date(11_016), "2000-02-29");
        assert_eq!(civil_date(19_723), "2024-01-01");
        assert_eq!(civil_date(20_804), "2026-12-17");
        assert_eq!(today_utc().len(), 10);
        // Reloj atrasado/adelantado: centinela que caduca, no 1970.
        assert_eq!(fecha_utc(None), "9999-12-31");
        assert_eq!(fecha_utc(Some(0)), "9999-12-31");
        assert_eq!(fecha_utc(Some(20_453)), "9999-12-31");
        assert_eq!(fecha_utc(Some(20_454)), "2026-01-01");
        assert_eq!(fecha_utc(Some(47_482)), "9999-12-31");
    }
}
