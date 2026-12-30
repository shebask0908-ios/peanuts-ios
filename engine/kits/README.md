# Kits `.pnk` en iOS — verificador Rust con C ABI (tanda 6, punto 4)

Fork de `crates/android-pack-jni` de Peanuts Native 0.2.3-1 sin JNI, sobre
los crates `pnk`/`pnk-format`/`pnk-profile` (pnk-crates, GPL-3.0-only),
siguiendo `audit/kits-packer.md` §2: Rust puro a `aarch64-apple-ios`, capa
C ABI en vez de JNI, JSON de `PnkNative` salvo las desviaciones declaradas abajo. Autorización expresa de
Sebastián a copiar el código upstream (2026-12-27).

Reglas del original intactas: un kit es **solo datos, nunca código** (un
`.py` dentro = rechazo aunque venga firmado; `patches.tsv` solo lo cambia
un kit firmado); **nada se descarga** en esta librería (no toca la red,
trabaja sobre archivos locales que el jugador permitió bajar o importó);
un kit sin firmar (tier 2) solo se instala con el «sí» explícito del
jugador.

## Qué quedó hecho

```
engine/kits/
  Cargo.toml / Cargo.lock   workspace (member ios-pack-ffi; lock del
                            original sin jni-sys y con el crate renombrado)
  rust-toolchain.toml       canal 1.100.1 del original, targets Apple
  .cargo/config.toml        dependencias offline desde vendor/
  vendor/                   copia de third_party/rust-vendor (59 crates,
                            con sus licencias), sin jni-sys
  LICENSE / NOTICE          GPL-3.0 de Peanuts, tal cual del original
  trust/root_keys.toml      claves raíz públicas (assets/pnk-trust del
                            original), para pnk_fijar_confianza
  include/PeanutsKits.h     la C ABI (frontera con Swift/C)
  ios-pack-ffi/
    Cargo.toml              staticlib+rlib, libpeanuts_kits.a
    src/lib.rs              lógica del original sin JNI + FEATURES iOS
    src/ffi.rs              la C ABI pnk_* (nuevo)
    src/trust.rs            del original + endurecimiento iOS declarado abajo
    src/oldkit.rs           del original + denylist zero-game-data declarada abajo
    src/feed.rs             copiado tal cual del original
    examples/pnk_ops_json.rs  el del original, crate renombrado
  CI.md                     pasos exactos para CI/proyecto (no tocados)
ios/PeanutsIOS/KitsPnk.swift  puente Swift veraz (ver abajo)
```

- **C ABI** (`ffi.rs` + `PeanutsKits.h`), espejo de `PnkNative`:
  `pnk_version`, `pnk_caracteristicas`, `pnk_verificar` (probe),
  `pnk_instalar`, `pnk_compilar_perfil`, `pnk_diferencia`,
  `pnk_desde_carpeta`, `pnk_fijar_confianza`, `pnk_verificar_feed`,
  `pnk_verificar_feed_con_confianza` (candidata sin activar,
  r108-08.11), `pnk_tomar_cerrojo_confianza` /
  `pnk_soltar_cerrojo_confianza` (cerrojo de transacción que
  también excluye al packer por ctypes, r108-08.12),
  `pnk_gpu_metal`, `pnk_liberar`. JSON UTF-8 propio del llamante, liberado
  con `pnk_liberar`; NULL es error JSON, un pánico responde
  `{"ok":false,"code":"panic",…}` y nunca cruza la frontera.
- **FEATURES iOS** (`lib.rs`): `kit.options`, `kit.recommend` (heredadas),
  `gfx.metal`, `companion.panel`. Sin Vulkan, sin Turnip, sin LSFG y sin
  segunda pantalla: un kit que pida `gfx.vulkan`, `driver.turnip`,
  `gfx.lsfg` o `companion.second-screen` sale en `missing` al verificar y
  **no se instala**. Ventana de baselines igual que Android (`0..3`): la
  época es del motor/perfiles, no de la plataforma.
