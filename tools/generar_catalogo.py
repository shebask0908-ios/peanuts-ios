#!/usr/bin/env python3
"""Genera el catálogo iOS desde los perfiles games/<titleID>/game.tsv de Peanuts Native.

Uso: python3 tools/generar_catalogo.py [ruta-a-peanuts-native]
Salida: ios/PeanutsIOS/catalogo.json
Solo lee metadatos del perfil (nombre, title ID, versiones y los
datos de perfil que la UI iOS consume: defecto de fps/variante,
modos y topes de fps, plan de aspecto, aspectos de cámara,
escenas 3D, UI a otra forma y la fila local_play de Peanuts
Local); ningún archivo de juego.
La validación de cada fila es la de app/build.gradle del
original (fpsModesOf, fpsLimitMaxOf, aspectPlanOf, sceneOf…):
una fila mala para la generación en vez de viajar al iPhone.
Solo se escriben los campos con valor: el lector Swift da el
defecto del original a los ausentes.
"""
import json
import os
import pathlib
import re
import stat
import sys
import tempfile
import unicodedata

raiz = pathlib.Path(__file__).resolve().parent.parent
if len(sys.argv) > 2 or (len(sys.argv) == 2
                         and (not sys.argv[1]
                              or sys.argv[1].startswith("-"))):
    # r92: '' era Path('.') — una variable vacia en un script
    # leia el upstream del CWD en vez de parar.
    sys.exit("uso: python3 tools/generar_catalogo.py [ruta-a-peanuts-native]")
upstream = pathlib.Path(sys.argv[1]) if len(sys.argv) == 2 else raiz / "upstream" / "peanuts-native"
games = upstream / "games"
if games.is_symlink():
    # games/ enlazada: los perfiles salían de otra
    # carpeta sin decirlo, mientras una carpeta de
    # juego enlazada para la generación (r37 nombrado).
    sys.exit(f"{games}: symlink no admitido en el catálogo")
if not games.is_dir():
    sys.exit(f"No existe {games}; clona primero igawa6/peanuts-native")

ASPECT_KINDS = {"ratio_f32", "width_movz", "width_u32", "area_width_u32",
                "area_height_u32", "nop", "ratio_fmov", "ratio_movz",
                "ratio_movk"}


def _corto(valor):
    # r118-1: quedaban reprs enteros fuera de acotado/
    # entero/sin_controles (linea >7 campos, colaborador,
    # candidato aspect, filas locker/recommend/variant...):
    # un campo de MB inundaba el log igual que r117-2.
    # r117-2: los errores de acotado/entero/sin_controles
    # volcaban el campo entero con !r: un campo de
    # 100 KB (el TSV admite 16 MiB) inundaba el log de
    # CI justo al nombrar la fila mala. Repr acotado.
    # r122-10: repr() entero (campo de 16 MiB o lista de
    # miles) antes de cortar a 120; cortar la fuente.
    if isinstance(valor, (str, bytes)):
        valor = valor[:140]
    elif isinstance(valor, (list, tuple, set)):
        valor = [str(x)[:40] for x in list(valor)[:5]]
    r = repr(valor)
    return r if len(r) <= 120 else r[:117] + "..."


def acotado(tsv, clave, valor, maximo):
    # El lector Swift recorta en silencio (textoAcotado,
    # prefix): un valor que no cabe para la generación,
    # como la escena muerta de r27, en vez de viajar
    # truncado o desaparecer en el iPhone (r28).
    if len(valor.encode("utf-8")) > maximo:
        sys.exit(f"{tsv}: {clave} pasa de {maximo} bytes: {_corto(valor)}")
    return valor


def entero(tsv, clave, valor, validos):
    # Tope de longitud antes de int(), como la versión
    # de build en r31: un fps_limit de miles de dígitos
    # paraba con traceback de Python (límite de dígitos
    # de int) en vez de con el mensaje de fila mala (r32).
    if (len(valor) > 3 or not re.fullmatch(r"[0-9]+", valor)
            or int(valor) not in validos):
        sys.exit(f"{tsv}: {clave} no válido: {_corto(valor)}")
    return int(valor)


def sin_controles(tsv, clave, valor):
    # Como el nombre: una etiqueta o versión con controles
    # o bidi se pinta torcida en los pickers y puede
    # disfrazar otra fila; para la generación (r29).
    # También marcas de dirección, separadores de
    # línea/párrafo y BOM interior: splitlines partía
    # la fila por U+2028 y el resto se perdía o salía
    # como otra fila (r36).
    # La lista común de invisibles/bidi de r50 (la de
    # pack_ios._sin_controles y KitsPnk.textoFicha): aquí
    # faltaban el ALM U+061C, los tags U+E0001/E0020-E007F
    # (texto ASCII invisible), U+2061-2064, U+206A-206F,
    # CGJ, rellenos y anotación interlineal, y un nombre,
    # aka o etiqueta con eso viajaba al catálogo y
    # falsificaba la ficha en la UI igual que en el kit
    # (r51). U+FE00-FE0F fuera a propósito, como en r50.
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
        sys.exit(f"{tsv}: {clave} con controles o bidi: {_corto(valor)}")
    return valor


def lineas_tsv(texto):
    # Solo \r/\n como readLines del original:
    # splitlines también parte por U+2028/U+2029 y
    # demás separadores Unicode, y la segunda mitad
    # de la fila se perdía antes de que sin_controles
    # pudiera parar la generación (r36).
    return re.split(r"\r\n|\r|\n", texto)


class _PasaDeTope(Exception):
    pass


def leer_bytes_acotado(ruta, maximo):
    # Abrir y leer con tope en la misma operación: el
    # stat+read_text de antes dejaba una ventana en la
    # que el archivo crecía sin tope, se cambiaba por un
    # symlink o por un FIFO que colgaba la generación
    # (r35). O_NOFOLLOW: los llamadores ya rechazan el
    # enlace; si aparece entre la comprobación y aquí,
    # no se sigue. O_NONBLOCK: un FIFO no bloquea al
    # abrir y el fstat lo rechaza por no regular.
    banderas = os.O_RDONLY
    banderas |= getattr(os, "O_NOFOLLOW", 0)
    banderas |= getattr(os, "O_NONBLOCK", 0)
    fd = os.open(ruta, banderas)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise OSError("no es un archivo regular")
        trozos = []
        total = 0
        while True:
            trozo = os.read(fd, 65536)
            if not trozo:
                break
            total += len(trozo)
            if total > maximo:
                raise _PasaDeTope
            trozos.append(trozo)
        return b"".join(trozos)
    finally:
        os.close(fd)


def leer_texto(ruta):
    # UTF-8 estricto: con errors="replace" un nombre o
    # etiqueta corrupta viajaba al iPhone con el carácter
    # de reemplazo en vez de parar aquí (r29).
    # Tope de tamaño al cargar: un game.tsv o games.tsv
    # de gigas (upstream tocado) se cargaba entero en
    # memoria; el mayor real son 21 KB (r32).
    try:
        # utf-8-sig: un BOM al principio (editor de
        # Windows) dejaba la primera fila sin reconocer
        # —«\ufeffname» no es name y el juego salía con
        # el title ID por nombre, o games.tsv paraba con
        # title ID no válido— en silencio o con un
        # mensaje que no nombraba el BOM (r36).
        return leer_bytes_acotado(ruta, 16 << 20).decode(
            "utf-8-sig")
    except _PasaDeTope:
        sys.exit(f"{ruta}: pasa de 16 MiB; no es un perfil")
    except UnicodeDecodeError as e:
        sys.exit(f"{ruta}: no es UTF-8 válido: {e}")
    except OSError as e:
        # Desaparece o sin permiso al abrir/leer: mensaje
        # limpio, no traceback (r33; misma clase que
        # r31/r32 venían cerrando).
        sys.exit(f"{ruta}: no se pudo leer: {e.strerror or e}")


def archivo_contiene(ruta, patron):
    # patches.py/tsv del perfil: solo se busca la marca
    # del paso entero. Sin permiso o desaparecido entre
    # el stat y la lectura paraba con traceback; y un
    # symlink o un archivo enorme no cuentan, como antes
    # (r33).
    try:
        if ruta.is_symlink() or not ruta.is_file():
            return False
        # Sin utf-8-sig: el File.text del original no
        # quita el BOM y un FRAME_STEP/step_ tras él no
        # casa su ^; aquí casaba (r57).
        return re.search(
            patron,
            leer_bytes_acotado(ruta, 16 << 20).decode(
                "utf-8", errors="replace")) is not None
    except _PasaDeTope:
        return False
    except OSError as e:
        sys.exit(f"{ruta}: no se pudo leer: {e.strerror or e}")


