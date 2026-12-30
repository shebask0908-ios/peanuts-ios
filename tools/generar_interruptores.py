#!/usr/bin/env python3
"""Genera interruptores.json desde el upstream fijado (r85).

Uso: python3 tools/generar_interruptores.py [ruta-a-peanuts-native]
Salida: ios/PeanutsIOS/interruptores.json
Fuentes: peanuts-docs/reference/advanced_settings.tsv (nivel,
área, etiqueta, tipo, opciones, defecto, ámbito, aviso) y
env_switches.tsv (significado), una fila por interruptor en
ambos. Como catalogo.json (r40), el JSON no viaja en ci-repo
(354.271 B: el repo pasaba de 16 MiB en r84); CI lo genera del
upstream fijado y en local se regenera igual. La salida es
byte a byte la que viajaba antes (indent=1, sin salto final):
mismo contenido, mismo orden, misma paridad.
Una fila mala para la generación en vez de viajar al iPhone:
duplicados, filas sin pareja entre los dos TSV, columnas de
más/menos o valores que el editor Swift perdería en silencio
(nivel/tipo/ámbito desconocidos) no se escriben.
"""
import json
import os
import pathlib
import re
import stat
import sys
import tempfile

raiz = pathlib.Path(__file__).resolve().parent.parent
if len(sys.argv) > 2 or (len(sys.argv) == 2
                         and (not sys.argv[1]
                              or sys.argv[1].startswith("-"))):
    # r92: '' era Path('.'), como en generar_catalogo.
    sys.exit("uso: python3 tools/generar_interruptores.py "
             "[ruta-a-peanuts-native]")
upstream = (pathlib.Path(sys.argv[1]) if len(sys.argv) == 2
            else raiz / "upstream" / "peanuts-native")
referencia = upstream / "peanuts-docs" / "reference"
for carpeta in (upstream / "peanuts-docs", referencia):
    if carpeta.is_symlink():
        sys.exit(f"{carpeta}: symlink no admitido en "
                 "interruptores")
if not referencia.is_dir():
    sys.exit(f"No existe {referencia}; clona primero "
             "igawa6/peanuts-native")

CABECERA_ADV = ["name", "tier", "area", "label", "try_if",
                "type", "choices", "default", "scope", "warn",
                "owner", "profile_key", "games", "fixes",
                "reason"]
CABECERA_ENV = ["name", "class", "meaning", "epoch",
                "old_default", "retire_by"]
NIVELES = {"friendly", "advanced", "developer", "internal"}
TIPOS = {"toggle", "choice", "number", "text"}
AMBITOS = {"both", "game"}
# r108-3: areas/etiquetas que Interruptores.swift sabe decir
# en espanol (areaEs/etiquetasEs); una nueva viajaria en
# ingles crudo a la interfaz con CI verde. Etiqueta vacia es
# lo normal (644/662) y se admite.
AREAS = {"Diagnostics", "Graphics", "Game", "Performance",
         "Memory", "Packing", "Input", "Audio"}
ETIQUETAS = {"", "Frame rate cap", "Game language",
             "Frame generation floor", "RAM saver",
             "Motion sensitivity", "GPU timing", "Rumble",
             "Classic render passes", "GPU driver",
             "Texture cache limit", "Memory pressure guard",
             "Instanced draws", "Mesh prepass workaround",
             "Background pipelines", "Soft textures",
             "Soft texture levels", "Full vegetation"}


