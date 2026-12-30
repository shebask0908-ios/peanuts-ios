# Manifiesto: piezas portables de Peanuts 0.2.3 -> engine/peanuts/

Origen: `upstream/peanuts-native/` (v0.2.3, release v0.2.3-1).
Estado: **COPIADO en tanda 5 (2026-12-27)** con autorización expresa
de Sebastián, salvo las exclusiones marcadas, con licencias intactas.

## Copiar tal cual

| Origen | Destino | Notas |
|---|---|---|
| `engine/host/*.c`, `engine/host/*.h`, `engine/host/entry.S` | `engine/peanuts/host/` | Núcleo: loader, main, thread, crash, probe, HLE Horizon (`hle_*.c`), save_sync. Ensamblador Mach-O sin convertir. Incluye `hle_movie_avc.c/.h` (VideoToolbox, vuelve en iOS) |
| `engine/host/plat/plat.h`, `plat_guestmap.h`, `plat_thread_name.h` | `engine/peanuts/host/plat/` | Interfaz de plataforma; la implementación Apple viene de nxnative |
| `engine/gfx/nvn/*` | `engine/peanuts/gfx/nvn/` | Interfaz NVN completa: device, pool/dpool/vpool/shpool, program, record, present, dirty, sync, tex/texture, capture, cmdmem, slots, entry/thunks `.S`, `include/nvn.h`, `names.txt`. Ver drift `gpb_*` en la auditoría |
| `engine/gfx/hle_vi.c`, `engine/gfx/hle_nv.c` | `engine/peanuts/gfx/` | Pegamento display/nvdrv |
| `engine/gfx/tex/*` | `engine/peanuts/gfx/tex/` | Deswizzle block-linear CPU, C puro |
| `engine/peanuts/peanuts.c/.h`, `peanuts_nup.c/.h`, `peanuts_nsp.c/.h`, `peanuts_services.c/.h`, `peanuts_graph.c/.h`, `peanuts_frametime.c/.h`, `peanuts_audiosync.c/.h`, `peanuts_audiovoice.c`, `peanuts_amiibo.c`, `peanuts_cheats.h/.inc`, `peanuts_local.c/.h`, `peanuts_shaderwatch.c`, `peanuts_gpufloor.c`, `peanuts_swhot.h`, `peanuts_swtf.h`, `peanuts_memory_probe.h` | `engine/peanuts/peanuts/` | Servicios del host en C: nup/nsp, graph, frametime, audio sync/voice, amiibo, cheats, local, shaderwatch |
| `engine/peanuts/import/*` | `engine/peanuts/peanuts/import/` | Importador NSP/XCI/NSZ/XCZ -> `.nup`: nx_crypto, nx_nca, nx_ncz, nx_direct, nx_icon, nx_lz4, nx_verify, nx_zip, nximport. Sin JNI (ver exclusiones). Tests se copian como referencia, no al IPA |
| `engine/peanuts/profile/profile_rt.c/.h`, `game_profile_generic.h`, `gen_runtime_profile.py`, `mod_memory.tsv` | `engine/peanuts/peanuts/profile/` | Perfil en tiempo de ejecución PNPR; campos Metal ya previstos. `vk_prewarm_seed_generic.h` se ignora en iOS (semilla Vulkan) |
| `engine/peanuts/rt/**` | `engine/peanuts/peanuts/rt/` | Runtime companion C++ (Eden Duo): mods/, shim/, helper/patches. En iPhone se presenta como panel, no segunda pantalla. `test/vka_readback_test.c` es de la ruta Vulkan: no entra al IPA |
| `engine/peanuts/coop/*` (con su `LICENSE`) | `engine/peanuts/peanuts/coop/` | Local wireless: auth, disc, ldn, mpnet, plat, vnet. Sockets POSIX |
| `engine/peanuts/net/*` | `engine/peanuts/peanuts/net/` | Cuenta/amigos/SSL/Nextendo con mbedTLS. Online apagado como en Android hasta que reviva; el código viaja igual |
| `engine/peanuts/reuse/*`, `engine/peanuts/mods/*`, `engine/peanuts/pack_worker/*`, `engine/peanuts/nsp_romfs.py` | `engine/peanuts/peanuts/` | Lógica de rebuild/packer: portable como lógica; en iOS corre en proceso (CPython embebido o porte a C/Swift, fase de construcción) |
| `engine/mods/ctgp/**`, `engine/mods/dbfz/**`, `engine/mods/README.md` | `engine/peanuts/mods/` | Mods contra `dm_mod.h`/`dm_input.h`: enlazados **estáticos** y registrados en tabla, sin dlopen de `.so` |
| `games/<titleID>/` (282 perfiles) | **No se duplica** | Decisión en `../README.md`: catálogo JSON en la app + perfil real por kit firmado, como el original |
| Terceros vendored que el núcleo enlace (libvpx, dav1d, zstd, mbedTLS) | `engine/peanuts/third_party/` | Con su licencia cada uno; solo los que el build iOS enlace de verdad |

## Excluir (solo Android / JNI / Java)

- `engine/gfx/vk_android/**` entero (~150 archivos): replay NVN->Vulkan,
  memoria colocada, Turnip, FSR/DLSS-fake, LSFG/ZeroFG, EGL/GLES,
  Vulkan guest. Sustituto: backend Metal de nxnative.
- `engine/gfx/nvn/dmsh_abi_vk.h`, `dmsh_chain_vk.h`: ABI/cadena Vulkan.
  En iOS manda la cadena Metal (`dmsh_abi.h`/`dmsh_chain.h` reconciliados).
- `engine/host/plat/plat_android.c`, `front_android.c`,
  `movie_avc_android.c` y `engine/host/android/**` (AAudio, MediaCodec,
  input Android).
- `engine/peanuts/peanuts_jni.c`, `engine/peanuts/import/nximport_jni.c`
  y todo bridge Java/Kotlin: en iOS es Swift<->C por `puente/`.
- `app/**` entero (launcher Java/Gradle/CMake Android): la app es la
  SwiftUI en español ya traducida; su CMake solo sirve de inventario.
- `engine/sanitizers/**`, `engine/host/Makefile`, tests de host/gfx:
  referencia de CI Linux, no entran al IPA.
