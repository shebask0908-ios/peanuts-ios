#!/usr/bin/env python3
"""Packer de iOS: gemelo de scripts/pack_android.py del original.

Corre DENTRO de la app (CPython 3.14 embebido, sin fork ni exec: el
runner de engine/puente/PackerBackend.c lo ejecuta con runpy, igual
que dm_pack.c en Android) y también en un ordenador para probarlo.

No reimplementa el packer: reutiliza las piezas del original tal cual
vienen en tools.zip (scripts/pack_android.py, pack_dump.py,
games/game.py, packer/patch_nso.py --target apple, shader_split.py,
dmsh_build.py job_for). Lo que cambia frente a Android:

- rewriter con --target apple y clave <módulo>.apple.key (el loader
  rechaza módulos del otro target; una clave .android.key aquí sería
  mentir sobre qué se construyó);
- shaders: NVN -> SPIR-V con el traductor C# NativeAOT enlazado en la
  app (dmsh_xlate_main por ctypes sobre el binario principal), sin la
  mitad Vulkan/Turnip: la librería SPIR-V + reflexión queda en
  shaders/spv-<cadena packer>/ y de ahí se convierte a MSL en
  msl/b-<DMSH_CHAIN del host>/ (<clave>_b.runtime.metal +
  <clave>_b.json y laterales, con las reescrituras dmsh_* de
  apple-tools/ en proceso y la entrada nativa pn_spv_msl_main por
  ctypes; sin subprocesos ni xcrun). Si esa entrada aún no está
  enlazada en la app, la etapa lo dice, deja la marca
  trabajo/shaders/msl-pendiente.tsv y no finge la librería Metal:
  queda el SPIR-V y el sello exacto (ver audit r23);
- actualización y DLC como el original: el constructor deja en
  trabajo/entradas.tsv el base y cada actualización/DLC que el
  escaneo encontró junto a él, y aquí se reimporta con TODAS las
  entradas (nximport_extract_exefs directo o nximport_write_nup,
  por ctypes sobre el binario de la app, como el traductor), porque
  el backend C de importar solo recibe un archivo. De ahí el scan
  de pack_dump elige la actualización más nueva (su código y su
  RomFS) y cada DLC entra en el split de shaders y en las filas
  aoc de pack.tsv / aoc.txt, que el arranque monta en DM_AOC_DIR.
  Una carpeta de volcado o un .nup ya traen dentro su actualización
  y sus DLC: no se reimportan, el scan los lee tal cual;
- pack.tsv con target ios y la ruta de esa librería;
- kit: perfil incluido en tools.zip, kit local del jugador (zip, solo
  datos: un .py dentro = rechazado, patches.tsv solo si coincide con
  el de la app o viene firmado) o descarga del manifiesto firmado
  ECDSA P-256 de la release kits-0.2, solo con permiso (sin permiso
  y sin kit: salida 2, el puente para el build a pedirlo, como la
  tarjeta del original, antes de escribir nada).

Etapas (las 6 del constructor, en orden):
    kit  importar*  reescribir  encontrar  shaders  terminar
* importar lo hace el backend C con el importador del original
  (nximport); aquí solo se lee su resultado (trabajo/importado.tsv).

Uso: pack_ios.py <etapa> --title <16hex> --juego <ruta> --pack <dir>
     --trabajo <dir> --herramientas <tools desempaquetadas>
     [--claves prod.keys] [--firmware <ruta>] [--permiso 0|1|2]
     [--kit-local <zip>]
Salida: 0 ok; 2 falta permiso de kit; 1 error con línea [RED] final.
Progreso: líneas «progress <hechos> <total> <texto>» en stdout.
"""
import argparse
import errno
import gzip
import base64
import hashlib
import heapq
import json
import os
import re
import shutil
import stat
import struct
import sys
import time
import unicodedata
import zipfile
import zlib
from pathlib import Path

VERSION_APP = "0.2.3"          # VERSION del original fijado
BASE_KITS = ("https://github.com/igawa6/peanuts-native/releases/"
             "download/kits-0.2/")
# kits/signing-key.pub del original (ECDSA P-256, X.509 SPKI base64):
# la misma clave con la que Kits.java verifica el manifiesto.
CLAVE_KITS_B64 = ("MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqiFdh7Ic5uuyMd0tgHXulOuZ6wxe"
                  "m+5QKSmoWn/CqFn4naBB2gByWWcYMVR2Ot5JiLeIFB4pKC32Puf2FTp31g==")
MAX_KIT = 64 << 20             # Kits.java MAX_KIT / MAX_UNPACKED
MAX_DESCOMPRIMIDO = 256 << 20
MAX_HELD = 16 << 20            # Kits.java MAX_HELD: kit.tsv, game.tsv,
                               # patches.tsv y play files de un kit
MAX_TABLA_KIT = 64 << 20       # tabla .tsv de un kit sin firmar:
                               # la mayor real del catálogo
                               # (shader_map de 0100AD80208A8000)
                               # pesa 24,5 MB y MAX_HELD la rechazaba
# Lo que esta app declara a un kit .pnk (FEATURES de ios-pack-ffi):
# un kit que pida otra cosa no se coloca fingiendo que funciona.
FEATURES_IOS = {"kit.options", "kit.recommend", "gfx.metal",
                "companion.panel"}
EPOCH_CURRENT = 3              # EPOCH_CURRENT de ios-pack-ffi
# Forma exacta del registro fijado, una vez
# (r165-08.7): los dos literales de conjuntos se
# construían y set(filas) copiaba las claves en
# cada comprobación de kit estable; las claves del
# dict comparan igual contra el frozenset.
_CLAVES_FIJADO = (
    frozenset({"title_id", "origen", "version",
               "sha256", "sello", "completa"}),
    frozenset({"title_id", "origen", "version",
               "sha256", "sello", "ruta_kit", "completa"}))
# Patrones de fila compilados una vez
# (r175-08.10): re.fullmatch buscaba en la
# caché de re y revalidaba el patrón por
# fila del manifiesto (miles en 1 MiB), por
# fila file del kit.tsv (4 096) y por línea
# del game.tsv (65 537). Mismos patrones.
_RE_TITULO16 = re.compile(r"[0-9A-F]{16}")
_RE_VERSION_KIT = re.compile(
    r"(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})"
    r"\.(0|[1-9][0-9]{0,2})")
_RE_ARCHIVO_KIT = re.compile(
    r"kit-[0-9A-F]{16}-[0-9a-f]{12}\.zip")
_RE_TAMANO_KIT = re.compile(r"[1-9][0-9]{0,9}")
_RE_SHA256 = re.compile(r"[0-9a-f]{64}")
_RE_BASELINE = re.compile(r"(0|[1-9][0-9]{0,5})")
# [0-9], no \d (r226-08.1): \d en Python acepta
# dígitos Unicode («٠.٢.٣») y int() también, así
# un min_app que el formato rechaza se leía como
# versión y la fila/kit se juzgaba con él.
_RE_MIN_APP = re.compile(
    r"[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}(\.[0-9]{1,6})?")
_RE_CLAVE_GAME = re.compile(r"[a-z][a-z0-9_]*")
# Patrones del saneado compilados una
# vez (r182-08.1): el de huella se
# compilaba en cada llamada y los
# demás re.sub/re.search buscaban en
# la caché de re por motivo.
_RE_CONTROLES_PROGRESO = re.compile(
    r"[\x00-\x1f\x7f-\x9f\u00ad\u180e"
    r"\u200b-\u200f\u2028\u2029\u202a-\u202e"
    r"\u2060\u2066-\u2069\ufeff\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180d\u2061-\u2064\u206a-\u206f\u3164\uffa0\ufff9-\ufffb\U000e0001\ufe00-\ufe0f\U000e0100-\U000e01ef\U000e0020-\U000e007f]+")
_RE_SOSPECHA_PROGRESO = re.compile(
    r"[/\\]|[0-9a-fA-F]{32,}|[A-Za-z0-9+/=_-]{40,}"
    r"|[0-9a-fA-F]{2,32}[^0-9A-Za-z]{1,32}"
    r"[0-9a-fA-F]{2,32}")
_RE_CONTROLES_MOTIVO = re.compile(
    r"[\x00-\x1f\x7f-\x9f\u00a0\u00ad\u1680\u180e"
    r"\u2000-\u200f\u2028\u2029\u202a-\u202e"
    r"\u202f\u205f\u2060\u2066-\u2069\u3000\ufeff\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180d\u2061-\u2064\u206a-\u206f\u3164\uffa0\ufff9-\ufffb\U000e0001\ufe00-\ufe0f\U000e0100-\U000e01ef\U000e0020-\U000e007f]+")
_RE_HUELLA_MOTIVO = re.compile(
    r"(?<![0-9a-fA-F])[0-9a-fA-F]{2,32}"
    r"([^0-9A-Za-z]{1,32})"
    r"(?:[0-9a-fA-F]{2,32}\1)*[0-9a-fA-F]{2,32}"
    r"(?![0-9a-fA-F])")
_RE_RUTA_ABS_MOTIVO = re.compile(
    r"(?<![\w.~/-])/(?:[^\s'\"()\[\]{}:]+/)+"
    r"([^\s'\"()\[\]{}:/]+|\[redactado\])")
_RE_RUTA_REL_MOTIVO = re.compile(
    r"(?<![\w.~+/-])(?:[\w.~+-]+/){2,}"
    r"([\w.+-]+|\[redactado\])")
_RE_RUTA_WIN_MOTIVO = re.compile(
    r"(?<![^\s\\])(?:[^\s\\]+\\){2,}([^\s\\]+)")
_RE_HEX_MOTIVO = re.compile(r"[0-9a-fA-F]{32,}")
_RE_B64_MOTIVO = re.compile(r"[A-Za-z0-9+/=_-]{40,}")
_RE_B64_SIGNO = re.compile(r"[+/_-]")
_RE_MAYUS = re.compile(r"[A-Z]")
_RE_MINUS = re.compile(r"[a-z]")
_RE_DIGITO = re.compile(r"[0-9]")
_RE_TOKEN_MOTIVO = re.compile(r"\S+")
_RE_BLANCO = re.compile(r"\s")
# Controles de kit.tsv compilados una
# vez (r183-08.9): el patrón se
# reconstruía en cada kit extraído.
# Mismo rechazo.
_RE_CONTROLES_KIT_TSV = re.compile(
    "[\x00-\x08\x0b\x0c\x0e-\x1f"
    "\x7f-\x9f\u00ad\u034f\u061c"
    "\u115f\u1160\u17b4\u17b5"
    "\u180b-\u180e\u200b-\u200f"
    "\u2028\u2029\u202a-\u202e"
    "\u2060-\u2064\u2066-\u206f"
    "\u3164\ufeff\uffa0"
    "\ufff9-\ufffb\U000e0001"
    "\ufe00-\ufe0f\U000e0100-\U000e01ef\U000e0020-\U000e007f]")

# Controles de nombre compilados una
# vez (r184-08.6): _sin_controles
# buscaba el patrón en la caché de re
# por entrada del kit (4 096), y
# _clave_ruta/_titulo_ascii hacían lo
# mismo con [A-Z]/[a-z] teniendo ya
# _RE_MAYUS/_RE_MINUS. Mismo rechazo.
_RE_SIN_CONTROLES = re.compile(
    "[\x00-\x1f\x7f-\x9f\u00ad\u034f\u061c"
    "\u115f\u1160\u17b4\u17b5"
    "\u180b-\u180e\u200b-\u200f"
    "\u2028\u2029\u202a-\u202e"
    "\u2060-\u2064\u2066-\u206f"
    "\u3164\ufeff\uffa0"
    "\ufff9-\ufffb\U000e0001"
    "\ufe00-\ufe0f\U000e0100-\U000e01ef\U000e0020-\U000e007f]")
# Patrones del mapa/pares compilados una
# vez (r185-08.1): re.fullmatch buscaba en
# la caché de re por fila del shader_map
# (24,5 MB) y de las tablas de pares, tres
# patrones por fila. Mismos patrones.
_RE_CLAVE16 = re.compile(r"[0-9a-f]{16}")
# Nombre del kit sintetizado (r195-08.8):
# se compilaba en cada síntesis de
# game.tsv sin uno previo.
_RE_NOMBRE_KIT = re.compile(
    r"[\x00-\x1f\x7f-\x9f\u00ad\u180e"
    r"\u200b-\u200f\u2028\u2029"
    r"\u202a-\u202e\u2060\u2066-\u2069\ufeff\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180d\u2061-\u2064\u206a-\u206f\u3164\uffa0\ufff9-\ufffb\U000e0001\ufe00-\ufe0f\U000e0100-\U000e01ef\U000e0020-\U000e007f]+")
_RE_BIN_MAPA = re.compile(
    r"(vs|ps|cs|gs|ds|hs|ts|ms)_[A-Za-z0-9_.-]+\.bin")
_RE_DECIMAL10 = re.compile(r"[0-9]{1,10}")
# subsdkN compilado y con prefiltro
# (r185-08.9): re.fullmatch buscaba en la
# caché por componente final de cada
# entrada del kit (4 096) y archivo del
# árbol fijado, también sin «subsdk».
# Mismo veredicto.
_RE_SUBSDK = re.compile(r"subsdk[0-9]+")
# Patrones residuales compilados una vez
# (r186-08): las lectoras del mapa, las
# tablas de módulo, fixups y las salidas
# MSL buscaban su patrón literal en la
# caché de re por fila/salida. Mismos
# patrones y mismos rechazos.
_RE_SALIDA_MSL = re.compile(
    r"([0-9a-f]{16})_b[0-9a-z]*\."
    r"(json|runtime\.metal|metal|metallib)")
_RE_CLAVE_B_CABEZA = re.compile(
    r"[0-9a-f]{16}_b.*", re.DOTALL)
_RE_CLAVE_B = re.compile(r"([0-9a-f]{16})_b.*")
_RE_CHEAT_TXT = re.compile(r"[0-9A-F]{16}\.txt")
_RE_HEX32_BAJO = re.compile(r"[0-9a-f]{32}")
_RE_HEX1_8_BAJO = re.compile(r"[0-9a-f]{1,8}")
_RE_HEX_SIN_CERO = re.compile(r"[1-9a-f][0-9a-f]{0,7}")
_RE_CLAVE_FIXUP = re.compile(
    r"[A-Z][A-Z0-9_]*(:[A-Za-z0-9][A-Za-z0-9_.-]*)?")
_RE_HEX0X16 = re.compile(r"0x[0-9a-fA-F]{1,16}")
_RE_HEX0X16_NEG = re.compile(r"-?0x[0-9a-fA-F]{1,16}")
_RE_HEX32_MIXTO = re.compile(r"[0-9a-fA-F]{32}")
_RE_DECIMAL2 = re.compile(r"[0-9]{1,2}")
_RE_HEX0X_OPC = re.compile(r"(0x)?[0-9a-fA-F]{1,16}")
_RE_CABECERA_FIXUP = re.compile(
    r"# ([A-Z][A-Z0-9_]*)\t(.+)")
_RE_FILA_GATES = re.compile(
    r"(-?0x[0-9a-f]+)\t(svc|cntpct|cntvct|obs|spin)"
    r"\t([0-9]+)\t0x([0-9a-f]+)")
_RE_FILA_SITIO = re.compile(
    r"0x([0-9a-f]+)\t(x18|tpidr_r|tpidr_w|tpidrro_r"
    r"|svc|cntpct|cntvct|ctr|sp_align)")
_RE_FILA_W = re.compile(r"0x([0-9a-f]+)\tW\t0x([0-9a-f]+)")
_RE_FILA_J = re.compile(
    r"0x([0-9a-f]+)\tJ\t0x([0-9a-f]+)\t([0-9]+)")
_RE_FILA_TS = re.compile(
    r"0x([0-9a-f]+)\t[TS]\t(0x[0-9a-f]+"
    r"(?: 0x[0-9a-f]+)*)")
_RE_HEX0X_BAJO = re.compile(r"0x[0-9a-f]+")
_RE_HEX_MIXTO = re.compile(r"[0-9a-fA-F]+")
_RE_HEX0X_BAJO_GRUPO = re.compile(r"0x([0-9a-f]+)")
_RE_DECIMAL = re.compile(r"[0-9]+")
_RE_HEX8_BAJO = re.compile(r"[0-9a-f]{8}")
_RE_FILA_CHANGED = re.compile(
    r"0x([0-9a-f]+)\t0x([0-9a-f]+)")
# Patrones residuales compilados una vez
# (r187-08): los literales que quedaban
# fuera de las filas del mapa buscaban en
# la caché de re por job de shader, por
# revisión del game.tsv, por módulo, por
# fijado y por fila de pack.tsv. Mismos
# patrones y mismos rechazos.
_RE_TARGET_BUSCA = re.compile(r"(?<!\S)target=")
_RE_TARGET_TOKEN = re.compile(r"(?<!\S)target=\S*")
_RE_LINEA_CODIGO = re.compile(
    r"[^\n\r\v\f\x1c\x1d\x1e\x85\u2028\u2029]+")
_RE_BLANCO_TRAS_TAB = re.compile(r"(^|\t)[^\S\t]+")
_RE_BLANCO_ANTES_TAB = re.compile(r"[^\S\t]+(\t|$)")
_RE_CONTROL_GAME_TSV = re.compile(
    r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f\x85\u2028\u2029]"
    r"|\r(?!\n)")
# «v 1.2» también al colocar/fijar
# (r260-08.1): se enseña «1.2» y
# versionMayor/_tupla_version ya la
# comparan (r257/r259), pero aquí se
# rechazaba el kit entero y el fijado
# perdía su versión. Tope total 80,
# como versionMayor.
_RE_VERSION_PNK = re.compile(
    r"(?=[\s\S]{1,80}\Z)"
    r"(?:[vV][ \t]+(?=[0-9]))?"
    r"[0-9A-Za-z][0-9A-Za-z.+-]*")
_RE_VERSION_OPC = re.compile(
    r"(?=[\s\S]{0,80}\Z)"
    r"((?:[vV][ \t]+(?=[0-9]))?"
    r"[0-9A-Za-z][0-9A-Za-z.+-]*)?")
_RE_SHA256_OPC = re.compile(r"([0-9a-f]{64})?")
_RE_NOMBRE_MODULO = re.compile(
    r"[A-Za-z0-9_][A-Za-z0-9_.-]*")
_RE_ENTRADA_MSL = re.compile(
    r"[A-Za-z_][A-Za-z0-9_]{0,127}")
_RE_SALIDA_HOST = re.compile(
    r"[0-9a-f]{16}_b[a-z0-9]*\.runtime\.metal")
_RE_CONTROL_PACK_CON_TAB = re.compile(
    r"[\x00-\x08\x0a-\x1f\x7f\x85\u2028\u2029]+")
_RE_CONTROL_PACK = re.compile(
    r"[\x00-\x1f\x7f\x85\u2028\u2029]+")
_RE_CONTROL_SHADER_INPUTS = re.compile(
    r"[\x00-\x1f\x7f\x80-\x9f\u00ad\u180e"
    r"\u2028\u2029\u202a-\u202e\u2060"
    r"\u2066-\u2069\u200b-\u200f\ufeff\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180d\u2061-\u2064\u206a-\u206f\u3164\uffa0\ufff9-\ufffb\U000e0001\ufe00-\ufe0f\U000e0100-\U000e01ef\U000e0020-\U000e007f]+")
_RE_VERSION_CADENA = re.compile(
    r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")
# Prerelease por identificadores no vacíos (r207-08.7):
# «1.0-alpha..1» casaba aquí y Swift versionMayor lo lee
# no-versión; el anti-rollback juzgaba otra versión que
# la selección del kit. El build sigue como en Swift.
# «v 1.2» como en Swift versionMayor (r259-08.1):
# se enseña «1.2» y el anti-rollback lo leía
# no-versión y se saltaba la rebaja.
_RE_TUPLA_VERSION = re.compile(
    r"(?:[vV][ \t]*)?([0-9]+(?:\.[0-9]+)*)"
    r"(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?"
    r"(?:\+[0-9A-Za-z.-]+)?")
_RE_CARPETA_B = re.compile(r"b-[0-9a-f]{12}")
_RE_SALIDAS_DIGEST = re.compile(
    rb"salidas\t([0-9a-f]{64})\n")
_RE_DMSH_CHAIN = re.compile(
    r'#define\s+DMSH_CHAIN\s+"([0-9a-f]{12})"')
_RE_SIN_NVN = re.compile(
    r"no nvn shaders", re.IGNORECASE | re.ASCII)
# Claves de _codigo_kit en una pasada
# (r188-08.2): any() reescaneaba el
# game.tsv (hasta 16 MiB) por clave
# cuando ninguna estaba, en cada
# terminar. Mismo veredicto.
_RE_CLAVES_CODIGO_KIT = re.compile(
    rb"build|fps_decouple|variant")
# Búsqueda de entrada MSL cacheada por
# entrada (r188-08.3): la regex dinámica
# se compilaba por salida juzgada; las
# entradas son identificadores cortos ya
# validados y se repiten entre claves.
_CACHE_RE_ENTRADA = {}
_RE_DECIMAL9 = re.compile(r"[0-9]{1,9}")
# Controles de ruta/nombre y partes del mapa
# compilados una vez (r194-08.4): any() con
# ord() por carácter de cada ruta del
# registro y de cada nombre de entrada
# SPIR-V, y el patrón de partes se
# recompilaba al colocar cada kit.
_RE_CONTROL_RUTA = re.compile(
    r"[\x00-\x08\x0b\x0c\x0e-\x1f]")
_RE_CONTROL_NOMBRE_EP = re.compile(
    rb"[\x00-\x1f\x7f]")
_RE_CONTROL_CLAVE = re.compile(r"[\x00-\x1f\x7f]")
# [0-9], no \d (r226-08.2): «part١-of-٢» casaba
# y int() lo leía como parte 1 de 2.
_RE_PARTES_MAPA = re.compile(
    r"shader_map\.part([0-9]+)-of-([0-9]+)\.tsv")


class Error(Exception):
    pass


def _numero_es(n):
    """Entero con punto de miles en español
    (r263-08.4), como numeroEspanol de la
    app: los conteos de los mensajes del
    packer salían crudos junto a los textos
    de topes ya agrupados."""
    digitos = str(abs(n))
    salida = "-" if n < 0 else ""
    for indice, caracter in enumerate(digitos):
        if indice > 0 and (len(digitos) - indice) % 3 == 0:
            salida += "."
        salida += caracter
    return salida


_SECUENCIA_PARCIAL = 0
_CERROJOS_BUILD = []
# SHA por stat dentro de la etapa: sellar por contenido sin
# rehashear la misma tabla en cada sello de la misma etapa.
_CACHE_SHA = {}
# Coherencia de tablas de módulo por stat dentro de la etapa:
# changed.tsv se lee entero una vez, no en cada reuse/terminar.
_CACHE_MODULO = {}
# Veredicto del shader_map por stat: validarlo entero (todas
# las filas, como la etapa de shaders) una vez por etapa.
_CACHE_MAPA = {}


def progreso(hechos, total, texto):
    # El texto va en una línea que lee el vigilante C: un salto
    # o control de un nombre/motivo forjaba líneas progress/[RED]
    # ajenas. Los textos propios ya son fijos; esto es la red.
    texto = _RE_CONTROLES_PROGRESO.sub(
        " ", str(texto))
    # El detalle llega a la tarjeta tal cual (vigilante C ->
    # JSON -> Swift solo sanea controles): un aviso con build
    # id de 64 hex o una ruta salía entero, mientras el error
    # final sí se redacta. Solo si trae ruta/hex largo se paga
    # el saneado completo; los textos fijos de cada llamada
    # en bucle no lo necesitan.
    # También hex agrupado (aa:bb:…) y base64 largo sin
    # barra: no traían «/» ni racha de 32 y salían enteros
    # aunque _sanear_motivo los redacta (r85).
    # Una búsqueda (r191-08.9): los dos
    # `in` y la regex recorrían el texto
    # tres veces por línea de progreso
    # (en bucle por archivo). La barra
    # va en el patrón; mismo veredicto.
    if _RE_SOSPECHA_PROGRESO.search(texto):
        texto = _sanear_motivo(texto, 300)
    else:
        texto = texto[:300].strip()
    print(f"progress {hechos} {total} {texto}", flush=True)


def _es_sin_espacio(e):
    return isinstance(e, OSError) and e.errno in (
        errno.ENOSPC, errno.EDQUOT)


def _error_espacio(que="construir"):
    return Error(f"no hay espacio libre en el iPhone para {que}: "
                 "libera espacio y vuelve a construir")


def _sanear_motivo(texto, limite=300):
    # Solo el prefijo que puede salir
    # (r182-08.1), como el núcleo Rust
    # de r181: el saneado copiaba y
    # escaneaba el mensaje entero
    # varias veces para enseñar
    # limite caracteres. Se sanea un
    # prefijo acabado en blanco (sin
    # partir un token) y solo se
    # acepta si la salida ya pasa del
    # límite con un margen mayor que
    # lo que una huella separada que
    # cruce el corte podría encogerla
    # al redactarse entera (grupos con
    # total <32: como mucho ~500
    # caracteres emitidos; si ya suma
    # 32, el prefijo ya la redacta).
    # Así nada redactado se filtra ni
    # cambia el texto final. Si no
    # llega, el prefijo crece (paso
    # doble) hasta el mensaje entero,
    # que es el camino de siempre.
    texto = str(texto)
    prefijo = max(8192, limite + 4096)
    if len(texto) <= prefijo:
        return _sanear_motivo_nucleo(
            texto, limite)[0]
    paso = prefijo
    desde = prefijo
    while True:
        if desde >= len(texto):
            return _sanear_motivo_nucleo(
                texto, limite)[0]
        blanco = _RE_BLANCO.search(texto, desde)
        if blanco is None:
            return _sanear_motivo_nucleo(
                texto, limite)[0]
        corte = blanco.end()
        if corte >= len(texto):
            return _sanear_motivo_nucleo(
                texto, limite)[0]
        salida, largo = _sanear_motivo_nucleo(
            texto[:corte], limite)
        if largo > limite + 4096:
            return salida
        paso *= 2
        desde = corte + paso


def _sanear_motivo_nucleo(texto, limite):
    """Motivo para la tarjeta/[RED]: sin controles ni bidi que
    forjen líneas, sin rutas absolutas (UUID del contenedor,
    carpeta del jugador, dónde están sus claves) y sin hex
    largo que pueda ser material de clave ecoado por una
    herramienta o el importador. Queda el nombre del archivo."""
    # Invisibles de formato tambien (U+200B-200F, U+2060,
    # U+FEFF, U+00AD): partían visualmente el motivo y
    # escondían caracteres sin ser controles Cc/bidi.
    # Espacios Unicode tambien (NBSP y familia): no son
    # controles y una huella separada por NBSP salía entera
    # y al final split() la enseñaba con espacios normales.
    texto = _RE_CONTROLES_MOTIVO.sub(" ", texto)
    # Hex con separadores (huella aa:bb:… o aa-bb-…): cada
    # grupo corto escapaba a la racha y la clave salía entera.
    # Grupos de 2 a 32 (también mezclados: 10:10:12…) con el
    # mismo separador y 32+ hex en total. Cerrar solo una
    # lista de separadores la dejaba con # @ % ~ = ^ (r45),
    # cerrar solo un signo la dejaba con «aa: bb:…», «aa::bb»,
    # «aa - bb» o separadores Unicode (·, –, ：) y cerrar la
    # racha a 4 la dejaba con «aa:::::bb», cinco espacios o
    # «aa : : bb» (r47): el separador es una racha de 1 a 32
    # caracteres no alfanuméricos ASCII, la misma en toda la
    # huella, como Rust/C; la lista cerrada de signos dejaba
    # entera la separada por •, ／ o é (r61), el «+» de grupos
    # intermedios exigía tres grupos (r62) y Rust/C contaban
    # el tope en bytes: 17 «é» (34 bytes) salía entera allí
    # y aquí se redactaba (r64, corregido en Rust/C). La
    # racha de invisibles de arriba ya viene colapsada a un
    # espacio: 33 NBSP/ZWSP redactan aquí y Rust/C, que
    # contaban cada invisible, la dejaban entera (r65,
    # corregido en Rust/C colapsando igual). Antes que las
    # rutas, como Rust: con la ruta primero, «<16>/<16>/<16>»
    # se quedaba con el basename y enseñaba la última mitad
    # aquí y en C, y en C el basename agrupado («a/b/<16>:
    # <16>») salía entero (r66, corregido en C). Y una
    # coincidencia que no llega a 32 no se consume (r67):
    # re.sub la devolvía tal cual y seguía tras ella, así
    # que «mac aa:bb:…» o «cafe <16>:<16>» casaban primero
    # «ac aa»/«cafe <16>» y la huella real, que empieza
    # dentro de esa coincidencia, salía entera aquí
    # mientras Rust/C, que avanzan carácter a carácter, la
    # redactaban. Al fallar se rebusca desde el segundo
    # grupo: dentro del primero el lookbehind bloquea y el
    # separador no trae hex, así que es el primer inicio
    # posible y no hay reescaneo cuadrático (una coincidencia
    # que falla mide <500 caracteres: <32 hex y separadores
    # de 32 como mucho entre grupos de 2+).
    patron = _RE_HUELLA_MOTIVO
    partes, desde, buscar = [], 0, 0
    while (m := patron.search(texto, buscar)) is not None:
        # Hex sin recorrer en Python (r149-08.8):
        # la coincidencia es grupos hex separados
        # por el mismo separador, que no trae
        # alfanuméricos; los hex son el largo
        # menos los separadores. Una coincidencia
        # agrupada de MiB se contaba carácter a
        # carácter.
        separador = m.group(1)
        # Grupo una vez (r169-08.9): m.group()
        # copiaba la coincidencia (de MiB en
        # un motivo artesanal) tres veces.
        grupo = m.group()
        hex_total = len(grupo) \
            - grupo.count(separador) \
            * len(separador)
        if hex_total >= 32:
            partes += [texto[desde:m.start()], "[redactado]"]
            desde = buscar = m.end()
        else:
            primero = next(i for i, c in enumerate(grupo)
                           if c not in "0123456789abcdefABCDEF")
            buscar = m.start() + primero + len(m.group(1))
    texto = "".join(partes) + texto[desde:]
    texto = _RE_RUTA_ABS_MOTIVO.sub(r"\1", texto)
    # Relativa con carpetas y ruta Windows: solo la absoluta
    # se recortaba y «var/mobile/…/prod.keys» o
    # «C:\\Users\\…\\prod.keys» salían enteras, como ya
    # redactan Rust (relativa) y C.
    # El «+» en el lookbehind importa: es del segmento pero
    # no estaba, y un token «Ab1+Ab1+…» hacía intentar el
    # patrón tras cada «+» reescaneando hasta el final
    # (O(n²), 200 000 caracteres = 29 s, r52); con él la
    # coincidencia empieza en el token, como Rust/C.
    texto = _RE_RUTA_REL_MOTIVO.sub(r"\1", texto)
    # El lookbehind no cambia la redacción (la coincidencia
    # más a la izquierda siempre empieza al principio o tras
    # espacio/barra: extender el primer segmento a la
    # izquierda no cambia los segmentos) y evita el O(n²):
    # sin él, un token largo sin espacios ni barras (el
    # title_id de 1 MiB de un kit.toml ecoado en el Error, o
    # una línea larga del log) hacía intentar el patrón en
    # cada posición reescaneando hasta el final — 40 000
    # caracteres tardaban 5 s y 200 000 más de 120 s (r52).
    texto = _RE_RUTA_WIN_MOTIVO.sub(r"\1", texto)
    # Sin \b: «clave_<64 hex>» no tiene frontera entre _ y el
    # hex y salía entero, mientras Rust/C redactan toda racha.
    texto = _RE_HEX_MOTIVO.sub("[redactado]", texto)
    # Base64/base64url largo ecoado (firma/clave): no es hex
    # y salía entero; Rust ya lo redactaba y aquí no.
    def _b64(m):
        token = m.group()
        nucleo = token.rstrip("=")
        # Regex en C, no any() por carácter
        # (r149-08.8): el token viene de
        # [A-Za-z0-9+/=_-]{40,}, así que
        # isupper/islower/isdigit equivalen a
        # las clases ASCII. Un token de MiB se
        # recorría en Python hasta cuatro veces.
        if len(nucleo) >= 40 and (
                _RE_B64_SIGNO.search(token)
                or token.endswith("=")
                or (_RE_MAYUS.search(nucleo)
                    and _RE_MINUS.search(nucleo)
                    and _RE_DIGITO.search(nucleo))):
            return "[redactado]"
        return token
    texto = _RE_B64_MOTIVO.sub(_b64, texto)
    # Solo los tokens que caben en el límite
    # (r149-08.8): split() materializaba todos
    # los de un motivo de MiB para enseñar 300
    # caracteres. Mismo resultado que
    # " ".join(texto.split())[:limite].strip():
    # tokens \S+ unidos por un espacio,
    # recortado el que cruza el límite.
    # Largo antes del tope también
    # (r182-08.1): el envoltorio juzga
    # el prefijo con él; se cuenta
    # hasta pasar limite + margen sin
    # anexar más que lo que sale.
    # Mismo resultado que
    # " ".join(texto.split())[:limite].strip().
    trozos, largo, contado = [], 0, 0
    for m in _RE_TOKEN_MOTIVO.finditer(texto):
        if contado:
            contado += 1
            if largo < limite:
                trozos.append(" ")
                largo += 1
        falta = limite - largo
        if falta > 0:
            trozo = texto[m.start():m.start()
                          + min(falta,
                                m.end() - m.start())]
            trozos.append(trozo)
            largo += len(trozo)
        contado += m.end() - m.start()
        if contado > limite + 4096:
            break
    return "".join(trozos)[:limite].strip(), contado


def _motivo_herramienta(log):
    """El motivo de una herramienta del original desde su log, como
    rewrite_stopped de pack_android: la tarjeta solo guarda el
    [RED] final, y «ver rewrite_main.log» no dice por qué paró."""
    try:
        # Sin seguir enlaces ni colgarse en un FIFO plantado
        # donde va el log (rewrite_<m>.log/profile.log/split.log):
        # open() a secas escribía/leía fuera o colgaba la etapa.
        fd = os.open(log, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as f:
            datos = os.fstat(f.fileno())
            if not stat.S_ISREG(datos.st_mode):
                return ""
            f.seek(max(0, datos.st_size - 262144))
            lineas = f.read(262144).decode(
                "utf-8", "replace").splitlines()
    except OSError:
        return ""
    # strip() una vez por línea (r162-08.7):
    # se copiaba cada línea del log (hasta
    # 256 KiB) dos veces al buscar el motivo.
    motivo = ""
    for linea in reversed(lineas):
        if linea.startswith("[RED] "):
            resto = linea[6:].strip()
            if resto:
                motivo = resto
                break
    else:
        for linea in reversed(lineas):
            recortada = linea.strip()
            if recortada and not linea.startswith("progress "):
                motivo = recortada
                break
    return _sanear_motivo(motivo)


def _clave_apple(pa, src, g):
    """La clave de reescritura de ESTE target: rewrite_key del
    original firma «target=android» y esa clave viajaba dentro de
    <módulo>.apple.key y de la fila rewrite_key de pack.tsv, justo
    lo que el nombre .apple.key existe para no mentir."""
    clave = pa.rewrite_key(src, g)
    # La clave viaja en pack.tsv (fila con tabuladores) y en
    # .apple.key: un salto o tabulador del perfil la partía en
    # filas/columnas ajenas y el host leía otra clave; un valor
    # no texto moría con TypeError crudo en re.search.
    if not isinstance(clave, str) or not clave or len(clave) > 4096 \
            or not _sin_controles(clave) or "\t" in clave:
        raise Error("la clave de reescritura del perfil no es "
                    "válida: no se construye con ella")
    # El token, esté donde esté: con «target=android» en medio
    # o con espacio final, el endswith no lo veía y la clave
    # android viajaba en la .apple.key y en pack.tsv. Y no
    # solo android: target=windows, target= vacío o
    # target=appleX contaban como «ya trae target» y viajaban
    # tal cual; con dos tokens quedaba el otro mandando.
    # Todo token target=… de esta clave es target=apple.
    if _RE_TARGET_BUSCA.search(clave):
        clave = _RE_TARGET_TOKEN.sub("target=apple", clave)
    else:
        clave += " target=apple"
    return clave


def _build_id_fuente(ruta):
    try:
        # O_NONBLOCK + regular: un módulo FIFO en el dump
        # colgaba terminar/guest abriéndolo como archivo.
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0))
        with os.fdopen(fd, "rb") as f:
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                return None
            cabecera = f.read(0x60)
    except OSError:
        return None
    if len(cabecera) >= 0x50 and (cabecera[:4] == b"NSO0"
                                  or cabecera[0x10:0x14] == b"NRO0"):
        return cabecera[0x40:0x50].hex()
    return None


def _ruta_parcial(ruta):
    """Parcial único por proceso y llamada junto al destino. Con
    un nombre destino ya cerca de 255 bytes, añadirle el sufijo
    pasaba del límite del sistema de archivos y la escritura
    moría con ENAMETOOLONG: entonces el parcial lleva nombre
    corto propio (la secuencia lo sigue haciendo único)."""
    global _SECUENCIA_PARCIAL
    _SECUENCIA_PARCIAL += 1
    nombre = (f"{ruta.name}.parcial-{os.getpid()}-"
              f"{_SECUENCIA_PARCIAL}")
    if len(nombre.encode("utf-8", "surrogateescape")) > 255:
        nombre = f".pn-parcial-{os.getpid()}-{_SECUENCIA_PARCIAL}"
    return ruta.with_name(nombre)


def _lexists(ruta):
    """exists() or is_symlink() con un lstat (r189-08.4):
    los dos stat se pagaban en cada limpieza, poda y
    comprobación de resto del packer. lexists dice lo
    mismo: presente aunque sea un enlace roto."""
    return os.path.lexists(ruta)


def _no_es_carpeta(ruta):
    """is_symlink() or (exists() and not is_dir()) con
    un lstat (r189-08.4): enlace (también a carpeta),
    archivo o FIFO presente dan True; carpeta y
    ausente, False, como la forma de tres stat."""
    try:
        return not stat.S_ISDIR(os.lstat(ruta).st_mode)
    except OSError:
        return False


def _es_carpeta_sin_enlace(ruta):
    """is_dir() and not is_symlink() con un lstat
    (r190-08.1): los dos stat se pagaban en cada
    comprobación de carpeta del packer (también por
    subcarpeta al podar). El modo del lstat dice lo
    mismo: carpeta de verdad, no enlace a carpeta;
    ausente o ilegible, False, como la forma de dos
    stat."""
    try:
        return stat.S_ISDIR(os.lstat(ruta).st_mode)
    except OSError:
        return False


def _tamano_regular(ruta):
    """Tamaño si es regular siguiendo enlaces, None
    si no, con un stat (r190-08.2): is_file() +
    stat() eran dos stat por candidato. Mismo
    veredicto que la pareja."""
    try:
        datos = ruta.stat()
    except OSError:
        return None
    return datos.st_size if stat.S_ISREG(datos.st_mode) else None


def escribir_lf(ruta, texto):
    # Atómico: un corte a mitad no deja un registro a medias que la
    # siguiente etapa lea como bueno (fijado, aplicadas, marca, clave).
    ruta.parent.mkdir(parents=True, exist_ok=True)
    # Parcial único por proceso y llamada: dos builds (o un
    # cancelar+reintentar solapado) sobre el mismo registro
    # compartían el .parcial fijo y uno renombraba el texto del
    # otro, o le borraba el parcial a mitad de escritura.
    parcial = _ruta_parcial(ruta)
    # Un .parcial enlace plantado se seguía al abrir: se escribía
    # fuera y el registro quedaba como enlace a ese archivo.
    # Un .parcial FIFO colgaba la apertura para siempre y uno
    # con hardlink escribía sobre el otro nombre del archivo:
    # apertura sin bloquear y solo regular de un solo enlace,
    # retirando lo plantado y reintentando una vez.
    # Retirar antes de abrir: O_TRUNC sobre un hardlink ya
    # truncaba el otro nombre antes de poder mirar nlink.
    fd = None
    for intento in range(2):
        try:
            parcial.unlink(missing_ok=True)
            fd = os.open(parcial, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                         | getattr(os, "O_NONBLOCK", 0)
                         | getattr(os, "O_NOFOLLOW", 0),
                         0o644)
            datos = os.fstat(fd)
            if stat.S_ISREG(datos.st_mode) and datos.st_nlink == 1:
                break
            os.close(fd)
            fd = None
            raise OSError("parcial no regular")
        except OSError:
            if intento:
                raise
    if fd is None:
        raise Error(f"no se pudo escribir {ruta.name}: vuelve a construir")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(texto)
            f.flush()
            os.fsync(f.fileno())
        os.replace(parcial, ruta)
    except BaseException:
        # Disco lleno o cancelar a mitad: el .parcial no queda
        # ocupando sitio ni como resto que la siguiente etapa lea.
        try:
            parcial.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    # Sin fsync del directorio, un corte de energía tras el
    # rename podía resucitar el registro anterior (o ninguno)
    # aunque el parcial estuviera fsyncado.
    try:
        fd_dir = os.open(ruta.parent, os.O_RDONLY)
        try:
            os.fsync(fd_dir)
        finally:
            os.close(fd_dir)
    except OSError:
        pass


def _escribir_bytes_seguro(ruta, datos):
    """Bytes a un .parcial sin seguir enlaces ni colgarse en un
    FIFO plantado entre la limpieza y la escritura (la caché de
    kits escribía con write_bytes() tras limpiar el parcial)."""
    _limpiar_dir(ruta, "el archivo parcial anterior")
    fd = os.open(ruta, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                 | getattr(os, "O_NONBLOCK", 0)
                 | getattr(os, "O_NOFOLLOW", 0), 0o644)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Error("el archivo parcial no es regular: vuelve a construir")
        vista = memoryview(datos)
        while vista:
            escrito = os.write(fd, vista)
            if escrito <= 0:
                # Sin avance no hay salida del bucle:
                # fallo, no giro eterno (r216-08.3).
                raise OSError("la escritura no avanzó")
            vista = vista[escrito:]
        os.fsync(fd)
    except BaseException:
        # Como escribir_lf/_copiar_seguro: un corte a
        # mitad (disco lleno, cancelar) no deja el
        # parcial truncado ocupando sitio ni donde un
        # lector posterior lo tome por entero
        # (r216-08.3).
        try:
            os.close(fd)
        except OSError:
            pass
        try:
            Path(ruta).unlink(missing_ok=True)
        except OSError:
            pass
        raise
    os.close(fd)


def _sha256_archivo(ruta, maximo=None):
    """Huella en trozos: read_bytes() de un kit/caché de gigabytes
    mataba el proceso por memoria antes de poder rechazarlo."""
    huella = hashlib.sha256()
    # Sin bloquear y solo regular tras abrir: un FIFO plantado
    # donde iba el kit/caché colgaba la huella para siempre
    # (el stat previo no manda si la ruta cambió entre medias).
    fd = os.open(ruta, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise Error(f"{Path(ruta).name} no es un archivo regular: "
                        "no se usa")
        total = 0
        while trozo := f.read(1 << 20):
            total += len(trozo)
            if maximo is not None and total > maximo:
                raise Error(f"{Path(ruta).name} pasa del tamaño "
                            "admitido: no se usa")
            huella.update(trozo)
    return huella.hexdigest()


def _sha256_regular(ruta, maximo=None, datos=None):
    """SHA-256 solo de un archivo regular sin enlace, acotado al
    leer: _sha256_archivo seguía enlaces y un FIFO plantado en
    version.txt/shader_split.py/aplicadas colgaba la etapa o
    casaba la huella con contenido de fuera. None si no vale."""
    try:
        # Datos del llamador (r170-08.6): el
        # sello ya lstató cada archivo y aquí
        # se repetía; el descriptor y su fstat
        # siguen mandando sobre lo abierto.
        if datos is None:
            datos = os.lstat(ruta)
        if not stat.S_ISREG(datos.st_mode) \
                or (maximo is not None and datos.st_size > maximo):
            return None
        fd = os.open(ruta, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        huella = hashlib.sha256()
        total = 0
        with os.fdopen(fd, "rb") as f:
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                return None
            while trozo := f.read(1 << 20):
                total += len(trozo)
                if maximo is not None and total > maximo:
                    return None
                huella.update(trozo)
        return huella.hexdigest()
    except OSError:
        return None


def _sha256_cacheado(ruta, datos=None):
    """SHA de contenido con caché por stat en la etapa: el valor
    es el del contenido (estable entre copias/restauraciones),
    el stat solo evita rehashear lo mismo dentro de la etapa."""
    if datos is None:
        try:
            datos = os.lstat(ruta)
        except OSError:
            return None
    if not stat.S_ISREG(datos.st_mode):
        return None
    clave = (str(ruta), datos.st_dev, datos.st_size,
             datos.st_mtime_ns, datos.st_ctime_ns, datos.st_ino)
    if clave in _CACHE_SHA:
        return _CACHE_SHA[clave]
    sha = _sha256_regular(ruta, datos=datos)
    # Un None transitorio (lectura que falla una vez) no se
    # cachea: quedaba pegado toda la etapa y el sello/huella de
    # un archivo ya legible salía «ausente» hasta la siguiente.
    if sha is not None:
        if len(_CACHE_SHA) >= 4096:
            _CACHE_SHA.clear()
        _CACHE_SHA[clave] = sha
    return sha


def _leer_fuente(ruta):
    """Una fuente .py de tools que se parsea por AST, acotada:
    read_text() sin tope de un shader_split/dmsh_build plantado
    de gigabytes se lo comía en RAM antes de poder rechazarlo."""
    try:
        datos = os.lstat(ruta)
    except OSError:
        raise Error(f"falta {ruta.name} en las herramientas: "
                    "packer incompleto") from None
    if not stat.S_ISREG(datos.st_mode) or datos.st_size > (4 << 20):
        raise Error(f"{ruta.name} de las herramientas no es un "
                    "archivo de código válido: packer incompleto")
    # Por descriptor acotado: read_text() tras el lstat seguía
    # un enlace puesto entre medias, leía sin tope si crecía y
    # un UTF-8 roto moría con UnicodeDecodeError crudo.
    crudo = _leer_bytes_acotado(ruta, 4 << 20)
    if crudo is None:
        raise Error(f"{ruta.name} de las herramientas no es un "
                    "archivo de código válido: packer incompleto")
    try:
        return crudo.decode("utf-8")
    except UnicodeDecodeError:
        raise Error(f"{ruta.name} de las herramientas no es "
                    "texto UTF-8: packer incompleto") from None


def _leer_bytes_acotado(ruta, maximo):
    """Bytes de un regular sin enlace, con tope al leer; None
    si no vale. El stat previo no manda: descriptor, fstat y
    lectura acotada, como _json_estricto/_leer_marca."""
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as f:
            datos = os.fstat(f.fileno())
            if not stat.S_ISREG(datos.st_mode) \
                    or datos.st_size > maximo:
                return None
            crudo = f.read(maximo + 1)
        return crudo if len(crudo) <= maximo else None
    except OSError:
        return None


def _abrir_salida_segura(salida):
    """Salida nueva sin seguir enlace/FIFO/hardlink plantado:
    open(salida, "wb") truncaba el destino de un enlace, colgaba
    en un FIFO y truncaba el otro nombre de un hardlink. Se
    retira lo que hubiera (la capa anterior del kit o un resto)
    y se crea exclusivo, regular y de un solo enlace."""
    _limpiar_dir(salida, "la salida anterior")
    fd = os.open(salida, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                 | getattr(os, "O_NONBLOCK", 0)
                 | getattr(os, "O_NOFOLLOW", 0), 0o644)
    datos = os.fstat(fd)
    if not stat.S_ISREG(datos.st_mode) or datos.st_nlink != 1:
        os.close(fd)
        raise Error("la salida no es un archivo regular: "
                    "vuelve a construir")
    return os.fdopen(fd, "wb")


def _copiar_seguro(origen, destino, maximo):
    """Copia acotada por descriptor a un parcial y rename:
    copyfile seguía enlaces en los dos lados, colgaba en un
    FIFO plantado en el destino y copiaba sin tope si el
    origen crecía tras el stat que lo autorizó. El destino
    anterior solo se sustituye con la copia entera y con
    fsync; si algo falla, queda el de antes."""
    global _SECUENCIA_PARCIAL
    try:
        fd = os.open(origen, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
    except OSError as e:
        raise Error(f"no se pudo copiar {Path(origen).name} "
                    f"({type(e).__name__}): vuelve a construir") from None
    destino = Path(destino)
    destino.parent.mkdir(parents=True, exist_ok=True)
    parcial = _ruta_parcial(destino)
    try:
        with os.fdopen(fd, "rb") as entrada:
            datos = os.fstat(entrada.fileno())
            if not stat.S_ISREG(datos.st_mode) \
                    or datos.st_size > maximo:
                raise Error(f"{Path(origen).name} no es un archivo "
                            "válido para copiar: vuelve a construir")
            _limpiar_dir(parcial, "la copia parcial anterior")
            fd_salida = os.open(
                parcial, os.O_WRONLY | os.O_CREAT | os.O_EXCL
                | getattr(os, "O_NONBLOCK", 0)
                | getattr(os, "O_NOFOLLOW", 0), 0o644)
            total = 0
            with os.fdopen(fd_salida, "wb") as salida:
                if not stat.S_ISREG(os.fstat(
                        salida.fileno()).st_mode):
                    raise Error("la copia parcial no es regular: "
                                "vuelve a construir")
                while trozo := entrada.read(1 << 20):
                    total += len(trozo)
                    if total > maximo:
                        raise Error(
                            f"{Path(origen).name} pasa del tamaño "
                            "admitido al copiarlo: vuelve a construir")
                    salida.write(trozo)
                salida.flush()
                os.fsync(salida.fileno())
        os.replace(parcial, destino)
    except BaseException:
        try:
            parcial.unlink(missing_ok=True)
        except OSError:
            pass
        raise
    # r251 (09-3): escribir_lf fsynca la carpeta tras
    # el rename y esta copia no: un corte podia
    # resucitar el destino anterior (o ninguno) con el
    # sello/marca posterior ya fsyncado apuntando al
    # contenido nuevo. Tolerante como escribir_lf.
    try:
        fd_dir = os.open(destino.parent, os.O_RDONLY)
        try:
            os.fsync(fd_dir)
        finally:
            os.close(fd_dir)
    except OSError:
        pass


def _sin_controles(texto):
    # C1 y bidi incluidos: un nombre de entrada con U+202E se
    # mostraba al revés en cualquier lista y el kit parecía
    # traer otro archivo del que trae.
    # r50: ALM (U+061C, bidi), operadores invisibles
    # U+2061-2064, formato obsoleto U+206A-206F, tags
    # U+E0001/E0020-E007F (texto ASCII invisible), CGJ,
    # rellenos hangul/khmer, FVS mongoles y anotación
    # interlineal también falsifican la ficha y escapaban
    # a la lista común de Python/Rust/C/Swift.
    # Con regex, no carácter a carácter
    # (r149-08.9): el nombre de una entrada
    # zip llega a 64 KiB antes del tope de
    # 512 bytes y el directorio central a
    # 16 MiB; el all() con ord() recorría
    # millones de caracteres en Python puro.
    # La misma clase que la de kit.tsv
    # (r148-08.2): los rangos de la lista de
    # arriba se unen en 180B-180E, 2060-2064
    # y 2066-206F, sin ganar ni perder
    # ningún codepoint.
    # Selectores de variación U+FE00-FE0F y
    # U+E0100-E01EF también (r237-08.2): un
    # «game.tsv» con uno pegado pasaba y se
    # pintaba como el nombre sin él siendo
    # otro archivo; el saneado visible de
    # Swift ya los trata como invisibles.
    # Van en las seis clases de invisibles
    # del packer (controles de nombre y de
    # kit.tsv, progreso, motivo, nombre de
    # kit sintetizado y entradas de shader).
    return _RE_SIN_CONTROLES.search(
        texto) is None


def _clave_ruta(nombre):
    """Clave de duplicado en APFS: caso y normalización Unicode.
    «café» NFC y NFD son el mismo archivo en APFS aunque casefold
    los distinga; el segundo pisaba al primero ya comprobado."""
    # ASCII sin NFC (r159-08.7): la forma
    # canónica de un ASCII es él mismo y su
    # casefold, bajar A-Z; se pagaban dos
    # normalize y un casefold por entrada
    # del kit (4 096) y archivo puesto.
    if nombre.isascii():
        # Sin mayúsculas ASCII no hay copia
        # (r165-08.10): lower() copiaba cada nombre
        # ya en minúsculas, que es lo normal, por
        # entrada del kit (4 096) y archivo puesto.
        return nombre.lower() \
            if _RE_MAYUS.search(nombre) else nombre
    # NFC también tras casefold: este puede producir
    # secuencias descomponibles que APFS iguala y la clave
    # sin renormalizar distinguía.
    return unicodedata.normalize(
        "NFC", unicodedata.normalize("NFC", nombre).casefold())


def _sufijo_en(sufijo, sufijos):
    """sufijo.casefold() en sufijos (todos en
    minúsculas) sin plegar el ya exacto, que es
    lo normal (r168-08.8): el digest de código
    plegaba el sufijo de cada archivo del árbol
    de herramientas en cada etapa."""
    return sufijo in sufijos or sufijo.casefold() in sufijos


def _titulo_ascii(valor):
    """Title ID declarado, en mayúsculas solo si es ASCII.

    upper() Unicode expande ligaduras: «01000000000000ﬀ» (15
    caracteres) subía a «01000000000000FF» y un kit que nombra
    otro texto se colocaba como el de este juego (r53, gemelo
    de la clase de r52 en datos). La identidad de juego se
    compara en ASCII exacto; las minúsculas ASCII legítimas
    siguen valiendo y todo lo demás no casa con ningún título."""
    if isinstance(valor, str) and valor.isascii():
        # Sin minúsculas ASCII no hay copia
        # (r165-08.10), como _clave_ruta.
        return valor.upper() \
            if _RE_MINUS.search(valor) else valor
    return None


def _es_titulo(valor, title):
    return _titulo_ascii(valor) == title


def _es_pnk(ruta):
    # ASCII como Swift (mayusculasASCII): lower() Unicode baja
    # «.pnK» (Kelvin) a «.pnk» y el kit local/reuse firmado
    # lo trataba como .pnk que Swift no registra (r61).
    # Sufijo una vez y exacto primero
    # (r174-08.6): ruta.suffix repartía
    # la ruta dos veces y lower()
    # copiaba el «.pnk» ya exacto, que
    # es lo normal. Mismo veredicto.
    sufijo = ruta.suffix
    return sufijo == ".pnk" or (sufijo.isascii()
                                and sufijo.lower() == ".pnk")


# ---------------------------------------------------------------- kit

def _ec_verificar(clave_spki_b64, datos, firma_der):
    """ECDSA P-256 sobre SHA-256, en Python puro (la stdlib no trae
    ECDSA y en el iPhone no hay openssl que llamar). Espejo de
    Kits.java: Signature SHA256withECDSA con la clave X.509."""
    try:
        spki = base64.b64decode(clave_spki_b64, validate=True)
    except ValueError:
        return False
    # SPKI P-256 exacto: cabecera fija de 26 bytes + punto sin
    # comprimir 65 B. Con [-65:] una clave corta/truncada o con
    # otra cabecera se leía como punto y podía morir o verificar
    # contra una curva que no es la declarada.
    if len(spki) != 91 or spki[:26] != bytes.fromhex(
            "3059301306072a8648ce3d020106082a8648ce3d030107034200"):
        return False
    punto = spki[26:]
    if punto[0] != 4:
        return False
    qx = int.from_bytes(punto[1:33], "big")
    qy = int.from_bytes(punto[33:65], "big")
    # Firma DER: SEQUENCE { INTEGER r, INTEGER s }
    try:
        # DER canónico y exacto, como el verify de Java: sin bytes
        # de sobra, sin enteros negativos disfrazados ni ceros de
        # relleno (una firma maleable no es la que se firmó).
        if len(firma_der) < 8 or firma_der[0] != 0x30 \
                or firma_der[1] != len(firma_der) - 2:
            return False
        i = 2
        enteros = []
        for _ in range(2):
            if firma_der[i] != 0x02:
                return False
            n = firma_der[i + 1]
            crudo = firma_der[i + 2:i + 2 + n]
            if not n or len(crudo) != n or crudo[0] & 0x80 \
                    or (n > 1 and crudo[0] == 0 and not crudo[1] & 0x80):
                return False
            enteros.append(int.from_bytes(crudo, "big"))
            i += 2 + n
        if i != len(firma_der):
            return False
        r, s = enteros
    except (IndexError, ValueError):
        return False
    p = (1 << 256) - (1 << 224) + (1 << 192) + (1 << 96) - 1
    a = p - 3
    n_orden = int("FFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551", 16)
    gx = int("6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296", 16)
    gy = int("4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5", 16)
    if not (1 <= r < n_orden and 1 <= s < n_orden):
        return False
    # La clave pública tiene que estar en la curva: un punto
    # fuera de ella (clave corrupta/sustituida) no verifica
    # como P-256 aunque la aritmética dé un r que case.
    if not (0 <= qx < p and 0 <= qy < p
            and (qy * qy - (qx * qx * qx + a * qx + int(
                "5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63b"
                "ce3c3e27d2604b", 16))) % p == 0):
        return False

    def suma(P, Q):
        if P is None:
            return Q
        if Q is None:
            return P
        x1, y1 = P
        x2, y2 = Q
        if x1 == x2 and (y1 + y2) % p == 0:
            return None
        if P == Q:
            m = (3 * x1 * x1 + a) * pow(2 * y1, -1, p) % p
        else:
            m = (y2 - y1) * pow(x2 - x1, -1, p) % p
        x3 = (m * m - x1 - x2) % p
        return x3, (m * (x1 - x3) - y1) % p

    def multiplica(k, P):
        R = None
        while k:
            if k & 1:
                R = suma(R, P)
            P = suma(P, P)
            k >>= 1
        return R

    z = int.from_bytes(hashlib.sha256(datos).digest(), "big")
    w = pow(s, -1, n_orden)
    punto_r = suma(multiplica(z * w % n_orden, (gx, gy)),
                   multiplica(r * w % n_orden, (qx, qy)))
    return punto_r is not None and punto_r[0] % n_orden == r


HOSTS_KITS = {"github.com", "objects.githubusercontent.com",
              "release-assets.githubusercontent.com"}  # Kits.java HOSTS


def _opener_kits(permitido, plazo=None):
    """Opener de descargas con solo lo que la frontera permite:
    build_opener() heredaba ProxyHandler del entorno (un proxy
    puesto en el iPhone/CI desviaba manifiesto y kit fuera de
    las releases, con la firma como única red) y handlers
    file/ftp/data/http que esta descarga nunca debe usar."""
    import urllib.request

    class Redirecciones(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            # El plazo total también entre redirecciones:
            # cada salto tenía su timeout de 30 s y una
            # cadena de saltos lentos retenía la descarga
            # minutos más allá del plazo (r86).
            if plazo is not None and time.monotonic() > plazo:
                raise Error("la descarga de kits tardó "
                            "demasiado: comprueba la conexión "
                            "y vuelve a construir")
            if not permitido(newurl):
                import urllib.parse
                raise Error("la descarga salió de las releases "
                            f"({urllib.parse.urlparse(newurl).hostname}): rechazada")
            nueva = super().redirect_request(req, fp, code, msg,
                                             headers, newurl)
            if nueva is not None and plazo is not None:
                # El timeout heredado era el de la apertura:
                # un salto que empieza a 1 s del plazo podía
                # bloquear 30 s más allá (r87). Manda
                # req.timeout: http_error_302 abre el salto
                # con parent.open(nueva, timeout=req.timeout)
                # y eso pisa nueva.timeout.
                restante = plazo - time.monotonic()
                if restante <= 0:
                    raise Error("la descarga de kits tardó "
                                "demasiado: comprueba la conexión "
                                "y vuelve a construir")
                req.timeout = min(30, restante)
            return nueva

    opener = urllib.request.OpenerDirector()
    for handler in (urllib.request.UnknownHandler(),
                    urllib.request.HTTPErrorProcessor(),
                    Redirecciones(),
                    urllib.request.HTTPSHandler()):
        opener.add_handler(handler)
    return opener


def _ajustar_timeout_respuesta(respuesta, segundos):
    """Acota el timeout del socket de una respuesta abierta.

    El timeout de opener.open queda fijado al abrir: sin
    reajustarlo, una lectura del cuerpo que empieza a 1 s
    del plazo total bloqueaba hasta 30 s más allá, y el
    cancelar (excepción asíncrona) no llegaba hasta que la
    lectura volvía (r87). La cadena real es
    addinfourl.fp=HTTPResponse, .fp=BufferedReader,
    .raw=SocketIO/SSLSocketIO, ._sock=socket/SSLSocket.
    Si no se encuentra socket, se sigue como antes: el
    plazo se sigue mirando entre lecturas."""
    vistos = set()
    cola = [getattr(respuesta, "fp", None)]
    while cola:
        objeto = cola.pop(0)
        if objeto is None or id(objeto) in vistos:
            continue
        vistos.add(id(objeto))
        ajustar = getattr(objeto, "settimeout", None)
        if callable(ajustar):
            try:
                ajustar(segundos)
            except OSError:
                pass
            return
        for atributo in ("fp", "raw", "_sock", "sock"):
            cola.append(getattr(objeto, atributo, None))


def _descargar(url, maximo, al_progresar=None):
    """Descarga con los hosts del original, comprobados ANTES de
    seguir cada redirección: antes urllib la seguía a cualquier
    https (o http) y solo se miraba el destino final, con la
    petición ya hecha a un host que no era de las releases."""
    import urllib.error
    import urllib.parse
    import urllib.request

    def permitido(u):
        partes = urllib.parse.urlparse(u)
        try:
            puerto = partes.port
        except ValueError:
            return False
        return partes.scheme == "https" and partes.hostname in HOSTS_KITS \
            and not partes.username and not partes.password \
            and puerto in (None, 443)

    if not permitido(url):
        raise Error("la descarga no sale de las releases de kits: rechazada")

    # Sin caché: un manifiesto firmado viejo servido por una caché
    # del camino rebajaba el kit sin que la firma lo impidiera (el
    # original pide cada archivo firmado con no-cache y ?t=).
    try:
        peticion = urllib.request.Request(
            url, headers={"User-Agent": "PeanutsNative-iOS",
                          "Cache-Control": "no-cache"})
    except ValueError:
        raise Error("la descarga no sale de las releases de "
                    "kits: rechazada") from None
    # timeout=30 es por lectura: un servidor que gotea 1 byte cada
    # 29 s retenía el build para siempre. Plazo total según tamaño.
    plazo = time.monotonic() + (600 if maximo > (1 << 20) else 120)
    try:
        # La apertura (conexión, TLS, redirecciones) también
        # cuenta para el plazo, no solo el cuerpo: con
        # timeout=30 fijo, abrir el manifiesto (plazo 120)
        # podía tardar 30 s por salto sin mirarlo (r86).
        restante = plazo - time.monotonic()
        if restante <= 0:
            raise Error("la descarga de kits tardó demasiado: "
                        "comprueba la conexión y vuelve a "
                        "construir")
        with _opener_kits(permitido, plazo).open(
                peticion, timeout=min(30, restante)) as respuesta:
            if not permitido(respuesta.geturl()):
                raise Error("la descarga salió de las releases: rechazada")
            # Duplicado: get() se queda con el primero y un
            # segundo Content-Length distinto es una respuesta
            # que no se puede interpretar a medias.
            largos = respuesta.headers.get_all(
                "Content-Length", []) \
                if hasattr(respuesta.headers, "get_all") else []
            if len({v.strip() for v in largos}) > 1:
                raise Error("la descarga de kits trae dos tamaños "
                            "declarados: no se acepta")
            declarado = respuesta.headers.get("Content-Length", "").strip()
            # Miles de dígitos: int() moría con ValueError y
            # traceback crudo; un tamaño así ya pasa el tope.
            # isdigit() a secas acepta «²» (latin-1 en la
            # cabecera) y int() moría con ValueError genérico
            # en vez del rechazo por tamaño (r225-08.1).
            if declarado and (not (declarado.isascii()
                                   and declarado.isdigit())
                              or len(declarado) > 12
                              or int(declarado) > maximo):
                raise Error(f"la descarga de kits pasa de {_numero_es(maximo)} bytes: no se acepta")  # r267-08.2
            trozos, total = [], 0
            # read1, no read: read(64K) espera a llenar el buffer y
            # un servidor que gotea 1 byte cada 29 s retenía esa
            # única lectura para siempre sin pasar por el plazo.
            leer = getattr(respuesta, "read1", respuesta.read)
            while True:
                restante = plazo - time.monotonic()
                if restante <= 0:
                    raise Error("la descarga de kits tardó demasiado: "
                                "comprueba la conexión y vuelve a construir")
                _ajustar_timeout_respuesta(
                    respuesta, min(30, restante))
                trozo = leer(1 << 16)
                if not trozo:
                    break
                total += len(trozo)
                if total > maximo:
                    raise Error(f"la descarga de kits pasa de {_numero_es(maximo)} bytes: no se acepta")  # r267-08.2
                trozos.append(trozo)
                if al_progresar is not None:
                    al_progresar(total)
            # Declarado menor que lo servido: el cuerpo no es
            # el que la cabecera promete (la firma/huella de
            # quien llama manda, pero no se interpreta a medias).
            if declarado and total != int(declarado):
                raise Error("la descarga de kits no trae el "
                            "tamaño declarado: no se acepta")
    except Error:
        raise
    except urllib.error.HTTPError as e:
        # 403/429 es el límite de GitHub, no «sin conexión»:
        # decirlo evita reintentar en bucle contra el límite.
        if e.code in (403, 429):
            raise Error(f"GitHub limitó la descarga de kits "
                        f"(HTTP {e.code}): espera un poco y vuelve "
                        "a construir") from None
        raise Error(f"la descarga de kits falló (HTTP {e.code}): "
                    "vuelve a construir") from None
    except (urllib.error.URLError, OSError, ValueError,
            __import__("http.client", fromlist=["HTTPException"]).HTTPException) as e:
        # Sin el inglés de urllib en la tarjeta: motivo en español.
        raise Error(f"no se pudo descargar de las releases de kits "
                    f"({type(e).__name__}): comprueba la conexión y "
                    "vuelve a construir") from None
    return b"".join(trozos)


def _manifiesto_kits():
    """Manifiesto firmado de la release, verificado. {title: fila}."""
    nombre = f"kits-{VERSION_APP}.tsv"
    # ?t= como el get() del original: la firma valida el manifiesto,
    # no su frescura; sin esto una caché servía el anterior firmado.
    # Con nonce además de la hora: con el reloj del iPhone atrasado
    # el ?t= repetía un valor ya usado y una caché servía el
    # manifiesto firmado viejo (rollback sin fijado que lo viera).
    fresco = (f"?t={int(time.time() * 1000)}-"
              f"{os.urandom(8).hex()}")
    datos = _descargar(BASE_KITS + nombre + fresco, 1 << 20)
    firma = _descargar(BASE_KITS + nombre + ".sig" + fresco, 1 << 16)
    # .sig: una línea «# mncf-signature: ecdsa-p256 <key_id> <base64>»
    # o DER crudo; se aceptan ambas, la verificación manda. Dos
    # líneas de firma o un base64 roto no se interpretan a medias.
    firma_der = firma
    # Una pasada y split acotado (r149-08.7):
    # split() se llamaba tres veces por línea
    # y materializaba todos los tokens de una
    # .sig de 64 KiB antes de verificar nada.
    # Con maxsplit 5, una línea de más de
    # cinco tokens da seis partes y se
    # descarta igual.
    marcadas = []
    for linea in firma.decode(
            "utf-8", "replace").splitlines():
        # Prefiltro (r163-08.8): sin la marca no
        # puede ser la línea de firma y split
        # tokenizaba cada línea de la .sig (hasta
        # 64 KiB) para descartarla.
        if "mncf-signature:" not in linea:
            continue
        partes = linea.split(None, 5)
        if len(partes) == 5 and partes[:3] == [
                "#", "mncf-signature:", "ecdsa-p256"]:
            marcadas.append(partes)
    if len(marcadas) > 1:
        raise Error("la firma del manifiesto de kits trae dos firmas: no se usa")
    if marcadas:
        try:
            firma_der = base64.b64decode(marcadas[0][-1], validate=True)
        except ValueError:
            raise Error("la firma del manifiesto de kits no se puede leer: "
                        "no se usa") from None
    if not _ec_verificar(CLAVE_KITS_B64, datos, firma_der):
        raise Error("el manifiesto de kits no verifica con la clave de la app: no se usa")
    # Parse estricto como Kits.parse: cabecera de esta versión y
    # cada fila bien formada; una fila dañada invalida el manifiesto
    # entero, nunca se usa a medias. min_app (columna 9) por encima
    # de esta app deja la fila fuera, como el original.
    try:
        lineas = datos.decode("utf-8").splitlines()
    except UnicodeDecodeError:
        raise Error("el manifiesto de kits no es texto UTF-8: no se usa") from None
    # Campos exactos sin partir la cabecera
    # (r149-08.7): una primera línea de 1 MiB
    # de tabuladores materializaba ~1M campos.
    # Rodear de tabuladores y buscar el campo
    # entero dice lo mismo que partir y mirar
    # pertenencia.
    # Campo por bordes (r164-08.3): rodear
    # la cabecera de tabuladores copiaba la
    # primera línea entera (hasta 1 MiB)
    # para tres búsquedas; campo entero es
    # la línea, su principio, su final o
    # entre tabuladores, lo mismo.
    primera = lineas[0] if lineas else ""
    def _campo_cabecera(campo):
        return primera == campo \
            or primera.startswith(campo + "\t") \
            or primera.endswith("\t" + campo) \
            or ("\t" + campo + "\t") in primera
    if not _campo_cabecera("# build kits") \
            or not _campo_cabecera("format 1") \
            or not _campo_cabecera(f"app {VERSION_APP}"):
        raise Error("el manifiesto de kits no es el de esta versión de la app: no se usa")
    filas, vistos = {}, set()
    # Clave de versión de la app una vez
    # (r151-08.7): el lambda se redefinía y
    # VERSION_APP se partía y convertía por
    # fila con min_app (miles en 1 MiB), y
    # int() de tamaño/baseline se hacía dos
    # veces por fila.
    def clave_version(v):
        # Sin concatenar (r165-08.5): split +
        # ["0"] * 4 construía dos listas por fila
        # con min_app; el relleno por índice da la
        # misma tupla de cuatro.
        partes = v.split(".")
        return tuple(int(partes[i]) if i < len(partes)
                     else 0 for i in range(4))
    clave_app = clave_version(VERSION_APP)
    for linea in lineas:
        if not linea or linea.startswith("#"):
            continue
        # Split acotado sin count (r165-08.5, sobre
        # r149-08.7): count escaneaba la fila y
        # split otra vez; con maxsplit 9 hay diez
        # piezas justo cuando sobran columnas y el
        # rechazo por len de abajo es el mismo, sin
        # materializar cientos de miles de campos.
        c = linea.split("\t", 9)
        # Columnas exactas del formato (5, +2 huellas,
        # +baseline, +min_app): con 6 la única huella extra
        # no se validaba, y con >9 sobraban columnas que
        # nadie miraba en un manifiesto que se usa entero.
        if len(c) not in (5, 7, 8, 9) \
                or not _RE_TITULO16.fullmatch(c[0]) \
                or not _RE_VERSION_KIT.fullmatch(c[1]) \
                or not _RE_ARCHIVO_KIT.fullmatch(c[2]) \
                or not _RE_TAMANO_KIT.fullmatch(c[3]) \
                or not _RE_SHA256.fullmatch(c[4]) \
                or c[2] != f"kit-{c[0]}-{c[4][:12]}.zip" \
                or (len(c) > 6 and not (_RE_SHA256.fullmatch(c[5])
                                        and _RE_SHA256.fullmatch(c[6]))):
            raise Error("el manifiesto de kits trae una fila dañada: no se usa")
        tamano = int(c[3])
        if tamano > MAX_KIT:
            raise Error("el manifiesto de kits trae una fila dañada: no se usa")
        if c[0] in vistos:
            raise Error("el manifiesto de kits repite un juego: no se usa")
        vistos.add(c[0])
        if len(c) > 7 and not _RE_BASELINE.fullmatch(c[7]):
            raise Error("el manifiesto de kits trae una fila dañada: no se usa")
        if len(c) > 8 and not _RE_MIN_APP.fullmatch(c[8]):
            raise Error("el manifiesto de kits trae una fila dañada: no se usa")
        # Baseline (columna 8) por encima de la época de esta app:
        # el kit se descargaba y se fijaba como completo y
        # game.load lo rechazaba en cada etapa siguiente, sin
        # caer al kit ya en el iPhone. Fuera, como min_app.
        if len(c) > 7 and int(c[7]) > EPOCH_CURRENT:
            continue
        if len(c) > 8 and clave_version(c[8]) > clave_app:
            continue        # pide una app más nueva: fuera
        filas[c[0]] = {"version": c[1], "archivo": c[2],
                       "tamano": tamano, "sha256": c[4]}
    return filas


MAX_ENTRADAS_ZIP = 4096        # MAX_ENTRIES del contenedor .pnk


# Zero game data del formato .pnk (validate_zero_game_data del
# vendor): un kit nunca trae claves ni datos del juego. El zip
# local/descargado no pasaba por esa guarda y un prod.keys o un
# .nsp bajo games/<title>/ se conservaba en el perfil fijado.
NOMBRES_PROHIBIDOS_KIT = {"prod.keys", "title.keys", "dev.keys",
                          "main.npdm",
                          # Particiones de firmware sin
                          # extensión (r95): package1/2,
                          # boot0/1, prodinfo, cal0, rawnand
                          # y bct pasaban kit, .pnk, oldkit
                          # y tools.zip.
                          "package1", "package2", "boot0",
                          "boot1", "prodinfo", "cal0",
                          "rawnand", "bct", "firmware.bin",
                          # Secretos y carpetas de credenciales
                          # sin extensión (r96): .env, id_rsa,
                          # credentials.json o .ssh/config
                          # pasaban el kit zip, el .pnk y
                          # oldkit y se ponían sobre
                          # games/<title> o quedaban en el
                          # árbol instalado, aunque el
                          # empaquetador ya los vetaba en
                          # tools.zip. Por prefijo de punto:
                          # credentials/wallet/cookies también
                          # tapan su .json/.dat/.txt y su
                          # carpeta. Y el archivo de build sin
                          # extensión (Makefile/Dockerfile)
                          # es código, no dato de kit.
                          ".env", "id_rsa", "id_ed25519",
                          "id_ecdsa", "id_dsa", "credentials",
                          "authorized_keys", "known_hosts",
                          ".netrc", ".npmrc", ".pypirc",
                          ".git-credentials", ".htpasswd",
                          "wallet", "cookies", "token.json",
                          "auth.json", ".ssh", ".git", ".aws",
                          ".gnupg", ".kube", "makefile",
                          "dockerfile", "gemfile", "rakefile",
                          "justfile", "cmakelists",
                          "package.json",
                          # Secretos del sistema y de
                          # herramientas sin extension
                          # (r98): shadow/passwd/gshadow,
                          # .pgpass, .gitmodules (URL con
                          # credencial), .gitconfig,
                          # .dockercfg, .terraformrc,
                          # .my.cnf, kubeconfig o .envrc
                          # pasaban el kit zip, el .pnk y
                          # oldkit aunque el empaquetador
                          # ya vetaba casi todos en
                          # tools.zip.
                          "shadow", "passwd", "gshadow",
                          ".pgpass", ".gitmodules",
                          ".gitconfig", ".dockercfg",
                          ".terraformrc", ".my.cnf",
                          "kubeconfig", ".envrc",
                          # Historial/navegador/clave sin
                          # extension (r99): history,
                          # bookmarks, logins.json,
                          # deploy_key, privkey, password,
                          # id_ed25519_sk o .codex/config
                          # pasaban el kit aunque el
                          # empaquetador ya los vetaba.
                          "history", "bookmarks", "logins.json",
                          "login data", "deploy_key", "privkey",
                          "signing-key", "password", "secret",
                          "id_ed25519_sk", "id_ecdsa_sk", "id_xmss",
                          ".codex", ".claude", ".vault-token",
                          ".bash_history", ".python_history",
                          ".zsh_history",}
# Claves sin extensión o con sufijo (r95): master_key_00,
# titlekey, keyblob, tsec_key o biskey no casaban con
# .keys/.key y viajaban como dato de kit.
PREFIJOS_PROHIBIDOS_KIT = (
    "master_key", "masterkey", "master-key", "titlekey",
    "title_key", "keyblob", "tsec_key", "biskey", "bis_key",
    "console_key", "device_key")
EXTENSIONES_PROHIBIDAS_KIT = (
    ".nsp", ".nsz", ".xci", ".xcz", ".nca", ".ncz", ".nso",
    ".nro", ".nup", ".keys", ".key", ".pem", ".p12", ".minisign",
    # La lista del vendor se queda corta (r91): el ticket
    # (.tik, con la titlekey), su .cert, control.nacp,
    # el .cnmt y cualquier .npdm (solo main.npdm estaba)
    # son datos/clave del juego y pasaban el kit zip, el
    # .pnk y oldkit y se ponían sobre games/<title>; y
    # .elf/.ips/.dll/.exe/.kip y el código Python que no
    # es .py (.pyw/.pyd/.pth) tampoco es dato de kit.
    # El empaquetador y ModKits ya los rechazaban.
    ".tik", ".cert", ".nacp", ".cnmt", ".npdm", ".kip",
    ".elf", ".ips", ".ips32", ".dll", ".exe",
    ".pyw", ".pyd", ".pth",
    # Contenedores/imágenes del juego, scripts y
    # archivos anidados (r94): una RomFS .img, un
    # .sarc/.pack del juego, un .sh/.wasm/.jar o un
    # .zip/.pnk anidado (claves/código/datos dentro,
    # sin que la guarda vea el interior) pasaban el
    # kit zip, el .pnk y oldkit y se ponían sobre
    # games/<title> o quedaban en el árbol instalado,
    # aunque el empaquetador ya vetaba casi todos en
    # tools.zip. El perfil legítimo es tsv/md/txt/
    # bin/toml/spv y el .tsv.gz del manifiesto: el
    # .gz a secas no se veta por eso.
    ".img", ".iso", ".rom", ".wad", ".pak", ".nrr",
    ".sarc", ".pack", ".sh", ".command", ".bat",
    ".cmd", ".ps1", ".wasm", ".jar", ".zip", ".tar",
    ".tgz", ".7z", ".rar", ".pnk", ".apk", ".ipa",
    # Divergencia con el empaquetador (r95): la guarda
    # del kit quedó más corta que _revisar_sensibles y
    # un juego de otra consola (.3ds/.cia/.wbfs/.rvz),
    # un contenedor de clave (.pfx/.gpg/.kdbx), un
    # anidado comprimido (.xz/.bz2/.zst/.dmg/.whl) o
    # código de otro lenguaje (.js/.lua/.php/.scpt,
    # .class/.dex/.a/.o) pasaba el kit zip, el .pnk y
    # oldkit y se ponía sobre games/<title> o quedaba
    # en el árbol instalado, aunque tools.zip ya
    # vetaba casi todos. El perfil legítimo sigue
    # siendo tsv/md/txt/bin/toml/spv y .tsv.gz.
    ".3ds", ".3dsx", ".cia", ".cci", ".cxi", ".nds",
    ".dsi", ".gb", ".gba", ".gbc", ".nes", ".sfc",
    ".smc", ".n64", ".z64", ".v64", ".wbfs", ".rvz",
    ".gcm", ".gcz", ".cso", ".chd", ".nkit", ".wud",
    ".wux", ".rpx", ".dol", ".self", ".sprx", ".vpk",
    ".pbp", ".ciso", ".wia", ".pfx", ".gpg", ".pgp",
    ".asc", ".crt", ".cer", ".der", ".jks",
    ".keystore", ".ppk", ".ovpn", ".kdbx", ".age",
    ".bks", ".p7b", ".pkcs12", ".keytab", ".krb5cc",
    ".jwk", ".xz", ".bz2", ".zst", ".lz4", ".cab",
    ".dmg", ".deb", ".rpm", ".msi", ".appimage",
    ".crx", ".whl", ".egg", ".gem", ".nupkg", ".aab",
    ".xapk", ".apks", ".snap", ".flatpak", ".tbz2",
    ".txz", ".br", ".sz", ".zpaq", ".lzh", ".arj",
    ".ace", ".zoo", ".arc", ".sit", ".hqx", ".js",
    ".mjs", ".cjs", ".ts", ".tsx", ".jsx", ".rb",
    ".pl", ".pm", ".lua", ".php", ".vbs", ".wsf",
    ".hta", ".scpt", ".applescript", ".psm1", ".psd1",
    ".zsh", ".fish", ".ksh", ".csh", ".bash", ".cs",
    ".swift", ".kt", ".kts", ".java", ".class",
    ".dex", ".aar", ".a", ".o", ".obj", ".lib",
    ".res", ".tlb", ".ocx", ".cpl", ".drv", ".efi",
    ".sys", ".com", ".scr", ".lnk", ".url",
    ".desktop", ".service", ".workflow", ".action",
    # Fuente nativa, bundles Apple y lo que quedaba de
    # otra consola/licencia (r96): r95 vetó el código
    # .js/.lua/.cs/.swift pero no el .c/.cpp/.rs/.go/
    # .m/.metal, y un evil.app/Contents/MacOS/evil (el
    # binario sin extensión dentro del bundle), un
    # .pkg/.rap de licencia, un .cue/.xex o un pickle/
    # .db/.token/.mobileprovision pasaban el kit zip,
    # el .pnk y oldkit igual. En tools.zip el .c/.h/
    # .metal es pieza legítima de INCLUIR y no se veta
    # allí; el bundle sí (abajo, en el empaquetador).
    # El perfil legítimo sigue tsv/md/txt/bin/toml/spv
    # y .tsv.gz; .seed/.programs no se tocan.
    ".c", ".h", ".cpp", ".cc", ".cxx", ".c++", ".hpp",
    ".hh", ".hxx", ".h++", ".inc", ".inl", ".ipp",
    ".tpp", ".m", ".mm", ".rs", ".go", ".asm", ".s",
    ".cu", ".cuh", ".zig", ".nim", ".d", ".scala",
    ".sc", ".groovy", ".gradle", ".hs", ".lhs", ".ml",
    ".mli", ".clj", ".cljs", ".cljc", ".ex", ".exs",
    ".erl", ".hrl", ".jl", ".r", ".v", ".sv", ".vhdl",
    ".vhd", ".f90", ".f95", ".for", ".pas", ".dpr",
    ".metal", ".glsl", ".hlsl", ".wgsl", ".vert",
    ".frag", ".geom", ".tesc", ".tese", ".pyx", ".pxd",
    ".pxi", ".ipynb", ".cmake", ".mk", ".bc", ".ll",
    ".def", ".exp", ".pdb", ".ko", ".vxd",
    ".app", ".framework", ".kext", ".xpc", ".appex",
    ".plugin", ".bundle", ".prefpane", ".qlgenerator",
    ".saver", ".component", ".driver", ".dext",
    ".systemextension", ".wdgt", ".xcodeproj",
    ".xcworkspace", ".playground", ".xcplayground",
    ".pkg", ".pup", ".rap", ".rif", ".cetk", ".sfo",
    ".xex", ".xbe", ".cue", ".ccd", ".mds", ".dsk",
    ".adf", ".atr", ".gdi", ".cdi", ".nrg", ".smdh",
    ".mai", ".xcp", ".odex", ".vdex", ".art", ".apkm",
    ".appx", ".msix", ".mpkg", ".edat", ".sdat",
    ".psarc", ".pk3", ".pk4", ".bsp", ".uasset",
    ".umap", ".unity", ".prefab", ".assets",
    ".pickle", ".pkl", ".joblib", ".npy", ".npz",
    ".db", ".sqlite", ".sqlite3", ".sql", ".duckdb",
    ".mdb", ".accdb", ".onnx", ".pt", ".ckpt",
    ".safetensors", ".gguf", ".env", ".token",
    ".agekey", ".mobileprovision",
    ".provisionprofile", ".keychain", ".keychain-db",
    ".cred", ".credentials", ".secret", ".secrets",
    ".passwd", ".auth", ".cookie", ".cookies",
    ".session", ".otp", ".totp", ".mnemonic",
    ".bip39", ".xprv", ".wif", ".keyfile", ".keyring",
    ".jceks", ".cacerts", ".truststore", ".p8", ".p10",
    ".csr", ".crl", ".srl", ".rnd", ".lha", ".lz",
    ".lzo", ".zz", ".z01", ".par2", ".torrent",
    ".aria2", ".crdownload", ".download", ".part",
    ".sparseimage", ".qcow", ".qcow2", ".vdi", ".vhd",
    ".vhdx", ".vmdk", ".ova", ".ovf", ".box", ".hdd",
    ".pvm", ".utm",
    # Activos del juego, media, guardado y config
    # ejecutable (r97): un modelo/textura/audio del
    # juego (.bfres/.bntx/.szs/.byaml/.msbt/.bfstm),
    # su media (.png/.wav/.mp4/.ttf), su guardado
    # (.sav/.srm/.state), un .plist/.mobileconfig/
    # .terminal o un documento/3D (.pdf/.docx/.fbx)
    # pasaban el kit zip, el .pnk y oldkit y se
    # ponian sobre games/<title> o quedaban en el
    # arbol instalado; el activo/media/guardado
    # tambien viajaba en tools.zip/IPA dentro de un
    # perfil. El perfil legitimo sigue tsv/md/txt/
    # bin/toml/spv y .tsv.gz; .seed/.programs no
    # se tocan. En tools.zip no se veta el config
    # generico (.xml/.yaml/.ini/.plist): puede ser
    # pieza de INCLUIR; en el kit no es dato.
    ".bfres", ".bntx", ".szs", ".byaml", ".byml",
    ".msbt", ".msbp", ".bflim", ".bfstm", ".bcstm",
    ".bfsar", ".bfarc", ".bars", ".bwav", ".lopus",
    ".rstb", ".bftex", ".g1t", ".g1m", ".bfcha",
    ".bfcln", ".bffnt", ".bfrsd", ".yaz0", ".tex",
    ".anim", ".png", ".jpg", ".jpeg", ".gif",
    ".webp", ".bmp", ".tga", ".dds", ".ktx",
    ".astc", ".wav", ".mp3", ".ogg", ".flac",
    ".aac", ".opus", ".m4a", ".mp4", ".mov",
    ".mkv", ".webm", ".avi", ".wmv", ".mpg",
    ".mpeg", ".mid", ".midi", ".ttf", ".otf",
    ".woff", ".woff2", ".sav", ".srm", ".state",
    ".save", ".slot", ".dsv", ".duc", ".m3u",
    ".cht", ".eep", ".mpk", ".mcr", ".gci",
    ".plist", ".mobileconfig", ".terminal",
    ".webloc", ".inetloc", ".wflow",
    ".alfredworkflow", ".xml", ".yaml", ".yml",
    ".ini", ".cfg", ".conf", ".properties",
    ".reg", ".inf", ".pdf", ".doc", ".docx",
    ".docm", ".xls", ".xlsx", ".xlsm", ".ppt",
    ".pptx", ".pptm", ".odt", ".epub", ".mobi",
    ".azw3", ".cbz", ".cbr", ".psd", ".ai",
    ".blend", ".fbx", ".gltf", ".glb", ".usdz",
    ".swf", ".air", ".appxbundle", ".msixbundle",
    ".eappx", ".xap", ".unity3d", ".pck",
    # Layout/audio que quedaba, web ejecutable,
    # motor ajeno, retro, archivo, firmware y
    # media/documento que quedaba (r98): el layout
    # .bflyt/.bflan, el audio CRI/Wwise/FMOD
    # (.acb/.awb/.hca/.wem/.bnk/.fsb), la pagina
    # .html/.svg con script, el atajo .shortcut,
    # el contenedor Unreal/Ren'Py/RPG Maker
    # (.utoc/.ucas/.rpa/.rgssad), la ROM retro
    # (.d64/.a26/.fds), el archivo .cpio/.wim, el
    # firmware .hex/.dfu/.ota, el volcado
    # .dmp/.core/.har/.pcap, la foto .heic/.avif,
    # el correo .eml/.mbox/.pst o el 3D
    # .stl/.dae/.skp pasaban el kit zip, el .pnk
    # y oldkit y se ponian sobre games/<title> o
    # quedaban en el arbol instalado; casi todo
    # tambien viajaba en tools.zip/IPA dentro de
    # un perfil. El perfil legitimo sigue tsv/md/
    # txt/bin/toml/spv y .tsv.gz; .seed/.programs
    # no se tocan. En tools.zip no se veta la web
    # (.html/.svg/.css) ni el .log: puede ser
    # fixture de INCLUIR (rewriter_equiv/*); en
    # el kit no es dato de construccion.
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
    # Nintendo/media/secreto/codigo que quedaba
    # (r99): el activo Wii/3DS/Switch
    # (.brres/.bcsar/.sharc/.ainb/.tmd/.wup/.rpl),
    # la imagen/video/audio (.ktx2/.exr/.tiff/
    # .bik/.bk2/.srt/.mod/.spc), la base/secreto
    # (.bios/.enc/.kdb/.wal/.1pux/.vault/.snk) y
    # el codigo/proyecto/archivo (.awk/.coffee/
    # .php3/.phtml/.sln/.xcconfig/.patch/.diff/
    # .ear/.war/.zipx/.chm/.usd/.eot) pasaban el
    # kit zip, el .pnk y oldkit y se ponian sobre
    # games/<title> o quedaban en el arbol
    # instalado; el empaquetador ya vetaba la
    # cara de secreto/codigo clasico y ahora
    # tambien el resto salvo la plantilla web
    # (.jsp/.asp/.erb/.ejs, fixture como la web
    # de r98). El perfil legitimo sigue tsv/md/
    # txt/bin/toml/spv y .tsv.gz; .dat/.gz a
    # secas siguen residual declarado (r96).
    ".bfgrp", ".sharc", ".sharcb", ".bphcl", ".ainb", ".baev", ".bxml",
    ".brres", ".bres", ".brmdl", ".brtex", ".brlan", ".brlyt", ".brseq",
    ".brbnk", ".brwar", ".rwav", ".rseq", ".rbnk", ".rwar", ".rlyt",
    ".rlan", ".rfnt", ".rres", ".rmdl", ".rtex", ".szp", ".yaz", ".tmd",
    ".icn", ".bnr", ".bcsar", ".bcfnt", ".bclim", ".bcres", ".bctex",
    ".bclyt", ".bclan", ".cfa", ".3dz", ".wua", ".wuhb", ".wup", ".rpl",
    ".zso", ".trp", ".xdbf", ".gpd", ".stfs", ".xiso", ".ktx2", ".basis",
    ".exr", ".hdr", ".tiff", ".tif", ".jp2", ".jxl", ".qoi", ".pcx",
    ".xbm", ".xpm", ".ppm", ".pgm", ".pbm", ".pnm", ".dng", ".cr2", ".nef",
    ".arw", ".psb", ".xcf", ".kra", ".ora", ".sai", ".bik", ".bk2", ".roq",
    ".mve", ".pss", ".sfd", ".fev", ".aax", ".m4b", ".m4p", ".ra", ".rm",
    ".voc", ".gsm", ".mmf", ".srt", ".ass", ".vtt", ".f4v", ".m2ts",
    ".mts", ".vob", ".asf", ".rmvb", ".mod", ".xm", ".it", ".s3m", ".spc",
    ".bios", ".enc", ".encrypted", ".kdb", ".wal", ".shm", ".journal",
    ".ldf", ".mdf", ".ndf", ".dd", ".mem", ".sst", ".ldb", ".sdf", ".dbf",
    ".ccache", ".1pux", ".psafe3", ".kirbi", ".vault", ".wallet",
    ".apikey", ".creds", ".hmac", ".rsa", ".ecdsa", ".ed25519", ".priv",
    ".private", ".p7", ".p7c", ".p7m", ".p7r", ".p7s", ".pkcs7", ".pkcs8",
    ".x509", ".certificate", ".snk", ".mar", "history", ".awk", ".bas",
    ".coffee", ".php3", ".php4", ".php5", ".phps", ".phtml", ".jsp",
    ".asp", ".aspx", ".erb", ".ejs", ".sln", ".slnx", ".xcconfig",
    ".ninja", ".ld", ".patch", ".diff", ".map", ".dwp", ".ear", ".war",
    ".zipx", ".uha", ".pea", ".dar", ".lzx", ".kgb", ".alz", ".gadget",
    ".scf", ".shb", ".shs", ".vbe", ".jse", ".wsh", ".application",
    ".xbap", ".vsix", ".snupkg", ".chm", ".lit", ".opf", ".fb2", ".djvu",
    ".xps", ".oxps", ".prc", ".azw", ".cbt", ".usd", ".shp", ".shx",
    ".prj", ".eot", ".ttc", ".dfont", ".fon", ".fnt", ".bdf", ".pcf",
    ".props", ".targets", ".fsx", ".fsi", ".fsproj", ".vbproj",
    # Evento Nintendo, firmware Apple, disco, extension
    # de navegador, playlist/subtitulo, documento y
    # proyecto que quedaba (r100): un .bfevfl/.blarc/
    # .gma/.vdf, un .ipsw/.sparsebundle/.daa, un
    # .xpi/.safariextz, un .m3u8/.idx/.sub, un
    # .rst/.org/.bib o un .cts/.tf/.nix/.vcxproj
    # pasaban el kit zip, el .pnk y oldkit y se
    # ponian sobre games/<title> o quedaban en el
    # arbol instalado; el empaquetador ya vetaba
    # .dem/.sub y ahora tambien el resto salvo
    # .lock (packer/*.lock es INCLUIR legitimo).
    # El perfil legitimo sigue tsv/md/txt/bin/
    # toml/spv y .tsv.gz; .dat/.gz/.json/.csv
    # siguen residual declarado, no dato vetado.
    ".bfevfl", ".bfevtm", ".blarc", ".bfseq", ".gma", ".vdf", ".grf", ".dem", ".ipsw", ".ipcc", ".sparsebundle", ".daa", ".uif", ".toast", ".cdr", ".xpi", ".safariextz", ".oex", ".nex", ".msp", ".mst", ".msm", ".m3u8", ".pls", ".idx", ".sub", ".nfo", ".diz", ".rmd", ".qmd", ".org", ".adoc", ".rst", ".sty", ".cls", ".bib", ".dtx", ".cts", ".tf", ".hcl", ".nix", ".lock", ".opvault", ".agilekeychain", ".vcxproj", ".wixproj", ".wxs", ".wxi", ".suo", ".ipch", ".tlog", ".pch", ".gch", ".ilk", ".rc",)


# Índices de la guarda de nombres (r143-08.12): probar cada
# prefijo por punto contra las ~1031 extensiones era
# cuadrático con un nombre artesanal de 512 bytes lleno de
# puntos (6,2 ms por entrada medidos; 4096 entradas, ~25 s
# reteniendo la colocación). Casi toda extensión empieza
# por punto y ninguna trae otro punto dentro, así que una
# extensión solo puede casar empezando en un punto del
# nombre y acabando en otro punto o al final: basta probar
# esos candidatos (longitudes ≤17) en un conjunto. La única
# sin punto inicial («history») se prueba aparte, y los
# nombres exactos solo en prefijos no más largos que el
# nombre prohibido más largo. Misma semántica que
# prefijos × extensiones, verificada por equivalencia.
_EXT_KIT = frozenset(EXTENSIONES_PROHIBIDAS_KIT
                     + (".py", ".pyc", ".so", ".dylib"))
_EXT_KIT_LARGOS = sorted({len(e) for e in _EXT_KIT
                          if e.startswith(".")
                          and "." not in e[1:]})
_EXT_KIT_SIN_PUNTO = tuple(e for e in _EXT_KIT
                           if not e.startswith(".")
                           or "." in e[1:])
_NOMBRE_KIT_MAX = max(len(n) for n in NOMBRES_PROHIBIDOS_KIT)


def _componente_prohibido_kit(pelada):
    """Nombres/extensiones prohibidos en un componente ya
    pelado, sin el producto prefijos × extensiones."""
    # Puntos por find (r160-08.8): enumerate
    # recorría el componente entero en Python
    # (hasta 512) por entrada del kit también
    # sin ningún punto, que es lo normal; find
    # en C da los mismos índices.
    puntos = []
    desde = pelada.find(".")
    while desde >= 0:
        puntos.append(desde)
        desde = pelada.find(".", desde + 1)
    # Nombre exacto en un prefijo por punto o entero: un
    # prefijo más largo que todo nombre prohibido no casa.
    for i in puntos:
        if i > _NOMBRE_KIT_MAX:
            break
        if pelada[:i] in NOMBRES_PROHIBIDOS_KIT:
            return True
    if len(pelada) <= _NOMBRE_KIT_MAX \
            and pelada in NOMBRES_PROHIBIDOS_KIT:
        return True
    # Extensión con punto inicial: empieza en un punto y
    # acaba en otro punto o al final del componente.
    # Sin slice por candidato (r196-08.8):
    # candidato[1:] copiaba y reescaneaba
    # por largo probado y pelada[:i]
    # copiaba el prefijo por punto, por
    # entrada del kit. El segundo punto
    # es el siguiente de la lista: el
    # candidato lo trae si cae antes de
    # fin, y endswith con fin mira el
    # mismo prefijo sin copiarlo.
    for indice, d in enumerate(puntos):
        siguiente = puntos[indice + 1] \
            if indice + 1 < len(puntos) else -1
        for largo in _EXT_KIT_LARGOS:
            fin = d + largo
            if fin > len(pelada):
                break
            if 0 <= siguiente < fin:
                # Todo candidato más largo desde este
                # punto también trae ese segundo punto y
                # ninguna extensión con punto lo trae.
                break
            candidato = pelada[d:fin]
            if candidato in _EXT_KIT and (
                    fin == len(pelada) or pelada[fin] == "."):
                return True
    # Sin punto inicial («history»): puede acabar en un
    # prefijo por punto sin empezar en un punto.
    if _EXT_KIT_SIN_PUNTO:
        for i in puntos:
            if pelada.endswith(_EXT_KIT_SIN_PUNTO, 0, i):
                return True
        if pelada.endswith(_EXT_KIT_SIN_PUNTO):
            return True
    return False


def _es_modulo_exefs(pelada):
    # main/rtld/sdk/subsdkN sin extensión son los módulos
    # NSO del exefs (el código del juego tal cual): la
    # guarda por extensión no los veía y un kit los ponía
    # sobre games/<title>, oldkit los metía en profile/
    # del .pnk y el empaquetador los dejaba viajar en
    # tools.zip (r92). Solo el componente final: una
    # carpeta sdk/ o main/ con tablas es dato de perfil.
    return pelada in ("main", "rtld", "sdk") or (
        pelada.startswith("subsdk")
        and bool(_RE_SUBSDK.fullmatch(pelada)))


def _nombre_prohibido_kit(nombre, es_carpeta=False):
    """Claves/código/datos del juego por componente, no solo
    por el nombre final exacto (r89): «prod.keys »,
    «prod.keys.», «prod.keys/datos», «prod.keys.txt» y
    «evil.py » pasaban la guarda de base/endswith y el
    archivo se conservaba en el kit fijado y se ponía
    sobre herramientas/games/<title>. casefold, no lower:
    en APFS ſ es s (prod.keyſ es prod.keys). Prefijos por
    punto como _revisar_sensibles del empaquetador. La
    tilde de backup tampoco disfraza (r90): «prod.keys~»,
    «evil.py~» y «juego.nsp~» pasaban aquí y en oldkit
    aunque el empaquetador ya pelaba «~»."""
    # Una sola partición (r151-08.8): se
    # hacía replace+split dos veces y el
    # último componente se plegaba dos veces
    # (módulo exefs y bucle), por entrada del
    # kit y archivo del árbol fijado. Los
    # componentes vacíos no casan con nada.
    # Sin lista de peladas (r154-08.10):
    # componentes y peladas eran dos listas
    # por entrada del kit y archivo del
    # árbol fijado, y el módulo exefs se
    # miraba antes del bucle. Mismo
    # veredicto en una pasada: el módulo
    # solo cuenta en el último componente
    # y cualquier True vale igual venga
    # del módulo o del bucle.
    # Componentes sin lista (r160-08.8):
    # replace+split asignaban la ruta entera
    # y la lista de componentes por entrada
    # del kit (4 096) y archivo fijado. Se
    # recorren los tramos no vacíos entre
    # «/» y «\\» con find; el último tramo
    # no vacío es el componente final, como
    # con la lista. Mismo veredicto.
    fin_ultimo = len(nombre)
    while fin_ultimo > 0 \
            and nombre[fin_ultimo - 1] in "/\\":
        fin_ultimo -= 1
    inicio_ultimo = max(
        nombre.rfind("/", 0, fin_ultimo),
        nombre.rfind("\\", 0, fin_ultimo)) + 1
    desde = 0
    while desde < len(nombre):
        corte = len(nombre)
        for sep in ("/", "\\"):
            hallado = nombre.find(sep, desde)
            if 0 <= hallado < corte:
                corte = hallado
        componente = nombre[desde:corte]
        es_ultimo = desde == inicio_ultimo
        desde = corte + 1
        if not componente:
            continue
        # Sin casefold si ya es ASCII en
        # minúsculas (r196-08.9): copiaba
        # cada componente por entrada del
        # kit, que es lo normal; en ASCII
        # sin mayúscula el casefold es la
        # identidad y con no ASCII o
        # mayúscula manda el de siempre.
        pelada = componente.rstrip(" .~") \
            if componente.isascii() \
            and not _RE_MAYUS.search(componente) \
            else componente.casefold().rstrip(" .~")
        if es_ultimo and not es_carpeta \
                and _es_modulo_exefs(pelada):
            return True
        # Carpeta romfs/exefs/firmware (r95): el árbol
        # de datos/código del juego o del firmware con
        # .bin/.txt dentro no casaba con ninguna
        # extensión y se ponía entero sobre
        # games/<title>. Solo como carpeta: el
        # romfs.tsv del perfil sigue pasando (su
        # componente no es «romfs» a secas).
        if pelada in ("romfs", "exefs", "firmware"):
            return True
        if pelada.startswith(PREFIJOS_PROHIBIDOS_KIT):
            return True
        if _componente_prohibido_kit(pelada):
            return True
    return False

def _revisar_entrada_zip(info, nombre):
    """Una entrada de kit que no es un archivo de datos normal no
    entra: symlink/dispositivo (su contenido es una ruta, y al
    desempaquetar en otro sitio se convierte en enlace), cifrada,
    con controles que forjan líneas de progreso/[RED] en el log, o
    con una ruta que no cabe en el formato .pnk (512 bytes)."""
    tipo = (info.external_attr >> 16) & 0o170000
    if tipo and tipo not in (0o100000, 0o040000):
        raise Error(f"el kit trae una entrada que no es un archivo "
                    f"de datos ({nombre!r}): rechazado")
    if info.flag_bits & 0x1:
        raise Error("el kit viene cifrado: no se puede comprobar, rechazado")
    # Largo en caracteres primero (r152-08.9):
    # cada carácter da al menos un byte, así
    # que >512 ya pasa el tope sin codificar
    # ni recorrer controles de un nombre de
    # hasta 64 KiB por entrada. Mismo error.
    if len(nombre) > 512 or not _sin_controles(nombre) \
            or len(nombre.encode()) > 512:
        raise Error("el kit trae una ruta con caracteres de control "
                    "o demasiado larga: rechazado")
    # Solo stored/deflate, como el desempaquetador C de tools.zip:
    # bzip2/lzma de zipfile reservan el diccionario que declare
    # la cabecera (hasta ~1,5 GB en lzma) antes de descomprimir
    # un byte, y el tope de salida no llegaba a mandar.
    if info.compress_type not in (zipfile.ZIP_STORED,
                                  zipfile.ZIP_DEFLATED):
        raise Error("el kit trae una entrada comprimida con un "
                    "método que no es stored/deflate: rechazado")
    if _nombre_prohibido_kit(nombre,
                             es_carpeta=nombre.endswith("/")):
        raise Error("el kit trae claves, código o datos del "
                    f"juego ({nombre}): un kit es solo datos "
                    "de construcción, rechazado")


def _leer_entrada_zip(z, info, que):
    """Una entrada entera en trozos contra lo declarado: z.read()
    se comía en RAM todo lo que la entrada descomprimiera antes de
    mirar el CRC, aunque el directorio central declarara 10 bytes."""
    trozos, leidos = [], 0
    try:
        with z.open(info) as entrada:
            # Trozos pequeños: read(1 MiB) descomprime y comprueba
            # el CRC de todo el trozo antes de devolver nada.
            while trozo := entrada.read(1 << 16):
                leidos += len(trozo)
                if leidos > info.file_size:
                    raise Error(f"{que} descomprime a más de lo que "
                                "declara: rechazado")
                trozos.append(trozo)
        if leidos != info.file_size:
            # Declarado mayor que lo que el deflate da (CRC
            # casando con lo corto): lo leído no es la entrada
            # que el directorio central promete.
            raise Error(f"{que} trae una entrada truncada: "
                        "rechazado")
    except Error:
        raise
    except Exception as e:
        raise Error(f"{que} trae una entrada que no se puede leer "
                    f"({type(e).__name__}): rechazado") from None
    return b"".join(trozos)


def _limpiar_dir(ruta, que):
    """Borra una carpeta de staging entera o falla: con
    ignore_errors, un borrado a medias dejaba archivos del kit
    anterior mezclados con el nuevo en el mismo staging."""
    # Un lstat (r189-08.4): is_symlink,
    # exists y dos is_dir eran hasta
    # cuatro stat por limpieza (miles en
    # conversión/poda) y exists+is_symlink
    # dos más al comprobar. El modo del
    # lstat dice lo mismo: enlace o no
    # carpeta se desvincula, carpeta se
    # borra entera y ausente no se toca.
    try:
        try:
            modo = os.lstat(ruta).st_mode
        except OSError:
            modo = None
        if modo is not None and not stat.S_ISDIR(modo):
            ruta.unlink()
        elif modo is not None:
            shutil.rmtree(ruta)
    except OSError as e:
        raise Error(f"no se pudo limpiar {que} ({type(e).__name__}): "
                    "vuelve a construir") from None
    if _lexists(ruta):
        raise Error(f"no se pudo limpiar {que}: vuelve a construir")


def _fsync_dir(ruta):
    fd = os.open(ruta, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def _paseo(raiz, estricto=False):
    """Archivos y carpetas bajo raiz en orden determinista sin
    materializar el árbol entero ni recursión: sorted(rglob) de
    un RomFS era una lista de Path de decenas de MB y os.walk/
    rglob recursivos morían con RecursionError en un árbol
    plantado de miles de niveles. Pila explícita, una carpeta
    cada vez; los enlaces se nombran pero no se desciende por
    ellos. Con estricto, una carpeta ilegible es error (el
    fsync no puede saltársela y dar el árbol por sincronizado)."""
    pila = [Path(raiz)]
    while pila:
        carpeta = pila.pop()
        try:
            with os.scandir(carpeta) as it:
                entradas = sorted(it, key=lambda e: e.name)
        except OSError as e:
            if estricto:
                raise Error("no se pudo recorrer una carpeta "
                            f"({type(e).__name__}): vuelve a "
                            "construir") from None
            continue
        subcarpetas = []
        for entrada in entradas:
            ruta = Path(entrada.path)
            yield ruta
            try:
                if entrada.is_dir(follow_symlinks=False):
                    subcarpetas.append(ruta)
            except OSError:
                if estricto:
                    raise Error("no se pudo recorrer una carpeta: "
                                "vuelve a construir") from None
        pila.extend(reversed(subcarpetas))


def _relativo_posix(f, carpeta, prefijo=None):
    """Relativo POSIX de f bajo carpeta por corte de prefijo
    (r171-08.1): relative_to reconstruía las partes de ambas
    rutas y as_posix copiaba el resultado por archivo en los
    sellos/digests de árboles de miles. _paseo nombra cada
    entrada como carpeta + separador + resto, así que el
    corte da el mismo relativo; si el prefijo no casa tal
    cual (carpeta «.»), manda relative_to de siempre."""
    if prefijo is None:
        base = str(carpeta)
        prefijo = base if base.endswith("/") else base + "/"
    texto = str(f)
    if texto.startswith(prefijo):
        return texto[len(prefijo):]
    return f.relative_to(carpeta).as_posix()


def _prefijo_carpeta(carpeta):
    base = str(carpeta)
    return base if base.endswith("/") else base + "/"


def _resumen_arbol(raiz):
    """(hay_enlace, hay_no_archivo, total) en un solo paseo
    (r170-08.1/08.2): el perfil incluido se recorría tres
    veces (enlace, tipo y tamaño) y el destino del respaldo
    dos, ordenando cada carpeta y statando cada entrada en
    cada paseo. Un lstat por entrada; solo el enlace paga
    el stat que sigue, para el mismo veredicto de tipo y
    el mismo total que is_dir/is_file/stat daban."""
    hay_enlace = hay_no_archivo = False
    total = 0
    for f in _paseo(raiz):
        try:
            datos = f.lstat()
        except OSError:
            hay_no_archivo = True
            continue
        modo = datos.st_mode
        if stat.S_ISLNK(modo):
            hay_enlace = True
            try:
                seguir = f.stat()
            except OSError:
                hay_no_archivo = True
                continue
            if stat.S_ISREG(seguir.st_mode):
                total += seguir.st_size
            elif not stat.S_ISDIR(seguir.st_mode):
                hay_no_archivo = True
        elif stat.S_ISREG(modo):
            total += datos.st_size
        elif not stat.S_ISDIR(modo):
            hay_no_archivo = True
    return hay_enlace, hay_no_archivo, total


def _fsync_arbol(ruta):
    """fsync de cada archivo y carpeta: el rename de la completa
    sin fsync resucitaba la importación anterior tras un corte,
    con entradas-aplicadas (con fsync) apuntando a la misma ruta."""
    if ruta.is_symlink():
        raise Error("la importación completa trae un enlace: "
                    "vuelve a construir")
    if ruta.is_file():
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise Error("la importación completa trae algo "
                            "que no es un archivo: vuelve a "
                            "construir")
            os.fsync(fd)
        finally:
            os.close(fd)
        return
    if not ruta.is_dir():
        raise Error("la importación completa trae algo que no "
                    "es un archivo: vuelve a construir")
    # Sin sorted(rglob) dos veces: el orden del fsync no manda y
    # la lista entera de un directo con cien mil archivos era
    # memoria y tiempo en cada importación.
    carpetas = []
    for f in _paseo(ruta, estricto=True):
        # Un lstat por entrada (r169-08.3):
        # is_symlink/is_dir/is_file eran tres
        # stat por archivo (cien mil en un
        # directo). Mismo veredicto por modo.
        try:
            modo = f.lstat().st_mode
        except OSError:
            raise Error("la importación completa trae algo "
                        "que no es un archivo: vuelve a "
                        "construir") from None
        if stat.S_ISLNK(modo):
            raise Error("la importación completa trae un enlace: "
                        "vuelve a construir")
        if stat.S_ISDIR(modo):
            carpetas.append(f)
        elif stat.S_ISREG(modo):
            fd = os.open(f, os.O_RDONLY
                         | getattr(os, "O_NONBLOCK", 0)
                         | getattr(os, "O_NOFOLLOW", 0))
            try:
                if not stat.S_ISREG(os.fstat(fd).st_mode):
                    raise Error("la importación completa trae algo "
                                "que no es un archivo: vuelve a "
                                "construir")
                os.fsync(fd)
            finally:
                os.close(fd)
        else:
            # Un FIFO/dispositivo se saltaba en silencio y la
            # completa se renombraba como buena con él dentro.
            raise Error("la importación completa trae algo que no "
                        "es un archivo: vuelve a construir")
    # Profundidad por separadores (r171-08.10):
    # len(d.parts) reconstruía la tupla de
    # componentes por carpeta (cien mil en
    # un directo); bajo la misma raíz, más
    # separadores es más profundo y el
    # orden entre iguales no cambia.
    for f in sorted(carpetas,
                    key=lambda d: str(d).count("/"),
                    reverse=True):
        _fsync_dir(f)
    _fsync_dir(ruta)


class _ZipArchivo(zipfile.ZipFile):
    """ZipFile sobre un descriptor ya validado: al cerrar el
    zip se cierra también el archivo que lo sostiene."""
    def __init__(self, archivo):
        self._archivo_base = archivo
        super().__init__(archivo)

    def close(self):
        try:
            super().close()
        finally:
            self._archivo_base.close()


def _abrir_zip(ruta, que):
    # El tope de entradas se mira en el EOCD ANTES de que
    # zipfile parsee el directorio central: un kit de 64 MB con
    # un millón de entradas mínimas se comía la RAM en infolist
    # antes de poder rechazarlo por pasar de 4096.
    # Una sola apertura sin seguir enlaces ni bloquear: abrir
    # por nombre dos veces (prechequeo y ZipFile) colgaba con
    # un FIFO plantado, seguía un enlace y dejaba ventana para
    # sustituir el archivo entre el prechequeo y el parseo.
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
    except OSError as e:
        raise Error(f"{que} no se puede abrir "
                    f"({type(e).__name__}): no se usa") from None
    archivo = os.fdopen(fd, "rb")
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Error(f"{que} no es un archivo regular: no se usa")
        tamano = os.fstat(fd).st_size
        cola = min(tamano, 22 + 65536)
        archivo.seek(tamano - cola)
        datos = archivo.read(cola)
        # TODOS los candidatos EOCD cuyo comentario casa: parar
        # en el primero desde el final dejaba que un EOCD falso
        # dentro del comentario, declarando una entrada,
        # tapara el real con más de 4096 y zipfile parseaba el
        # directorio central entero antes del rechazo.
        # Y el declarado no manda: un EOCD que declara 4096
        # entradas con 300 000 mínimas en un directorio de
        # 13 MiB (bajo el tope de 16) hacía que zipfile, que
        # recorre el directorio sin mirar la cuenta, las
        # parseara todas antes del rechazo de abajo (r63).
        # Se cuentan las reales del candidato que zipfile va
        # a usar (el último exacto), cabecera a cabecera y
        # sin cargar el directorio en RAM. Sin candidato
        # exacto tampoco se abre: un byte tras el EOCD
        # saltaba este prechequeo entero y zipfile parseaba
        # igual, mientras el desempaquetador C exige el EOCD
        # al final exacto.
        candidato = None
        for i in range(len(datos) - 22, -1, -1):
            if datos[i:i + 4] == b"PK\x05\x06" and \
                    i + 22 + struct.unpack_from("<H", datos, i + 20)[0] \
                    == len(datos):
                entradas = struct.unpack_from("<H", datos, i + 10)[0]
                tam_cd = struct.unpack_from("<I", datos, i + 12)[0]
                if entradas > MAX_ENTRADAS_ZIP \
                        or tam_cd > (16 << 20):
                    raise Error(f"{que} trae más de "
                                f"{_numero_es(MAX_ENTRADAS_ZIP)} entradas: "
                                "rechazado")
                if candidato is None:
                    candidato = (tamano - cola + i, tam_cd)
        if candidato is None:
            raise Error(f"{que} no es un zip legible "
                        "(sin fin de directorio al final): "
                        "no se usa")
        eocd, tam_cd = candidato
        # zipfile no usa el último exacto: _EndRecData busca
        # la ÚLTIMA firma PK0506 aunque su comentario no
        # case, y _EndRecData64 sigue el localizador ZIP64
        # aunque el EOCD normal declare 1 entrada. Un falso
        # EOCD en el comentario (o un ZIP64 con el normal
        # pequeño) apuntaba a un directorio de cientos de
        # miles de entradas y zipfile lo parseaba entero en
        # RAM antes del rechazo de abajo, saltándose el
        # conteo de arriba (r86). Sin comentario, zipfile
        # usa el EOCD final tal cual y la firma anterior en
        # el directorio no manda. Un kit de esta app (≤64 MB,
        # ≤4096 entradas) nunca necesita ZIP64.
        if eocd != tamano - 22 and datos.rfind(b"PK\x05\x06") \
                != eocd - (tamano - cola):
            raise Error(f"{que} no es un zip legible "
                        "(fin de directorio falso en el "
                        "comentario): no se usa")
        if eocd >= 20:
            archivo.seek(eocd - 20)
            localizador = archivo.read(20)
            if len(localizador) == 20 and \
                    localizador[:4] == b"PK\x06\x07":
                disco, _rel, discos = struct.unpack_from(
                    "<IQI", localizador, 4)
                if disco == 0 and discos <= 1:
                    raise Error(f"{que} viene en ZIP64, que "
                                "un kit de esta app no "
                                "necesita: rechazado")
        if tam_cd > eocd:
            raise Error(f"{que} no es un zip legible "
                        "(directorio fuera del archivo): "
                        "no se usa")
        # El tramo entero de una vez
        # (r182-08.9): seek+read(46) por
        # entrada eran hasta 4 096
        # syscalls por kit abierto.
        # tam_cd ya viene juzgado
        # (<=16 MiB) arriba; mismo conteo
        # y mismo rechazo por exceso.
        archivo.seek(eocd - tam_cd)
        directorio = archivo.read(tam_cd)
        pos, contadas = 0, 0
        while pos < tam_cd:
            if tam_cd - pos < 46 \
                    or pos + 46 > len(directorio) \
                    or directorio[pos:pos + 4] \
                    != b"PK\x01\x02":
                break
            largos = struct.unpack_from(
                "<HHH", directorio, pos + 28)
            pos += 46 + sum(largos)
            if pos > tam_cd:
                break
            contadas += 1
            if contadas > MAX_ENTRADAS_ZIP:
                raise Error(f"{que} trae más de "
                            f"{_numero_es(MAX_ENTRADAS_ZIP)} entradas: "
                            "rechazado")
        archivo.seek(0)
        z = _ZipArchivo(archivo)
    except Error:
        archivo.close()
        raise
    except (zipfile.BadZipFile, OSError, UnicodeDecodeError) as e:
        archivo.close()
        raise Error(f"{que} no es un zip legible ({type(e).__name__}): "
                    "no se usa") from None
    # filelist, no infolist() (r155-08.8):
    # infolist copia la lista de entradas
    # (hasta 4 096) en cada llamada, y se
    # pedía al abrir y otra vez al extraer
    # o colocar. Mismo orden y objetos.
    if len(z.filelist) > MAX_ENTRADAS_ZIP:
        z.close()
        raise Error(f"{que} trae más de {_numero_es(MAX_ENTRADAS_ZIP)} entradas: rechazado")  # r265-08.2
    # Nombre sin el flag UTF-8 (bit 11) (r237-08.1):
    # zipfile lo decodifica cp437 y el lector Swift
    # exige UTF-8 estricto sin mirar el flag, así el
    # mismo zip se colocaba aquí con un nombre
    # («caf\x82» como «café») y se rechazaba entero o
    # se leía con otro en Swift. Manda el juicio de
    # Swift: los bytes crudos (el cp437 de zipfile
    # vuelto a codificar) tienen que ser UTF-8
    # estricto y ese es el nombre que se juzga y se
    # coloca; si no lo son, el zip entero fuera.
    renombradas = False
    for info in z.filelist:
        if info.flag_bits & 0x800 \
                or info.filename.isascii():
            continue
        try:
            info.filename = info.filename.encode(
                "cp437").decode("utf-8")
        except (UnicodeEncodeError,
                UnicodeDecodeError):
            z.close()
            raise Error(f"{que} trae una entrada cuyo "
                        "nombre no es UTF-8: rechazado") \
                from None
        renombradas = True
    if renombradas:
        # NameToInfo con los nombres ya juzgados,
        # último gana como en zipfile.
        z.NameToInfo = {info.filename: info
                        for info in z.filelist}
    return z


# Sufijos PLAY una vez (r189-08.5): el
# conjunto se construía en cada kit
# extraído. Mismos sufijos.
_PLAY_KIT = frozenset(
    {".profile.bin", ".seed", ".programs"})


def _extraer_kit(zip_ruta, destino, title, firmado):
    """Kit zip -> destino/ con las reglas del original: solo datos
    (un .py = rechazo), sin rutas que salgan, topes de tamaño, y
    patches.tsv de un kit sin firmar solo si es byte a byte el de la
    app (lo comprueba quien llama con `firmado`).

    Se conserva todo lo que el kit trae de este juego, como en el
    original (Kits.java): dm/games/<title>/… (o games/<title>/…) en
    destino/games/<title>/, los archivos de juego
    profiles/<title>.profile.bin/.seed/.programs en
    destino/profiles/ y el manifiesto kit.tsv en destino/kit.tsv.
    Antes los dos últimos se saltaban y etapa_terminar no tenía de
    dónde sacar profile.bin/seed.bin/programs.bin ni el registro
    del kit. Lo de otro juego se sigue saltando."""
    # Destino limpio: sin esto, un patches.tsv/profile.bin del kit
    # anterior sobrevivía a un kit nuevo que ya no lo trae.
    _limpiar_dir(destino, "la carpeta del kit")
    destino.mkdir(parents=True, exist_ok=True)
    total = 0
    # Sufijos de los archivos de juego en profiles/ (Kits.java PLAY).
    play = _PLAY_KIT
    vistos = set()
    padres_creados = set()  # r158-08.9, como en _colocar_pnk
    huellas = {}        # nombre en el zip -> sha256 de lo extraído
    filas_file = None   # filas file de kit.tsv, si las trae
    with _abrir_zip(zip_ruta, "el kit") as z:
        for info in z.filelist:
            # Sin convertir \\ en /: el original lee el nombre
            # tal cual (separador ZIP es /) y un
            # games\\<title>\\patches.tsv colocado como el
            # patches comprobado no es el archivo que el
            # kit.tsv/filas file nombran. Igual que el .pnk.
            nombre = info.filename
            _revisar_entrada_zip(info, nombre)
            # Sin partir cada nombre (r163-08.1):
            # split + lista se pagaban por entrada
            # (hasta 4 096), también en carpetas y
            # código rechazado que no llegan a usar
            # las partes. «..» como componente se
            # mira por bordes, igual que en la lista.
            if nombre == ".." or nombre.startswith("../") \
                    or nombre.endswith("/..") \
                    or "/../" in nombre \
                    or nombre.startswith("/") \
                    or "\\" in nombre:
                raise Error(f"kit con ruta insegura: {nombre}")
            # Sufijo por la cola (r152-08.6):
            # rstrip+casefold copiaban y
            # plegaban el nombre entero (512)
            # por entrada para mirar ≤6
            # caracteres; el plegado es por
            # carácter, así que la cola de 8
            # del nombre sin barras finales
            # acaba igual que el entero.
            # Cola sin rstrip entero (r160-08.9):
            # rstrip("/") copiaba el nombre (512)
            # por entrada para mirar 8 caracteres.
            fin_nombre = len(nombre)
            while fin_nombre > 0 \
                    and nombre[fin_nombre - 1] == "/":
                fin_nombre -= 1
            if nombre[max(0, fin_nombre - 8):fin_nombre] \
                    .casefold().endswith(
                    (".py", ".pyc", ".so", ".dylib")):
                raise Error(f"el kit trae código ({nombre}): un kit es solo datos, rechazado")
            if nombre.endswith("/"):
                continue
            partes = [p for p in nombre.split("/")
                      if p not in ("", ".")]
            # Prefijos del formato: dm/games/<title>/… o games/<title>/…
            # Por índice (r189-08.5): los dos
            # cortes partes[:2] y las listas
            # literales se construían por
            # entrada del zip (hasta 4 096).
            # Mismo recorte.
            if len(partes) >= 2 and partes[0] == "dm" \
                    and partes[1] in ("games", "profiles"):
                partes = partes[1:]
            # Es kit.tsv y base, una vez
            # (r173-08.10): partes == ["kit.tsv"]
            # construia y comparaba la lista
            # tres veces por entrada del zip
            # (hasta 4 096) y partes[-1] se
            # releia tres veces para la base
            # plegada. Mismos veredictos.
            es_kit_tsv = len(partes) == 1 \
                and partes[0] == "kit.tsv"
            if es_kit_tsv:
                pass                    # el manifiesto, tal cual
            elif len(partes) == 2 and partes[0] == "profiles" \
                    and _es_titulo(partes[1][:len(title)], title) \
                    and (sufijo_play := partes[1][len(title):]
                         .casefold()) in play:
                # Nombre canónico: title ID en mayúsculas y sufijo
                # en minúsculas, venga como venga en el zip.
                # Sufijo plegado una vez (r152-08.6).
                partes = ["profiles", title + sufijo_play]
            elif len(partes) >= 3 and partes[0] == "games" \
                    and _es_titulo(partes[1], title):
                partes[1] = title
            elif not firmado:
                # Sin firmar, el original (unsignedInfo) rechaza
                # todo archivo que no sea de este juego: saltarlo
                # en silencio dejaba pasar un kit de otro juego
                # (o con archivos ajenos) como si fuera el suyo.
                raise Error(f"el kit sin firmar trae un archivo que "
                            f"no es de {title} ({nombre}): rechazado")
            else:
                continue
            # Duplicado exacto o solo distinto en mayúsculas: en
            # APFS es el mismo archivo y el segundo pisaba al
            # primero ya comprobado (patches.tsv incluido).
            clave_destino = _clave_ruta("/".join(partes))
            if clave_destino in vistos:
                raise Error(f"el kit repite {nombre}: rechazado")
            vistos.add(clave_destino)
            total += info.file_size
            if total > MAX_DESCOMPRIMIDO:
                raise Error("el kit descomprime a más de 256 MB: rechazado")
            # Lo que se lee entero o se compara byte a byte tiene el
            # tope del original: un kit.tsv/game.tsv de 200 MB se
            # comía la RAM antes de poder rechazarlo.
            # Sin firmar, cada archivo del kit tiene el tope del
            # original (unsignedInfo: each file at most MAX_HELD),
            # salvo las tablas .tsv de datos: la mayor real del
            # catálogo (shader_map de 0100AD80208A8000, 24,5 MB)
            # pasaba de MAX_HELD y su kit local sin firmar se
            # rechazaba aunque el firmado y el .pnk del mismo
            # juego sí entraban. Aquí se extrae en streaming y
            # luego se hashea/lee por líneas, no entero en RAM;
            # el tope de tabla es el de oldkit (64 MB) y el total
            # sigue en 256 MB.
            # Base plegada una vez y solo si
            # puede casar (r152-08.6): eran
            # tres casefold de la base entera
            # por entrada; .tsv se mira en la
            # cola de 8 y game/patches solo
            # caben en ≤11 (el plegado no
            # acorta).
            # Solo si puede mandar (r160-08.9):
            # firmado y dentro del tope, la base
            # plegada no decide nada (es_tabla ya
            # solo manda sin firmar, r159-08.9) y
            # se plegaba igual por entrada.
            base = partes[-1]
            base_plegada = base.casefold() \
                if len(base) <= 11 and (
                    not firmado
                    or info.file_size > MAX_HELD) else ""
            # Solo sin firmar manda es_tabla
            # (r159-08.9): firmado se plegaba la
            # cola de cada entrada para un
            # veredicto que nadie miraba.
            es_tabla = not firmado and \
                base[-8:].casefold() \
                .endswith(".tsv") \
                and base_plegada not in ("game.tsv",
                                         "patches.tsv")
            if not firmado and es_tabla \
                    and info.file_size > MAX_TABLA_KIT:
                raise Error(f"el kit trae {nombre} de más de 64 MB: "
                            "no es un kit de esta app, rechazado")
            if ((not firmado and not es_tabla)
                    or es_kit_tsv
                    or partes[0] == "profiles"
                    or base_plegada in ("game.tsv", "patches.tsv")) \
                    and info.file_size > MAX_HELD:
                raise Error(f"el kit trae {nombre} de más de 16 MB: "
                            "no es un kit de esta app, rechazado")
            if es_kit_tsv:
                # El manifiesto dice de qué juego es y en qué formato:
                # sin kit.tsv, o sin format 1/title_id de este juego,
                # no es un build kit que esta app conozca (el
                # original lo exige igual, firmado o sin firmar).
                datos = _leer_entrada_zip(z, info, "el kit")
                try:
                    texto_kit = datos.decode("utf-8")
                except UnicodeDecodeError:
                    raise Error("el kit.tsv del kit no es texto UTF-8: "
                                "rechazado") from None
                # Controles dentro de kit.tsv (ESC, CR suelto,
                # bidi): el archivo se copia al pack como
                # registro y sus filas alimentan mensajes y la
                # cabecera de terminar; un control plantado
                # falsificaba líneas del registro. CRLF sí vale
                # (kit zipeado en Windows): se quita el CR final
                # de cada línea al parsear.
                # Regex equivalente a la lista de
                # controles/invisibles (r148-08.2,
                # verificada codepoint a codepoint):
                # el any() con ord() por carácter
                # recorría en Python puro los 16 MiB.
                if _RE_CONTROLES_KIT_TSV.search(
                        texto_kit):
                    raise Error("el kit.tsv del kit trae "
                                "caracteres de control: rechazado")
                # Contadores, no listas
                # (r182-08.2): cada fila
                # format/kind/title_id
                # anexaba a una lista sin
                # tope y una tabla artesanal
                # de filas mínimas retenía
                # millones de entradas para
                # el veredicto final. Mismo
                # rechazo y mismo kit.
                cuenta_formatos = 0
                formato_es_1 = False
                hay_kind = False
                cuenta_titulos = 0
                titulos_casan = True
                filas_file = {}
                filas_claves = set()
                # Líneas sin materializar la
                # lista (r156-08.5): split
                # copiaba todas las líneas del
                # kit.tsv (hasta 16 MiB) antes
                # de juzgar la primera; el
                # recorrido por find da las
                # mismas líneas, la vacía final
                # incluida.
                def _lineas_kit(texto):
                    desde = 0
                    while True:
                        corte = texto.find("\n", desde)
                        if corte < 0:
                            yield texto[desde:]
                            return
                        yield texto[desde:corte]
                        desde = corte + 1
                for linea in _lineas_kit(texto_kit):
                    if linea.endswith("\r"):
                        linea = linea[:-1]
                    if "\r" in linea:
                        raise Error("el kit.tsv del kit trae "
                                    "caracteres de control: "
                                    "rechazado")
                    # Sin partir la línea entera
                    # (r148-08.2): «a\t» repetido en
                    # 16 MiB materializaba ~8 millones
                    # de campos antes del rechazo.
                    # Clave por partition y, en file,
                    # conteo de tabuladores (== len
                    # de campos - 1) antes de partir.
                    clave_linea, _, valor_linea = \
                        linea.partition("\t")
                    if clave_linea == "file":
                        # Por partition (r164-08.4):
                        # count escaneaba la línea y
                        # split otra vez por fila file
                        # (hasta 4 096); tres campos
                        # es un tabulador en el resto
                        # y ninguno en la huella.
                        nombre_file, sep_file, huella_file = \
                            valor_linea.partition("\t")
                        c = [clave_linea, nombre_file,
                             huella_file] \
                            if sep_file \
                            and "\t" not in huella_file \
                            else []
                        # Las filas file dicen el SHA de cada
                        # archivo del kit: sin comprobarlas, un
                        # kit.tsv con huellas falsas se copiaba
                        # al pack como registro y los digestos
                        # build/play que declara no eran los de
                        # los archivos que entraron.
                        # Clave APFS una vez (r153-08.9):
                        # NFC+casefold se calculaban dos
                        # veces por fila file (mirar y
                        # guardar), y partition otra vez
                        # para las demás claves.
                        clave_ruta = _clave_ruta(
                            c[1].replace("\\", "/")
                            if "\\" in c[1] else c[1]) \
                            if len(c) == 3 else ""
                        if len(c) != 3 or not c[1] \
                                or not _RE_SHA256.fullmatch(c[2]) \
                                or c[1] in filas_file \
                                or clave_ruta in filas_claves:
                            raise Error("el kit.tsv del kit trae una "
                                        "fila file dañada o repetida: "
                                        "rechazado")
                        filas_file[c[1]] = c[2]
                        filas_claves.add(clave_ruta)
                        continue
                    clave, valor = clave_linea, valor_linea
                    # Sin strip que copie el valor
                    # (r167-08.4): una fila
                    # format/title_id/kind de
                    # 16 MiB se copiaba entera para
                    # compararla con «1», con el
                    # title ID o para saber que hay
                    # kind. El tramo recortado por
                    # índices (isspace, como strip)
                    # dice lo mismo: format solo
                    # vale si es «1» (lo demás entra
                    # como marcador que no casa),
                    # title_id solo si el tramo es
                    # el título en ASCII sin caso
                    # (como _es_titulo del recortado:
                    # fuera de ASCII no casa y el
                    # upper ASCII no cambia el
                    # largo), y kind solo cuenta.
                    if clave in ("format", "title_id",
                                 "kind"):
                        ini_v = 0
                        fin_v = len(valor)
                        while ini_v < fin_v \
                                and valor[ini_v].isspace():
                            ini_v += 1
                        while fin_v > ini_v \
                                and valor[fin_v - 1].isspace():
                            fin_v -= 1
                        if clave == "format":
                            cuenta_formatos += 1
                            formato_es_1 = \
                                valor[ini_v:fin_v] == "1"
                        elif clave == "kind":
                            hay_kind = True
                        else:
                            cuenta_titulos += 1
                            if not (fin_v - ini_v
                                    == len(title)
                                    and valor[ini_v:fin_v]
                                    .isascii()
                                    and valor[ini_v:fin_v]
                                    .upper() == title):
                                titulos_casan = False
                if not filas_file:
                    filas_file = None
                # Un kit de mods (kind mod) también trae format 1
                # y title_id: sin mirar kind se colocaba como kit
                # de construcción (unsignedInfo/oldkit lo rechazan).
                if cuenta_formatos != 1 \
                        or not formato_es_1 or hay_kind \
                        or not cuenta_titulos \
                        or not titulos_casan:
                    raise Error("el kit.tsv del kit no es el de un build "
                                f"kit format 1 de {title}: rechazado")
                salida = destino / "kit.tsv"
                _escribir_bytes_seguro(salida, datos)
                huellas[nombre] = hashlib.sha256(datos).hexdigest()
                continue
            salida = destino.joinpath(*partes)
            try:
                # Padre una vez (r183-08.10):
                # salida.parent se reconstruía
                # tres veces por entrada.
                padre = salida.parent
                if padre not in padres_creados:
                    padre.mkdir(
                        parents=True, exist_ok=True)
                    padres_creados.add(padre)
            except OSError as e:
                if _es_sin_espacio(e):
                    raise _error_espacio("desempaquetar el kit") from None
                # Un archivo y una carpeta con el mismo nombre en
                # el kit: motivo en español, no traceback crudo.
                raise Error(f"el kit trae rutas que se pisan "
                            f"({nombre}): rechazado") from None
            escritos = 0
            huella = hashlib.sha256()
            try:
                with z.open(info) as entrada, \
                        _abrir_salida_segura(salida) as f:
                    while trozo := entrada.read(1 << 20):
                        escritos += len(trozo)
                        if escritos > info.file_size or total - info.file_size + escritos > MAX_DESCOMPRIMIDO:
                            raise Error("el kit descomprime a más de lo que declara: rechazado")
                        huella.update(trozo)
                        f.write(trozo)
                if escritos != info.file_size:
                    raise Error("el kit trae una entrada "
                                "truncada: rechazado")
                huellas[nombre] = huella.hexdigest()
            except Error:
                raise
            except Exception as e:
                if _es_sin_espacio(e):
                    raise _error_espacio("desempaquetar el kit") from None
                # CRC, método de compresión o deflate roto: motivo
                # en español, no el traceback crudo de zipfile/zlib.
                raise Error("el kit trae una entrada que no se puede "
                            f"leer ({type(e).__name__}): rechazado") from None
    if not (destino / "kit.tsv").is_file():
        raise Error("eso no es un build kit (sin kit.tsv): no se usa")
    if filas_file is not None:
        # Todo lo conservado está listado y casa su huella; las
        # filas de lo saltado (kit firmado con archivos ajenos)
        # no se comprueban porque no entraron.
        for nombre, huella in huellas.items():
            # kit.tsv no se lista a sí mismo en el formato: solo
            # se comprueba si trae fila.
            if nombre == "kit.tsv" and nombre not in filas_file:
                continue
            if filas_file.get(nombre) != huella:
                raise Error(f"el kit.tsv del kit no casa con {nombre} "
                            "(fila file ausente o huella distinta): "
                            "rechazado")
        # Y al revés para lo de este juego: una fila file de un
        # archivo que el zip no trae (patches.tsv ausente, un
        # profile.bin que no entró) quedaba en el registro como
        # si hubiera entrado con esa huella. Lo de otro juego de
        # un kit firmado se sigue sin comprobar: no entró.
        for nombre in filas_file:
            # Ya comprobado arriba si entró
            # (r156-08.4): partir y plegar
            # cada fila file (hasta 4 096)
            # solo para descartarla por estar
            # en huellas sobraba; el error
            # solo puede salir de una ausente.
            if nombre in huellas:
                continue
            # Componentes acotados (r164-08.5):
            # replace+split+lista por fila
            # ausente (hasta 4 096) para mirar
            # como mucho los tres primeros tras
            # el posible dm/; con cuatro recogidos
            # ya se sabe si son 1, 2 o 3+.
            texto_partes = nombre.replace("\\", "/") \
                if "\\" in nombre else nombre
            partes = []
            desde_parte = 0
            while len(partes) < 4:
                corte_parte = texto_partes.find(
                    "/", desde_parte)
                parte = texto_partes[desde_parte:] \
                    if corte_parte < 0 \
                    else texto_partes[desde_parte:corte_parte]
                if parte not in ("", "."):
                    partes.append(parte)
                if corte_parte < 0:
                    break
                desde_parte = corte_parte + 1
            if partes[:2] in (["dm", "games"], ["dm", "profiles"]):
                partes = partes[1:]
            de_este = partes == ["kit.tsv"] or (
                len(partes) == 2 and partes[0] == "profiles"
                and _es_titulo(partes[1][:len(title)], title)
                and partes[1][len(title):].casefold() in play) or (
                len(partes) >= 3 and partes[0] == "games"
                and _es_titulo(partes[1], title))
            if de_este:
                raise Error(f"el kit.tsv del kit lista {nombre} "
                            "pero el kit no lo trae: rechazado")
    game_tsv = destino / "games" / title / "game.tsv"
    if not game_tsv.is_file():
        raise Error(f"el kit no trae games/{title}/game.tsv: no es el kit de este juego")
    # El game.tsv del zip también es de este juego y sin controles
    # (antes solo se comprobaba el del .pnk: un zip con el perfil
    # de otro juego construía con él en silencio).
    datos_game = _leer_bytes_acotado(game_tsv, MAX_HELD)
    if datos_game is None:
        raise Error("el game.tsv del kit no se puede leer: rechazado")
    _revisar_game_tsv(datos_game, title)


# ------------------------------------------------------------ kit .pnk
#
# El constructor pasa el .pnk registrado (importado a mano o bajado
# del feed) como kit local. Antes esto caía en _extraer_kit, que
# espera el zip de build kit (games/<title>/game.tsv): todo .pnk
# moría con «no trae games/…/game.tsv» y el kit del feed nunca
# construía nada. Aquí se coloca como PnkStore.placeForPack del
# original: se parte del perfil de la app, encima van las tablas de
# profile/, las de su único conjunto shaders/<set>/ (allowlist del
# original) y seeds/vk_prewarm.bin; los .toml no se colocan y el
# profile.bin del .pnk (PNKPROF) tampoco: el del pack lo genera
# etapa_terminar desde game.tsv, como el host genérico espera.
# Tier: el del .installed.json que FeedKits deja al instalar con el
# verificador Rust, solo si su huella casa con este .pnk y el
# verificador lo sigue dando bajo la confianza activa al construir
# (el meta no lleva época: una delegación revocada/caducada tras
# instalar no sigue firmando packs); sin eso, tier 2 (sin firmar)
# y mandan las reglas del original: patches.tsv
# solo el de la app y filas CODE_KEYS de game.tsv solo las de la app.

TABLAS_SHADERS_PNK = {
    "shader_map.tsv", "shader_map.tsv.conflicts.tsv", "shader_facts.tsv",
    "shader_facts_manual.tsv", "shader_pairs.tsv",
    "shader_pairs_optional.tsv", "shader_files.tsv",
    "shader_optional.tsv", "pso_manifest.tsv", "pso_pairs.tsv",
    "pso_pairs_optional.tsv", "bf_want.tsv", "dual_want.tsv",
    "gl_capture.tsv", "vk_capture.tsv", "vk_delta.tsv", "geo_mesh.tsv"}
CLAVES_CODIGO_PNK = {
    "fps_decouple", "variant", "variant_romfs", "fpslocker_plan",
    "fps_plan", "fps_plan_120", "aspect_plan", "ue_malloc", "drs_floor",
    "fpslocker", "fps_memory", "fps_lock", "fps_step_elapsed", "aspect",
    "skip_layers", "window_fn", "fps_steps", "drs_ctl", "devtools",
    "option_patch", "cheats", "game_args", "game_env", "fastboot_env"}
# Ordenadas una vez (r156-08.10): sorted()
# del conjunto en cada colocación sin
# firmar; el orden del primer error es
# el mismo.
CLAVES_CODIGO_PNK_ORDENADAS = tuple(sorted(CLAVES_CODIGO_PNK))


def _filas_codigo(datos):
    filas = {}
    if not datos:
        return filas
    # Sin splitlines (r157-08.6): la
    # lista de líneas de un game.tsv
    # en su tope (16 MiB) se
    # materializaba entera antes de
    # juzgar la primera. Los tramos
    # entre los mismos cortes de
    # splitlines, sin los vacíos: una
    # línea vacía no es clave de
    # código y no dejaba fila.
    for coincidencia in _RE_LINEA_CODIGO.finditer(
            datos.decode("utf-8", "replace")):
        linea = coincidencia.group()
        # Primer campo antes de partir (r148-08.3):
        # una línea de tabuladores partía y
        # recortaba millones de campos aunque no
        # fuera clave de código.
        # Primera clave sin copiar la línea
        # (r152-08.7): split+strip copiaban
        # el primer campo entero (una línea
        # sin tabulador de 16 MiB, dos veces)
        # para mirar si es clave de código
        # (≤24). Recortar por índices con
        # isspace, como strip, y solo copiar
        # si cabe.
        corte = linea.find("\t")
        fin = corte if corte >= 0 else len(linea)
        ini = 0
        while ini < fin and linea[ini].isspace():
            ini += 1
        while fin > ini and linea[fin - 1].isspace():
            fin -= 1
        primera = linea[ini:fin] if fin - ini <= 24 else ""
        if primera in CLAVES_CODIGO_PNK:
            # Sin partir todos los campos
            # (r149-08.9): una fila de código con
            # miles de tabuladores materializaba
            # y recortaba cada campo para unirlos
            # otra vez. Recortar cada campo y
            # unir con tabulador equivale a quitar
            # el blanco (que no sea tabulador) a
            # cada lado de cada tabulador y de
            # los extremos.
            normalizada = _RE_BLANCO_ANTES_TAB.sub(
                r"\1",
                _RE_BLANCO_TRAS_TAB.sub(r"\1", linea))
            filas.setdefault(primera, []).append(
                normalizada)
    return filas


def _revisar_game_tsv(datos, title):
    """gameTsvProblem del original: UTF-8 sin controles que acaben
    línea para el packer (splitlines también corta en \\x0b, \\x85,
    U+2028…: una fila CODE_KEYS escondida tras uno no la veía la
    comparación pero sí el packer), filas clave/valor y title_id/
    program_id de este juego. Vale también para un kit firmado."""
    try:
        texto = datos.decode("utf-8")
    except UnicodeDecodeError:
        raise Error("el game.tsv del kit no es texto UTF-8: rechazado") from None
    # Con regex, no carácter a carácter: un game.tsv en el tope
    # de 16 MB tardaba segundos en Python puro y se revisa en
    # cada etapa que toca el kit (completo, colocado, reuse).
    control = _RE_CONTROL_GAME_TSV.search(texto)
    if control:
        raise Error("el game.tsv del kit trae un carácter de "
                    f"control (U+{ord(control.group()):04X}) que "
                    "acabaría una línea para el packer: rechazado")
    # Filas acotadas: 600000 filas build en el tope de 16 MB
    # tardaban segundos por revisión y ningún perfil real se
    # acerca a 65536 filas.
    # Sin split (r157-08.7): la lista
    # de líneas (16 MiB) se
    # materializaba y se recorría
    # para medirla antes de juzgar
    # ninguna, en cada revisión. Dos
    # pasadas por find —medir y
    # juzgar, en ese orden para que
    # el error de tamaño siga
    # mandando— con las mismas
    # líneas, vacía final incluida.
    def lineas_texto():
        inicio = 0
        while True:
            corte = texto.find("\n", inicio)
            if corte < 0:
                yield texto[inicio:]
                return
            yield texto[inicio:corte]
            inicio = corte + 1
    # Medir sin rebanar (r167-08.1): la
    # primera pasada copiaba cada línea
    # (16 MiB en total) solo para contar
    # líneas y medirlas, en cada revisión.
    # Los cortes por find dan las mismas
    # cuentas y largos, vacía final
    # incluida, y el error sigue mandando
    # antes de juzgar ninguna fila.
    cuenta_lineas = 0
    inicio = 0
    while True:
        corte = texto.find("\n", inicio)
        fin = len(texto) if corte < 0 else corte
        cuenta_lineas += 1
        if cuenta_lineas > 65537 \
                or fin - inicio > 65536:
            raise Error("el game.tsv del kit trae demasiadas filas "
                        "o una fila imposible: rechazado")
        if corte < 0:
            break
        inicio = corte + 1
    titulos = 0
    for n, linea in enumerate(lineas_texto(), 1):
        linea = linea[:-1] if linea.endswith("\r") else linea
        # Recorte y partition una vez (r150-08.8):
        # strip se hacía dos veces y split otras
        # dos por línea, y el valor se recortaba
        # también para claves que no se miran.
        # Vacía/comentario sin copiar la
        # línea (r152-08.7): strip copiaba
        # cada línea (16 MiB en total) por
        # revisión. lstrip con tope: solo
        # importa si queda algo y si empieza
        # por #; el blanco de strip es
        # isspace, como aquí.
        ini = 0
        while ini < len(linea) and linea[ini].isspace():
            ini += 1
        if ini == len(linea) or linea[ini] == "#":
            continue
        # Primer campo por índices
        # (r153-08.10): partition copiaba clave
        # y resto enteros y strip otra vez la
        # clave, por línea (hasta 65 537 líneas
        # / 16 MiB por revisión, y se revisa en
        # cada etapa que toca el kit). Recorte
        # por índices con isspace, como strip;
        # el valor solo se copia en las dos
        # claves que se miran. `ini` ya saltó
        # el blanco inicial de la línea.
        corte = linea.find("\t")
        fin_clave = corte if corte >= 0 else len(linea)
        while fin_clave > ini \
                and linea[fin_clave - 1].isspace():
            fin_clave -= 1
        clave = linea[ini:fin_clave]
        if not _RE_CLAVE_GAME.fullmatch(clave):
            raise Error(f"el game.tsv del kit trae una fila que no "
                        f"es clave y valores (línea {n}): rechazado")
        valor = linea[corte + 1:].strip() \
            if corte >= 0 \
            and clave in ("title_id", "program_id") \
            else ""
        # Sin bajar el valor (r167-08.1):
        # lower() copiaba el valor entero
        # (hasta 64 KiB) para mirar «0x»;
        # ningún carácter baja a 0/x fuera
        # de 0/x/X.
        desnudo = valor[2:] \
            if valor[:2] in ("0x", "0X") else valor
        if clave in ("title_id", "program_id") and not _es_titulo(desnudo, title):
            raise Error(f"el game.tsv del kit es de otro juego "
                        f"({clave} {valor}), no de {title}")
        if clave == "title_id":
            titulos += 1
    # Sin fila title_id también pasaba: un game.tsv vacío o de
    # otro perfil sin nombrar su juego se fijaba como completo
    # y game.load moría en la etapa siguiente sin caer a
    # descarga/reuse. Todos los perfiles del original la traen.
    if not titulos:
        raise Error(f"el game.tsv del kit no nombra su juego "
                    f"(sin fila title_id de {title}): rechazado")


def _componente_inseguro(nombre):
    """Algún componente "", "." o ".." sin
    partir el nombre (r158-08.8): los
    mismos tramos que split("/"), en
    orden, parando en el primero."""
    desde = 0
    while True:
        corte = nombre.find("/", desde)
        parte = nombre[desde:] if corte < 0 \
            else nombre[desde:corte]
        if parte in ("", ".", ".."):
            return True
        if corte < 0:
            return False
        desde = corte + 1


def _componente_punto_punto(nombre):
    """Algún componente «..» sin partir el
    nombre (r159-08.8): los mismos tramos
    que split("/"), en orden."""
    desde = 0
    while True:
        corte = nombre.find("/", desde)
        parte = nombre[desde:] if corte < 0 \
            else nombre[desde:corte]
        if parte == "..":
            return True
        if corte < 0:
            return False
        desde = corte + 1


def _colocar_pnk(z, entradas, destino, title, perfil_app, nivel):
    """entradas: {ruta: ZipInfo} del .pnk abierto en z. Solo
    kit.toml/game.tsv/patches.tsv se leen enteros (con su tope);
    el resto se coloca en streaming: antes las entradas enteras
    (hasta 256 MB descomprimidos) vivían en RAM y el shader_map
    partido se unía además en otro bytes del mismo tamaño.
    destino queda como el de un build kit: games/<title>/… +
    profiles/<title>.seed si trae semilla.

    Espejo de placeForPack/copyModule del original, que la primera
    versión aplanaba: profile/ se copia recursivo y solo .tsv (un
    profile/speedfix/x.tsv se perdía y un profile/evil.sh entraba),
    game.tsv/patches.tsv solo en la raíz de profile/ y con ese
    caso exacto (un profile/PATCHES.TSV pisaba en APFS el
    patches.tsv ya comprobado sin pasar la comprobación), capas en
    orden base -> shaders -> semillas -> profile (profile manda),
    y shader_map partido en shader_map.partN-of-M.tsv se une."""
    vistos = set()
    hay_codigo = False
    for nombre in entradas:
        # Largo primero (r152-08.9): sin
        # codificar ni partir un nombre que ya
        # pasa el tope de 512 bytes.
        # Sin encode ni split por entrada
        # (r158-08.8): encode copiaba el
        # nombre entero (512) también en
        # ASCII, donde bytes == caracteres,
        # y split materializaba los
        # componentes para juzgarlos; se
        # juzgan por find, en orden. El
        # .py/.pyc se anota aquí y se
        # rechaza tras el bucle, en el
        # mismo punto que antes (la ruta
        # insegura/repetida manda).
        if len(nombre) > 512 or not _sin_controles(nombre) \
                or "\\" in nombre \
                or nombre.startswith("/") \
                or (not nombre.isascii()
                    and len(nombre.encode()) > 512) \
                or _componente_inseguro(nombre):
            raise Error(f"kit .pnk con ruta insegura: {nombre!r}")
        # Exacto primero (r176-08.10): la
        # cola se plegaba por entrada del
        # kit también con el .py/.pyc ya
        # exacto; el plegado sigue detrás.
        if nombre.endswith((".py", ".pyc")) \
                or nombre[-4:].casefold().endswith(
                    (".py", ".pyc")):
            hay_codigo = True
        # Clave APFS una vez (r150-08.9): NFKD +
        # casefold se calculaban dos veces por
        # entrada, para mirar y para guardar.
        clave_ruta = _clave_ruta(nombre)
        # Una búsqueda (r184-08.7): in +
        # add hasheaban la clave dos
        # veces por entrada (4 096), y
        # rsplit materializaba la lista
        # de dos tramos para la base.
        # Mismo rechazo y misma base.
        antes = len(vistos)
        vistos.add(clave_ruta)
        if len(vistos) == antes:
            raise Error(f"el kit .pnk repite {nombre} (mayúsculas "
                        "incluidas): rechazado")
        base = nombre[nombre.rfind("/") + 1:]
        # casefold: patcheſ.tsv es patches.tsv en APFS y con
        # lower() se colocaba sin pasar la comprobación de
        # patches de un kit sin firmar si la base no traía uno.
        # Solo si puede casar (r151-08.9): el
        # casefold nunca acorta (cada carácter
        # da al menos uno), así que una base de
        # más de 11 caracteres no es ninguna de
        # las dos y no se pliega entera.
        if len(base) <= 11 and base.casefold() in (
                "game.tsv", "patches.tsv") \
                and nombre not in ("profile/game.tsv", "profile/patches.tsv"):
            raise Error(f"el kit .pnk trae {base} fuera de profile/ "
                        f"({nombre}): rechazado")
    # Sufijo sin plegar el nombre entero
    # (r151-08.9): casefold de hasta 512
    # bytes por entrada para mirar 3-4
    # caracteres; solo ASCII y ẙ (→y+anillo,
    # que no puede cerrar el sufijo) pliegan
    # a «.pyc», así que basta la cola.
    # Anotado en la pasada de arriba
    # (r158-08.8), sin reescanear.
    if hay_codigo:
        raise Error("el kit .pnk trae código (.py): un kit es solo datos, rechazado")
    # kit.toml declara de qué juego es (title_id en la raíz o [kit]).
    # Con tomllib, no con regex: un title_id con comillas simples,
    # clave punteada (kit.title_id) o [[kit]] escapaba al regex y un
    # kit de otro juego se colocaba sobre el perfil de este.
    import tomllib
    if "kit.toml" not in entradas:
        raise Error("eso no es un kit .pnk (sin kit.toml): no se usa")
    if entradas["kit.toml"].file_size > (1 << 20) \
            or entradas.get("profile/game.tsv", entradas["kit.toml"]).file_size > MAX_HELD \
            or entradas.get("profile/patches.tsv", entradas["kit.toml"]).file_size > MAX_HELD:
        raise Error("el kit .pnk trae kit.toml, game.tsv o patches.tsv "
                    "de un tamaño que no es de un kit: rechazado")
    leidas = {}
    _sin_leer = object()
    def leer(nombre):
        # Una búsqueda por mapa
        # (r184-08.7): in + [] + in
        # hasheaban el nombre tres
        # veces por lectura. El
        # centinela distingue «sin
        # leer» del None guardado.
        leida = leidas.get(nombre, _sin_leer)
        if leida is _sin_leer:
            info = entradas.get(nombre)
            leida = _leer_entrada_zip(
                z, info, "el kit .pnk") \
                if info is not None else None
            leidas[nombre] = leida
        return leida
    try:
        manifiesto = tomllib.loads(leer("kit.toml").decode("utf-8"))
    except (UnicodeDecodeError, tomllib.TOMLDecodeError,
            RecursionError):
        # TOML anidado 100k veces: RecursionError crudo.
        raise Error("el kit.toml del kit .pnk no se puede leer: "
                    "rechazado") from None
    if "kit" in manifiesto and not isinstance(manifiesto["kit"], dict):
        # [[kit]] o kit = "…": la tabla no es la del formato y su
        # title_id se ignoraba, colocando un kit de otro juego
        # sobre el perfil de este.
        raise Error("el kit.toml del kit .pnk declara [kit] de una "
                    "forma que no es la del formato: rechazado")
    declarado = ""
    version = ""
    for tabla in (manifiesto, manifiesto.get("kit")):
        if not isinstance(tabla, dict):
            continue
        for clave in ("title_id", "version"):
            valor = tabla.get(clave)
            if valor is None:
                continue
            if not isinstance(valor, str) or not valor:
                # Presente vacío ≠ ausente (r79): primero se
                # ignoraba y después era «dos juegos/versiones».
                raise Error(f"el kit.toml del kit .pnk declara {clave} "
                            "vacío o que no es texto: rechazado")
            if clave == "title_id":
                if declarado and _titulo_ascii(declarado) != _titulo_ascii(valor):
                    raise Error("el kit.toml del kit .pnk declara dos juegos: rechazado")
                declarado = valor
            else:
                if version and version != valor \
                        and not _versiones_equivalentes(
                            version, valor):
                    raise Error("el kit.toml del kit .pnk declara dos versiones: rechazado")
                version = valor
    if version and not _RE_VERSION_PNK.fullmatch(version):
        raise Error("la versión del kit .pnk no es una versión: rechazado")
    if not declarado:
        raise Error("el kit.toml del kit .pnk no declara de qué "
                    "juego es: rechazado")
    if not _es_titulo(declarado, title):
        raise Error(f"el kit .pnk es de {declarado}, no de {title}")
    # format es obligatorio en la raíz (pnk/1): sin él, o solo
    # dentro de [kit], se colocaba un kit que el verificador
    # Rust rechaza como si fuera un .pnk de esta app.
    if manifiesto.get("format") != "pnk/1":
        raise Error("el kit .pnk no declara format pnk/1: no se usa")
    # Lo que el kit pide a la app ([abi] needs/engine_baseline): un
    # kit suelto no pasa por instalar_kit, que es quien bloqueaba
    # needs en el feed, y se colocaba fingiendo funciones que esta
    # app no tiene (gfx.vulkan, companion.second-screen…).
    abi = manifiesto.get("abi")
    if abi is not None:
        if not isinstance(abi, dict):
            raise Error("el kit.toml del kit .pnk declara [abi] de una "
                        "forma que no es la del formato: rechazado")
        needs = abi.get("needs", [])
        if not isinstance(needs, list) \
                or not all(isinstance(n, str) for n in needs):
            raise Error("el kit.toml del kit .pnk declara needs que "
                        "no es una lista de funciones: rechazado")
        if faltan := set(needs) - FEATURES_IOS:
            # Acotado: needs de miles de filas hacía un motivo
            # de MiB para la tarjeta/log. Solo la muestra
            # ordenada (r165-08.6): sorted ordenaba los
            # miles para enseñar 16 y contar el resto.
            # En blanco se nombra (r263-08.3):
            # la muestra salía vacía y el motivo
            # acababa en «tiene: » sin decir qué.
            # Recortar antes de ordenar/deduplicar
            # (r266-08.1): « b» ordenaba antes que
            # «a» y la muestra enseñaba «b, a», y
            # «x»/« x » salían dos veces contando
            # dos en el «y N más» aunque se enseña
            # una sola función. El rechazo no
            # cambia: un blanco no concede nada.
            faltan = {n.strip() or "(en blanco)"
                      for n in faltan}
            muestra = ", ".join(
                heapq.nsmallest(16, faltan))
            if len(faltan) > 16:
                muestra += f" y {_numero_es(len(faltan) - 16)} más"
            raise Error("este kit necesita funciones que esta app no "
                        f"tiene: {muestra}")
        # core_api/profile_schema/shader_chain de una app más
        # nueva tampoco se miraban: un kit que declara otra
        # API/esquema/cadena se colocaba fingiendo que esta
        # app (2/8/2, lo que oldkit escribe) lo entiende.
        for campo, maximo in (("core_api", 2),
                              ("profile_schema", 8),
                              ("shader_chain", 2)):
            valor_abi = abi.get(campo)
            if valor_abi is not None and (
                    type(valor_abi) is not int
                    or not 1 <= valor_abi <= maximo):
                raise Error("este kit es para una app más nueva "
                            f"({campo} {valor_abi!r}): no se usa")
        baseline = abi.get("engine_baseline", 0)
        if type(baseline) is not int or baseline < 0:
            raise Error("el kit.toml del kit .pnk declara un "
                        "engine_baseline que no es un número: rechazado")
        if baseline > EPOCH_CURRENT:
            raise Error("este kit es para una app más nueva "
                        f"(engine_baseline {baseline}): no se usa")
        # min_app tampoco lo miraba nadie en el .pnk suelto: un kit
        # para una app más nueva se colocaba fingiendo que vale.
        min_app = abi.get("min_app")
        if min_app is not None:
            if not isinstance(min_app, str) or not _RE_MIN_APP.fullmatch(
                    min_app):
                raise Error("el kit.toml del kit .pnk declara un "
                            "min_app que no es una versión: rechazado")
            clave_v = lambda v: tuple(
                int(x) for x in (v.split(".") + ["0"] * 4)[:4])
            if clave_v(min_app) > clave_v(VERSION_APP):
                raise Error("este kit es para una app más nueva "
                            f"(min_app {min_app}): no se usa")
    # [game] program_id de otro juego tampoco se miraba: el
    # kit.toml decía un juego y su [game] otro, y se colocaba
    # sobre el perfil de este.
    tabla_juego = manifiesto.get("game")
    if tabla_juego is not None and not isinstance(tabla_juego, dict):
        raise Error("el kit.toml del kit .pnk declara [game] de "
                    "una forma que no es la del formato: rechazado")
    # title_id en [game] y program_id en [kit]/raíz también
    # nombran el juego: mirar solo [game] program_id dejaba un
    # kit.toml que declaraba este juego en una tabla y otro en
    # la otra, y sin [game] el program_id ajeno ni se miraba.
    for tabla, clave in ((tabla_juego, "program_id"),
                         (tabla_juego, "title_id"),
                         (manifiesto.get("kit"), "program_id"),
                         (manifiesto, "program_id")):
        if not isinstance(tabla, dict):
            continue
        programa = tabla.get(clave)
        if programa is not None and (not isinstance(programa, str)
                                     or not _es_titulo(programa, title)):
            raise Error("el kit.toml del kit .pnk es de otro juego "
                        f"({clave} {programa!r}), no de {title}")
    if "profile/game.tsv" in entradas:
        _revisar_game_tsv(leer("profile/game.tsv"), title)
    if nivel >= 2:
        kit_patches = leer("profile/patches.tsv")
        app_patches = perfil_app / "patches.tsv"
        # Un lstat (r176-08.8): is_file +
        # is_symlink + stat eran tres stat
        # por etapa; el helper dice lo mismo.
        tamano_app = _tamano_regular_sin_enlace(app_patches) \
            if kit_patches is not None else None
        if kit_patches is not None and (tamano_app is None
                                        or tamano_app > MAX_HELD
                                        or kit_patches != _leer_bytes_acotado(
                                            app_patches, MAX_HELD)):
            raise Error("el kit .pnk no está firmado y cambia patches.tsv: "
                        "eso solo lo puede hacer un kit firmado")
        base = _leer_bytes_acotado(perfil_app / "game.tsv",
                                   MAX_HELD) or b""
        # Sin game.tsv queda el de la base (null en el
        # original): {} contra la base rechazaba un kit de
        # solo shaders si el perfil trae variant/cheats (r77).
        # Sin game.tsv del kit, mias es la
        # base (r155-08.10): _filas_codigo
        # la parseaba dos veces enteras
        # (hasta 16 MB) para compararla
        # consigo misma.
        game_kit = leer("profile/game.tsv")
        suyas = _filas_codigo(base)
        mias = _filas_codigo(game_kit) if game_kit else suyas
        for clave in CLAVES_CODIGO_PNK_ORDENADAS:
            if mias.get(clave, []) != suyas.get(clave, []):
                raise Error(f"el kit .pnk no está firmado y cambia las filas "
                            f"{clave} de game.tsv, que tocan el código del juego: "
                            "solo un kit firmado puede cambiarlas")
    # Sin caso en prefijo y conjunto: SHADERS/base/… se saltaba
    # en silencio (gemelo de la tabla/semilla) y shaders/BASE/…
    # + shaders/base/… contaban como dos conjuntos en APFS.
    # split acotado (r151-08.9): partir el
    # nombre entero y plegar el primer
    # componente de cada entrada para mirar
    # «shaders» (7: el casefold no acorta).
    # Sin ordenar (r156-08.10): solo
    # mandan la cuenta y, si hay uno,
    # ese conjunto.
    # Por índices (r161-08.6): split
    # materializaba los componentes de
    # cada entrada (hasta 4 096) aunque el
    # primero no fuera «shaders»; las dos
    # barras dicen lo mismo.
    conjuntos_set = set()
    # Semilla en esta misma pasada
    # (r183-08.9): se buscaba después
    # con otro recorrido entero de las
    # entradas (hasta 4 096) y su
    # casefold por nombre corto. La
    # primera que casa en el mismo
    # orden, como el next() de antes.
    semilla = None
    for n in entradas:
        # Sin casefold si no puede ser
        # (r197-08.9): cada entrada corta
        # se plegaba entera buscando la
        # semilla (4 096) y el primer
        # componente para «shaders». En
        # ASCII el casefold conserva el
        # largo y la primera letra solo
        # baja de su mayúscula; fuera de
        # ASCII manda el de siempre.
        if len(n) <= 20 \
                and (n == "seeds/vk_prewarm.bin"
                     or ((len(n) == 20
                          or not n.isascii())
                         and (not n[:1].isascii()
                              or n[:1] in "sS")
                         and n.casefold()
                         == "seeds/vk_prewarm.bin")):
            # Dos grafías de la semilla
            # (r235-08.2): la primera del
            # zip mandaba y la otra se
            # perdía en silencio; en APFS
            # son el mismo archivo y el kit
            # no declara cuál vale.
            if semilla is not None:
                raise Error("el kit .pnk repite la semilla "
                            "vk_prewarm.bin en otra grafía: "
                            "rechazado")
            semilla = n
        barra = n.find("/")
        if barra < 0 or barra > 7 \
                or (barra < 7
                    and n[:barra].isascii()) \
                or (n and n[0].isascii()
                    and n[0] not in "sS") \
                or n[:barra].casefold() != "shaders":
            continue
        segunda = n.find("/", barra + 1)
        if segunda >= 0:
            conjuntos_set.add(
                n[barra + 1:segunda].casefold())
    conjuntos = list(conjuntos_set)
    if len(conjuntos) > 1:
        raise Error(f"el kit .pnk trae {_numero_es(len(conjuntos))} conjuntos de shaders "
                    "y no declara cuál usar en esta construcción: no se usa")
    _limpiar_dir(destino, "la carpeta del kit")
    juegos = destino / "games" / title
    juegos.mkdir(parents=True, exist_ok=True)
    # Registro casefold de lo puesto: sobrescribir la misma ruta
    # exacta es la capa siguiente; una variante de caso pisaría en
    # APFS un archivo ya comprobado sin ser esa capa.
    puestos = {}
    # Carpetas ya creadas (r158-08.9):
    # parent.mkdir se pedía por archivo
    # colocado aunque el padre ya
    # existiera (miles de syscalls).
    padres_creados = set()

    def _crear_padre(salida):
        padre = salida.parent
        if padre not in padres_creados:
            padre.mkdir(parents=True, exist_ok=True)
            padres_creados.add(padre)

    def poner_zip(rel, nombres):
        # En streaming desde el zip y contra lo declarado: la
        # entrada entera en RAM (shader_map de decenas de MB)
        # duplicaba el kit ya descomprimido en el dict.
        clave = _clave_ruta(rel)
        # Una búsqueda (r183-08.10): in +
        # [] hasheaban la clave dos
        # veces por archivo puesto.
        # Mismo rechazo.
        ya_puesto = puestos.get(clave)
        if ya_puesto is not None \
                and ya_puesto != rel:
            raise Error(f"el kit .pnk pone {rel} sobre {ya_puesto} "
                        "(el mismo archivo en APFS): rechazado")
        puestos[clave] = rel
        salida = juegos.joinpath(*rel.split("/"))
        try:
            _crear_padre(salida)
            with _abrir_salida_segura(salida) as f:
                for nombre in nombres:
                    info = entradas[nombre]
                    escritos = 0
                    with z.open(info) as entrada:
                        while trozo := entrada.read(1 << 20):
                            escritos += len(trozo)
                            if escritos > info.file_size:
                                raise Error(
                                    "el kit .pnk descomprime a más "
                                    "de lo que declara: rechazado")
                            f.write(trozo)
                    if escritos != info.file_size:
                        raise Error("el kit .pnk trae una entrada "
                                    "truncada: rechazado")
        except Error:
            raise
        except OSError as e:
            if _es_sin_espacio(e):
                raise _error_espacio("colocar el kit .pnk") from None
            raise Error(f"el kit .pnk trae rutas que se pisan "
                        f"({rel}): rechazado") from None
        except Exception as e:
            raise Error("el kit .pnk trae una entrada que no se "
                        f"puede leer ({type(e).__name__}): "
                        "rechazado") from None

    def poner_archivo(rel, ruta):
        # En trozos: la base trae el shader_map del perfil, que
        # puede pesar decenas de MB.
        clave = _clave_ruta(rel)
        # Una búsqueda (r183-08.10): in +
        # [] hasheaban la clave dos
        # veces por archivo puesto.
        # Mismo rechazo.
        ya_puesto = puestos.get(clave)
        if ya_puesto is not None \
                and ya_puesto != rel:
            raise Error(f"el kit .pnk pone {rel} sobre {ya_puesto} "
                        "(el mismo archivo en APFS): rechazado")
        puestos[clave] = rel
        salida = juegos.joinpath(*rel.split("/"))
        try:
            _crear_padre(salida)
            _copiar_seguro(ruta, salida, MAX_DESCOMPRIMIDO)
        except OSError as e:
            if _es_sin_espacio(e):
                raise _error_espacio("colocar el kit .pnk") from None
            raise Error(f"el kit .pnk trae rutas que se pisan "
                        f"({rel}): rechazado") from None

    total = 0

    def contar_n(n):
        nonlocal total
        total += n
        if total > MAX_DESCOMPRIMIDO:
            raise Error("el kit .pnk descomprime a más de 256 MB: rechazado")


    # Sin paseo si la raíz ya es
    # __pycache__ (r174-08.1): cada
    # entrada se saltaba por
    # pycache_en_raiz, pero _paseo
    # recorría y ordenaba el árbol
    # entero (miles) para no colocar
    # nada. Mismo conjunto colocado.
    if perfil_app.is_dir() \
            and "__pycache__" not in perfil_app.parts:
        # Un lstat por archivo (r170-08.4):
        # is_symlink/is_file/stat eran tres y
        # f.parts reconstruía la ruta entera
        # por entrada del perfil. El
        # __pycache__ de los ancestros se mira
        # una vez y el relativo una vez, que
        # es el que poner_archivo ya pedía.
        pycache_en_raiz = "__pycache__" in perfil_app.parts
        prefijo_base = _prefijo_carpeta(perfil_app)
        for f in _paseo(perfil_app):
            # Nombre y relativo por corte
            # (r171-08.5): f.name parseaba la
            # ruta, relative_to reconstruía
            # las partes y rel.parts otra vez
            # por archivo de la base (miles).
            # patches.py es el último
            # componente y __pycache__ un
            # componente entero del relativo,
            # como con name/parts. Mismo
            # conjunto colocado y mismo orden.
            rel = _relativo_posix(f, perfil_app, prefijo_base)
            if rel == "patches.py" \
                    or rel.endswith("/patches.py"):
                continue
            if pycache_en_raiz \
                    or rel == "__pycache__" \
                    or rel.startswith("__pycache__/") \
                    or "/__pycache__/" in rel \
                    or rel.endswith("/__pycache__"):
                continue
            try:
                datos = f.lstat()
            except OSError:
                continue
            if not stat.S_ISREG(datos.st_mode):
                continue
            # La base no contaba para el tope: un shader_map de
            # gigabytes en el respaldo se copiaba entero al
            # staging y llenaba el disco antes de cualquier error.
            contar_n(datos.st_size)
            poner_archivo(rel, f)

    # Ordenadas una vez (r155-08.9): las
    # capas de shaders y de profile
    # ordenaban las entradas (4 096
    # nombres) cada una; entradas no
    # cambia entre las dos.
    ordenadas = sorted(entradas)
    if conjuntos:
        prefijo = f"shaders/{conjuntos[0]}/"
        # Sin caso, como oldkit::place: en APFS SHADER_MAP.TSV es
        # la tabla que el packer abre en minúsculas; con la
        # allowlist exacta se saltaba en silencio y el kit salía
        # «sin shader_map» trayéndolo. Destino canónico.
        # Tablas ya puestas por el kit
        # (r235-08.2): dos grafías de la
        # misma tabla caen en el mismo
        # destino canónico y la última
        # ordenada pisaba a la otra en
        # silencio; puestos no lo ve
        # porque la ruta exacta coincide,
        # como si fuera la capa siguiente.
        tablas_puestas = set()
        for nombre in ordenadas:
            # Sin partir/unir/plegar entero
            # (r152-08.1): split completo,
            # join del resto y casefold de
            # hasta 512 por entrada (4 096)
            # para mirar si es una tabla de
            # ≤30. split acotado, prefijos
            # solo si caben (el plegado no
            # acorta) y resto solo si puede
            # ser tabla.
            # Sin split por entrada (r162-08.8):
            # split("/", 2) materializaba los
            # componentes de cada entrada (hasta
            # 4 096) aunque la primera no fuera
            # «shaders», como en la detección de
            # conjuntos (r161-08.6). Dos find y
            # casefold solo de lo necesario.
            barra = nombre.find("/")
            segunda = nombre.find("/", barra + 1) \
                if barra != -1 else -1
            tabla = ""
            if segunda != -1 and barra <= 7 \
                    and nombre[:barra].casefold() == "shaders" \
                    and segunda - barra - 1 <= len(conjuntos[0]) \
                    and nombre[barra + 1:segunda].casefold() \
                        == conjuntos[0] \
                    and len(nombre) - segunda - 1 <= 30:
                tabla = nombre[segunda + 1:].casefold()
            if tabla in TABLAS_SHADERS_PNK:
                if tabla in tablas_puestas:
                    raise Error(f"el kit .pnk repite la tabla "
                                f"{tabla} en otra grafía: "
                                "rechazado")
                tablas_puestas.add(tabla)
                contar_n(entradas[nombre].file_size)
                poner_zip(tabla, [nombre])
        # shader_map partido (joinShaderMap): las partes mandan el
        # total en el nombre; falta una = mapa parcial, no se usa.
        partes = {}
        # Patrón y prefijo una vez, y solo
        # contra el resto (r152-08.1): el
        # patrón se reconstruía y el nombre
        # entero se plegaba por entrada.
        # Quien casa empieza por el prefijo
        # plegado; sus caracteres son ASCII
        # sin ligaduras que lo fabriquen
        # desde menos caracteres, así que
        # mirar el corte del mismo largo y
        # plegar el resto dice lo mismo.
        prefijo_plegado = prefijo.casefold()
        for nombre in entradas:
            # Prefiltro sin plegar el resto
            # (r167-08.9): el resto entero (hasta
            # 512) se plegaba por entrada con el
            # prefijo para casarlo con un patrón
            # que empieza «shader_map.part» y
            # acaba «.tsv». Sin esos bordes en
            # ASCII sin caso no puede casar
            # (ningún carácter pliega a esas
            # letras fuera de su mayúscula
            # ASCII y ſ->s, que el borde
            # plegado de 15/4 caracteres sí ve);
            # con ellos manda el de siempre,
            # también el rechazo por dígitos.
            # Exacto y primera letra antes
            # del casefold (r197-08.10): el
            # corte del prefijo se plegaba
            # por entrada (4 096) también
            # en la forma normal exacta y
            # empezando por otra letra
            # ASCII, que nunca pliega a
            # «s». Fuera de ASCII manda el
            # casefold de siempre.
            resto_p = nombre[len(prefijo):] \
                if nombre.startswith(prefijo) \
                or ((not nombre[:1].isascii()
                     or nombre[:1] in "sS")
                    and nombre[:len(prefijo)]
                    .casefold()
                    == prefijo_plegado) else ""
            m = _RE_PARTES_MAPA.fullmatch(
                resto_p.casefold()) \
                if ((resto_p.startswith(
                        "shader_map.part")
                     or resto_p[:15].casefold()
                        == "shader_map.part")
                    and (resto_p.endswith(".tsv")
                         or resto_p[-4:].casefold()
                            == ".tsv")) else None
            if m:
                # Sin tope, un of-999999999999 construía la lista
                # range entera (memoria/OverflowError) antes de
                # poder rechazar un mapa partido imposible: hay
                # como mucho tantas partes como entradas.
                if len(m.group(1)) > 6 or len(m.group(2)) > 6:
                    raise Error("al shader_map partido del kit .pnk le "
                                "falta una parte: no se usa a medias")
                # part01-of-2 y part1-of-2 son la misma parte:
                # el dict se quedaba con la última y el mapa
                # unido era de otra parte sin decir nada.
                if int(m.group(1)) in partes:
                    raise Error("el shader_map partido del kit .pnk "
                                "repite una parte: no se usa a medias")
                partes[int(m.group(1))] = (int(m.group(2)), nombre)
        if partes:
            # Objetivo una vez y exacto
            # primero (r197-08.10): la suma
            # se construía y cada nombre
            # corto se plegaba por entrada.
            # En ASCII más corto que el
            # objetivo no puede igualarlo.
            objetivo_mapa = prefijo_plegado \
                + "shader_map.tsv"
            if any(len(n) <= len(objetivo_mapa)
                   and (n == objetivo_mapa
                        or ((len(n)
                             == len(objetivo_mapa)
                             or not n.isascii())
                            and n.casefold()
                            == objetivo_mapa))
                   for n in entradas):
                raise Error("el kit .pnk trae shader_map.tsv y también "
                            "sus partes: rechazado")
            totales = {t for t, _ in partes.values()}
            # Claves distintas entre 1 y N con
            # N claves son 1..N (r155-08.9):
            # sorted + list(range) construía
            # las dos listas y sorted se
            # repetía al unir.
            if len(totales) != 1 or totales.pop() != len(partes) \
                    or min(partes) != 1 \
                    or max(partes) != len(partes):
                raise Error("al shader_map partido del kit .pnk le "
                            "falta una parte: no se usa a medias")
            contar_n(sum(entradas[partes[i][1]].file_size
                         for i in partes))
            poner_zip("shader_map.tsv",
                      [partes[i][1] for i in sorted(partes)])
    # La semilla igual: seeds/VK_PREWARM.BIN es el mismo archivo
    # en APFS y se perdía en silencio (oldkit canoniza .SEED).
    # Ya recogida en la pasada de
    # conjuntos (r183-08.9); solo si
    # cabe (r152-08.1): el plegado no
    # acorta y la semilla mide 20.
    # Vacía = kit viejo de un juego sin semilla (oldkit la
    # retira): colocarla pisaba la vk_prewarm.bin de la base
    # de la app y el pack salía sin seed en silencio. Y pasa
    # de MAX_HELD terminar la descarta igual en silencio tras
    # copiarla dos veces: se rechaza aquí, como el profiles/
    # del kit zip.
    if semilla and entradas[semilla].file_size > MAX_HELD:
        raise Error("el kit .pnk trae una semilla de más de "
                    "16 MB: no es un kit de esta app, rechazado")
    if semilla and entradas[semilla].file_size:
        contar_n(entradas[semilla].file_size)
        poner_zip("vk_prewarm.bin", [semilla])
        perfiles = destino / "profiles"
        perfiles.mkdir(parents=True, exist_ok=True)
        try:
            _copiar_seguro(juegos / "vk_prewarm.bin",
                           perfiles / f"{title}.seed",
                           MAX_HELD)
        except OSError as e:
            if _es_sin_espacio(e):
                raise _error_espacio("colocar el kit .pnk") from None
            raise
    for nombre in ordenadas:
        # PROFILE/extra.tsv igual: se saltaba en silencio. Un
        # game/patches con esa grafía ya lo rechazó la guarda
        # de base, así que aquí solo entran las demás tablas.
        # Sin plegar si no puede ser (r167-08.9):
        # el corte de 8 se plegaba por entrada
        # (4 096) aunque empezara por otra
        # letra ASCII, que pliega a sí misma
        # en minúscula y nunca a «p».
        if not nombre or (nombre[0].isascii()
                          and nombre[0] not in "pP") \
                or nombre[:8].casefold() != "profile/":
            continue
        rel = nombre[8:]
        if ":" in rel:
            raise Error(f"el kit .pnk trae una ruta con ':' ({nombre}): rechazado")
        # Cola plegada (r156-08.10):
        # lower() copiaba el resto entero
        # (hasta 512) por entrada profile/
        # para mirar cuatro caracteres;
        # ningún carácter baja a «.tsv»
        # desde fuera de la cola.
        # Exacto primero (r175-08.9): lower/
        # casefold copiaba la cola .tsv ya
        # exacta, que es lo normal, por
        # entrada profile/ y archivo del
        # perfil; el plegado de siempre
        # detrás. Mismo veredicto.
        if not rel.endswith(".tsv") \
                and rel[-4:].lower() != ".tsv":
            continue            # copyModule: del perfil solo tablas .tsv
        contar_n(entradas[nombre].file_size)
        poner_zip(rel, [nombre])
    # Como placeForPack del original: un game.tsv sin fila modules
    # se completa con los módulos por defecto, y sin game.tsv ni
    # perfil de la app se sintetiza uno del kit.toml. Sin esto, un
    # .pnk válido en el original moría aquí o en terminar con
    # «el perfil no nombra ningún módulo».
    modulos_defecto = ("main rtld sdk subsdk0 subsdk1 subsdk2 subsdk3 "
                       "subsdk4 subsdk5 subsdk6 subsdk7 subsdk8 subsdk9")
    game_tsv = juegos / "game.tsv"
    tam_game = _tamano_regular(game_tsv)
    if tam_game is not None:
        if tam_game > MAX_HELD:
            raise Error("el game.tsv del perfil pasa de 16 MB: "
                        "no es un kit de esta app, rechazado")
        crudo_game = _leer_bytes_acotado(game_tsv, MAX_HELD)
        if crudo_game is None:
            raise Error("el game.tsv del perfil no se puede leer: "
                        "no es un kit de esta app, rechazado")
        # También el de la base de la app: con replace, un
        # game.tsv con UTF-8 roto se reescribía con U+FFFD al
        # completar modules y el perfil quedaba corrupto en
        # silencio; y sin revisar, el de la base no pasaba por
        # _revisar_game_tsv como el del kit.
        _revisar_game_tsv(crudo_game, title)
        texto = crudo_game.decode("utf-8")
        # Primer y segundo campo por partition
        # (r149-08.9): partir cada línea entera
        # materializaba todos los campos de un
        # game.tsv de tabuladores.
        # Por índices sobre el texto entero
        # (r195-08.3): cada línea se copiaba
        # (game.tsv de hasta 16 MiB) para
        # buscar «modules» y los blancos de
        # la clave se recorrían en Python
        # con isspace. \S es el complemento
        # de isspace en todo el Unicode
        # (r194-08.3): la clave recortada es
        # «modules» si su único token es ese,
        # y el primer no blanco de la línea
        # dice si es comentario. Mismo
        # veredicto, sin copiar la línea.
        def _es_fila_modulos(texto, desde, fin):
            corte_m = texto.find("\t", desde, fin)
            if corte_m < 0:
                return False
            token = _RE_TOKEN_MOTIVO.search(
                texto, desde, corte_m)
            if token is None \
                    or token.end() - token.start() != 7 \
                    or texto[token.start():
                             token.start() + 7] != "modules" \
                    or _RE_TOKEN_MOTIVO.search(
                        texto, token.end(), corte_m):
                return False
            fin_v = texto.find("\t", corte_m + 1, fin)
            if fin_v < 0:
                fin_v = fin
            return _RE_TOKEN_MOTIVO.search(
                texto, corte_m + 1, fin_v) is not None
        def _hay_modulos(texto):
            desde = 0
            while desde <= len(texto):
                corte = texto.find("\n", desde)
                fin = len(texto) if corte < 0 else corte
                if texto.find("modules", desde, fin) >= 0:
                    primero = _RE_TOKEN_MOTIVO.search(
                        texto, desde, fin)
                    if primero is not None \
                            and texto[primero.start()] != "#" \
                            and _es_fila_modulos(
                                texto, desde, fin):
                        return True
                if corte < 0:
                    return False
                desde = corte + 1
            return False
        tiene_modulos = _hay_modulos(texto)
        if not tiene_modulos:
            if texto and not texto.endswith("\n"):
                texto += "\n"
            _escribir_bytes_seguro(
                game_tsv,
                (texto + f"modules\t{modulos_defecto}\n").encode())
    else:
        nombre_kit = ""
        patron_nombre = _RE_NOMBRE_KIT
        for tabla in (manifiesto, manifiesto.get("kit")):
            if not isinstance(tabla, dict) \
                    or not isinstance(tabla.get("name"), str):
                continue
            # Todo control y separador de línea, no solo
            # tab/CR/LF: un name con U+2028 o \x0b inyectaba
            # filas (modules, filas de código) en el game.tsv
            # sintetizado, que no pasa por _revisar_game_tsv
            # ni por el control de filas CODE_KEYS de un kit
            # sin firmar. Y el primer name que sobrevive al
            # saneado manda (r80): un name="" en la raíz
            # tapaba el bueno de [kit] y salía el title_id.
            # Solo si hay control que sanear
            # (r168-08.9): re.sub+strip copiaban
            # el name entero (hasta 1 MiB) aunque
            # ya viniera limpio y sin blanco en
            # los bordes, que es lo normal.
            crudo = tabla["name"]
            saneado = patron_nombre.sub(" ", crudo) \
                if patron_nombre.search(crudo) else crudo
            nombre_kit = saneado.strip() if saneado and (
                saneado[0].isspace()
                or saneado[-1].isspace()) else saneado
            if nombre_kit:
                break
        nombre_kit = nombre_kit or title
        # Acotado: un name cercano a 1 MiB creaba una fila
        # game.tsv imposible que la revisión rechazaba después.
        nombre_kit = nombre_kit[:256]
        _escribir_bytes_seguro(
            game_tsv,
            (f"title_id\t0x{title}\nname\t{nombre_kit}\n"
             f"status\tbring-up\nmodules\t{modulos_defecto}\n").encode())
    return version


# Nivel por texto de tier, una vez (r163-08.6).
_NIVEL_TIER_TEXTO = {"official": 0, "tier0": 0,
                     "trusted_creator": 1, "trusted": 1,
                     "tier1": 1}


def _nivel_reverificado(ruta, title, nivel_meta):
    """Tier firmado solo si el verificador Rust lo sigue dando
    AHORA, bajo la confianza activa de este proceso (el
    constructor aplica la guardada antes de encolar): el
    .installed.json no lleva época de confianza ni caducidad, y
    una delegación revocada o caducada tras instalar seguía
    concediendo tier firmado en cada pack futuro. Manda el peor
    de los dos niveles (meta y reverificado); sin verificador
    enlazado, con respuesta ilegible o de otro juego, tier 2:
    el nivel firmado no se finge desde un JSON mutable."""
    if nivel_meta >= 2:
        return 2
    if "\x00" in str(ruta):
        # Con NUL se verificaría el prefijo, no este archivo.
        return 2
    import ctypes
    binario = os.environ.get("PN_BINARIO_APP")
    try:
        lib = ctypes.CDLL(binario) if binario else ctypes.CDLL(None)
        verificar = lib.pnk_verificar
        liberar = lib.pnk_liberar
        # El cerrojo de confianza vive en Rust
        # (r108-08.12): pnk_verificar toma su lectura y
        # espera a que acabe la sección de sincronizar
        # de Swift en vez de juzgar el tier con la
        # confianza a medias, que es lo que hacía esta
        # llamada por ctypes sin pasar por el cerrojo
        # de Swift. Una librería sin ese cerrojo no
        # puede dar un tier firmado fiable: tier 2.
        lib.pnk_tomar_cerrojo_confianza
    except (OSError, AttributeError):
        return 2
    verificar.argtypes = [ctypes.c_char_p]
    verificar.restype = ctypes.c_void_p
    liberar.argtypes = [ctypes.c_void_p]
    liberar.restype = None
    ptr = verificar(os.fsencode(ruta))
    if not ptr:
        return 2
    try:
        # strnlen acotado: string_at copiaba entera una
        # respuesta desbocada o sin NUL antes del tope.
        try:
            strnlen = ctypes.CDLL(None).strnlen
            strnlen.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
            strnlen.restype = ctypes.c_size_t
            longitud = strnlen(ptr, (1 << 20) + 1)
        except (OSError, AttributeError):
            longitud = len(ctypes.string_at(ptr))
        if longitud > (1 << 20):
            return 2
        datos = ctypes.string_at(ptr, longitud)
    finally:
        liberar(ptr)
    try:
        # Duplicadas fuera: json.loads se queda con la última
        # y un ok/tier repetido se leía como el bueno.
        def sin_duplicadas(pares):
            objeto = {}
            for clave_j, valor in pares:
                if clave_j in objeto:
                    raise ValueError("clave duplicada")
                objeto[clave_j] = valor
            return objeto
        ficha = json.loads(
            datos.decode("utf-8"),
            object_pairs_hook=sin_duplicadas,
            parse_constant=lambda c: (_ for _ in ()).throw(
                ValueError(c)))
    except (UnicodeDecodeError, ValueError, RecursionError):
        return 2
    # missing tal como lo emite pnk_verificar: lista, y vacía.
    # Un missing ausente o de otro tipo no es «no falta nada».
    if not isinstance(ficha, dict) or ficha.get("ok") is not True \
            or not isinstance(ficha.get("title_id"), str) \
            or not _es_titulo(ficha["title_id"], title) \
            or ficha.get("missing") != []:
        return 2
    # Espejo de KitsPnk.nivelConfianza: texto y número, manda el
    # peor; bool no es tier (bool es int en Python). El recorte
    # es solo espacio/tab en los dos lados: con strip() entero
    # un «official\n» concedía aquí lo que la ficha negaba.
    texto = ficha.get("tier")
    # Sin recortar ni bajar el tier entero
    # (r163-08.6): un tier de megas en la ficha
    # se copiaba dos veces para casar con seis
    # literales de ≤15 caracteres, y el dict se
    # construía por llamada. Los bordes
    # espacio/tab se miran sin copiar; fuera de
    # ese largo solo manda si quedó vacío.
    limpio = ""
    if isinstance(texto, str):
        ini, fin = 0, len(texto)
        while ini < fin and texto[ini] in " \t":
            ini += 1
        while fin > ini and texto[fin - 1] in " \t":
            fin -= 1
        if fin - ini <= 15:
            limpio = texto[ini:fin].lower()
        elif ini < fin:
            limpio = "otro"
    por_texto = _NIVEL_TIER_TEXTO.get(limpio, 2)
    numero = ficha.get("tier_level")
    if type(numero) is int and numero in (0, 1, 2):
        nivel = numero if not limpio else max(numero, por_texto)
    else:
        nivel = por_texto
    return max(nivel_meta, nivel)


def _nivel_meta_instalado(ruta, title, sha):
    """tier_level del .installed.json del feed si su huella y
    su title casan con este .pnk; None si no hay meta válido
    (sin instalación del feed, meta ilegible o de otro kit).
    El meta solo no concede nada: quien lo usa reverifica."""
    instalada = ruta.parent.parent / "kits-instalados" / title
    meta_ruta = instalada / ".installed.json"
    # Padres por enlace: kits-instalados/ (o kits/) enlazado fuera
    # dejaba una .installed.json ajena conceder el nivel firmado
    # a este .pnk aunque el archivo meta no fuera enlace.
    padres_enlace = any(c.is_symlink() for c in (
        ruta.parent, ruta.parent.parent,
        ruta.parent.parent / "kits-instalados", instalada))
    # Un lstat (r175-08.8): is_file+
    # is_symlink+stat eran tres stat por
    # meta/sello/manifiesto/fijado en cada
    # etapa; el tamaño regular sin enlace
    # dice lo mismo.
    tamano_meta = _tamano_regular_sin_enlace(meta_ruta)
    if padres_enlace or tamano_meta is None \
            or tamano_meta > 65536:
        return None
    # Sin tope, un .installed.json de gigabytes se leía entero
    # en RAM antes de poder ignorarlo. _json_estricto además
    # rechaza duplicadas/NaN y lee por descriptor acotado.
    meta = _json_estricto(meta_ruta, 65536)
    if meta is None:
        return None
    # Solo texto: un title_id numérico de 16 dígitos casaba
    # por str() con un juego de title ID todo dígitos.
    # Sin lower entero (r163-08.7): un sha256 de
    # decenas de KiB en el meta se copiaba en
    # minúsculas para compararlo con la huella
    # hex; con el mismo largo, el plegado ASCII
    # dice lo mismo (ningún carácter baja a un
    # dígito hex ASCII desde fuera de A-F).
    sha_meta = meta.get("sha256") if isinstance(meta, dict) \
        else None
    if not isinstance(meta, dict) \
            or not isinstance(sha_meta, str) \
            or len(sha_meta) != len(sha) \
            or sha_meta.lower() != sha \
            or not isinstance(meta.get("title_id"), str) \
            or not _es_titulo(meta["title_id"], title):
        return None
    nivel_meta = meta.get("tier_level", 2)
    # bool es int en Python: un tier_level true no es tier 1.
    return nivel_meta if type(nivel_meta) is int \
        and nivel_meta in (0, 1, 2) else None


def _nivel_instalado(ruta, title, sha):
    """Nivel de un .pnk que el feed instaló (meta en
    kits-instalados/<title> con huella que casa), reverificado
    ahora; 2 en cualquier otro caso."""
    nivel_meta = _nivel_meta_instalado(ruta, title, sha)
    if nivel_meta is None:
        return 2
    # El meta solo no concede: sin época de confianza en el
    # .installed.json, el tier firmado se reverifica contra
    # la confianza activa o cae a tier 2.
    return _nivel_reverificado(ruta, title, nivel_meta)


def _nivel_kit_local(ruta, title, sha):
    """Nivel con el que se coloca un .pnk local, reverificado
    ahora bajo la confianza activa. Como en el original, la
    firma del archivo vale por sí misma: un kit oficial
    importado a mano (sin .installed.json del feed) conserva
    su nivel al construir, igual que la ficha y la elección
    del constructor ya lo anunciaban; degradarlo a tier 2
    solo por no venir del feed era la desviación r102-08.2.
    Con meta del feed que casa manda el peor de los dos
    (meta y reverificado), como antes. Sin verificador
    enlazado o con respuesta ilegible, tier 2: el nivel
    firmado no se finge. Lo comparten la extracción y el
    reuse del kit fijado: reusar un «pnk-firmado» sin
    reverificar dejaba la revocación fuera justo en el pack
    futuro que la reverificación de r24 debía cerrar, y un
    kit manual firmado fijado sin meta no reusaba nunca."""
    nivel_meta = _nivel_meta_instalado(ruta, title, sha)
    if nivel_meta is None:
        # Sin meta: manda solo la firma reverificada del
        # propio archivo (nivel_meta 0 = sin techo del meta;
        # _nivel_reverificado devuelve el peor de los dos).
        return _nivel_reverificado(ruta, title, 0)
    return _nivel_reverificado(ruta, title, nivel_meta)


def _extraer_pnk(ruta, destino, title, perfil_app):
    """Un .pnk local -> destino, colocado con su nivel
    reverificado ahora (ver _nivel_kit_local): la firma del
    archivo vale por sí misma, venga del feed o importado a
    mano, como en el original. Devuelve (versión, nivel).

    Lo colocado sale siempre del zip cuya huella casó, nunca de la
    carpeta instalada: esa carpeta es mutable tras instalar y su
    contenido ya no es lo que el verificador vio (un patches.tsv
    cambiado ahí entraba con el nivel firmado del .pnk intacto)."""
    try:
        datos_kit = ruta.lstat()
    except OSError:
        raise Error("el archivo de kit no se puede leer: "
                    "vuelve a elegirlo") from None
    # Un lstat (r188-08.6): is_symlink era
    # otro stat y el modo ya lo dice.
    if stat.S_ISLNK(datos_kit.st_mode) \
            or datos_kit.st_size > MAX_KIT:
        raise Error("el kit .pnk pasa de 64 MB: no es un kit de esta app")
    sha = _sha256_archivo(ruta, MAX_KIT)
    nivel = _nivel_kit_local(ruta, title, sha)
    entradas = {}
    total = 0
    with _abrir_zip(ruta, "el kit .pnk") as z:
        for info in z.filelist:
            # Sin convertir \\ en /: _colocar_pnk rechaza la
            # barra invertida, pero aquí ya venía convertida y
            # un profile\\game.tsv se colocaba como el
            # profile/game.tsv que el verificador no vio.
            nombre = info.filename
            _revisar_entrada_zip(info, nombre)
            if nombre.endswith("/"):
                continue
            # Componente «..» por find y sufijo
            # por la cola (r159-08.8): split
            # materializaba los componentes y
            # casefold copiaba el nombre entero
            # (512) por entrada para mirar
            # ≤6 caracteres; ningún carácter
            # pliega a «.so»/«.dylib» desde
            # fuera de la cola de 6, como en
            # _extraer_kit (r152-08.6).
            if nombre.startswith("/") \
                    or _componente_punto_punto(nombre) \
                    or "\\" in nombre \
                    or nombre.endswith((".so", ".dylib")) \
                    or nombre[-6:].casefold().endswith(
                        (".so", ".dylib")):
                raise Error(f"kit .pnk con ruta insegura o código: {nombre}")
            if nombre in entradas:
                # Duplicado exacto: el dict se quedaba con el último
                # y lo colocado no era lo que el verificador vio.
                raise Error(f"el kit .pnk repite {nombre}: rechazado")
            total += info.file_size
            if total > MAX_DESCOMPRIMIDO:
                raise Error("el kit .pnk descomprime a más de 256 MB: rechazado")
            if (nombre == "kit.toml" and info.file_size > (1 << 20)) \
                    or (nombre in ("profile/game.tsv", "profile/patches.tsv")
                        and info.file_size > MAX_HELD):
                raise Error("el kit .pnk trae kit.toml, game.tsv o "
                            "patches.tsv de un tamaño que no es de un "
                            "kit: rechazado")
            entradas[nombre] = info
        if "kit.toml" not in entradas:
            raise Error("eso no es un kit .pnk (sin kit.toml): no se usa")
        version = _colocar_pnk(z, entradas, destino, title,
                               perfil_app, nivel)
    if _sha256_archivo(ruta, MAX_KIT) != sha:
        raise Error("el archivo de kit cambió mientras se "
                    "comprobaba: vuelve a construir")
    return version, nivel

def _leer_marca(ruta):
    """version.txt/sello: archivo regular pequeño o nada. Sin
    tope, una marca de gigabytes se leía entera en RAM en cada
    etapa; por enlace, casaba con contenido de fuera."""
    try:
        # Descriptor manda, no el stat previo: cambiar la marca
        # por un FIFO/enlace entre mirar y leer colgaba la etapa
        # o casaba con contenido de fuera.
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as f:
            datos = os.fstat(f.fileno())
            if not stat.S_ISREG(datos.st_mode) or datos.st_size > 4096:
                return ""
            return f.read(4097).decode("utf-8", "replace")
    except OSError:
        return ""


def _perfil_app(herramientas, trabajo, title):
    """El perfil que trae la app, no el kit que Contexto puso encima
    de herramientas/games/<title> en un build anterior: sin
    distinguirlos, un kit descargado/local se volvía «incluido» para
    siempre y era la base contra la que un .pnk sin firmar comparaba
    patches.tsv y las filas de código. El respaldo de Contexto vale
    si es de esta versión de tools; si el destino lleva la marca de
    kit puesto y no hay respaldo válido, la app no trae perfil."""
    destino = herramientas / "games" / title
    respaldo = trabajo / "perfil-app" / title
    # El enlace en el padre también manda fuera: games/ o
    # perfil-app/ enlazados hacían pasar contenido de fuera por
    # perfil de la app aunque el destino no fuera enlace.
    if herramientas.is_symlink() \
            or (herramientas / "games").is_symlink() \
            or (trabajo / "perfil-app").is_symlink():
        return trabajo / "sin-perfil-app" / title
    marca = herramientas.parent / "version.txt"
    version_tools = _leer_marca(marca)
    sello = trabajo / "perfil-app" / f"{title}.version"
    # Cualquier enlace dentro del perfil manda fuera, no solo
    # game.tsv: un shader_map.tsv enlazado pasaba por perfil
    # completo incluido y la etapa moría con «trae un enlace»
    # en vez de tratarlo como sin perfil y descargar/reutilizar.
    # Veredicto una vez por carpeta
    # (r169-08.1): hay_enlace recorría el
    # árbol entero (un lstat por entrada)
    # hasta tres veces por llamada —respaldo
    # y destino dos veces— en cada etapa.
    enlaces = {}

    def hay_enlace(carpeta):
        if carpeta in enlaces:
            return enlaces[carpeta]
        try:
            veredicto = carpeta.is_symlink() or (
                carpeta.is_dir()
                and any(f.is_symlink() for f in _paseo(carpeta)))
        except OSError:
            veredicto = True
        enlaces[carpeta] = veredicto
        return veredicto
    if not hay_enlace(respaldo) and (respaldo / "game.tsv").is_file() \
            and version_tools and _leer_marca(sello) == version_tools:
        # Respaldo truncado tras capturarlo (shader_map a 0):
        # tapaba el perfil incluido completo que aún está en
        # herramientas y la etapa pedía descargar sin permiso
        # teniendo el perfil en la app. Si el destino no es un
        # kit puesto y está completo, manda el destino.
        if not _perfil_completo(respaldo, title) \
                and not hay_enlace(destino) \
                and not os.path.lexists(
                    destino / ".kit-puesto") \
                and _perfil_completo(destino, title):
            return destino
        return respaldo
    # La marca como carpeta tambien es kit puesto:
    # con is_file, una .kit-puesto carpeta dejaba el
    # kit como perfil de la app (r88, gemelo del
    # reuse que ya la rechazaba como carpeta).
    if hay_enlace(destino) or os.path.lexists(
            destino / ".kit-puesto"):
        return trabajo / "sin-perfil-app" / title
    return destino


def _perfil_completo(perfil_app, title):
    """Perfil incluido de verdad completo: game.tsv de este juego
    y shader_map.tsv no vacío, o sin mapa cuando el perfil dice
    que no hay NVN / trae captura. Exigir mapa siempre dejaba
    fuera los tres Kingdom Hearts guest del catálogo
    (010090C022978001/3/4, sin NVN shaders): el perfil incluido
    completo nunca se usaba y sin permiso se pedía descargar.
    Con solo «existen», un shader_map de 0 bytes (tools.zip a
    medias) se colocaba como incluido y la etapa de shaders
    moría sin haber intentado descargar el kit ni reutilizar
    el fijado."""
    return _carpeta_kit_completa(perfil_app, title)


def _incluido_sellado(herramientas, trabajo, title, perfil_app):
    """Perfil incluido completo y con el sello de la primera vez
    que se usó con esta versión de tools (r83). El sello de tools
    desempaquetado excluye games/<title>/ porque el kit lo muta,
    así que las tablas bundled (la pieza mayor) quedaban sin
    sellar: una truncada a filas válidas pasaba por completa,
    pisaba el kit fijado bueno en cada build y moría en shaders.
    Aquí se registra el árbol entero del perfil en
    trabajo/perfil-app/<title>.sello, atado a version.txt; si
    cambia con la misma versión no es el perfil de la app y la
    etapa cae a descargar/reutilizar/pedir permiso, sin tocar el
    fijado. Sin registro o con otra versión se registra el de
    hoy: un truncado anterior al primer uso sigue sin verse
    (no hay huella de origen en tools.zip; eso lo daría la forma
    remote, con manifiesto firmado, o un manifiesto de huellas
    al empaquetar, fuera de este alcance)."""
    if not _perfil_completo(perfil_app, title):
        return False
    sello = _sello_arbol(perfil_app)
    if not sello:
        # Enlace/FIFO dentro: no sellable, que caiga a
        # descargar/reutilizar en vez de morir copiándolo.
        return False
    version = _leer_marca(
        herramientas.parent / "version.txt").strip()
    registro = trabajo / "perfil-app" / f"{title}.sello"
    previo = _leer_marca(registro).strip().splitlines()
    if previo and "\n".join(previo[:-1]) == version:
        # Registro de esta versión: manda, y si está dañado no
        # se re-sella encima (eso aceptaría el truncado).
        return previo[-1] == sello
    # Registro presente pero danado tampoco se
    # re-sella (r88): solo el sello sin su version, una
    # linea extra tras la version de hoy o un registro
    # ilegible/vacio/enlace se leian como «otra
    # version» y el perfil cambiado con la misma
    # version se aceptaba sellandolo encima, justo lo
    # que el sello de r83 existe para impedir. Cae a
    # descargar/reutilizar/pedir permiso.
    if os.path.lexists(registro) and (
            not previo or len(previo) == 1
            or (len(previo) > 2 and previo[0] == version)):
        return False
    if registro.parent.is_symlink():
        return False
    try:
        escribir_lf(registro, f"{version}\n{sello}\n")
    except (Error, OSError):
        pass    # sin registro se construye igual; se reintenta
    return True


def _mapa_shader_valido(mapa):
    """True si hay mapa y la etapa de shaders lo acepta entero,
    False si hay mapa y lo rechaza, None si no hay fila de
    paquete (la etapa cae a no_nvn/captura sin mirarlo)."""
    try:
        paquete_invalido = False
        hay_mapa = False
        sitios = {}
        for linea in _lineas_archivo(mapa, estricto=True):
            # Split acotado (r163-08.2): partir la
            # línea entera materializaba todos los
            # campos de una fila de megas para mirar
            # c[0], c[1], c[3] y que haya >4; con
            # maxsplit 4 el quinto trozo ya dice
            # que hay más de cuatro campos.
            c = _fila_mapa(linea)
            if len(c) <= 4 or not c[0].endswith(".bin"):
                # Fila de paquete que map_keys no cuenta (corta
                # o .BIN con otro caso): la etapa la rechaza
                # («fila incompleta»/«no se puede usar») en
                # cuanto hay mapa, sin caer a no_nvn. Sin fila
                # válida no hay mapa y cae sin mirarla: por eso
                # bandera y no retorno inmediato.
                # Cola sin lower entero (r163-08.2):
                # ningún carácter baja a «.bin» desde
                # fuera de los últimos cuatro.
                # Exacto y ASCII sin mayúscula
                # antes del lower (r198-08.9):
                # la cola ya en minúsculas se
                # copiaba por fila del mapa;
                # fuera de ASCII manda el
                # lower de siempre.
                cola_bin = c[0][-4:]
                if cola_bin == ".bin" or (
                        (not cola_bin.isascii()
                         or _RE_MAYUS.search(cola_bin))
                        and cola_bin.lower() == ".bin"):
                    paquete_invalido = True
                continue
            hay_mapa = True
            # Fila que map_keys cuenta pero la etapa rechaza al
            # validar (un comentario «# vs_….bin», clave no hex,
            # etapa que no casa, clave repetida en dos sitios):
            # hay_mapa sería true y moriría allí sin caer a
            # no_nvn, así que tampoco vale como completo aquí.
            # Sitio una vez (r163-08.2): int(c[1]) y
            # la tupla se construían dos veces por
            # fila válida del mapa.
            # Sitio válido una vez (r166-08.4):
            # el fullmatch de c[1] se hacía dos
            # veces por fila válida del mapa.
            # Compilados de r185 también aquí
            # (r186-08.1): esta lectora del
            # mapa seguía con los literales
            # por fila. Mismo rechazo.
            sitio_valido = bool(
                _RE_DECIMAL10.fullmatch(c[1]))
            sitio = (c[0], int(c[1])) \
                if sitio_valido else None
            if not _RE_CLAVE16.fullmatch(c[3]) \
                    or not _RE_BIN_MAPA.fullmatch(c[0]) \
                    or ".." in c[0] \
                    or not sitio_valido \
                    or _etapa_fila_mapa(c) is None \
                    or sitios.setdefault(c[3], sitio) \
                    != sitio:
                return False
        return not paquete_invalido if hay_mapa else None
    except Error:
        return False


def _empieza_comentario(linea):
    # lstrip().startswith("#") sin copiar la
    # línea (r163-08.3): el primer carácter que
    # no es blanco manda, igual que tras lstrip.
    for ch in linea:
        if ch.isspace():
            continue
        return ch == "#"
    return False


def _companeras_shaders_validas(carpeta):
    """shader_seen/shader_pairs/pso_pairs del kit como las leen
    _claves_seleccionadas y _pares_msl: un mapa válido con una
    tabla de pares dañada, o un seen vacío/ajeno, se fijaba
    como kit completo y la etapa de shaders moría allí sin
    caer a otro kit ni a pedir permiso (gemelo de r68 en las
    tablas compañeras). Pares ausente o vacía vale: cae a la
    copia del split, como en las dos lectoras."""
    seen = carpeta / "shader_seen.tsv"
    # Un lstat por tabla (r170-08.9):
    # exists/is_symlink/is_file/stat eran
    # hasta cinco stat por compañera en
    # cada comprobación de completitud.
    try:
        datos_seen = seen.lstat()
    except OSError:
        datos_seen = None
    hay_seen = datos_seen is not None
    if hay_seen and not stat.S_ISREG(datos_seen.st_mode):
        return False
    try:
        for tabla in ("shader_pairs.tsv", "pso_pairs.tsv"):
            ruta = carpeta / tabla
            try:
                datos_tabla = ruta.lstat()
            except OSError:
                continue
            if not stat.S_ISREG(datos_tabla.st_mode):
                return False
            if datos_tabla.st_size == 0:
                continue
            for linea in _lineas_archivo(ruta):
                # Con seen manda _claves_seleccionadas (comentario
                # solo sin sangrar, claves distintas); sin seen,
                # _pares_msl (sangrado y autopar valen).
                # Split acotado y comentario sin copia
                # (r163-08.3): split() materializaba
                # todos los tokens de una línea de
                # megas para contar dos, y lstrip()
                # copiaba la línea entera por fila.
                c = linea.split(None, 2)
                if not c or (linea.startswith("#") if hay_seen
                             else _empieza_comentario(linea)):
                    continue
                if len(c) != 2 or (hay_seen and c[0] == c[1]) \
                        or not all(_RE_CLAVE16.fullmatch(k)
                                   for k in c):
                    return False
        if hay_seen:
            # selection del original: alguna línea empieza por
            # una clave que el mapa trae; si no, la etapa muere
            # («no nombra ningún shader»). UTF-8 estricto, como
            # el read_text de selected_keys.
            claves = set()
            for linea in _lineas_archivo(
                    carpeta / "shader_map.tsv", estricto=True):
                # Acotado (r163-08.3), como en
                # _mapa_shader_valido: solo c[0]/c[3]
                # y que haya más de cuatro campos.
                c = _fila_mapa(linea)
                if len(c) > 4 and c[0].endswith(".bin"):
                    claves.add(c[3])
            # Sin cortocircuito: un UTF-8 roto tras la línea
            # buena también mata el read_text de la etapa.
            nombra = False
            for linea in _lineas_archivo(seen, estricto=True):
                nombra = nombra or bool(
                    _RE_CLAVE16.match(linea)
                    and linea[:16] in claves)
            return nombra
    except Error:
        return False
    return True


def _tablas_kit_legibles(presentes):
    """Contenido de las tablas que las lectoras de después
    parsean, no solo que sean archivo regular (r71): un
    pso_manifest dañado (gzip truncado, UTF-8 roto, línea
    imposible) moría en _inputs_msl al sellar Metal, un
    bf_want/conflictos con línea imposible en _bf_want/
    _pc_paired al convertir, y un shader_facts sin
    clave<TAB>JSON en dmsh_facts.load() al empezar shaders
    (el manual, además, se funde con ** en el split: objeto
    JSON), todo con el kit ya fijado completo y sin caer a
    otro kit ni a pedir permiso. Criterio exacto de cada
    lectora, en streaming; el .gz del manifiesto manda si
    está, como en _inputs_msl."""
    try:
        manifiesto = ("pso_manifest.tsv.gz",) \
            if "pso_manifest.tsv.gz" in presentes \
            else ("pso_manifest.tsv",)
        for nombre in manifiesto:
            for ruta in presentes.get(nombre, ()):
                for _linea in _lineas_archivo(
                        ruta, admitir_gzip=True, estricto=True):
                    pass
        for nombre in ("bf_want.tsv",
                       "shader_map.tsv.conflicts.tsv"):
            for ruta in presentes.get(nombre, ()):
                for _linea in _lineas_archivo(ruta):
                    pass
        # optional/files y los pares opcionales los leen en
        # UTF-8 estricto el split (profile_files/profile_differs)
        # y may_lack de encontrar/shaders: con UTF-8 roto el kit
        # se fijaba completo y esas etapas morían sin fallback
        # (gemelo de r72 en las tablas que quedaban).
        for nombre in ("shader_optional.tsv", "shader_files.tsv",
                       "shader_pairs_optional.tsv",
                       "pso_pairs_optional.tsv"):
            for ruta in presentes.get(nombre, ()):
                for _linea in _lineas_archivo(ruta, estricto=True):
                    pass
        for nombre in ("shader_facts.tsv",
                       "shader_facts_manual.tsv"):
            # Manual una vez (r188-08.5):
            # endswith se juzgaba dos veces
            # por fila de facts.
            es_manual = nombre.endswith(
                "_manual.tsv")
            for ruta in presentes.get(nombre, ()):
                for linea in _lineas_archivo(ruta, estricto=True):
                    # Sin copiar la línea
                    # (r166-08.6): strip y
                    # rstrip+partition copiaban
                    # cada fila de facts (el valor
                    # JSON entero, dos veces) para
                    # mirar si era vacía y partir
                    # por el primer tabulador;
                    # isspace dice lo mismo que
                    # strip vacío y el salto final
                    # no cambia el json.loads del
                    # valor ni si hay separador.
                    if not linea or linea.isspace() \
                            or linea.startswith("#"):
                        continue
                    _clave, sep, valor = \
                        linea.partition("\t")
                    if not sep or (es_manual
                            and not isinstance(
                                json.loads(valor), dict)):
                        return False
                    if not es_manual:
                        json.loads(valor)
    except (Error, ValueError, RecursionError):
        return False
    return True



_VARIANTES_KIT = frozenset({
    "shaders", "msl", "kit", "scene_res", "ue_ui",
    "cheats", "romfs", "aoc"})


def _filas_game_utiles(datos, carpeta):
    """Filas de game.tsv que reescribir/terminar parsean sin
    red: sin modules (o primera fila vacía/inválida, que es la
    que Game.words mira) dump_modules moría con KeyError o
    lista vacía, una build corta o sin «=» en los módulos con
    ValueError en builds(), variant/guest_vulkan imposibles
    con Error de reescribir y cheats sin su archivo/build con
    ValueError en place_cheats; gemelos que r74 no espejó:
    variant con módulos ajenos/imposibles o más de 16,
    guest_spirv malformada (verified_guest_bank al terminar,
    salvo que guest_vulkan la tape), shader_key_skip que
    _skey no parsea (solo con mapa: sin NVN no corre) y
    cheats tras una carpeta enlazada fuera del kit, todo con
    el kit ya fijado
    completo y sin caer a otro kit ni a pedir permiso (el
    .pnk sí completa modules al colocar; el zip/incluido/
    restaurado no). Espejo de esas lectoras, no de header()."""
    # Solo las claves que esta revisión juzga y
    # con tope de campos retenidos (r146-08.12):
    # retener todos los campos de todas las
    # filas de un game.tsv en su tope (16 MiB,
    # filas de 64 KiB de «a\t» repetido) eran
    # ~7,8 millones de cadenas y ~100 MB de RSS
    # en cada comprobación de completitud, para
    # mirar seis claves. La clave se lee sin
    # partir la fila; pasados 65 536 campos
    # retenidos el perfil no es útil (ningún
    # perfil real se acerca) y se cae a otro kit.
    utiles = {"modules", "build", "variant",
              "guest_vulkan", "guest_spirv",
              "shader_key_skip", "cheats"}
    filas = {}
    campos = 0
    # Sin split (r157-08.8): la lista
    # de líneas del game.tsv (16 MiB)
    # se materializaba entera en cada
    # comprobación de completitud, y
    # strip/lstrip copiaban cada
    # línea para mirar si era vacía o
    # comentario. Mismas líneas por
    # find, vacía final incluida, y
    # el blanco inicial por índices
    # (isspace, como strip).
    texto_filas = datos.decode("utf-8")
    def lineas_filas():
        inicio = 0
        while True:
            corte = texto_filas.find("\n", inicio)
            if corte < 0:
                yield texto_filas[inicio:]
                return
            yield texto_filas[inicio:corte]
            inicio = corte + 1
    for linea in lineas_filas():
        linea = linea[:-1] if linea.endswith("\r") else linea
        ini = 0
        while ini < len(linea) and linea[ini].isspace():
            ini += 1
        if ini == len(linea) or linea[ini] == "#":
            continue
        # Clave sin partir (r157-08.8):
        # split con maxsplit copiaba
        # también el resto de la línea.
        # Recorte por índices (r164-08.2):
        # strip copiaba la clave por línea;
        # ini ya saltó el blanco inicial.
        corte = linea.find("\t")
        fin_clave = corte if corte >= 0 else len(linea)
        while fin_clave > ini \
                and linea[fin_clave - 1].isspace():
            fin_clave -= 1
        clave = linea[ini:fin_clave]
        if clave not in utiles:
            continue
        # Tope al partir (r164-08.2): count
        # escaneaba la línea entera y split
        # otra vez; partir con maxsplit de lo
        # que queda del tope da una pieza de
        # más justo cuando se pasa, sin
        # materializar millones de campos de
        # una fila de tabuladores (r157-08.8).
        restantes = 65536 - campos
        crudos = linea.split("\t", restantes)
        if len(crudos) > restantes:
            return False
        campos += len(crudos)
        # Sin strip si no hay blanco en los
        # bordes (r167-08.5): strip copiaba
        # cada campo retenido (hasta 65 536)
        # en cada comprobación de
        # completitud, también los que ya
        # van recortados, que son lo normal.
        # Sin blanco en un borde el strip es
        # el propio campo (isspace).
        c = [x.strip() if x and (x[0].isspace()
                                 or x[-1].isspace())
             else x for x in crudos]
        filas.setdefault(c[0], []).append(c[1:])
    # Sin unir para partir (r163-08.4): unir los
    # campos con tabulador y partir por blancos
    # da los tokens de cada campo en orden.
    mods = [t for campo in filas.get("modules", [[]])[0]
            for t in campo.split()]
    conjunto_mods = set(mods)
    if not mods:
        return False
    try:
        _revisar_modulos(mods)
    except Error:
        return False
    # builds() del original: por versión manda la ÚLTIMA fila
    # y en ella el último main=; unir los mains de todas
    # dejaba pasar cheats de una build ya tapada (r76).
    builds = {}
    for fila in filas.get("build", ()):
        # Sin rebanar ni listar mains
        # (r164-08.6): fila[2:] copiaba la fila
        # y la lista guardaba cada main= para
        # quedarse con el último.
        if len(fila) < 2:
            return False
        # Una pasada (r167-08.6): any() y el
        # bucle de mains recorrían la fila
        # build dos veces por comprobación.
        # Mismo False si un campo desde el
        # tercero no trae «=» y mismo último
        # main= si no.
        ultimo_main = None
        for i, m in enumerate(fila):
            if i < 2:
                continue
            if "=" not in m:
                return False
            if m.startswith("main="):
                ultimo_main = m[5:]
        builds[fila[0]] = [ultimo_main] \
            if ultimo_main is not None else []
    # Solo ASCII (r226-08.3), como _titulo_ascii:
    # upper() Unicode expandía «01000000000000ﬀ»
    # a «...FF» y un cheat de ese otro título
    # casaba con una build que no lo declara.
    mains = {_titulo_ascii(m[:16])
             for v in builds.values()
             for m in v if len(m) >= 16} - {None}
    # Base una vez (r164-08.6): el literal
    # se construía y hasheaba por llamada.
    variantes = set()
    nombradas = 0
    for fila in filas.get("variant", ()):
        if not fila or not fila[0]:
            continue
        nombradas += 1
        campo_var = fila[1] if len(fila) > 1 and fila[1] \
            else "main"
        mods_var = (campo_var.replace(",", " ")
                    if "," in campo_var
                    else campo_var).split()
        try:
            _revisar_modulos(mods_var)
        except Error:
            return False
        # Conjunto y clave una vez (r163-08.4):
        # set(mods) se reconstruía por fila
        # variant y _clave_ruta plegaba el nombre
        # dos veces.
        clave_variante = _clave_ruta(fila[0])
        if nombradas > 16 or not mods_var \
                or not all(m in conjunto_mods
                           for m in mods_var) \
                or not fila[0].isalnum() or len(fila[0]) > 64 \
                or clave_variante in _VARIANTES_KIT \
                or clave_variante in variantes:
            return False
        variantes.add(clave_variante)
    guest = filas.get("guest_vulkan", ())
    if guest and (len(guest) != 1 or len(guest[0]) != 1
                  or not guest[0][0]):
        return False
    spirv = filas.get("guest_spirv", ())
    if spirv and not guest:
        # Forma exacta de shaderInputsOf
        # (r146-08.13, como generar_catalogo):
        # int(...,16) aceptaba mayúsculas, 0x,
        # signo, guiones bajos y un at/size de
        # miles de dígitos, y el kit se fijaba
        # completo para morir en
        # verified_guest_bank al terminar.
        if len(spirv) != 1 or len(spirv[0]) != 4 \
                or not _RE_HEX32_BAJO.fullmatch(spirv[0][0]) \
                or not _RE_HEX1_8_BAJO.fullmatch(spirv[0][1]) \
                or not _RE_HEX_SIN_CERO.fullmatch(spirv[0][2]) \
                or not _RE_SHA256.fullmatch(spirv[0][3]):
            return False
    salto = filas.get("shader_key_skip", ())
    mapa = carpeta / "shader_map.tsv"
    # Un lstat (r176-08.9), como el
    # patches de arriba: tres stat por
    # etapa para el mismo veredicto.
    tamano_mapa = _tamano_regular_sin_enlace(mapa) \
        if salto else None
    if salto and tamano_mapa:
        try:
            par = tuple(int(x, 0) for x in
                        "\t".join(salto[0]).split("+"))
        except ValueError:
            return False
        if len(par) != 2 or min(par) < 0 or max(par) > (1 << 20):
            return False
    # resolve() una vez y veredicto por rel
    # (r147-08.4): cada fila cheats resolvía la
    # carpeta y la ruta (realpath con sus stat
    # por componente), y el mismo rel repetido
    # en miles de filas —campos retenidos hasta
    # 65 536— lo repetía entero en cada
    # comprobación de completitud.
    carpeta_resuelta = carpeta.resolve()
    cheats_vistos = {}
    for fila in filas.get("cheats", ()):
        rel = fila[0] if fila else ""
        if rel in cheats_vistos:
            if not cheats_vistos[rel]:
                return False
            continue
        ruta = carpeta / rel
        # «..» por bordes y nombre una vez
        # (r163-08.5): split partía cada rel y
        # ruta.name se recalculaba dos veces por
        # fila cheats.
        nombre_cheat = ruta.name
        vale = bool(rel) and not rel.startswith("/") \
            and rel != ".." and not rel.startswith("../") \
            and not rel.endswith("/..") \
            and "/../" not in rel \
            and _RE_CHEAT_TXT.fullmatch(
                nombre_cheat) is not None \
            and nombre_cheat[:16] in mains \
            and carpeta_resuelta in ruta.resolve().parents \
            and _es_regular_sin_enlace(ruta)
        cheats_vistos[rel] = vale
        if not vale:
            return False
    return True

def _carpeta_kit_completa(carpeta, title):
    """game.tsv de este juego y shader_map no vacío, o el perfil
    dice que no hay NVN / trae captura (no_nvn_shaders). Un kit
    recién elegido sin mapa se fijaba como completo y la etapa
    de shaders moría sin caer a otro kit ni a pedir permiso:
    el reuse sin permiso ya lo miraba (R11), el kit nuevo no."""
    game_tsv = carpeta / "game.tsv"
    # Sin pre-mirar (r170-08.5): is_symlink
    # e is_file repetían lo que la lectura
    # por descriptor ya juzga (regular sin
    # enlace, con tope) y su None da el
    # mismo False.
    datos = _leer_bytes_acotado(game_tsv, MAX_HELD)
    if not datos:
        return False
    try:
        _revisar_game_tsv(datos, title)
    except Error:
        return False
    if not _filas_game_utiles(datos, carpeta):
        return False
    # Tabla conocida como carpeta/enlace/FIFO (o patches.tsv
    # imposible): el mapa y sus compañeras ya se miraban, pero
    # un shader_facts/bf_want/geo_pairs/pso_manifest.tsv.gz
    # carpeta (zip con shader_facts.tsv/x.tsv, perfil incluido
    # o restaurado que se sella a sí mismo) se fijaba completo
    # y _inputs_msl moría al sellar Metal, tras traducir todo,
    # sin caer a otro kit ni a pedir permiso; en APFS también
    # la variante de caso/ſ es la tabla que se abre en
    # minúsculas. Ausente vale; presente tiene que ser el
    # archivo regular que las lectoras de después exigen.
    conocidas = _TABLAS_CONOCIDAS_KIT
    presentes = {}
    try:
        for f in carpeta.iterdir():
            # Exacto primero y un lstat
            # (r170-08.5): casefold de cada
            # nombre de la carpeta (miles en un
            # perfil artesanal) e is_symlink/
            # is_file/lstat por tabla conocida.
            # Nombre una vez (r172-08.8): f.name
            # repartia la ruta hasta tres veces
            # por entrada de la carpeta del kit
            # (miles en un perfil artesanal).
            crudo = f.name
            nombre = crudo if crudo in conocidas \
                else crudo.casefold()
            if nombre not in conocidas:
                continue
            datos_tabla = f.lstat()
            if not stat.S_ISREG(datos_tabla.st_mode) \
                    or datos_tabla.st_size > (
                        MAX_HELD if nombre == "patches.tsv"
                        else MAX_DESCOMPRIMIDO):
                return False
            presentes.setdefault(nombre, []).append(f)
    except OSError:
        return False
    mapa = carpeta / "shader_map.tsv"
    # Un lstat (r170-08.5): enlace, existe,
    # es archivo y tamaño eran cuatro stat
    # del mapa en cada comprobación.
    try:
        datos_mapa = mapa.lstat()
    except OSError:
        datos_mapa = None
    if datos_mapa is not None \
            and not stat.S_ISREG(datos_mapa.st_mode):
        return False
    if datos_mapa is not None and datos_mapa.st_size > 0:
        # No basta «no vacío»: la etapa de shaders decide con
        # pa.map_keys del original (filas de paquete .bin con
        # más de 4 celdas), y un mapa solo-cabecera, basura,
        # comentado, de filas cortas o con .BIN en mayúsculas
        # se fijaba como completo y allí moría «no trae
        # shader_map.tsv» sin caer a otro kit ni a pedir
        # permiso. Espejo exacto de map_keys y de la
        # validación de la etapa de shaders, en streaming y
        # con el veredicto cacheado por stat: parar en la
        # primera fila válida (r36) dejaba fuera toda fila
        # inválida posterior (corta, .BIN, clave/etapa mala,
        # clave repetida en otro sitio, UTF-8 roto tras la
        # primera), el kit se fijaba como completo y la
        # etapa moría sin caer a otro kit ni a pedir permiso
        # (r68). Sin fila de paquete se cae a no_nvn/captura
        # de abajo, como en la etapa.
        # La clave incluye las compañeras (seen/pares): su
        # veredicto entra en el de completo (r69) y cambiar
        # solo una no debe reusar el anterior.
        def huella_stat(ruta):
            try:
                d = ruta.lstat()
            except OSError:
                return None
            return (d.st_dev, d.st_ino, d.st_size,
                    d.st_mtime_ns, d.st_ctime_ns)
        # Y las tablas de contenido (r72): cambiar solo el
        # pso_manifest/facts/bf_want no debe reusar el
        # veredicto anterior.
        clave_cache = (str(mapa), huella_stat(mapa)) + tuple(
            huella_stat(carpeta / nombre) for nombre in
            ("shader_seen.tsv", "shader_pairs.tsv",
             "pso_pairs.tsv")) + tuple(
            (nombre, huella_stat(ruta))
            for nombre in sorted(presentes)
            if nombre in ("pso_manifest.tsv",
                          "pso_manifest.tsv.gz", "bf_want.tsv",
                          "shader_map.tsv.conflicts.tsv",
                          "shader_facts.tsv",
                          "shader_facts_manual.tsv",
                          "shader_optional.tsv", "shader_files.tsv",
                          "shader_pairs_optional.tsv",
                          "pso_pairs_optional.tsv")
            for ruta in presentes[nombre])
        if clave_cache in _CACHE_MAPA:
            veredicto = _CACHE_MAPA[clave_cache]
            if veredicto is not None:
                return veredicto
        else:
            veredicto = _mapa_shader_valido(mapa)
            if veredicto and not (
                    _companeras_shaders_validas(carpeta)
                    and _tablas_kit_legibles(presentes)):
                veredicto = False
            # El False no se cachea: puede ser un error de
            # lectura transitorio y quedaría pegado toda la
            # etapa, como ya evita _CACHE_SHA con su None.
            if veredicto is not False:
                if len(_CACHE_MAPA) >= 64:
                    _CACHE_MAPA.clear()
                _CACHE_MAPA[clave_cache] = veredicto
            if veredicto is not None:
                return veredicto
    # Como pa.no_nvn_shaders del original: la PRIMERA fila
    # shader_note (Game.get) dice «no nvn shaders», o hay
    # captura. La subcadena en cualquier sitio (un comentario,
    # el name, otra fila, una segunda shader_note) marcaba
    # completo un kit sin mapa y la etapa de shaders moría
    # sin caer a otro kit ni a pedir permiso, porque allí
    # pa.no_nvn_shaders sí mira solo esa fila.
    sin_nvn = False
    # Sin decodificar ni partir el game.tsv
    # entero (r164-08.1): decode+split
    # copiaban los 16 MiB y materializaban
    # todas las líneas en cada comprobación,
    # también sin ninguna shader_note. Sin
    # los bytes no puede haber fila; con
    # ellos, líneas por find como en
    # _filas_game_utiles.
    if b"shader_note" in datos:
        texto_nvn = datos.decode("utf-8", "replace")
        inicio_nvn = 0
        while True:
            corte_nvn = texto_nvn.find("\n", inicio_nvn)
            linea = texto_nvn[inicio_nvn:] \
                if corte_nvn < 0 \
                else texto_nvn[inicio_nvn:corte_nvn]
            # Sin la subcadena no puede ser la fila
            # shader_note (r162-08.6): strip/lstrip
            # y el split con strip por celda se
            # pagaban en cada línea del game.tsv
            # (hasta 16 MiB) hasta dar con ella.
            if "shader_note" in linea:
                linea = linea[:-1] \
                    if linea.endswith("\r") else linea
                # Sin strip/lstrip que copien la
                # línea (r167-08.2): una fila de
                # 16 MiB con «shader_note» se
                # copiaba dos veces para mirar si
                # era vacía/comentario y otra la
                # clave al recortarla. Primer
                # carácter no blanco (isspace,
                # como strip) y clave recortada
                # por índices dicen lo mismo.
                ini_nvn = 0
                while ini_nvn < len(linea) \
                        and linea[ini_nvn].isspace():
                    ini_nvn += 1
                if ini_nvn < len(linea) \
                        and linea[ini_nvn] != "#":
                    corte_nvn_t = linea.find("\t")
                    fin_clave_nvn = corte_nvn_t \
                        if corte_nvn_t >= 0 else len(linea)
                    while fin_clave_nvn > 0 \
                            and linea[fin_clave_nvn - 1] \
                                .isspace():
                        fin_clave_nvn -= 1
                    # La clave recortada de antes
                    # también quitaba el blanco
                    # inicial: ini_nvn es ese corte.
                    if linea[ini_nvn:fin_clave_nvn] \
                            == "shader_note":
                        resto_nvn = linea[corte_nvn_t + 1:] \
                            if corte_nvn_t >= 0 else ""
                        # Por celda (r164-08.1): unir
                        # las celdas con tabulador y
                        # bajar el unido copiaba la
                        # línea otra vez; la frase no
                        # trae tabulador, así que no
                        # puede cruzar de celda.
                        # Sin partir ni bajar celdas
                        # (r166-08.10): split+strip+
                        # lower copiaban la fila
                        # shader_note entera (hasta
                        # 16 MiB) por celda; la frase
                        # no trae tabulador, así que
                        # no puede cruzar de celda, el
                        # strip de los bordes no la
                        # crea ni la rompe, y ningún
                        # carácter no ASCII baja a una
                        # letra de la frase (verificado
                        # en los 0x110000 escalares),
                        # así que buscarla en ASCII
                        # sin caso sobre el resto da
                        # lo mismo.
                        sin_nvn = bool(
                            _RE_SIN_NVN.search(resto_nvn))
                        break
            if corte_nvn < 0:
                break
            inicio_nvn = corte_nvn + 1
    captura = any(_es_regular_sin_enlace(carpeta / nombre)
                  for nombre in ("vk_capture.tsv", "gl_capture.tsv"))
    return sin_nvn or captura


def _sello_arbol(carpeta):
    """Sello de contenido de un árbol de kit (ruta, tamaño y
    SHA por archivo, con caché por stat en la etapa): distingue
    el kit nuevo del anterior tras una muerte en el swap y
    sigue casando tras restaurar el contenedor o reinstalar
    en LiveContainer, donde inode/ctime cambian con el mismo
    contenido y el sello stat anterior no casaba nunca (reuse
    imposible y _exigir_kit_estable fatal a mitad de build).
    Un sello de una versión anterior no casa: el kit se re-fija
    una vez. Los directorios (también vacíos) entran y el
    separador es NUL, imposible en un nombre: con tabulador,
    un nombre con tabulador/salto hacía el sello ambiguo y un
    directorio vacío podía aparecer/desaparecer sin cambiarlo."""
    huella = hashlib.sha256()
    try:
        if not _es_carpeta_sin_enlace(carpeta):
            return ""
        # Sin sorted() global (r146-08.14):
        # materializaba todos los Path del árbol
        # antes de sellar el primero; _paseo ya
        # recorre en orden determinista (hijos
        # ordenados por carpeta, pila explícita).
        # El sello cambia una vez y el kit se
        # re-fija, como con un sello anterior.
        prefijo_sello = _prefijo_carpeta(carpeta)
        for f in _paseo(carpeta):
            # Un lstat por entrada (r169-08.2):
            # is_symlink/is_file/is_dir y el
            # lstat del tamaño eran hasta cuatro
            # stat por archivo del kit. Mismo
            # sello: tamaño del mismo lstat.
            datos = f.lstat()
            if stat.S_ISLNK(datos.st_mode):
                return ""
            # Relativo por corte (r171-08.1),
            # mismo sello byte a byte.
            rel = _relativo_posix(f, carpeta, prefijo_sello)
            if stat.S_ISREG(datos.st_mode):
                sha = _sha256_cacheado(f, datos)
                if sha is None:
                    return ""
                # surrogateescape: un nombre no UTF-8 en el
                # árbol (contenedor restaurado) moría con
                # UnicodeEncodeError crudo en cada etapa en
                # vez de sellar el árbol que hay (r86).
                # Sin concatenar (r189-08.1):
                # la suma copiaba el relativo
                # codificado y la línea por
                # archivo del kit en cada sello.
                # Mismos bytes hasheados.
                huella.update(
                    rel.encode("utf-8", "surrogateescape"))
                huella.update(b"\0")
                huella.update(
                    f"{datos.st_size}:{sha}\n".encode())
            elif stat.S_ISDIR(datos.st_mode):
                huella.update(
                    rel.encode("utf-8", "surrogateescape"))
                huella.update(b"/\0dir\n")
            else:
                return ""
    except OSError:
        return ""
    return huella.hexdigest()


def _codificar_ruta_kit(ruta):
    # En b64, como entradas/importado: la ruta cruda con un
    # salto partía kit-fijado/kit-pendiente y el reuse firmado
    # (y la recuperación del pendiente) leía una ruta truncada
    # o rechazaba el registro entero, aunque el .pnk firmado
    # seguía en el teléfono.
    if not ruta:
        return ""
    return "b64:" + base64.b64encode(
        ruta.encode("utf-8", "surrogateescape")).decode()


def _decodificar_ruta_kit(valor):
    # Un fijado anterior trae la ruta cruda y vale igual.
    if not valor.startswith("b64:"):
        return valor
    try:
        return base64.b64decode(valor[4:], validate=True) \
            .decode("utf-8", "surrogateescape")
    except ValueError:
        return ""


def _texto_fijado(title, origen, version, sha, sello, ruta_kit=""):
    # ruta_kit solo para «pnk-firmado»: el reuse sin permiso
    # reverifica ese .pnk contra la confianza activa antes de
    # reusar sus patches/filas de código; sin ruta no hay reuse
    # firmado (un fijado anterior a esta fila pide permiso una
    # vez y se re-fija con ella).
    return (f"title_id\t{title}\norigen\t{origen}\n"
            f"version\t{version}\nsha256\t{sha}\n"
            f"sello\t{sello}\n"
            f"ruta_kit\t{_codificar_ruta_kit(ruta_kit)}\n"
            "completa\t1\n")


def _sello_fijado(trabajo):
    """Sello del kit fijado según kit-fijado.tsv, o None si no
    hay fijado legible con sello (formato anterior a R18)."""
    fijado = trabajo / "kit-fijado.tsv"
    tamano_fijado = _tamano_regular_sin_enlace(fijado)
    if tamano_fijado is None or tamano_fijado > 4096:
        return None
    try:
        filas = {}
        for linea in _lineas_registro(fijado):
            if not linea:
                continue
            clave, sep, valor = linea.partition("\t")
            if not sep or clave in filas:
                return None
            filas[clave] = valor
    except Error:
        return None
    # Forma exacta, como el reuse: con sello repetido ganaba el
    # primero que casara el árbol y el kit se daba por estable
    # con un fijado que el reuse rechaza entero.
    if filas.keys() not in _CLAVES_FIJADO \
            or filas["completa"] != "1" \
            or not _RE_SHA256.fullmatch(filas["sello"]):
        return None
    return filas["sello"]


def _exigir_kit_estable(trabajo):
    """El kit puesto en trabajo/kit es el que etapa_kit fijó:
    cambiarlo entre etapas (otro build, kit actualizado a
    mitad, restauración manual) mezclaba perfil de un kit con
    módulos/shaders de otro y terminar lo daba por listo."""
    sello = _sello_fijado(trabajo)
    if not sello or _sello_arbol(trabajo / "kit") != sello:
        raise Error("el kit de construcción cambió durante la "
                    "construcción: vuelve a construir")


def etapa_kit(a):
    # Permiso y kit coherentes también en el packer suelto,
    # espejo de Swift/C: un --kit-local con permiso 0/1 se
    # ignoraba en silencio y se construía con el incluido, el
    # descargado o el reuse en vez del archivo elegido.
    if bool(a.kit_local) != (a.permiso == 2):
        raise Error("elegiste un archivo de kit pero el permiso "
                    "no es el de kit local: no se construye con otro")
    herramientas = Path(a.herramientas)
    trabajo = Path(a.trabajo)
    perfil_app = _perfil_app(herramientas, trabajo, a.title)
    fijado = trabajo / "kit-fijado.tsv"
    # Sin «kit ya fijado» eterno: trabajo/ persiste entre builds y
    # el pin del original es por build. Antes, el primer kit que
    # entró ganaba para siempre: actualizar el kit del feed, traer
    # otro archivo o bajar un fix no cambiaba nada. Ahora cada
    # build reelige según su permiso; solo sin permiso se conserva
    # el kit ya fijado en el teléfono (caché, como el original).
    # Corte justo en el swap (kit apartado a kit-anterior, fijado
    # ya invalidado, staging sin poner): el anterior estaba entero
    # y sin permiso se pedía descargar de nuevo como si no hubiera
    # kit en el teléfono. Se restaura como fijado restaurado.
    anterior = trabajo / "kit-anterior"
    game_anterior = anterior / "games" / a.title / "game.tsv"
    if a.permiso == 0 and not fijado.is_file() \
            and not (trabajo / "kit").exists() \
            and not anterior.is_symlink() \
            and not (anterior / "games").is_symlink() \
            and not (anterior / "games" / a.title).is_symlink() \
            and _es_regular_sin_enlace(game_anterior):
        try:
            os.replace(anterior, trabajo / "kit")
            # Con kit-pendiente, reuse_fijado recupera el fijado
            # de verdad (origen/versión) por el sello; escribir
            # «restaurado» aquí lo perdía para siempre.
            if not (trabajo / "kit-pendiente.tsv").is_file():
                escribir_lf(fijado, _texto_fijado(
                    a.title, "restaurado", "", "",
                    _sello_arbol(trabajo / "kit")))
        except OSError:
            pass    # sin restauración manda el flujo normal (2)
    origen = None
    version_kit = ""
    sha_kit = ""
    ruta_kit_fijado = ""
    # El fijado anterior deja de valer en cuanto se toca el kit: si
    # el cambio se corta a medias (copytree, patches.py, disco), el
    # siguiente build sin permiso no debe reutilizar un kit a medias
    # con el fijado viejo como si estuviera entero.
    if a.permiso == 2 and not a.kit_local:
        raise Error("elegiste un archivo de kit pero no hay ninguno elegido")
    # El fijado se invalida justo antes del swap, no al empezar:
    # hacerlo al empezar destruía la caché reutilizable si la
    # descarga/extracción fallaba con el kit anterior intacto, y un
    # perfil parcial de la app (game.tsv sin shader_map) dejaba sin
    # reuse sin permiso a un kit completo ya en el teléfono.
    def preparar_staging(staging):
        # patches.py siempre es el de la app, nunca el del kit
        # (regla del original: el código viaja con la app, el
        # kit solo trae datos), y se pone en staging ANTES del
        # swap: hacerlo después, un fallo al copiarlo dejaba
        # el kit nuevo puesto sin fijado y el anterior ya
        # borrado, sin reuse posible.
        destino = staging / "games" / a.title
        if not _es_carpeta_sin_enlace(destino):
            raise Error("el kit no trae la carpeta de este "
                        "juego: no se pone")
        # Sufijo sin caso: un EVIL.PY/Patches.PY de la base del
        # perfil sobrevivía al glob exacto y en APFS el import
        # puede resolverlo como módulo.
        # En flujo (r180-08.1): list(_paseo)
        # retenía un Path por archivo del
        # staging (miles) antes de retirar el
        # primer código. _paseo cierra el
        # scandir de cada carpeta antes de
        # cederla y borrar una carpeta solo
        # ahorra visitar hijos ya borrados,
        # que antes eran no-ops. Mismo árbol.
        for py in _paseo(destino):
            # endswith, no suffix: un «.py» a secas tiene
            # suffix vacío en Path y sobrevivía como código.
            # Y claves/datos con espacio/punto final o como
            # carpeta (r89): el incluido/respaldo no pasa
            # por _revisar_entrada_zip.
            # Cola ASCII y un lstat (r170-08.8):
            # casefold del nombre entero, ruta
            # relativa e is_dir/is_symlink se
            # pagaban por archivo del staging
            # (miles), también el código que ya
            # salía por el sufijo. En ASCII la
            # cola de 6 baja igual; con no ASCII
            # manda el casefold de siempre.
            nombre_py = py.name
            es_codigo = nombre_py[-6:].lower().endswith(
                (".py", ".pyc", ".so", ".dylib")) \
                if nombre_py.isascii() \
                else nombre_py.casefold().endswith(
                    (".py", ".pyc", ".so", ".dylib"))
            if es_codigo:
                _limpiar_dir(py, "el código que traía el kit")
                continue
            try:
                es_carpeta = stat.S_ISDIR(
                    py.lstat().st_mode)
            except OSError:
                es_carpeta = False
            if _nombre_prohibido_kit(
                    py.relative_to(destino).as_posix(),
                    es_carpeta=es_carpeta):
                # Una carpeta llamada x.py también sale: unlink
                # moría con traceback crudo.
                _limpiar_dir(py, "el código que traía el kit")
        if _es_regular_sin_enlace((perfil_app / "patches.py")):
            try:
                _copiar_seguro(perfil_app / "patches.py",
                               destino / "patches.py", 64 << 20)
            except OSError as e:
                raise Error("no se pudo poner el patches.py de la app "
                            f"({type(e).__name__}): vuelve a construir") from None
    pendiente = trabajo / "kit-pendiente.tsv"

    def poner_staging(staging, origen_nuevo, version_nueva, sha_nueva,
                      ruta_nueva=""):
        fijado_previo = _leer_bytes_acotado(fijado, 4096)
        # Registro pendiente ANTES de invalidar el fijado y del
        # swap, con el sello del kit nuevo y del anterior:
        # morir entre el swap y escribir el fijado reconstruía
        # el kit como «restaurado» sin origen ni versión, y el
        # anti-rollback dejaba de ver la versión ya puesta (un
        # manifiesto viejo rebajaba el kit) y un kit sin firmar
        # pasaba a contar como restaurado. El sello dice cuál
        # de los dos kits quedó puesto.
        previo = {}
        if fijado_previo is not None:
            for linea in fijado_previo.decode(
                    "utf-8", "replace").split("\n"):
                clave, sep, valor = linea.partition("\t")
                if sep:
                    previo[clave] = valor
        escribir_lf(pendiente,
                    f"title_id\t{a.title}\n"
                    f"origen\t{origen_nuevo}\n"
                    f"version\t{version_nueva}\n"
                    f"sha256\t{sha_nueva}\n"
                    f"sello\t{_sello_arbol(staging)}\n"
                    f"ruta_kit\t{_codificar_ruta_kit(ruta_nueva)}\n"
                    f"previo_origen\t{previo.get('origen', '')}\n"
                    f"previo_version\t{previo.get('version', '')}\n"
                    f"previo_sha256\t{previo.get('sha256', '')}\n"
                    f"previo_ruta_kit\t{previo.get('ruta_kit', '')}\n"
                    f"previo_sello\t{_sello_arbol(trabajo / 'kit')}\n")
        _limpiar_dir(fijado, "el fijado anterior")
        # El kit anterior se aparta, no se borra: si el cambio
        # falla tras limpiarlo, el teléfono se quedaba sin kit y
        # sin permiso no había reuse aunque el anterior estaba bien.
        anterior = trabajo / "kit-anterior"
        _limpiar_dir(anterior, "la carpeta del kit anterior")
        apartado = False
        try:
            # lexists con un lstat
            # (r191-08.1): exists+is_symlink
            # y la ruta remontada tres
            # veces. Mismo veredicto.
            if _lexists(trabajo / "kit"):
                os.replace(trabajo / "kit", anterior)
                apartado = True
            os.replace(staging, trabajo / "kit")
        except OSError as e:
            if apartado and not (trabajo / "kit").exists():
                try:
                    os.replace(anterior, trabajo / "kit")
                    if fijado_previo is not None:
                        escribir_lf(fijado,
                                    fijado_previo.decode(
                                        "utf-8", "replace"))
                        pendiente.unlink(missing_ok=True)
                except OSError:
                    pass
            raise Error("no se pudo poner el kit en su carpeta "
                        f"({type(e).__name__}): vuelve a construir") from None
        # r251 (09-3): los dos rename del swap sin
        # fsync de trabajo/: un corte podia perder el
        # staging->kit con el pendiente (fsyncado) ya
        # puesto; el sello impedia reutilizar un kit
        # equivocado, pero se perdia el kit entero.
        try:
            _fsync_dir(trabajo)
        except OSError:
            pass
        # El kit nuevo ya está puesto: que no salga el apartado
        # no tumba el build ni deja el fijado sin escribir (el
        # siguiente poner_staging lo limpia antes de apartar).
        try:
            _limpiar_dir(anterior, "la carpeta del kit anterior")
        except Error:
            pass
    def completar_patches(staging):
        # Un kit zip que omite patches.tsv vale (es el de la app),
        # pero sin rellenarlo el build perdía las tablas de código
        # de la app en silencio: el original pone el kit sobre el
        # perfil incluido, no en su lugar.
        destino = staging / "games" / a.title / "patches.tsv"
        app_patches = perfil_app / "patches.tsv"
        # Un lstat (r177-08.10): is_file+is_symlink+
        # stat eran tres stat del patches de la app
        # en cada etapa; regular sin enlace y su
        # tamaño dicen lo mismo.
        if not destino.is_file() and (
                tamano_app := _tamano_regular_sin_enlace(
                    app_patches)) is not None:
            if tamano_app > MAX_HELD:
                raise Error("el patches.tsv de la app pasa de 16 MB: "
                            "no es un perfil de esta app")
            try:
                _copiar_seguro(app_patches, destino, MAX_HELD)
            except OSError as e:
                raise Error("no se pudo completar patches.tsv del kit "
                            f"({type(e).__name__}): vuelve a construir") from None
    def completar_play(staging):
        # profile.bin/seed/programs de la app (herramientas/
        # profiles/, assets del bundled) solo se copiaban en
        # la rama incluida: un kit local/descargado/.pnk sin
        # ellos salía sin seed/programs aunque la app los
        # trae, y terminar los borraba del pack en silencio
        # (el original pone el kit sobre el perfil incluido,
        # no en su lugar). Solo se rellena lo ausente o vacío:
        # lo que trae el kit manda. En forma remote no hay
        # profiles/ en tools.zip y esto no hace nada.
        if herramientas.is_symlink() or \
                (herramientas / "profiles").is_symlink():
            return
        for sufijo in ("profile.bin", "seed", "programs"):
            destino = staging / "profiles" / f"{a.title}.{sufijo}"
            # Un lstat por destino y play (r177-08.10):
            # is_file+is_symlink+stat (y otra vez
            # is_symlink/exists/is_file al limpiar)
            # eran hasta seis stat por sufijo y etapa.
            # Regular sin enlace con tamaño es el
            # mismo veredicto; presente no regular
            # (enlace, carpeta, FIFO) es lo que se
            # limpiaba, ausente no.
            try:
                datos_destino = destino.lstat()
            except OSError:
                datos_destino = None
            tamano_destino = datos_destino.st_size \
                if datos_destino is not None \
                and stat.S_ISREG(datos_destino.st_mode) else None
            if tamano_destino is not None \
                    and tamano_destino > 0 \
                    and (sufijo != "programs"
                         or _programs_valido(destino)):
                # programs con formato imposible tampoco
                # manda (r89): tapaba el bueno de la app y
                # el arranque lo rechazaba en silencio.
                continue
            play = herramientas / "profiles" / f"{a.title}.{sufijo}"
            tamano_play = _tamano_regular_sin_enlace(play)
            if tamano_play is None \
                    or not 0 < tamano_play <= MAX_HELD:
                continue
            if datos_destino is not None \
                    and tamano_destino is None:
                _limpiar_dir(destino, "el archivo de juego anterior")
            try:
                destino.parent.mkdir(parents=True, exist_ok=True)
                _copiar_seguro(play, destino, MAX_HELD)
            except OSError as e:
                if _es_sin_espacio(e):
                    raise _error_espacio(
                        "completar el kit") from None
                raise Error(
                    "no se pudo completar el archivo de juego "
                    f"del kit ({type(e).__name__}): vuelve a "
                    "construir") from None
    def reuse_fijado():
        # Reuse solo si el fijado es de este juego, está completo
        # sin filas repetidas ni ajenas y el game.tsv que hay hoy
        # sigue siendo el de este juego: sustituirlo tras fijar
        # el kit reutilizaba el perfil de otro juego sin permiso.
        # Origen/versión/sha también se validan: un fijado
        # plantado con un origen inventado o una versión con
        # separadores Unicode se copiaba al registro del pack.
        game_fijado = trabajo / "kit" / "games" / a.title / "game.tsv"
        # Muerte entre el swap y el fijado, con pendiente: el
        # sello del kit puesto dice si es el nuevo o el anterior
        # y se recupera su fijado entero, no un «restaurado».
        if not _lexists(fijado) \
                and _es_regular_sin_enlace(pendiente):
            try:
                filas_p = {}
                for linea in _lineas_registro(pendiente):
                    if not linea:
                        continue
                    clave, sep, valor = linea.partition("\t")
                    if not sep or clave in filas_p:
                        filas_p = {}
                        break
                    filas_p[clave] = valor
                sello_puesto = _sello_arbol(trabajo / "kit")
                elegido = None
                if filas_p.get("title_id") == a.title and sello_puesto:
                    if sello_puesto == filas_p.get("sello"):
                        elegido = (filas_p.get("origen", ""),
                                   filas_p.get("version", ""),
                                   filas_p.get("sha256", ""),
                                   sello_puesto,
                                   filas_p.get("ruta_kit", ""))
                    elif sello_puesto == filas_p.get("previo_sello") \
                            and filas_p.get("previo_origen"):
                        elegido = (filas_p["previo_origen"],
                                   filas_p.get("previo_version", ""),
                                   filas_p.get("previo_sha256", ""),
                                   sello_puesto,
                                   filas_p.get("previo_ruta_kit", ""))
                if elegido and elegido[0] in (
                        "local", "incluido", "descargado", "pnk",
                        "pnk-firmado", "restaurado") \
                        and _RE_VERSION_OPC.fullmatch(
                            elegido[1]) \
                        and _RE_SHA256_OPC.fullmatch(elegido[2]):
                    escribir_lf(fijado, _texto_fijado(
                        a.title, elegido[0], elegido[1],
                        elegido[2], elegido[3],
                        _decodificar_ruta_kit(elegido[4])))
                    pendiente.unlink(missing_ok=True)
            except (Error, OSError):
                pass
        # Muerte entre el swap y escribir el fijado: el kit ya
        # puesto está completo (staging se valida antes del
        # swap) pero sin fijado se pedía permiso/descarga como
        # si no hubiera kit. Se reconstruye como restaurado.
        if not _lexists(fijado) \
                and not (trabajo / "kit").is_symlink() \
                and not (trabajo / "kit" / "games").is_symlink() \
                and not game_fijado.parent.is_symlink() \
                and _carpeta_kit_completa(game_fijado.parent,
                                          a.title):
            try:
                escribir_lf(fijado, _texto_fijado(
                    a.title, "restaurado", "", "",
                    _sello_arbol(trabajo / "kit")))
            except OSError:
                pass
        tamano_fijado = _tamano_regular_sin_enlace(fijado)
        if tamano_fijado is None or tamano_fijado > 4096 \
                or not _es_regular_sin_enlace(game_fijado):
            return False
        filas_fijado = {}
        for linea in _lineas_registro(fijado):
            if not linea:
                continue
            clave, sep, valor = linea.partition("\t")
            if not sep or clave in filas_fijado:
                return False
            filas_fijado[clave] = valor
        # ruta_kit es de r25: un fijado anterior no la trae y
        # vale para todo menos para reusar firmado (abajo).
        if filas_fijado.keys() not in _CLAVES_FIJADO \
                or filas_fijado["title_id"] != a.title \
                or filas_fijado["completa"] != "1" \
                or filas_fijado["origen"] not in (
                    "local", "incluido", "descargado", "pnk",
                    "pnk-firmado", "restaurado") \
                or not _RE_VERSION_OPC.fullmatch(
                    filas_fijado["version"]) \
                or not _RE_SHA256_OPC.fullmatch(
                    filas_fijado["sha256"]) \
                or not _RE_SHA256.fullmatch(
                    filas_fijado["sello"]):
            return False
        # El árbol que hay hoy es el fijado: sustituir el
        # shader_map (o cualquier tabla) en trabajo/kit tras
        # fijar reutilizaba ese kit como si fuera el firmado/
        # descargado, sin permiso y sin decir nada. Un fijado
        # anterior a R18 no trae sello: no hay reuse sin
        # permiso y la siguiente elección de kit lo re-fija
        # con sello (migración de una vez).
        if _sello_arbol(trabajo / "kit") != filas_fijado["sello"]:
            return False
        # Completo también es patches.tsv: borrarlo (o cambiarlo en
        # un kit sin firmar) tras fijar reutilizaba el kit sin las
        # tablas de código de la app, o con unas que el kit sin
        # firmar nunca pudo poner, y el build seguía en silencio.
        kit_patches = game_fijado.parent / "patches.tsv"
        app_patches = perfil_app / "patches.tsv"
        app_game = _es_regular_sin_enlace((perfil_app / "game.tsv"))
        # «restaurado» es origen desconocido: como sin firmar,
        # sus patches solo valen si son los de la app.
        compara = filas_fijado["origen"] in (
            "local", "pnk", "incluido", "restaurado")
        # Tamaños una vez (r190-08.3): el
        # bloque juzgaba is_file/is_symlink/
        # exists/stat de ambos patches hasta
        # once veces por reuse. Presente sin
        # ser regular sin enlace (enlace,
        # FIFO, carpeta) es lexists con
        # tamaño None; ausente no. Mismos
        # veredictos.
        tam_app = _tamano_regular_sin_enlace(app_patches)
        tam_kit = _tamano_regular_sin_enlace(kit_patches)
        kit_no_regular = tam_kit is None \
            and _lexists(kit_patches)
        if tam_app is not None:
            if kit_no_regular or (
                    tam_kit is not None
                    and tam_kit > MAX_HELD):
                return False
            # Ausente ≠ vacío (r78): vacío firmado quita los
            # de la app; app vacía + ausente/vacío, sin patches.
            if tam_kit is None or tam_kit == 0:
                if tam_app and not (
                        tam_kit is not None
                        and not compara):
                    return False
            elif compara and (
                    tam_app > MAX_HELD
                    or _leer_bytes_acotado(kit_patches, MAX_HELD)
                    != _leer_bytes_acotado(app_patches, MAX_HELD)):
                return False
        elif kit_no_regular:
            return False
        elif compara and tam_kit is not None and not (
                filas_fijado["origen"] == "incluido"
                and not app_game):
            # Sin patches de la app, los sin firmar/restaurado
            # no reusan con privilegio de firmado (solo se
            # miraba «restaurado», r78); incluido sin game de
            # la app sigue caché, como en CODE_KEYS.
            return False
        if filas_fijado["origen"] in ("pnk", "restaurado") or (
                filas_fijado["origen"] == "incluido" and app_game):
            # Gemelo de patches (r45): un .pnk sin firmar solo
            # pudo fijarse con las filas CODE_KEYS de la app de
            # entonces; si la app cambió su perfil después, el
            # reuse sin permiso seguía concediendo las filas
            # viejas contra el perfil nuevo sin reverificar.
            # «incluido» igual cuando la app trae game.tsv pero
            # su perfil ya no está completo (si estuviera, se
            # repone entero antes del reuse): el kit incluido
            # de la versión anterior reusaba sus filas contra
            # el perfil nuevo. Sin game.tsv de la app, el
            # incluido sigue siendo la caché de confianza.
            # «local» queda fuera: el zip local sin firmar no
            # limita CODE_KEYS (paridad del original).
            datos_kit = _leer_bytes_acotado(game_fijado, MAX_HELD)
            if datos_kit is None:
                return False
            mias = _filas_codigo(datos_kit)
            suyas = _filas_codigo(_leer_bytes_acotado(
                perfil_app / "game.tsv", MAX_HELD) or b"")
            if any(mias.get(clave, []) != suyas.get(clave, [])
                   for clave in CLAVES_CODIGO_PNK):
                return False
        if filas_fijado["origen"] == "pnk-firmado":
            # El reuse también es un pack futuro: sin
            # reverificar el .pnk contra la confianza activa,
            # una delegación revocada/caducada tras fijar
            # seguía concediendo patches y filas CODE_KEYS
            # en cada build sin permiso (la extracción de
            # r24 solo reverificaba con permiso 2). Sin el
            # .pnk, con otra huella o ya sin nivel firmado,
            # no hay reuse: se pide permiso/descarga.
            ruta_pnk = Path(_decodificar_ruta_kit(
                filas_fijado.get("ruta_kit", "")))
            if not filas_fijado["sha256"] \
                    or "\0" in str(ruta_pnk) \
                    or not _es_pnk(ruta_pnk) \
                    or (tam_pnk := _tamano_regular_sin_enlace(
                            ruta_pnk)) is None \
                    or tam_pnk > MAX_KIT \
                    or _sha256_archivo(ruta_pnk, MAX_KIT) \
                    != filas_fijado["sha256"] \
                    or _nivel_kit_local(
                        ruta_pnk, a.title,
                        filas_fijado["sha256"]) >= 2:
                return False
        # Ponible también, espejo de Contexto._poner_kit: el
        # restaurado se sella a sí mismo sobre el árbol que haya
        # (sin fijado/pendiente, o kit-anterior apartado) y un
        # helper.py/.so o una carpeta .kit-puesto entraban en
        # ese sello, el reuse daba el kit por bueno sin permiso
        # y la etapa siguiente moría «trae código»/«marca que
        # no es un archivo» sin caer a pedir permiso ni a otro
        # kit, en cada build. Enlace/FIFO ya dan sello vacío y
        # no reusaban; el patches.py de la raíz sí vale (es el
        # de la app que preparar_staging pone).
        marca_puesto = game_fijado.parent / ".kit-puesto"
        # Un stat siguiendo (r190-08.3):
        # exists()+is_file() eran dos; enlace
        # roto o ausente pasa, presente no
        # regular no, como antes.
        try:
            marca_regular = stat.S_ISREG(
                marca_puesto.stat().st_mode)
        except OSError:
            marca_regular = True
        if not marca_regular:
            return False
        for f in _paseo(game_fijado.parent):
            # Relativo una vez (r170-08.10): se
            # construía dos veces por archivo
            # del kit fijado (miles) y el
            # patches.py de la raíz se juzgaba
            # prohibido para descartarlo después.
            try:
                datos_f = f.stat()
            except OSError:
                continue
            if not stat.S_ISREG(datos_f.st_mode):
                continue
            rel_f = f.relative_to(
                game_fijado.parent).as_posix()
            if rel_f != "patches.py" \
                    and _nombre_prohibido_kit(rel_f):
                return False
        return _carpeta_kit_completa(game_fijado.parent, a.title)
    if a.permiso == 2 and a.kit_local:
        progreso(0, 1, "comprobando el archivo de kit")
        ruta_kit = Path(a.kit_local)
        # Extracción en staging y cambio al final: sin restos del
        # kit anterior mezclados y, si este falla, el kit que ya
        # estaba en el teléfono sigue entero.
        tam_kit_local = _tamano_regular(ruta_kit)
        if tam_kit_local is None or tam_kit_local > MAX_KIT:
            raise Error("el archivo de kit no existe o pasa de 64 MB: "
                        "no es un kit de esta app")
        sha_kit = _sha256_archivo(ruta_kit, MAX_KIT)
        staging = trabajo / "kit-nuevo"
        _limpiar_dir(staging, "la carpeta temporal del kit")
        try:
            if _es_pnk(ruta_kit):
                version_kit, nivel = _extraer_pnk(
                    ruta_kit, staging, a.title, perfil_app)
                origen = "pnk" if nivel >= 2 else "pnk-firmado"
                if origen == "pnk-firmado":
                    ruta_kit_fijado = str(ruta_kit)
            else:
                _extraer_kit(ruta_kit, staging, a.title, firmado=False)
                # patches.tsv sin firmar: solo el de la app, byte a byte.
                kit_patches = staging / "games" / a.title / "patches.tsv"
                app_patches = perfil_app / "patches.tsv"
                tam_app_local = _tamano_regular_sin_enlace(
                    app_patches)
                if _tamano_regular(kit_patches) is not None and (
                        tam_app_local is None
                        or tam_app_local > MAX_HELD
                        or _leer_bytes_acotado(kit_patches, MAX_HELD) != _leer_bytes_acotado(app_patches, MAX_HELD)):
                    raise Error("el kit local cambia patches.tsv y no está firmado: "
                                "eso solo lo puede hacer un kit firmado")
                completar_patches(staging)
                origen = "local"
            completar_play(staging)
            preparar_staging(staging)
            if not _carpeta_kit_completa(
                    staging / "games" / a.title, a.title):
                raise Error("ese archivo de kit no trae el perfil "
                            "completo de este juego (sin "
                            "shader_map.tsv): no se usa")
        except BaseException:
            # Sin staging a medias ocupando sitio ni mezclándose
            # con el kit que ya estaba en el teléfono.
            shutil.rmtree(staging, ignore_errors=True)
            raise
        if _sha256_archivo(ruta_kit, MAX_KIT) != sha_kit:
            shutil.rmtree(staging, ignore_errors=True)
            raise Error("el archivo de kit cambió mientras se "
                        "comprobaba: vuelve a construir")
        poner_staging(staging, origen, version_kit, sha_kit,
                      ruta_kit_fijado)
    elif _incluido_sellado(herramientas, trabajo, a.title,
                           perfil_app):
        # Perfil completo incluido en tools.zip (forma bundled):
        # no hace falta descargar nada ni pedir permiso, y manda
        # sobre la descarga aunque haya permiso. Sin mapa (forma
        # remote del original) o con el sello cambiado cae a
        # descargar/reutilizar/pedir permiso de abajo. Destino
        # limpio, sin restos del kit anterior.
        staging = trabajo / "kit-nuevo"
        _limpiar_dir(staging, "la carpeta temporal del kit")
        try:
            # copytree sigue enlaces: un enlace en el perfil/respaldo
            # metía contenido de fuera como si fuera de la app.
            # Un solo paseo (r170-08.1), mismo
            # orden de errores: enlace, tipo,
            # tamaño. Un FIFO/dispositivo en el
            # perfil colgaba copytree para
            # siempre abriéndolo como archivo, y
            # sin tope total un shader_map de
            # gigabytes se copiaba entero al
            # staging y llenaba el disco.
            hay_enlace, hay_no_archivo, total_perfil = \
                _resumen_arbol(perfil_app)
            if hay_enlace:
                raise Error("el perfil incluido trae un enlace: no se usa")
            if hay_no_archivo:
                raise Error("el perfil incluido trae algo que no "
                            "es un archivo: no se usa")
            if total_perfil > MAX_DESCOMPRIMIDO:
                raise Error("el perfil incluido pasa de 256 MB: "
                            "no se usa")
            destino = staging / "games" / a.title
            shutil.copytree(perfil_app, destino)
            completar_play(staging)
            preparar_staging(staging)
            if not _carpeta_kit_completa(destino, a.title):
                raise Error("el perfil incluido no está completo: "
                            "no se usa")
        except BaseException:
            shutil.rmtree(staging, ignore_errors=True)
            raise
        poner_staging(staging, "incluido", VERSION_APP, "")
        origen = "incluido"
        version_kit = VERSION_APP
    elif a.permiso == 1:
        progreso(0, 2, "descargando el manifiesto firmado de kits")
        try:
            filas = _manifiesto_kits()
        except Error:
            # Permiso de descarga no es obligación de descargar:
            # sin red, un kit ya fijado y completo en el iPhone
            # construía igual en el original (pinned) y aquí el
            # build moría aunque no hiciera falta bajar nada.
            if reuse_fijado():
                progreso(1, 1, "sin conexión: se usa el kit ya "
                               "en el iPhone")
                return 0
            raise
        fila = filas.get(a.title)
        if not fila:
            # Sin fila usable (retirado, baseline o min_app de
            # una app más nueva) tampoco se pierde el fijado.
            if reuse_fijado():
                progreso(1, 1, "la release no trae kit usable: "
                               "se usa el kit ya en el iPhone")
                return 0
            raise Error(f"la release de kits no tiene kit para {a.title}")
        # Anti-rollback de kit: un manifiesto firmado viejo (caché
        # del camino pese al ?t=, o release retirada) rebajaba el
        # kit ya fijado a una versión anterior sin decir nada.
        if reuse_fijado():
            version_fijada = ""
            try:
                for linea in _lineas_registro(fijado):
                    clave, _, valor = linea.partition("\t")
                    if clave == "version":
                        version_fijada = valor
            except Error:
                pass
            # Versión fijada de 2 o 4 partes (un .pnk local no
            # promete x.y.z): con el patrón de 3 partes el
            # anti-rollback se saltaba y la descarga rebajaba.
            fijada_t = _tupla_version(version_fijada)
            if fijada_t is not None and \
                    _tupla_version(fila["version"]) < fijada_t:
                progreso(1, 1, "la release trae un kit más viejo "
                               "que el ya en el iPhone: se usa ese")
                return 0
        # _no_es_carpeta con un lstat
        # (r191-08.1): la forma de tres
        # stat quedaba en kits, shaders
        # e importado tras r189. Mismo
        # veredicto.
        if _no_es_carpeta(trabajo / "kits"):
            # La caché caía fuera de trabajo siguiendo el
            # enlace, o mkdir moría con traceback si kits era
            # un archivo/FIFO plantado.
            _limpiar_dir(trabajo / "kits",
                         "la caché de kits anterior")
        cache = trabajo / "kits" / (fila["sha256"] + ".zip")
        # La caché se verifica siempre: antes un zip truncado de una
        # descarga cortada se usaba para siempre sin casar su huella.
        try:
            en_cache = _tamano_regular_sin_enlace(cache) \
                    == fila["tamano"] \
                and _sha256_archivo(cache, MAX_KIT) == fila["sha256"]
        except OSError:
            en_cache = False
        if not en_cache:
            progreso(1, 2, "descargando el kit del juego")
            # Con bytes: un kit de decenas de MB sin progreso
            # parecía colgado y se cancelaba a mitad.
            try:
                # Tope = tamaño declarado en el manifiesto
                # firmado, no MAX_KIT: el permiso era bajar ese
                # kit, no hasta 64 MB de lo que sirviera el host.
                datos = _descargar(
                    BASE_KITS + fila["archivo"], fila["tamano"],
                    # Segunda mitad de la etapa
                    # (r239-08.3): el manifiesto ya
                    # enseñó 1/2 y los bytes desde 0
                    # hacían retroceder el % total.
                    lambda n: progreso(
                        fila["tamano"] + n,
                        2 * fila["tamano"],
                        "descargando el kit del juego"))
            except Error:
                if reuse_fijado():
                    progreso(1, 1, "no se pudo descargar: se usa "
                                   "el kit ya en el iPhone")
                    return 0
                raise
            if len(datos) != fila["tamano"] or \
                    hashlib.sha256(datos).hexdigest() != fila["sha256"]:
                raise Error("el kit descargado no coincide con el manifiesto firmado")
            cache.parent.mkdir(parents=True, exist_ok=True)
            parcial = cache.with_suffix(".zip.parcial")
            _escribir_bytes_seguro(parcial, datos)
            os.replace(parcial, cache)
        staging = trabajo / "kit-nuevo"
        _limpiar_dir(staging, "la carpeta temporal del kit")
        try:
            _extraer_kit(cache, staging, a.title, firmado=True)
            # La caché se verificó antes de extraer; si cambió
            # entre medias, lo extraído no es el kit firmado del
            # manifiesto aunque se fije como «descargado» (el
            # kit local ya se reverificaba tras extraer).
            try:
                cache_cambio = cache.stat().st_size != fila["tamano"] \
                    or _sha256_archivo(cache, MAX_KIT) != fila["sha256"]
            except OSError:
                cache_cambio = True
            if cache_cambio:
                raise Error("el kit en caché cambió mientras se "
                            "extraía: no se usa")
            completar_patches(staging)
            completar_play(staging)
            preparar_staging(staging)
            if not _carpeta_kit_completa(
                    staging / "games" / a.title, a.title):
                raise Error("el kit descargado no trae el perfil "
                            "completo de este juego (sin "
                            "shader_map.tsv)")
        except Error:
            shutil.rmtree(staging, ignore_errors=True)
            if reuse_fijado():
                progreso(1, 1, "el kit descargado no está "
                               "completo: se usa el kit ya en "
                               "el iPhone")
                return 0
            raise
        except BaseException:
            shutil.rmtree(staging, ignore_errors=True)
            raise
        poner_staging(staging, "descargado", fila["version"],
                      fila["sha256"])
        # La caché guarda un zip por huella: cada kit nuevo
        # dejaba el anterior (hasta 64 MB) para siempre en
        # trabajo/kits. Solo queda el que se acaba de fijar.
        for viejo in (trabajo / "kits").glob("*"):
            # Sin caso: un .ZIP/.ZIP.parcial viejo no se podaba
            # y ocupaba la caché para siempre.
            # Cola bajada (r167-08.10), como
            # la de .tsv: el nombre entero se
            # bajaba para mirar el sufijo.
            if viejo != cache and (
                    viejo.name.endswith(
                        (".zip", ".zip.parcial"))
                    or viejo.name[-12:].lower().endswith(
                        (".zip", ".zip.parcial"))):
                try:
                    _limpiar_dir(viejo, "el kit descargado anterior")
                except Error:
                    pass
        origen = "descargado"
        version_kit = fila["version"]
        sha_kit = fila["sha256"]
    elif reuse_fijado():
        progreso(1, 1, "kit ya en el iPhone (sin descargar nada)")
        return 0
    else:
        # Sin kit y sin permiso: parar ANTES de escribir nada (2).
        print("sin kit en el iPhone y sin permiso de descarga", flush=True)
        return 2
    # completa va la última: es la marca de que kit, patches.py y
    # registro quedaron enteros (sin ella no hay reuse sin permiso).
    escribir_lf(fijado, _texto_fijado(
        a.title, origen, version_kit, sha_kit,
        _sello_arbol(trabajo / "kit"), ruta_kit_fijado))
    (trabajo / "kit-pendiente.tsv").unlink(missing_ok=True)
    progreso(1, 1, f"kit listo ({origen})")
    return 0


# ------------------------------------------- actualización y DLC (AOC)
#
# El original (BuildService) importa base + actualización + DLC en
# una sola pasada: inputs() lleva todos los archivos y el importador
# escribe el .nup (o el directo nsp-direct.tsv) con base,
# update/<versión> y addon/<title ID>. Aquí el backend C de importar
# solo recibe ruta_juego (el base), así que el constructor Swift deja
# trabajo/entradas.tsv con todo lo que el escaneo encontró y esta
# pieza reimporta con todas las entradas antes del scan, en la
# primera etapa Python tras importar (reescribir). La huella de las
# entradas aplicadas evita reimportar en cada etapa y en cada build
# sin cambios; si las entradas cambian (llega un DLC, se quita la
# actualización), se reimporta y el paquete de shaders se invalida,
# porque el split anterior no vio esos RomFS.

EXTENSIONES_VOLCADO = {".nsp", ".xci", ".nsz", ".xcz"}
EXTENSIONES_DIRECTO = frozenset({".nsp", ".xci"})


def _lineas_registro(ruta):
    """Líneas de un registro TSV propio, cortadas solo por \\n:
    splitlines también corta en \\v, \\f, U+0085, U+2028… y una
    ruta con uno de esos caracteres se leía truncada."""
    # Con tope y solo archivo regular sin enlace: un registro
    # de gigabytes se leía entero en RAM en cada etapa, un
    # FIFO colgaba la lectura para siempre y un enlace leía
    # el registro de fuera de trabajo como si fuera el propio.
    try:
        datos = os.lstat(ruta)
    except OSError:
        raise Error(f"el registro {ruta.name} no se puede leer: "
                    "vuelve a construir") from None
    if not stat.S_ISREG(datos.st_mode) or datos.st_size > (1 << 20):
        raise Error(f"el registro {ruta.name} no es un archivo "
                    "regular o es demasiado grande: vuelve a construir")
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as f:
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                raise Error(f"el registro {ruta.name} no es un archivo "
                            "regular: vuelve a construir")
            crudo = f.read((1 << 20) + 1)
    except OSError:
        raise Error(f"el registro {ruta.name} no se puede leer: "
                    "vuelve a construir") from None
    if len(crudo) > (1 << 20):
        raise Error(f"el registro {ruta.name} es demasiado grande: "
                    "vuelve a construir")
    return [linea[:-1] if linea.endswith("\r") else linea
            for linea in crudo.decode(
                "utf-8", errors="replace").split("\n")]


def _entradas(trabajo):
    """[(tipo, ruta)] de trabajo/entradas.tsv (base/actualizacion/
    dlc, ruta absoluta), sin repetidas; [] si el constructor no lo
    dejó (builds antiguos o uso en ordenador).

    Una línea dañada es error, no una entrada que se salta: saltarla
    construía solo el base fingiendo que la actualización/DLC que
    el escaneo encontró habían entrado."""
    registro = trabajo / "entradas.tsv"
    try:
        datos_registro = os.lstat(registro)
    except FileNotFoundError:
        return []
    except OSError:
        raise Error("la lista de archivos a construir "
                    "(entradas.tsv) no se puede leer: vuelve a "
                    "escanear la carpeta de juegos") from None
    if not stat.S_ISREG(datos_registro.st_mode):
        # Una carpeta/FIFO con ese nombre se leía como «sin
        # entradas» y se construía solo el base fingiendo que
        # la actualización/DLC habían entrado.
        raise Error("la lista de archivos a construir "
                    "(entradas.tsv) no es un archivo: vuelve a "
                    "escanear la carpeta de juegos")
    entradas, vistas = [], {}
    lineas_vistas = 0
    for linea in _lineas_registro(registro):
        if not linea:
            continue
        # Corte durante el bucle, no al final: miles de líneas
        # (duplicadas o no) hacían resolve+stat por línea antes
        # del rechazo por pasar de 256 entradas.
        lineas_vistas += 1
        if lineas_vistas > 512 or len(entradas) > 256:
            raise Error("la lista de archivos a construir trae "
                        "demasiadas entradas: vuelve a escanear la "
                        "carpeta de juegos")
        tipo, sep, valor = linea.partition("\t")
        # Tramo recortado por índices
        # (r168-08.10): strip copiaba el tipo
        # entero de cada línea para compararlo
        # con tres literales de ≤13; fuera de
        # ese largo no casa y no se copia.
        ini, fin = 0, len(tipo)
        while ini < fin and tipo[ini].isspace():
            ini += 1
        while fin > ini and tipo[fin - 1].isspace():
            fin -= 1
        tipo = tipo[ini:fin] if fin - ini <= 13 else "" 
        # Sin strip del valor: una ruta que empieza o termina en
        # espacio es esa ruta, no otra; Swift manda en b64 las que
        # llevan tabulador/salto/retorno o espacios en los bordes.
        if not sep or tipo not in ("base", "actualizacion", "dlc") \
                or not valor:
            raise Error("la lista de archivos a construir "
                        "(entradas.tsv) trae una línea dañada: vuelve "
                        "a escanear la carpeta de juegos")
        if valor.startswith("b64:"):
            try:
                valor = base64.b64decode(valor[4:], validate=True) \
                    .decode("utf-8")
            except ValueError:
                raise Error("la lista de archivos a construir "
                            "(entradas.tsv) trae una ruta que no se "
                            "puede leer: vuelve a escanear la carpeta "
                            "de juegos") from None
        if not valor.startswith("/") \
                or _RE_CONTROL_RUTA.search(valor):
            raise Error("la lista de archivos a construir "
                        "(entradas.tsv) trae una ruta que no es "
                        "absoluta: vuelve a escanear la carpeta de juegos")
        # El mismo archivo por otra grafía (/a/./x, enlace, caso
        # APFS) es el mismo: con la clave cruda entraba como base
        # y como DLC a la vez y el importador lo recibía dos veces.
        # Por hardlink también: otra ruta, mismo inode.
        # Path una vez (r173-08.7): se
        # construia dos veces por linea del
        # registro (hasta 512) para resolve
        # y stat. Mismas claves.
        ruta_valor = Path(valor)
        claves = {_clave_ruta(str(ruta_valor.resolve()))}
        try:
            datos = ruta_valor.stat()
            claves.add(f"inode:{datos.st_dev}:{datos.st_ino}")
        except OSError:
            pass
        repetida = next((c for c in claves if c in vistas), None)
        if repetida is not None:
            if vistas[repetida] != tipo:
                raise Error("la lista de archivos a construir pone "
                            "el mismo archivo como base y como "
                            "actualización/DLC: vuelve a escanear la "
                            "carpeta de juegos")
            continue
        for clave in claves:
            vistas[clave] = tipo
        entradas.append((tipo, Path(valor)))
    # Tope de entradas: el registro admite 1 MB y miles de DLC
    # falsos retenían la importación (resolve+stat por línea y
    # el importador recibiéndolos todos). Ningún juego trae
    # cientos de DLC sueltos junto al base.
    if len(entradas) > 256:
        raise Error("la lista de archivos a construir trae "
                    "demasiadas entradas: vuelve a escanear la "
                    "carpeta de juegos")
    # Orden canónico, no el del escaneo: el base primero y el
    # resto por tipo y ruta. Con el orden de la carpeta, la
    # huella de entradas aplicadas y el orden de importación
    # cambiaban entre escaneos del mismo juego y se reimportaba
    # (y se invalidaba el split) sin que nada hubiera cambiado.
    orden = {"base": 0, "actualizacion": 1, "dlc": 2}
    entradas.sort(key=lambda e: (orden[e[0]], str(e[1])))
    return entradas

def _ruta_registro(valor):
    """Ruta de importado.tsv: el backend C la manda en b64: si
    lleva tabulador/salto/retorno, que partirían el registro.
    Una ruta que no decodifica, no es absoluta o trae controles
    no vale: antes el b64 roto se escaneaba como ruta literal
    «b64:…» y una relativa contra el cwd de la etapa."""
    if valor.startswith("b64:"):
        try:
            valor = base64.b64decode(valor[4:], validate=True) \
                .decode("utf-8")
        except ValueError:
            return None
    if not valor.startswith("/") \
            or _RE_CONTROL_RUTA.search(valor):
        return None
    return Path(valor)


def _huella_entradas(entradas):
    huella = hashlib.sha256()
    for tipo, ruta in entradas:
        try:
            datos = ruta.stat()
            marca = f"{datos.st_size}:{datos.st_mtime_ns}:{datos.st_ctime_ns}:{datos.st_ino}"
        except OSError:
            marca = "ausente"
        # Encuadre con NUL, no tabulador/salto: las rutas con
        # tabulador y salto son legítimas (van en b64 en
        # entradas.tsv) y una sola entrada cuyo nombre
        # incrustaba «\t<marca>\ndlc\t<otra ruta>» daba la
        # misma huella que base+DLC (r51, demostrado), así
        # que el reuse/estabilidad no veía el cambio de
        # entradas. Una ruta no puede llevar NUL.
        huella.update(f"{tipo}\0{ruta}\0{marca}\0".encode())
    return huella.hexdigest()


def _marca_binario_app():
    """Stat del binario de la app (helpers C, importador y
    traductor enlazados en él): actualizar la app sin tocar
    tools.zip reutilizaba módulos convertidos con el rwspin/
    zbic anterior y la importación completa del importador
    anterior, porque ningún sello miraba el binario."""
    binario = os.environ.get("PN_BINARIO_APP")
    if binario:
        try:
            d = Path(binario).stat()
            return (f"{d.st_size}:{d.st_mtime_ns}:"
                    f"{d.st_ctime_ns}:{d.st_ino}")
        except OSError:
            pass
    return "sin-binario"


def _huella_entradas_actual(trabajo):
    return _huella_entradas(_entradas(trabajo))


def _exigir_entradas_estables(trabajo):
    """Las entradas de reescribir son las de ahora: añadir un
    DLC (o cambiar el base) entre etapas reimportaba en el
    Contexto de terminar y el pack salía «listo» con filas
    aoc/romfs nuevas sin split ni conversión de ese DLC."""
    registrada = ""
    registro = trabajo / "reescrito.tsv"
    if _es_regular_sin_enlace(registro):
        try:
            for linea in _lineas_registro(registro):
                clave, sep, valor = linea.partition("\t")
                if sep and clave == "entradas":
                    registrada = valor
                    break
        except Error:
            registrada = ""
    if not registrada \
            or registrada != _huella_entradas_actual(trabajo):
        raise Error("los archivos del juego cambiaron durante "
                    "la construcción: vuelve a construir")


def _invalidar_shaders(trabajo):
    """El split anterior se hizo sin estas entradas: su paquete y
    sus tablas no valen (etapa_encontrar los reutilizaría)."""
    # shaders/ por enlace: _limpiar_dir mira pkg, no su padre, y
    # borraba el paquete/tablas de fuera de trabajo. El enlace se
    # retira como enlace y no se toca su destino.
    if _no_es_carpeta(trabajo / "shaders"):
        _limpiar_dir(trabajo / "shaders",
                     "la carpeta de shaders anterior")
        return
    _limpiar_dir(trabajo / "shaders" / "pkg", "el paquete de shaders anterior")
    for nombre in ("shader_map.tsv", "shader_facts.tsv",
                   "shader_pairs.tsv", "pso_pairs.tsv",
                   "sin-shaders.tsv", "pkg-origen.tsv"):
        _limpiar_dir(trabajo / "shaders" / nombre,
                     "las tablas del split anterior")


def _lib_importador():
    """nximport enlazado en la app, por ctypes sobre el binario
    principal (como _traductor). Sin él, error veraz."""
    import ctypes
    binario = os.environ.get("PN_BINARIO_APP")
    try:
        lib = ctypes.CDLL(binario) if binario else ctypes.CDLL(None)
        lib.nximport_keys.argtypes = [ctypes.c_char_p]
        lib.nximport_keys.restype = ctypes.c_int
        for nombre in ("nximport_write_nup", "nximport_extract_exefs"):
            fn = getattr(lib, nombre)
            fn.argtypes = [ctypes.c_char_p,
                           ctypes.POINTER(ctypes.c_char_p),
                           ctypes.c_int, ctypes.c_char_p,
                           ctypes.c_void_p, ctypes.c_void_p]
            fn.restype = ctypes.c_int
        lib.nximport_last_error.argtypes = []
        lib.nximport_last_error.restype = ctypes.c_char_p
        lib.nximport_cancel.argtypes = [ctypes.c_int]
        lib.nximport_cancel.restype = None
    except (OSError, AttributeError):
        raise Error("el importador de juegos (nximport) no está "
                    "enlazado en la app: no se puede importar la "
                    "actualización/DLC") from None
    return lib


def _error_importador(lib):
    # Texto crudo del importador: puede ecoar la ruta de las
    # claves o una línea de clave; a la tarjeta va saneado.
    texto = lib.nximport_last_error()
    if not texto:
        return "sin motivo"
    return _sanear_motivo(texto.decode("utf-8", "replace")) \
        or "sin motivo"


def _progreso_importador():
    """Callback de progreso de nximport -> líneas progress en
    español, con freno por porcentaje (lo llaman hilos del
    importador; imprimir es lo único que se hace)."""
    import ctypes
    ultimo = [None]

    def al_progresar(_usuario, paso, hechos, total):
        if total <= 0 or hechos < 0:
            return
        # Entero y saturado: hechos*100/total en float
        # desbordaba con longlong enormes y hechos>total
        # imprimía porcentajes imposibles en la tarjeta.
        porcentaje = min(100, hechos * 100 // total)
        nombre = paso.decode("utf-8", "replace") if paso else ""
        if nombre.startswith("update/"):
            texto = "importando la actualización"
        elif nombre.startswith("addon/"):
            texto = "importando un DLC"
        elif nombre.startswith("base/"):
            texto = "importando el juego base"
        elif nombre in ("probe", "exefs"):
            texto = "importando el juego con su actualización y DLC"
        else:
            texto = "importando el juego"
        # El freno es por % y paso (r266-08.2):
        # solo por % el cambio de base a
        # actualización/DLC al mismo % no se
        # enseñaba y la tarjeta seguía diciendo
        # el paso anterior hasta que el % se
        # movía.
        if (porcentaje, texto) == ultimo[0]:
            return
        ultimo[0] = (porcentaje, texto)
        progreso(min(hechos, total), total, texto)

    tipo = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_char_p,
                            ctypes.c_longlong, ctypes.c_longlong)
    return tipo(al_progresar)


def _asegurar_importacion(a, trabajo, principal):
    """La ruta efectiva a escanear si hubo que reimportar con la
    actualización/DLC, o None si vale la importación del backend C
    (sin entradas registradas, carpeta de volcado o .nup —ya traen
    dentro su actualización y sus DLC—, o entradas ya aplicadas).

    Directo (NSP/XCI sin comprimir) primero, como el backend y como
    el original con directoNSP; si el directo no puede (contenido
    comprimido disfrazado), .nup con todas las entradas. Un fallo
    de las dos vías es error con el motivo del importador, nunca un
    build solo con el base fingiendo que el DLC entró."""
    entradas = _entradas(trabajo)
    if not entradas:
        return None
    # Exacto primero (r174-08.7):
    # lower() copiaba el sufijo ya en
    # minúsculas, que es lo normal;
    # el plegado Unicode de siempre
    # sigue mandando si no casa exacto.
    sufijo_principal = principal.suffix
    if principal.is_dir() \
            or (sufijo_principal not in EXTENSIONES_VOLCADO
                and sufijo_principal.lower()
                not in EXTENSIONES_VOLCADO):
        # Carpeta/.nup ya traen su actualización/DLC dentro, pero
        # si el registro nombra además archivos sueltos, ignorarlos
        # construía sin ellos fingiendo que entraron.
        if any(tipo != "base" for tipo, _ in entradas):
            raise Error("la lista de archivos trae actualización/DLC "
                        "sueltos para un juego que ya los trae dentro: "
                        "vuelve a escanear la carpeta de juegos")
        return None
    if _no_es_carpeta(trabajo / "importado"):
        # La completa reutilizada/borrada era la de fuera de
        # trabajo siguiendo el enlace de importado/.
        raise Error("la carpeta de importación no es una carpeta "
                    "de trabajo: vuelve a construir")
    # El principal por otra grafía/enlace/hardlink ya está en las
    # entradas: por igualdad de ruta entraba dos veces (como base
    # y como actualización/DLC) y el importador lo recibía doble.
    # Veredicto por par una vez
    # (r193-08.6): el principal se
    # comparaba con cada entrada en
    # hasta tres pasadas any() y cada
    # comparación re-stataba las dos
    # rutas (y resolve() si fallaba).
    # El par no cambia entre pasadas;
    # mismo veredicto.
    _mismo_archivo_visto = {}

    def mismo_archivo(x, y):
        clave = (x, y)
        if clave in _mismo_archivo_visto:
            return _mismo_archivo_visto[clave]
        if x == y:
            veredicto = True
        else:
            try:
                dx, dy = x.stat(), y.stat()
                veredicto = (dx.st_dev, dx.st_ino) \
                    == (dy.st_dev, dy.st_ino)
            except OSError:
                veredicto = x.resolve() == y.resolve()
        _mismo_archivo_visto[clave] = veredicto
        return veredicto
    if not any(mismo_archivo(principal, ruta) for _, ruta in entradas):
        entradas = [("base", principal)] + entradas
    elif any(tipo == "base" and not mismo_archivo(principal, ruta)
             for tipo, ruta in entradas) and any(
            tipo != "base" and mismo_archivo(principal, ruta)
            for tipo, ruta in entradas):
        # El principal es el juego que se construye: si el
        # registro lo pone como actualización/DLC y nombra otro
        # base, el importador construía ese otro juego con este
        # de DLC en silencio. Sin otro base sí vale la
        # actualización sola como principal.
        raise Error("la lista de archivos pone el juego elegido "
                    "como actualización/DLC y otro como base: "
                    "vuelve a escanear la carpeta de juegos")
    if sum(tipo == "base" for tipo, _ in entradas) > 1:
        raise Error("el escaneo dejó dos juegos base para construir: "
                    "vuelve a escanear la carpeta de juegos")
    rutas = [ruta for _, ruta in entradas]
    # Vacío/truncado a cero antes de importar: el importador lo
    # intentaba en directo y otra vez a .nup para morir con su
    # motivo en inglés, en vez de decir aquí que el archivo del
    # escaneo no vale.
    # Una pasada y un stat (r172-08.10):
    # is_file+stat y el segundo is_file eran
    # tres stat por entrada y dos recorridos;
    # el stat que sigue dice regular y tamano
    # a la vez (enlace roto o ilegible: falta,
    # como is_file falso). Mismos nombres, en
    # el mismo orden, y vacios manda primero.
    vacios = []
    faltan = []
    for ruta in rutas:
        try:
            datos_ruta = ruta.stat()
        except OSError:
            faltan.append(ruta.name)
            continue
        if not stat.S_ISREG(datos_ruta.st_mode):
            faltan.append(ruta.name)
        elif datos_ruta.st_size == 0:
            vacios.append(ruta.name)
    if vacios:
        raise Error("hay archivos del juego vacíos o truncados "
                    f"({', '.join(vacios)}): vuelve a copiarlos y "
                    "construye de nuevo")
    if faltan:
        raise Error("faltan archivos encontrados al escanear "
                    f"({', '.join(faltan)}): vuelve a escanear la "
                    "carpeta de juegos y construye de nuevo")
    huella = _huella_entradas(entradas)
    aplicadas = trabajo / "entradas-aplicadas.tsv"
    efectiva_actual = None
    registro = trabajo / "importado.tsv"
    if registro.is_file():
        for linea in _lineas_registro(registro):
            clave, _, valor = linea.partition("\t")
            if clave == "ruta" and valor:
                efectiva_actual = _ruta_registro(valor)
    # Solo vale como reuse la importación COMPLETA de esta pieza:
    # el backend C reescribe importado.tsv en cada build apuntando
    # a su importación de solo el base (title.nup / directo), y
    # aceptarla aquí por existir perdía la actualización/DLC en el
    # segundo build con las mismas entradas.
    completas = {trabajo / "importado" / f"{a.title}-completo",
                 trabajo / "importado" / f"{a.title}-completo.nup"}
    lineas_aplicadas = _lineas_registro(aplicadas) \
        if aplicadas.is_file() else []
    huella_aplicada = lineas_aplicadas[0].strip() \
        if lineas_aplicadas else ""
    # Qué completa es la de la huella: directo y .nup pueden
    # coexistir (una importación anterior por la otra vía) y
    # elegir por orden de nombre reutilizaba la vieja, de otras
    # entradas, restaurando el registro sobre ella.
    ruta_aplicada = None
    sello_aplicada = ""
    binario_aplicada = ""
    for linea in lineas_aplicadas[1:]:
        clave, _, valor = linea.partition("\t")
        if clave == "ruta" and valor:
            ruta_aplicada = _ruta_registro(valor)
        elif clave == "completa" and valor:
            sello_aplicada = valor.strip()
        elif clave == "binario" and valor:
            binario_aplicada = valor.strip()
    def completa_valida(ruta):
        # Por enlace no: la completa reutilizada era la de
        # fuera de trabajo/importado, y su sello (stat del
        # destino) casaba igual.
        # Un lstat (r174-08.9): is_symlink/
        # is_dir/is_file/stat eran hasta
        # cuatro stat y la ruta del
        # manifiesto se construía dos
        # veces. El modo sin seguir dice
        # lo mismo: carpeta con manifiesto
        # regular sin enlace, o regular
        # con tamaño. Mismo veredicto.
        if ruta is None:
            return False
        try:
            datos_ruta = ruta.lstat()
        except OSError:
            return False
        if stat.S_ISDIR(datos_ruta.st_mode):
            return _es_regular_sin_enlace(
                ruta / "nsp-direct.tsv")
        return stat.S_ISREG(datos_ruta.st_mode) \
            and datos_ruta.st_size > 0
    def sello_completa(ruta):
        # La completa que hay hoy, no solo su ruta: sustituir el
        # .nup/directo tras aplicar las entradas reutilizaba otra
        # importación con la huella de estas. En el directo manda
        # todo su árbol (exefs/ incluido): sellar solo el
        # manifiesto dejaba sustituir el main extraído sin que
        # el reuse lo notara.
        try:
            if not ruta.is_dir():
                datos = ruta.stat()
                return (f"{datos.st_size}:{datos.st_mtime_ns}:"
                        f"{datos.st_ctime_ns}:{datos.st_ino}")
            huella = hashlib.sha256()
            # Sin sorted() global (r146-08.14),
            # como _sello_arbol: _paseo ya es
            # determinista y no materializa el
            # árbol entero de la completa.
            prefijo_completa = _prefijo_carpeta(ruta)
            for f in _paseo(ruta):
                # Un lstat (r171-08.2):
                # is_symlink y lstat eran dos
                # stat por archivo de la completa
                # (cien mil en un directo) y
                # relative_to reconstruía las
                # partes. Mismo sello: el enlace
                # se rechaza por el modo.
                datos = f.lstat()
                if stat.S_ISLNK(datos.st_mode):
                    return ""   # el destino cambia sin cambiar el sello
                # NUL de encuadre como en _huella_entradas
                # (r51): un nombre con tabulador/salto
                # incrustaba la línea de otro archivo.
                # Sin concatenar (r189-08.1),
                # como _sello_arbol: la línea
                # entera se montaba y codificaba
                # por archivo de la completa
                # (cien mil en un directo).
                # Mismos bytes hasheados.
                huella.update(_relativo_posix(
                    f, ruta, prefijo_completa).encode())
                huella.update(
                    f"\0{datos.st_size}:"
                    f"{datos.st_mtime_ns}:"
                    f"{datos.st_ctime_ns}:"
                    f"{datos.st_ino}\0".encode())
            return huella.hexdigest()
        except OSError:
            return ""
    def guardar_aplicadas(efectiva):
        codificada = base64.b64encode(str(efectiva).encode()).decode()
        escribir_lf(aplicadas, f"{huella}\nruta\tb64:{codificada}\n"
                               f"completa\t{sello_completa(efectiva)}\n"
                               f"binario\t{_marca_binario_app()}\n")
    def guardar_registro(efectiva):
        # Siempre en b64: la ruta cruda con tabulador/salto partía
        # el registro y la siguiente etapa escaneaba otra ruta.
        codificada = base64.b64encode(str(efectiva).encode()).decode()
        escribir_lf(registro, f"ruta\tb64:{codificada}\n"
                              f"title_id\t{a.title}\n")
    # Sin fila binario (registro anterior a R18) o con otro
    # binario, la completa la hizo otro importador: se
    # reimporta una vez tras actualizar la app.
    if huella_aplicada == huella \
            and binario_aplicada == _marca_binario_app():
        # El backend C reescribe importado.tsv en cada build con su
        # importación de solo el base: exigir que el registro apuntara
        # al completo reimportaba todo (y borraba el split) en cada
        # build con DLC. La huella aplicada ya dice que el completo
        # que hay es el de estas entradas; se restaura el registro.
        validas = [c for c in completas if completa_valida(c)
                   and sello_aplicada
                   and sello_completa(c) == sello_aplicada]
        # La ruta aplicada también pasa por el sello: exigirlo
        # solo en validas dejaba reutilizar la completa sustituida
        # tras aplicar las entradas, porque guardar_aplicadas
        # siempre deja ruta y esa rama nunca miraba el sello.
        candidata = ruta_aplicada if ruta_aplicada in validas else \
            validas[0] if ruta_aplicada is None and len(validas) == 1 \
            else None
        if candidata is not None:
            if efectiva_actual != candidata:
                guardar_registro(candidata)
            return candidata
    if len(rutas) == 1 and efectiva_actual is not None \
            and _es_carpeta_sin_enlace(efectiva_actual) \
            and _es_regular_sin_enlace((efectiva_actual / "nsp-direct.tsv")):
        # Solo el base y la importación de esta pasada ya es directa
        # (el backend reextrae siempre): no hay actualización/DLC
        # que añadir ni un .nup viejo que pueda esconderlos. Solo se
        # invalida el split si las entradas cambiaron: hacerlo en
        # cada Contexto borraba el pkg entre encontrar y shaders y
        # todo build de un solo NSP/XCI directo moría en shaders.
        if huella_aplicada != huella \
                or binario_aplicada != _marca_binario_app():
            guardar_aplicadas(efectiva_actual)
            _invalidar_shaders(trabajo)
        return efectiva_actual
    if not a.claves:
        raise Error("para importar la actualización/DLC hacen falta "
                    "tus prod.keys")
    import ctypes
    lib = _lib_importador()
    # Un cancelar anterior deja nx_stop=1 para siempre (el llamante
    # limpia al empezar, nximport.h): sin esto toda importación
    # posterior moría «the import was stopped».
    lib.nximport_cancel(0)
    if lib.nximport_keys(os.fsencode(a.claves)) != 0:
        raise Error(f"prod.keys no vale: {_error_importador(lib)}")
    extras = [tipo for tipo, _ in entradas[1:]]
    que = ("con su actualización y DLC" if extras else "de nuevo")
    progreso(0, 1, f"importando el juego {que} "
             f"({_numero_es(len(rutas))} "
             f"archivo{'' if len(rutas) == 1 else 's'})")
    importado = trabajo / "importado"
    importado.mkdir(parents=True, exist_ok=True)
    entradas_c = (ctypes.c_char_p * len(rutas))(
        *[os.fsencode(ruta) for ruta in rutas])
    callback = _progreso_importador()
    callback_c = ctypes.cast(callback, ctypes.c_void_p)
    efectiva = None
    # Exacto primero y conjunto
    # (r174-08.7): lower() copiaba cada
    # sufijo y el `in` recorría la tupla
    # por ruta de entrada.
    if all((sufijo := ruta.suffix) in EXTENSIONES_DIRECTO
           or sufijo.lower() in EXTENSIONES_DIRECTO
           for ruta in rutas):
        salida = importado / f"{a.title}-completo"
        parcial = importado / f"{a.title}-completo.parcial"
        anterior = importado / f"{a.title}-completo.anterior"
        # Muerte en el swap anterior: la completa apartada vuelve
        # antes de reextraer, no se pierde.
        # Presente sin enlace con un
        # lstat (r192-08.6): exists +
        # is_symlink eran dos stat. Un
        # enlace (también roto) no
        # cuenta y lo demás presente sí,
        # como la pareja anterior.
        try:
            _anterior_sin_enlace = not stat.S_ISLNK(
                anterior.lstat().st_mode)
        except OSError:
            _anterior_sin_enlace = False
        if not _lexists(salida) \
                and _anterior_sin_enlace:
            os.replace(anterior, salida)
        _limpiar_dir(parcial, "la importación parcial anterior")
        parcial.mkdir(parents=True)
        rc = lib.nximport_extract_exefs(
            os.fsencode(parcial), entradas_c, len(rutas),
            a.title.encode(), callback_c, None)
        if rc == 0 and _es_regular_sin_enlace((parcial / "nsp-direct.tsv")):
            try:
                _fsync_arbol(parcial)
                # Apartar, no borrar: cancelar/disco entre borrar
                # la completa anterior y renombrar la nueva dejaba
                # sin importación reutilizable y con el registro
                # apuntando a nada.
                _limpiar_dir(anterior,
                             "la importación completa apartada")
                apartado = False
                try:
                    if _lexists(salida):
                        os.replace(salida, anterior)
                        apartado = True
                    os.replace(parcial, salida)
                    _fsync_dir(importado)
                except BaseException:
                    if apartado and not salida.exists():
                        os.replace(anterior, salida)
                    raise
                _limpiar_dir(anterior,
                             "la importación completa anterior")
                efectiva = salida
            except Error:
                shutil.rmtree(parcial, ignore_errors=True)
                raise
            except OSError as e:
                shutil.rmtree(parcial, ignore_errors=True)
                if _es_sin_espacio(e):
                    raise _error_espacio(
                        "importar el juego") from None
                raise
        else:
            shutil.rmtree(parcial, ignore_errors=True)
    if efectiva is None:
        # El .nup completo va junto al anterior: sin espacio para
        # las entradas no se empieza a escribirlo a medias. Con
        # el margen de 512 MB del backend C y de Swift: un NSZ
        # descomprime a mucho más que su tamaño y estimar solo
        # la suma llenaba el disco a mitad de importar.
        necesario = sum(ruta.stat().st_size for ruta in rutas) \
            + (512 << 20)
        libre = shutil.disk_usage(trabajo).free
        if libre < necesario:
            # Necesario al alza (r236-08.2): truncado,
            # «512 MB y quedan 512 MB» parecía que cabía.
            raise Error("no hay espacio libre para importar el juego con "
                        f"su actualización/DLC: hacen falta unos "
                        f"{_numero_es(-(-necesario // (1 << 20)))} MB y quedan "
                        f"{_numero_es(libre // (1 << 20))} MB")
        salida = importado / f"{a.title}-completo.nup"
        parcial = importado / f"{a.title}-completo.nup.parcial"
        _limpiar_dir(parcial, "la importación parcial anterior")
        rc = lib.nximport_write_nup(
            os.fsencode(parcial), entradas_c, len(rutas),
            a.title.encode(), callback_c, None)
        if rc != 0:
            # El parcial puede quedar como carpeta si el
            # importador murió a mitad: unlink moría con
            # IsADirectoryError tapando el motivo real y el
            # parcial se quedaba ocupando el disco.
            shutil.rmtree(parcial, ignore_errors=True)
            parcial.unlink(missing_ok=True)
            raise Error("no se pudo importar el juego "
                        f"{que}: {_error_importador(lib)}")
        try:
            _fsync_arbol(parcial)
            os.replace(parcial, salida)
            _fsync_dir(importado)
        except OSError as e:
            shutil.rmtree(parcial, ignore_errors=True)
            parcial.unlink(missing_ok=True)
            if _es_sin_espacio(e):
                raise _error_espacio("importar el juego") from None
            raise
        efectiva = salida
    # La completa de la otra vía es de otras entradas: fuera, o
    # un reuse futuro sin registro la tomaría por esta.
    for otra in completas:
        if otra != efectiva:
            _limpiar_dir(otra, "la importación completa anterior")
    guardar_registro(efectiva)
    guardar_aplicadas(efectiva)
    _invalidar_shaders(trabajo)
    progreso(1, 1, f"juego importado {que}")
    return efectiva


# ------------------------------------------------------- contexto común

def _revisar_codigo_herramientas(herramientas):
    """Ningún .py/.pth de los árboles que se importan viene por
    enlace: packer/nso.py o scripts/dump_layout.py enlazados
    fuera se ejecutaban como si fueran los de tools.zip."""
    for sub in ("scripts", "packer", "apple-tools",
                "engine/peanuts/profile",
                "engine/peanuts/reuse", "engine/peanuts/mods"):
        carpeta = herramientas
        # Un lstat por parte (r192-08.5):
        # is_symlink por parte y el
        # is_dir final eran dos stat sobre
        # la última; su modo dice enlace
        # y carpeta a la vez. Ausente o
        # ilegible: no es enlace y no es
        # carpeta, como antes.
        _es_carpeta = False
        for parte in sub.split("/"):
            carpeta = carpeta / parte
            try:
                _modo = carpeta.lstat().st_mode
            except OSError:
                _modo = None
            if _modo is not None \
                    and stat.S_ISLNK(_modo):
                raise Error(f"las herramientas traen {sub}/ por un "
                            "enlace: no se usan")
            _es_carpeta = _modo is not None \
                and stat.S_ISDIR(_modo)
        if not _es_carpeta:
            continue
        for f in _paseo(carpeta):
            # Una subcarpeta enlace (packer/formats -> fuera) no
            # es .py: rglob no entra en ella y sus ssr_*.py se
            # importaban de fuera como si fueran de tools.zip.
            if f.is_symlink():
                raise Error("las herramientas traen código por un "
                            f"enlace ({f.relative_to(herramientas)}): "
                            "no se usan")
    # Un .py plantado con nombre de la stdlib en un árbol que va
    # delante en sys.path (scripts/ctypes.py, packer/json.py) se
    # importaba en vez del módulo de CPython en cuanto una pieza
    # lo pedía por primera vez: código ajeno como si fuera stdlib.
    for sub in ("scripts", "packer", "games"):
        carpeta = herramientas / sub
        if not _es_carpeta_sin_enlace(carpeta):
            continue
        for f in carpeta.iterdir():
            # También paquete (json/__init__.py) y extensión
            # (ctypes.so, ctypes.cpython-314-….so): mirar solo
            # el .py suelto dejaba esas dos formas tapando la
            # stdlib igual, con código ajeno importado como si
            # fuera de CPython.
            # Nombre una vez (r173-08.6):
            # f.name repartia la ruta para la
            # raiz y otra vez en el error, por
            # entrada de scripts/packer/games.
            nombre = f.name
            raiz = nombre.split(".", 1)[0]
            # casefold en raíz y sufijo: jſon.py/ctypes.ſo son
            # json.py/ctypes.so en APFS.
            tapa = raiz.casefold() in sys.stdlib_module_names and (
                _sufijo_en(f.suffix,
                           (".py", ".pyc", ".so", ".dylib"))
                or (_es_carpeta_sin_enlace(f) and any(
                    (f / f"__init__{suf}").is_file()
                    for suf in (".py", ".pyc"))))
            if tapa:
                raise Error("las herramientas traen un módulo que "
                            f"tapa la stdlib ({sub}/{nombre}): "
                            "no se usan")
    juegos = herramientas / "games"
    # Un lstat (r192-08.5): enlace
    # rechaza y carpeta se recorre;
    # ausente o archivo, ni lo uno ni
    # lo otro, como is_symlink+is_dir.
    try:
        _modo_juegos = juegos.lstat().st_mode
    except OSError:
        _modo_juegos = None
    if _modo_juegos is not None \
            and stat.S_ISLNK(_modo_juegos):
        raise Error("las herramientas traen games/ por un enlace: "
                    "no se usan")
    if _modo_juegos is not None \
            and stat.S_ISDIR(_modo_juegos):
        for f in juegos.iterdir():
            if f.is_symlink() and _sufijo_en(
                    f.suffix, (".py", ".pyc", ".pth")):
                raise Error("las herramientas traen código por un "
                            f"enlace (games/{f.name}): no se usan")


class Contexto:
    """Herramientas del original importadas desde tools.zip ya
    desempaquetado, con el perfil del kit puesto sobre games/<title>
    (Kits.place del original) y el dump efectivo de la importación."""

    def __init__(self, a):
        self.a = a
        self.herramientas = Path(a.herramientas).resolve()
        self.trabajo = Path(a.trabajo).resolve()
        self.pack = Path(a.pack).resolve()
        # Sin duplicar ni dejar las herramientas de un build anterior
        # detrás: un módulo que la versión nueva ya no trae se
        # importaba de la vieja en el CPython que vive entre etapas.
        # Fuera cualquier árbol de herramientas anterior, viva donde
        # viva: se reconoce por su módulo centinela, no por la ruta
        # del iPhone (en ordenador las viejas quedaban detrás).
        centinelas = {"scripts": "pack_android.py", "games": "game.py",
                      "packer": "patch_nso.py"}
        actuales = {str(self.herramientas / sub) for sub in centinelas}
        viejas = [x for x in sys.path
                  if x not in actuales
                  and Path(x).name in centinelas
                  and (Path(x) / centinelas[Path(x).name]).is_file()]
        for x in viejas:
            sys.path.remove(x)
        for sub in ("packer", "games", "scripts"):
            # Una subcarpeta enlace importaba código de fuera
            # como si fuera el de tools.zip.
            if (self.herramientas / sub).is_symlink():
                raise Error(f"las herramientas traen {sub}/ por un "
                            "enlace: no se usan")
            # Siempre delante, aunque ya estuviera en sys.path:
            # quedarse en su sitio dejaba que un árbol anterior
            # sin centinela (no se retiraba arriba) importara
            # su pack_android/game por delante del actual.
            ruta_sub = str(self.herramientas / sub)
            while ruta_sub in sys.path:
                sys.path.remove(ruta_sub)
            sys.path.insert(0, ruta_sub)
        # Ningún DM_* heredado manda: DM_GAMES_DIR/DM_TABLES_STORE
        # redirigían el perfil/tablas fuera del kit, DM_OODLE_* y
        # DM_SPLIT_* cambiaban el split, y los helpers de un build
        # anterior quedaban vivos en el CPython entre etapas. Solo
        # DM_PACKER_COMMIT (lo pone CI para la fila packer) se queda.
        for var in list(os.environ):
            if var.startswith("DM_") and var != "DM_PACKER_COMMIT":
                del os.environ[var]
        os.environ["DM_GAME"] = a.title
        os.environ["DM_REWRITE_J"] = "1"      # en proceso, sin fork
        os.environ["DM_SPLIT_J"] = "1"
        # Helpers C enlazados estáticos en la app: ctypes sobre el
        # binario principal (el backend pone PN_BINARIO_APP). Sin él
        # (ordenador), cada pieza degrada a Python como en el diseño
        # original, salvo zbic, que nso.py exige si el módulo lo usa.
        binario = os.environ.get("PN_BINARIO_APP")
        if binario:
            # Solo si el símbolo está de verdad: apuntar a un binario
            # sin rwspin hacía caer patch_nso con AttributeError
            # (solo espera OSError); sin él, su búsqueda en Python.
            import ctypes
            try:
                lib = ctypes.CDLL(binario)
                tiene = lambda n: hasattr(lib, n)
            except OSError:
                tiene = lambda n: False
            if tiene("zbic_decompress"):
                os.environ["DM_ZBIC_LIB"] = binario
            if tiene("cra_unscramble"):
                os.environ["DM_CRA_LIB"] = binario
            os.environ["DM_REWRITE_NATIVE"] = \
                binario if tiene("rws_source") else "0"
        # Los archivos que se importan/ejecutan tampoco van por
        # enlace: la carpeta sin enlace con pack_android.py o
        # dmsh_chain.py enlazado fuera ejecutaba código ajeno
        # como si fuera el de tools.zip.
        for rel in ("scripts/pack_android.py", "scripts/pack_dump.py",
                    "games/game.py", "packer/patch_nso.py",
                    "packer/shader_split.py", "packer/dmsh_build.py",
                    "packer/dmsh_chain.py",
                    "packer/dmsh_abi.py", "packer/dmsh_ampere.py",
                    "packer/dmsh_facts.py",
                    "engine/peanuts/profile/gen_runtime_profile.py"):
            actual = self.herramientas
            for parte in rel.split("/"):
                actual = actual / parte
                if actual.is_symlink():
                    raise Error(f"las herramientas traen {rel} por "
                                "un enlace: no se usan")
        # Y cualquier otro .py que esos importan (nso.py,
        # dump_layout.py, formats/ssr_*.py…): la lista de arriba
        # dejaba fuera justo los imports de segundo nivel.
        _revisar_codigo_herramientas(self.herramientas)
        self._poner_kit()
        import pack_android
        import pack_dump
        import game
        self.pack_android = pack_android
        self.pack_dump = pack_dump
        self.game = game
        # Actualización/DLC: si el escaneo encontró archivos junto
        # al base, la importación efectiva es la de todas las
        # entradas (el backend C solo importó el base).
        self.juego = _asegurar_importacion(
            a, self.trabajo, Path(a.juego)) or self._ruta_efectiva()
        try:
            app, vers, dlc = pack_dump.scan(self.juego)
        except Exception as e:
            detalle = _sanear_motivo(str(e), 200)
            raise Error(f"no se pudo leer el dump del juego: {detalle}") from None
        if f"{app:016X}" != a.title:
            raise Error(f"el dump es de {app:016X}, no de {a.title}")
        self.app, self.vers, self.dlc = app, vers, dlc
        self.ver = max(vers, default=0)
        self.vdir = pack_dump.version_dir(self.juego, vers, self.ver)
        self.exe = pack_dump.version_part(self.juego, vers, self.ver, "exefs")
        self.romfs = pack_dump.version_part(self.juego, vers, self.ver, "romfs")
        try:
            self.g = game.load(a.title)
        except SystemExit:
            raise Error(f"sin perfil games/{a.title}: el kit no lo trae") from None

    def _poner_kit(self):
        origen = self.trabajo / "kit" / "games" / self.a.title
        if origen.is_symlink() or origen.parent.is_symlink() \
                or origen.parent.parent.is_symlink():
            raise Error("el kit fijado viene por un enlace: no se pone")
        if not (origen / "game.tsv").is_file():
            raise Error("falta el kit fijado: la etapa del kit no terminó")
        _exigir_kit_estable(self.trabajo)
        destino = self.herramientas / "games" / self.a.title
        # Respaldo del perfil incluido una sola vez (patches.py de la
        # app); el kit se pone encima, como Kits.place.
        respaldo = self.trabajo / "perfil-app" / self.a.title
        # Con games/ o perfil-app/ por enlace, limpiar destino
        # borraba fuera y el respaldo capturaba/ponía fuera.
        if destino.parent.is_symlink() \
                or respaldo.parent.is_symlink():
            raise Error("la carpeta del perfil o su respaldo viene "
                        "por un enlace: no se pone")
        # El respaldo es de la versión de tools que lo hizo: tras
        # actualizar la app, herramientas/ trae el perfil nuevo y
        # el respaldo viejo resucitaba su patches.py para siempre.
        marca = self.herramientas.parent / "version.txt"
        version_tools = _leer_marca(marca)
        sello = self.trabajo / "perfil-app" / f"{self.a.title}.version"
        respaldo_nuevo = respaldo.with_name(respaldo.name + ".nuevo")
        respaldo_anterior = respaldo.with_name(
            respaldo.name + ".anterior")
        sello_nuevo = sello.with_name(sello.name + ".nuevo")
        # Recuperación de una captura cortada: morir recapturando
        # borraba el respaldo bueno y su sello, y con el kit ya
        # puesto nadie recapturaba (destino es kit, no app): el
        # patches.py de la app se perdía hasta actualizar tools.
        # La captura va a .nuevo y el swap aparta el anterior;
        # aquí se termina o se deshace según qué quedó.
        if _lexists(respaldo_anterior):
            if not _lexists(respaldo):
                os.replace(respaldo_anterior, respaldo)
            else:
                _limpiar_dir(respaldo_anterior,
                             "el respaldo anterior del perfil")
        if sello_nuevo.is_file() and not respaldo_nuevo.exists() \
                and respaldo.is_dir() \
                and _leer_marca(sello_nuevo) == version_tools \
                and version_tools:
            # Swap hecho y muerte antes del sello: el respaldo
            # que hay es el capturado entero (vino por rename).
            escribir_lf(sello, version_tools)
            sello_nuevo.unlink(missing_ok=True)
        # Stats una vez (r191-08.3):
        # respaldo.exists y sello.is_file
        # se preguntaban dos veces y
        # destino pagaba is_dir+is_symlink;
        # carpeta sin enlace dice lo mismo
        # que la pareja para capturar.
        # Mismos veredictos.
        destino_carpeta = \
            _es_carpeta_sin_enlace(destino)
        respaldo_existe = destino_carpeta \
            and respaldo.exists()
        sello_es_archivo = destino_carpeta \
            and sello.is_file()
        if destino_carpeta \
                and (not respaldo_existe
                     or not sello_es_archivo
                     or _leer_marca(sello)
                     != version_tools):
            # Solo se refresca si destino aún no es un kit puesto:
            # sin sello y con kit puesto, el respaldo que hay vale
            # más que capturar el kit como si fuera la app.
            if (not respaldo_existe
                    or sello_es_archivo) \
                    and not os.path.lexists(
                        destino / ".kit-puesto"):
                # Un solo paseo (r170-08.2): el
                # destino se recorría para el
                # enlace/tipo y otra vez para el
                # tamaño. Sin tope, un perfil
                # plantado de gigabytes se copiaba
                # entero al respaldo y llenaba el
                # disco (el incluido real pasa el
                # tope de 256 MB del empaquetador,
                # r86); con enlace o no-archivo no
                # se captura, como antes.
                hay_enlace, hay_no_archivo, total_destino = \
                    _resumen_arbol(destino)
                if not hay_enlace and not hay_no_archivo:
                    if total_destino > MAX_DESCOMPRIMIDO:
                        raise Error("el perfil de la app pasa de "
                                    "256 MB: no se pone el kit")
                    respaldo.parent.mkdir(parents=True, exist_ok=True)
                    _limpiar_dir(respaldo_nuevo,
                                 "la captura del respaldo del perfil")
                    shutil.copytree(destino, respaldo_nuevo)
                    escribir_lf(sello_nuevo, version_tools)
                    _limpiar_dir(respaldo_anterior,
                                 "el respaldo anterior del perfil")
                    apartado = False
                    try:
                        if _lexists(respaldo):
                            os.replace(respaldo, respaldo_anterior)
                            apartado = True
                        os.replace(respaldo_nuevo, respaldo)
                    except OSError:
                        if apartado and not respaldo.exists():
                            os.replace(respaldo_anterior, respaldo)
                        raise
                    escribir_lf(sello, version_tools)
                    sello_nuevo.unlink(missing_ok=True)
                    _limpiar_dir(respaldo_anterior,
                                 "el respaldo anterior del perfil")
        # Un solo paseo (r151-08.1): el árbol
        # fijado se recorría cuatro veces
        # (enlace, tipo, prohibido y tamaño),
        # ordenando cada carpeta y statando
        # cada entrada en cada paseo, en cada
        # etapa. Se recoge todo en una pasada
        # y se levanta en el mismo orden de
        # antes: enlace, no-archivo, prohibido,
        # marca y tamaño. Un FIFO colgaba
        # copytree abriéndolo como archivo; el
        # código plantado (helper.py/.so o
        # carpeta .kit-puesto) no se pone, solo
        # vale el patches.py de la raíz, que
        # abajo se sustituye por el de la app;
        # y el reutilizado/restaurado no pasaba
        # por el tope de 256 MB del staging: un
        # archivo de gigabytes se copiaba entero
        # sobre herramientas en cada etapa (r86).
        hay_enlace = hay_no_archivo = False
        prohibido = None
        total_fijado = 0
        for f in _paseo(origen):
            # Un lstat por entrada (r170-08.3):
            # is_symlink/is_dir/is_file/stat
            # eran cuatro stat por archivo del
            # kit fijado; solo el enlace paga
            # el que sigue, con el mismo tipo
            # y tamaño que antes.
            try:
                datos_f = f.lstat()
            except OSError:
                hay_no_archivo = True
                continue
            es_dir = es_file = False
            tamano_f = 0
            if stat.S_ISLNK(datos_f.st_mode):
                hay_enlace = True
                try:
                    seguir = f.stat()
                except OSError:
                    seguir = None
                if seguir is not None:
                    es_dir = stat.S_ISDIR(seguir.st_mode)
                    es_file = stat.S_ISREG(seguir.st_mode)
                    tamano_f = seguir.st_size
            elif stat.S_ISDIR(datos_f.st_mode):
                es_dir = True
            elif stat.S_ISREG(datos_f.st_mode):
                es_file = True
                tamano_f = datos_f.st_size
            if not es_dir and not es_file:
                hay_no_archivo = True
            if es_file:
                total_fijado += tamano_f
                if prohibido is None:
                    rel = f.relative_to(origen).as_posix()
                    if rel != "patches.py" and \
                            _nombre_prohibido_kit(rel):
                        prohibido = f
        if hay_enlace:
            raise Error("el kit fijado trae un enlace: no se pone")
        if hay_no_archivo:
            raise Error("el kit fijado trae algo que no es un "
                        "archivo: no se pone")
        if prohibido is not None:
            raise Error("el kit fijado trae código, claves "
                        "o datos del juego "
                        f"({prohibido.relative_to(origen)}): "
                        "no se pone")
        # Presente no regular con un
        # stat siguiendo enlaces
        # (r191-08.3): exists+is_file
        # eran dos y la ruta se
        # remontaba. Enlace roto o
        # ausente no dan error, como
        # antes; carpeta/FIFO/enlace a
        # carpeta, sí.
        marca_puesto = origen / ".kit-puesto"
        try:
            marca_no_regular = not stat.S_ISREG(
                marca_puesto.stat().st_mode)
        except OSError:
            marca_no_regular = False
        if marca_no_regular:
            raise Error("el kit fijado trae una marca que no es un "
                        "archivo: no se pone")
        if total_fijado > MAX_DESCOMPRIMIDO:
            raise Error("el kit fijado pasa de 256 MB: "
                        "no se pone")
        _limpiar_dir(destino, "la carpeta del perfil")
        destino.mkdir(parents=True, exist_ok=True)
        # Marca ANTES de copiar: un corte a mitad de copytree con
        # la marca solo al final dejaba un kit parcial sin marca, y
        # la siguiente etapa_kit lo leía como perfil de la app.
        escribir_lf(destino / ".kit-puesto", self.a.title + "\n")
        shutil.copytree(origen, destino, dirs_exist_ok=True)
        escribir_lf(destino / ".kit-puesto", self.a.title + "\n")
        # patches.py solo del respaldo con sello de esta versión:
        # el que traiga el kit fijado (código de la app de cuando se
        # fijó, o ninguno si el perfil ya no lo trae) no se queda
        # sobre el kit tras actualizar la app.
        _limpiar_dir(destino / "patches.py", "el patches.py anterior")
        if _es_regular_sin_enlace((respaldo / "patches.py")) \
                and version_tools \
                and _leer_marca(sello) == version_tools:
            _copiar_seguro(respaldo / "patches.py",
                           destino / "patches.py", 64 << 20)

    def _ruta_efectiva(self):
        registro = self.trabajo / "importado.tsv"
        if registro.is_file():
            for linea in _lineas_registro(registro):
                clave, _, valor = linea.partition("\t")
                if clave == "ruta" and valor:
                    return _ruta_registro(valor) or Path(self.a.juego)
        return Path(self.a.juego)


# ------------------------------------------------------------ reescribir

def _revisar_modulos(mods):
    # Forma exacta: un texto se recorría por letras y un
    # no-texto moría con TypeError crudo en el regex.
    if not isinstance(mods, (list, tuple)) or not all(
            isinstance(m, str) for m in mods):
        raise Error("el perfil nombra módulos que no son "
                    "nombres: rechazado")
    # Tope: un perfil con miles de módulos (game.tsv en su tope
    # de 16 MB) convertía miles de archivos en reescribir y los
    # reverificaba en terminar. Un exefs real trae decenas.
    if len(mods) > 1024:
        raise Error("el perfil nombra demasiados módulos: rechazado")
    # El nombre de módulo es nombre de archivo en el pack: un
    # ../ en el perfil escribía fuera de él.
    if len(set(mods)) != len(mods):
        raise Error("el perfil nombra un módulo dos veces: rechazado")
    # Main y main son el mismo archivo en APFS: sus salidas
    # (patched/fixups/clave) se pisaban y el pack llevaba un solo
    # módulo con el nombre de los dos.
    if len({_clave_ruta(m) for m in mods}) != len(mods):
        raise Error("el perfil nombra dos módulos que en APFS son "
                    "el mismo archivo: rechazado")
    for m in mods:
        # Tope de nombre: uno de miles de caracteres pasaba el
        # regex y moría después con errores de nombre de
        # archivo crudos en cada salida del módulo.
        if len(m) > 128 or not _RE_NOMBRE_MODULO.fullmatch(
                m) or ".." in m:
            raise Error(f"el perfil nombra un módulo que no es un "
                        f"nombre de archivo ({m!r}): rechazado")


def _fixups_valido(ruta):
    """La cabecera que patch_nso.py siempre escribe y el loader
    exige (read_layout): sin KEY_*_IDX, BUILD_ID o KEY_PAGE_SIZE,
    con PATCH_OFF 0, KEY_PAGE_OFF sin alinear o un área trasera
    incoherente, el reuse/terminar daban el pack por listo y el
    host moría al jugar. Cada línea es «# CLAVE\\tvalor» con el
    valor que el loader parsea (%lx, BUILD_ID hex, índices 0-3),
    sin claves repetidas y con la longitud que su fgets admite."""
    valores = {}
    # Por descriptor acotado: stat+open por nombre colgaba con
    # un FIFO sustituido entre medias y seguía un enlace; la
    # longitud se mide en BYTES, que es lo que lee el fgets
    # del loader (una línea multibyte pasaba en caracteres y
    # se partía en dos lecturas en el host).
    crudo = _leer_bytes_acotado(ruta, 1 << 20)
    if crudo is None:
        return False
    try:
        texto = crudo.decode("utf-8")
    except ValueError:
        return False
    # Solo \n parte líneas: el modo texto universal convertía
    # un \r suelto en salto y aquí se veían dos líneas buenas
    # donde el loader ve una sola que no parsea.
    # Líneas por find y bytes sin codificar
    # (r166-08.7): split materializaba todas
    # las líneas del fixups (hasta 1 MiB) y
    # encode() copiaba cada una a bytes para
    # medirla, también las ASCII, que son las
    # normales y miden lo mismo en caracteres;
    # con más de 254 caracteres ya pasa en
    # bytes. El split de campos con maxsplit
    # 2 da tres trozos justo cuando sobran
    # tabuladores, mismo rechazo por len.
    desde = 0
    while desde < len(texto):
        corte = texto.find("\n", desde)
        linea = texto[desde:] if corte < 0 \
            else texto[desde:corte]
        if not linea:
            return False
        if not linea.startswith("# ") \
                or len(linea) > 254 \
                or (not linea.isascii()
                    and len(linea.encode()) > 254):
            return False
        c = linea[2:].split("\t", 2)
        if len(c) != 2:
            return False
        clave, valor = c[0].strip(), c[1].strip()
        if len(clave) > 47 or clave in valores \
                or clave == "TARGET_ANDROID" \
                or not _RE_CLAVE_FIXUP.fullmatch(clave):
            return False
        valores[clave] = valor
        if corte < 0:
            break
        desde = corte + 1
    # Entero una vez por clave (r186-08.7):
    # KEY_PAGE_SIZE se parseaba dos veces
    # y cada patrón se buscaba en la caché
    # de re. Mismo valor y mismo None.
    enteros = {}
    def entero(clave, negativo=False):
        if (clave, negativo) not in enteros:
            valor = valores.get(clave, "")
            patron = _RE_HEX0X16_NEG if negativo \
                else _RE_HEX0X16
            enteros[(clave, negativo)] = \
                int(valor, 16) \
                if patron.fullmatch(valor) else None
        return enteros[(clave, negativo)]
    patch = entero("PATCH_OFF", negativo=True)
    key_off = entero("KEY_PAGE_OFF")
    obligatorias = ("KEY_PAGE_SIZE", "TEXT_END", "RO_OFF", "DATA_OFF")
    if patch in (None, 0) or key_off is None or key_off % 0x4000 \
            or any(entero(k) is None for k in obligatorias) \
            or entero("KEY_PAGE_SIZE") != 0x4000 \
            or not _RE_HEX32_MIXTO.fullmatch(
                valores.get("BUILD_ID", "")):
        # BUILD_ID son 16 bytes en hex: el loader lo lee con
        # %32s y uno más largo quedaba truncado a otro build.
        return False
    for i, nombre in enumerate(("K18", "KTLS", "KTLR", "KGATE")):
        if valores.get(f"KEY_{nombre}_IDX") != str(i):
            return False
    # UE_CVAR:<nombre>: el loader guarda 8 con nombre de 31
    # como mucho (ue_cvar[8], name[32]) y muere con la novena.
    cvars = [k[8:] for k in valores if k.startswith("UE_CVAR:")]
    if len(cvars) > 8 or any(len(n) > 31 for n in cvars):
        return False
    # Áreas opcionales coherentes, como read_layout: la delantera
    # negativa exige IMAGE_SIZE/FILE_IMAGE_LEN y la trasera casa
    # con el final de la imagen.
    imagen = entero("IMAGE_SIZE")
    archivo = entero("FILE_IMAGE_LEN")
    trasera = entero("BACK_OFF")
    trasera_len = entero("BACK_LEN")
    if patch < 0 and (not imagen or not archivo
                      or archivo % 0x4000 or patch % 0x4000
                      or key_off + 0x4000 > imagen):
        return False
    if (trasera or trasera_len) and (
            patch >= 0 or not trasera or not trasera_len
            or trasera % 0x4000 or trasera_len % 0x4000
            or trasera < key_off + 0x4000
            or trasera + trasera_len != imagen):
        return False
    # El resto de claves también las parsea el loader con %lx:
    # un valor que no es hex lo tumba al jugar.
    conocidas = {"PATCH_OFF", "KEY_PAGE_OFF", "KEY_PAGE_SIZE",
                 "TEXT_END", "RO_OFF", "DATA_OFF", "IMAGE_SIZE",
                 "FILE_IMAGE_LEN", "BACK_OFF", "BACK_LEN", "BUILD_ID"}
    for clave, valor in valores.items():
        if clave in conocidas:
            continue
        # Las KEY_* extra también las parsea el loader: un
        # KEY_FOO_IDX no numérico o un KEY_* no hex pasaba
        # aquí y moría en el host. Sin rechazar claves
        # legítimas desconocidas: solo su forma de valor.
        if clave.startswith("KEY_") and clave.endswith("_IDX"):
            if not _RE_DECIMAL2.fullmatch(valor):
                return False
            continue
        if not _RE_HEX0X_OPC.fullmatch(valor):
            return False
    return True


SALIDAS_MODULO = ("patched.bin", "fixups.tsv", "gates.tsv",
                  "sites.tsv", "cuts.tsv", "changed.tsv", "orig.bin",
                  "obs.tsv")
# xmod.tsv no está: patch_nso.py solo lo escribe con --xmod, que
# el packer iOS nunca pasa, y el host lo trata como opcional.
# Exigirlo aquí hacía fallar todo pack nuevo tras convertir bien
# («módulo incompleto») y el reuse solo casaba con un xmod viejo
# plantado. match.tsv igual: solo build no registrado con match.
SALIDAS_CONDICIONALES = ("xmod.tsv", "match.tsv")


def _filas_tabla_modulo(ruta):
    """Filas de una tabla de módulo, o None si alguna no cierra
    con salto: patch_nso.py termina cada fila en \\n, así que una
    última fila sin salto es un corte a medias aunque su prefijo
    parsee (un gates cortado tras medio orig hex registraba un
    gate en otra dirección). CRLF de una copia sí vale."""
    filas = []
    try:
        for linea in _lineas_archivo(ruta, estricto=True):
            if not linea.endswith("\n"):
                return None
            # Una copia, no dos (r166-08.8):
            # linea[:-1] y rstrip copiaban la
            # fila entera dos veces por fila de
            # las tablas de módulo; el fin se
            # busca por índices y se copia una.
            fin = len(linea) - 1
            while fin > 0 and linea[fin - 1] == "\r":
                fin -= 1
            filas.append(linea[:fin])
    except Error:
        return None
    return filas


def _campos_tab(fila, n):
    """Los n primeros campos por tabulador si hay un
    tabulador más tras ellos (split("\t", n) daría
    n+1 piezas), o None si no; el resto no se copia
    (r168-08.3)."""
    campos = []
    desde = 0
    for _ in range(n):
        corte = fila.find("\t", desde)
        if corte < 0:
            return None
        campos.append(fila[desde:corte])
        desde = corte + 1
    return campos


def _tablas_modulo_coherentes(carpeta, m):
    """Las cinco tablas de este build, fila a fila, y orig.bin
    del tamaño que changed.tsv promete: patch_nso.py siempre
    abre cuts/changed/obs con «# BUILD_ID» del módulo, escribe
    gates/sites con las formas de abajo y orig.bin trae los
    bytes originales de los runs de changed, en su orden. Con
    solo «existen» (o solo la cabecera), una tabla truncada, de
    otro build o con filas dañadas tras la cabecera pasaba el
    reuse y terminar: el host moría al jugar con un gates roto
    o jugaba degradado (cheats sobre changed, companion sobre
    orig/sites W) con el pack «listo». gates/sites sí pueden
    venir vacías del original, y cuts/obs solo con cabecera."""
    nombres = ("fixups.tsv", "gates.tsv", "sites.tsv",
               "cuts.tsv", "changed.tsv", "obs.tsv", "orig.bin")
    try:
        clave = (str(carpeta), m) + tuple(
            (d.st_dev, d.st_ino, d.st_size, d.st_mtime_ns,
             d.st_ctime_ns)
            for d in ((carpeta / f"{m}.{s}").lstat()
                      for s in nombres))
    except OSError:
        return False
    if clave in _CACHE_MODULO:
        return _CACHE_MODULO[clave]
    coherente = False
    crudo = _leer_bytes_acotado(carpeta / f"{m}.fixups.tsv",
                                 1 << 20)
    if crudo is not None:
        try:
            texto_fixups = crudo.decode("utf-8")
        except UnicodeDecodeError:
            texto_fixups = ""
        valores = {}
        # Sin split ni rstrip de lo descartado
        # (r166-08.9): split materializaba las
        # líneas del fixups (hasta 1 MiB) y
        # rstrip copiaba cada una aunque no
        # empezara por «# », que es lo que el
        # patrón exige; líneas por find y
        # prefiltro antes de recortar.
        desde = 0
        while desde <= len(texto_fixups):
            corte = texto_fixups.find("\n", desde)
            l = texto_fixups[desde:] if corte < 0 \
                else texto_fixups[desde:corte]
            if l.startswith("# "):
                par = _RE_CABECERA_FIXUP.fullmatch(
                    l.rstrip("\r"))
                # Solo las claves que unico()
                # mira (r167-08.7): el valor de
                # cada línea «# CLAVE\t…» se
                # recortaba y guardaba (líneas
                # de hasta 1 MiB) aunque su clave
                # no se usara nunca. Mismos
                # valores para las cinco.
                if par and par.group(1) in (
                        "BUILD_ID", "TEXT_END",
                        "PATCH_OFF", "BACK_OFF",
                        "BACK_LEN"):
                    valores.setdefault(
                        par.group(1), []).append(
                            par.group(2).strip())
            if corte < 0:
                break
            desde = corte + 1
        def unico(clave_, patron):
            v = valores.get(clave_, [])
            return v[0] if len(v) == 1 and patron.fullmatch(
                v[0]) else None
        bid = unico("BUILD_ID", _RE_HEX32_MIXTO)
        texto = unico("TEXT_END", _RE_HEX0X16)
        parche = unico("PATCH_OFF", _RE_HEX0X16_NEG)
        trasera = unico("BACK_OFF", _RE_HEX0X16)
        trasera_len = unico("BACK_LEN", _RE_HEX0X16)
        if bid and texto and parche and parche != "0x0" \
                and bool(trasera) == bool(trasera_len):
            cabecera = f"# BUILD_ID\t{bid}"
            texto_fin = int(texto, 16)
            parche_off = int(parche, 16)
            trasera_off = int(trasera, 16) if trasera else None
            trasera_fin = trasera_off + int(trasera_len, 16) \
                if trasera else None
            tablas = {s: _filas_tabla_modulo(carpeta / f"{m}.{s}")
                      for s in ("gates.tsv", "sites.tsv",
                                "cuts.tsv", "changed.tsv",
                                "obs.tsv")}
            if all(v is not None for v in tablas.values()):
                coherente = _filas_modulo_validas(
                    tablas, cabecera, texto_fin, parche_off,
                    trasera_off, trasera_fin,
                    (carpeta / f"{m}.orig.bin").stat().st_size
                    if (carpeta / f"{m}.orig.bin").is_file()
                    else -1)
    if len(_CACHE_MODULO) >= 4096:
        _CACHE_MODULO.clear()
    _CACHE_MODULO[clave] = coherente
    return coherente


def _filas_modulo_validas(tablas, cabecera, texto_fin,
                          parche_off, trasera_off, trasera_fin,
                          tamano_orig):
    """Cada fila con la forma exacta que patch_nso.py escribe:
    gates «ret\\tkind\\targ\\torig» con ret en el área de parche
    (delantera negativa, principal o trasera) y orig en el
    texto; sites de sitio/W/J/T/S; cuts «off\\tob\\tnb\\tmotivo»
    con ob/nb hex de igual longitud; obs «off\\toid\\tow\\tmotivo»
    con ow la palabra original de 8 hex; changed runs dentro
    del texto cuya suma es orig.bin. Un motivo puede llevar
    tabuladores: se parte solo en los tres primeros."""
    def en_texto(v):
        return v % 4 == 0 and 0 <= v < texto_fin
    def hex_cabe(digitos, inicio=0):
        # Desplazamiento de 64 bits como los valores
        # de fixups (r144-08.11): un ret/off con más
        # de 16 dígitos hex significativos pasaba
        # la coherencia (ret >= parche sin techo,
        # cuts sin convertir) y el loader lo leía
        # envuelto a otra dirección, con el pack
        # «listo» degradado o muriendo al jugar.
        # Ceros a la izquierda sí: el valor manda.
        # Sin lstrip si ya cabe (r165-08.9): copiaba
        # los dígitos de cada fila aunque midieran
        # ≤16, que es lo normal; el desplazamiento
        # evita rebanar el «-0x» de gates.
        return len(digitos) - inicio <= 16 \
            or len(digitos[inicio:].lstrip("0")) <= 16
    # gates: ret único (cada bloque tiene su ldp) y en parche.
    rets = set()
    for fila in tablas["gates.tsv"]:
        par = _RE_FILA_GATES.fullmatch(fila)
        if not par or not hex_cabe(
                g1 := par.group(1),
                3 if g1[0] == "-" else 2) \
                or not hex_cabe(par.group(4)):
            return False
        ret = int(par.group(1), 16)
        en_parche = parche_off <= ret < 0 if parche_off < 0 \
            else ret >= parche_off
        if trasera_off is not None:
            en_parche = en_parche or trasera_off <= ret < trasera_fin
        # Sin int() de miles de dígitos (r142-08.12):
        # un arg/oid decimal artesanal pasaba el
        # límite de conversión de Python y moría con
        # ValueError en vez de tabla no coherente.
        # Más de 10 dígitos significativos ya pasa
        # 0x7fffffff sin convertir.
        arg = par.group(3)
        if ret % 4 or not en_parche or ret in rets \
                or (len(arg) > 10
                    and len(arg.lstrip("0")) > 10) \
                or int(arg) > 0x7fffffff \
                or not en_texto(int(par.group(4), 16)):
            return False
        rets.add(ret)
    # sites: sitio suelto, ventana W, salto J/T, spin S.
    for fila in tablas["sites.tsv"]:
        # Despacho por el carácter tras el
        # primer tabulador (r167-08.8): se
        # probaban hasta cuatro regex por
        # fila. W/J/T/S en mayúscula solo
        # pueden casar su patrón (el de
        # sitio suelto empieza por x/t/s/c
        # en minúscula) y cualquier otro
        # solo el de sitio suelto; si el
        # suyo no casa, ninguno casa.
        corte_s = fila.find("\t")
        marca_s = fila[corte_s + 1] \
            if 0 <= corte_s < len(fila) - 1 else ""
        par = _RE_FILA_SITIO.fullmatch(fila) \
            if marca_s not in ("W", "J", "T", "S") else None
        if par:
            if not hex_cabe(par.group(1)) \
                    or not en_texto(int(par.group(1), 16)):
                return False
            continue
        par = _RE_FILA_W.fullmatch(fila) \
            if marca_s == "W" else None
        if par:
            if not hex_cabe(par.group(1)) \
                    or not hex_cabe(par.group(2)):
                return False
            lo, hi = int(par.group(1), 16), int(par.group(2), 16)
            if not en_texto(lo) or hi % 4 or not lo < hi <= texto_fin:
                return False
            continue
        par = _RE_FILA_J.fullmatch(fila) \
            if marca_s == "J" else None
        if par:
            # Conteo sin convertir (r142-08.12): solo
            # importa que no sea cero, y miles de
            # dígitos morían en int().
            if not hex_cabe(par.group(1)) \
                    or not hex_cabe(par.group(2)) \
                    or not en_texto(int(par.group(1), 16)) \
                    or not par.group(3).strip("0"):
                return False
            continue
        par = _RE_FILA_TS.fullmatch(fila) \
            if marca_s in ("T", "S") else None
        if par:
            if not hex_cabe(par.group(1)) \
                    or not en_texto(int(par.group(1), 16)) \
                    or any(not hex_cabe(t, 2)
                           or not en_texto(int(t, 16))
                           for t in par.group(2).split()):
                return False
            continue
        return False
    # cuts/obs/changed abren con la cabecera de este build.
    for nombre in ("cuts.tsv", "obs.tsv", "changed.tsv"):
        if not tablas[nombre] or tablas[nombre][0] != cabecera:
            return False
    for fila in tablas["cuts.tsv"][1:]:
        # Campos por índices (r168-08.3):
        # split("\t", 3) copiaba el cuarto
        # campo entero, que nadie mira; solo
        # mandan los tres primeros y que haya
        # un tercer tabulador.
        campos = _campos_tab(fila, 3)
        if campos is None \
                or not _RE_HEX0X_BAJO.fullmatch(campos[0]) \
                or not hex_cabe(campos[0], 2) \
                or not campos[1] or len(campos[1]) % 2 \
                or len(campos[1]) != len(campos[2]) \
                or not _RE_HEX_MIXTO.fullmatch(campos[1]) \
                or not _RE_HEX_MIXTO.fullmatch(campos[2]):
            return False
    for fila in tablas["obs.tsv"][1:]:
        campos = _campos_tab(fila, 3)
        if campos is None \
                or not _RE_HEX0X_BAJO_GRUPO.fullmatch(
                    campos[0]) \
                or not hex_cabe(campos[0], 2) \
                or not en_texto(int(campos[0], 16)) \
                or not _RE_DECIMAL.fullmatch(campos[1]) \
                or (len(campos[1]) > 10
                    and len(campos[1].lstrip("0")) > 10) \
                or int(campos[1]) > 0x7fffffff \
                or not _RE_HEX8_BAJO.fullmatch(campos[2]):
            return False
    suma = 0
    for fila in tablas["changed.tsv"][1:]:
        par = _RE_FILA_CHANGED.fullmatch(fila)
        if not par or not hex_cabe(par.group(1)) \
                or not hex_cabe(par.group(2)):
            return False
        off, n = int(par.group(1), 16), int(par.group(2), 16)
        suma += n
        if not n or off + n > texto_fin or suma > tamano_orig:
            return False
    return suma == tamano_orig


def _sello_modulo_texto(carpeta, m):
    """Sello propio de las salidas de un módulo: sha256 y
    tamaño de cada una, en orden fijo. El formato del original
    no trae conteo ni huella en gates/sites/cuts/obs, así que
    truncarlas quitando filas enteras al final (corte limpio en
    salto de línea al copiar el pack o llenarse el disco)
    pasaba forma y coherencia y el pack salía «listo» degradado
    o muriendo al jugar; igual un patched.bin a medias o un
    orig.bin cambiado a igual tamaño. Como .apple.key/.tools,
    es un archivo iOS junto al módulo que el host ignora."""
    lineas = []
    for s in SALIDAS_MODULO:
        ruta = carpeta / f"{m}.{s}"
        # Un lstat (r189-08.3): la huella
        # cacheada lstataba cada salida y
        # el tamaño repetía el lstat tras
        # hashear, por módulo al sellar y
        # al juzgar el sello. Los datos
        # viajan a la caché, como en
        # _digest_salidas. Mismo sello.
        try:
            datos = ruta.lstat()
        except OSError:
            return None
        sha = _sha256_cacheado(ruta, datos)
        if sha is None:
            return None
        lineas.append(f"{s}\t{sha}\t{datos.st_size}\n")
    return "".join(lineas)


def _sellar_modulo(carpeta, m):
    texto = _sello_modulo_texto(carpeta, m)
    if texto is None:
        raise Error(f"no se pudieron sellar las salidas de {m}: "
                    "módulo incompleto")
    escribir_lf(carpeta / f"{m}.apple.tablas", texto)


def _sello_modulo_valido(carpeta, m):
    # Acotado y sin enlace: un sello FIFO/enorme colgaba o se
    # leía entero, y por enlace casaba con contenido de fuera.
    # Sin sello (pack de antes de este sello) no hay completo:
    # reescribir reconvierte una vez y lo deja sellado, en vez
    # de sellar a ciegas unas tablas que ya podían venir
    # truncadas limpias de la copia anterior.
    crudo = _leer_bytes_acotado(carpeta / f"{m}.apple.tablas",
                                 4096)
    if crudo is None:
        return False
    try:
        texto = crudo.decode("utf-8")
    except UnicodeDecodeError:
        return False
    esperado = _sello_modulo_texto(carpeta, m)
    return esperado is not None and texto == esperado


def _digest_salidas(carpeta, nombres):
    """Digest de contenido de un conjunto de salidas (nombre,
    tamaño y SHA por archivo, orden fijo); None si alguna falta
    o no es regular sin enlace. La forma sola no ata el
    contenido: un .spv truncado en frontera de instrucción tras
    su FunctionEnd, un .res.json sin un recurso y un
    .runtime.metal cortado tras el entry point pasaban
    _spv_valido/_res_valido/_runtime_valido y el reuse/terminar
    daban la librería por buena degradada (corte limpio al
    copiar el pack o llenarse el disco, como las tablas de
    módulo de r40). Un digest por conjunto, no una fila por
    archivo: miles de shaders no inflan el sello, y si no casa
    se rehace el conjunto entero en vez de sellar a ciegas la
    parte que la forma no ve."""
    huella = hashlib.sha256()
    for nombre in sorted(nombres):
        ruta = carpeta / nombre
        # Un lstat (r171-08.3): la huella
        # cacheada lstataba cada salida
        # (miles de shaders) y el tamaño
        # repetía el lstat tras hashear.
        # Los datos viajan a la caché y el
        # tamaño sale de ellos; mismo
        # digest y mismo None.
        try:
            datos = ruta.lstat()
        except OSError:
            return None
        sha = _sha256_cacheado(ruta, datos)
        if sha is None:
            return None
        # Una codificación (r180-08.7): dos
        # encode() y la concatenación por
        # salida de la librería (miles).
        # Mismos bytes hasheados.
        huella.update(
            f"{nombre}\0{datos.st_size}:{sha}\n"
            .encode())
    return huella.hexdigest()


def _digest_pares_spv(carpeta, claves):
    """Digest de los pares pedidos y de cualquier otra salida
    de shader que haya en la librería SPIR-V: un par de una
    clave ausente/no seleccionada o un .metal/.metallib junto
    al SPIR-V (la carga alternativa del motor lee fuentes y
    reflexiones Metal de esta carpeta) viajaba invisible al
    digest de r41 y el host podía cargar por clave un shader
    que el sello no cubre. Una variante de caso tampoco se
    sella (en APFS es el nombre en minúsculas que el host
    abre): None, y la poda de la etapa la retira al
    reconstruir en vez de sellarla a ciegas."""
    nombres = {f"{k}{s}" for k in claves
               for s in (".spv", ".res.json")}
    # Sin materializar la carpeta (r178-08.9):
    # list(iterdir()) retenía un Path por
    # salida de la librería (miles) antes de
    # mirar la primera, en los dos digest.
    # Si el paseo falla se juzga solo lo
    # pedido, como cuando list() fallaba.
    try:
        for f in carpeta.iterdir():
            # casefold: una .ſpv/.reſ.json extra es la salida que
            # el host abre por el nombre con s en APFS; con lower()
            # viajaba invisible al digest y a la poda.
            # Exacto primero y sufijo por la cola
            # (r168-08.5): el par pedido ya está en
            # nombres en minúsculas y su casefold
            # es él mismo; el resto solo pliega el
            # nombre entero si la cola de 9 casa
            # (ningún carácter pliega a «.» salvo
            # el propio punto).
            # Nombre una vez (r172-08.1): f.name
            # reparte la ruta en cada acceso y se
            # leia hasta cinco veces por salida
            # de la libreria (miles). Mismo
            # conjunto y mismo None.
            nombre = f.name
            if nombre in nombres:
                continue
            if not nombre[-9:].casefold().endswith(
                    (".spv", ".res.json", ".metal",
                     ".metallib", ".json")):
                continue
            if nombre != nombre.casefold():
                return None
            nombres.add(nombre)
    except OSError:
        return _digest_salidas(
            carpeta,
            {f"{k}{s}" for k in claves
             for s in (".spv", ".res.json")})
    return _digest_salidas(carpeta, nombres)


def _digest_salidas_msl(carpeta, claves):
    """Digest de las salidas Metal en b-<host>: json/runtime
    de _b y laterales, y cualquier .metal/.metallib con ese
    nombre (el host carga el metallib antes que la fuente:
    uno plantado o de otra conversión tiene que romper el
    digest, no viajar invisible). También las de claves que
    el mapa ya no pide y con el conjunto pedido vacío: el
    digest de r41 solo miraba las claves pedidas en
    minúsculas, así que un <CLAVE>_B.METALLIB (en APFS, el
    metallib que el host abre) o el de una clave ausente
    pasaba terminar con el sello intacto. Variante de caso:
    None, nunca se sella; _borrar_salidas_msl la retira al
    reconstruir. La imagen b-<host>.img junto a la carpeta
    también entra: el host la lee como fallback por archivo
    (un metallib que solo está en la imagen gana a la fuente
    sellada) y era invisible al digest, así que una plantada
    o truncada tras el sello viajaba en el pack «listo». La
    conversión iOS nunca la escribe y la retira al sellar
    (la carpeta reconvertida es la librería); si aparece
    después, el digest deja de casar y terminar manda
    reconstruir, donde se retira. Sin imagen el digest es
    el de antes, byte a byte."""
    nombres = []
    # Sin materializar la carpeta (r178-08.9),
    # como en _digest_pares_spv.
    try:
        for f in carpeta.iterdir():
            # Exacto primero y prefiltro
            # (r169-08.6): casefold copiaba el
            # nombre de cada salida de la
            # librería (miles) antes de la
            # regex, también el exacto en
            # minúsculas, que es lo normal, y
            # los que no casan. Lo que casa la
            # regex en crudo ya es su plegado;
            # el resto solo pliega si puede
            # casar plegado: «_» en 16 (ningún
            # carácter pliega a «_» salvo él),
            # «b» plegada en 17 y sufijo de la
            # cola entre los cuatro.
            # Nombre una vez (r172-08.2): f.name
            # reparte la ruta en cada acceso y
            # se leia hasta nueve veces por
            # salida de la libreria (miles).
            # Mismos nombres y mismo None.
            nombre = f.name
            if _RE_SALIDA_MSL.fullmatch(nombre):
                nombres.append(nombre)
                continue
            if len(nombre) < 23 or nombre[16] != "_" \
                    or nombre[17].casefold() != "b" \
                    or not nombre[-13:].casefold().endswith(
                        (".json", ".runtime.metal",
                         ".metal", ".metallib")):
                continue
            bajo = nombre.casefold()
            if not _RE_SALIDA_MSL.fullmatch(bajo):
                continue
            if nombre != bajo:
                return None
            nombres.append(nombre)
    except OSError:
        # Sin carpeta y sin claves pedidas es el conjunto
        # vacío sellable (todo ausente permitido); con claves,
        # falta la librería entera.
        base = hashlib.sha256(b"").hexdigest() \
            if not claves else None
    else:
        if not nombres:
            # Vacío solo vale si no se pedía ninguna clave: con
            # claves pedidas y ni una salida, no hay librería que
            # sellar (la forma por clave ya lo caza, esto no
            # finge el digest vacío encima).
            base = hashlib.sha256(b"").hexdigest() \
                if not claves else None
        else:
            base = _digest_salidas(carpeta, nombres)
    if base is None or not _RE_CARPETA_B.fullmatch(
            carpeta.name):
        return base
    imagen = Path(str(carpeta) + ".img")
    # Hermanas en flujo (r179-08.1):
    # list(iterdir()) retenía un Path por
    # salida de la librería (miles) antes de
    # mirar la primera; si el paseo falla se
    # devuelve el base, como cuando list()
    # fallaba. Mismo None o mismo base.
    # Imagen plegada una vez (r169-08.6):
    # se plegaba por cada hermana de la
    # carpeta (miles de salidas).
    imagen_baja = imagen.name.casefold()
    nombre_imagen = imagen.name
    try:
        for f in carpeta.parent.iterdir():
            # Nombre una vez (r172-08.3): f.name
            # e imagen.name repartian la ruta en
            # cada hermana (miles de salidas) y
            # el exacto se comparaba releyendo
            # ambos. Mismo None.
            nombre = f.name
            if nombre != nombre_imagen \
                    and nombre[-4:].casefold() == ".img" \
                    and nombre.casefold() == imagen_baja:
                # Variante de caso de la imagen: en APFS es la
                # b-<host>.img que el host abre; nunca se sella.
                return None
    except OSError:
        return base
    # Un lstat (r171-08.9): is_symlink,
    # exists, la huella cacheada y el
    # tamaño eran cuatro stat de la
    # imagen por digest. Ausente es el
    # base de siempre; enlace, FIFO o
    # ilegible dan None por la huella
    # con los mismos datos, como antes.
    try:
        datos_imagen = imagen.lstat()
    except OSError:
        # Ausente o ilegible al mirar:
        # is_symlink/exists daban falso y
        # mandaba el base, como antes.
        return base
    sha = _sha256_cacheado(imagen, datos_imagen)
    if sha is None:
        return None
    huella = hashlib.sha256()
    # Sin concatenar (r189-08.1).
    huella.update(base.encode())
    huella.update(b"\0")
    huella.update(imagen.name.encode())
    huella.update(b"\0")
    huella.update(
        f"{datos_imagen.st_size}:{sha}\n".encode())
    return huella.hexdigest()


def _leer_digest_salidas(ruta):
    """Digest guardado en un sello «salidas\\t<hex>»: None si no
    hay sello (librería de antes del sello o conversión
    pendiente), \"\" si hay algo que no es ese sello exacto
    (truncado, por enlace, enorme: no casa nunca)."""
    if not _lexists(ruta):
        return None
    crudo = _leer_bytes_acotado(ruta, 4096)
    if crudo is None:
        return ""
    m = _RE_SALIDAS_DIGEST.fullmatch(crudo)
    return m.group(1).decode() if m else ""


def _modulo_completo(carpeta, m):
    """Todas las salidas que patch_nso.py siempre escribe y el
    host lee (gates/changed/orig/sites incluidos), con la
    forma de r38/r39 y el sello de contenido de arriba: con
    solo patched+fixups+clave, borrar una hermana dejaba el
    reuse y el pack «listo» degradados sin que nada lo notara."""
    try:
        # Ruta y un lstat por salida
        # (r169-08.10): cada salida se
        # construía dos veces y pagaba
        # is_file+is_symlink, y patched.bin
        # un stat más. Regular sin enlace y
        # tamaño del mismo lstat.
        def salida_valida(s):
            try:
                datos = (carpeta / f"{m}.{s}").lstat()
            except OSError:
                return False
            return stat.S_ISREG(datos.st_mode) \
                and (s != "patched.bin"
                     or datos.st_size > 0)
        return all(salida_valida(s) for s in SALIDAS_MODULO) \
            and _fixups_valido(carpeta / f"{m}.fixups.tsv") \
            and _tablas_modulo_coherentes(carpeta, m) \
            and _sello_modulo_valido(carpeta, m)
    except OSError:
        # Borrado entre el is_file y el stat: incompleto,
        # no traceback en reuse/terminar.
        return False


def _clave_modulo(ruta):
    """La clave .apple.key de un módulo, acotada: read_text()
    sin tope de una clave plantada de gigabytes se la comía
    en RAM en reescribir y en terminar, y por enlace casaba
    con contenido de fuera del pack."""
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as f:
            datos = os.fstat(f.fileno())
            if not stat.S_ISREG(datos.st_mode) or datos.st_size > 4096:
                return None
            texto = f.read(4097).decode("utf-8", "replace")
            # Sin strip sin blanco en un borde
            # (r169-08.10): copiaba la clave
            # entera por módulo y etapa.
            return texto.strip() if texto[:1].isspace() \
                or texto[-1:].isspace() else texto
    except OSError:
        return None


_DIGEST_CODIGO_CACHE = {}


def _digest_codigo_herramientas(herramientas, extra=()):
    """Huella del código que una etapa ejecuta de tools.zip: la
    marca y todo el .py de scripts/, packer/ (formats/ incluido),
    games/*.py y engine/peanuts/{profile,reuse,mods}. Mirar solo
    packer/*.py de primer nivel dejaba fuera justo los imports de
    segundo nivel (formats/ssr_*, dump_layout, game.py): cambiar
    uno reutilizaba módulos/split/librería de la versión anterior
    si la marca no cambiaba o venía plantada casando la vieja."""
    herramientas = Path(herramientas)
    # Sufijo primero y un lstat (r170-08.7):
    # is_file/is_symlink/parts se pagaban
    # por entrada de los seis árboles y el
    # lstat de la clave de caché repetía
    # por archivo de código. El sufijo
    # descarta casi todo sin stat, el
    # __pycache__ de los ancestros se mira
    # una vez por árbol y el lstat que
    # juzga regular es el de la clave.
    sufijos_codigo = (".py", ".pyc", ".so", ".dylib",
                      ".tsv", ".json", ".toml", ".metal",
                      ".h", ".txt")
    archivos = []
    for sub in ("scripts", "packer", "apple-tools",
                "engine/peanuts/profile",
                "engine/peanuts/reuse", "engine/peanuts/mods"):
        carpeta = herramientas / sub
        # Sin paseo si la raíz ya es
        # __pycache__ (r174-08.2): como en
        # la base del kit, cada archivo se
        # saltaba pero el árbol se recorría
        # y ordenaba entero para no aportar
        # nada al digest. Mismo digest.
        if _es_carpeta_sin_enlace(carpeta) \
                and "__pycache__" not in carpeta.parts:
            # No solo *.py en minúsculas: un EVIL.PY, un .so o
            # un .pyc sin fuente dentro del árbol se ejecuta
            # igual en APFS/import y cambiarlo no movía el
            # digest (reuse de la versión anterior).
            # __pycache__ fuera: su bytecode se regenera entre
            # etapas y movería el digest sin cambio de código.
            # Los datos que las herramientas leen también son
            # entrada de la conversión (r45): packer/
            # sdk_patches.tsv y engine/peanuts/profile/
            # mod_memory.tsv cambiaban sin mover el digest y
            # se reutilizaban módulos/split/librería viejos.
            pycache_en_raiz = "__pycache__" in carpeta.parts
            prefijo_sub = _prefijo_carpeta(carpeta)
            de_sub = []
            for f in _paseo(carpeta):
                if not _sufijo_en(f.suffix, sufijos_codigo):
                    continue
                # __pycache__ por corte
                # (r171-08.4): relative_to().parts
                # reconstruía ambas rutas por
                # archivo de código para buscar
                # un componente. En el relativo
                # por corte es «__pycache__/» al
                # principio o «/__pycache__/»
                # dentro; un archivo llamado
                # __pycache__.py no casa, como
                # con parts. Mismo conjunto.
                if pycache_en_raiz:
                    continue
                rel_sub = _relativo_posix(
                    f, carpeta, prefijo_sub)
                if rel_sub.startswith("__pycache__/") \
                        or "/__pycache__/" in rel_sub:
                    continue
                try:
                    datos_f = f.lstat()
                except OSError:
                    continue
                if stat.S_ISREG(datos_f.st_mode):
                    de_sub.append((f, datos_f))
            # Orden por texto (r171-08.4):
            # comparar Path reconstruía su
            # forma por comparación; en POSIX
            # el orden de Path es el de su
            # texto. Mismo orden y digest.
            archivos += sorted(de_sub,
                               key=lambda par: str(par[0]))
    # dmsh_pull.metal y las cabeceras de cadena/ABI también son
    # código que la conversión MSL ejecuta/lee: cambiarlas sin
    # tocar un .py reutilizaba la librería Metal anterior.
    for rel in ("apple-tools/dmsh_pull.metal", "nvn/dmsh_abi.h",
                "engine/apple/gfx/nvn/dmsh_chain.h"):
        f = herramientas / rel
        try:
            datos_f = f.lstat()
        except OSError:
            continue
        if stat.S_ISREG(datos_f.st_mode):
            archivos.append((f, datos_f))
    juegos = herramientas / "games"
    if _es_carpeta_sin_enlace(juegos):
        # Solo el primer nivel: games/<title> es el kit
        # mutable del jugador, no código de herramientas.
        de_juegos = []
        for f in juegos.glob("*"):
            if not _sufijo_en(f.suffix, sufijos_codigo):
                continue
            try:
                datos_f = f.lstat()
            except OSError:
                continue
            if stat.S_ISREG(datos_f.st_mode):
                de_juegos.append((f, datos_f))
        archivos += sorted(de_juegos,
                           key=lambda par: str(par[0]))
    # dmsh_pull.metal entra por el árbol apple-tools y por la
    # lista explícita: una sola vez, o su peso en la huella
    # dependía de por cuántas rutas se le nombrara.
    vistos = set()
    unicos = []
    for f, datos_f in archivos:
        # Vistos por texto (r171-08.4):
        # hashear Path por archivo de
        # código; el texto es su identidad
        # en POSIX, como su hash/igualdad.
        clave_visto = str(f)
        if clave_visto not in vistos:
            vistos.add(clave_visto)
            unicos.append((f, datos_f))
    archivos = unicos
    # Clave de caché por stat: terminar pide el digest por módulo
    # y rehashear todo el árbol cada vez era el coste dominante.
    clave_cache = [(str(f), d.st_size, d.st_mtime_ns,
                    d.st_ctime_ns, d.st_ino)
                   for f, d in archivos]
    marca = herramientas.parent / "version.txt"
    clave = (str(herramientas), tuple(extra),
             _sha256_regular(marca, 4096) or "sin-version",
             tuple(clave_cache))
    if clave in _DIGEST_CODIGO_CACHE:
        return _DIGEST_CODIGO_CACHE[clave]
    huella = hashlib.sha256()
    huella.update(clave[2].encode() + b"\0")
    for dato in extra:
        huella.update(str(dato).encode() + b"\0")
    prefijo_herr = _prefijo_carpeta(herramientas)
    for f, _datos_f in archivos:
        # Sin tope de 4 MiB: un .py mayor hasheaba como
        # «ausente» y cambiarlo no movía el digest (reuse de
        # módulos/split/librería de la versión anterior). En
        # streaming y con caché por stat, como el resto.
        # Relativo por corte (r171-08.4),
        # mismo digest byte a byte.
        huella.update(_relativo_posix(
                          f, herramientas, prefijo_herr).encode()
                      + b"\0" + (_sha256_regular(f)
                                  or "ausente").encode() + b"\0")
    digest = huella.hexdigest()
    _DIGEST_CODIGO_CACHE.clear()
    _DIGEST_CODIGO_CACHE[clave] = digest
    return digest


def _digest_tools_reescribir(ctx):
    """Versión de tools que convirtió un módulo: la clave solo
    casa fuente+perfil, así que actualizar patch_nso reutilizaba
    los .patched.bin de la versión anterior sin reconvertir.
    Capstone/lz4 también: son binarios del bundle fuera de
    tools.zip y su cambio no movía ni la marca ni el .py."""
    import importlib.util
    extra = []
    for nombre in ("capstone", "lz4"):
        try:
            spec = importlib.util.find_spec(nombre)
        except (ImportError, ValueError):
            spec = None
        if spec is None or not spec.origin:
            extra.append(f"{nombre}:ausente")
            continue
        carpeta = Path(spec.origin).parent
        piezas = []
        # Filtrar antes de ordenar (r147-08.5):
        # sorted(_paseo(...)) materializaba todos
        # los Path del árbol —también los que no
        # son código— para quedarse con tres
        # sufijos. El orden de los que quedan es
        # el mismo y el digest no cambia.
        # Sufijo primero y un stat
        # (r173-08.1): is_file() stataba
        # cada entrada del arbol (miles,
        # tambien las que no son codigo) y
        # las que quedaban pagaban un
        # segundo stat y dos f.name. Un
        # stat que sigue dice regular y
        # tamano a la vez; el orden por
        # Path y las piezas son los mismos.
        codigo = []
        for f in _paseo(carpeta):
            if not _sufijo_en(
                    f.suffix, (".py", ".so", ".dylib")):
                continue
            try:
                d = f.stat()
            except OSError:
                continue
            if stat.S_ISREG(d.st_mode):
                codigo.append((f, d))
        for f, d in sorted(codigo, key=lambda par: par[0]):
            piezas.append(f"{f.name}:{d.st_size}:"
                          f"{d.st_mtime_ns}:{d.st_ino}")
        extra.append(nombre + ":" + ",".join(piezas))
    # rwspin/zbic/cra viven en el binario de la app, no en
    # tools.zip ni en capstone/lz4: actualizar la app
    # reutilizaba los .patched.bin del helper anterior.
    extra.append("binario:" + _marca_binario_app())
    return _digest_codigo_herramientas(ctx.herramientas, extra)

def _reescribir_modulo(ctx, src, m, destino, clave, digest_tools,
                       env_extra=None):
    """Un módulo a destino/ con su clave apple la última; True si
    hubo reuse. Lo comparten los módulos del pack y los de cada
    variante (pack/<variante>/), como rewrite/rewrite_variants."""
    pa = ctx.pack_android
    clave_f = destino / f"{m}.apple.key"
    if _clave_modulo(clave_f) == clave and \
            _clave_modulo(destino / f"{m}.apple.tools") \
            == digest_tools and _modulo_completo(destino, m):
        # Un xmod/match de otra conversión sobrevivía al reuse y
        # el host aplicaba ramas de otro build: fuera, esta
        # conversión no los produce (sin --xmod nunca hay xmod).
        for s in SALIDAS_CONDICIONALES:
            viejo = destino / f"{m}.{s}"
            if _lexists(viejo):
                _limpiar_dir(viejo, f"la salida vieja {m}.{s}")
        return True
    _limpiar_dir(clave_f, "la clave anterior del módulo")
    # Y su sello: si la conversión muere, las salidas viejas no
    # quedan completas con la clave ya retirada.
    _limpiar_dir(destino / f"{m}.apple.tablas",
                 "el sello anterior del módulo")
    etapa_dir = destino / f".rewrite-{m}"
    _limpiar_dir(etapa_dir, f"la carpeta temporal de {m}")
    etapa_dir.mkdir(parents=True)
    env = {"DM_GAME": ctx.g.id, "DM_REWRITE_J": "1"}
    env.update(env_extra or {})
    log = destino / f"rewrite_{m}.log"
    try:
        rc = pa.run_in_process(
            ctx.herramientas / "packer" / "patch_nso.py",
            [str(src), str(etapa_dir), m, "--target", "apple"],
            env, log)
        if rc != 0:
            motivo = _motivo_herramienta(log)
            raise Error(f"patch_nso.py --target apple falló en {m} "
                        f"(código {rc})"
                        + (f": {motivo}" if motivo else
                           f"; ver rewrite_{m}.log"))
        sufijos = ("patched.bin", "fixups.tsv", "gates.tsv",
                   "sites.tsv", "cuts.tsv", "obs.tsv", "changed.tsv",
                   "orig.bin", "xmod.tsv", "match.tsv")
        # Sin sorted (r179-08.5): ordenar
        # todas las salidas de la etapa
        # (miles si patch_nso deja basura)
        # solo decidía qué nombre malo salía
        # en el error; se guarda el menor
        # malo al pasar y el error dice el
        # mismo. Mismas salidas y destinos.
        # Solo las válidas se retienen
        # (r180-08.2): list(iterdir()) y la
        # lista de nombres retenían un Path y
        # un nombre por salida (miles de
        # basura) aunque solo se mueven las
        # ≤11 esperadas y con una mala se
        # rechaza todo. Mismo error y destinos.
        salidas = []
        # Conjunto una vez y un lstat
        # (r171-08.8): el conjunto de
        # salidas se reconstruía (10
        # cadenas) por archivo de la etapa
        # —miles si patch_nso deja basura—
        # y is_symlink/is_file eran dos
        # stat. Regular sin enlace es el
        # mismo veredicto por modo y el
        # orden por nombre es el de Path
        # dentro de la misma carpeta.
        esperadas = {f"{m}.{s}" for s in sufijos}
        # Nombre una vez (r173-08.2):
        # f.name repartia la ruta tres
        # veces por salida de la etapa
        # (miles si patch_nso deja basura),
        # otra al montar producidas y otra
        # al mover. Misma poda y mismos
        # destinos.
        producidas = set()
        malo = None
        for f in etapa_dir.iterdir():
            nombre = f.name
            producidas.add(nombre)
            try:
                es_regular = stat.S_ISREG(
                    f.lstat().st_mode)
            except OSError:
                es_regular = False
            if not es_regular \
                    or (nombre != "build_src.sha256"
                        and nombre not in esperadas):
                if malo is None or nombre < malo:
                    malo = nombre
            else:
                salidas.append((f, nombre))
        if malo is not None:
            raise Error(f"patch_nso.py dejó algo que no es salida "
                        f"de {m} ({malo}): no se pone en el pack")
        # Todas las obligatorias tienen que venir de ESTA
        # conversión: si patch_nso.py dejaba solo patched+fixups
        # (corte, versión a medias), las hermanas de la conversión
        # anterior seguían en destino, _modulo_completo pasaba
        # mezclando dos builds y la clave nueva sellaba la mezcla
        # como reutilizable.
        faltan = [s for s in SALIDAS_MODULO
                  if f"{m}.{s}" not in producidas]
        if faltan:
            raise Error(f"patch_nso.py no dejó todas las salidas "
                        f"de {m} (faltan {', '.join(faltan)}): "
                        f"módulo incompleto")
        for f, nombre in salidas:
            os.replace(f, destino / nombre)
        # La condicional que esta conversión no produjo no puede
        # quedarse de la anterior: el host lee xmod.tsv si está.
        for s in SALIDAS_CONDICIONALES:
            if f"{m}.{s}" not in producidas:
                viejo = destino / f"{m}.{s}"
                if _lexists(viejo):
                    _limpiar_dir(viejo, f"la salida vieja {m}.{s}")
        etapa_dir.rmdir()
        # Sello antes de la clave y de darlo por completo: ata
        # estas salidas exactas (filas enteras incluidas) para
        # el reuse y terminar de builds siguientes.
        _sellar_modulo(destino, m)
        if not _modulo_completo(destino, m):
            raise Error(f"patch_nso.py no dejó las salidas "
                        f"completas de {m}: módulo incompleto")
    except BaseException:
        # Sin .rewrite-<m> a medias en el pack: un fallo dejaba
        # las salidas parciales ocupando sitio y, si el módulo
        # salía del perfil, viajaban en el pack para siempre
        # (terminar no las podaba). El log queda fuera.
        shutil.rmtree(etapa_dir, ignore_errors=True)
        raise
    escribir_lf(clave_f, clave + "\n")
    escribir_lf(destino / f"{m}.apple.tools", digest_tools + "\n")
    return False


def _variantes_perfil(pa, perfil):
    """Una carpeta propia por variante, incluso en APFS sin distinción
    de mayúsculas. Nunca mezclar una variante con datos del pack."""
    try:
        # Tope al leer (r181-08.1): list()
        # materializaba todas las variantes
        # que el perfil declarara antes de
        # mirar si pasan de 16; un generador
        # enorme se retenía entero para
        # rechazarlo después. Se leen 17
        # como mucho y la 17ª rechaza igual.
        variantes = []
        for variante in pa.variants(perfil):
            variantes.append(variante)
            if len(variantes) > 16:
                break
    except Exception as e:
        raise Error("no se pudieron leer las variantes del perfil: "
                    + _sanear_motivo(str(e))) from None
    if len(variantes) > 16:
        raise Error("el perfil declara demasiadas variantes: "
                    "no se construye")
    reservados = {"shaders", "msl", "kit", "scene_res", "ue_ui",
                  "cheats", "romfs", "aoc"}
    for variante in variantes:
        # La forma también se valida: desempaquetar a ciegas
        # moría con ValueError/AttributeError crudos, y unos
        # módulos como texto ("main") se recorrían por letras
        # en reescribir/terminar y la variante salía incompleta
        # en silencio en vez de parar con motivo.
        if not isinstance(variante, (list, tuple)) \
                or len(variante) != 2:
            raise Error("el perfil declara una variante que no "
                        "es (nombre, módulos): no se construye")
        nombre, mods = variante
        if not isinstance(nombre, str) \
                or not isinstance(mods, (list, tuple)) \
                or not mods \
                or not all(isinstance(m, str) and m for m in mods):
            raise Error(f"la variante {nombre!r} no declara "
                        "módulos válidos: no se construye")
        if not nombre.isalnum() or len(nombre) > 64 \
                or _clave_ruta(nombre) in reservados:
            raise Error(f"la variante {nombre!r} no tiene un nombre "
                        "de carpeta válido y exclusivo")
        reservados.add(_clave_ruta(nombre))
    return variantes


def _comprobar_binarios_packer():
    """Binarios del bundle que las etapas necesitan, antes de
    convertir nada: capstone 5 y lz4 (block y frame: el split
    exige frame, HAL .cmp issue #78 del original, y solo mirar
    block dejaba morir encontrar a mitad si su extensión no
    viajó) y zstd de la stdlib 3.14 (módulo binario en
    Frameworks/; sin él el split/.nup morían a mitad con el
    ImportError crudo)."""
    try:
        import capstone
        import lz4.block  # noqa: F401
        import lz4.frame  # noqa: F401
    except ImportError as e:
        raise Error(f"falta {e.name} en el Python embebido: el reescritor lo necesita") from None
    try:
        from compression import zstd  # noqa: F401
    except ImportError:
        try:
            from backports import zstd  # noqa: F401
        except ImportError:
            raise Error("falta compression.zstd en el Python "
                        "embebido: el buscador de shaders lo "
                        "necesita") from None
    if capstone.cs_version()[0] != 5:
        raise Error(f"Capstone {capstone.__version__}: el reescritor exige Capstone 5")


def etapa_reescribir(a):
    ctx = Contexto(a)
    huella_entradas = _huella_entradas_actual(ctx.trabajo)
    pa = ctx.pack_android
    _comprobar_binarios_packer()
    mods = pa.dump_modules(ctx.g, ctx.exe)
    _revisar_modulos(mods)
    srcs = {m: ctx.exe / m for m in mods}
    if falta := [m for m in mods if not srcs[m].is_file()]:
        raise Error(f"faltan módulos del perfil en el dump: {' '.join(falta)}")
    # Avisos del original antes de convertir (pack_android main):
    # un DLC que pide una versión mayor y un módulo cuyo build no
    # es ninguno del perfil construían en silencio y el juego no
    # usaba el DLC / no aplicaba los cortes por build.
    for tid, ruta_dlc in sorted(ctx.dlc.items()):
        try:
            necesita = ctx.pack_dump.dlc_required_version(ruta_dlc)
        except Exception:
            necesita = 0
        if necesita > ctx.ver:
            texto = (f"el DLC {tid:016X} pide la versión {necesita} "
                     f"del juego y este pack es la {ctx.ver}: el "
                     "juego puede no usarlo")
            print(f"[RED] {texto}", flush=True)
            progreso(0, 1, texto)
    ids = {m: _build_id_fuente(srcs[m]) for m in mods}
    try:
        sin_registrar = pa.unregistered(ctx.g, ids)
    except Exception:
        sin_registrar = {}
    for m, conocidos in sin_registrar.items():
        texto = (f"{m} (build {ids[m]}) no es ninguno de los "
                 f"builds del perfil ({', '.join(conocidos)}): los "
                 "cortes por build no se aplican")
        print(f"[RED] {texto}", flush=True)
        progreso(0, 1, texto)
    # Guest Vulkan (Hades): solo vale el main que nombra el
    # perfil; el original para ANTES de convertir y aquí se
    # construía entero un pack que no puede dibujar.
    filas_guest = ctx.g.values("guest_vulkan")
    if filas_guest:
        if len(filas_guest) != 1 or len(filas_guest[0]) != 1 \
                or not filas_guest[0][0]:
            raise Error("el perfil declara guest_vulkan sin nombrar "
                        "un solo build de main: no se construye")
        quiero = filas_guest[0][0]
        if ids.get("main") != quiero:
            vers = [f"{b.get('display', v)} ({v})"
                    for v, b in ctx.g.builds().items()
                    if b.get("main") == quiero]
            raise Error(
                f"{ctx.g.get('name', 'este juego')} dibuja con sus "
                "propios shaders Vulkan y solo vale la versión "
                + (" o ".join(vers) or f"de main {quiero}")
                + f"; el main de este dump es "
                  f"{ids.get('main') or 'ninguno'}: construye con "
                  "esa versión")
    if zb := [m for m in mods if pa.nso_zbic(srcs[m])]:
        sys.path.insert(0, str(ctx.herramientas / "packer"))
        import nso
        try:
            ok = nso.zbic_decoder()
        except nso.Error as e:
            raise Error(f"{' '.join(zb)}: ZBIC (sistema 22.0.0+): {e}") from None
        if not ok:
            raise Error(f"{' '.join(zb)}: ZBIC y no hay decodificador enlazado (zbic)")
    # NROs que el juego carga en runtime, como pack_android.
    nros = pa.collect_nros(ctx.exe, ctx.romfs, ctx.trabajo, in_process=True)
    # Choque por vistas de claves
    # (r193-08.5): set(srcs) y set(nros)
    # copiaban las claves de los dos
    # dicts para intersectarlas; las
    # vistas intersectan igual.
    if choque := sorted(srcs.keys() & nros.keys()):
        raise Error(f"un NRO se llama como un módulo del juego "
                    f"({' '.join(choque)}): no se convierte a ciegas")
    todos = srcs | nros
    _revisar_modulos(list(todos))
    ctx.pack.mkdir(parents=True, exist_ok=True)
    _limpiar_dir(ctx.pack / "pack.tsv", "la marca del pack anterior")
    claves = {m: _clave_apple(pa, src, ctx.g)
              for m, src in todos.items()}
    digest_tools = _digest_tools_reescribir(ctx)
    # Variantes (rewrite_variants del original): cada módulo de
    # la fila variant se convierte otra vez con DM_PATCH_VARIANT
    # en pack/<variante>/; sin esto la variante nunca existía y
    # terminar solo podía prometer una carpeta que nadie hizo.
    variantes = _variantes_perfil(pa, ctx.g)
    # Validadas enteras antes de convertir la
    # base (r241-08.1): r239 las contó en el
    # total desde el principio, pero su revisión
    # y el módulo que falta seguían tras la
    # base: se convertía todo para morir por
    # una variante imposible ya conocida.
    for nombre_var, mods_var in variantes:
        _revisar_modulos(mods_var)
        if falta_var := [m for m in mods_var
                         if m not in srcs]:
            raise Error(f"la variante {nombre_var} nombra módulos "
                        f"que el perfil no tiene: "
                        f"{' '.join(falta_var)}")
    # Total con variantes desde el bucle base
    # (r239-08.1; r228-08.4 solo lo aplicó al bucle
    # de variantes): la base llegaba al 100 % de la
    # etapa y al empezar la primera variante el %
    # retrocedía a hechos/total.
    total_modulos = len(todos) + sum(
        len(mods_var) for _nombre, mods_var in variantes)
    hechos = 0
    for m, src in todos.items():
        progreso(hechos, total_modulos,
                 f"convirtiendo {m} para Apple")
        reuse = _reescribir_modulo(ctx, src, m, ctx.pack, claves[m],
                                   digest_tools)
        hechos += 1
        progreso(hechos, total_modulos,
                 f"{m} ya convertido (reuse)" if reuse
                 else f"{m} convertido")
    for nombre_var, mods_var in variantes:
        carpeta_var = ctx.pack / nombre_var
        if _no_es_carpeta(carpeta_var):
            _limpiar_dir(carpeta_var,
                         f"la carpeta de la variante {nombre_var}")
        carpeta_var.mkdir(parents=True, exist_ok=True)
        for m in mods_var:
            progreso(hechos, total_modulos,
                     f"convirtiendo {m} ({nombre_var}) para Apple")
            _reescribir_modulo(
                ctx, srcs[m], m, carpeta_var,
                f"{claves[m]} variant={nombre_var}", digest_tools,
                {"DM_PATCH_VARIANT": nombre_var})
            hechos += 1
            progreso(hechos, total_modulos,
                     f"{m} ({nombre_var}) convertido")
    manifiesto_nro = pa.nro_manifest(ctx.trabajo, nros)
    if manifiesto_nro is not None:
        pa.place_nros(manifiesto_nro, ctx.pack)
    else:
        pa.place_nros(None, ctx.pack)
    if _huella_entradas_actual(ctx.trabajo) != huella_entradas:
        raise Error("los archivos del juego cambiaron durante "
                    "la construcción: vuelve a construir")
    escribir_lf(ctx.trabajo / "reescrito.tsv",
                f"entradas\t{huella_entradas}\n"
                + "".join(f"{m}\t{claves[m]}\n" for m in todos))
    return 0


# ------------------------------------------------------------- encontrar

def _pkg_completo(pkg, mapa):
    """El paquete del split con todos los .bin que el mapa del
    perfil nombra, no vacíos y sin enlaces. Con solo «pkg no
    vacío + tablas + marca», borrar un paquete tras el split
    reutilizaba el split a medias y shaders moría (o marcaba
    ausentes) sin que encontrar lo rehíciera nunca."""
    if not _es_carpeta_sin_enlace(pkg):
        return False
    paquetes = set()
    if mapa.is_file():
        try:
            for linea in _lineas_archivo(mapa):
                # Sin rstrip+split (r165-08.4): partían
                # cada fila del mapa para mirar c[0] y
                # que haya más de cuatro campos, y
                # lower() bajaba el nombre entero; la
                # cola de cuatro dice lo mismo.
                corte = linea.find("\t")
                if corte < 0:
                    continue
                nombre = linea[:corte]
                # Exacto y ASCII sin mayúscula
                # antes del lower (r198-08.10),
                # como en _mapa_shader_valido:
                # la cola ya en minúsculas se
                # copiaba por fila del mapa.
                cola_bin = nombre[-4:]
                if cola_bin != ".bin" and (
                        (cola_bin.isascii()
                         and not _RE_MAYUS.search(cola_bin))
                        or cola_bin.lower() != ".bin"):
                    continue
                pos = corte
                for _ in range(3):
                    pos = linea.find("\t", pos + 1)
                    if pos < 0:
                        break
                if pos >= 0:
                    paquetes.add(nombre)
        except Error:
            return False
    if not paquetes:
        # Un lstat por .bin (r169-08.8):
        # is_file/is_symlink/stat eran tres.
        def bin_valido(f):
            try:
                datos = f.lstat()
            except OSError:
                return False
            return stat.S_ISREG(datos.st_mode) \
                and datos.st_size > 0
        return any(bin_valido(f) for f in pkg.glob("*.bin"))
    # Una pasada (r165-08.4): all() y el len([...])
    # recorrían los paquetes dos veces, juzgaban
    # «/»/«..» dos veces y construían pkg/nombre
    # tres veces por paquete. Un nombre inseguro o
    # un paquete ausente/vacío/enlace es el mismo
    # False de antes.
    for nombre in paquetes:
        if "/" in nombre or ".." in nombre:
            return False
        ruta = pkg / nombre
        try:
            datos = ruta.lstat()
        except OSError:
            return False
        if not stat.S_ISREG(datos.st_mode) \
                or datos.st_size == 0:
            return False
    return True


def _tablas_split_coherentes(trabajo, perfil_dir, table_path):
    """Las tablas del split no están truncadas a vacío cuando el
    perfil trae la suya con filas: borrar/truncar shader_pairs
    o shader_facts tras el split reutilizaba el split y los
    pixel emparejados/los hechos se perdían sin rehacerlo."""
    # Un stat por tabla (r189-08.3):
    # is_file()+stat() eran dos stat
    # siguiendo el enlace por tabla y
    # lado. El stat que sigue dice lo
    # mismo: regular y su tamaño, o
    # ausente. Mismo veredicto.
    def tamano_regular(ruta):
        try:
            datos = ruta.stat()
        except OSError:
            return None
        return datos.st_size \
            if stat.S_ISREG(datos.st_mode) else None
    for nombre in ("shader_facts.tsv", "shader_pairs.tsv",
                   "pso_pairs.tsv"):
        perfil = table_path(perfil_dir, nombre)
        split = trabajo / "shaders" / nombre
        tamano_perfil = tamano_regular(perfil)
        if tamano_perfil \
                and tamano_regular(split) in (None, 0):
            return False
    return True


def _huella_tablas_perfil(ctx):
    """Huella de todas las tablas .tsv del perfil (y patches.py):
    la lista cerrada dejaba fuera shader_facts/gl_capture/
    vk_delta/bf_want/geo_mesh…, y un kit que solo cambiaba una de
    esas reutilizaba el split y la librería anteriores."""
    huella = hashlib.sha256()
    carpeta = ctx.g.dir
    nombres = set()
    if _es_carpeta_sin_enlace(carpeta):
        # Recursivo: profile/speedfix/x.tsv de un .pnk se
        # coloca en subcarpeta y cambiar solo esa tabla
        # reutilizaba split y librería anteriores.
        # _paseo iterativo, no os.walk: un perfil plantado de
        # miles de niveles moría con RecursionError aqui, el
        # último walk recursivo que quedaba en el packer.
        # Cola plegada (r167-08.10): el
        # nombre entero se plegaba por
        # archivo del perfil para mirar
        # «.tsv»; el plegado es por carácter
        # y no acorta, así que los últimos
        # cuatro caracteres dicen lo mismo.
        prefijo_tablas = _prefijo_carpeta(carpeta)
        for f in _paseo(carpeta):
            # Cola primero y un lstat
            # (r169-08.7): is_file+is_symlink
            # eran dos stat por archivo del
            # perfil, también los que no son
            # .tsv. Regular sin enlace es el
            # mismo veredicto por modo.
            if not f.name.endswith(".tsv") \
                    and f.name[-4:].casefold() != ".tsv":
                continue
            try:
                if not stat.S_ISREG(f.lstat().st_mode):
                    continue
            except OSError:
                continue
            # Relativo por corte (r171-08.6):
            # relative_to+as_posix por tabla
            # del perfil (miles en un kit
            # artesanal). Mismo conjunto.
            nombres.add(_relativo_posix(
                f, carpeta, prefijo_tablas))
            if len(nombres) > 65536:
                # Cortar el conjunto en silencio dejaba tablas
                # fuera del sello: cambiar una de ellas reusaba
                # split/librería de otro perfil.
                raise Error("el perfil trae demasiadas tablas: "
                            "no se sella a medias")
    nombres |= {"game.tsv", "shader_map.tsv", "patches.py"}
    for nombre in sorted(nombres):
        tabla = ctx.game.table_path(carpeta, nombre) \
            if nombre != "patches.py" and "/" not in nombre \
            else carpeta / nombre
        # Siempre por contenido, también la tabla grande: por
        # stat, el shader_map real de 24,5 MB de
        # 0100AD80208A8000 nunca casaba entre etapas, porque
        # Contexto recopía el kit sobre games/<title> en cada
        # etapa y inode/mtime/ctime de la copia cambian con el
        # mismo contenido (terminar rechazaba siempre la
        # librería de ese juego). La caché por stat evita
        # rehashear dentro de la etapa; entre etapas es una
        # lectura de la tabla, acotada por el tope del kit.
        sello = _sha256_cacheado(tabla) or "ausente"
        # Sin concatenar (r189-08.1), como
        # los demás sellos. Mismos bytes.
        huella.update(nombre.encode())
        huella.update(b"\0")
        huella.update(sello.encode())
        huella.update(b"\0")
    return huella.hexdigest()


def _marca_split(trabajo, huella):
    """La marca del split con el sello de sus salidas: la
    huella sola decía de qué inputs salió, pero una tabla o
    un .bin truncados tras el split (no vacíos) se
    reutilizaban igual y los pares/shaders se perdían o la
    etapa de shaders moría sin rehacer el split. Stat por
    salida, sin leer gigabytes de paquete."""
    pkg = trabajo / "shaders" / "pkg"
    if not _es_carpeta_sin_enlace(pkg):
        return None
    # Digest de las salidas, no una línea por archivo: con un
    # paquete de miles de .bin la marca pasaba del tope de
    # 1 MB de _lineas_registro y el reuse del split no casaba
    # nunca (split entero rehecho en cada build). La marca
    # vieja no casa y el split se rehace una vez.
    # En flujo y un lstat (r169-08.4): la
    # lista de rutas materializaba todos
    # los .bin con su nombre relativo antes
    # de sellar el primero, y cada uno
    # pagaba is_symlink más el lstat. Mismo
    # orden y mismo digest.
    salidas = hashlib.sha256()

    def sella(nombre, ruta):
        try:
            datos = ruta.lstat()
        except OSError:
            return False
        if stat.S_ISLNK(datos.st_mode):
            return False
        # NUL de encuadre (r51), como _huella_entradas.
        salidas.update(
            f"{nombre}\0{datos.st_size}:{datos.st_mtime_ns}:"
            f"{datos.st_ctime_ns}:{datos.st_ino}\0".encode())
        return True

    for t in ("shader_map.tsv", "shader_facts.tsv",
              "shader_pairs.tsv", "pso_pairs.tsv"):
        if not sella(f"shaders/{t}",
                     trabajo / "shaders" / t):
            return None
    prefijo_pkg = _prefijo_carpeta(pkg)
    for f in _paseo(pkg):
        # Relativo por corte (r171-08.7):
        # relative_to+as_posix por .bin del
        # paquete (miles). Misma marca.
        if not sella(
                f"shaders/pkg/"
                f"{_relativo_posix(f, pkg, prefijo_pkg)}",
                f):
            return None
    return f"{huella}\nsalidas\t{salidas.hexdigest()}\n"


def _marca_split_valida(ruta, trabajo, huella):
    esperada = _marca_split(trabajo, huella)
    if esperada is None:
        return False
    try:
        lineas = _lineas_registro(ruta)
    except Error:
        return False
    while lineas and not lineas[-1]:
        lineas.pop()
    return lineas == esperada.rstrip("\n").split("\n")


def _salidas_split_validas(tmp, tablas):
    """Lo que el split dejó, antes de sustituir el paquete
    anterior: un pkg/tabla por enlace se instalaba y la marca
    lo rechazaba ya con el anterior borrado."""
    # El interior de pkg también: un .bin por enlace se instalaba
    # y la marca lo rechazaba ya con el anterior borrado.
    # Un lstat por entrada (r169-08.5):
    # is_symlink/is_dir/is_file eran hasta
    # tres stat por .bin del paquete y la
    # ruta de cada tabla se construía dos
    # veces. Mismo veredicto por modo:
    # carpeta o regular sin enlace dentro,
    # regular sin enlace en las tablas.
    def modo(ruta):
        try:
            return ruta.lstat().st_mode
        except OSError:
            return 0
    def dentro_valido(f):
        m = modo(f)
        return stat.S_ISDIR(m) or stat.S_ISREG(m)
    return stat.S_ISDIR(modo(tmp / "pkg")) \
        and all(dentro_valido(f) for f in _paseo(tmp / "pkg")) \
        and all(stat.S_ISREG(modo(tmp / t)) for t in tablas)


def _sello_dump_split(trabajo, juego, exe, romfs, dlc):
    """Sello de los inputs del split sin stat volátil de lo
    derivado: el backend reextrae el directo (y reescribe el
    .nup) en cada build, así que sellar juego/exe/romfs por
    inode/mtime/ctime hacía que la marca del split no casara
    nunca entre builds y el split se rehiciera entero siempre.
    Lo derivado se sella por las entradas fuente (stat del
    archivo del jugador, estable), el manifiesto directo por
    contenido y nombres/tamaños del exefs; el dump del jugador
    (carpeta/.nup suyo) sí por stat, que es su fuente."""
    huella = hashlib.sha256()
    juego = Path(juego)
    importado = Path(trabajo) / "importado"
    derivado = str(juego).startswith(str(importado) + "/")
    # Encuadre con NUL en todo el sello (r51): nombres y
    # rutas con tabulador/salto incrustaban la línea de
    # otro archivo y el sello casaba con otro dump, como
    # en _huella_entradas.
    if derivado:
        huella.update(b"derivado\0")
        huella.update(_huella_entradas_actual(trabajo).encode()
                      + b"\0")
        manifiesto = juego / "nsp-direct.tsv"
        huella.update((_sha256_cacheado(manifiesto)
                       or "sin-manifiesto").encode() + b"\0")
        # Un stat por raiz y nombre una vez
        # (r173-08.3): is_file()/is_dir()
        # eran dos stat por raiz y f.name
        # repartia la ruta dos veces por
        # candidato del dump (miles). Un
        # stat que sigue dice regular o
        # carpeta; misma huella.
        def _candidatos(raiz):
            try:
                modo = raiz.stat().st_mode
            except OSError:
                return []
            if stat.S_ISREG(modo):
                return [raiz]
            return _paseo(raiz) if stat.S_ISDIR(modo) else []
        try:
            datos_juego = juego.stat()
            if stat.S_ISREG(datos_juego.st_mode):
                huella.update(
                    f"nup\0{datos_juego.st_size}\0".encode())
        except OSError:
            pass
        for raiz in (exe, romfs,
                     *(dlc[tid] for tid in sorted(dlc))):
            for f in _candidatos(raiz):
                nombre = f.name
                try:
                    huella.update(
                        f"{nombre}\0{f.stat().st_size}\0".encode())
                except OSError:
                    huella.update(f"{nombre}\0ausente\0".encode())
        return huella.hexdigest()
    try:
        datos = juego.stat()
        huella.update(f"juego\0{datos.st_size}:{datos.st_mtime_ns}:"
                      f"{datos.st_ctime_ns}:{datos.st_ino}\0".encode())
    except OSError:
        pass
    aplicadas = Path(trabajo) / "entradas-aplicadas.tsv"
    huella.update((_sha256_regular(aplicadas, 1 << 20)
                   or "sin-aplicadas").encode() + b"\0")
    for raiz in (exe, romfs, *(dlc[tid] for tid in sorted(dlc))):
        # Como arriba (r173-08.3): un stat
        # por raiz y la ruta en texto una
        # vez por candidato.
        try:
            modo = raiz.stat().st_mode
        except OSError:
            continue
        candidatos = [raiz] if stat.S_ISREG(modo) \
            else _paseo(raiz) if stat.S_ISDIR(modo) else []
        for f in candidatos:
            texto = str(f)
            try:
                datos = f.stat()
                huella.update(f"{texto}\0{datos.st_size}:"
                              f"{datos.st_mtime_ns}:"
                              f"{datos.st_ctime_ns}:{datos.st_ino}\0"
                              .encode())
            except OSError:
                huella.update(f"{texto}\0ausente\0".encode())
    return huella.hexdigest()


def etapa_encontrar(a):
    ctx = Contexto(a)
    _exigir_entradas_estables(ctx.trabajo)
    pa = ctx.pack_android
    # Antes del split, no solo antes del swap: con shaders/ por
    # enlace, pkg.tmp se limpiaba/creaba y el split escribía
    # fuera de trabajo aunque luego se rechazara el swap.
    # Un lstat (r192-08.1): la forma de
    # tres stat y la ruta remontada en
    # cada comprobación quedaban en las
    # dos etapas de shaders tras
    # r189/r190/r191. _no_es_carpeta
    # dice lo mismo: enlace, archivo o
    # FIFO presente, sí; carpeta o
    # ausente, no.
    if _no_es_carpeta(ctx.trabajo / "shaders"):
        raise Error("la carpeta de shaders no es una carpeta de "
                    "trabajo: vuelve a construir")
    pkg = ctx.trabajo / "shaders" / "pkg"
    # Reuse solo si el split se hizo de este dump/versión/DLC y con
    # este perfil: antes cualquier pkg viejo valía, y un kit nuevo
    # o una actualización nueva reutilizaban el split anterior.
    huella = hashlib.sha256()
    # NUL de encuadre (r51): la ruta del juego con
    # tabulador/salto incrustaba versión/DLC ajenos.
    huella.update(f"{ctx.juego}\0{ctx.ver}\0{sorted(ctx.dlc)}\0"
                  .encode())
    # La versión de tools y el propio split: tras actualizar la app,
    # el split anterior se reutilizaba aunque shader_split cambiara.
    # Todo el código, no solo shader_split.py: el split importa
    # formats/ssr_* y pack_dump/game, y cambiar uno de esos sin
    # mover la marca reutilizaba el split anterior.
    huella.update(_digest_codigo_herramientas(
        ctx.herramientas).encode() + b"\0")
    # El split lee el dump con helpers del binario (zbic):
    # actualizar la app reutilizaba el split anterior.
    huella.update(_marca_binario_app().encode() + b"\0")
    # El dump entra por _sello_dump_split: sustituir el juego
    # en la misma ruta y versión reutilizaba el split anterior
    # si solo se nombraban rutas, pero sellar por stat el
    # directo/.nup derivado (reextraído/reecrito en cada build)
    # hacía que la marca no casara nunca entre builds.
    huella.update(_sello_dump_split(
        ctx.trabajo, ctx.juego, ctx.exe, ctx.romfs,
        ctx.dlc).encode() + b"\0")
    # Todo lo del perfil que el split lee, no solo el mapa: un kit
    # que solo cambiaba una tabla reutilizaba el split anterior
    # como si nada hubiera cambiado.
    huella.update(_huella_tablas_perfil(ctx).encode())
    marca = ctx.trabajo / "shaders" / "pkg-origen.tsv"
    tablas = ("shader_map.tsv", "shader_facts.tsv",
              "shader_pairs.tsv", "pso_pairs.tsv")
    mapa_perfil = ctx.game.table_path(ctx.g.dir, "shader_map.tsv")
    if _pkg_completo(pkg, mapa_perfil) \
            and all(_es_regular_sin_enlace(
                        ctx.trabajo / "shaders" / t)
                    for t in tablas) \
            and (_tamano_regular_sin_enlace(
                    ctx.trabajo / "shaders" / "shader_map.tsv")
                 or 0) > 0 \
            and _tablas_split_coherentes(ctx.trabajo, ctx.g.dir,
                                         ctx.game.table_path) \
            and _marca_split_valida(marca, ctx.trabajo,
                                    huella.hexdigest()):
        # El mapa del split más los ausentes marcados son el mapa
        # del perfil: sin _absent.tsv (borrado/truncado tras el
        # split) shaders moría buscando un ausente y encontrar
        # reutilizaba el split a medias para siempre.
        if mapa_perfil.is_file():
            quiero = pa.map_keys(mapa_perfil)
            tengo = pa.map_keys(ctx.trabajo / "shaders"
                                / "shader_map.tsv")
            ausentes = _claves_ausentes(pkg / "_absent.tsv", quiero)
            if tengo | ausentes != quiero or tengo & ausentes:
                pass    # a rehacer el split, abajo
            else:
                progreso(1, 1, "shaders ya encontrados (reuse)")
                return 0
        else:
            progreso(1, 1, "shaders ya encontrados (reuse)")
            return 0
    aoc = pa.indexed_aoc(ctx.dlc, ctx.app)
    if any(pa.AOC_SEP in str(p) or "\n" in str(p) for _, p in aoc):
        raise Error("la ruta de un DLC lleva un carácter de control: "
                    "renombra su carpeta y vuelve a construir")
    tmp = ctx.trabajo / "shaders" / "pkg.tmp"
    _limpiar_dir(tmp, "la carpeta temporal del split")
    tmp.mkdir(parents=True)
    try:
        nros = pa.collected_nros(ctx.trabajo)
        env = {"DM_GAME": ctx.g.id, "DM_SPLIT_TARGETED": "1",
               "DM_SPLIT_DIRECT": "1", "DM_SPLIT_J": "1"}
        if nros:
            env["DM_NRO_DIR"] = str(nros)
        args = [str(ctx.romfs), str(ctx.exe / "main"), str(tmp / "pkg"),
                str(tmp / "shader_map.tsv"),
                str(tmp / "shader_facts.tsv"),
                str(tmp / "shader_pairs.tsv"),
                str(tmp / "pso_pairs.tsv")]
        if aoc:
            args.append(pa.AOC_SEP.join(f"{i}={p}" for i, p in aoc))
        progreso(0, 1, "buscando los shaders en el RomFS")
        rc = pa.run_in_process(
            ctx.herramientas / "packer" / "shader_split.py",
            args, env, ctx.trabajo / "split.log")
        if rc != 0:
            motivo = _motivo_herramienta(ctx.trabajo / "split.log")
            raise Error(f"shader_split.py falló (código {rc})"
                        + (f": {motivo}" if motivo
                           else "; ver split.log"))
        # El split debe contener todos los shaders del mapa del
        # perfil (salvo los de otra versión registrada), como
        # split_shaders.
        if not _salidas_split_validas(tmp, tablas):
            raise Error("el split dejó una salida por un enlace o "
                        "incompleta: vuelve a construir")
        if ctx.game.table_path(ctx.g.dir, "shader_map.tsv").is_file():
            quiero = pa.map_keys(
                ctx.game.table_path(ctx.g.dir, "shader_map.tsv"))
            tengo = pa.map_keys(tmp / "shader_map.tsv")
            if not tengo and not pa.no_nvn_shaders(ctx.g):
                raise Error("no se encontró ningún shader: el dump no es de este juego o está incompleto")
            faltan = sorted(quiero - tengo)
            # Duros filtrando los ya ordenados
            # (r188-08.4): set(faltan) y otro
            # sorted rehacían el conjunto de
            # claves que faltan. Mismo orden y
            # mismo primero.
            permitidos = pa.may_lack(
                ctx.g, ctx.ver,
                pa.other_version_keys(ctx.g, ctx.ver))
            duros = [k for k in faltan
                     if k not in permitidos]
            if duros:
                raise Error(
                    f"{'falta' if len(duros) == 1 else 'faltan'} "
                    f"{_numero_es(len(duros))} "
                    f"shader{'' if len(duros) == 1 else 's'} "
                    "del perfil en el dump "
                    f"(primero {duros[0]}): otra versión "
                    "o dump incompleto")
            if faltan:
                escribir_lf(tmp / "pkg" / "_absent.tsv",
                            "".join(k + "\n" for k in faltan))
        if (ctx.trabajo / "shaders").is_symlink() \
                or not _salidas_split_validas(tmp, tablas):
            raise Error("el split dejó una salida por un enlace o "
                        "incompleta: vuelve a construir")
    except BaseException:
        # Sin pkg.tmp a medias ocupando el disco que el
        # siguiente intento necesita (el log queda fuera).
        shutil.rmtree(tmp, ignore_errors=True)
        raise
    _limpiar_dir(pkg, "el paquete de shaders anterior")
    (tmp / "pkg").rename(pkg)
    for f in list(tmp.iterdir()):
        os.replace(f, pkg.parent / f.name)
    tmp.rmdir()
    marca_texto = _marca_split(ctx.trabajo, huella.hexdigest())
    if marca_texto is None:
        raise Error("el split dejó una salida por un enlace o "
                    "incompleta: vuelve a construir")
    escribir_lf(marca, marca_texto)
    progreso(1, 1, "shaders encontrados")
    return 0


# --------------------------------------------------------------- shaders

def _traductor():
    """dmsh_xlate_main enlazado en la app, por ctypes sobre el binario
    principal. Sin él, error veraz: no se finge la traducción."""
    import ctypes
    binario = os.environ.get("PN_BINARIO_APP")
    try:
        lib = ctypes.CDLL(binario) if binario else ctypes.CDLL(None)
        fn = lib.dmsh_xlate_main
    except (OSError, AttributeError):
        raise Error("el traductor de shaders (NativeAOT) no está enlazado en la app") from None
    fn.argtypes = [ctypes.c_int, ctypes.POINTER(ctypes.c_char_p), ctypes.c_char_p]
    fn.restype = ctypes.c_int
    return fn


def _skey(ctx):
    """skey(ctl, code) de shader_split.py, tomado por nombre como
    vk_android_build.borrow_key (una sola copia de la clave)."""
    import ast
    fuente = _leer_fuente(ctx.herramientas / "packer" / "shader_split.py")
    try:
        arbol = ast.parse(fuente)
    except (SyntaxError, RecursionError, ValueError):
        raise Error("shader_split.py no se puede leer: no se "
                    "puede verificar el paquete") from None
    nombres = ("nvn2_ctl", "ctl_len", "key_ctl", "skey")
    fns = [n for n in arbol.body
           if isinstance(n, ast.FunctionDef) and n.name in nombres]
    consts = [n for n in arbol.body if isinstance(n, ast.Assign)
              and any(isinstance(t, ast.Name)
                      and t.id in ("NVN2_KEY_CTL", "CTL_MAGIC")
                      for t in n.targets)]
    # Nombres exactos, no solo el conteo: duplicar skey y
    # omitir ctl_len pasaba el conteo y moría después con
    # NameError crudo al verificar el primer registro.
    if sorted(n.name for n in fns) != sorted(nombres):
        raise Error("shader_split.py ya no define skey: no se puede verificar el paquete")
    try:
        crudo_salto = ctx.g.get("shader_key_skip", "0+0")
        if not isinstance(crudo_salto, str):
            raise ValueError
        salto = tuple(int(x, 0) for x in crudo_salto.split("+"))
        if len(salto) != 2 or min(salto) < 0 \
                or max(salto) > (1 << 20):
            raise ValueError
    except ValueError:
        raise Error("el perfil declara un shader_key_skip que no "
                    "es «a+b»: no se puede verificar el paquete") from None
    ns = {"struct": struct, "hashlib": hashlib, "KEY_SKIP": salto}
    exec(compile(ast.Module(body=consts + fns, type_ignores=[]),
                 "shader_split.py", "exec"), ns)
    return ns["skey"]


def _clave_registro(rec, skey):
    """La clave de un registro del paquete (record_key del original)."""
    if len(rec) < 0x38 or rec[:8] != b"BTCDBTCD":
        return None
    tl, cl = struct.unpack_from("<2I", rec, 0x28)
    if tl < 0x24 or 0x38 + cl + tl > len(rec):
        return None
    return skey(rec[0x38 + cl:0x38 + cl + tl], rec[0x38:0x38 + cl])


def _spv_valido(ruta, etapa=None):
    """SPIR-V entero, no solo la cabecera: un .spv truncado justo
    tras los 20 bytes de cabecera contaba como traducido. Se
    recorre el flujo de instrucciones (wordcount/opcode) hasta el
    EOF exacto y se exigen OpMemoryModel y OpEntryPoint, con el
    modelo de ejecución de esta etapa: un vertex en el sitio de
    un pixel (lote cruzado) contaba como par válido y el host lo
    rechazaba al jugar."""
    try:
        # Por descriptor acotado: lstat+open por nombre dejaba
        # sustituir el .spv por un enlace/FIFO entre medias.
        crudo = _leer_bytes_acotado(ruta, 64 << 20)
        if crudo is None:
            return False
        tamano = len(crudo)
        if tamano < 24 or tamano % 4:
            return False
        magia, version, _gen, bound, esquema = \
            struct.unpack_from("<5I", crudo, 0)
        # Bound con techo SPIR-V (ids < 0x400000): un bound
        # astronómico plantado pasaba y el host reservaba por él.
        if magia != 0x07230203 or not 0 < bound <= 0x400000 \
                or esquema != 0 \
                or not 0x00010000 <= version <= 0x000106FF:
            return False
        memoria = entrada = funcion = fin_funcion = False
        entrada_id = None
        funciones = set()
        dentro_funcion = False
        modelos = {"vs": {0}, "hs": {1}, "ds": {2}, "gs": {3},
                   "ps": {4}, "cs": {5}, "ts": {5267, 5364},
                   "ms": {5268, 5365}}
        desplazamiento = 20
        while desplazamiento < tamano:
            instruccion, = struct.unpack_from(
                "<I", crudo, desplazamiento)
            palabras, opcode = instruccion >> 16, instruccion & 0xFFFF
            if not palabras \
                    or desplazamiento + palabras * 4 > tamano:
                return False
            operandos = crudo[desplazamiento + 4:
                              desplazamiento + palabras * 4]
            if opcode in (14, 15):
                valores = struct.unpack(
                    f"<{palabras - 1}I", operandos) \
                    if palabras > 1 else ()
                if opcode == 14:    # OpMemoryModel
                    if len(valores) != 2 or valores[0] > 2 \
                            or valores[1] > 3 or funcion \
                            or memoria:
                        return False
                    memoria = True
                else:               # OpEntryPoint
                    if len(valores) < 3 or funcion or entrada \
                            or not 0 < valores[1] < bound \
                            or (etapa in modelos
                                and valores[0] not in modelos[etapa]):
                        return False
                    if not operandos[8:9] or operandos[8] == 0 \
                            or b"\0" not in operandos[8:]:
                        return False
                    # Nombre con controles e ids de interfaz
                    # fuera de bound: el host los monta tal
                    # cual y un id imposible lo tumba al jugar.
                    fin_nombre = operandos.index(b"\0", 8)
                    nombre_ep = operandos[8:fin_nombre]
                    if _RE_CONTROL_NOMBRE_EP.search(
                            nombre_ep):
                        return False
                    try:
                        nombre_ep.decode("utf-8")
                    except UnicodeDecodeError:
                        return False
                    resto = operandos[((fin_nombre + 4) // 4) * 4:]
                    if len(resto) % 4:
                        return False
                    interfaz = struct.unpack(
                        f"<{len(resto) // 4}I", resto)
                    # Interfaz sin duplicados: el traductor no
                    # los emite y el host monta la lista tal cual.
                    if len(set(interfaz)) != len(interfaz) or any(
                            not 0 < i < bound for i in interfaz):
                        return False
                    entrada = True
                    entrada_id = valores[1]
            elif opcode == 54:    # OpFunction
                if not (memoria and entrada) or dentro_funcion \
                        or palabras != 5:
                    return False
                valores = struct.unpack("<4I", operandos)
                if not all(0 < v < bound
                           for v in (valores[0], valores[1],
                                     valores[3])):
                    return False
                if valores[1] in funciones:
                    return False
                funciones.add(valores[1])
                funcion = dentro_funcion = True
            elif opcode == 56:  # OpFunctionEnd
                if not dentro_funcion or palabras != 1:
                    return False
                fin_funcion = True
                dentro_funcion = False
            desplazamiento += palabras * 4
        return memoria and entrada and funcion and fin_funcion \
            and not dentro_funcion \
            and entrada_id in funciones
    except OSError:
        return False


def _res_valido(ruta, clave=None, etapa=None):
    """La reflexión del traductor con sus campos y de ESTE shader:
    un {} contaba como par válido, y una reflexión de otra clave
    (lote cruzado) dejaba al host con los bindings de otro shader."""
    try:
        datos_ruta = os.lstat(ruta)
        if not stat.S_ISREG(datos_ruta.st_mode) \
                or datos_ruta.st_size > (16 << 20):
            return False
        # JSON estricto: claves duplicadas (Python se queda con la
        # última, el host puede leer la primera) y NaN/Infinity
        # (que json.loads acepta y un lector estricto rechaza)
        # contaban como par válido.
        def sin_duplicadas(pares):
            objeto = {}
            for clave_j, valor in pares:
                if clave_j in objeto:
                    raise ValueError("clave duplicada")
                objeto[clave_j] = valor
            return objeto
        crudo = _leer_bytes_acotado(ruta, 16 << 20)
        if crudo is None:
            return False
        datos = json.loads(
            crudo.decode("utf-8"),
            object_pairs_hook=sin_duplicadas,
            parse_constant=lambda c: (_ for _ in ()).throw(
                ValueError(c)))
    except (OSError, ValueError, RecursionError):
        # JSON anidado 100k veces: RecursionError, no
        # ValueError, y salía como traceback crudo.
        return False
    if not isinstance(datos, dict) \
            or not isinstance(datos.get("key"), str) or not datos["key"] \
            or (clave is not None and datos["key"] != clave) \
            or not isinstance(datos.get("stage"), str) \
            or not datos["stage"] \
            or (etapa is not None and datos["stage"] != etapa):
        return False
    # La forma que escribe el traductor (Program.cs): listas de
    # objetos con binding entero y sus campos; una lista con
    # números/nulos contaba como par y el host moría al leerla.
    # Enteros no negativos: un binding/slot -1 contaba como par
    # válido y el host moría al montar los bindings.
    # Con cota uint32: un binding de 2**40 contaba como par
    # válido y el host lo truncaba a otro binding al montar.
    entero = lambda v: type(v) is int and 0 <= v <= 0xFFFFFFFF
    formas = {
        "cbufs": lambda o: entero(o.get("binding"))
        and entero(o.get("slot")) and entero(o.get("fixed")),
        "sbufs": lambda o: entero(o.get("binding"))
        and entero(o.get("slot")) and entero(o.get("cb_slot"))
        and entero(o.get("cb_offset")) and entero(o.get("flags")),
        "textures": lambda o: entero(o.get("binding"))
        and entero(o.get("type")) and isinstance(o.get("format"), str)
        and entero(o.get("cbuf_slot")) and entero(o.get("handle"))
        and entero(o.get("array"))
        and isinstance(o.get("separate"), bool)
        and entero(o.get("flags")),
        "images": None,
    }
    formas["images"] = formas["textures"]
    for campo, forma in formas.items():
        lista = datos.get(campo)
        # Tope por lista: miles de recursos en el JSON de
        # 16 MiB retenían cada reuse ordenando intervalos.
        if not isinstance(lista, list) or len(lista) > 4096 \
                or not all(isinstance(o, dict) and forma(o)
                           for o in lista):
            return False
    # Todos los recursos van en set 0 con binding distinto (el
    # traductor los reparte en orden, y una textura array ocupa
    # binding..binding+array): dos recursos con el mismo
    # binding contaban como par y el host montaba uno sobre otro.
    # Intervalos ordenados, no un set por binding: miles de
    # texturas array de span 4096 eran millones de inserciones
    # por .res.json (segundos por shader en el reuse).
    intervalos = []
    for campo in formas:
        for o in datos[campo]:
            span = max(o.get("array", 1), 1) \
                if campo in ("textures", "images") else 1
            # binding+span también cabe en uint32: binding en el
            # máximo con array 2 pasaba y el host truncaba el
            # segundo binding a 0, sobre otro recurso.
            if span > 4096 or o["binding"] + span - 1 > 0xFFFFFFFF:
                return False
            intervalos.append((o["binding"], o["binding"] + span))
    intervalos.sort()
    # Sin rebanada (r174-08.10):
    # intervalos[1:] copiaba la lista
    # (hasta 8 192 intervalos) por
    # .res.json comprobado en el reuse.
    # Mismos pares y mismo rechazo.
    for indice in range(len(intervalos) - 1):
        if intervalos[indice + 1][0] < intervalos[indice][1]:
            return False
    if any(not o["format"] or len(o["format"]) > 128
           or not _sin_controles(o["format"])
           for campo in ("textures", "images")
           for o in datos[campo]):
        return False
    return entero(datos.get("geometry_stride")) \
        and isinstance(datos.get("uses_frag_coord"), bool) \
        and entero(datos.get("frag_out_map")) \
        and isinstance(datos.get("notes"), list) \
        and len(datos["notes"]) <= 256 \
        and all(isinstance(n, str) and len(n) <= 4096
                for n in datos["notes"])


MAX_TABLA = 256 << 20
MAX_LINEA_TABLA = 4 << 20


def _lineas_archivo(ruta, *, admitir_gzip=False, estricto=False):
    """Líneas de una tabla grande sin leerla entera: el mapa de
    un kit firmado puede pasar de 16 MiB legítimamente y
    read_text()+splitlines() lo duplicaba en RAM dos veces.
    Con tope total y por línea, leído en trozos: una tabla o
    una línea de gigabytes se comía la RAM antes de rechazarla."""
    # Solo regular sin enlace: open() seguía un mapa/pares enlazado
    # fuera del perfil/trabajo y colgaba en un FIFO plantado.
    try:
        datos_ruta = os.lstat(ruta)
        if not stat.S_ISREG(datos_ruta.st_mode):
            raise Error(f"la tabla {ruta.name} no es un archivo: "
                        "no se usa")
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
    except OSError:
        raise Error(f"la tabla {ruta.name} no se puede leer: "
                    "no se usa") from None
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise Error(f"la tabla {ruta.name} no es un archivo: "
                        "no se usa")
        flujo = f
        if admitir_gzip and f.peek(2).startswith(b"\x1f\x8b"):
            flujo = gzip.GzipFile(fileobj=f, mode="rb")
        try:
            yield from _lineas_flujo(flujo, ruta, estricto)
        except (OSError, EOFError, zlib.error, UnicodeDecodeError):
            raise Error(f"la tabla {ruta.name} está dañada o incompleta: "
                        "no se usa") from None
        finally:
            if flujo is not f:
                flujo.close()


def _lineas_flujo(f, ruta, estricto=False):
    total = 0
    # El resto de línea se acumula por trozos y solo se junta
    # al llegar su salto: concatenar resto+trozo en cada
    # lectura copiaba la línea parcial entera por trozo de
    # 64 KiB (cuadrático con líneas largas: 63 líneas de
    # 4 MiB, 252 MiB desde un gzip de 257 KB, eran 5,9 s en
    # la VM y más en el iPhone, en cada etapa que lee la
    # tabla; r53, gemelo de la clase de r52).
    resto = []
    resto_len = 0
    while trozo := f.read(1 << 16):
        total += len(trozo)
        if total > MAX_TABLA:
            raise Error(f"la tabla {ruta.name} pasa de 256 MB: "
                        "no se usa")
        if b"\n" not in trozo:
            resto.append(trozo)
            resto_len += len(trozo)
            if resto_len > MAX_LINEA_TABLA:
                raise Error(f"la tabla {ruta.name} trae una "
                            "línea imposible: no se usa")
            continue
        partes = trozo.split(b"\n")
        primera = b"".join(resto) + partes[0] if resto \
            else partes[0]
        resto = []
        resto_len = 0
        for linea in [primera, *partes[1:-1]]:
            if len(linea) > MAX_LINEA_TABLA:
                raise Error(f"la tabla {ruta.name} trae una "
                            "línea imposible: no se usa")
            yield linea.decode(
                "utf-8", "strict" if estricto else "replace") + "\n"
        if partes[-1]:
            resto = [partes[-1]]
            resto_len = len(partes[-1])
    if resto_len:
        yield b"".join(resto).decode(
            "utf-8", "strict" if estricto else "replace")


def _claves_ausentes(ruta, conocidas):
    """Claves de _absent.tsv que el mapa conoce, en streaming y
    solo las que casan: el archivo entero a un set era otra
    tabla gigante en RAM."""
    ausentes = set()
    # Por enlace o de un tamaño imposible no vale: se lee como
    # si no hubiera ausentes y el split se rehace / el shader
    # que falta se pide, nunca se salta en silencio.
    try:
        datos = os.lstat(ruta)
    except OSError:
        return ausentes
    if not stat.S_ISREG(datos.st_mode) or datos.st_size > (16 << 20):
        return ausentes
    try:
        lineas = _lineas_archivo(ruta)
        for linea in lineas:
            if len(linea) > 4096:
                continue
            for clave in linea.split():
                if clave in conocidas:
                    ausentes.add(clave)
    except Error:
        return set()
    return ausentes


def _claves_seleccionadas(ctx, pa, conocidas):
    """El conjunto seleccionado del perfil (shader_seen.tsv) con
    sus pixel shaders emparejados, como el paso de shaders del
    teléfono en el original; None sin selección (todo el mapa).
    Sin esto se traducía el mapa entero de un perfil seleccionado
    (horas y cientos de MB que el original no hace)."""
    seleccionadas = pa.selected_keys(ctx.g.dir)
    if seleccionadas is None:
        return None
    if not seleccionadas:
        raise Error("el shader_seen.tsv del perfil no nombra "
                    "ningún shader de su shader_map.tsv")
    pares = {}
    for tabla in ("shader_pairs.tsv", "pso_pairs.tsv"):
        ruta = ctx.game.table_path(ctx.g.dir, tabla)
        # Un lstat por tabla (r175-08.7):
        # is_file+is_symlink+stat (y exists+
        # is_symlink+is_file en la copia del
        # split) eran hasta seis stat por
        # tabla en _claves_seleccionadas y
        # _pares_msl, en cada etapa. El
        # tamaño regular sin enlace y lexists
        # dicen lo mismo.
        tamano_tabla = _tamano_regular_sin_enlace(ruta)
        if not tamano_tabla:
            # Vacía también cae al split: una tabla de pares de
            # 0 bytes en el perfil tapaba la copia del split y
            # los pixel emparejados se perdían en silencio.
            # La copia del split para ambas tablas: solo pso
            # caía a ella y un perfil sin shader_pairs propio
            # (el split lo genera en trabajo/shaders) perdía
            # los pixel emparejados en silencio, con terminar
            # esperando el mismo conjunto recortado. Enlazada
            # también cae, como en _pares_msl: aquí moría en
            # _lineas_archivo sin mirar la copia buena del
            # split que la otra lectora sí usaba.
            ruta = ctx.trabajo / "shaders" / tabla
            tamano_tabla = _tamano_regular_sin_enlace(ruta)
        if tamano_tabla is None and os.path.lexists(ruta):
            raise Error(f"la tabla de pares {tabla} del split "
                        "no es un archivo válido: no se usa")
        if tamano_tabla is None:
            if tabla == "shader_pairs.tsv":
                raise Error("el perfil selecciona shaders "
                            "(shader_seen.tsv) pero no hay "
                            "shader_pairs.tsv ni en el perfil ni "
                            "en el split: no se sabe qué pixel "
                            "shaders emparejar")
            continue
        for linea in _lineas_archivo(ruta):
            # Sin strip ni split entero
            # (r166-08.2): strip copiaba cada
            # línea de la tabla de pares para
            # mirar si era vacía y split()
            # materializaba todos los tokens de
            # una línea de megas para contar
            # dos; el primer carácter no blanco
            # dice si hay algo (isspace, como
            # strip) y con maxsplit 2 el tercer
            # trozo ya dice que sobran, con el
            # mismo rechazo por len.
            if linea.startswith("#") or not any(
                    not ch.isspace() for ch in linea):
                continue
            c = linea.split(None, 2)
            if len(c) != 2 or c[0] == c[1] or not all(
                    _RE_CLAVE16.fullmatch(k) for k in c):
                # Una fila con claves que no son claves se
                # ignoraba al filtrar por el mapa y el pixel
                # emparejado se perdía en silencio.
                raise Error(f"la tabla de pares {tabla} del perfil "
                            "trae una fila que no es un par")
            pares.setdefault(c[0], set()).add(c[1])
    # Una pasada (r188-08.8): las dos
    # comprensiones recorrían las
    # seleccionadas y hasheaban contra
    # conocidas por separado. Mismo
    # conjunto.
    conjunto = set()
    for k in seleccionadas:
        if k in conocidas:
            conjunto.add(k)
        for par in pares.get(k, ()):
            if par in conocidas:
                conjunto.add(par)
    if not conjunto:
        # Selección que no casa con el mapa que se va a hacer:
        # librería de 0 shaders dada por terminada en terminar.
        raise Error("el shader_seen.tsv del perfil no nombra "
                    "ningún shader de su shader_map.tsv")
    return conjunto


def _fila_mapa(linea):
    """Campos c[0..3] de una fila del shader_map
    por índices, y un quinto vacío si hay más de
    cuatro (r166-08.1, r166-08.3): rstrip+split
    copiaban la línea y todos sus campos —el
    quinto en adelante entero con maxsplit 4, y
    sin acotar en terminar— por fila del mapa
    (24,5 MB) para mirar c[0..3] y que haya más
    de cuatro. El contenido del quinto no manda
    en ninguna de las tres lectoras; len() y
    c[0..3] salen iguales que con el split de
    la línea sin el salto final (las líneas de
    _lineas_archivo traen como mucho uno)."""
    fin = len(linea) - 1 if linea.endswith("\n") \
        else len(linea)
    campos = []
    desde = 0
    for _ in range(3):
        corte = linea.find("\t", desde, fin)
        if corte < 0:
            campos.append(linea[desde:fin])
            return campos
        campos.append(linea[desde:corte])
        desde = corte + 1
    corte = linea.find("\t", desde, fin)
    if corte < 0:
        campos.append(linea[desde:fin])
    else:
        campos.append(linea[desde:corte])
        campos.append("")
    return campos


def _etapa_fila_mapa(c):
    """La etapa de una fila del shader_map: la columna stage
    tiene que ser el prefijo del paquete. Sin mirarla, una
    fila ps en un paquete vs_ se traducía como vertex y
    terminar lo daba por bueno con la etapa del paquete."""
    return c[0][:2] if len(c) > 4 and c[2] == c[0][:2] else None


def _sello_extra_shaders(ctx):
    """Tablas del perfil que cambian la traducción y no entran
    en dmsh_chain.inputs (facts manual, optional, seen, captura):
    cambiarlas reutilizaba la librería anterior porque el sello
    game/inputs/chain casaba igual."""
    # Todas las tablas, no una lista: shader_facts/shader_pairs/
    # bf_want/vk_delta… también cambian la traducción o la
    # selección y no entraban en el sello.
    return _huella_tablas_perfil(ctx)[:16]


def _sello_codigo_shaders(ctx):
    """Código que traduce (dmsh_build/abi/facts/chain y sus
    imports) y binario del traductor NativeAOT: el sello
    game/inputs/chain/extra casaba igual tras actualizar la app
    con otro traductor o otro job_for si la cadena no subía de
    versión, y la librería anterior se reutilizaba entera."""
    marca_binario = _marca_binario_app()
    return _digest_codigo_herramientas(
        ctx.herramientas, (marca_binario,))[:16]


# ------------------------------------------------- eslabón SPIR-V -> Metal
# El host Metal (nvn_mtl.m shmap_read/shader_load_z) solo carga de
# <DM_MSL_DIR>/b-<DMSH_CHAIN>/ los <clave>_b.metallib +
# <clave>_b.json cuyo json nombra esa cadena, y valida
# c1_full/cb_extent contra el sello inputs.tsv de esa carpeta. La
# cadena del packer (packer/dmsh_chain.py, la de la librería SPIR-V)
# NO es la del host (engine/apple/gfx/nvn/dmsh_chain.h): con una
# sola, el sello y las tablas nunca casaban. Aquí se deja el
# eslabón exacto en el alcance del packer: carpeta b-<host> sellada
# con el digest de inputs Apple, poda de cadenas viejas, tablas
# hermanas solo si su cabecera casa y conversión SPIR-V -> MSL en
# proceso (_convertir_msl, r23). El fallback .runtime.metal del
# host (nvn_mtl.m) queda fuera de estos archivos.

# Orden y conjunto de INPUT_TABLES de apple-tools/dmsh_chain.py:
# sin pso_pairs.tsv el sello no era el digest Apple y las tablas
# hermanas de un build Mac nunca casaban (r23).
TABLAS_INPUTS_MSL = ("shader_facts.tsv", "shader_map.tsv",
                     "shader_map.tsv.conflicts.tsv",
                     "shader_pairs.tsv", "pso_pairs.tsv",
                     "bf_want.tsv", "geo_mesh.tsv",
                     "geo_pairs.tsv")
# Tablas conocidas del kit, una vez (r165-08.7):
# la unión se reconstruía en cada comprobación de
# completitud.
_TABLAS_CONOCIDAS_KIT = TABLAS_SHADERS_PNK \
    | set(TABLAS_INPUTS_MSL) | {
        "shader_seen.tsv", "patches.tsv",
        "pso_manifest.tsv.gz"}


def _cadena_host(ctx):
    """DMSH_CHAIN del host Metal, de la cabecera que tools.zip
    lleva (engine/apple/gfx/nvn/dmsh_chain.h). Sin ella no se
    inventa la cadena del packer: serían dos librerías distintas
    con el mismo nombre y el host rechazaría todo en silencio."""
    ruta = (ctx.herramientas / "engine" / "apple" / "gfx" / "nvn"
            / "dmsh_chain.h")
    texto = _leer_fuente(ruta)
    m = _RE_DMSH_CHAIN.search(texto)
    if not m:
        raise Error("dmsh_chain.h de las herramientas no trae "
                    "DMSH_CHAIN: packer incompleto")
    return m.group(1)


def _hash_tabla_msl(huella, nombre, ruta):
    """Una tabla del digest Apple: nombre + bytes, o «missing».
    Regular sin enlace y con tope: una tabla enlazada/FIFO del
    perfil colgaba o sellaba contenido de fuera del kit."""
    huella.update(f"game/{nombre}".encode() + b"\0")
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
    except FileNotFoundError:
        huella.update(b"missing\0")
        return
    except OSError:
        raise Error(f"la tabla {nombre} del perfil no es un "
                    "archivo válido: no se sella la librería "
                    "Metal") from None
    total = 0
    # fstat antes de fdopen: fdopen sobre una carpeta muere
    # con IsADirectoryError crudo y la guarda de regular de
    # dentro nunca llegaba (como el desempaquetar_zip de C).
    datos = os.fstat(fd)
    if not stat.S_ISREG(datos.st_mode) \
            or datos.st_size > (256 << 20):
        os.close(fd)
        raise Error(f"la tabla {nombre} del perfil no es un "
                    "archivo válido: no se sella la librería "
                    "Metal")
    with os.fdopen(fd, "rb") as f:
        while trozo := f.read(1 << 20):
            total += len(trozo)
            if total > (256 << 20):
                raise Error(f"la tabla {nombre} del perfil pasa "
                            "de 256 MB: no se sella la librería")
            huella.update(trozo)
    huella.update(b"\0")


def _inputs_msl(ctx):
    """Digest de inputs de la librería Metal, réplica de
    dmsh_chain.inputs de Apple (tablas TABLAS_INPUTS_MSL, filas G
    del manifiesto PSO si las hay, filas nvn_*/shader_* del
    perfil). El de packer/dmsh_chain.py mete otras tablas
    (pso_pairs/dual_want) y saca geo_pairs: sellar con él hacía
    que c1_full/cb_extent de un build Mac nunca casaran."""
    huella = hashlib.sha256()
    for nombre in TABLAS_INPUTS_MSL:
        _hash_tabla_msl(
            huella, nombre,
            ctx.game.table_path(ctx.g.dir, nombre))
    manifiesto = ctx.game.table_path(ctx.g.dir,
                                     "pso_manifest.tsv.gz")
    # lexists una vez (r188-08.7): con el
    # .gz presente se preguntaba dos veces
    # por el mismo manifiesto en cada
    # sellado de inputs.
    hay_manifiesto = os.path.lexists(manifiesto)
    if not hay_manifiesto:
        manifiesto = ctx.game.table_path(ctx.g.dir,
                                         "pso_manifest.tsv")
        hay_manifiesto = os.path.lexists(manifiesto)
    pares_g = set()
    if hay_manifiesto:
        # Presente pero por enlace/no regular no cae al plano
        # en silencio: el original (manifest_path) elige el .gz
        # si existe, y sellar con el plano o sin manifiesto
        # daba un digest que ninguna librería de Mac casa.
        tamano_manifiesto = \
            _tamano_regular_sin_enlace(manifiesto)
        if tamano_manifiesto is None:
            raise Error("el pso_manifest del perfil no es un "
                        "archivo válido: no se sella la librería "
                        "Metal")
        # Acotar durante la descompresión. gzip.decompress seguido
        # de splitlines duplicaba el manifiesto entero en memoria
        # antes de poder comprobar el límite del teléfono.
        if tamano_manifiesto > MAX_TABLA:
            raise Error("el pso_manifest supera el límite de la tabla")
        # UTF-8 estricto y splitlines como table_pairs del
        # original: con replace un manifiesto dañado sellaba
        # un digest inventado, y con solo \n un manifiesto
        # con \r contaba una sola fila G en vez de todas.
        for cruda in _lineas_archivo(manifiesto, admitir_gzip=True,
                                     estricto=True):
            # Sin «G\t» no hay fila G
            # (r166-08.5): splitlines
            # materializaba las sublíneas de
            # cada línea del manifiesto PSO
            # para descartarlas casi todas.
            if "G\t" not in cruda:
                continue
            for linea in cruda.splitlines():
                if not linea.startswith("G\t"):
                    continue
                c = linea.split("\t", 3)
                if len(c) >= 3 and c[1] and c[2]:
                    pares_g.add((c[1][:16], c[2][:16]))
    if pares_g:
        huella.update(b"game/pso_manifest.tsv G\0")
        for v, k in sorted(pares_g):
            huella.update(f"{v}\t{k}\n".encode())
        huella.update(b"\0")
    for clave, valores in getattr(ctx.g, "rows", ()):
        if clave.startswith(("nvn_", "shader_")):
            huella.update(
                f"{clave}\t{chr(9).join(valores)}\n".encode())
    return huella.hexdigest()[:12]


def _dir_msl(ctx, cadena=None):
    return ctx.pack / "msl" / f"b-{cadena or _cadena_host(ctx)}"


def _podar_msl(ctx, vigente):
    """Fuera las librerías Metal de cadenas que no son la vigente
    (carpeta b-<vieja> y su imagen b-<vieja>.img): el host solo
    mira b-<su cadena>, pero una b-<host> de otro juego/perfil en
    un pack reusado se cargaba por clave sin que nadie la
    comparara. gl/ y vk/ (capas GL/Vulkan) no se tocan."""
    carpeta = ctx.pack / "msl"
    if _no_es_carpeta(carpeta):
        _limpiar_dir(carpeta, "la carpeta Metal anterior")
        return
    if not carpeta.is_dir():
        return
    # APFS no distingue mayúsculas: un B-<host>.IMG plantado es el
    # b-<host>.img que el host abriría, y glob("b-*") no lo veía
    # (en Linux sí son archivos distintos y la poda no lo tocaba
    # por nombre exacto, pero el host solo corre en APFS).
    # Sin ordenar (r178-08.10): sorted
    # materializaba y ordenaba todas las
    # cadenas hermanas solo para podar las
    # que no son la vigente; el orden de
    # borrado entre hermanas no manda.
    for vieja in carpeta.iterdir():
        nombre = vieja.name
        # Prefijo por la cabeza (r168-08.6):
        # casefold copiaba cada nombre entero
        # para mirar «b-» (ningún carácter
        # pliega a «b-» de una pieza; b sale
        # de b/B y el guión de sí mismo), y la
        # base plegada solo mandaba junto al
        # nombre exacto vigente, que ya la
        # implica.
        if not nombre[:2].casefold().startswith("b-"):
            continue
        # La .img de la cadena vigente se conserva aquí;
        # _sellar_msl la borra si el sello no coincide.
        if vigente is not None and nombre in (
                f"b-{vigente}", f"b-{vigente}.img"):
            continue
        # También un archivo/FIFO b-<vieja> sin .img: solo se
        # podaban carpeta/enlace/.img y el resto de otra cadena
        # quedaba en el pack para siempre.
        try:
            _limpiar_dir(vieja,
                         "la librería Metal de otra cadena")
        except Error:
            pass


def _sellar_msl(ctx, *, cadena=None, inputs=None):
    """Deja pack/msl/b-<host>/inputs.tsv con el sello que el host
    lee (game + inputs Apple) y poda las demás cadenas. Si la
    carpeta vigente traía un sello de otro juego/inputs, sus
    metallibs son de otro perfil: fuera enteros antes de sellar,
    o el host los cargaba por clave con el sello nuevo encima.
    Sin sello previo se conservan los archivos (librería copiada
    sin sello, como pack_android) y se sella encima.
    Devuelve (cadena, inputs, carpeta)."""
    cadena = cadena or _cadena_host(ctx)
    inputs = inputs or _inputs_msl(ctx)
    _podar_msl(ctx, cadena)
    carpeta = _dir_msl(ctx, cadena)
    if _no_es_carpeta(carpeta):
        _limpiar_dir(carpeta, "la librería Metal anterior")
    sello = carpeta / "inputs.tsv"
    imagen = carpeta.with_suffix(".img")
    # Una .img válida comparte la cadena de la carpeta. La poda
    # anterior la borraba incluso al repetir el mismo build.
    coincide = False
    if _lexists(sello):
        previo = {}
        try:
            for linea in _lineas_registro(sello):
                if not linea or linea.startswith("#"):
                    continue
                clave, sep, valor = linea.partition("\t")
                # Forma exacta del sello que se escribe abajo:
                # con game/inputs repetidos ganaba la última fila
                # y un sello plantado conservaba los metallibs de
                # otro perfil bajo el sello nuevo; una clave ajena
                # o una fila sin tabulador tampoco es este sello.
                if not sep or clave not in ("game", "inputs") \
                        or clave in previo:
                    previo = {"game": None}
                    break
                previo[clave] = valor
        except Error:
            previo = {"game": None}
        coincide = (previo.get("game") == ctx.g.id
                    and previo.get("inputs") == inputs)
        if not coincide:
            _limpiar_dir(carpeta,
                         "la librería Metal de otro perfil")
    # Un lstat (r192-08.3): enlace,
    # exists e is_file eran tres stat.
    # Enlace (también roto) limpia,
    # ausente no, y presente limpia si
    # no coincide o no es regular: el
    # modo del lstat dice lo mismo,
    # porque con enlace ya limpiaba la
    # primera rama sin mirar el destino.
    try:
        _modo_imagen = imagen.lstat().st_mode
    except OSError:
        _modo_imagen = None
    if _modo_imagen is not None and (
            stat.S_ISLNK(_modo_imagen)
            or not coincide
            or not stat.S_ISREG(_modo_imagen)):
        _limpiar_dir(imagen, "la imagen Metal de otro perfil")
    carpeta.mkdir(parents=True, exist_ok=True)
    escribir_lf(sello,
                "# the game and the profile inputs this library "
                "was built from (dm/gfx/tools/dmsh_chain.py "
                f"inputs)\ngame\t{ctx.g.id}\ninputs\t{inputs}\n")
    return cadena, inputs, carpeta



# --- conversión SPIR-V -> MSL en proceso (r23) -------------------
# La mitad Python es la de apple-tools/dmsh_*.py tal cual viaja en
# tools.zip: finish() y sus ayudantes se toman de
# apple-tools/dmsh_build.py por AST (como job_for del packer), sin
# ejecutar su nivel de módulo (corre un build al importarse, pide
# módulos que no viajan y llama a xcrun). Sus dos salidas a
# subproceso se sustituyen en proceso: spirv-cross por la entrada
# nativa pn_spv_msl_main (ABI en PackerBackend.c) y dmsh_xlate por
# dmsh_xlate_main, ambos por ctypes sobre el binario de la app.
# MTL es SourceOutputs del propio dmsh_build: cada .metallib que
# finish() compilaría en un Mac queda como .runtime.metal (MSL en
# fuente) junto a su .json, que es lo que el host puede compilar
# con newLibraryWithSource cuando tenga ese fallback (r22/39).
# Sin hilos ni procesos: un shader cada vez, para que cancelar
# (excepción asíncrona al volver a bytecode) y la presión de
# memoria de CPython+NativeAOT no dependan de un lote gigante.

def _cross_nativo():
    """pn_spv_msl_main enlazado en la app, o None si aún no está.

    ABI exacta (PackerBackend.c la declara débil):
      int pn_spv_msl_main(const char *job_json, const char *out_dir,
                          const char *log_path);
    job_json nombra un JSON (lista) de trabajos
    {"key","spv","output","mode","options"}: mode "msl" convierte
    con CompilerMSL y las options de spirv-cross dadas
    (--msl --msl-version 30200 --msl-argument-buffers
    --msl-texture-buffer-native --msl-pad-fragment-output) y
    "glsl" con CompilerGLSL (--version 450, solo gs_slice).
    Escribe cada output y el log; 0 solo si todos salieron. Sin
    subprocesos ni xcrun, sin callbacks a Python, sin retener
    punteros y llamable repetida desde cualquier hilo (el packer
    serializa): la inicialización de SPIRV-Cross, si la hay, es
    perezosa, idempotente y sin estado TLS entre llamadas."""
    import ctypes
    binario = os.environ.get("PN_BINARIO_APP")
    try:
        lib = ctypes.CDLL(binario) if binario else ctypes.CDLL(None)
        fn = lib.pn_spv_msl_main
    except (OSError, AttributeError):
        return None
    fn.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p]
    fn.restype = ctypes.c_int
    return fn


def _c1_guard_conservador():
    """c1_guard no viaja en apple-tools (solo está en el árbol
    Mac) y dmsh_rewrite lo importa al cargarse: sin él, importar
    las reescrituras en el iPhone moría antes de convertir nada.
    Este sustituto no prueba ningún intervalo: bounded_uniform_
    reads conserva sus tests de cota y compute_loops pone
    contención a todo bucle. Es la opción segura (más lenta),
    nunca una cota inventada."""
    import types
    modulo = types.ModuleType("c1_guard")

    class Definitions(dict):
        def __init__(self, src=""):
            super().__init__()

    class Interval:
        def __init__(self, defs=None):
            pass

        def expression(self, expr):
            return (None, None)

    modulo.Definitions = Definitions
    modulo.Interval = Interval
    return modulo


_MODULOS_APPLE = (
    "dmsh_abi", "dmsh_alpha", "dmsh_ampere", "dmsh_atomic",
    "dmsh_chain", "dmsh_entry", "dmsh_fetch", "dmsh_geometry",
    "dmsh_logic", "dmsh_mesh", "dmsh_meshstage", "dmsh_metalwa",
    "dmsh_pull", "dmsh_pvm", "dmsh_reflect", "dmsh_rewrite",
    "dmsh_side", "dmsh_tess", "dmsh_vin", "dmsh_wide",
    "dmsh_wrap")


def _cerrojo_imports():
    """Cerrojo de proceso para la ventana en que sys.modules/
    sys.path llevan los dmsh_* de apple-tools (import + dmsh_wrap
    durante la conversión): CPython vive entre etapas y el
    runner re-ejecuta pack_ios por runpy, así que el cerrojo no
    puede vivir en un global del módulo — vive en un módulo
    centinela de sys.modules, que dura todo el proceso. Sin
    él, otro hilo que importara un dmsh_* en esa ventana
    recibía la mezcla apple/packer o se quedaba en el import
    lock por módulo de un import a medias. RLock: la misma
    etapa reentra (_convertir_msl lo toma y _modulos_apple
    también)."""
    import threading
    import types
    # No en el dict de threading (r25): la foto de módulos del
    # runner de PackerBackend borra al acabar la etapa todo
    # atributo nuevo de un módulo ya cargado, así que el
    # cerrojo se recreaba en cada etapa y un hilo que
    # sobreviviera a la anterior retenía otro cerrojo. Un
    # módulo centinela sin __file__ sí sobrevive a esa
    # limpieza (solo expulsa .py/.pyc nuevos). setdefault es
    # atómico: con get+set dos hilos en la primera llamada
    # creaban cada uno su RLock y la primera ventana Apple
    # corría con dos cerrojos distintos y sin exclusión.
    centinela = sys.modules.get("_pn_cerrojo_imports")
    if centinela is None:
        nuevo = types.ModuleType("_pn_cerrojo_imports")
        nuevo.cerrojo = threading.RLock()
        centinela = sys.modules.setdefault(
            "_pn_cerrojo_imports", nuevo)
    return centinela.cerrojo


def _modulos_apple(ctx):
    """Importa apple-tools/dmsh_*.py sin pisar los dmsh_* del
    packer que la etapa ya usa (dmsh_chain/abi/facts son otros):
    se apartan de sys.modules, se importa con apple-tools delante
    y se restaura todo al salir, también si cancelar cae en mitad
    de un import. dmsh_facts/dmsh_build de Apple no se importan:
    el primero carga el perfil por una ruta que en tools.zip no
    existe y el segundo corre un build al importarse."""
    import importlib
    carpeta = ctx.herramientas / "apple-tools"
    if not _es_carpeta_sin_enlace(carpeta):
        raise Error("faltan las herramientas Apple dmsh_* en "
                    "tools.zip: packer incompleto")
    with _cerrojo_imports():
        # Apartar también dentro del try: cancelar cayendo en
        # el pop/insert (antes del try en r24) dejaba
        # sys.modules sin los dmsh_* del packer y sys.path con
        # apple-tools delante para la etapa siguiente.
        apartados = {nombre: sys.modules[nombre]
                     for nombre in list(sys.modules)
                     if nombre.startswith("dmsh_")
                     or nombre == "c1_guard"}
        ruta_previa = list(sys.path)
        try:
            for nombre in apartados:
                sys.modules.pop(nombre, None)
            sys.path.insert(0, str(carpeta))
            sys.modules["c1_guard"] = _c1_guard_conservador()
            modulos = {}
            for nombre in _MODULOS_APPLE:
                modulo = importlib.import_module(nombre)
                # Origen verificado: si a apple-tools le falta
                # una pieza, el import caía al dmsh_* del packer
                # (otra cadena) y la conversión mezclaba las dos
                # sin decirlo. Cada módulo tiene que salir de
                # apple-tools o no hay conversión.
                origen = getattr(modulo, "__file__", None)
                if not origen or Path(origen).resolve().parent \
                        != carpeta.resolve():
                    raise Error(
                        f"las herramientas Apple dmsh_* no "
                        f"traen {nombre}.py: packer incompleto")
                modulos[nombre] = modulo
            return modulos
        except (ImportError, SyntaxError, RecursionError) as e:
            raise Error("las herramientas Apple dmsh_* no se pueden "
                        f"importar ({_sanear_motivo(str(e), 160)}): "
                        "packer incompleto") from None
        finally:
            # Restauración a prueba de cancelación: la excepción
            # asíncrona puede caer dentro de este finally y una
            # restauración a medias dejaba los dmsh_* de Apple
            # como si fueran los del packer en la etapa
            # siguiente. Cada paso en su finally: la excepción
            # solo se entrega una vez y el resto se completa.
            try:
                for nombre in list(sys.modules):
                    if nombre.startswith("dmsh_") \
                            or nombre == "c1_guard":
                        del sys.modules[nombre]
            finally:
                try:
                    sys.modules.update(apartados)
                finally:
                    sys.path[:] = ruta_previa


def _pares_msl(ctx):
    """shader_pairs + pso_pairs del perfil (o la copia del split):
    los pixel emparejados a cada vertex, para vs_pad."""
    pares = {}
    for tabla in ("shader_pairs.tsv", "pso_pairs.tsv"):
        ruta = ctx.game.table_path(ctx.g.dir, tabla)
        # Presente pero no usable (enlace/no regular) no es
        # «no hay tabla»: saltarla perdía los pixel
        # emparejados y el vertex salía sin vs_pad fingiendo
        # que el par no existía, mientras _claves_seleccionadas
        # moría con la misma tabla. Ausente o vacía sí vale
        # como sin pares de esa tabla.
        tamano_tabla = _tamano_regular_sin_enlace(ruta)
        inutilizable = tamano_tabla is None \
            and os.path.lexists(ruta)
        if not tamano_tabla:
            ruta = ctx.trabajo / "shaders" / tabla
            tamano_tabla = _tamano_regular_sin_enlace(ruta)
            inutilizable = inutilizable or (
                tamano_tabla is None
                and os.path.lexists(ruta))
        if tamano_tabla is None:
            if inutilizable:
                raise Error(f"la tabla {tabla} no es un archivo "
                            "válido: no se usa")
            continue
        for linea in _lineas_archivo(ruta):
            # Comentario/vacía sin partir (r165-08.8):
            # split materializaba los tokens y lstrip
            # copiaba la línea para descartarla; manda
            # el primer carácter no blanco.
            util = False
            for caracter in linea:
                if caracter.isspace():
                    continue
                util = caracter != "#"
                break
            if not util:
                continue
            # Split acotado (r168-08.2): split()
            # materializaba todos los tokens de
            # una línea de megas para contar dos;
            # con maxsplit 2 el tercer trozo ya
            # dice que sobran, mismo rechazo.
            c = linea.split(None, 2)
            # Fila dañada = error, no salto: saltarla perdía el
            # pixel emparejado y el vertex salía sin vs_pad
            # fingiendo que el par no existía.
            if len(c) != 2 or not all(
                    _RE_CLAVE16.fullmatch(k) for k in c):
                raise Error(f"la tabla {tabla} trae una fila "
                            "dañada: no se usa")
            pares.setdefault(c[0], set()).add(c[1])
    return pares


def _pc_paired(ctx):
    """Columna source del mapa por clave (+ conflictos), como
    pc_of de dmsh_build: va en la reflexión de cada shader."""
    mapa = ctx.game.table_path(ctx.g.dir, "shader_map.tsv")
    pc = {}
    # Un lstat (r173-08.8): is_file() e
    # is_symlink() eran dos stat por
    # tabla (mapa y conflictos) en cada
    # construccion; regular sin enlace
    # es el mismo veredicto por modo.
    if _es_regular_sin_enlace(mapa):
        for linea in _lineas_archivo(mapa):
            # Campos por índices (r165-08.1):
            # rstrip+split copiaban y partían cada
            # fila del mapa (24,5 MB) para mirar
            # c[3]/c[4] y que haya más de cuatro; la
            # quinta celda va hasta el siguiente
            # tabulador o el fin sin saltos.
            cortes = []
            pos = linea.find("\t")
            while pos >= 0 and len(cortes) < 5:
                cortes.append(pos)
                pos = linea.find("\t", pos + 1)
            if len(cortes) < 4:
                continue
            clave = linea[cortes[2] + 1:cortes[3]]
            if not _RE_CLAVE16.fullmatch(clave):
                continue
            if len(cortes) > 4:
                fin = cortes[4]
            else:
                fin = len(linea)
                while fin > cortes[3] + 1 \
                        and linea[fin - 1] == "\n":
                    fin -= 1
            pc.setdefault(clave, linea[cortes[3] + 1:fin])
        conflictos = Path(str(mapa) + ".conflicts.tsv")
        if _es_regular_sin_enlace(conflictos):
            for linea in _lineas_archivo(conflictos):
                # Sin partir lo descartado (r165-08.1):
                # el comentario y el dm_ se miraban
                # tras el split entero de la fila.
                if linea.startswith("#") \
                        or linea.startswith("dm_"):
                    continue
                corte = linea.find("\t")
                if corte < 0:
                    continue
                clave = linea[:corte]
                if clave not in pc:
                    continue
                fin = linea.find("\t", corte + 1)
                if fin < 0:
                    fin = len(linea)
                    while fin > corte + 1 \
                            and linea[fin - 1] == "\n":
                        fin -= 1
                pc[clave] = linea[corte + 1:fin]
    return pc


def _bf_want(ctx):
    ruta = ctx.game.table_path(ctx.g.dir, "bf_want.tsv")
    # Un lstat (r188-08.6), como en
    # _pc_paired: is_file+is_symlink eran
    # dos stat por construcción.
    if not _es_regular_sin_enlace(ruta):
        return set()
    # Un solo strip (r165-08.8): el set comp
    # recortaba cada línea dos veces y lstrip otra
    # para el comentario; el recortado ya dice si
    # empieza por «#».
    quiero = set()
    for linea in _lineas_archivo(ruta):
        recortada = linea.strip()
        if recortada and not recortada.startswith("#"):
            quiero.add(recortada)
    return quiero


def _json_estricto(ruta, maximo=16 << 20):
    try:
        # Descriptor manda: lstat+read_text seguía un enlace
        # puesto entre medias y leía sin tope si crecía.
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as f:
            datos = os.fstat(f.fileno())
            if not stat.S_ISREG(datos.st_mode) \
                    or datos.st_size > maximo:
                return None
            crudo = f.read(maximo + 1)
        if len(crudo) > maximo:
            return None
        def sin_duplicadas(pares):
            objeto = {}
            for clave, valor in pares:
                if clave in objeto:
                    raise ValueError("clave duplicada")
                objeto[clave] = valor
            return objeto
        valor = json.loads(
            crudo.decode("utf-8"),
            object_pairs_hook=sin_duplicadas,
            parse_constant=lambda c: (_ for _ in ()).throw(
                ValueError(c)))
    except (OSError, ValueError, RecursionError):
        return None
    return valor if isinstance(valor, dict) else None


def _runtime_valido(ruta, entrada=None):
    """MSL en fuente entero y regular, con su entry point: un
    .runtime.metal truncado o de otro shader contaba como
    convertido y el host moría al compilarlo en runtime."""
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as f:
            datos = os.fstat(f.fileno())
            if not stat.S_ISREG(datos.st_mode) \
                    or not 0 < datos.st_size <= (64 << 20):
                return False
            # Sin entrada solo manda el
            # namespace en los primeros
            # 4 096 caracteres (r188-08.1):
            # se leía y decodificaba el
            # .runtime.metal entero (hasta
            # 64 MiB) por salida juzgada.
            # 4 096 caracteres son como mucho
            # 16 384 bytes y el literal ASCII
            # que acabe dentro de ellos cabe
            # en 16 416; un truncado al final
            # solo añade reemplazos tras él.
            texto = f.read(
                (64 << 20) + 1
                if entrada is not None
                else 16416).decode(
                "utf-8", "replace")
    except OSError:
        return False
    if len(texto) > (64 << 20):
        return False
    if "using namespace metal;" not in texto[:4096]:
        return False
    if entrada is None:
        return True
    # Identificador MSL corto antes de buscar: una entrada de
    # MiB del JSON construía una regex de MiB en cada reuse.
    if not _RE_ENTRADA_MSL.fullmatch(entrada):
        return False
    patron = _CACHE_RE_ENTRADA.get(entrada)
    if patron is None:
        patron = re.compile(
            rf"\b{re.escape(entrada)}\s*\(")
        if len(_CACHE_RE_ENTRADA) < 256:
            _CACHE_RE_ENTRADA[entrada] = patron
    return patron.search(texto) is not None


def _msl_clave_valida(carpeta, clave, cadena, etapa):
    """La salida MSL de una clave tal como el host la leerá:
    <clave>_b.json de esta cadena/clave/etapa y su
    <clave>_b.runtime.metal (o gs_slice sin librería), más los
    laterales que la reflexión declara."""
    refl = _json_estricto(carpeta / f"{clave}_b.json")
    if refl is None or refl.get("chain") != cadena \
            or refl.get("key") != f"{clave}_b" \
            or refl.get("stage") != etapa:
        return False
    # Tipos laterales también con gs_slice: volver antes
    # dejaba un pull="x" contando como convertido.
    for campo in ("pull", "vin", "bias_depth", "alpha",
                  "logic", "fetch"):
        if campo in refl and not isinstance(refl[campo], dict):
            return False
    for campo in ("entry_u_side", "per_vertex_lib"):
        if campo in refl and not isinstance(refl[campo], bool):
            return False
    # entry_* presente vacío/nulo también manda en el host
    # (entry_z="" sustituye la entrada y no carga): r79.
    for campo in ("entry_z", "entry_layer", "entry_layer_z",
                  "entry_geometry_capture", "entry_discard",
                  "entry_tf", "entry_early", "entry_u",
                  "entry_object"):
        if campo in refl and not (isinstance(refl[campo], str)
                                  and refl[campo]):
            return False
    if "gs_slice" in refl:
        # Presente manda, también vacío/nulo (r78): con get()
        # un gs_slice {} validaba como ausente si había runtime.
        # Tal como lo lee el host: solo gs, dict con loc
        # entero uint32 (un loc astronómico no es una
        # location GLSL y contaba como convertido) y comp
        # xyzw. Un gs_slice plantado en un ps
        # (o un texto) contaba como convertido sin librería
        # y el host, que solo lo honra en stage gs, dibujaba
        # sin shader.
        corte = refl["gs_slice"]
        return etapa == "gs" and isinstance(corte, dict) \
            and type(corte.get("loc")) is int \
            and 0 <= corte["loc"] <= 0xFFFFFFFF \
            and corte.get("comp") in ("x", "y", "z", "w")
    # Ausente ≠ vacío también en la base (r80): el host exige
    # route B y bindings lista ([] vale, ausente muere en
    # nvn_refl_from_json), y lee layer_from/mesh_stage/
    # geometry por ser dict: un {} dejaba comp ausente
    # desreferenciado (layer_from) o kind/vertices a 0
    # (mesh/geometry) sellado como convertido. El productor
    # solo emite estos dicts enteros, y geometry en gs y
    # mesh_stage en ts/ms siempre.
    def geometria_valida(geo):
        return isinstance(geo, dict) and all(
            type(geo.get(c)) is int and 0 < geo[c] <= 0xFFFFFFFF
            for c in ("vertices", "invocations",
                      "index_stride")) \
            and type(geo.get("output")) is int \
            and geo["output"] in (1, 6, 7) \
            and type(geo.get("stride")) is int \
            and 0 <= geo["stride"] <= 0xFFFFFFFF
    def base_valida(r):
        return r.get("route") == "B" \
            and isinstance(r.get("bindings"), list) \
            and len(r["bindings"]) <= 255 \
            and all(isinstance(b, dict) for b in r["bindings"])
    if not base_valida(refl):
        return False
    if "layer_from" in refl or "entry_layer" in refl:
        corte = refl.get("layer_from")
        if etapa != "vs" or not isinstance(corte, dict) \
                or type(corte.get("loc")) is not int \
                or not 0 <= corte["loc"] <= 0xFFFFFFFF \
                or corte.get("comp") not in ("x", "y", "z", "w") \
                or "entry_layer" not in refl \
                or "entry_layer_z" not in refl:
            return False
    if "mesh_stage" in refl or etapa in ("ts", "ms"):
        mesh = refl.get("mesh_stage")
        if not isinstance(mesh, dict) \
                or mesh.get("kind") != etapa \
                or type(mesh.get("threads")) is not int \
                or not 1 <= mesh["threads"] <= 0xFFFF \
                or type(mesh.get("payload")) is not int \
                or not 0 <= mesh["payload"] <= 0xFFFF \
                or not isinstance(mesh.get("task"), bool):
            return False
    if ("geometry" in refl or etapa == "gs") \
            and not geometria_valida(refl.get("geometry")):
        return False
    entrada = refl.get("entry")
    if not isinstance(entrada, str) or not entrada:
        return False
    if not _runtime_valido(carpeta / f"{clave}_b.runtime.metal",
                           entrada):
        return False
    # (Tipos laterales comprobados arriba, antes de gs_slice;
    # bool exacto también en false, como los honra el host.)
    # Presente manda también vacío (r79, gemelo de gs_slice):
    # el host lee pull/alpha/logic por ser dict, no por traer
    # filas; un {} sin su lateral sellaba como convertido.
    laterales = [s for c, s in (("pull", "_bp"), ("vin", "_bv"),
                 ("bias_depth", "_bd"), ("fetch", "_bf"))
                 if isinstance(refl.get(c), dict)]
    if isinstance(refl.get("alpha"), dict) \
            or isinstance(refl.get("logic"), dict) \
            or refl.get("entry_u_side") is True:
        laterales.append("_bx")
    if refl.get("per_vertex_lib") is True:
        laterales.append("_bpv")
    if any(not _runtime_valido(
            carpeta / f"{clave}{sufijo}.runtime.metal")
            for sufijo in laterales):
        return False
    if etapa == "gs":
        # Las cinco variantes de topología y el lector: sin una,
        # el host dibuja esa topología con la librería de otra.
        for sufijo in ("_bg0", "_bg1", "_bg2", "_bg3", "_bg4",
                       "_bgv"):
            lado = _json_estricto(carpeta / f"{clave}{sufijo}.json")
            # Etapa del lateral: _bg* kernel gs, _bgv lector
            # vs; un json de otra etapa con la clave buena
            # contaba como variante y el host lo rechazaba.
            # Y su base como la principal (r80): sin route/
            # bindings/entry o con geometry {} el host muere
            # o dibuja a 0; el lector exige su marca/output.
            if lado is None or lado.get("chain") != cadena \
                    or lado.get("key") != f"{clave}{sufijo}" \
                    or lado.get("stage") != (
                        "vs" if sufijo == "_bgv" else "gs") \
                    or not base_valida(lado) \
                    or not isinstance(lado.get("entry"), str) \
                    or not lado["entry"] \
                    or not _runtime_valido(
                        carpeta / f"{clave}{sufijo}.runtime.metal",
                        lado["entry"]) \
                    or (sufijo == "_bgv" and (
                        lado.get("geometry_reader") is not True
                        or type(lado.get("geometry_output"))
                        is not int
                        or lado["geometry_output"]
                        not in (1, 6, 7))) \
                    or (sufijo != "_bgv" and not geometria_valida(
                        lado.get("geometry"))):
                return False
        # Lean (_bl0/1/3): solo existe si el geometry es
        # passthrough, así que su ausencia vale; un lean a
        # medias (json sin runtime o al revés, corte a mitad de
        # save()) contaba como convertido y el host dibujaba
        # esa topología sin su librería lean.
        for sufijo in ("_bl0", "_bl1", "_bl3"):
            hay_json = (carpeta / f"{clave}{sufijo}.json").exists()
            hay_metal = (carpeta
                         / f"{clave}{sufijo}.runtime.metal").exists()
            if hay_json != hay_metal:
                return False
            if hay_json:
                lado = _json_estricto(
                    carpeta / f"{clave}{sufijo}.json")
                # Lean entero (r80): geometry.lean/capture_reads
                # presentes vacíos no son el lean del productor
                # y el host lo tomaba por presencia.
                geo = lado.get("geometry") \
                    if lado is not None else None
                if lado is None or lado.get("chain") != cadena \
                        or lado.get("key") != f"{clave}{sufijo}" \
                        or lado.get("stage") != "gs" \
                        or not base_valida(lado) \
                        or not isinstance(lado.get("entry"), str) \
                        or not lado["entry"] \
                        or not geometria_valida(geo) \
                        or geo.get("lean") is not True \
                        or not isinstance(
                            geo.get("capture_reads"), list) \
                        or len(geo["capture_reads"]) > 144 \
                        or not all(type(n) is int
                                   and 0 <= n < 144
                                   for n in geo["capture_reads"]) \
                        or not _runtime_valido(
                            carpeta
                            / f"{clave}{sufijo}.runtime.metal",
                            lado["entry"]):
                    return False
    return True



def _tamano_regular_sin_enlace(ruta):
    """Tamaño si es regular sin enlace, None si no, con un
    lstat (r174-08.8): is_file()+is_symlink()+stat() eran
    tres stat por candidato y el modo/tamaño del lstat
    dicen lo mismo sin seguir el enlace."""
    try:
        datos = ruta.lstat()
    except OSError:
        return None
    return datos.st_size if stat.S_ISREG(datos.st_mode) else None


def _es_regular_sin_enlace(ruta):
    """Regular y no enlace con un lstat (r172-08.4):
    is_file()+is_symlink() eran dos stat y el modo del
    lstat dice lo mismo (un enlace a regular no es
    regular al mirar sin seguir)."""
    try:
        return stat.S_ISREG(ruta.lstat().st_mode)
    except OSError:
        return False

def _borrar_salidas_msl(carpeta, claves=None):
    """Fuera salidas MSL: todas (claves=None, sello que no casa)
    o las de claves que el mapa ya no pide. Por casefold: en
    APFS un <CLAVE>_B.JSON es el <clave>_b.json que el host
    abriría, y un glob exacto no lo veía. inputs.tsv y
    sello-msl.tsv no son salidas y se quedan."""
    if not _es_carpeta_sin_enlace(carpeta):
        return
    # Laterales que la reflexión vigente declara, por clave:
    # un _bp/_bl viejo (pull/lean que ya no se declara) se
    # quedaba por ser .json/.runtime.metal de una clave
    # pedida y viajaba en el pack, con el host pudiendo
    # cargar el lean por presencia. Sin reflexión legible
    # solo se queda _b (la clave se reconvierte y finish
    # repone sus laterales).
    permitidos = {}
    def salidas_permitidas(clave):
        # Parejas (sufijo, extensión) exactas que la conversión
        # escribe y _msl_clave_valida exige: _b y los _bg/_bl de
        # gs llevan json+runtime, pero _bp/_bv/_bd/_bx/_bf/_bpv
        # solo runtime. Permitir el sufijo con cualquier
        # extensión dejaba un <clave>_bp.json plantado (que
        # ninguna conversión produce) y la poda previa al
        # sellado de r43 lo firmaba en el digest como legítimo.
        if clave not in permitidos:
            salidas = {("_b", ".json"),
                       ("_b", ".runtime.metal")}
            refl = _json_estricto(carpeta / f"{clave}_b.json")
            if refl is not None:
                for campo, sufijo in (
                        ("pull", "_bp"), ("vin", "_bv"),
                        ("bias_depth", "_bd"), ("fetch", "_bf")):
                    if isinstance(refl.get(campo), dict):
                        salidas.add((sufijo, ".runtime.metal"))
                if isinstance(refl.get("alpha"), dict) \
                        or isinstance(refl.get("logic"), dict) \
                        or refl.get("entry_u_side") is True:
                    salidas.add(("_bx", ".runtime.metal"))
                if refl.get("per_vertex_lib") is True:
                    salidas.add(("_bpv", ".runtime.metal"))
                # Solo si la clave ES gs en el mapa: un ps con
                # reflexión stage=gs conservaba sus _bg/_bl
                # viejos y el host podía cargar el lean.
                etapa_clave = claves.get(clave) \
                    if isinstance(claves, dict) else None
                if etapa_clave == "gs" or (etapa_clave is None
                                           and refl.get("stage")
                                           == "gs"):
                    salidas |= {(sufijo, extension)
                                for sufijo in (
                                    "_bg0", "_bg1", "_bg2",
                                    "_bg3", "_bg4", "_bgv",
                                    "_bl0", "_bl1", "_bl3")
                                for extension in (
                                    ".json", ".runtime.metal")}
            permitidos[clave] = salidas
        return permitidos[clave]
    # En flujo y cabeza plegada (r179-08.2):
    # list(iterdir()) retenía un Path por
    # salida (miles) y casefold copiaba el
    # nombre entero de cada una para que la
    # regex exigiera 16 hex y «_b» en la
    # cabeza; cada carácter pliega a uno o
    # más, así que la cabeza plegada de los
    # 18 primeros decide lo mismo y solo la
    # que casa paga el plegado entero.
    # Misma poda.
    for f in carpeta.iterdir():
        # Nombre y clave una vez y un lstat
        # (r172-08.4): f.name repartia la
        # ruta dos veces, m.group(1) se
        # reconstruia tres e is_file/
        # is_symlink eran dos stat por
        # salida que se queda (miles).
        # Regular sin enlace es el mismo
        # veredicto por modo.
        nombre = f.name
        if not _RE_CLAVE_B_CABEZA.fullmatch(
                nombre[:18].casefold()[:18]):
            continue
        bajo = nombre.casefold()
        m = _RE_CLAVE_B.fullmatch(bajo)
        if not m:
            continue
        extension = ".runtime.metal" \
            if bajo.endswith(".runtime.metal") else ".json" \
            if bajo.endswith(".json") else ""
        clave = m.group(1)
        sufijo = bajo[len(clave):-len(extension)] \
            if extension else ""
        if claves is not None and clave in claves \
                and nombre == bajo and extension \
                and (sufijo, extension) in \
                salidas_permitidas(clave) \
                and _es_regular_sin_enlace(f):
            # Se queda solo la salida de verdad de la clave
            # pedida: .json/.runtime.metal regulares. Un
            # .metallib/.metal plano viejo ganaba a la fuente
            # sellada (el host carga el metallib antes), y un
            # enlace/carpeta/FIFO con el nombre exacto, un
            # .json.tmp-* de atomic_json o una extensión ajena
            # se quedaban y viajaban en el pack si la
            # conversión quedaba pendiente.
            continue
        try:
            _limpiar_dir(f, "la salida Metal anterior")
        except Error:
            pass


def _borrar_clave_msl(carpeta, clave):
    """Salidas de una clave por nombre, sin recorrer la carpeta:
    recorrerla por shader era cuadrático en packs de miles. En
    APFS el nombre exacto también abre/borra su variante de
    mayúsculas, así que no hace falta buscarla."""
    for sufijo in ("_b", "_bp", "_bv", "_bd", "_bx", "_bf",
                   "_bpv", "_bg0", "_bg1", "_bg2", "_bg3",
                   "_bg4", "_bl0", "_bl1", "_bl3", "_bgv"):
        for ext in (".json", ".metal", ".runtime.metal",
                    ".metallib"):
            f = carpeta / f"{clave}{sufijo}{ext}"
            # Un stat (r172-08.5): is_symlink
            # o exists eran dos por nombre
            # (64 por clave); lexists es
            # exactamente esa union.
            if os.path.lexists(f):
                try:
                    _limpiar_dir(f, "la salida Metal anterior")
                except Error:
                    pass


def _retirar_imagen_msl(carpeta):
    """Fuera la b-<host>.img y su variante de caso al sellar:
    retirar solo el nombre exacto dejaba una B-<host>.IMG
    aparecida durante la conversión (en APFS es la imagen que
    el host abre; en un sistema que distingue caso es un
    archivo distinto que viaja al pack) y el digest, que la
    rechaza con None, hacía morir el sellado tras la ventana
    larga en vez de retirarla como al resto de extras."""
    imagen = Path(str(carpeta) + ".img")
    # Hermanas en flujo (r179-08.1), como en
    # el digest: list(iterdir()) retenía un
    # Path por salida (miles) antes de
    # retirar ninguna. Si el paseo falla se
    # intenta la imagen exacta, como cuando
    # list() fallaba. Misma retirada.
    hermanas = None
    try:
        hermanas = carpeta.parent.iterdir()
    except OSError:
        hermanas = [imagen]
    # Plegada y nombre una vez (r172-08.6):
    # imagen.name.casefold() se rehacia por
    # hermana (miles de salidas) y f.name
    # repartia la ruta en cada una; sin
    # prefiltro de largo ni cola, que el
    # plegado de una ligadura alarga el
    # nombre y la igualdad plegada manda.
    # lexists es is_symlink o exists en un stat.
    imagen_baja = imagen.name.casefold()
    try:
        for f in hermanas:
            if f.name.casefold() == imagen_baja \
                    and os.path.lexists(f):
                _limpiar_dir(f, "la imagen Metal anterior")
    except OSError:
        if os.path.lexists(imagen):
            _limpiar_dir(imagen, "la imagen Metal anterior")


def _finish_apple(ctx, modulos, cadena, carpeta, trabajo_msl,
                  pares, pc_of, bf_want, facts, loc, localizar,
                  fn_cross):
    """Namespace con finish()/job_for() de apple-tools/
    dmsh_build.py tomados por AST y sus globales puestos a mano:
    un solo destino (pack/msl/b-<host>), SOURCE_ONLY (MSL en
    fuente, sin xcrun) y spawn_run en proceso. Nada de su nivel
    de módulo se ejecuta: ni el build, ni tool_lock, ni la caché
    de Mac, ni los pools de procesos/hilos."""
    import ast
    import collections
    import mmap
    import subprocess
    import tempfile
    import threading
    import time
    import types
    xl_token = "__pn_dmsh_xlate__"
    cross_token = "__pn_pn_spv_msl__"

    def cola_log(ruta):
        """Cola del log de esta llamada, acotada y sin seguir
        enlaces: read_text() entero de un log desbocado (el
        motivo de SPIRV-Cross puede volcar el shader) retenía
        todo en RAM por shader para quedarse con 2000."""
        try:
            fd = os.open(ruta, os.O_RDONLY
                         | getattr(os, "O_NONBLOCK", 0)
                         | getattr(os, "O_NOFOLLOW", 0))
            with os.fdopen(fd, "rb") as f:
                datos = os.fstat(f.fileno())
                if not stat.S_ISREG(datos.st_mode):
                    return ""
                f.seek(max(0, datos.st_size - 8192))
                return f.read(8192).decode(
                    "utf-8", "replace")[-2000:]
        except OSError:
            return ""

    def retirar(ruta):
        # unlink de una carpeta plantada (la limpieza inicial
        # perdona lo que no puede limpiar) moría con
        # IsADirectoryError crudo dentro de finish(), en vez
        # de un 127 con motivo como el resto de malformados.
        try:
            Path(ruta).unlink(missing_ok=True)
            return True
        except OSError:
            return False

    def spawn_run(argv, capture_output=True, text=True,
                  check=False, **_kw):
        resultado = types.SimpleNamespace(
            returncode=127, stdout="", stderr="")
        # Nada se traga en silencio: un input=/timeout=/cwd=
        # futuro de dmsh_build ignorado convertía sin su
        # entrada o sin su límite fingiendo la forma pedida,
        # y un argv en bytes se volvía "b'...'" con str().
        # argv lista/tupla de texto: una cadena se recorría por
        # letras y un PathLike de bytes pasaba el isinstance y
        # moría después en el join/json con TypeError crudo.
        if _kw or capture_output is not True or text is not True \
                or not isinstance(argv, (list, tuple)) \
                or not argv or not all(
                    isinstance(x, str)
                    or (isinstance(x, os.PathLike)
                        and isinstance(os.fspath(x), str))
                    for x in argv):
            resultado.stderr = (
                "spawn_run en proceso solo acepta argv de "
                "texto con capture_output/text: "
                + ", ".join(sorted(_kw)) if _kw else
                "spawn_run en proceso solo acepta argv de "
                "texto con capture_output/text")
            if check:
                raise subprocess.CalledProcessError(
                    resultado.returncode,
                    list(argv) if isinstance(argv, (list, tuple))
                    else [argv],
                    output="", stderr=resultado.stderr)
            return resultado
        argv = [os.fspath(x) for x in argv]
        if any("\x00" in x for x in argv):
            # Con NUL, fsencode/ctypes truncan en silencio y
            # se convertía otro archivo del nombrado.
            resultado.stderr = "argv con un carácter NUL"
            if check:
                raise subprocess.CalledProcessError(
                    resultado.returncode, argv,
                    output="", stderr=resultado.stderr)
            return resultado
        if argv and argv[0] == xl_token and len(argv) == 3:
            try:
                fn = _traductor()
            except Error as e:
                resultado.returncode = 1
                resultado.stderr = str(e)
            else:
                import ctypes
                log = trabajo_msl / "msl-xlate.log"
                # Log de esta llamada, no acumulado: el motivo de
                # un shader anterior tapaba el de este y el archivo
                # crecía sin tope en packs de miles. Y salida sin
                # la anterior: un traductor que devuelve 0 sin
                # escribir entregaba el .spv del shader anterior
                # como si fuera este (la forma stdout de cross ya
                # retiraba la suya; --output y xl no).
                if not argv[1] or not argv[2] or _clave_ruta(
                        str(Path(argv[1]).resolve())) == _clave_ruta(
                        str(Path(argv[2]).resolve())):
                    resultado.stderr = (
                        "argv de dmsh_xlate con entrada o salida "
                        "vacías, o salida igual a la entrada")
                elif not retirar(log) or not retirar(argv[2]):
                    resultado.stderr = (
                        "no se pudo retirar el log o la salida "
                        "anterior de la conversión")
                else:
                    args = (ctypes.c_char_p * 2)(
                        os.fsencode(argv[1]), os.fsencode(argv[2]))
                    resultado.returncode = fn(
                        2, args, os.fsencode(log))
                    resultado.stderr = cola_log(log)
                    if resultado.returncode == 0 and not (
                            (_tamano_regular_sin_enlace(
                                Path(argv[2])) or 0) > 0):
                        resultado.returncode = 1
                        resultado.stderr = (
                            "el traductor de shaders no escribió "
                            "su salida")
        elif argv and argv[0] == cross_token and len(argv) >= 2:
            # Las tres formas reales de dmsh_build: cross_msl
            # [*XC, spv, --output, msl], geometría [*XC, spv] a
            # stdout y gs_slice [spv, --version, 450] con el spv
            # PRIMERO. Tomar args[-1] como spv convertía el
            # «450» de gs_slice en entrada y todo geometry
            # slice moría contra el motor real. El spv es el
            # único posicional; --msl-version/--version llevan
            # valor y --output nombra la salida.
            spv = salida = None
            opciones = []
            args = argv[1:]
            i = 0
            while i < len(args):
                arg = args[i]
                if arg in ("--output", "--msl-version",
                           "--version") and i + 1 >= len(args):
                    spv = None
                    break
                elif arg == "--output":
                    salida = args[i + 1]
                    i += 2
                elif arg in ("--msl-version", "--version"):
                    opciones += [arg, args[i + 1]]
                    i += 2
                elif arg == "--":
                    # Terminador de la CLI: lo siguiente es el
                    # posicional aunque empiece por guiones.
                    if spv is None and i + 1 < len(args) \
                            and i + 2 == len(args):
                        spv = args[i + 1]
                        i += 2
                    else:
                        spv = None
                        break
                elif arg.startswith("--"):
                    opciones.append(arg)
                    i += 1
                elif arg.startswith("-") and arg != "-":
                    # Opción corta (-o…) no es el .spv: tomarla
                    # como posicional convertía el archivo
                    # equivocado o moría con motivo falso.
                    spv = None
                    break
                elif spv is None:
                    spv = arg
                    i += 1
                else:
                    spv = None
                    break
            if spv is None:
                resultado.stderr = (
                    "argv de spirv-cross sin un único .spv: "
                    + " ".join(argv[:4]))
                if check:
                    raise subprocess.CalledProcessError(
                        resultado.returncode, argv,
                        output="", stderr=resultado.stderr)
                return resultado
            if not spv or salida == "" or (
                    salida is not None and _clave_ruta(
                        str(Path(salida).resolve()))
                    == _clave_ruta(str(Path(spv).resolve()))):
                # Vacío no es una ruta, y salida = entrada (otra
                # grafía/caso en APFS) destruía el .spv al
                # publicar: el nativo solo compara el texto.
                resultado.stderr = (
                    "argv de spirv-cross con .spv o salida "
                    "vacíos, o salida igual a la entrada")
                if check:
                    raise subprocess.CalledProcessError(
                        resultado.returncode, argv,
                        output="", stderr=resultado.stderr)
                return resultado
            destino = salida or str(
                trabajo_msl / "cross-stdout.metal")
            # También con --output (r46): retirar solo la de
            # stdout dejaba que un cross que devuelve 0 sin
            # escribir entregara el MSL del shader anterior
            # como salida de este.
            if not retirar(destino):
                resultado.stderr = (
                    "no se pudo retirar la salida anterior "
                    "de spirv-cross")
                if check:
                    raise subprocess.CalledProcessError(
                        resultado.returncode, argv,
                        output="", stderr=resultado.stderr)
                return resultado
            # Sin la salida anterior (retirada arriba): un cross
            # que devuelve 0 sin escribir no debe entregar el
            # MSL del shader anterior como stdout de este.
            trabajo = [{
                "key": Path(spv).stem, "spv": spv,
                "output": destino,
                "mode": "glsl" if "--version" in opciones
                        else "msl",
                "options": opciones}]
            job_ruta = trabajo_msl / "cross-job.json"
            log = trabajo_msl / "cross.log"
            if not retirar(log) or not retirar(job_ruta):
                resultado.stderr = (
                    "no se pudo retirar el job/log anterior "
                    "de spirv-cross")
                if check:
                    raise subprocess.CalledProcessError(
                        resultado.returncode, argv,
                        output="", stderr=resultado.stderr)
                return resultado
            # ensure_ascii=False: el lector JSON del motor
            # rechaza escapes \uXXXX y una ruta con ñ/acentos
            # (carpeta del jugador) mataba todos los trabajos.
            # Sin seguir enlaces: write_text sobre un
            # cross-job.json enlazado (la limpieza inicial
            # perdona lo que no puede limpiar) escribía el
            # job fuera de la carpeta de trabajo.
            try:
                fd = os.open(job_ruta, os.O_WRONLY | os.O_CREAT
                             | os.O_EXCL
                             | getattr(os, "O_NONBLOCK", 0)
                             | getattr(os, "O_NOFOLLOW", 0), 0o644)
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    f.write(json.dumps(trabajo, ensure_ascii=False))
            except OSError:
                resultado.stderr = (
                    "no se pudo escribir el job de spirv-cross")
                if check:
                    raise subprocess.CalledProcessError(
                        resultado.returncode, argv,
                        output="", stderr=resultado.stderr)
                return resultado
            resultado.returncode = fn_cross(
                os.fsencode(job_ruta),
                os.fsencode(trabajo_msl), os.fsencode(log))
            resultado.stderr = cola_log(log)
            if salida is not None and resultado.returncode == 0 \
                    and not ((_tamano_regular_sin_enlace(
                                Path(destino)) or 0) > 0):
                # 0 sin escribir ya no entrega la salida vieja
                # (retirada arriba), pero tampoco es un éxito:
                # dmsh_build leería un archivo ausente/vacío.
                resultado.returncode = 1
                resultado.stderr = (
                    "la entrada nativa SPIRV-Cross no "
                    "escribió su salida")
            if salida is None and resultado.returncode == 0:
                try:
                    fd = os.open(destino, os.O_RDONLY
                                 | getattr(os, "O_NONBLOCK", 0)
                                 | getattr(os, "O_NOFOLLOW", 0))
                    with os.fdopen(fd, "rb") as f:
                        datos = os.fstat(f.fileno())
                        if not stat.S_ISREG(datos.st_mode) \
                                or datos.st_size > (64 << 20):
                            raise OSError("salida no regular")
                        resultado.stdout = f.read(
                            (64 << 20) + 1).decode(
                                "utf-8", "replace")
                    if len(resultado.stdout) > (64 << 20):
                        raise OSError("salida enorme")
                except OSError:
                    resultado.returncode = 1
                    resultado.stdout = ""
                    resultado.stderr = (
                        "la entrada nativa SPIRV-Cross no "
                        "escribió su salida")
        else:
            resultado.stderr = (
                "sin subprocesos en el packer: "
                + " ".join(argv[:2]))
        if check and resultado.returncode:
            raise subprocess.CalledProcessError(
                resultado.returncode, argv,
                output=resultado.stdout,
                stderr=resultado.stderr)
        return resultado

    def salida_host(label, nombre):
        # partner_inputs/partner_reads piden <ps>_b.metal: aquí el
        # MSL del pixel ya convertido es su .runtime.metal.
        if label != "mac":
            return None
        if nombre.endswith("_b.metal"):
            nombre = nombre[:-len(".metal")] + ".runtime.metal"
        # Solo basename con forma de salida MSL: un ../ o una
        # ruta absoluta leía fuera de la carpeta del host.
        if not _RE_SALIDA_HOST.fullmatch(nombre):
            return None
        return _leer_bytes_acotado(carpeta / nombre, 64 << 20)

    def clone_seguro(src, dst):
        # copyfile seguía enlaces en los dos lados y colgaba
        # en un FIFO: origen acotado por descriptor y destino
        # limpio antes de escribir.
        datos = _leer_bytes_acotado(Path(src), 64 << 20)
        if datos is None:
            raise OSError("clone: el origen no se puede leer")
        _escribir_bytes_seguro(Path(dst), datos)

    def rec_of(clave):
        archivo, rec = localizar(clave)
        if rec is None:
            raise Error(f"el paquete no trae el shader {clave}")
        return archivo, rec

    cadena_mod = modulos["dmsh_chain"]
    ns = {
        "os": os, "re": re, "sys": sys, "json": json,
        "struct": struct, "hashlib": hashlib, "shutil": shutil,
        "subprocess": subprocess, "collections": collections,
        "mmap": mmap, "tempfile": tempfile,
        "threading": threading, "time": time,
        "abi": modulos["dmsh_abi"],
        "c1_guard": _c1_guard_conservador(),
        "dmsh_pch": types.SimpleNamespace(
            spawn_run=spawn_run,
            compile=lambda *a, **k: (_ for _ in ()).throw(
                OSError("sin xcrun en el packer"))),
        "CHAIN": cadena, "SOURCE_ONLY": True,
        "TARGETS": {"mac"}, "IOSOUT": None, "IOS_PULL": False,
        "XLATE": xl_token, "SPIRV_CROSS": cross_token,
        "XC": [*cadena_mod.CROSS_MSL, "--msl-pad-fragment-output"],
        "FACTS": facts, "BF_WANT": bf_want, "PAIRS": pares,
        # Sin RT en esta etapa (las claves rt no entran en
        # claves): owned_output prestado los nombra y un
        # NameError ahí mataría el shader, no la etapa entera.
        "BUILD_RT": False, "RT_KEYS": set(), "INPUTS": "",
        "STAMP_BEFORE": {"mac": ""},
        "loc": loc, "pc_of": pc_of, "w": str(trabajo_msl),
        "output": salida_host, "rec_of": rec_of,
        "stage_dir": lambda label: str(carpeta)
                     if label == "mac" else "",
        "label_dir": lambda label: str(carpeta)
                     if label == "mac" else "",
        "clone": clone_seguro,
    }
    for nombre, modulo in modulos.items():
        ns[nombre] = modulo
    fuente = _leer_fuente(
        ctx.herramientas / "apple-tools" / "dmsh_build.py")
    try:
        arbol = ast.parse(fuente)
    except (SyntaxError, RecursionError, ValueError):
        raise Error("dmsh_build.py no se puede leer: "
                    "packer incompleto") from None
    queridos = {"SG_OPS", "SG_BUILTINS", "TF_SLOT", "RULES",
                "VIN_STATS", "PULL_STATS", "BC_STATS",
                "SIDE_STATS", "BF_STATS", "PV_STATS"}
    for nodo in arbol.body:
        if isinstance(nodo, (ast.FunctionDef, ast.ClassDef)):
            exec(compile(ast.Module(body=[nodo],
                                    type_ignores=[]),
                         "apple-tools/dmsh_build.py", "exec"), ns)
        elif isinstance(nodo, ast.Assign) \
                and len(nodo.targets) == 1 \
                and isinstance(nodo.targets[0], ast.Name) \
                and nodo.targets[0].id in queridos:
            exec(compile(ast.Module(body=[nodo],
                                    type_ignores=[]),
                         "apple-tools/dmsh_build.py", "exec"), ns)
    # Los overrides van despues del exec: las funciones prestadas
    # stage_dir/output/clone/rec_of pisan los de arriba y usan la
    # cache/STAGE_DIR de Mac, que aqui no existen.
    ns["stage_dir"] = lambda label: str(carpeta) \
        if label == "mac" else ""
    ns["label_dir"] = ns["stage_dir"]
    ns["output"] = salida_host
    ns["rec_of"] = rec_of
    ns["clone"] = clone_seguro
    ns["MTL"] = ns["SourceOutputs"]()
    # Las salidas de finish() van a la carpeta del host, no a un
    # stage de Mac: stage_dir ya lo dice; write_refl heredado
    # escribe ahí el .json con chain = cadena del host.
    return ns


def _convertir_msl(ctx, claves, loc, destino_spv, sello_spv,
                   localizar, facts):
    """Etapa SPV -> MSL: de shaders/spv-<cadena packer>/ a
    pack/msl/b-<cadena host>/, en el orden pixel -> vertex (vs_pad
    lee el MSL de sus pixel). Reuse solo con sello-msl que casa
    (juego, inputs Apple, cadena host y sello SPIR-V entero, que
    ya lleva extra/codigo/binario: actualizar la app o las
    reescrituras reconvierte en vez de reusar MSL de otra cadena)
    y salida válida por clave. Sin pn_spv_msl_main no se finge:
    marca pendiente con el motivo y la librería SPIR-V sellada
    sigue valiendo para cuando la entrada exista."""
    import gc
    cadena, inputs, carpeta = _sellar_msl(ctx)
    sello = (f"game\t{ctx.g.id}\ninputs\t{inputs}\n"
             f"chain\t{cadena}\nspv\t"
             f"{hashlib.sha256(sello_spv.encode()).hexdigest()[:16]}\n"
             f"shaders\t{len(claves)}\n")
    sello_ruta = carpeta / "sello-msl.tsv"
    try:
        previo = "\n".join(
            linea for linea in _lineas_registro(sello_ruta)
            if linea) + "\n"
    except Error:
        previo = ""
    salidas_ruta = carpeta / "salidas-msl.tsv"
    if previo != sello:
        # Salidas de otro sello (otro perfil/código/binario): el
        # host las cargaría por clave con el sello nuevo encima.
        _borrar_salidas_msl(carpeta)
        _limpiar_dir(salidas_ruta, "el sello de salidas Metal anterior")
    else:
        _borrar_salidas_msl(
            carpeta, {k: loc[k][0][:2] for k in claves})
    # Sello antes de convertir, como la marca SPIR-V: cancelar a
    # mitad no obliga a reconvertir lo ya hecho al reintentar. La
    # completitud se mira por clave, no por el sello.
    escribir_lf(sello_ruta, sello)
    pendientes = [k for k in claves
                  if not _msl_clave_valida(
                      carpeta, k, cadena, loc[k][0][:2])]
    # Digest de contenido de la conversión completa anterior:
    # la forma por clave no ve un .runtime.metal cortado tras
    # el entry point ni un json sin un lateral, así que con
    # digest que no casa se reconvierte el conjunto entero (no
    # se sabe qué clave es la cortada y sellar el resto a
    # ciegas dejaría la degradada dentro). Sin digest
    # (conversión de antes del sello) manda la forma una vez y
    # abajo se deja sellado; el digest viejo se queda durante
    # la reconversión, así cancelar a mitad no lo sustituye
    # por uno de salidas a medias.
    digest_previo = _leer_digest_salidas(salidas_ruta) \
        if previo == sello else None
    marca = ctx.trabajo / "shaders" / "msl-pendiente.tsv"
    if not pendientes:
        # Forma completa: poda e imagen fuera antes de
        # comparar/sellar. El digest incluye todo lo presente
        # (r42) y ahora también la .img, así que un extra o
        # una imagen aparecidos tras el sello anterior —o
        # durante una conversión anterior— quedaban sellados
        # como legítimos; retirarlos aquí recupera el reuse
        # si las salidas legítimas no cambiaron y no firma
        # nada ajeno. Con pendientes no se toca la imagen:
        # puede ser la única librería hasta que la
        # conversión termine y selle la carpeta.
        _borrar_salidas_msl(
            carpeta, {k: loc[k][0][:2] for k in claves})
        _retirar_imagen_msl(carpeta)
        digest = _digest_salidas_msl(carpeta, claves)
        if digest is None:
            raise Error("las salidas Metal no se pudieron sellar: "
                        "vuelve a construir")
        if digest_previo is None or digest_previo == digest:
            escribir_lf(salidas_ruta, f"salidas\t{digest}\n")
            _limpiar_dir(marca, "la marca Metal pendiente")
            progreso(2 * len(claves), 2 * len(claves),
                     "shaders Metal ya convertidos")
            return len(claves), 0
        # Digest que no casa tras podar: una salida legítima
        # está cortada/cambiada y la forma no lo ve; se
        # reconvierte el conjunto entero.
        pendientes = list(claves)
    fn_cross = _cross_nativo()
    if fn_cross is None:
        escribir_lf(
            marca,
            "motivo\tpn_spv_msl_main no está enlazado en la app\n"
            f"pendientes\t{len(pendientes)}\n"
            f"shaders\t{len(claves)}\n")
        progreso(len(claves) + len(claves)
                 - len(pendientes), 2 * len(claves),
                 "shaders a SPIR-V; falta la entrada nativa "
                 "SPIRV-Cross para el Metal")
        return len(claves) - len(pendientes), len(pendientes)
    trabajo_msl = ctx.trabajo / "shaders" / "msl"
    if _no_es_carpeta(trabajo_msl):
        raise Error("la carpeta de conversión Metal no es una "
                    "carpeta de trabajo: vuelve a construir")
    trabajo_msl.mkdir(parents=True, exist_ok=True)
    # Restos en flujo (r179-08.4): list()
    # retenía un Path por resto de la
    # conversión/traducción anterior antes
    # de borrar el primero. Misma limpieza.
    for resto in trabajo_msl.iterdir():
        try:
            _limpiar_dir(resto, "la conversión Metal anterior")
        except Error:
            pass
    # Cerrojo de imports durante toda la ventana Apple
    # (import + dmsh_wrap en sys.modules mientras finish()
    # convierte): otro hilo Python no debe importar un dmsh_*
    # a mitad del intercambio.
    # with, no acquire/try/release a mano: cancelar entre el
    # acquire y el try (o dentro del finally antes del
    # release) dejaba el cerrojo tomado para siempre y la
    # siguiente conversión moría contra sí misma.
    with _cerrojo_imports():
        modulos = _modulos_apple(ctx)
        # cross_msl importa dmsh_wrap al llamar: se le deja el de
        # apple-tools en sys.modules solo durante la conversión y se
        # restaura al salir, también cancelando.
        wrap_previo = sys.modules.get("dmsh_wrap")
        sys.modules["dmsh_wrap"] = modulos["dmsh_wrap"]
        hechos = len(claves) - len(pendientes)
        fallos = 0
        try:
            ns = _finish_apple(
                ctx, modulos, cadena, carpeta, trabajo_msl,
                _pares_msl(ctx), _pc_paired(ctx), _bf_want(ctx),
                facts, loc, localizar, fn_cross)
            orden = sorted(
                pendientes,
                key=lambda k: 0 if loc[k][0].startswith("ps") else 1)
            for clave in orden:
                etapa = loc[clave][0][:2]
                if fallos and etapa != "ps":
                    # vs_pad lee el MSL de sus pixel: convertir
                    # el vertex con un pixel fallido lo dejaba
                    # «válido» y al reintentar solo se
                    # reconvertía el pixel, reusando un vs_pad
                    # hecho sin él (o con el anterior).
                    continue
                try:
                    archivo, rec = localizar(clave)
                    if rec is None:
                        raise Error("el paquete no trae el shader")
                    for sufijo in (".spv", ".res.json"):
                        origen = destino_spv / f"{clave}{sufijo}"
                        destino = trabajo_msl / f"{clave}{sufijo}"
                        _limpiar_dir(destino,
                                     "el shader Metal anterior")
                        # Acotado por descriptor: copyfile
                        # seguía un enlace y colgaba en un
                        # FIFO sustituido tras la traducción.
                        datos = _leer_bytes_acotado(
                            origen, 64 << 20)
                        if datos is None:
                            raise Error(
                                "el par SPIR-V no se puede leer")
                        _escribir_bytes_seguro(destino, datos)
                    job, c1 = ns["job_for"](
                        clave, archivo, rec, str(trabajo_msl))
                    # Fuera la salida anterior de esta clave antes de
                    # finish(): un .metallib/.runtime.metal viejo con
                    # el .json nuevo es la mezcla que el host carga.
                    _borrar_clave_msl(carpeta, clave)
                    estado, motivo, _refl = ns["finish"](
                        clave, str(trabajo_msl), job, c1)
                    if estado != "ok":
                        raise Error(motivo or estado)
                    if not _msl_clave_valida(carpeta, clave, cadena,
                                             etapa):
                        raise Error("la salida Metal no verifica")
                except KeyboardInterrupt:
                    raise
                except BaseException as e:
                    fallos += 1
                    _borrar_clave_msl(carpeta, clave)
                    escribir_lf(
                        trabajo_msl / f"{clave}.log",
                        _sanear_motivo(
                            f"{type(e).__name__}: {e}", 600) + "\n")
                else:
                    hechos += 1
                    # La copia .metal plana de finish() no viaja: el
                    # host lee .runtime.metal y duplicarla por shader
                    # inflaba el pack sin lector.
                    # Todos, laterales incluidos: _bp/_bv/_bd/
                    # _bx/_bf/_bpv planos viajaban en el pack
                    # duplicando su .runtime.metal sin lector.
                    for sufijo in ("_b", "_bp", "_bv", "_bd",
                                   "_bx", "_bf", "_bpv", "_bg0",
                                   "_bg1", "_bg2", "_bg3", "_bg4",
                                   "_bl0", "_bl1", "_bl3", "_bgv"):
                        f = carpeta / f"{clave}{sufijo}.metal"
                        if _lexists(f):
                            try:
                                _limpiar_dir(f, "la copia MSL plana")
                            except Error:
                                pass
                if (hechos + fallos) % 64 == 0:
                    progreso(len(claves) + hechos,
                             2 * len(claves),
                             "convirtiendo shaders a Metal")
                if (hechos + fallos) % 256 == 0:
                    # Las reescrituras crean cadenas de MB por shader
                    # y los ciclos de excepciones/módulos prestados
                    # retienen memoria entre shaders si el GC de
                    # CPython no pasa en un pack de miles.
                    gc.collect()
        finally:
            # Si cancelar cae aquí, el with de fuera suelta
            # el cerrojo igualmente al salir.
            if wrap_previo is None:
                sys.modules.pop("dmsh_wrap", None)
            else:
                sys.modules["dmsh_wrap"] = wrap_previo
    if fallos:
        # Pendientes de verdad: los vertex saltados por un
        # pixel fallido también quedan sin convertir y la
        # marca contaba solo los fallos directos.
        pendientes_marca = sum(
            1 for k in claves
            if not _msl_clave_valida(carpeta, k, cadena,
                                     loc[k][0][:2]))
        escribir_lf(
            marca,
            "motivo\tshaders que no convirtieron a Metal\n"
            f"pendientes\t{pendientes_marca}\n"
            f"shaders\t{len(claves)}\n")
        raise Error(
            f"{fallos} shader"
            f"{'' if fallos == 1 else 's'} no se "
            f"{'pudo' if fallos == 1 else 'pudieron'} "
            "convertir a Metal; ver shaders/msl/*.log")
    # Sello de contenido solo con el conjunto entero válido:
    # escribirlo con fallos/pendientes sellaría salidas a
    # medias como la conversión buena. Poda e imagen fuera
    # justo antes de sellar, como en el reuse: un extra o
    # una .img aparecidos durante la conversión —la ventana
    # larga— entraban en el digest y quedaban firmados como
    # legítimos, con el host cargando por clave/imagen un
    # shader que ninguna conversión produjo.
    _borrar_salidas_msl(carpeta,
                        {k: loc[k][0][:2] for k in claves})
    _retirar_imagen_msl(carpeta)
    digest = _digest_salidas_msl(carpeta, claves)
    if digest is None:
        raise Error("las salidas Metal no se pudieron sellar: "
                    "vuelve a construir")
    escribir_lf(salidas_ruta, f"salidas\t{digest}\n")
    _limpiar_dir(marca, "la marca Metal pendiente")
    progreso(2 * len(claves), 2 * len(claves),
             "shaders convertidos a Metal")
    return hechos, 0


def _version_cadena(dmsh_chain):
    """Versión de la cadena SPIR-V como componente de ruta
    (spv-<versión>) y fila de sello: una versión con / o ..
    escribía/limpiaba fuera del pack y una con salto
    inyectaba filas en el sello."""
    version = dmsh_chain.version()
    if not isinstance(version, str) or not _RE_VERSION_CADENA.fullmatch(
            version) \
            or ".." in version:
        raise Error("la versión de la cadena de shaders no es "
                    "válida: packer incompleto")
    return version


def _inputs_cadena(dmsh_chain, g):
    """Inputs de la cadena como fila de sello: texto corto sin
    controles, o el sello se partía en filas ajenas."""
    inputs = dmsh_chain.inputs(g)
    if not isinstance(inputs, str) or len(inputs) > 4096 \
            or not _sin_controles(inputs) or "\t" in inputs:
        raise Error("los inputs de la cadena de shaders no "
                    "son válidos: packer incompleto")
    return inputs


def _podar_extras_spv(destino, claves):
    """Fuera de la librería SPIR-V toda salida que no sea el
    par exacto pedido: pares de claves que el mapa ya no
    pide (un .spv de un kit anterior quedaba y el host podía
    cargar por clave un shader con los bindings de otra
    versión), la variante de caso de un par pedido y el
    .metal/.metallib/.json junto al SPIR-V (la carga
    alternativa del motor lee Metal de esta carpeta y la
    conversión iOS nunca lo escribe aquí). Se poda al
    empezar y otra vez justo antes de sellar el digest: el
    digest incluye todo lo presente (r42), así que un extra
    aparecido durante la propia traducción —la ventana
    larga— quedaba sellado como legítimo y terminar lo
    aceptaba; podar antes de sellar lo retira en vez de
    firmarlo."""
    exactos = {f"{k}{s}" for k in claves
               for s in (".spv", ".res.json")}
    # En flujo (r179-08.3): list(iterdir())
    # retenía un Path por salida de la
    # librería (miles) antes de podar la
    # primera. Misma poda.
    for viejo in destino.iterdir():
        # Exacto primero y sufijo por la cola
        # (r168-08.1): casefold copiaba el
        # nombre entero de cada salida —la
        # mayoría, el par exacto pedido— para
        # mirar un sufijo de ≤9; ningún carácter
        # pliega a «.» salvo el propio punto,
        # así que la cola de 9 dice lo mismo.
        # Nombre una vez (r172-08.7): viejo.name
        # repartia la ruta dos veces por salida
        # de la libreria (miles). Misma poda.
        nombre = viejo.name
        if nombre in exactos:
            continue
        if not nombre[-9:].casefold().endswith(
                (".spv", ".res.json", ".metal",
                 ".metallib", ".json")):
            continue
        _limpiar_dir(viejo,
                     "los shaders que ya no pide el perfil")


def etapa_shaders(a):
    ctx = Contexto(a)
    _exigir_entradas_estables(ctx.trabajo)
    pa = ctx.pack_android
    sys.path.insert(0, str(ctx.herramientas / "packer"))
    import dmsh_abi as abi
    import dmsh_ampere
    import dmsh_chain
    import dmsh_facts
    # shaders/ o pkg por enlace: sin-shaders se escribía/borraba
    # fuera y el paquete leído era el de fuera de trabajo.
    # Un lstat (r192-08.1): la forma de
    # tres stat y la ruta remontada en
    # cada comprobación quedaban en las
    # dos etapas de shaders tras
    # r189/r190/r191. _no_es_carpeta
    # dice lo mismo: enlace, archivo o
    # FIFO presente, sí; carpeta o
    # ausente, no.
    if _no_es_carpeta(ctx.trabajo / "shaders"):
        raise Error("la carpeta de shaders no es una carpeta de "
                    "trabajo: vuelve a construir")
    pkg = ctx.trabajo / "shaders" / "pkg"
    if not _es_carpeta_sin_enlace(pkg):
        raise Error("falta el paquete de shaders: la etapa de encontrar no terminó")
    mapa = ctx.game.table_path(ctx.g.dir, "shader_map.tsv")
    # map_keys lee el mapa entero: llamarlo dos veces seguidas
    # (y otra vez al construir loc) era leer decenas de MB de
    # más en cada etapa de shaders.
    hay_mapa = mapa.is_file() and bool(pa.map_keys(mapa))
    if hay_mapa:
        # Hay shaders: una marca sin-shaders de un kit anterior no
        # debe hacer que terminar omita la librería del pack.
        _limpiar_dir(ctx.trabajo / "shaders" / "sin-shaders.tsv",
                     "la marca sin-shaders anterior")
    if not hay_mapa:
        if pa.no_nvn_shaders(ctx.g):
            escribir_lf(ctx.trabajo / "shaders" / "sin-shaders.tsv", "sin_nvn\t1\n")
            # Sin NVN no hay librería Metal que valga: una
            # b-<cadena> de un kit anterior quedaba en el pack y
            # el host la cargaba para un juego que no la pide.
            _podar_msl(ctx, None)
            _limpiar_dir(ctx.trabajo / "shaders"
                         / "msl-pendiente.tsv",
                         "la marca Metal pendiente")
            progreso(1, 1, "este juego no usa shaders NVN")
            return 0
        raise Error("el perfil no trae shader_map.tsv: no se sabe qué shaders hacer")
    # job_for y ayudantes del original, tomados de dmsh_build.py por
    # nombre (el mismo borrow de vk_android_build.py): una sola copia
    # de la lectura de la sección de control.
    import ast
    import collections
    import mmap
    import re
    fuente = _leer_fuente(ctx.herramientas / "packer" / "dmsh_build.py")
    ns = {"os": os, "re": re, "mmap": mmap, "sys": sys, "struct": struct,
          "collections": collections, "abi": abi, "dmsh_ampere": dmsh_ampere,
          "FACTS": dmsh_facts.load(),
          "TEX_BASE": abi.C2_TEX, "IMG_BASE": abi.C2_IMG,
          "IMG_SLOTS": abi.C2_IMG_SLOTS, "SEPTEX_BASE": abi.C2_SEPTEX,
          "SEPTEX_SLOT0": abi.SEPTEX_SLOT0, "SAMP_BASE": abi.C2_SAMP}
    try:
        arbol = ast.parse(fuente)
    except (SyntaxError, RecursionError, ValueError):
        raise Error("dmsh_build.py no se puede leer: "
                    "packer incompleto") from None
    for nodo in arbol.body:
        if isinstance(nodo, ast.FunctionDef):
            exec(compile(ast.Module(body=[nodo], type_ignores=[]),
                         "dmsh_build.py", "exec"), ns)
    # Localizar cada clave del mapa en el paquete. Columnas del mapa:
    # package, index, stage, key, source. La etapa sale del nombre
    # del paquete (vs_…/ps_….bin, como vk_android_build STAGE_OF y
    # job_for name[:2]); antes se pasaba c[4] (la ruta fuente) y todo
    # job nacía con etapa «/g»/«ro»…: ningún shader traducía bien.
    loc = {}
    for linea in _lineas_archivo(mapa):
        # Campos por índices (r165-08.2): rstrip+split
        # partían cada fila del mapa (24,5 MB),
        # c[0].lower() bajaba el nombre entero dos
        # veces e int(c[1]) se convertía dos veces.
        # Solo mandan c[0..3] y si hay más de cuatro
        # campos; la cola de cuatro dice el .bin.
        cortes = []
        pos = linea.find("\t")
        while pos >= 0 and len(cortes) < 4:
            cortes.append(pos)
            pos = linea.find("\t", pos + 1)
        c0 = linea[:cortes[0]] if cortes \
            else linea.rstrip("\n")
        es_bin = c0[-4:].lower() == ".bin"
        if es_bin and len(cortes) < 4:
            raise Error("el shader_map.tsv del perfil trae una fila "
                        f"incompleta ({c0!r}): no se omite un shader "
                        "en silencio")
        # .BIN en mayúsculas también es fila de paquete: se
        # ignoraba y el shader salía del pack en silencio; la
        # validación de abajo la rechaza con motivo.
        if len(cortes) == 4 and es_bin:
            c1 = linea[cortes[0] + 1:cortes[1]]
            c2 = linea[cortes[1] + 1:cortes[2]]
            c3 = linea[cortes[2] + 1:cortes[3]]
            # La clave es un nombre de archivo de salida y el
            # paquete una ruta de entrada: una clave con ../ o un
            # paquete fuera de pkg/ escribía/leía fuera del pack.
            if not _RE_CLAVE16.fullmatch(c3) \
                    or not _RE_BIN_MAPA.fullmatch(c0) \
                    or ".." in c0 \
                    or not _RE_DECIMAL10.fullmatch(c1) \
                    or _etapa_fila_mapa(
                        (c0, c1, c2, c3, None)) is None:
                raise Error("el shader_map.tsv del perfil trae una fila "
                            f"que no se puede usar ({c0!r} #{c1!r} "
                            f"{c3!r}): no se traduce a ciegas")
            indice = int(c1)
            # Sitio una vez (r173-08.9): la
            # tupla se construia dos veces
            # por fila del mapa (24,5 MB) y
            # loc[c3] se buscaba dos veces.
            # Mismo rechazo y mismo sitio.
            sitio = (c0, indice)
            anterior = loc.get(c3)
            if anterior is not None and anterior != sitio:
                raise Error(f"el shader_map.tsv repite la clave {c3} "
                            "en dos sitios: no se sabe cuál vale")
            loc[c3] = sitio
    # Sin set(loc) (r193-08.1): conocidas
    # solo se juzga por membresía en
    # _claves_ausentes/_claves_seleccionadas
    # y el dict ya la da; montar el
    # conjunto hasheaba las claves del
    # mapa entero (24,5 MB) dos veces
    # en la etapa. Mismos ausentes y
    # seleccionadas.
    ausentes = _claves_ausentes(pkg / "_absent.tsv", loc)
    if ausentes:
        # Solo pueden faltar los que el perfil permite que falten
        # en esta versión: un _absent.tsv viejo/plantado saltaba
        # shaders obligatorios y la librería se daba por terminada.
        permitidos = pa.may_lack(ctx.g, ctx.ver,
                                 pa.other_version_keys(ctx.g, ctx.ver))
        if duros := sorted(ausentes - permitidos):
            raise Error(f"el paquete marca ausentes {_numero_es(len(duros))} "
                        "shaders que esta versión sí trae (primero "
                        f"{duros[0]}): vuelve a construir")
    cadena_packer = _version_cadena(dmsh_chain)
    inputs_packer = _inputs_cadena(dmsh_chain, ctx.g)
    destino = ctx.pack / "shaders" / f"spv-{cadena_packer}"
    # pack/shaders o el destino por enlace: el sello y los pares
    # se escribían/borraban fuera del pack.
    # Un lstat por ruta (r192-08.2):
    # pack/shaders pagaba tres stat y
    # se remontaba en cada uno.
    # _no_es_carpeta cubre enlace y
    # presente-no-carpeta, como la
    # forma anterior; destino sigue
    # por is_symlink, como antes.
    if _no_es_carpeta(ctx.pack / "shaders") \
            or destino.is_symlink():
        raise Error("la carpeta de shaders del pack no es una "
                    "carpeta del pack: vuelve a construir")
    destino.mkdir(parents=True, exist_ok=True)
    # Reuse de .spv solo con los mismos inputs de cadena/perfil: si
    # el kit o la cadena cambiaron, lo traducido antes no vale.
    sello = (f"game\t{ctx.g.id}\ninputs\t{inputs_packer}\n"
             f"chain\t{cadena_packer}\n"
             f"extra\t{_sello_extra_shaders(ctx)}\n"
             f"codigo\t{_sello_codigo_shaders(ctx)}\n")
    sello_ruta = destino / "inputs.tsv"
    marca_ruta = destino / "sello.tsv"
    previo = None
    for candidata in (marca_ruta, sello_ruta):
        # (5 líneas: con codigo; un sello viejo de 4 no casa y
        # la librería se retraduce una vez)
        # Sin tope ni regular: un sello FIFO colgaba la etapa y
        # uno de gigabytes se leía entero en RAM. Si no vale,
        # no hay reuse (se limpia y se retraduce).
        try:
            previo = "\n".join(
                _lineas_registro(candidata)[:5]) + "\n"
            break
        except Error:
            continue
    if previo != sello:
        # Sin sello tampoco vale el reuse: un lote cancelado tras
        # mover .spv pero antes de escribir inputs.tsv dejaba
        # shaders de otro perfil/cadena contando como traducidos.
        # La carga alternativa del motor también lee las fuentes
        # y reflexiones Metal junto al SPIR-V de esta versión.
        # Una clave puede repetirse con otros bindings en otro perfil.
        for viejo in destino.iterdir():
            # Sin caso: un .SPV/.JSON/.METAL viejo en APFS se
            # abre por el nombre en minúsculas y sobrevivía.
            # Sufijo por la cola (r168-08.1),
            # como en _podar_extras_spv.
            if viejo.name[-6:].casefold().endswith(
                    (".spv", ".json", ".metal")):
                _limpiar_dir(viejo, "los shaders de la cadena anterior")
    # Sello antes de traducir: cancelar el primer build ya no borra
    # todo lo traducido en el siguiente (inputs.tsv sigue siendo la
    # marca de librería terminada que terminar exige).
    escribir_lf(marca_ruta, sello)
    # Locate por hash (vk_android_build.locate): el índice del mapa
    # es del split que hizo el perfil; otro split numera distinto y
    # leer por índice daría el código de otro shader. Se verifica
    # cada registro contra su clave con skey de shader_split.py y,
    # si no está donde el mapa dice, se busca en su etapa.
    skey = _skey(ctx)
    paquetes = {}
    def registro(archivo, indice):
        if archivo not in paquetes:
            ruta = pkg / archivo
            if not _es_regular_sin_enlace(ruta):
                return None
            try:
                fd, offsets = ns["record_index"](str(ruta))
                if not isinstance(offsets, (list, tuple)) \
                        or not offsets or not all(
                            type(o) is int and o >= 0
                            for o in offsets):
                    os.close(fd)
                    return None
            except Exception:
                # Paquete dañado: record_index moría con
                # traceback crudo (y fd abierto) en vez de
                # «el paquete no trae el shader» con motivo.
                return None
            paquetes[archivo] = (fd, offsets, ruta)
        fd, offsets, ruta = paquetes[archivo]
        if not 0 <= indice < len(offsets) - 1:
            return None
        if offsets[indice + 1] - offsets[indice] > (64 << 20) \
                or offsets[indice + 1] < offsets[indice]:
            return None   # un registro así no es un shader: no a RAM
        try:
            return os.pread(fd, offsets[indice + 1]
                            - offsets[indice], offsets[indice])
        except OSError:
            return None
    indice_claves = None
    def localizar(clave):
        nonlocal indice_claves
        archivo, indice = loc[clave]
        rec = registro(archivo, indice)
        if rec is not None and _clave_registro(rec, skey) == clave:
            return archivo, rec
        if indice_claves is None:
            indice_claves = {}
            # Orden por nombre, un lstat y nombre
            # una vez (r172-08.9): sorted comparaba
            # Path, is_symlink/is_file eran dos
            # stat por .bin del paquete (miles) y
            # f.name repartia la ruta hasta seis
            # veces por registro indexado. En la
            # misma carpeta el orden por nombre es
            # el de Path y regular sin enlace es
            # el mismo veredicto por modo.
            for f in sorted(pkg.glob("*.bin"),
                            key=lambda ruta: ruta.name):
                if not _es_regular_sin_enlace(f):
                    continue
                nombre = f.name
                if nombre in paquetes:
                    fd, offsets, _ruta = paquetes[nombre]
                else:
                    try:
                        fd, offsets = ns["record_index"](str(f))
                        if not isinstance(offsets, (list, tuple)) \
                                or not offsets or not all(
                                    type(o) is int and o >= 0
                                    for o in offsets):
                            os.close(fd)
                            continue
                    except Exception:
                        continue
                    paquetes[nombre] = (fd, offsets, f)
                for j in range(len(offsets) - 1):
                    if offsets[j + 1] - offsets[j] > (64 << 20) \
                            or offsets[j + 1] < offsets[j]:
                        continue
                    try:
                        r = os.pread(fd, offsets[j + 1]
                                     - offsets[j], offsets[j])
                    except OSError:
                        continue
                    k = _clave_registro(r, skey)
                    if k:
                        # Solo el sitio, no los bytes: retener cada
                        # registro del paquete entero en RAM mataba
                        # el proceso en juegos con muchos shaders.
                        indice_claves.setdefault((nombre[:2], k),
                                                 (nombre, j))
        sitio = indice_claves.get((archivo[:2], clave))
        if sitio is None:
            return archivo, None
        return sitio[0], registro(sitio[0], sitio[1])
    trabajo = ctx.trabajo / "shaders" / "xlate"
    if _no_es_carpeta(trabajo):
        raise Error("la carpeta de traducción no es una carpeta "
                    "de trabajo: vuelve a construir")
    trabajo.mkdir(parents=True, exist_ok=True)
    fn = None        # perezoso: todo reuse no necesita NativeAOT
    seleccionadas = _claves_seleccionadas(ctx, pa, loc)
    claves = [k for k in loc if k not in ausentes
              and (seleccionadas is None or k in seleccionadas)]
    _podar_extras_spv(destino, claves)
    # Digest de contenido de los pares de la librería completa
    # anterior (fila pares de inputs.tsv, solo si ese inputs es
    # de este sello): la forma por par no ve un .spv cortado en
    # frontera de instrucción ni un .res.json sin un recurso,
    # y reusarlos convertía a Metal el shader degradado. Si no
    # casa, fuera los pares pedidos y se retraduce el conjunto
    # (no se sabe cuál es el cortado). Sin fila (librería de
    # antes del sello) manda la forma una vez y abajo se deja
    # sellada; inputs.tsv solo se escribe al completar, así
    # cancelar a mitad no pierde el reuse de lo traducido.
    if previo == sello:
        pares_previo = None
        try:
            filas_inputs = [linea for linea in
                            _lineas_registro(sello_ruta) if linea]
        except Error:
            filas_inputs = []
        if "\n".join(filas_inputs[:5]) + "\n" == sello:
            for linea in filas_inputs[5:]:
                clave_f, sep, valor = linea.partition("\t")
                if sep and clave_f == "pares":
                    pares_previo = valor if pares_previo is None \
                        else ""
        if pares_previo is not None and pares_previo != \
                _digest_pares_spv(destino, claves):
            for k in claves:
                for sufijo in (".spv", ".res.json"):
                    _limpiar_dir(destino / f"{k}{sufijo}",
                                 "los pares SPIR-V que no casan "
                                 "con su sello")
    # xlate es scratch: logs/.spv/.res de claves de kits
    # anteriores se acumulaban para siempre (un log por lote).
    # Se poda al empezar a traducir, no al terminar: el log
    # del fallo anterior sigue ahí hasta este momento.
    for resto in trabajo.iterdir():
        try:
            _limpiar_dir(resto, "la traducción anterior")
        except Error:
            pass
    hechos = fallos = 0
    lote = []
    try:
        for clave in claves:
            spv = destino / f"{clave}.spv"
            res = destino / f"{clave}.res.json"
            if _spv_valido(spv, loc[clave][0][:2]) and _res_valido(
                    res, clave, loc[clave][0][:2]):
                hechos += 1
                if hechos % 256 == 0:
                    # Primera mitad de la etapa
                    # (r239-08.2): SPIR-V llegaba al
                    # 100 % y Metal, segunda mitad,
                    # hacía retroceder el % total.
                    progreso(hechos, 2 * len(claves),
                             "comprobando los shaders ya traducidos")
                continue
            archivo, rec = localizar(clave)
            if rec is None:
                raise Error(f"el paquete no trae el shader {clave} "
                            f"(el mapa lo pone en {loc[clave][0]}#{loc[clave][1]}): "
                            "otro split u otra versión")
            job, _c1 = ns["job_for"](clave, archivo, rec, str(trabajo))
            lote.append(job)
            if fn is None:
                fn = _traductor()
            if len(lote) >= 64:
                fallos_lote = _traducir_lote(
                    fn, lote, trabajo, destino)
                fallos += fallos_lote
                # Solo los traducidos (r228-08.5):
                # contar el lote entero enseñaba el
                # 100 % antes de morir por los fallos.
                hechos += len(lote) - fallos_lote
                lote = []
                progreso(hechos, 2 * len(claves),
                         "traduciendo shaders a SPIR-V")
        if lote:
            if fn is None:
                fn = _traductor()
            fallos_lote = _traducir_lote(
                fn, lote, trabajo, destino)
            fallos += fallos_lote
            hechos += len(lote) - fallos_lote  # r228-08.5
    finally:
        # CPython vive entre etapas y builds: un error o un
        # cancelar dejaba un FD por paquete abierto para siempre
        # hasta agotar el límite del proceso.
        for fd, _offsets, _ruta in paquetes.values():
            try:
                os.close(fd)
            except OSError:
                pass
        paquetes.clear()
    if fallos:
        progreso(hechos, 2 * len(claves),
                 "shaders traducidos a SPIR-V")
        raise Error(
            f"{fallos} shader"
            f"{'' if fallos == 1 else 's'} no se "
            f"{'pudo' if fallos == 1 else 'pudieron'} "
            "traducir; ver shaders/xlate/*.log")
    progreso(len(claves), 2 * len(claves),
             "shaders traducidos a SPIR-V")
    # Poda otra vez antes de sellar: un extra aparecido
    # durante la traducción entraba en el digest y quedaba
    # firmado como legítimo (ver _podar_extras_spv).
    _podar_extras_spv(destino, claves)
    digest_pares = _digest_pares_spv(destino, claves)
    if digest_pares is None:
        raise Error("los pares SPIR-V no se pudieron sellar: "
                    "vuelve a construir")
    escribir_lf(destino / "inputs.tsv",
                f"game\t{ctx.g.id}\ninputs\t{inputs_packer}\n"
                f"chain\t{cadena_packer}\n"
                f"extra\t{_sello_extra_shaders(ctx)}\n"
                f"codigo\t{_sello_codigo_shaders(ctx)}\n"
                f"shaders\t{len(claves)}\n"
                f"pares\t{digest_pares}\n")
    # Conversión a Metal: de la librería SPIR-V sellada a
    # pack/msl/b-<cadena host>/ (la carpeta que DM_MSL_DIR +
    # b-<DMSH_CHAIN> nombran al jugar), con las reescrituras
    # dmsh_* de apple-tools en proceso. Sin la entrada nativa
    # SPIRV-Cross deja marca pendiente y no finge la librería.
    _convertir_msl(ctx, claves, loc, destino, sello, localizar,
                   ns["FACTS"])
    return 0


def _traducir_lote(fn, lote, trabajo, destino):
    import ctypes
    # Forma de cada job antes de escribirlo: un job sin
    # key/stage moría con KeyError crudo perdiendo la cuenta
    # del lote, y una clave con ../ escribía fuera de trabajo.
    if not lote or not all(
            isinstance(job, dict)
            and isinstance(job.get("key"), str)
            and _RE_CLAVE16.fullmatch(job["key"])
            and job.get("stage") in (
                "vs", "ps", "cs", "gs", "ds", "hs", "ts", "ms")
            for job in lote):
        return len(lote)
    if len({job["key"] for job in lote}) != len(lote):
        # Duplicada: el segundo contaba como fallo tras mover
        # el par del primero, o pisaba su salida.
        return len(lote)
    job_ruta = trabajo / "job.json"
    # job.json por enlace/FIFO: write_text escribía fuera o
    # colgaba; escribir_lf pone el parcial seguro y reemplaza.
    try:
        texto_lote = json.dumps(lote)
    except (TypeError, ValueError, RecursionError):
        return len(lote)
    escribir_lf(job_ruta, texto_lote)
    # Sin restos de lotes anteriores: un .spv viejo contaba como
    # traducido aunque este lote fallara para esa clave. Log por
    # lote: el traductor lo trunca y solo quedaba el último.
    # Una carpeta con ese nombre hacía morir unlink con traceback.
    for job in lote:
        _limpiar_dir(trabajo / f"{job['key']}.spv",
                     "el shader del lote anterior")
        _limpiar_dir(trabajo / f"{job['key']}.res.json",
                     "la reflexión del lote anterior")
    log = trabajo / f"xlate-{lote[0]['key']}.log"
    _limpiar_dir(log, "el log del lote anterior")
    argv = (ctypes.c_char_p * 2)(os.fsencode(job_ruta),
                                 os.fsencode(trabajo))
    rc = fn(2, argv, os.fsencode(log))
    fallos = 0
    for job in lote:
        # Sin repetir la regex de la clave
        # (r181-08.7): la guarda del principio
        # ya validó forma y duplicados de
        # todo el lote y nada lo muta entre
        # medias. Mismos fallos contados.
        clave = job["key"]
        spv = trabajo / f"{clave}.spv"
        res = trabajo / f"{clave}.res.json"
        if _spv_valido(spv, job.get("stage")) and _res_valido(res, clave, job.get("stage")):
            # El par se pone entero o no se pone: borrar el destino y
            # mover res antes que spv deja, si se corta entre medias,
            # un par incompleto que se retraduce, no spv nuevo con
            # la reflexión del anterior contando como reuse. Un
            # fallo al mover (disco lleno) es un fallo del lote con
            # su log, no un traceback que pierde la cuenta.
            # Destinos una vez (r173-08.4):
            # spv.name/res.name repartian la
            # ruta y destino/... se
            # reconstruia seis veces por job
            # del lote (miles de shaders);
            # el nombre ya se sabe de la
            # clave. Mismos destinos.
            destino_spv = destino / f"{clave}.spv"
            destino_res = destino / f"{clave}.res.json"
            try:
                _limpiar_dir(destino_spv, "el shader anterior")
                _limpiar_dir(destino_res, "la reflexión anterior")
                os.replace(res, destino_res)
                os.replace(spv, destino_spv)
            except (Error, OSError):
                fallos += 1
                for parcial in (destino_spv,
                                destino_res):
                    try:
                        _limpiar_dir(parcial, "el par a medias")
                    except Error:
                        pass
        else:
            fallos += 1
    if rc != 0 and not fallos:
        fallos = len(lote)
    return fallos


# -------------------------------------------------------------- terminar

# profile_rt.c: el host exige tamaño exacto de dm_game_profile_t,
# magia y schema de schema_stamp.h; un profile.bin truncado o de
# otro juego pasaba con solo mirar 4 bytes de magia y el pack
# «listo» moría al jugar. Si el candidato no casa, se genera.
PROFILE_BIN_TAMANO = 8872       # DM_PROFILE_LAYOUT_SIZE
PROFILE_BIN_SCHEMA = 2564921149  # DM_PROFILE_SCHEMA_VERSION


def _profile_bin_valido(ruta, title):
    # Por descriptor y tamaño exacto: stat+open seguía un
    # enlace sustituido entre medias.
    crudo = _leer_bytes_acotado(ruta, PROFILE_BIN_TAMANO)
    if crudo is None or len(crudo) != PROFILE_BIN_TAMANO:
        return False
    cabecera = crudo[:368]
    if len(cabecera) != 368 or cabecera[:4] != b"RPNP":
        return False
    schema, = struct.unpack_from("<I", cabecera, 4)
    programa, = struct.unpack_from("<Q", cabecera, 360)
    return schema == PROFILE_BIN_SCHEMA \
        and programa == int(title, 16)


def _programs_valido(ruta):
    """Formato programs que el arranque acepta (r89):
    PNTPGRP3 cabecera 16 + registros de 144 (cabecera
    sola vale, como en ArranqueHost) o legacy múltiplo
    de 64 sin magic. Sin mirarlo, un programs de 1 byte
    del kit tapaba el bueno de la app en completar_play
    y en _terminar_kit y el pack salía sin programas."""
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(fd, "rb") as f:
            datos = os.fstat(f.fileno())
            if not stat.S_ISREG(datos.st_mode) \
                    or not 0 < datos.st_size <= MAX_HELD:
                return False
            cab = f.read(16)
            tamano = datos.st_size
    except OSError:
        return False
    if cab[:8] == b"PNTPGRP3":
        return tamano >= 16 and len(cab) == 16 \
            and int.from_bytes(cab[8:16], "little") == 144 \
            and (tamano - 16) % 144 == 0
    return tamano % 64 == 0


def _codigo_kit(ctx):
    """codeKey de Kits.java sobre el perfil ya puesto: filas
    build/fps_decouple/variant/variant_romfs de game.tsv con las
    celdas recortadas, más el SHA de patches.tsv o «none». Sin
    la fila code en el registro, un kit nuevo que solo cambia
    esas filas no se distingue del construido."""
    juego = ctx.g.dir / "game.tsv"
    # Acotado por descriptor: read_text()/read_bytes() sin
    # tope de un game/patches plantado de gigabytes se lo
    # comía en RAM en cada terminar.
    crudo_juego = _leer_bytes_acotado(juego, MAX_HELD)
    if crudo_juego is None:
        return ""
    # Sin decodificar ni partir si ninguna clave
    # está (r165-08.3): decode+split copiaban el
    # game.tsv entero (16 MiB) y cada línea se
    # partía en celdas recortadas para mirar solo
    # la primera. Sin los bytes de ninguna clave
    # («variant» cubre variant_romfs) no hay fila
    # que clavear; el UTF-8 roto sigue dando «»
    # (sin claves y no ASCII se valida igual, que
    # un ASCII siempre es UTF-8 válido) y con
    # claves manda la decodificación de siempre,
    # con la primera celda decidiendo antes de
    # partir el resto.
    claveadas = []
    if not _RE_CLAVES_CODIGO_KIT.search(crudo_juego):
        if not crudo_juego.isascii():
            try:
                crudo_juego.decode("utf-8")
            except UnicodeDecodeError:
                return ""
    else:
        try:
            texto = crudo_juego.decode("utf-8")
        except UnicodeDecodeError:
            return ""
        inicio = 0
        while inicio <= len(texto):
            fin = texto.find("\n", inicio)
            linea = texto[inicio:] if fin < 0 \
                else texto[inicio:fin]
            corte = linea.find("\t")
            primera = (linea[:corte] if corte >= 0
                       else linea).strip(" \r\x0b\x0c")
            if primera in ("build", "fps_decouple",
                           "variant", "variant_romfs"):
                celdas = [c.strip(" \r\x0b\x0c")
                          for c in linea.split("\t")]
                claveadas.append("\t".join(celdas))
            if fin < 0:
                break
            inicio = fin + 1
    parches = ctx.g.dir / "patches.tsv"
    crudo_parches = _leer_bytes_acotado(parches, MAX_HELD)
    if crudo_parches is not None:
        huella = hashlib.sha256(crudo_parches).hexdigest()
    elif _lexists(parches):
        return ""
    else:
        huella = "none"
    texto = "\n".join(claveadas) + ("\n" if claveadas else "") \
        + "\0" + huella
    return hashlib.sha256(texto.encode("utf-8")).hexdigest()


def _shader_inputs_kit(ctx):
    """shader_inputs como kits.py: candado guest o inputs de la
    cadena. El registro solo lo traía si la cabecera del kit lo
    decía; el perfil incluido no tiene cabecera y salía sin él."""
    for clave, forma in (("guest_spirv", "spirv"),
                         ("guest_vulkan", "vulkan")):
        filas = [r for r in ctx.g.values(clave) if r]
        if filas:
            return f"{forma}:" + (":".join(filas[0])
                                   if forma == "spirv"
                                   else filas[0][0])
    try:
        import dmsh_chain
        return _inputs_cadena(dmsh_chain, ctx.g)
    except Exception:
        return ""


def _terminar_kit(ctx, title):
    """Los archivos de juego del kit en el pack, como Kits.keep del
    original: profile.bin/seed.bin/programs.bin en pack/kit/ (y en la
    raíz del pack, donde el arranque iOS lee profile.bin) y el
    registro pack/kit/kit.tsv de qué kit se construyó.

    Fuente, en orden: profiles/<title>.* del kit fijado en la etapa
    del kit; si no vino, los del perfil (profile.bin, vk_prewarm.bin
    como seed y vk_programs.bin como programs, el mapa de kits.py).
    Lo que ninguna fuente trae se borra del pack: un profile.bin de
    un kit anterior fingiría ser el de este build. Sin manifiesto
    del kit, el registro se escribe con lo fijado en kit-fijado.tsv
    (origen/versión/huella) y build/play vacíos, como el registro de
    un kit sin firmar del original: no se inventan resúmenes."""
    kit = ctx.trabajo / "kit"
    destino_kit = ctx.pack / "kit"
    # pack/kit por enlace: profile/seed/registro se escribían
    # fuera del pack y el pack quedaba sin ellos.
    if _no_es_carpeta(destino_kit):
        raise Error("la carpeta kit del pack no es una carpeta "
                    "del pack: vuelve a construir")
    destino_kit.mkdir(parents=True, exist_ok=True)
    fuentes = [
        ("profile.bin", [kit / "profiles" / f"{title}.profile.bin",
                         ctx.g.dir / "profile.bin"]),
        ("seed.bin", [kit / "profiles" / f"{title}.seed",
                      ctx.g.dir / "vk_prewarm.bin"]),
        ("programs.bin", [kit / "profiles" / f"{title}.programs",
                          ctx.g.dir / "vk_programs.bin"]),
    ]
    for nombre, candidatos in fuentes:
        # Sin enlaces ni tamaños imposibles: un seed/programs
        # enlazado a un archivo enorme se copiaba entero al pack.
        origen = next((c for c in candidatos
                       if (tamano_c := _tamano_regular_sin_enlace(c))
                       is not None
                       and not c.parent.is_symlink()
                       and 0 < tamano_c <= MAX_HELD
                       and (nombre != "profile.bin"
                            or _profile_bin_valido(c, title))
                       and (nombre != "programs.bin"
                            or _programs_valido(c))), None)
        if nombre == "profile.bin" and origen is None:
            # Sin profile.bin el pack no arranca (ArranqueHost lo
            # exige) y tools.zip no trae profiles/: en el APK bundled
            # lo genera nxGenericProfiles. Aquí se genera igual, en
            # proceso y sin subprocesos, desde el game.tsv ya puesto
            # (kit o app) con gen_runtime_profile.py de tools.zip.
            generador = (ctx.herramientas / "engine" / "peanuts"
                         / "profile" / "gen_runtime_profile.py")
            if not generador.is_file():
                raise Error("falta profile.bin y tools.zip no trae "
                            "gen_runtime_profile.py para generarlo")
            generado = ctx.trabajo / "profile-generado.bin"
            _limpiar_dir(generado, "el profile.bin generado anterior")
            rc = ctx.pack_android.run_in_process(
                generador, ["profile", title, str(generado)],
                {"DM_GAME": title}, ctx.trabajo / "profile.log")
            # El generado también entero: con solo la magia, un
            # profile de 4 bytes o de otro schema/juego dejaba
            # el pack «listo» y el host lo rechazaba al jugar.
            if rc != 0 or not _profile_bin_valido(generado, title):
                motivo = _motivo_herramienta(
                    ctx.trabajo / "profile.log")
                raise Error(f"no se pudo generar profile.bin (código {rc})"
                            + (f": {motivo}" if motivo
                               else "; ver profile.log"))
            origen = generado
        if nombre == "profile.bin":
            magia = (_leer_bytes_acotado(origen, MAX_HELD)
                     or b"")[:4]
            if magia != b"RPNP":
                raise Error("profile.bin no es un perfil PNPR del host genérico: "
                            "no se deja un pack que no arrancaría")
        for destino in (ctx.pack / nombre, destino_kit / nombre):
            if origen is None:
                _limpiar_dir(destino, f"el {nombre} del kit anterior")
            else:
                # Siempre por copia segura: saltarla si el
                # destino resolvía al origen dejaba un enlace
                # plantado en el pack apuntando al kit, y el
                # pack dejaba de ser autocontenido.
                _copiar_seguro(origen, destino, MAX_HELD)
    # El registro del pack es el de Kits.keep del original
    # (title/version/sha/build/play), no el kit.tsv del kit
    # copiado tal cual: ese trae las filas file y ningún
    # version/sha256, y quien lee el registro para saber qué
    # kit se construyó (y si hay uno más nuevo) leía vacío.
    # build/play/shader_inputs salen de la cabecera del kit.tsv
    # si son huellas de verdad; version/sha/origen, del fijado.
    cabecera = {}
    manifiesto = kit / "kit.tsv"
    if (tam_manifiesto :=
            _tamano_regular_sin_enlace(manifiesto)) is not None \
            and tam_manifiesto <= MAX_HELD:
        for linea in _lineas_archivo(manifiesto):
            # Sin rstrip por línea (r168-08.4):
            # copiaba cada línea del kit.tsv
            # (hasta 16 MiB) para partirla; la
            # clave manda antes del tabulador y
            # sin tabulador solo vale si la línea
            # sin saltos finales es una de las
            # tres (≤13 caracteres).
            corte = linea.find("\t")
            if corte >= 0:
                clave, valor = linea[:corte], linea[corte + 1:]
            elif len(linea) <= 14:
                clave, valor = linea.rstrip("\n"), ""
            else:
                continue
            if clave in ("build", "play", "shader_inputs"):
                # Repetida es ambigua: ganaba la primera y el
                # registro declaraba el build/play de una fila
                # que otro lector podía leer como la segunda.
                if clave in cabecera:
                    cabecera[clave] = ""
                else:
                    cabecera[clave] = valor.strip()
    fijado = {}
    registro = ctx.trabajo / "kit-fijado.tsv"
    if (tam_registro :=
            _tamano_regular_sin_enlace(registro)) is not None \
            and tam_registro <= 4096:
        try:
            lineas_fijado = _lineas_registro(registro)
        except Error:
            lineas_fijado = []
        filas_fijado = {}
        for linea in lineas_fijado:
            if not linea:
                continue
            clave, sep, valor = linea.partition("\t")
            if not sep or clave in filas_fijado:
                filas_fijado = {}
                break
            filas_fijado[clave] = valor
        # La misma forma exacta que exige el reuse sin permiso:
        # con origen repetido ganaba el primero y un fijado
        # plantado (pnk-firmado + local) escribía fila code en
        # el registro sin que el reuse lo hubiera aceptado, y
        # sin title_id/completa/sello de este juego tampoco
        # prueba origen ninguno: queda unsigned.
        # Forma exacta sin montar conjuntos
        # (r193-08.4): quedaba la forma de
        # r165 con los dos literales y
        # set(filas) copiando las claves;
        # _CLAVES_FIJADO y las claves del
        # dict comparan igual.
        if filas_fijado.keys() in _CLAVES_FIJADO \
                and filas_fijado["title_id"] == title \
                and filas_fijado["completa"] == "1" \
                and _RE_SHA256.fullmatch(
                    filas_fijado["sello"]):
            fijado = filas_fijado
    # Sin validar, un fijado plantado inyectaba columnas/filas
    # en el registro del pack (versión con tabulador/control).
    if not _RE_VERSION_OPC.fullmatch(
            fijado.get("version", "")):
        fijado["version"] = ""
    if fijado.get("origen") not in ("local", "incluido",
                                    "descargado", "pnk",
                                    "pnk-firmado", "restaurado"):
        fijado["origen"] = ""
    # Origen firmado sin huella no prueba firma
    # (r227-08.2): descargado/pnk-firmado siempre se
    # fijan con su sha256 y el reuse ya lo exige al
    # firmado; con sha vacío o inválido el registro
    # escribía code sin unsigned. Incluido se fija
    # con la versión de la app y sin sha: sin versión
    # tampoco es el incluido de verdad.
    if fijado.get("origen") in ("descargado", "pnk-firmado") \
            and not _RE_SHA256.fullmatch(
                fijado.get("sha256") or ""):
        fijado["origen"] = ""
    if fijado.get("origen") == "incluido" \
            and not fijado.get("version"):
        fijado["origen"] = ""
    huella = lambda v: v if _RE_SHA256.fullmatch(v or "") else ""
    filas = [("title_id", title), ("version", fijado.get("version", "")),
             ("sha256", huella(fijado.get("sha256"))),
             ("build", huella(cabecera.get("build"))),
             ("play", huella(cabecera.get("play"))),
             ("origen", fijado.get("origen", ""))]
    # code/unsigned como Kits.keep: kit firmado o incluido lleva
    # la clave de código del perfil puesto; el local sin firmar
    # se marca unsigned para no compararlo como si lo fuera.
    # «restaurado» tampoco prueba firma: unsigned, no code.
    # Origen ausente/desconocido también unsigned: antes
    # caía en la rama code y un fijado sin origen probaba
    # firma que nadie comprobó.
    if fijado.get("origen") not in ("descargado", "pnk-firmado",
                                    "incluido"):
        filas.append(("unsigned", "1"))
    else:
        # Una vez (r165-08.3): se calculaba dos
        # veces, con su lectura del game.tsv.
        codigo = _codigo_kit(ctx)
        if codigo:
            filas.append(("code", codigo))
    entradas = cabecera.get("shader_inputs") \
        or _shader_inputs_kit(ctx)
    if entradas and len(entradas) > 4096:
        entradas = entradas[:4096]
    if entradas:
        filas.append(("shader_inputs",
                      _RE_CONTROL_SHADER_INPUTS.sub(
                          " ", entradas)))
    escribir_lf(destino_kit / "kit.tsv",
                "".join(f"{k}\t{v}\n" for k, v in filas))


def _overlays_variante_ios(ctx, pa, variantes, completas, ids):
    """variant_overlays del original, con la completitud apple.

    El original cuenta un módulo de variante completo solo si
    lleva <m>.android.key (missing_files/MODULE_FILES), que el
    pack iOS nunca escribe: la única variante real del catálogo
    (Animal Crossing 60) salía siempre incompleta, se le borraba
    el overlay y pack.tsv nunca llevaba su fila. Aquí manda el
    conjunto completas (clave apple + digest de tools, calculado
    en terminar); el resto es el original: builds con cortes
    (variant_cut_builds), filas variant_romfs con romfs_rows, y
    sin fila si algo no aplica, con el overlay retirado."""
    filas_var = {r[0]: r[1] for r in ctx.g.values("variant_romfs")
                 if len(r) > 1}
    try:
        cortes = pa.variant_cut_builds(ctx.g)
    except Exception:
        cortes = set()
    salida = []
    for nombre_var, mods_var in variantes:
        carpeta_var = ctx.pack / nombre_var
        if not _es_carpeta_sin_enlace(carpeta_var):
            continue
        sin_cortes = [m for m in mods_var
                      if m in ids and (nombre_var, ids[m]) not in cortes]
        if nombre_var not in completas or sin_cortes:
            for sub in ("romfs", "romfs-orig"):
                resto = carpeta_var / sub
                if _lexists(resto):
                    _limpiar_dir(resto,
                                 f"el overlay de la variante "
                                 f"{nombre_var}")
            continue
        if nombre_var not in filas_var:
            salida.append((nombre_var, "-"))
            continue
        ruta_filas = ctx.g.dir / filas_var[nombre_var]
        # La fila del perfil no puede leer filas fuera de él.
        if not _es_regular_sin_enlace(ruta_filas) \
                or not ruta_filas.resolve().is_relative_to(
                    ctx.g.dir.resolve()):
            for sub in ("romfs", "romfs-orig"):
                resto = carpeta_var / sub
                if _lexists(resto):
                    _limpiar_dir(resto,
                                 f"el overlay de la variante "
                                 f"{nombre_var}")
            continue
        import romfs_rows
        try:
            romfs_rows.make(ruta_filas, str(ctx.romfs),
                            carpeta_var / "romfs",
                            carpeta_var / "romfs-orig")
        except (romfs_rows.Error, OSError):
            for sub in ("romfs", "romfs-orig"):
                resto = carpeta_var / sub
                if _lexists(resto):
                    _limpiar_dir(resto,
                                 f"el overlay de la variante "
                                 f"{nombre_var}")
            continue
        salida.append((nombre_var, f"{nombre_var}/romfs"))
    return salida


def _copiar_tabla_pack(ctx, nombre, origen):
    """Una tabla del perfil a la raíz del pack, o fuera la vieja.

    El arranque busca shader_map.tsv en el pack (DM_NVN_SHMAP) y
    el host muere si no lo lee: terminar copiaba game.tsv pero
    nunca el mapa, así que todo juego NVN salía sin él. Las
    hermanas c1_full/cb_extent van junto al mapa (el host las
    busca a su lado y valida su cabecera); sin tabla en el
    perfil, la de un kit anterior no resucita."""
    destino = ctx.pack / nombre
    # Un lstat (r189-08.3): is_file,
    # is_symlink y stat eran tres stat
    # por tabla copiada al terminar; el
    # ayudante de siempre da regular sin
    # enlace y tamaño. Mismo veredicto.
    tamano_origen = _tamano_regular_sin_enlace(origen) \
        if origen is not None else None
    if tamano_origen is not None \
            and 0 < tamano_origen <= MAX_TABLA:
        _copiar_seguro(origen, destino, MAX_TABLA)
    elif _lexists(destino):
        _limpiar_dir(destino, f"la tabla {nombre} anterior")


def _filas_programa(title, romfs_rel):
    """program/application/romfs_program de un programa N≠0,
    como el original; [] para la aplicación (byte bajo 0)."""
    programa = int(title, 16) & 0xFF
    if not programa:
        return []
    return [("program", str(programa)),
            ("application", f"{int(title, 16) & ~0xFF:016X}"),
            ("romfs_program", f"{programa}\t{romfs_rel}")]


def etapa_terminar(a):
    ctx = Contexto(a)
    _exigir_entradas_estables(ctx.trabajo)
    pa = ctx.pack_android
    mods = pa.dump_modules(ctx.g, ctx.exe)
    _revisar_modulos(mods)
    if not mods:
        raise Error("el perfil no nombra ningún módulo: no hay pack "
                    "que terminar")
    # pack.tsv deja de describir el pack en cuanto terminar lo
    # toca: morir a mitad (game/profile nuevos, pack.tsv viejo)
    # dejaba un pack «listo» mezclado que se podía jugar.
    _limpiar_dir(ctx.pack / "pack.tsv", "la marca del pack anterior")
    # Residual .rewrite-* de una conversión cortada por muerte
    # del proceso (el fallo normal ya lo limpia): no viaja en
    # el pack ni en las carpetas de variante.
    # Sin glob "*/.rewrite-*": una carpeta de variante por
    # enlace hacía borrar el .rewrite-* de fuera del pack.
    # Sin caso: un .REWRITE-* en APFS es el mismo residual.
    # Cabeza plegada y pack mirado una vez
    # (r178-08.10): lower() copiaba el
    # nombre entero de cada entrada del
    # pack y de cada variante para mirar
    # nueve caracteres, is_dir/is_symlink
    # del pack se repetían y su iterdir se
    # paseaba dos veces. Exacto primero;
    # lower de la cabeza dice lo mismo
    # (ningún carácter baja a «.» salvo él).
    def es_rewrite(nombre):
        return nombre.startswith(".rewrite-") \
            or nombre[:9].lower() == ".rewrite-"
    # En flujo (r180-08.6): la lista de
    # restos retenía un Path por residual
    # del pack y de cada variante antes de
    # borrar el primero. Borrar la carpeta
    # residual se lleva sus hijos, que
    # antes se limpiaban como no-ops.
    # Misma poda.
    def limpiar_resto(resto):
        try:
            _limpiar_dir(resto,
                         "la conversión a medias anterior")
        except Error:
            pass
    if _es_carpeta_sin_enlace(ctx.pack):
        for sub in ctx.pack.iterdir():
            if es_rewrite(sub.name):
                limpiar_resto(sub)
            # Si la carpeta residual no se pudo
            # borrar, sus hijos residuales se
            # intentan igual, como al recogerlos.
            if _es_carpeta_sin_enlace(sub):
                for f in sub.iterdir():
                    if es_rewrite(f.name):
                        limpiar_resto(f)
    # El digest recorre y hashea el código de tools: pedirlo por
    # módulo/NRO/variante era recorrer el árbol entero por cada
    # uno en terminar.
    digest_tools = _digest_tools_reescribir(ctx)
    faltan = [m for m in mods
              if not _modulo_completo(ctx.pack, m)
              or _clave_modulo(ctx.pack / f"{m}.apple.tools")
              != digest_tools
              or _clave_modulo(ctx.pack / f"{m}.apple.key")
              != _clave_apple(pa, ctx.exe / m, ctx.g)]
    if faltan:
        raise Error("la conversión no terminó o no es de este perfil "
                    f"para: {' '.join(faltan)}")
    # Los NRO también: terminar solo miraba los módulos del perfil
    # y un NRO borrado/corrupto tras reescribir (o un nro.tsv que
    # promete uno que no está) dejaba el pack «listo» y el host
    # moría al cargar ese código en runtime.
    # Colección una vez (r192-08.4):
    # collected_nros se pedía dos veces
    # seguidas y cada manifiesto
    # pagaba enlace+exists+is_file+
    # stat. Un lstat por manifiesto:
    # enlace o presente no regular o
    # de más de 1 MiB rechaza; ausente
    # no, como la forma anterior (con
    # enlace ya rechazaba la primera
    # rama sin mirar el destino).
    coll_nro = pa.collected_nros(ctx.trabajo)
    for carpeta_nro in (ctx.pack, coll_nro):
        if carpeta_nro is None:
            continue
        manifiesto_nro = carpeta_nro / "nro.tsv"
        try:
            _datos_nro = manifiesto_nro.lstat()
        except OSError:
            _datos_nro = None
        if _datos_nro is not None and (
                not stat.S_ISREG(_datos_nro.st_mode)
                or _datos_nro.st_size > (1 << 20)):
            raise Error("el manifiesto de NRO no es un archivo "
                        "válido: la conversión no terminó")
    if coll_nro:
        # El manifiesto se repone desde la colección, como el
        # paso de pack del original: terminar solo comparaba
        # nombres y un sha/size/refused dañado tras reescribir
        # salía «listo» con el host sin cargar ese NRO.
        parcial = ctx.pack / "nro.tsv.partial"
        # Presente no regular sin enlace
        # con un lstat (r192-08.4): el
        # enlace a regular también
        # limpiaba, y su modo no es
        # regular al mirar sin seguir.
        try:
            _parcial_no_regular = not stat.S_ISREG(
                parcial.lstat().st_mode)
        except OSError:
            _parcial_no_regular = False
        if _parcial_no_regular:
            _limpiar_dir(parcial, "el manifiesto de NRO a medias")
        pa.place_nros(coll_nro, ctx.pack)
    nros_esperados = pa.pack_nros(coll_nro) if coll_nro else []
    nros_en_pack = pa.pack_nros(ctx.pack)
    # Conjuntos una vez (r192-08.4):
    # set(nros_en_pack) se montaba dos
    # veces. Mismo veredicto.
    _set_en_pack = set(nros_en_pack)
    if _set_en_pack != set(nros_esperados) \
            or len(nros_en_pack) != len(_set_en_pack):
        raise Error("la conversión de NRO no terminó o no es de "
                    "este juego: vuelve a construir")
    if coll_nro and pa.refused_nros(coll_nro) \
            and not (ctx.pack / "nro.tsv").is_file():
        raise Error("falta el manifiesto de NRO del pack: "
                    "vuelve a construir")
    _revisar_modulos(nros_en_pack)
    if {_clave_ruta(m) for m in nros_en_pack} \
            & {_clave_ruta(m) for m in mods}:
        raise Error("un NRO se llama como un módulo del juego: "
                    "vuelve a construir")
    # La clave del NRO tiene que ser la de Apple: bastaba que
    # existiera y una plantada con target=android (o controles)
    # dejaba el pack «listo» con la conversión de otro destino.
    def _clave_nro_apple(m):
        clave = _clave_modulo(ctx.pack / f"{m}.apple.key")
        # Token sin split (r168-08.10): split
        # materializaba todos los tokens de la
        # clave (hasta 4 KiB) por NRO; el token
        # vale si la aparición va entre blancos
        # o bordes, como en la lista.
        def trae_target():
            desde = 0
            while True:
                i = clave.find("target=apple", desde)
                if i < 0:
                    return False
                j = i + len("target=apple")
                if (i == 0 or clave[i - 1].isspace()) \
                        and (j == len(clave)
                             or clave[j].isspace()):
                    return True
                desde = i + 1
        # Controles por regex (r194-08.5):
        # any() con ord() por carácter de la
        # clave (hasta 4 KiB) por NRO.
        return bool(clave) and trae_target() \
            and not _RE_CONTROL_CLAVE.search(clave)
    faltan_nro = [m for m in nros_en_pack
                  if not _modulo_completo(ctx.pack, m)
                  or not _clave_nro_apple(m)
                  or _clave_modulo(ctx.pack / f"{m}.apple.tools")
                  != digest_tools]
    if faltan_nro:
        raise Error("la conversión no terminó para los NRO: "
                    f"{' '.join(faltan_nro)}")
    # Destino plantado: copyfile seguía el enlace (escribía
    # fuera) o colgaba en un FIFO.
    _limpiar_dir(ctx.pack / "game.tsv", "el game.tsv anterior")
    # Acotado: copyfile sin tope de un game.tsv plantado de
    # gigabytes lo copiaba entero al pack.
    datos_game = _leer_bytes_acotado(ctx.g.dir / "game.tsv",
                                     MAX_HELD)
    if datos_game is None:
        raise Error("el game.tsv del perfil no se puede leer: "
                    "vuelve a construir")
    _escribir_bytes_seguro(ctx.pack / "game.tsv", datos_game)
    # pack/cheats por enlace: place_cheats copiaba dentro y
    # borraba los archivos que no son de este perfil fuera del pack.
    # Un lstat (r192-08.2), como
    # pack/shaders: enlace o
    # presente-no-carpeta se limpia;
    # carpeta o ausente, no.
    if _no_es_carpeta(ctx.pack / "cheats"):
        _limpiar_dir(ctx.pack / "cheats", "los cheats anteriores")
    pa.place_cheats(ctx.g, ctx.pack)
    _exigir_kit_estable(ctx.trabajo)
    _terminar_kit(ctx, a.title)
    # Guest Vulkan/SPIR-V (verified_guest_bank del original): el
    # banco SPIR-V incrustado en main se verifica contra el perfil
    # y un juego guest no lleva librería NVN; sin esto un main
    # cambiado salía «listo» con los shaders de otro build.
    try:
        guest = pa.verified_guest_bank(
            ctx.g, ctx.pack,
            _build_id_fuente(ctx.exe / "main")
            if "main" in mods else None)
    except Exception as e:
        detalle = _sanear_motivo(str(e))
        raise Error("el banco de shaders Vulkan del juego no "
                    f"verifica: {detalle}") from None
    sys.path.insert(0, str(ctx.herramientas / "packer"))
    import dmsh_chain
    cadena_packer = _version_cadena(dmsh_chain)
    inputs_packer = _inputs_cadena(dmsh_chain, ctx.g)
    shaders = ctx.pack / "shaders" / f"spv-{cadena_packer}"
    marca_sin = ctx.trabajo / "shaders" / "sin-shaders.tsv"
    # Marca vacía/plantada no basta: sin mapa y sin no-NVN, una
    # marca cualquiera saltaba la librería y el pack salía listo
    # sin shaders. Contenido exacto y perfil que lo dice.
    sin_shaders = False
    if _es_regular_sin_enlace(marca_sin) \
            and pa.no_nvn_shaders(ctx.g):
        try:
            sin_shaders = _lineas_registro(marca_sin)[:1] == \
                ["sin_nvn\t1"]
        except Error:
            sin_shaders = False
    mapa = ctx.game.table_path(ctx.g.dir, "shader_map.tsv")
    if not sin_shaders and not guest and (
            not 0 < (_tamano_regular_sin_enlace(mapa)
                     or 0) <= MAX_TABLA):
        raise Error("falta un shader_map.tsv válido: "
                    "no se puede terminar el pack NVN")
    _copiar_tabla_pack(ctx, "shader_map.tsv", mapa)
    # Cadena/inputs del host Metal para validar las hermanas y
    # sellar pack/msl/b-<host>: sin NVN (sin-shaders/guest) no hay
    # librería Metal y la de un kit anterior se poda al sellar.
    cadena_msl = inputs_msl = None
    if not sin_shaders and not guest:
        cadena_msl = _cadena_host(ctx)
        inputs_msl = _inputs_msl(ctx)
    for hermana in ("c1_full.tsv", "cb_extent.tsv"):
        origen_h = ctx.g.dir / hermana
        # El host solo toma la hermana si su cabecera nombra la
        # cadena del host y el inputs del sello; copiar una vieja
        # (otro build Mac) dejaba una tabla muerta en la raíz que
        # parecía válida. Sin cabecera que case, fuera la vieja:
        # sin tabla el host degrada (c1 dedicado / copia entera),
        # no lee cotas de otro perfil.
        cabecera_ok = False
        if cadena_msl and (tam_h :=
                _tamano_regular_sin_enlace(origen_h)) is not None \
                and 0 < tam_h <= (256 << 20):
            try:
                # Por descriptor sin enlace ni bloqueo: open()
                # tras el is_file seguía un enlace/FIFO
                # sustituido y colgaba terminar.
                fd_h = os.open(origen_h, os.O_RDONLY
                               | getattr(os, "O_NONBLOCK", 0)
                               | getattr(os, "O_NOFOLLOW", 0))
                with os.fdopen(fd_h, "rb") as f:
                    if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                        raise OSError("hermana no regular")
                    primera = f.readline(4096).decode(
                        "utf-8", "replace").rstrip("\r\n")
                quiere = (f"# chain b-{cadena_msl} "
                          f"inputs {inputs_msl}")
                cabecera_ok = primera == quiere or \
                    primera.startswith(quiere + " ")
            except OSError:
                cabecera_ok = False
        _copiar_tabla_pack(ctx, hermana,
                           origen_h if cabecera_ok else None)
    if sin_shaders and not guest and mapa.is_file() \
            and pa.map_keys(mapa):
        raise Error("marca sin-shaders de un kit anterior con mapa "
                    "de shaders: la librería no está terminada")
    if not sin_shaders and not guest:
        # inputs.tsv solo no basta: que sea de este juego/cadena y
        # que los pares .spv/.res.json que promete estén enteros.
        registro = {}
        if (shaders / "inputs.tsv").is_file():
            try:
                lineas_inputs = _lineas_registro(shaders / "inputs.tsv")
            except Error:
                raise Error("la librería de shaders no está terminada "
                            "(inputs.tsv no se puede leer)") from None
            for linea in lineas_inputs:
                if not linea:
                    continue
                clave, sep, valor = linea.partition("\t")
                if not sep or clave in registro:
                    raise Error("la librería de shaders no está "
                                "terminada (inputs.tsv repite o "
                                "daña una fila)")
                registro[clave] = valor
        # Entero decimal exacto: int() acepta «1_0», «+5»,
        # espacios y dígitos Unicode que el sello nunca
        # escribe y un inputs plantado sí.
        prometidos = int(registro["shaders"]) \
            if _RE_DECIMAL9.fullmatch(
                registro.get("shaders", "")) else -1
        # Los pares que el mapa pide, no una cuenta: extras de un
        # kit anterior llenaban la cuenta y un shader obligatorio
        # ausente pasaba como librería terminada.
        esperados = {}
        sitios = {}
        if mapa.is_file():
            for linea in _lineas_archivo(mapa):
                # Por índices y cola .bin
                # (r166-08.1): rstrip+split sin
                # acotar partían cada fila del
                # mapa en todos sus campos y
                # lower() bajaba el nombre entero
                # para mirar el sufijo; ningún
                # carácter baja a «.bin» desde
                # fuera de los últimos cuatro.
                c = _fila_mapa(linea)
                if not c or c[0][-4:].lower() != ".bin":
                    continue
                # Como en la etapa de shaders: una fila .bin
                # incompleta/inválida o una clave repetida en
                # otro sitio se ignoraba aquí (la última ganaba)
                # y una librería copiada/sellada de otro mapa
                # salía «lista» sin el shader de la primera.
                if len(c) <= 4 \
                        or not _RE_CLAVE16.fullmatch(c[3]) \
                        or not _RE_BIN_MAPA.fullmatch(c[0]) \
                        or ".." in c[0] \
                        or not _RE_DECIMAL10.fullmatch(c[1]) \
                        or _etapa_fila_mapa(c) is None:
                    raise Error("el shader_map.tsv del perfil "
                                "trae una fila que no se puede "
                                "usar: la librería no está "
                                "terminada")
                sitio = (c[0], int(c[1]))
                if c[3] in sitios and sitios[c[3]] != sitio:
                    raise Error("el shader_map.tsv repite una "
                                "clave en dos sitios: la "
                                "librería no está terminada")
                sitios[c[3]] = sitio
                esperados[c[3]] = c[0][:2]
        # Sin set(esperados) (r193-08.2),
        # como en la etapa de shaders:
        # conocidas solo es membresía y
        # el dict la da; el conjunto
        # hasheaba las claves esperadas
        # dos veces en terminar.
        seleccionadas = _claves_seleccionadas(
            ctx, pa, esperados)
        if seleccionadas is not None:
            esperados = {k: e for k, e in esperados.items()
                         if k in seleccionadas}
        marca_ausentes = ctx.trabajo / "shaders" / "pkg" / "_absent.tsv"
        ausentes = _claves_ausentes(marca_ausentes, esperados)
        if ausentes:
            permitidos = pa.may_lack(
                ctx.g, ctx.ver, pa.other_version_keys(ctx.g, ctx.ver))
            if ausentes - permitidos:
                raise Error("el paquete marca ausentes shaders que "
                            "esta versión sí trae: vuelve a construir")
        esperados = {k: e for k, e in esperados.items()
                     if k not in ausentes}
        pares = sum(1 for clave, etapa in esperados.items()
                    if _spv_valido(shaders / f"{clave}.spv", etapa)
                    and _res_valido(shaders / f"{clave}.res.json",
                                    clave, etapa))
        if registro.get("game") != a.title \
                or registro.get("chain") != cadena_packer \
                or registro.get("extra") != _sello_extra_shaders(ctx) \
                or registro.get("codigo") != _sello_codigo_shaders(ctx) \
                or registro.get("inputs") != inputs_packer \
                or registro.get("pares") != _digest_pares_spv(
                    shaders, esperados) \
                or prometidos != len(esperados) or pares != len(esperados):
            raise Error("la librería de shaders no está terminada "
                        "(inputs.tsv no casa con los shaders que hay)")
    # Sello/poda Metal ya con la librería SPIR-V validada: un
    # terminar que falla no poda metallibs de otro perfil ni
    # sella encima. Guest/sin-shaders: ninguna b-<cadena> queda.
    if cadena_msl:
        _sellar_msl(ctx, cadena=cadena_msl, inputs=inputs_msl)
        # Digest de contenido Metal si la conversión completa lo
        # dejó: un .runtime.metal cortado tras el entry point
        # pasaba la forma y el pack salía «listo» muriendo al
        # compilar ese shader. Sin digest es conversión
        # pendiente (sin entrada nativa) o de antes del sello,
        # como hasta ahora; con digest que no casa, a
        # reconstruir (la etapa de shaders reconvierte).
        carpeta_msl = _dir_msl(ctx, cadena_msl)
        digest_msl = _leer_digest_salidas(
            carpeta_msl / "salidas-msl.tsv")
        if digest_msl is not None and digest_msl != \
                _digest_salidas_msl(carpeta_msl, esperados):
            raise Error("la librería Metal no está terminada "
                        "(sus salidas no casan con su sello): "
                        "vuelve a construir")
    else:
        _podar_msl(ctx, None)
    # Build ID leyendo solo la cabecera: pa.nso_build_id hace
    # read_bytes() del módulo entero (main puede pesar cientos de
    # MB) para quedarse con 0x60 bytes, en cada terminar.
    def build_id(m):
        try:
            # Sin colgarse en un FIFO plantado como módulo.
            fd = os.open(ctx.exe / m, os.O_RDONLY
                         | getattr(os, "O_NONBLOCK", 0))
            with os.fdopen(fd, "rb") as f:
                if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                    raise Error(f"no se pudo leer el módulo {m} "
                                "del dump")
                cabecera = f.read(0x60)
        except OSError:
            raise Error(f"no se pudo leer el módulo {m} del dump") \
                from None
        if len(cabecera) < 0x50 or cabecera[:4] != b"NSO0":
            raise Error(f"el módulo {m} del dump no es un NSO")
        return cabecera[0x40:0x50].hex()
    ids = {m: build_id(m) for m in mods}
    top = ctx.juego.parent if ctx.pack_dump.nup.is_nup(ctx.juego) else ctx.juego
    def rel(p):
        p = Path(p)
        # is_relative_to, no prefijo de texto: /a/bc no está en /a/b.
        return p.relative_to(top).as_posix() if p.is_relative_to(top) else str(p)
    filas = [("format", "1"), ("title_id", a.title),
             ("name", ctx.g.get("name", "")), ("version", str(ctx.ver)),
             ("target", "ios"), ("modules", " ".join(mods)),
             *[("build", f"{m}={ids[m]}") for m in mods],
             ("romfs", rel(ctx.romfs)),
             *[("aoc", f"{i}\t{rel(p)}") for i, p in pa.indexed_aoc(ctx.dlc, ctx.app)]]
    # Programa N≠0 (6 perfiles del catálogo: Kingdom Hearts,
    # Hotline Miami, Sonic): el original escribe program/
    # application/romfs_program y el host monta ese RomFS por
    # índice (DM_ROMFS_PROGRAM_<n>); sin las filas, MountRom de
    # índice N devuelve no-encontrado. Mismo orden que el
    # original: tras aoc, antes de shaders.
    filas += _filas_programa(a.title, rel(ctx.romfs))
    if not sin_shaders and not guest:
        filas.append(("shaders", shaders.relative_to(ctx.pack).as_posix()))
        # La carpeta que el launcher pasa como DM_MSL_DIR y el
        # host completa con b-<su cadena>: nombrada en pack.tsv
        # para que ningún lector tenga que adivinarla.
        filas.append(("msl", f"msl/b-{cadena_msl}"))
    # Overlays del original que faltaban enteros (scene_overlays,
    # variant_overlays, ui_overlay de pack_android): el pack salía
    # sin resolución por escena, sin el RomFS de la variante y sin
    # la UI a otra forma, y pack.tsv no llevaba sus filas.
    for nombre_overlay in ("scene_res", "ue_ui"):
        carpeta_overlay = ctx.pack / nombre_overlay
        if _no_es_carpeta(carpeta_overlay):
            _limpiar_dir(carpeta_overlay,
                         f"la carpeta {nombre_overlay} anterior")
    escenas = pa.scene_overlays(ctx.g, ctx.romfs, ctx.pack)
    for preset, carpeta in escenas:
        filas.append(("scene_res", f"{preset}\t{carpeta}"))
    # Variantes completas de verdad: módulos convertidos en
    # reescribir con su clave apple y digest de tools, y el
    # overlay de RomFS que variant_overlays hace desde los
    # archivos del jugador (con su control de builds con cortes:
    # una variante sin cortes para este build no se ofrece).
    variantes = _variantes_perfil(pa, ctx.g)
    completas_var = set()
    for nombre_var, mods_var in variantes:
        carpeta_var = ctx.pack / nombre_var
        if _no_es_carpeta(carpeta_var):
            _limpiar_dir(carpeta_var,
                         f"la carpeta de la variante {nombre_var}")
            continue
        for sub in ("romfs", "romfs-orig"):
            if (carpeta_var / sub).is_symlink():
                _limpiar_dir(carpeta_var / sub,
                             f"el overlay de la variante {nombre_var}")
        if mods_var and carpeta_var.is_dir() and all(
                _RE_NOMBRE_MODULO.fullmatch(m)
                and ".." not in m and m in mods
                and _modulo_completo(carpeta_var, m)
                and _clave_modulo(carpeta_var / f"{m}.apple.tools")
                == digest_tools
                and _clave_modulo(carpeta_var / f"{m}.apple.key")
                == f"{_clave_apple(pa, ctx.exe / m, ctx.g)} "
                   f"variant={nombre_var}"
                for m in mods_var):
            completas_var.add(nombre_var)
    for nombre_var, overlay in _overlays_variante_ios(
            ctx, pa, variantes, completas_var, ids):
        filas.append(("variant", f"{nombre_var}\t{overlay}"))
    forma_ui = pa.ui_overlay(ctx.g, ctx.romfs, ctx.pack)
    if forma_ui is not None:
        filas.append(("ui_shape", forma_ui))
    # Sin pa.commit(): llama a git por subprocess y en el iPhone no
    # hay subprocesos que valgan (LiveContainer); la fila dice la
    # versión de esta app, o el commit si CI lo pasa por entorno.
    filas.append(("packer", os.environ.get("DM_PACKER_COMMIT")
                  or f"peanuts-ios-{VERSION_APP}"))
    # made_by como el paso de teléfono del original (tras packer,
    # antes del contrato): quién hizo el pack y con qué versión
    # de app, para actualizar código sin preguntar cuando solo
    # cambian las herramientas.
    filas.append(("made_by", f"app {VERSION_APP}"))
    # Filas del contrato (pack_android contract_rows): la clave de
    # reescritura de cada módulo tal como quedó en su .apple.key y
    # la cadena de shaders de la librería que lleva el pack.
    for m in mods:
        clave = _clave_modulo(ctx.pack / f"{m}.apple.key")
        if clave:
            filas.append(("rewrite_key", f"{m}\t{clave}"))
    if not sin_shaders and not guest:
        # chain = cadena de la librería SPIR-V que lleva el pack
        # (shaders/spv-<chain>); la del host Metal va en la fila
        # msl (msl/b-<DMSH_CHAIN>) y en su sello inputs.tsv. Son
        # dos cadenas distintas y mezclarlas era el frente r21/39.
        filas.append(("chain", cadena_packer))
    # Librerías de cadenas anteriores: cada actualización de
    # la app con otra cadena dejaba su spv-<vieja> entera en
    # el pack para siempre. Solo queda la de este build (o
    # ninguna si este juego no lleva librería NVN).
    carpeta_shaders = ctx.pack / "shaders"
    if _es_carpeta_sin_enlace(carpeta_shaders):
        vigente = None if sin_shaders or guest else shaders
        # Clave vigente y nombre una vez
        # (r173-08.5): _clave_ruta del
        # vigente (NFKD + casefold) se
        # rehacia por entrada de shaders/ y
        # vieja.name repartia la ruta dos
        # veces. Misma poda.
        clave_vigente = _clave_ruta(vigente.name) \
            if vigente is not None else None
        for vieja in carpeta_shaders.iterdir():
            # También archivo/FIFO spv-<vieja> sin carpeta
            # (quedaba para siempre, como b-<vieja> en r26) y
            # variante de caso; la vigente con otra grafía de
            # caso es la misma carpeta en APFS y se queda.
            nombre = vieja.name
            # Cabeza plegada (r178-08.10):
            # casefold copiaba el nombre entero
            # de cada entrada de shaders/ para
            # mirar «spv-»; el plegado es por
            # carácter y no acorta, así que la
            # cabeza de cuatro dice lo mismo.
            if nombre[:4].casefold() != "spv-":
                continue
            if clave_vigente is not None \
                    and _clave_ruta(nombre) == clave_vigente:
                continue
            try:
                _limpiar_dir(vieja,
                             "la librería de shaders anterior")
            except Error:
                pass
    _exigir_entradas_estables(ctx.trabajo)
    # romfs.txt: la especificación DM_ROMFS exacta del RomFS usado
    # en este build (carpeta o «<.nup>:base/romfs»), que es lo que
    # RutasJuego.romfs lee al arrancar; pack.tsv lleva la relativa.
    escribir_lf(ctx.pack / "romfs.txt", str(ctx.romfs) + "\n")
    # aoc.txt: lo mismo para cada DLC, «<índice>\t<especificación>»
    # con la ruta de este build (carpeta RomFS del volcado,
    # «<.nup>:addon/<title ID>/romfs» o «<directo>/nsp-direct.tsv:
    # aoc/<índice>»); el arranque lo monta en DM_AOC_DIR como
    # Pack.aocLinks del original. Sin DLC, archivo vacío: un aoc.txt
    # de un build anterior no debe resucitar DLC ya quitados. Las
    # filas aoc de pack.tsv quedan como el contrato del original.
    escribir_lf(ctx.pack / "aoc.txt", "".join(
        f"{i}\t{p}\n" for i, p in pa.indexed_aoc(ctx.dlc, ctx.app)))
    # Un control en un valor (el nombre viene del perfil) inyectaría
    # filas en pack.tsv para cualquier lector splitlines; el
    # tabulador solo se aplana donde no es subcolumna del contrato.
    filas = [(k, _RE_CONTROL_PACK_CON_TAB.sub(
                      " ", str(v))
              if k in ("aoc", "variant", "rewrite_key", "scene_res",
                       "romfs_program")
              else _RE_CONTROL_PACK.sub(" ", str(v)))
             for k, v in filas]
    escribir_lf(ctx.pack / "pack.tsv",
                "".join(f"{k}\t{v}\n" for k, v in filas))
    progreso(1, 1, f"pack terminado (versión {ctx.ver}, "
                   f"{len(ctx.dlc)} DLC)")
    return 0


def _cerrojo_build(ruta_lock, que):
    """Cerrojo entre procesos (flock) sin esperar: la cola C solo
    serializa dentro de un proceso; dos sesiones/procesos sobre
    el mismo trabajo (o el mismo título en herramientas) se
    pisaban kit, entradas, staging y pack entre etapas. El
    segundo para con motivo en vez de mezclar los dos builds.
    El fd vive en _CERROJOS_BUILD hasta que la etapa termina;
    si el proceso muere, el sistema suelta el cerrojo solo."""
    import fcntl
    ruta_lock.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(ruta_lock, os.O_RDWR | os.O_CREAT
                 | getattr(os, "O_NONBLOCK", 0)
                 | getattr(os, "O_NOFOLLOW", 0), 0o644)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Error(f"el cerrojo de construcción de {que} no "
                        "es un archivo: vuelve a construir")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        raise Error(f"ya hay una construcción en marcha para "
                    f"{que}: espera a que termine o cancélala "
                    "y vuelve a construir") from None
    except BaseException:
        os.close(fd)
        raise
    _CERROJOS_BUILD.append(fd)


def _soltar_cerrojos_build():
    """Cierra los fd de cerrojo de esta etapa. CPython vive entre
    etapas dentro de la app y os.open devuelve un int sin
    finalizador: sin cerrar, el flock de games/.pn-lock-<title>
    quedaba retenido por el propio proceso y la etapa siguiente
    moría contra sí misma («ya hay una construcción en marcha»)
    en el primer pack largo, sin que nadie más construyera."""
    while _CERROJOS_BUILD:
        fd = _CERROJOS_BUILD.pop()
        try:
            os.close(fd)
        except OSError:
            pass


def _cerrojos_build(a):
    trabajo = Path(a.trabajo)
    # El backend C ya tiene el cerrojo del trabajo durante la
    # etapa (importar incluido) y lo dice por entorno: pedirlo
    # otra vez aquí fallaría contra el propio build.
    if os.environ.get("PN_CERROJO_CONSTRUCCION") != "1":
        _cerrojo_build(trabajo / ".construccion.lock",
                       "este juego")
    # r229-08.2: el pack tampoco se pisaba entre dos
    # builds de distinto título/trabajo apuntando al
    # mismo pack (el cerrojo de trabajo y el de título
    # no los cruzaban): staging/pack.tsv se mezclaban.
    # Cerrojo junto al pack, por su nombre; si el
    # padre no es carpeta sin enlace, no se inventa.
    pack = Path(a.pack)
    if pack.name and _es_carpeta_sin_enlace(pack.parent):
        _cerrojo_build(pack.parent
                       / f".pn-lock-pack-{pack.name}",
                       "este pack")
    herramientas = Path(a.herramientas)
    if _es_carpeta_sin_enlace(herramientas) \
            and not (herramientas / "games").is_symlink():
        # _poner_kit pone el kit sobre games/<title> compartido:
        # dos trabajos del mismo título se pisaban el perfil
        # puesto aunque cada uno tuviera su trabajo.
        _cerrojo_build(herramientas / "games"
                       / f".pn-lock-{a.title}",
                       "este juego")


ETAPAS = {"kit": etapa_kit, "reescribir": etapa_reescribir,
          "encontrar": etapa_encontrar, "shaders": etapa_shaders,
          "terminar": etapa_terminar}


def _versiones_equivalentes(a, b):
    """Misma versión con otra grafía
    (r263-08.2), como versionesKitEquivalentes
    de la app: la raíz y [kit] declarando
    «v1.2» y «1.2.0» se rechazaban como dos
    versiones aunque se enseña y se compara
    una sola. Lo no numérico solo casa
    idéntico ya sin la v inicial."""
    def canonica(v):
        texto = v.strip()
        if texto[:1] in ("v", "V"):
            resto = texto[1:].strip(" \t")
            if resto[:1].isascii() and resto[:1].isdigit():
                texto = resto
        if "+" in texto:
            cabeza, _, cola = texto.partition("+")
            if cola:
                texto = cabeza
        pre = None
        if "-" in texto:
            texto, _, crudo = texto.partition("-")
            pre = ".".join(
                (x.lstrip("0") or "0")
                if x.isascii() and x.isdigit() else x
                for x in crudo.split("."))
        partes = [
            (x.lstrip("0") or "0")
            if x.isascii() and x.isdigit() else x
            for x in texto.split(".")]
        while len(partes) > 1 and partes[-1] == "0":
            partes.pop()
        return ".".join(partes) + (
            "-" + pre if pre is not None else "")
    return canonica(a) == canonica(b)


def _tupla_version(v):
    """Versión como tupla comparable semver; None si el núcleo
    no es numérico. El prerelease/build y la v inicial que el
    .pnk local admite (2.0.0-beta, v2.0.0) daban None y el
    anti-rollback de la descarga se saltaba: un manifiesto
    viejo rebajaba el kit fijado sin decir nada, mientras
    Swift (versionMayor) sí compara prerelease."""
    # Tope de 80, el que _colocar_pnk admite y Swift
    # versionMayor exige (r142-08.11): una versión fijada
    # artesanal de miles de dígitos en kit-fijado.tsv
    # hacía morir int() con ValueError (límite de 4300
    # dígitos) y traceback, en vez de leerse no-versión
    # y seguir con la descarga/reuse.
    if not v or len(v) > 80:
        return None
    m = _RE_TUPLA_VERSION.fullmatch(v or "")
    if not m:
        return None
    # Sin truncar a 8 partes: 1.0.0.0.0.0.0.0.1 (9) salía
    # igual que 1.0.0 y la descarga vieja no se bloqueaba.
    # Ceros finales fuera (2.0 == 2.0.0), como compare_versions.
    nucleo = [int(x) for x in m.group(1).split(".")]
    while nucleo and nucleo[-1] == 0:
        nucleo.pop()
    if m.group(2) is None:
        return (tuple(nucleo), 1, ())
    # Prerelease < release; ids numéricos < alfanuméricos y
    # por valor (alpha.10 > alpha.2), como en Swift.
    pre = tuple((0, int(x), "") if x.isdigit() else (1, 0, x)
                for x in m.group(2).split("."))
    return (tuple(nucleo), 0, pre)


def _ocultar_rutas_argv(argv):
    """Tras parsear, sys.argv queda con basenames: el código de
    herramientas que se importa después no necesita las rutas
    del jugador (claves/firmware/kit/juego) y cualquier error
    que ecoe argv no debe enseñar dónde están."""
    con_ruta = {"--juego", "--pack", "--trabajo", "--herramientas",
                "--claves", "--firmware", "--kit-local"}
    # Entero, no argv[:-1]: un --kit-local=/ruta como último
    # argumento quedaba sin ocultar y cualquier error que
    # ecoara argv enseñaba la ruta del jugador.
    for i, arg in enumerate(argv):
        if arg in con_ruta and i + 1 < len(argv):
            argv[i + 1] = Path(argv[i + 1]).name or "ruta"
        elif "=" in arg and arg.split("=", 1)[0] in con_ruta:
            clave, valor = arg.split("=", 1)
            argv[i] = f"{clave}={Path(valor).name or 'ruta'}"


class _ArgumentosEtapa(argparse.ArgumentParser):
    # r208-08.1: el error de argparse salía en inglés y con
    # código 2, el mismo con el que etapa_kit pide permiso de
    # descarga: un argumento mal pasado se leía como «sin kit
    # y sin permiso» y salía la tarjeta de permiso en vez del
    # fallo. Error de argumentos = 1, en español y sin ecoar
    # valores (pueden traer rutas del jugador).
    def error(self, message):
        print("[RED] argumentos de la etapa no válidos "
              "(etapa y rutas obligatorias: --title --juego "
              "--pack --trabajo --herramientas)",
              file=sys.stderr, flush=True)
        self.exit(1)


def main():
    # Sin abreviaturas (r215-08.8): argparse aceptaba
    # --jue/--pac por prefijo y _ocultar_rutas_argv solo
    # reconoce los nombres enteros, así que la ruta del
    # jugador quedaba en sys.argv para el código de
    # herramientas importado después. El backend C pasa
    # siempre los nombres completos.
    ap = _ArgumentosEtapa(
        description="Packer iOS (gemelo de pack_android.py)",
        allow_abbrev=False)
    ap.add_argument("etapa", choices=sorted(ETAPAS))
    ap.add_argument("--title", required=True)
    ap.add_argument("--juego", required=True)
    ap.add_argument("--pack", required=True)
    ap.add_argument("--trabajo", required=True)
    ap.add_argument("--herramientas", required=True)
    ap.add_argument("--claves")
    ap.add_argument("--firmware")
    ap.add_argument("--permiso", type=int, default=0, choices=(0, 1, 2))
    ap.add_argument("--kit-local")
    a = ap.parse_args()
    _ocultar_rutas_argv(sys.argv)
    if not all((a.juego, a.pack, a.trabajo, a.herramientas)):
        # Ruta vacía = cwd: la etapa escribía el pack/trabajo
        # donde estuviera el proceso, no donde se le pidió.
        print("[RED] faltan rutas de la etapa", file=sys.stderr)
        return 1
    a.title = _titulo_ascii(a.title) or ""
    if not _RE_TITULO16.fullmatch(a.title):
        # Sin el valor crudo: un salto en el argumento forjaba
        # líneas progress/[RED] en el log que lee el vigilante.
        print("[RED] title ID no válido (se esperan 16 hex)", file=sys.stderr)
        return 1
    try:
        try:
            _cerrojos_build(a)
            return ETAPAS[a.etapa](a)
        finally:
            _soltar_cerrojos_build()
    except Error as e:
        print("[RED] " + _sanear_motivo(str(e), 600), file=sys.stderr,
              flush=True)
        return 1
    except KeyboardInterrupt:
        print("[RED] cancelado", file=sys.stderr, flush=True)
        return 130
    except OSError as e:
        # Disco lleno en cualquier etapa: motivo en español y
        # accionable, no un traceback con el errno en inglés.
        if _es_sin_espacio(e):
            print("[RED] no hay espacio libre en el iPhone para "
                  "construir: libera espacio y vuelve a construir",
                  file=sys.stderr, flush=True)
            return 1
        import traceback
        traceback.print_exc()
        detalle = _sanear_motivo(str(e))
        print(f"[RED] la etapa paró ({type(e).__name__}): {detalle}",
              file=sys.stderr, flush=True)
        return 1
    except Exception as e:  # motivo veraz, nunca éxito fingido
        import traceback
        traceback.print_exc()
        detalle = _sanear_motivo(str(e))
        print(f"[RED] la etapa paró ({type(e).__name__}): {detalle}",
              file=sys.stderr, flush=True)
        return 1


if __name__ == "__main__":
    sys.exit(main())