# release/games.tsv entero, como games_catalog.py del
# original: nombre del jugador, celda de actualización
# (display cuando el perfil no lo trae), companion, since
# y colaboradores, además del aka de la columna 7. Antes
# solo se leía el aka y solo se validaban las filas con
# aka: una fila repetida o con title ID malo sin aka
# pasaba, y «Juegos con perfil» no podía enseñar
# companion, nuevo en esta versión ni el nombre que el
# jugador conoce (r30). Sin el archivo, el catálogo sale
# solo con perfiles, como antes.
filas_catalogo = {}
if (upstream / "release").is_symlink():
    sys.exit(f"{upstream / 'release'}: symlink no admitido "
             "en el catálogo")
if (upstream / "release").exists() \
        and not (upstream / "release").is_dir():
    # release archivo: games.tsv/aspect/VERSION no
    # existían bajo él y el catálogo salía sin
    # companion/nuevo/aka ni aviso «sin probar» en
    # silencio, como games.tsv carpeta en r34 (r73).
    sys.exit(f"{upstream / 'release'}: existe y no es una carpeta")
games_tsv = upstream / "release" / "games.tsv"
if games_tsv.is_symlink():
    sys.exit(f"{games_tsv}: symlink no admitido en el catálogo")
if games_tsv.exists() and not games_tsv.is_file():
    # Una carpeta/FIFO con ese nombre se ignoraba en
    # silencio y el catálogo salía sin companion/nuevo/
    # aka como si no hubiera games.tsv (r34).
    sys.exit(f"{games_tsv}: existe y no es un archivo")
if games_tsv.is_file():
    for linea in lineas_tsv(leer_texto(games_tsv)):
        if not linea.strip() or linea.startswith("#"):
            continue
        crudos = linea.split("\t")
        if len(crudos) > 7 and any(c.strip() for c in crudos[7:]):
            # Más de 7 campos se truncaba en silencio
            # y el aka con tabulador perdía el resto
            # (r42): fila mala, para como el resto.
            # Tabuladores finales vacíos no cuentan.
            sys.exit(f"{games_tsv}: más de 7 campos: {_corto(linea)}")
        campos = (crudos + [""] * 6)[:7]
        # Validar antes de subir: upper() expande la
        # ligadura «ﬀ» a «FF» y un title_id de 15
        # caracteres fabricaba el hex de 16 de otro
        # juego, que el original (clave tal cual) no
        # casa con ningún perfil (r53).
        if not re.fullmatch(r"[0-9A-Fa-f]{16}",
                            campos[0].strip()):
            sys.exit(f"{games_tsv}: title ID no válido: {_corto(campos[0])}")
        title_id = campos[0].strip().upper()
        if title_id in filas_catalogo:
            sys.exit(f"{games_tsv}: title ID repetido: {title_id}")
        nombre_jugador = campos[1].strip()
        if nombre_jugador:
            acotado(games_tsv, "nombre", nombre_jugador, 256)
            sin_controles(games_tsv, "nombre", nombre_jugador)
        actualizacion = campos[2].strip()
        acotado(games_tsv, "actualización", actualizacion, 64)
        sin_controles(games_tsv, "actualización", actualizacion)
        companion = campos[3].strip().casefold()
        if companion not in ("", "yes", "no"):
            sys.exit(f"{games_tsv}: companion no válido: {_corto(campos[3])}")
        since = campos[4].strip()
        if since and (len(since) > 32 or not re.fullmatch(
                r"[0-9]+(?:\.[0-9]+){1,3}", since)):
            sys.exit(f"{games_tsv}: since no válido: {_corto(since)}")
        colaboradores = []
        vistos_colaboradores = set()
        for colaborador in campos[5].split(","):
            colaborador = colaborador.strip()
            if not colaborador:
                continue
            if not re.fullmatch(r"[A-Za-z0-9-]{1,39}", colaborador):
                sys.exit(f"{games_tsv}: colaborador no válido: "
                         f"{_corto(colaborador)}")
            # GitHub no distingue caja: «Foo» y «foo» son
            # la misma cuenta y salían dos veces en
            # «Traído por» (r31).
            # Conjunto visto, no reconstruir el set por
            # elemento: games.tsv admite 16 MiB y cientos
            # de miles de nombres cortos hacían el dedup
            # cuadrático y colgaban la generación antes
            # del tope de únicos (r33). Y el tope se
            # comprueba al pasar, sin recorrer el resto;
            # duplicados sin fin siguen colapsando.
            clave_colaborador = colaborador.casefold()
            if clave_colaborador not in vistos_colaboradores:
                vistos_colaboradores.add(clave_colaborador)
                colaboradores.append(colaborador)
                if len(colaboradores) > 32:
                    sys.exit(f"{games_tsv}: más de 32 "
                             f"colaboradores de {title_id}")
        aka = []
        vistos_aka = set()
        for nombre_aka in campos[6].split(","):
            nombre_aka = nombre_aka.strip()
            if not nombre_aka:
                continue
            acotado(games_tsv, "also known as", nombre_aka, 64)
            sin_controles(games_tsv, "also known as", nombre_aka)
            # La búsqueda pliega caja y acentos: un aka
            # repetido con otra caja no encuentra nada
            # nuevo y duplica el «también conocido como».
            # r115-8: la clave solo plegaba caja; «Pokémon»
            # y «Pokemon» viajaban como dos aka que la
            # búsqueda Swift (diacriticInsensitive) no
            # distingue. NFKD sin marcas + casefold,
            # conservando la primera grafía.
            clave_aka = "".join(
                c for c in unicodedata.normalize(
                    "NFKD", nombre_aka)
                if not unicodedata.combining(c)).casefold()
            if clave_aka not in vistos_aka:
                vistos_aka.add(clave_aka)
                aka.append(nombre_aka)
                if len(aka) > 16:
                    sys.exit(f"{games_tsv}: más de 16 aka "
                             f"de {title_id}")
        filas_catalogo[title_id] = {
            "nombre": nombre_jugador,
            "actualizacion": actualizacion,
            "companion": companion == "yes",
            "since": since,
            "colaboradores": colaboradores,
            "aka": aka,
        }

# Planes de aspecto corridos en un dispositivo
# (release/aspect-tested.tsv, aspectUntestedOf del
# original): sin esta lista «Forma de la pantalla»
# se ofrecía sin el aviso «sin probar» en 35 de los
# 39 juegos con plan (r71).
aspect_probados = set()
aspect_tsv = upstream / "release" / "aspect-tested.tsv"
if aspect_tsv.is_symlink():
    sys.exit(f"{aspect_tsv}: symlink no admitido en el catálogo")
if aspect_tsv.exists() and not aspect_tsv.is_file():
    # Carpeta/FIFO: se ignoraba y todo plan salía
    # «sin probar» como si no hubiera lista, el
    # gemelo de games.tsv/VERSION en r34 (r73).
    sys.exit(f"{aspect_tsv}: existe y no es un archivo")
if aspect_tsv.is_file():
    for _nlinea, linea in enumerate(
            lineas_tsv(leer_texto(aspect_tsv)), 1):
        if linea.strip() and not linea.startswith("#"):
            # Validar hex16 antes de upper(), como
            # games.tsv (r53): strip()/upper() Unicode
            # fabricaba un ID («ﬀ» -> FF, NBSP fuera)
            # y quitaba el aviso «sin probar» (r72).
            campos_aspect = linea.split("\t")
            candidato = campos_aspect[0].strip(
                "".join(map(chr, range(33))))
            if not re.fullmatch(r"[0-9A-Fa-f]{16}",
                                candidato):
                # r115-9: una fila deformada se saltaba
                # en silencio y ese plan salia «sin
                # probar» sin causa visible.
                sys.exit(
                    f"{aspect_tsv}:{_nlinea}: title ID "
                    f"no válido: {_corto(candidato)}")
            # r116-5/r320: tras el title ID el original
            # admite una columna de nota libre (la fila
            # valida de la linea 6 la trae, con comas:
            # las comas son texto de la nota, no
            # separadores). La nota no viaja al catalogo;
            # solo se acota y se le quitan controles
            # para que una fila deformada siga parando
            # con causa visible en vez de contar como
            # probada en silencio. Tabuladores finales
            # vacios no cuentan.
            _nota = " ".join(
                c.strip() for c in campos_aspect[1:]
                if c.strip())
            if _nota:
                acotado(aspect_tsv,
                        f"aspect-tested nota linea {_nlinea}",
                        _nota, 512)
                sin_controles(
                    aspect_tsv,
                    f"aspect-tested nota linea {_nlinea}",
                    _nota)
            aspect_probados.add(candidato.upper())