- **Desviaciones declaradas** frente al original, todas para decir la
  verdad en la ficha: (1) `pnk_verificar` añade `missing` siempre (en
  Android solo salía sin confianza cargada y Java leía el hueco como «no
  falta nada»); (2) `pnk_instalar` rechaza un kit con `missing` aunque el
  jugador acepte sus datos; (3) `pnk_gpu_metal` nombra Apple/Metal en vez
  de Adreno/Turnip; (4) las FEATURES `gfx.metal`/`companion.panel` son
  nombres nuevos que ningún kit publicado pide todavía y los del original
  (`gfx.vulkan`, `driver.turnip`, `gfx.lsfg`, `companion.second-screen`)
  salen en `missing`: Metal y el panel son lo que iOS obliga, pero el
  catálogo de features de peanuts-kits aún no registra los nombres iOS
  (hueco 6; decisión de Sebastián pendiente, no se finge equivalencia);
  (5) `trust.rs` no es copia tal cual: topes (64 raíces, 10 000
  revocaciones/delegaciones, 1 000 de scope), rotación de raíz solo con
  la app, memoria de la confianza tras limpiarla y reloj fuera de
  [2026, 2100) como centinela que deja todo kit en tier 2. Es
  endurecimiento fail-closed, no obligación de iOS: queda declarado y
  pendiente de decisión de Sebastián, no se revierte en silencio;
  (6) el feed solo lo firman raíces no revocadas y delegaciones
  `official_catalog`/`trusted_ci` sin scope, y una clave pública
  explícita solo vale si ya es de confianza activa (pasarla a mano no
  resucita revocadas); la app Swift siempre pasa clave vacía;
  (7) la conversión oldkit rechaza por denylist amplia
  (código/datos del juego y también media/documentos/config) y el
  `kit.toml` generado fija `min_app`/`core_api`/`profile_schema`/
  `shader_chain` y solo `runtime_tuning`, sin autores/licencia/fecha;
  lo que descarta ahora se nombra en el campo `descartados` de la
  respuesta y la app lo enseña al importar. Invertir la denylist a
  allowlist es decisión de Sebastián (residual r100);
  (8) los errores JSON que salen a Swift van saneados y truncados a
  2048 bytes (sin rutas ni hex/base64 largos del jugador), hay códigos
  que el original no emite (`no_enlazado`, `argumento_invalido`,
  `respuesta_enorme`, `sin_respuesta`, `panic`), `pnk_caracteristicas`
  es una operación extra sin equivalente JNI y la versión del workspace
  es `0.1.0`, no la de la app 0.2.3-1: es la versión de esta librería
  iOS y así se enseña, no se finge la del original.
- **Puente Swift** (`KitsPnk.swift`): busca los símbolos con `dlsym`, así
  la app compila hoy sin la `.a` y cada llamada responde
  `{"ok":false,"code":"no_enlazado",…}` en español sin fingir; cuando CI
  enlace la `.a` con `-force_load` (CI.md §2), el mismo código llama al
  verificador real. No se tocó `PuenteMotor.swift` ni el bridging header:
  con `dlsym` no hace falta, y añadir el import sin la ruta de búsqueda en
  `project.yml` rompería la compilación (CI.md §3 lo deja preparado).
- **Licencias**: Peanuts y pnk-crates son GPL-3.0; la librería resultante
  y el port que la enlace son GPL-3.0 como un todo. Cada crate de
  `vendor/` conserva su licencia en su carpeta y la tabla está en
  `vendor/README.md`.

## Compilación probada / no probada

- **Aquí no hay `cargo` ni `rustc`** (comprobado 2026-12-27): el crate
  **no** se ha compilado ni testeado en esta máquina. Tampoco hay
  `swift`/`xcodebuild`: `KitsPnk.swift` no se ha compilado aquí.
- **Sí probado**: la cabecera C con un stub que implementa la ABI —
  `cc -std=c11 -Wall -Wextra -Werror` y como C++17, compila, enlaza y
  corre (versión, verificar, instalar, confianza con NULL, feed, liberar
  NULL). El stub era de usar y tirar (`/tmp`), no forma parte del repo.
- La compilación real y los tests Rust van en CI macOS: pasos exactos en
  `CI.md` (`cargo test --locked` en host +
  `cargo build --locked --release --target aarch64-apple-ios`).

## Huecos exactos

1. **Enlazar en CI/proyecto**: falta aplicar `CI.md` §1-2 (y §3 si se
   quiere la cabecera en el bridging). Sin eso, `KitsPnk.enlazado` es
   false y todo responde `no_enlazado`. No se tocaron
   `.github/workflows/ios.yml` ni `ios/project.yml` por orden de la tanda.
2. **Tests Rust sin correr** (sin cargo aquí): los del original adaptados
   (GPU Metal, FEATURES iOS) + 2 de la C ABI están escritos en
   `lib.rs`/`ffi.rs`; su primera corrida es el `cargo test` de CI. Si el
   canal fijado `1.100.1` no se puede obtener en el runner, es un bloqueo
   a reportar, no a tapar cambiando el pin.
3. **Sin `.pnk` real probado**: probe/install/diff con un kit real de
   peanuts-kits importado a mano queda para cuando la `.a` esté enlazada
   (CI.md §4). Nada se descargó para esta pieza.
4. **Confianza sin cargar en la app**: `trust/root_keys.toml` está copiado
   pero ninguna pantalla llama aún a `KitsPnk.fijarConfianza` ni empaqueta
   el archivo como recurso; hasta entonces todo kit es tier 2 y pide el
   «sí» del jugador (la política conservadora del original, no un fallo).
5. **UI y descarga de kits**: página de kits, feed con permiso del
   jugador, importar desde archivo y la ficha con el «sí» son otra pieza;
   esta solo deja el verificador y su puente. Build kits zip (manifiesto
   ECDSA P-256, lógica de `Kits.java`) tampoco es esta pieza: sigue
   pendiente según `audit/traduccion-completa.md` §1.5.
6. **Nombres de FEATURES iOS nuevos** (`gfx.metal`, `companion.panel` y
   los rechazados): ningún kit publicado los pide hoy, así que no cambian
   qué kits entran; están declarados para que un kit futuro que necesite
   Metal/panel —o que exija Vulkan/Turnip/LSFG— se juzgue bien. Si
   peanuts-kits publica su catálogo de features, hay que registrarlos allí
   como hace el original.