def leer_tsv(ruta):
    # Como generar_catalogo.leer_texto: abrir y leer con tope
    # en la misma operación (O_NOFOLLOW/O_NONBLOCK: symlink o
    # FIFO plantado no se sigue ni cuelga), UTF-8 estricto con
    # BOM inicial tolerado, y solo \r/\n parten filas (con
    # splitlines, un U+2028 partía la fila y el resto se
    # perdía antes de poder parar).
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_NONBLOCK", 0))
    except OSError as e:
        sys.exit(f"{ruta}: no se pudo leer: {e.strerror or e}")
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            sys.exit(f"{ruta}: no es un archivo regular")
        trozos, total = [], 0
        while True:
            trozo = os.read(fd, 65536)
            if not trozo:
                break
            total += len(trozo)
            if total > 16 << 20:
                sys.exit(f"{ruta}: pasa de 16 MiB; no es la "
                         "referencia del upstream")
            trozos.append(trozo)
    except OSError as e:
        sys.exit(f"{ruta}: no se pudo leer: {e.strerror or e}")
    finally:
        os.close(fd)
    try:
        texto = b"".join(trozos).decode("utf-8-sig")
    except UnicodeDecodeError as e:
        sys.exit(f"{ruta}: no es UTF-8 válido: {e}")
    lineas = re.split(r"\r\n|\r|\n", texto)
    if lineas and lineas[-1] == "":
        lineas.pop()
    return lineas


def _corto(valor):
    # r117-3: como r117-2 en generar_catalogo: el error
    # volcaba el campo entero con !r (el TSV admite
    # 16 MiB) y opciones/nombre/nivel/... igual.
    # r122-10: repr() entero (campo de 16 MiB o lista de
    # miles) antes de cortar a 120; cortar la fuente.
    if isinstance(valor, (str, bytes)):
        valor = valor[:140]
    elif isinstance(valor, (list, tuple, set)):
        valor = [str(x)[:40] for x in list(valor)[:5]]
    r = repr(valor)
    return r if len(r) <= 120 else r[:117] + "..."


def sin_controles(ruta, clave, valor):
    # La lista común de invisibles/bidi de generar_catalogo:
    # una etiqueta o significado con eso se pinta torcido o
    # falsifica otra fila en el editor.
    if any(ord(c) < 32 or 127 <= ord(c) <= 159
           or ord(c) in (0x00ad, 0x034f, 0x061c, 0x115f,
                         0x1160, 0x17b4, 0x17b5, 0x180e,
                         0x2028, 0x2029, 0x2060, 0x3164,
                         0xfeff, 0xffa0, 0xe0001)
           or 0x180b <= ord(c) <= 0x180d
           or 0x200b <= ord(c) <= 0x200f
           or 0x202a <= ord(c) <= 0x202e
           or 0x2061 <= ord(c) <= 0x2064
           or 0x2066 <= ord(c) <= 0x2069
           or 0x206a <= ord(c) <= 0x206f
           or 0xfff9 <= ord(c) <= 0xfffb
           or 0xe0020 <= ord(c) <= 0xe007f for c in valor):
        sys.exit(f"{ruta}: {clave} con controles o bidi: "
                 f"{_corto(valor)}")
    return valor


def acotado(ruta, clave, valor, tope):
    # r114-4: pruebaSi/aviso/defecto/significado/opciones
    # se miraban contra controles/bidi pero sin cota de
    # longitud (como acotado de generar_catalogo): los TSV
    # admiten 16 MiB y un campo enorme viajaba entero a
    # interruptores.json y al editor/buscador Swift, que
    # los pinta y concatena sin textoAcotado. Topes muy por
    # encima de los reales (frases de una linea).
    if len(valor.encode("utf-8")) > tope:
        sys.exit(f"{ruta}: {clave} pasa de {tope} bytes; "
                 "no es la referencia del upstream")
    return valor