# Versión de la app (VERSION del original): «nuevo en
# esta versión» de About es since == app_version.
version_app = ""
version_txt = upstream / "VERSION"
if version_txt.is_symlink():
    sys.exit(f"{version_txt}: symlink no admitido en el catálogo")
if version_txt.exists() and not version_txt.is_file():
    # Igual que games.tsv: VERSION carpeta se ignoraba y
    # ningún juego salía «nuevo» sin decir por qué (r34).
    sys.exit(f"{version_txt}: existe y no es un archivo")
if version_txt.is_file():
    # trim() de Java, no strip() Unicode: un NBSP
    # alrededor pasaba aquí y la versión no casa allí.
    version_app = leer_texto(version_txt).strip(
        "".join(map(chr, range(33))))
    if (len(version_app) > 32 or not re.fullmatch(
            r"[0-9]+(?:\.[0-9]+){1,3}", version_app)):
        sys.exit(f"{version_txt}: versión no válida: {_corto(version_app)}")


catalogo = []
try:
    carpetas = sorted(games.iterdir())
except OSError as e:
    # games/ sin permiso de lectura: mensaje limpio, no
    # traceback, como leer_texto desde r33 (r34).
    sys.exit(f"{games}: no se pudo listar: {e.strerror or e}")
for carpeta in carpetas:
    if carpeta.is_symlink():
        # Una carpeta de juego enlazada desaparecía en
        # silencio mientras un game.tsv enlazado para la
        # generación: mismo trato si el nombre es un
        # title ID; el resto (README y demás) se salta.
        if re.fullmatch(r"[0-9A-Fa-f]{16}", carpeta.name):
            sys.exit(f"{carpeta}: symlink no admitido en el catálogo")
        continue
    tsv = carpeta / "game.tsv"
    if tsv.is_symlink():
        sys.exit(f"{tsv}: symlink no admitido en el catálogo")
    if not tsv.is_file():
        # Una carpeta de title ID sin game.tsv (o un
        # archivo con ese nombre) desaparecía en silencio:
        # es un perfil roto, no un README (r29).
        if re.fullmatch(r"[0-9A-Fa-f]{16}", carpeta.name):
            sys.exit(f"{carpeta}: sin game.tsv legible")
        continue
    filas = {}
    for linea in lineas_tsv(leer_texto(tsv)):
        if linea.startswith("#") or "\t" not in linea:
            continue
        crudos = linea.split("\t")
        # split('\t') de Java tira los campos vacíos de
        # cola: «fps_modes\t60,30\t» y un aspect_plan con
        # tabulador final son filas válidas allí y aquí
        # paraban o no componían la cadena locker (r57).
        while len(crudos) > 1 and crudos[-1] == "":
            crudos.pop()
        # La clave tal cual, como tsvRows del original
        # (startsWith(clave + "\t")): con strip, una
        # fila « name\tX» o «fps_limit \t30» mandaba
        # aquí y no allí, y el catálogo enseñaba un
        # nombre/límite que el original no tiene (r54).
        # trim() de Java (<= U+0020), no strip() Unicode:
        # un NBSP alrededor de fps_limit se quitaba aquí
        # y en el original el valor viaja con él (fps no
        # casa) (r56).
        # aspect_plan, name y las filas locker/plan van
        # crudos: aspectPlanOf/fpsLockerOf no recortan y
        # un campo con espacios para allí (r59).
        # aspect_plan y name van crudos: aspectPlanOf no
        # recorta y una fila con espacios para allí, y
        # nameOf tampoco —«name\t Mario» ordenaba por la
        # M aquí y por el espacio allí (r58).
        campos = [crudos[0]] + [
            c if crudos[0] in ("aspect_plan", "name",
                               "fpslocker", "fps_memory",
                               "fpslocker_plan", "fps_plan",
                               "fps_plan_120",
                               # Sin recortar en el original:
                               # androidThreadTuningOf, fpsLockOf,
                               # drsFloorOf y el parche de
                               # optionsOf comparan crudo (r62).
                               "android_thread_tuning",
                               "fps_lock", "drs_floor",
                               "option_patch",
                               # shaderInputsOf compara crudo
                               # (r63).
                               "guest_spirv", "guest_vulkan")
            else c.strip("".join(map(chr, range(33))))
            for c in crudos[1:]]
        filas.setdefault(campos[0], []).append(campos)

    # Singulares repetidas con otro valor: primera()
    # se quedaba con la primera en silencio y otro
    # lector del original puede quedarse con la
    # última; perfil roto, para como el resto (r54).
    for clave in ("title_id", "fps_limit", "fps_modes",
                  "fps_limit_max", "fps_limit_min",
                  "fps_target"):
        valores = {c[1] if len(c) > 1 else ""
                   for c in filas.get(clave, [])}
        if len(valores) > 1:
            sys.exit(f"{tsv}: {clave} repetida con "
                     f"valores distintos: {_corto(sorted(valores))}")

    def primera(clave):
        rs = filas.get(clave, [])
        return rs[0][1] if rs and len(rs[0]) > 1 else ""

    # Sin subir primero (ver games.tsv): la carpeta
    # «0100ﬀ…» o la fila title_id con ligadura
    # fabricaban el title ID de otro juego (r53).
    crudo_id = primera("title_id") or carpeta.name
    if not re.fullmatch(r"[0-9A-Fa-f]{16}", crudo_id):
        sys.exit(f"{tsv}: title_id no válido: {_corto(crudo_id)}")
    title_id = crudo_id.upper()
    if not re.fullmatch(r"[0-9A-Fa-f]{16}", carpeta.name) \
            or title_id != carpeta.name.upper():
        sys.exit(f"{tsv}: title_id {title_id} != carpeta {carpeta.name}")
    # nameOf del original: collect{it[1]}.find() sin
    # cierre devuelve el primer valor «truthy» de
    # Groovy (la cadena vacía y el null de una fila
    # «name\t» no lo son; « » sí): una primera fila
    # name vacía con una segunda con texto se llama
    # como la segunda allí y aquí salía el title ID
    # (r68 lo leyó al revés; games_catalog.py sí toma
    # la primera, pero el nombre de perfil que lee la
    # biblioteca es el de build.gradle). Y la línea
    # de perfil cambia \t, \n, \ y «"» por espacio.
    nombre = next(
        (re.sub(r'[\t\n\\"]', " ", c[1])
         for c in filas.get("name", [])
         if len(c) > 1 and c[1]), title_id)
    acotado(tsv, "name", nombre, 256)
    sin_controles(tsv, "name", nombre)
    # Versiones sin repetir, en el orden del perfil: la de
    # pantalla (1.2.0) y la numérica de Switch (262144, la que
    # trae el nombre de un volcado [v262144]). Solo las que
    # esta app construye (android_builds, buildsOf del
    # original): Wonder 1.0.0, Scarlet/Violet 1.0.0 y
    # Hogwarts 1.0.0 salían «con perfil» y se construían
    # sin el aviso de versión no probada (r29).
    solo_android = []
    for campos in filas.get("android_builds", []):
        # split(/\s+/) de Groovy es ASCII: el split() de
        # Python también parte por NBSP y un
        # «v65536\u00a0v131072» entraba aquí como dos
        # builds y en el original es un nombre que
        # ninguna fila build tiene (r55).
        solo_android += re.split(
            r"[ \t\n\x0b\f\r]+",
            " ".join(campos[1:]).strip(" \t\n\x0b\f\r")) \
            if " ".join(campos[1:]).strip(
                " \t\n\x0b\f\r") else []
    conocidas = [c[1] for c in filas.get("build", []) if len(c) > 1]
    # r119-8: membresia en lista en los dos sentidos
    # (solo_android x conocidas y build x solo_android):
    # miles de filas de cada en un TSV de 16 MiB eran
    # millones de comparaciones. Conjuntos para buscar;
    # las listas quedan para el orden del error.
    conocidas_set = set(conocidas)
    solo_android_set = set(solo_android)
    for version_android in solo_android:
        if version_android not in conocidas_set:
            sys.exit(f"{tsv}: android_builds nombra "
                     f"{_corto(version_android)}, que ninguna fila "
                     f"build tiene ({_corto(' '.join(conocidas))})")
    # Builds emparejados (número, display), más nuevo
    # primero como GameCatalog.Entry del original. El
    # display es el del perfil; si falta o es «?», la
    # celda de actualización de games.tsv cuando nombra
    # una sola versión (display() de games_catalog.py):
    # antes salía «versión con perfil ?» en siete juegos
    # y Untitled Goose Game sin ninguna, aunque el
    # original enseña v458752 (r30). Sin display queda
    # "" (base sin versión) para no perder el
    # emparejamiento con su número; la UI filtra vacíos
    # al pintar y sintetiza v<n> al explicar la búsqueda.
    fila_catalogo = filas_catalogo.get(title_id, {})
    celda = fila_catalogo.get("actualizacion", "")
    builds_crudas = []
    for campos in filas.get("build", []):
        if len(campos) < 2 or not campos[1]:
            sys.exit(f"{tsv}: build sin versión: {_corto(campos)}")
        if solo_android and campos[1] not in solo_android_set:
            continue
        if not re.fullmatch(r"v[0-9]+", campos[1]):
            sys.exit(f"{tsv}: build no es v<número>: {_corto(campos[1])}")
        # Sin ceros a la izquierda, como number() del
        # original: «v007» viajaba tal cual y la copia
        # [v7] del jugador no casaba con su perfil (r31).
        if len(campos[1]) > 13:
            sys.exit(f"{tsv}: versión numérica larga: "
                     f"{_corto(campos[1])}")
        numero = str(int(campos[1][1:]))
        pantalla = campos[2] if len(campos) > 2 else ""
        if pantalla:
            sin_controles(tsv, "build versión", pantalla)
            acotado(tsv, "build versión", pantalla, 64)
        builds_crudas.append((numero, pantalla))
    # Un número repetido con otro display dejaba dos
    # versiones para el mismo build y el «por qué lo
    # encontró» enseñaba la primera que casara: es un
    # perfil roto, para como el resto (r31).
    numeros = [n for n, _ in builds_crudas]
    if len(numeros) != len(set(numeros)):
        sys.exit(f"{tsv}: build repetido: "
                 f"{_corto(' '.join(numeros))}")
    builds = []
    for numero, pantalla in builds_crudas:
        if pantalla and pantalla != "?":
            display = pantalla
        elif len(builds_crudas) == 1 and celda and "," not in celda:
            # lower() como display() del original: con
            # casefold «baſe game» también casaba (r53).
            if celda.lower().startswith("base game"):
                display = ""
            elif celda.isascii() and celda.isdigit():
                # isdigit a secas acepta «²» o dígitos
                # arábigos y salía «v²» como versión;
                # solo [0-9] es un número de build.
                display = f"v{celda}"
            else:
                display = celda
        else:
            display = ""
        if (numero, display) not in builds:
            builds.append((numero, display))
    builds.sort(key=lambda b: int(b[0]), reverse=True)
    if len(builds) > 64:
        sys.exit(f"{tsv}: más de 64 versiones")
    # Display repetido con otro número (r97): el número
    # repetido ya paraba, pero dos builds «1.0.0» viajaban
    # como versiones duplicadas y el picker no puede
    # distinguir qué build elige el jugador. La versión
    # vacía (base sin versión) sí puede repetirse: la UI
    # la filtra al pintar.
    displays = [d for _n, d in builds if d]
    if len(displays) != len(set(displays)):
        sys.exit(f"{tsv}: versión display repetida: "
                 f"{_corto(' '.join(displays))}")
    versiones = [display for _, display in builds]
    versiones_numero = [numero for numero, _ in builds]
    entrada = {"titleID": title_id, "nombre": nombre,
               "versiones": versiones}
    if versiones_numero:
        entrada["versionesNumero"] = versiones_numero
    if fila_catalogo:
        # El nombre del jugador manda en el catálogo
        # (About), el del perfil en la biblioteca: solo
        # viaja si difiere.
        if fila_catalogo["nombre"] and fila_catalogo["nombre"] != nombre:
            entrada["nombreCatalogo"] = fila_catalogo["nombre"]
        if fila_catalogo["companion"]:
            entrada["companion"] = True
        def vkey(v):
            # Tupla tal cual, como games_catalog.py: sin
            # rellenar a 4, «0.2.3.0» es posterior a
            # «0.2.3» (coming in) y no la misma versión;
            # con relleno entraba como de esta (r55).
            return tuple(int(x) for x in v.split("."))
        if version_app and fila_catalogo["since"] and vkey(
                fila_catalogo["since"]) > vkey(version_app):
            # since futuro: el original lo cuenta como
            # «coming in X», no como juego de esta
            # versión; listarlo con perfil aquí lo
            # enseñaba jugable antes de tiempo (r54).
            sys.exit(f"{games_tsv}: {title_id} since "
                     f"{fila_catalogo['since']} es posterior "
                     f"a VERSION {version_app}")
        # Igualdad numérica, no de texto: since «0.2.03»
        # es la 0.2.3 y no salía «nuevo» (r55).
        if version_app and fila_catalogo["since"] and vkey(
                fila_catalogo["since"]) == vkey(version_app):
            entrada["esNuevo"] = True
            # La versión viaja con el juego: la etiqueta
            # «Nuevo en X» iba fija en 0.2.3 en la UI y al
            # subir de versión mentía (r33).
            entrada["nuevoEn"] = version_app
        if fila_catalogo["colaboradores"]:
            entrada["colaboradores"] = fila_catalogo["colaboradores"]
        if fila_catalogo["aka"]:
            entrada["aka"] = fila_catalogo["aka"]

    # --- fps: el defecto que el launcher del original aplica
    # sin elección del jugador (Prefs.paceCap/FrameRateCaps).
    # En iOS el motor ignora fps_limit del perfil (solo
    # Android, hle_fpslock.c), así que sin estos datos el
    # defecto no viajaba: 111 juegos limitados arrancaban
    # sin su límite y Animal Crossing sin su variante 60.
    # «00» es ninguno, como el 0: fpsTargetOf lo deja
    # fuera por su regex y el límite 0 no limita; aquí
    # paraba la generación entera (r55).
    if primera("fps_limit") and set(
            primera("fps_limit")) != {"0"}:
        entrada["fpsLimitePerfil"] = entero(
            tsv, "fps_limit", primera("fps_limit"),
            {15, 20, 30, 40, 45, 60, 90, 120})
    # Presencia, como fps_decouple: presentOnlyOf y la
    # línea de perfil de build.gradle escriben «1» si
    # hay fila, sea cual sea su valor, y PnkStore mira
    # containsKey. Exigir «1» (r72) perdía un «0» que
    # en el original cuenta (r75).
    if "fps_limit_present" in filas:
        entrada["fpsSoloPresenta"] = True
    if "fps_owned_default" in filas:
        entrada["fpsDefectoDelJuego"] = True
    if "fps_decouple" in filas:
        entrada["fpsDesacoplado"] = True
    if "fps_modes" in filas:
        rs = filas["fps_modes"]
        # split(',') de Java también tira la cola vacía:
        # «60,30,» vale allí (r57).
        modos = rs[0][1].rstrip(",").split(",") \
            if len(rs) == 1 and len(rs[0]) == 2 else []
        if (not modos or "60" not in modos
                or len(set(modos)) != len(modos)
                or any(m not in {"20", "30", "40", "45", "60", "90", "120"}
                       for m in modos)
                or modos != sorted(modos, key=int)):
            sys.exit(f"{tsv}: fps_modes no válido: {_corto(rs)}")
        entrada["fpsModos"] = [int(m) for m in modos]
    # Fila presente sin valor: fpsLimitMaxOf/MinOf
    # paran la generación allí; aquí primera() vacía
    # la saltaba en silencio (r61).
    if "fps_limit_max" in filas:
        entrada["fpsLimiteMax"] = entero(
            tsv, "fps_limit_max", primera("fps_limit_max"), {60, 90, 120})
    if "fps_limit_min" in filas:
        entrada["fpsLimiteMin"] = entero(
            tsv, "fps_limit_min", primera("fps_limit_min"), {20, 30})
    # Cruce (r98): cada valor por separado era válido, pero
    # un fps_limit de perfil fuera de [min, max] viajaba al
    # catálogo y el picker no puede representar el defecto
    # que el launcher aplica. En el catálogo real (282) el
    # perfil siempre cae dentro; min>max no puede pasar
    # (min {20,30}, max {60,90,120}).
    if "fpsLimitePerfil" in entrada and (
            ("fpsLimiteMax" in entrada
             and entrada["fpsLimitePerfil"]
             > entrada["fpsLimiteMax"])
            or ("fpsLimiteMin" in entrada
                and entrada["fpsLimitePerfil"]
                < entrada["fpsLimiteMin"])):
        sys.exit(f"{tsv}: fps_limit fuera del rango "
                 f"[fps_limit_min, fps_limit_max]: "
                 f"{entrada['fpsLimitePerfil']} fuera de "
                 f"[{entrada.get('fpsLimiteMin')}, "
                 f"{entrada.get('fpsLimiteMax')}]")
    # Cruce modos/rango (r99): fps_modes se validaba solo
    # por dentro y min/max solo contra el límite, así que
    # un modo 90 con fps_limit_max 60 (o 20 con min 30, o
    # un fps_limit 45 que no está entre los modos)
    # generaba rc=0 y el picker ofrecía un modo que el
    # launcher recorta o no podía representar el defecto
    # del perfil. En el catálogo real (282) no pasa.
    if "fpsModos" in entrada and (
            ("fpsLimiteMax" in entrada
             and max(entrada["fpsModos"])
             > entrada["fpsLimiteMax"])
            or ("fpsLimiteMin" in entrada
                and min(entrada["fpsModos"])
                < entrada["fpsLimiteMin"])
            or ("fpsLimitePerfil" in entrada
                and entrada["fpsLimitePerfil"]
                not in entrada["fpsModos"])):
        sys.exit(f"{tsv}: fps_modes fuera del rango "
                 f"[fps_limit_min, fps_limit_max] o sin "
                 f"el fps_limit del perfil: modos "
                 f"{entrada['fpsModos']}, perfil "
                 f"{entrada.get('fpsLimitePerfil')}, rango "
                 f"[{entrada.get('fpsLimiteMin')}, "
                 f"{entrada.get('fpsLimiteMax')}]")
    if primera("fps_target") and set(
            primera("fps_target")) != {"0"}:
        entrada["fpsObjetivoPerfil"] = entero(
            tsv, "fps_target", primera("fps_target"),
            {15, 20, 30, 40, 45, 60})
    # usesFpsModeTarget del original: modos sin plan locker.
    if any(k in filas for k in ("fpslocker", "fpslocker_plan", "fps_plan")):
        entrada["tienePlanFpsLocker"] = True
    # FrameRateCaps.paceCaps del original: sin fps_modes, un
    # juego de paso entero (steps) o con locker vsync_u32 solo
    # ofrece {el del juego, 60, 30, 20}; 40/45 no son divisores
    # enteros de 60 y su paso no los sostiene. steps es
    # stepsOf de build.gradle (fps_steps, o fps_target no nulo
    # con FRAME_STEP en patches.py / step_put|step_reloc_site
    # en patches.tsv) con las exclusiones de
    # FrameRateCaps.steps: sin reloj transcurrido
    # (fps_step_elapsed), sin locker time_ratio_f32 y sin plan
    # clock,-,1. Las cadenas locker/plan se componen como en
    # build.gradle (fpsLockerOf/fpsLockerPlanOf: campos 1..5 /
    # 1..4 unidos por comas) para que la búsqueda de subcadena
    # sea la misma que la del original.
    # Validación exacta de fpsLockerOf/fpsLockerPlanOf:
    # una fila malformada (tamaño, build, kind, sitio o
    # copias) para la generación allí; aquí se ignoraba
    # si el tamaño no era el exacto y, con los campos
    # recortados, una con espacios componía cadena y
    # disparaba vsync_u32/time_ratio/clock (r59).
    kinds_locker = {
        "zero_i32", "target_f32", "frame_ms_f32",
        "frame_ms2_f32", "vsync_u32", "inverse_f32",
        "frame_scaled_f32", "target_scaled_f32",
        "time_ratio_f32", "flag_cap_u8", "target_i32",
        "zero_u16", "time_step_pair_f32", "constant_i32",
        "elapsed_fps_f32", "flag_cap_u32_gt",
        "step_ticks_u32", "target_offset_f32",
        "frame_offset_ms_f32", "vsync_index_u32",
        "vsync_floor_u32", "zero_u8"}
    for c in (filas.get("fpslocker", [])
              + filas.get("fps_memory", [])):
        if (len(c) != 6
                or not re.fullmatch(r"[0-9a-f]{32}", c[1])
                or c[2] not in kinds_locker
                or not re.fullmatch(
                    r"[@%]?0x[0-9a-f]+(/0x[0-9a-f]+){0,4}",
                    c[3])
                or c[4] not in ("1", "2")):
            sys.exit(f"{tsv}: fila fpslocker no válida: {_corto(c)}")
    # fps_plan_120 es el gemelo que faltaba: fila mala
    # para la generación allí (fpsPlan120Of) y aquí se
    # ignoraba entera (r60).
    for c in (filas.get("fpslocker_plan", [])
              + filas.get("fps_plan", [])
              + filas.get("fps_plan_120", [])):
        if (len(c) != 5
                or not re.fullmatch(r"[0-9a-f]{32}", c[1])):
            sys.exit(f"{tsv}: fila fps_plan no válida: {_corto(c)}")
    # Filas validadoras que no alimentan el catálogo iOS
    # pero viajan en el pack: en el original paran la
    # generación (androidThreadTuningOf, ueMallocOf,
    # fpsLockOf, drsFloorOf, optionsOf, screenModeRowOf)
    # y aquí pasaban enteras (r62).
    for c in filas.get("android_thread_tuning", []):
        if (len(c) != 3
                or not re.fullmatch(
                    r"[A-Za-z0-9][A-Za-z0-9._ -]*", c[1])
                or not re.fullmatch(r"[0-9a-f]{32}", c[2])):
            sys.exit(f"{tsv}: fila android_thread_tuning "
                     f"no válida: {_corto(c)}")
    for c in filas.get("ue_malloc", []):
        if (len(c) != 7
                or not re.fullmatch(r"[0-9a-f]{32}", c[1])
                or c[2] not in ("UE5", "UE4_27", "UE5_6",
                                "UE3", "UE4_20")
                or any(not re.fullmatch(
                    r"0x[0-9a-f]{1,16}", x) for x in c[3:6])
                or not re.fullmatch(r"0x[0-9a-f]{1,8}", c[6])):
            sys.exit(f"{tsv}: fila ue_malloc no válida: {_corto(c)}")
    kinds_lock = {
        "fps_f32", "vsyncs_i32", "ms_f32", "fps_i32",
        "ticks_u32", "secs_f32", "mode_u32", "fps_f64",
        "min_vsyncs_i32", "extra_vsyncs_u8", "interval_i32",
        "interval_mode_u32"}
    for c in filas.get("fps_lock", []):
        if (len(c) != 7
                or not re.fullmatch(r"[0-9a-f]{32}", c[1])
                or c[2] not in kinds_lock
                or not re.fullmatch(
                    r"@0x[0-9a-f]+|0x[0-9a-f]+(/0x[0-9a-f]+){1,4}",
                    c[3])
                or c[4] not in ("1", "2")
                or not re.fullmatch(r"[0-9]{1,10}", c[5])
                or not re.fullmatch(
                    r"[A-Za-z0-9 ._\/()'+:-]{1,47}", c[6])):
            sys.exit(f"{tsv}: fila fps_lock no válida: {_corto(c)}")
    filas_drs = filas.get("drs_floor", [])
    if len({c[1] if len(c) > 1 else ""
            for c in filas_drs}) != len(filas_drs):
        sys.exit(f"{tsv}: dos filas drs_floor para un build")
    for c in filas_drs:
        if (len(c) != 6
                or not re.fullmatch(r"[0-9a-f]{32}", c[1])
                or not re.fullmatch(r"@0x[0-9a-f]+", c[2])
                or not re.fullmatch(r"0x[0-9a-f]{8}", c[3])
                or not re.fullmatch(
                    r"@0x[0-9a-f]+=0x([0-9a-f]{8}|[0-9a-f]{16})"
                    r"(/@0x[0-9a-f]+=0x([0-9a-f]{8}|[0-9a-f]{16})){0,7}",
                    c[4])
                or not re.fullmatch(
                    r"[A-Za-z0-9 ._()'+:-]{1,47}", c[5])):
            sys.exit(f"{tsv}: fila drs_floor no válida: {_corto(c)}")
    # option_patch solo se valida ligado a su option
    # (optionsOf): un parche huérfano no para allí.
    # r118-3: option x option_patch era cuadratico
    # (miles de filas de cada en un TSV de 16 MiB =
    # decenas de millones de comparaciones antes de
    # validar nada). Indice por env, mismo orden de
    # validacion por opcion.
    _parches_por_env = {}
    for _c in filas.get("option_patch", []):
        if len(_c) > 1:
            _parches_por_env.setdefault(_c[1], []).append(_c)
    for opcion in filas.get("option", []):
        env = opcion[1] if len(opcion) > 1 else ""
        for c in _parches_por_env.get(env, []):
            if (len(c) != 6
                    or not re.fullmatch(r"[0-9a-f]{32}", c[2])
                    or not re.fullmatch(r"0x[0-9a-f]+", c[3])
                    or not re.fullmatch(r"[0-9a-f]{8}", c[4])
                    or not re.fullmatch(r"[0-9a-f]{8}", c[5])):
                sys.exit(f"{tsv}: fila option_patch "
                         f"no válida: {_corto(c)}")
    filas_modo = filas.get("screen_mode", [])
    if len(filas_modo) > 1 or (filas_modo and (
            len(filas_modo[0]) < 2 or filas_modo[0][1] not in (
                "free", "always", "low_ram", "default"))):
        sys.exit(f"{tsv}: screen_mode no válido: {_corto(filas_modo)}")
    if not filas_modo:
        filas_mano = filas.get("screen_mode_handheld", [])
        if filas_mano and (len(filas_mano[0]) < 2
                           or filas_mano[0][1] not in (
                               "always", "low_ram")):
            sys.exit(f"{tsv}: screen_mode_handheld "
                     f"no válido: {_corto(filas_mano)}")
    # guest_spirv/guest_vulkan (shaderInputsOf del
    # original): una fila mala para allí y aquí pasaba
    # entera; con guest_spirv el de vulkan ni se mira,
    # como allí (r63).
    bancos = filas.get("guest_spirv", [])
    if bancos:
        c = bancos[0][1:]
        if (len(bancos) != 1 or len(c) != 4
                or not re.fullmatch(r"[0-9a-f]{32}", c[0])
                or not re.fullmatch(r"[0-9a-f]{1,8}", c[1])
                or not re.fullmatch(r"[1-9a-f][0-9a-f]{0,7}",
                                    c[2])
                or not re.fullmatch(r"[0-9a-f]{64}", c[3])):
            sys.exit(f"{tsv}: guest_spirv no válido: "
                     f"{_corto(bancos)}")
    else:
        vk = filas.get("guest_vulkan", [])
        if vk and (len(vk) != 1 or len(vk[0]) != 2
                   or not re.fullmatch(r"[0-9a-f]{32}",
                                       vk[0][1])):
            sys.exit(f"{tsv}: guest_vulkan no válido: {_corto(vk)}")
    locker = ";".join(",".join(c[1:6]) for c in
                      filas.get("fpslocker", [])
                      + filas.get("fps_memory", []))
    plan_locker = ";".join(",".join(c[1:5]) for c in
                           filas.get("fpslocker_plan", [])
                           + filas.get("fps_plan", []))
    objetivo = filas.get("fps_target", [])
    paso_entero = bool(filas.get("fps_steps")) or (
        bool(objetivo) and len(objetivo[0]) > 1
        and objetivo[0][1] != "0" and (
            # \s ASCII como el regex de Groovy/Java de
            # build.gradle: el \s de Python casa NBSP y
            # un FRAME_STEP con NBSP disparaba el paso
            # entero aquí y no en el original (r53).
            # Y (?m)^ de Java casa tras \r/U+0085/U+2028/
            # U+2029, el de Python solo tras \n: un
            # patches.py con CR sueltos no disparaba
            # aquí el paso que allí sí (r57).
            archivo_contiene(
                carpeta / "patches.py",
                r"(?:^|\r\n|[\r\n\u0085\u2028\u2029])"
                r"[ \t\n\x0b\f\r]*FRAME_STEP[ \t\n\x0b\f\r]*=")
            or archivo_contiene(
                carpeta / "patches.tsv",
                r"(?:^|\r\n|[\r\n\u0085\u2028\u2029])"
                r"step_(put|reloc_site)\t")))
    if ((paso_entero and "fps_step_elapsed" not in filas
         and ",time_ratio_f32," not in locker
         and ",clock,-,1" not in plan_locker)
            or ",vsync_u32," in locker):
        entrada["fpsSoloDivisores"] = True

    # recommend (recommendOf del original): una fila
    # mala para la generación allí —ajuste desconocido,
    # valor que no toma, ajuste que el juego no ofrece,
    # match sobre un hecho no permitido— y aquí pasaba
    # entera al pack (r64).
    if filas.get("recommend"):
        salidas_escena = {
            c[1] for c in filas.get("scene_output", [])
            if len(c) >= 4 and re.fullmatch(r"[0-9]+x[0-9]+", c[2])}
        paleta = "scene_scale_palette" in filas
        # clean() de presetsOf/optionsOf: «;»/«|» a
        # coma y barra/comilla a espacio; sin él un preset
        # «a;b» pasaba aquí y allí se ofrece «a,b»
        # (r66).
        def limpia_rec(s):
            return re.sub(r"[;|]", ",", re.sub(
                r'[\\"]', " ", s)).strip(
                "".join(map(chr, range(33))))
        presets_rec = []
        for c in filas.get("res_preset", []):
            if len(c) < 4:
                continue
            m = re.fullmatch(r"(floor|fixed):[0-9]+", c[3])
            if c[3] != "default" and not m:
                continue
            if c[3] != "default" and (
                    not paleta or c[2] not in salidas_escena):
                continue
            presets_rec.append(limpia_rec(c[1]))
        # Fila option con tabulador final: env vacío
        # en optionsOf y option.=on vale allí (r67).
        opciones_rec = [limpia_rec(c[1]) if len(c) > 1
                        else ""
                        for c in filas.get("option", [])]
        # fpsLimitOf: solo vacío o «0» exacto es
        # ninguno; «00» limita allí y aquí no, y
        # fps_cap=own pasaba aquí y paraba allí (r65).
        limitado_rec = bool(
            entrada.get("fpsDesacoplado")
            or entrada.get("fpsLimitePerfil")
            or entrada.get("fpsSoloPresenta")
            or primera("fps_limit") not in ("", "0"))
        dlss_rec = "dlss_standin" in filas
        # skipLayersOf mira solo la primera fila (r65).
        filas_salto = filas.get("skip_layers", [])
        salto_rec = bool(
            filas_salto and len(filas_salto[0]) > 1
            and re.sub(r"[^0-9a-fA-F,]", "",
                       filas_salto[0][1]))
        hechos = {"gpu.vendor", "gpu.device", "driver.id",
                  "driver.version", "vk.api"}
        for c in filas["recommend"]:
            palabras = [w for campo in c[1:]
                        for w in re.split(
                            r"[ \t\n\x0b\f\r]+", campo) if w]
            if len(palabras) < 2:
                sys.exit(f"{tsv}: recommend sin ajuste: {_corto(c)}")
            if palabras[0] != "any":
                # split(',') de Java tira los vacíos de
                # cola: «gpu.vendor=1,» vale allí y
                # aquí paraba por la condición vacía
                # (r66).
                for cond in palabras[0].rstrip(
                        ",").split(",") if palabras[0].strip(
                            ",") else []:
                    m = re.fullmatch(
                        r"([A-Za-z0-9_.]+)"
                        r"(?:&(0[xX][0-9a-fA-F]+|[0-9]+))?"
                        r"(!=|>=|<=|=|>|<)([0-9A-Za-z_.]+)",
                        cond)
                    if not m or not (
                            m.group(1) in hechos or any(
                                m.group(1).startswith(pre)
                                and len(m.group(1)) > len(pre)
                                for pre in ("feature.", "ext.",
                                            "limit."))):
                        sys.exit(f"{tsv}: recommend match no "
                                 f"válido: {_corto(cond)}")
            ajustes_rec = palabras[1:]
            for kv in ajustes_rec:
                eq = kv.find("=")
                if eq <= 0 or eq == len(kv) - 1:
                    sys.exit(f"{tsv}: recommend no es "
                             f"ajuste=valor: {_corto(kv)}")
                k, v = kv[:eq], kv[eq + 1:]
                def toma(validos, ofrecido, k=k, v=v):
                    if not ofrecido or v not in validos:
                        sys.exit(f"{tsv}: recommend {k}={v} "
                                 f"no válido aquí")
                if k == "res_preset":
                    toma(presets_rec, bool(presets_rec))
                elif k == "driver":
                    if not (v == "system" or re.fullmatch(
                            r"[1-9][0-9]*", v)) \
                            or len(ajustes_rec) > 1:
                        sys.exit(f"{tsv}: recommend driver "
                                 f"no válido: {_corto(kv)}")
                elif k == "upscaler":
                    toma(["gsr2", "fsr1", "bilinear", "fsr3"]
                         if dlss_rec else
                         ["nearest", "bilinear", "fsr1",
                          "native", "sgsr1"], True)
                elif k == "hold60":
                    toma(["on", "off"], paso_entero)
                elif k == "fps_cap":
                    toma(["60", "45", "40", "30", "20"]
                         if limitado_rec else
                         ["own", "60", "30", "20", "15"], True)
                elif k == "drs":
                    toma(["off", "80", "70", "60", "50",
                          "40", "30"], "drs_ctl" in filas)
                elif k == "vegetation":
                    toma(["on", "off"],
                         "mesh_vegetation_cut" in filas)
                elif k == "skip_layers":
                    toma(["on", "off"], salto_rec)
                elif k == "pso_async":
                    toma(["on", "off"], True)
                elif k.startswith("option."):
                    toma(["on", "off"], k[7:] in opciones_rec)
                else:
                    sys.exit(f"{tsv}: recommend ajuste "
                             f"desconocido: {_corto(k)}")

    # --- variantes (variant: nombre, módulo, etiqueta; la
    # etiqueta manda: «60fps» dispara por límite, «4:3» por
    # aspecto, Profile.fpsVariant/aspectVariant).
    variantes = []
    for campos in filas.get("variant", []):
        if len(campos) < 2 or not campos[1]:
            continue
        etiqueta = campos[3] if len(campos) > 3 and campos[3] else campos[1]
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", campos[1]):
            sys.exit(f"{tsv}: variant no válida: {_corto(campos)}")
        acotado(tsv, "variant etiqueta", etiqueta, 64)
        sin_controles(tsv, "variant etiqueta", etiqueta)
        # variantsOf del original une «nombre=etiqueta»
        # con comas y Profile parte por coma y por el
        # primer «=»: una etiqueta «60fps,extra» dispara
        # allí la variante 60 y aquí la etiqueta entera
        # no casa con «60fps» —el juego arrancaba sin su
        # variante en silencio—; con «=» la etiqueta que
        # lee el original es otra. Fila mala, para (r69).
        if "," in etiqueta or "=" in etiqueta:
            sys.exit(f"{tsv}: variant etiqueta con coma "
                     f"o igual: {_corto(etiqueta)}")
        variantes.append({"nombre": campos[1], "etiqueta": etiqueta})
    if len(variantes) > 16:
        sys.exit(f"{tsv}: más de 16 variantes")
    if len({v["nombre"].casefold()
            for v in variantes}) != len(variantes):
        sys.exit(f"{tsv}: variante repetida")
    # Etiqueta repetida (r99): el nombre era único pero
    # dos variantes «60fps» viajaban indistinguibles al
    # picker y la etiqueta es la que dispara la variante.
    if len({v["etiqueta"].casefold()
            for v in variantes}) != len(variantes):
        sys.exit(f"{tsv}: variante con etiqueta repetida: "
                 f"{_corto([v['etiqueta'] for v in variantes])}")
    if variantes:
        entrada["variantes"] = variantes

    # --- aspecto: filas aspect (cámara del host) y el plan
    # aspect_plan tal cual viaja en DM_ASPECT_PLAN en el
    # original; sin él el motor iOS no aplica la forma.
    aspectos = []
    for campos in filas.get("aspect", []):
        if len(campos) > 1 and campos[1]:
            if not re.fullmatch(r"[1-9][0-9]{0,2}:[1-9][0-9]{0,2}",
                                campos[1]):
                sys.exit(f"{tsv}: aspect no válido: {_corto(campos)}")
            aspectos.append(campos[1])
    aspectos = list(dict.fromkeys(aspectos))
    # r118-2: el tope de 16 iba tras el doble bucle de
    # razones: miles de aspectos distintos (regex
    # 1..999:1..999, TSV de 16 MiB) hacian el par
    # cuadratico antes de parar. Tope primero; el
    # error de razon repetida entre >16 pasa a este.
    if len(aspectos) > 16:
        sys.exit(f"{tsv}: más de 16 aspectos")
    # Misma razón con otra escritura (r99): «16:9» y
    # «32:18» son la misma forma y salían dos filas
    # indistinguibles en el picker de aspecto.
    for _i, _a in enumerate(aspectos):
        for _b in aspectos[_i + 1:]:
            _ax, _ay = (int(x) for x in _a.split(":"))
            _bx, _by = (int(x) for x in _b.split(":"))
            if _ax * _by == _bx * _ay:
                sys.exit(f"{tsv}: aspecto repetido en razón: "
                         f"{_a} y {_b}")
    if aspectos:
        entrada["aspectosCamara"] = aspectos
    plan = []
    for campos in filas.get("aspect_plan", []):
        if (len(campos) != 5
                or not re.fullmatch(r"[0-9a-f]{32}", campos[1])
                or campos[2] not in ASPECT_KINDS
                or not re.fullmatch(r"m0x[0-9a-f]+", campos[3])
                or not re.fullmatch(r"[0-9a-f]{8}", campos[4])):
            sys.exit(f"{tsv}: aspect_plan no válido: {_corto(campos)}")
        plan.append(",".join(campos[1:5]))
    if plan:
        # El lector Swift descarta entero un plan de más
        # de 8192: el juego perdería su forma en silencio.
        entrada["planAspecto"] = acotado(
            tsv, "aspect_plan", ";".join(plan), 8192)
        if title_id not in aspect_probados:
            entrada["planSinProbar"] = True

    # --- escena 3D (sceneOf: scene_scale solo con su paleta,
    # luego scene_arg) y UI a otra forma (ue_ui_layout: el
    # pack trae la fila ui_shape; sin ella, construir de nuevo).
    # clean() de sceneOf sobre la etiqueta: «;»/«|» a
    # coma y «\»/«"» a espacio, con trim() de Java;
    # aquí viajaban tal cual al picker (r58).
    def etiqueta_escena(campos):
        # El fallback al nombre es ANTES de clean()
        # (label ?: name, luego clean): una etiqueta
        # «\\» queda vacía allí y aquí salía el nombre
        # de la escena en el picker (r68).
        cruda = " ".join(campos[4:]).strip(
            "".join(map(chr, range(33))))
        if not cruda:
            return campos[1]
        return re.sub(r"[;|]", ",", re.sub(
            r'[\\"]', " ", cruda)).strip(
            "".join(map(chr, range(33))))
    escenas = []
    if "scene_scale_palette" in filas:
        for campos in filas.get("scene_scale", []):
            if len(campos) >= 4:
                escenas.append((campos[1], etiqueta_escena(campos)))
    for campos in filas.get("scene_arg", []):
        if len(campos) >= 5:
            escenas.append((campos[1], etiqueta_escena(campos)))
    if len(escenas) > 32:
        sys.exit(f"{tsv}: más de 32 escenas")
    if len({n.casefold() for n, _ in escenas}) != len(escenas):
        sys.exit(f"{tsv}: escena repetida")
    # Etiqueta repetida (r99), como en variantes: dos
    # escenas con la misma etiqueta son dos filas del
    # picker que el jugador no puede distinguir.
    if len({e.casefold() for _n, e in escenas}) != len(escenas):
        sys.exit(f"{tsv}: escena con etiqueta repetida: "
                 f"{_corto([e for _n, e in escenas])}")
    for nombre_escena, etiqueta_escena in escenas:
        acotado(tsv, "escena etiqueta", etiqueta_escena, 128)
        sin_controles(tsv, "escena etiqueta", etiqueta_escena)
        # El lector Swift descarta en silencio un nombre
        # fuera de este alfabeto: que pare la generación,
        # como variant, en vez de viajar muerto al iPhone.
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", nombre_escena):
            sys.exit(f"{tsv}: escena no válida: {_corto(nombre_escena)}")
    if escenas:
        entrada["escenas"] = [{"nombre": n, "etiqueta": e}
                              for n, e in escenas]
    if "ue_ui_layout" in filas:
        entrada["uiOtraForma"] = True

    # Modo consola del perfil (ScreenMode del
    # original): op_mode handheld fijo si no es
    # screen_mode free, portátil por defecto con
    # screen_mode always, portátil con poca RAM con
    # low_ram, y su nota. Sin esto la UI ofrecía
    # Sobremesa en los 10 juegos que necesitan
    # portátil y el defecto always/low_ram no
    # viajaba (r71).
    fila_modo = filas.get("screen_mode", [])
    modo_fila = fila_modo[0][1] if fila_modo \
        and len(fila_modo[0]) > 1 else ""
    libre = modo_fila == "free" if fila_modo else any(
        len(c) > 1 and c[1] == "1"
        for c in filas.get("screen_mode_free", []))
    prefijo = modo_fila if modo_fila in ("always", "low_ram") \
        else (filas["screen_mode_handheld"][0][1]
              if not fila_modo
              and filas.get("screen_mode_handheld")
              and len(filas["screen_mode_handheld"][0]) > 1
              else "")
    portatil_perfil = any(
        len(c) > 1 and c[1] == "handheld"
        for c in filas.get("op_mode", []))
    if portatil_perfil and not libre:
        entrada["modoConsolaPerfil"] = "fijo"
    elif portatil_perfil:
        entrada["modoConsolaPerfil"] = "portatil-perfil"
    elif prefijo == "always":
        entrada["modoConsolaPerfil"] = "portatil-defecto"
    elif prefijo == "low_ram":
        entrada["modoConsolaPerfil"] = "poca-ram"
    filas_nota = [fila_modo[0][1:]] if fila_modo \
        else filas.get("screen_mode_note", [])
    if filas_nota and len(filas_nota[0]) > 1:
        # trim() de Java por trozo (screenModeNoteOf):
        # strip() Unicode quitaba un NBSP de borde que
        # allí se queda en la nota.
        nota_modo = " ".join(
            c for c in (x.strip("".join(map(chr, range(33))))
                        for x in filas_nota[0][1:])
            if c)
        nota_modo = re.sub(r'[\t\n\\"]', " ", nota_modo)
        if nota_modo:
            acotado(tsv, "screen_mode nota", nota_modo, 256)
            sin_controles(tsv, "screen_mode nota", nota_modo)
            entrada["modoConsolaNota"] = nota_modo

    # Peanuts Local (local_play, localPlayOf del
    # original): primera fila, campos tras la clave
    # recortados y unidos con espacio; sin fila o
    # vacía no viaja (el lector Swift da ""). "0"
    # excluye un juego que importa nn::ldn sin juego
    # local; "tested" primero marca probado y el
    # resto son las palabras del juego. Sin esto la
    # UI iOS ofrecía Local a todo juego (r78).
    filas_local = filas.get("local_play", [])
    if filas_local and len(filas_local[0]) > 1:
        local_play = " ".join(
            c for c in (x.strip("".join(map(chr, range(33))))
                        for x in filas_local[0][1:])
            if c)
        local_play = re.sub(r'[\t\n\\"]', " ", local_play)
        if local_play:
            acotado(tsv, "local_play", local_play, 256)
            sin_controles(tsv, "local_play", local_play)
            entrada["localPlay"] = local_play

    catalogo.append(entrada)

# Una fila de games.tsv sin perfil se perdía en
# silencio (nombre, companion y aka de un juego que el
# catálogo no trae): para la generación, como la
# carpeta sin game.tsv (r30).
sin_perfil = sorted(set(filas_catalogo) - {j["titleID"] for j in catalogo})
if sin_perfil:
    sys.exit(f"{games_tsv}: filas sin perfil en games/: "
             f"{', '.join(sin_perfil[:10])}"
             f"{'...' if len(sin_perfil) > 10 else ''} "
             f"(total {len(sin_perfil)})")  # r118-1
ids = [j["titleID"] for j in catalogo]
if len(ids) != len(set(ids)):
    sys.exit("catálogo con title ID repetidos: no se escribe")
if len(catalogo) < 100:
    sys.exit(f"solo {len(catalogo)} juegos: ¿upstream incompleto?")
# casefold, como games_catalog.py del original: con
# lower() un nombre con ß/ſ ordenaba en otro sitio.
# Y por el nombre del jugador cuando lo hay, como
# allí (name = nombre de games.tsv o el del perfil):
# ordenar por el del perfil dejaba un juego cuyo
# nombre conocido empieza por otra letra en el sitio
# del perfil, y el desempate de la búsqueda por rango
# de catálogo salía otro (r69).
catalogo.sort(key=lambda j: (
    j.get("nombreCatalogo", j["nombre"]).casefold(),
    j["titleID"]))