def filas(ruta, cabecera, min_cols, comentarios=False):
    lineas = leer_tsv(ruta)
    salida = []
    for numero, linea in enumerate(lineas, 1):
        if linea.startswith("#"):
            if comentarios and not salida:
                continue
            # r116-6: un comentario entre filas caia en
            # el conteo de columnas o en «nombre no
            # valido» segun sus tabuladores, sin decir
            # que es un comentario en sitio no admitido:
            # si el upstream anade uno de seccion a mitad
            # de tabla, la generacion paraba con causa
            # falsa. Se nombra el caso.
            sys.exit(
                f"{ruta}:{numero}: comentario en sitio "
                "no admitido ("
                + ("solo antes de la cabecera"
                   if comentarios else
                   "este TSV no admite comentarios")
                + f"): {linea[:80]!r}")
        if not linea:
            sys.exit(f"{ruta}:{numero}: línea vacía (fila "
                     "perdida en silencio)")
        columnas = linea.split("\t")
        if not salida:
            if columnas != cabecera:
                # r118-4: cabecera entera al log (16 MiB)
                sys.exit(f"{ruta}: cabecera {_corto(columnas)} != "
                         f"{cabecera}")
            salida.append(columnas)
            continue
        if not min_cols <= len(columnas) <= len(cabecera):
            sys.exit(f"{ruta}:{numero}: {len(columnas)} "
                     f"columnas, esperadas "
                     f"{min_cols}..{len(cabecera)}: "
                     f"{linea[:80]!r}")
        salida.append(columnas
                      + [""] * (len(cabecera) - len(columnas)))
    if len(salida) < 2:
        sys.exit(f"{ruta}: sin filas; ¿upstream incompleto?")
    return salida[1:]


ruta_adv = referencia / "advanced_settings.tsv"
ruta_env = referencia / "env_switches.tsv"
# advanced: 15 columnas exactas (los tabuladores finales de
# owner/profile_key/games/fixes/reason viajan en el TSV).
# env: 3..6 (epoch/old_default/retire_by vacíos se omiten al
# final en 656 de 662 filas); más de 6 = tabulador dentro del
# significado, que desplazaría el resto sin decirlo.
adv = filas(ruta_adv, CABECERA_ADV, len(CABECERA_ADV),
            comentarios=True)
env = filas(ruta_env, CABECERA_ENV, 3)

significados = {}
for columnas in env:
    nombre, significado = columnas[0], columnas[2]
    # r114-5: el nombre de advanced se valida con regex y
    # el de env no: solo era clave y, sin pareja, se
    # imprimia crudo en el error «filas sin pareja» (un
    # nombre con controles/bidi/ANSI inyectaba texto en el
    # log de CI). Misma forma en los dos TSV.
    if not re.fullmatch(r"[A-Z][A-Z0-9_]{0,127}(<n>)?", nombre):  # r118-4 nombre con cota
        sys.exit(f"{ruta_env}: nombre no válido {_corto(nombre)}")
    if nombre in significados:
        sys.exit(f"{ruta_env}: nombre repetido {nombre}")
    if not significado:
        sys.exit(f"{ruta_env}: {nombre} sin significado")
    significados[nombre] = acotado(
        ruta_env, nombre,
        sin_controles(ruta_env, nombre, significado), 4096)

interruptores, vistos = [], set()
for columnas in adv:
    (nombre, nivel, area, etiqueta, prueba_si, tipo,
     opciones, defecto, ambito, aviso) = columnas[:10]
    if not re.fullmatch(r"[A-Z][A-Z0-9_]{0,127}(<n>)?", nombre):  # r118-4 nombre con cota
        sys.exit(f"{ruta_adv}: nombre no válido {_corto(nombre)}")
    if nombre in vistos:
        sys.exit(f"{ruta_adv}: nombre repetido {nombre}")
    vistos.add(nombre)
    if nivel not in NIVELES:
        # Nivel desconocido: el editor lo esconde de todos los
        # grupos sin decirlo; para aquí y se actualiza la UI.
        sys.exit(f"{ruta_adv}: {nombre} nivel {_corto(nivel)} no "
                 f"conocido {sorted(NIVELES)}")
    if tipo not in TIPOS:
        sys.exit(f"{ruta_adv}: {nombre} tipo {_corto(tipo)} no "
                 f"conocido {sorted(TIPOS)}")
    if ambito not in AMBITOS:
        # Ámbito desconocido se leería como «both» y un
        # interruptor solo de juego se fijaría global.
        sys.exit(f"{ruta_adv}: {nombre} ámbito {_corto(ambito)} "
                 f"no conocido {sorted(AMBITOS)}")
    if area not in AREAS:  # r108-3, incluye area vacia
        sys.exit(f"{ruta_adv}: {nombre} área {_corto(area)} no "
                 f"conocida {sorted(AREAS)} (traducir en "
                 "Interruptores.swift y anadirla aqui)")
    if etiqueta not in ETIQUETAS:
        sys.exit(f"{ruta_adv}: {nombre} etiqueta "
                 f"{_corto(etiqueta)} no conocida (traducir en "
                 "Interruptores.swift y anadirla aqui)")
    lista_opciones = opciones.split("|") if opciones else []
    # r118-4: cada opcion acotada a 1024, pero el
    # numero no: miles de opciones viajaban al picker.
    if len(lista_opciones) > 256:
        sys.exit(f"{ruta_adv}: {nombre} mas de 256 opciones")
    if any(not opcion for opcion in lista_opciones):
        sys.exit(f"{ruta_adv}: {nombre} opciones con hueco "
                 f"vacío {_corto(opciones)}")
    # r108-6: defecto es texto descriptivo del original
    # («1 level», «30 fps», «Measured from free memory» en
    # los reales), no un valor de opciones/rango: no se casa
    # contra tipo/opciones porque no es casable, y en Swift
    # solo se decodifica (no se ensena). Informativo.
    # Estructura tipo/opciones (r97): un choice sin opciones
    # dejaba el editor sin nada que elegir y opciones
    # repetidas duplicaban la fila del picker; el defecto y
    # las opciones de toggle/number son texto/rango del
    # original (r96) y la etiqueta vacía es lo normal
    # (644/662), eso no se toca.
    if tipo == "choice" and not lista_opciones:
        sys.exit(f"{ruta_adv}: {nombre} choice sin opciones")
    if len(set(lista_opciones)) != len(lista_opciones):
        sys.exit(f"{ruta_adv}: {nombre} opciones repetidas "
                 f"{_corto(opciones)}")
    # Dentro de cada opción (r98): toggle/choice llevan
    # «etiqueta=valor;etiqueta=valor» (los 4 reales) y
    # number «rango|v1,v2,…» (los 3 reales); la comprobación
    # de arriba solo veía los trozos por «|», así que
    # «Off=0;Off=1», «Off=0;On=0» o «Off;On» generaban rc=0
    # y el picker no podía distinguir qué valor elige.
    if tipo in ("choice", "toggle") and lista_opciones:
        entradas = [e for opcion in lista_opciones
                    for e in opcion.split(";")]
        pares = [e.split("=", 1) for e in entradas]
        if any(len(par) != 2 or not par[0] or not par[1]
               for par in pares) \
                or len({par[0] for par in pares}) != len(pares) \
                or len({par[1] for par in pares}) != len(pares):
            sys.exit(f"{ruta_adv}: {nombre} opciones "
                     f"etiqueta=valor repetidas o mal "
                     f"formadas {_corto(opciones)}")
    # Rango de number y opciones de text (r99): solo se
    # miraba que hubiera dos trozos con valores únicos de
    # texto, así que «120..0 fps|999», «cero..mucho|a,b» o
    # «030,30» generaban rc=0 y el slider del editor no
    # puede representar ese rango; y un text con opciones
    # viajaba con una lista que su campo no usa. Los 3
    # number reales son rango creciente con valores
    # dentro y ordenados; text real nunca trae opciones.
    if tipo == "text" and lista_opciones:
        sys.exit(f"{ruta_adv}: {nombre} text con opciones "
                 f"{_corto(opciones)}")
    if tipo == "number":
        valores = lista_opciones[1].split(",") \
            if len(lista_opciones) == 2 else []
        rango = re.fullmatch(
            r"([0-9]{1,9})\.\.([0-9]{1,9}) \S+",
            lista_opciones[0]) if len(lista_opciones) == 2 \
            else None
        numeros = [int(valor) for valor in valores
                   if re.fullmatch(r"[0-9]{1,9}", valor)]
        if not rango or len(numeros) != len(valores) \
                or not numeros \
                or int(rango.group(1)) >= int(rango.group(2)) \
                or numeros != sorted(set(numeros)) \
                or numeros[0] < int(rango.group(1)) \
                or numeros[-1] > int(rango.group(2)):
            sys.exit(f"{ruta_adv}: {nombre} opciones de "
                     f"number sin rango|valores únicos "
                     f"dentro del rango {_corto(opciones)}")
    if nombre not in significados:
        sys.exit(f"{nombre}: en advanced_settings.tsv pero "
                 "sin fila en env_switches.tsv")
    interruptores.append({
        "nombre": nombre,
        "nivel": nivel,
        "area": sin_controles(ruta_adv, nombre, area),
        "etiqueta": sin_controles(ruta_adv, nombre, etiqueta),
        "pruebaSi": acotado(
            ruta_adv, nombre,
            sin_controles(ruta_adv, nombre, prueba_si), 4096),
        "tipo": tipo,
        "opciones": [acotado(
            ruta_adv, nombre,
            sin_controles(ruta_adv, nombre, opcion), 1024)
            for opcion in lista_opciones],
        "defecto": acotado(
            ruta_adv, nombre,
            sin_controles(ruta_adv, nombre, defecto), 1024),
        "ambito": ambito,
        "aviso": acotado(
            ruta_adv, nombre,
            sin_controles(ruta_adv, nombre, aviso), 4096),
        "significado": significados[nombre],
    })