salida = raiz / "ios" / "PeanutsIOS" / "catalogo.json"
# Cerrojo y ancestros (r93): sin cerrojo, el parcial de este
# generador caia dentro de la subida si preparar caminaba
# ios/ a la vez (archivo extra en ci-repo o copyfile sobre
# un parcial ya reemplazado), y con ios/ o PeanutsIOS
# enlazados el catalogo se escribia fuera del arbol con
# rc 0 (probado en sandbox, como el icono en r92).
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from ci_reunir_motor import _bloquear  # noqa: E402
_bloquear()
for _carpeta in (raiz / "ios", salida.parent):
    if _carpeta.is_symlink():
        sys.exit(f"{_carpeta}: symlink no admitido en el catálogo")
# Parcial ÚNICO por ejecución (mkstemp: O_CREAT|O_EXCL con
# nombre impredecible): el .parcial fijo de antes, aun con
# O_EXCL tras quitarlo, dejaba que dos generadores en
# marcha se pisaran —uno quitaba el parcial del otro,
# creaba el suyo en la misma ruta y el replace del otro
# publicaba el archivo a medio escribir como catálogo— y
# un hardlink/symlink preplantado en esa ruta ya no
# recibe nada porque la ruta no se usa.
parcial = None
try:
    fd, ruta_parcial = tempfile.mkstemp(
        dir=salida.parent, prefix=salida.name + ".parcial-",
        suffix=".tmp")
    parcial = pathlib.Path(ruta_parcial)
    os.fchmod(fd, 0o644)
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
        f.write(json.dumps(catalogo, ensure_ascii=False, indent=1) + "\n")
        # r112-6: sin fsync del parcial ni de la carpeta,
        # un corte tras el replace resucitaba un catalogo
        # vacio/truncado (los demas generadores ya lo hacen).
        f.flush()
        os.fsync(f.fileno())
    parcial.replace(salida)
    _fd_dir = os.open(salida.parent, os.O_RDONLY)
    try:
        os.fsync(_fd_dir)
    finally:
        os.close(_fd_dir)
except OSError as e:
    # Salida carpeta, disco lleno o sin permiso al
    # escribir/reemplazar: la misma clase que r33 cerró
    # al leer, aquí al escribir (r34). El catálogo viejo
    # queda como estaba si el replace no llegó, y el
    # parcial propio no queda tirado en el repo.
    if parcial is not None:
        try:
            parcial.unlink()
        except OSError:
            pass
    sys.exit(f"{salida}: no se pudo escribir: {e.strerror or e}")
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
print(f"{len(catalogo)} juegos -> {salida}")