sin_pareja = sorted(set(significados) - vistos)
if sin_pareja:
    sys.exit(f"{ruta_env}: filas sin pareja en "
             f"advanced_settings.tsv: "
             f"{', '.join(sin_pareja[:10])}"
             f"{'...' if len(sin_pareja) > 10 else ''} "
             f"(total {len(sin_pareja)})")  # r118-4
if len(interruptores) < 600:
    sys.exit(f"solo {len(interruptores)} interruptores: "
             "¿upstream incompleto?")

salida = raiz / "ios" / "PeanutsIOS" / "interruptores.json"
# Cerrojo y ancestros (r93), como generar_catalogo: sin
# cerrojo el parcial caia en la subida de preparar, y con
# ios/ o PeanutsIOS enlazados se escribia fuera del arbol
# con rc 0 (probado en sandbox).
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from ci_reunir_motor import _bloquear  # noqa: E402
_bloquear()
for _carpeta in (raiz / "ios", salida.parent):
    if _carpeta.is_symlink():
        sys.exit(f"{_carpeta}: symlink no admitido en "
                 "interruptores")
# Parcial único por ejecución y replace atómico, como
# generar_catalogo: dos generadores en marcha no se pisan y
# un fallo no deja el JSON a medias en el bundle.
parcial = None
try:
    fd, ruta_parcial = tempfile.mkstemp(
        dir=salida.parent, prefix=salida.name + ".parcial-",
        suffix=".tmp")
    parcial = pathlib.Path(ruta_parcial)
    os.fchmod(fd, 0o644)
    with os.fdopen(fd, "w", encoding="utf-8",
                   newline="\n") as f:
        f.write(json.dumps(interruptores,
                           ensure_ascii=False, indent=1))
        f.flush()  # r112-6, como generar_catalogo
        os.fsync(f.fileno())
    parcial.replace(salida)
    _fd_dir = os.open(salida.parent, os.O_RDONLY)
    try:
        os.fsync(_fd_dir)
    finally:
        os.close(_fd_dir)
except OSError as e:
    if parcial is not None:
        try:
            parcial.unlink()
        except OSError:
            pass
    sys.exit(f"{salida}: no se pudo escribir: "
             f"{e.strerror or e}")
finally:
    # r242 (09-1): un fallo no-OSError (cancelar, dumps)
    # dejaba el parcial huerfano en ios/PeanutsIOS/ y
    # preparar lo veia como extra hasta borrarlo a mano;
    # tras el replace la ruta ya no existe (missing_ok).
    if parcial is not None:
        try:
            parcial.unlink(missing_ok=True)
        except OSError:
            pass
print(f"{len(interruptores)} interruptores -> {salida}")
