#!/usr/bin/env python3
"""Verificación de contenido de la IPA (paso Empaquetar IPA).

Extraído del workflow: el bloque run: con expresiones
de GitHub superaba el límite de 21000 caracteres de GitHub
Actions. Se ejecuta con cwd ios/ y argv: versión del
upstream y «run_number.run_attempt». Código idéntico al
heredoc que vivía en ios.yml.
"""
import ast, hashlib, io, json, os, plistlib, re, stat, sys
import unicodedata, zipfile
# r107-2: sin argv no reventar al final con IndexError y
# perder los errores acumulados; se anota y se sigue.
errores_argv = []
# r119-9: _imprimir_errores acota el numero (100) pero
# no el tamano: un argv/nombre de entrada/valor de
# plist de MB salia entero en su linea ERROR y el log
# se inundaba igual que con millones de errores.
def _corto(texto):
    # r122-1: str() de una lista enorme (argv) se
    # construia entero antes de cortar a 300.
    if isinstance(texto, (list, tuple)):
        texto = str([str(x)[:80] for x in texto[:10]])
    else:
        texto = str(texto)
    return texto if len(texto) <= 300 else texto[:300] + "..."
# r121-1: imprimir acotado (r117-1) no acotaba acumular:
# una IPA con millones de entradas malas guardaba un
# error (con su nombre largo) por entrada en RAM antes
# de imprimir los 100 primeros. Guardar 1000 y contar
# el total; el resto se cuenta, no se guarda.
class _Errores(list):
    # r122-1: r121-1 acoto el numero guardado, no el
    # tamano de cada uno: 1000 errores con un valor de
    # plist de 1 MiB o un nombre de 64 KiB eran ~1 GiB
    # en RAM antes de imprimir los 100 primeros (que ya
    # salen con _corto a 300). Guardar ya acotado.
    def __init__(self, *a):
        super().__init__(_corto(e) for e in a[0]) if a \
            else super().__init__()
        self.total = len(self)
    def append(self, e):
        self.total += 1
        if len(self) < 1000:
            super().append(_corto(e))
if len(sys.argv) != 3:  # r108-2: un argv extra no se ignora
    errores_argv.append(
        "uso: verificar_ipa.py <version> <build> "
        f"(argv={_corto(sys.argv[1:])})")
version_esperada = sys.argv[1] if len(sys.argv) > 1 else None
build_esperado = sys.argv[2] if len(sys.argv) > 2 else None
# r108-2: sin IPA o con zip truncado, traceback en vez de la
# lista ERROR que este script existe para dar.
try:
    z = zipfile.ZipFile("PeanutsNative-iOS.ipa")
except Exception as e:
    for _e in errores_argv:
        print("ERROR IPA:", _corto(_e))  # r119-9
    print("ERROR IPA: PeanutsNative-iOS.ipa ilegible "
          f"({type(e).__name__}: {e})")
    sys.exit(1)
nombres = z.namelist()
errores = _Errores(errores_argv)  # r121-1
# r117-1: una IPA con millones de entradas malas
# acumulaba un error por entrada y los imprimia todos
# (y primer_nivel/en_pack/frameworks volcaban el
# conjunto entero): el log de CI quedaba inundado y la
# causa primera se perdia. Imprimir acotado con total.
def _imprimir_errores(lista):
    for _e in lista[:100]:
        print("ERROR IPA:", _corto(_e))  # r119-9 tamano
    _total = getattr(lista, "total", len(lista))  # r121-1
    if _total > 100:
        print(f"ERROR IPA: ... y {_total - 100} "
              f"errores mas (total {_total})")
# r113-2: los origenes en disco (licencias, recursos,
# tools.zip, apple-tools) se leian con open().read() sin
# red tras un isfile: ilegible entre ambos era traceback
# y se perdia la lista ERROR, como r112-4 en el .app.
def _origen_igual(ruta, datos):
    # r115-7: antes _bytes_origen cargaba el origen
    # entero sin tope siguiendo symlinks (isfile del
    # llamante): un enlace a un archivo enorme se leia
    # entero en memoria. Ahora O_NOFOLLOW, regular
    # afirmado, tamano comparado antes de leer y
    # comparacion por bloques contra los bytes ya
    # leidos de la IPA/tools.zip. True/False = igual o
    # distinto; None = ilegible (ya en errores).
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_NONBLOCK", 0))
    except OSError as e:
        errores.append(
            f"origen ilegible o symlink: {ruta}: "
            f"{e.strerror or e}")
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            errores.append(f"origen no regular: {ruta}")
            return None
        if st.st_size != len(datos):
            return False
        pos = 0
        while pos < len(datos):
            trozo = os.read(fd, min(1 << 20,
                                    len(datos) - pos))
            if not trozo or trozo != datos[
                    pos:pos + len(trozo)]:
                return False
            pos += len(trozo)
        return os.read(fd, 1) == b""
    except OSError as e:
        errores.append(
            f"origen ilegible: {ruta}: {e.strerror or e}")
        return None
    finally:
        os.close(fd)
def _ipa_igual_disco(info, disco, zip_obj=None):  # r120-7: tambien tools.zip
    # r116-2: el bucle IPA==.app leia el archivo del
    # .app entero con open().read() siguiendo symlinks
    # y la entrada de la IPA entera con z.read(): un
    # symlink plantado a un archivo enorme se leia
    # entero y podia dar la igualdad contra contenido
    # que no es el del .app. O_NOFOLLOW, regular
    # afirmado, tamano comparado antes y comparacion
    # por bloques en los dos lados, como _origen_igual
    # (r115-7). True/False = igual o distinto; None =
    # ilegible (ya en errores).
    try:
        fd = os.open(disco, os.O_RDONLY
                     | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_NONBLOCK", 0))
    except OSError as e:
        errores.append(
            f"ilegible o symlink en el .app: "
            f"{info.filename}: {e.strerror or e}")
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            errores.append(
                f"no regular en el .app: {info.filename}")
            return None
        if st.st_size != info.file_size:
            return False
        with (zip_obj or z).open(info) as zh:
            while True:
                trozo_z = zh.read(1 << 20)
                if not trozo_z:
                    break
                trozo_d = b""
                while len(trozo_d) < len(trozo_z):
                    parte = os.read(
                        fd, len(trozo_z) - len(trozo_d))
                    if not parte:
                        return False
                    trozo_d += parte
                if trozo_d != trozo_z:
                    return False
        return os.read(fd, 1) == b""
    except Exception as e:
        errores.append(
            f"ilegible al comparar IPA/.app: "
            f"{info.filename}: {type(e).__name__}: {e}")
        return None
    finally:
        os.close(fd)
def _entrada_contiene(info, aguja):
    # r120-6: buscar en una entrada por bloques con
    # solape, sin z.read() entero (NOTICE plantado
    # enorme se descomprimia entero en RAM).
    cola = b""
    try:
        with z.open(info) as zh:
            while True:
                trozo = zh.read(1 << 20)
                if not trozo:
                    return False
                datos = cola + trozo
                if aguja in datos:
                    return True
                cola = datos[-(len(aguja) - 1):] if len(aguja) > 1 else b""
    except Exception:
        return False
if len(nombres) != len(set(nombres)):
    errores.append("entradas duplicadas en la IPA")
# r111-1: ancestro/archivo-carpeta: «a» y «a/b» (o «a» y
# «a/») no son duplicados ni colision de caja, pero al
# extraer se pisan y LiveContainer ve una de las dos.
def _colision_ancestro(lista, donde):
    # Solo las entradas archivo cuentan como ancestro:
    # las de carpeta («Payload/») son el ancestro normal.
    archivos = {n for n in lista if not n.endswith("/")}
    carpetas = {n.rstrip("/") for n in lista
                if n.endswith("/") and n.rstrip("/")}
    if archivos & carpetas:
        errores.append(f"archivo y carpeta con la misma "
                       f"ruta en {donde}: "
                       f"{sorted(archivos & carpetas)[:3]}")
    for n in sorted(archivos | carpetas):
        # r118-6: "/".join(partes[:i]) por nivel era
        # cuadratico en una ruta profunda (20k
        # componentes = segundos y cadenas de MB en
        # el error). Prefijo incremental y nombre
        # acotado en el error.
        prefijo = ""
        for parte in n.split("/")[:-1]:
            prefijo = parte if not prefijo else \
                prefijo + "/" + parte
            if prefijo in archivos:
                errores.append(
                    f"ancestro que tambien es archivo en "
                    f"{donde}: {prefijo[:200]} y {n[:200]}")
                break
_colision_ancestro(nombres, "la IPA")
# Colisión caja/Unicode: dos entradas que solo difieren
vistos = {}
for n in nombres:
    clave = unicodedata.normalize("NFC", n).casefold()
    if clave in vistos and vistos[clave] != n:
        errores.append(f"colisión caja/Unicode en la IPA: "
                       f"{n} y {vistos[clave]}")
    vistos[clave] = n
# CRC de todas las entradas: solo se leían Info.plist y
# r112-1: testzip() no devuelve el nombre con una
# entrada cifrada o un deflate corrupto: lanza
# RuntimeError/zlib.error y el traceback perdia los
# errores acumulados (simulado parcheando el flag).
try:
    corrupta = z.testzip()
except Exception as e:
    corrupta = None
    errores.append(f"IPA ilegible al leerla entera: "
                   f"{type(e).__name__}: {e}")
if corrupta:
    errores.append(f"CRC roto en la IPA: {corrupta}")
# Entradas que LiveContainer puede abrir (ronda 21):
_ilegible = False
for info in z.infolist():
    if info.flag_bits & 0x1:
        _ilegible = True
        errores.append(
            f"entrada cifrada en la IPA: {info.filename}")
    if info.compress_type not in (0, 8):
        _ilegible = True
        errores.append(
            f"método de compresión {info.compress_type} "
            f"en la IPA (solo store/deflate): "
            f"{info.filename}")
# r112-1: seguir leyendo (PkgInfo, JSON, ast) una
# entrada cifrada/no soportada reventaba igual; la
# puerta ya falla, se imprime lo acumulado y fuera.
if _ilegible:
    _imprimir_errores(errores)  # r117-1
    sys.exit(1)
for n in nombres:
    if n.startswith("/") or ".." in n.split("/"):
        errores.append(f"ruta que escapa: {n}")
    # Componentes que al extraer se normalizan y
    # colisionan con otra entrada (./, //, barra
    # invertida) o disfrazan el nombre (bidi/
    # invisibles), también anidados bajo python/ o
    # Frameworks/ donde el primer nivel no los ve
    # (r97); zip -r desde el .app no los produce.
    _partes = n.rstrip("/").split("/")
    if "\\" in n or any(
            p in ("", ".", "..") for p in _partes) \
            or any(unicodedata.category(c) in
                   ("Cc", "Cf", "Zl", "Zp")
                   or (unicodedata.category(c)
                       == "Zs" and c != " ")
                   for c in n):
        errores.append(
            "componente vacío/./.. o bidi en la "
            f"IPA: {n!r}")
    # zip guarda la entrada de carpeta «Payload/»:
    if n != "Payload/" and not n.startswith(
            "Payload/PeanutsIOS.app/"):
        errores.append(f"fuera del .app: {n}")
    bajo = n.lower()
    # Lista alineada con preparar_ci_repo/tools.zip
    if bajo.endswith((".keys", ".p12", ".mobileprovision",
                      ".nsp", ".xci", ".nsz", ".xcz",
                      ".ipa", ".nup", ".pnk", ".nca",
                      ".tik", ".wad", ".cia", ".iso",
                      ".pem", ".key", ".cer", ".der",
                      ".p8", ".jks", ".keystore")) \
            or "/.git/" in n \
            or bajo.endswith(".ds_store") \
            or bajo.rsplit("/", 1)[-1].startswith(".env"):
        errores.append(f"prohibido en la IPA: {n}")
base = "Payload/PeanutsIOS.app/"
# Primer nivel del .app cerrado (ronda 8): IPA == .app
primer_nivel = {n[len(base):].split("/")[0]
                for n in nombres
                if n.startswith(base) and n != base}
esperado_nivel = {
    "PeanutsIOS", "Info.plist", "Assets.car",
    "catalogo.json", "interruptores.json",
    "amiibo_db.tsv", "root_keys.toml", "standard.ttf",
    "OFL.txt", "controller-art.txt",
    "nintendo_ext.ttf", "LICENSE", "NOTICE",
    "LICENSE-MIT-nxnative", "pack", "python",
    "Frameworks"}
# PkgInfo lo crea Xcode; si deja de crearlo no es un
if not esperado_nivel <= primer_nivel or \
        not primer_nivel <= esperado_nivel | {"PkgInfo"}:
    errores.append(
        f"primer nivel del .app "
        f"{sorted(primer_nivel)[:10]}"
        f"{'...' if len(primer_nivel) > 10 else ''} "
        f"!= {sorted(esperado_nivel)} (+PkgInfo)")
# PkgInfo presente pero con otro tipo (ronda 21): se
# r116-4: se leia dos veces sin tope y su repr entero
# iba al log; un PkgInfo enorme (debe ser APPL????,
# 8 bytes) se descomprimia entero dos veces. Tamano
# antes de leer, una sola lectura y solo el tamano
# (o los 8 bytes) en el error.
if base + "PkgInfo" in nombres:
    _pkg_tam = z.getinfo(base + "PkgInfo").file_size
    if _pkg_tam != 8:
        errores.append(
            f"PkgInfo != APPL???? en la IPA: "
            f"{_pkg_tam} bytes")
    else:
        _pkg = z.read(base + "PkgInfo")
        if _pkg != b"APPL????":
            errores.append(
                f"PkgInfo != APPL???? en la IPA: {_pkg!r}")
# pack/ cerrado (ronda 10): el primer nivel cerraba
en_pack = {n[len(base + "pack/"):] for n in nombres
           if n.startswith(base + "pack/")
           and n != base + "pack/"}
if en_pack != {"tools.zip", "version.txt"}:
    errores.append(f"pack/ en la IPA "
                   f"{sorted(en_pack)[:10]}"
                   f"{'...' if len(en_pack) > 10 else ''} "
                   "!= tools.zip+version.txt")
# Frameworks enteros (ronda 11): el primer nivel y
frameworks_ipa = set()
for n in nombres:
    m = re.match(re.escape(base) +
                 r"Frameworks/([^/]+)\.framework/", n)
    if m:
        frameworks_ipa.add(m.group(1))
# r109-3 ABIERTO: sin conjunto cerrado de frameworks (las
# extensiones de la stdlib viajan como .framework y su lista
# es del tarball CPython); inventario impreso para fijarla.
print(f"IPA: frameworks {_corto(sorted(frameworks_ipa)[:20])}"  # r120-8
      f"{'...' if len(frameworks_ipa) > 20 else ''} "
      f"({len(frameworks_ipa)})")  # r117-1
for fw in sorted(frameworks_ipa):
    binario_fw = (base + f"Frameworks/{fw}.framework/"
                  f"{fw}")
    if binario_fw not in nombres or \
            z.getinfo(binario_fw).file_size == 0:
        errores.append(
            f"framework sin binario en la IPA: {fw}")
# Raíz de Frameworks/ e Info.plist de cada framework
for n in nombres:
    if n.startswith(base + "Frameworks/"):
        resto = n[len(base + "Frameworks/"):]
        # r112-3: un archivo suelto «X.framework» (sin
        # barra) pasaba por la exencion de carpeta y no
        # contaba como framework; solo la entrada de
        # carpeta «X.framework/» es normal.
        if resto and "/" not in resto.rstrip("/") \
                and resto != "libcapstone.dylib" \
                and not resto.endswith(".framework/"):
            errores.append(
                f"archivo suelto en Frameworks/: {n} "
                "(sombra @rpath no afirmada)")
for fw in sorted(frameworks_ipa):
    plist_fw = (base + f"Frameworks/{fw}.framework/"
                "Info.plist")
    if plist_fw not in nombres:
        errores.append(
            f"framework sin Info.plist en la IPA: {fw}")
        continue
    # r117-4: piezas pequenas leidas enteras sin tope
    # (plist de framework/app, JSON, version.txt,
    # marcador lz4, amiibo_db): una entrada enorme se
    # descomprimia entera en memoria en la puerta.
    # Tamano antes de leer, como PkgInfo (r116-4).
    if z.getinfo(plist_fw).file_size > (1 << 20):
        errores.append(
            f"Info.plist de {fw}.framework pasa de 1 MiB")
        continue
    try:
        datos_fw = plistlib.loads(z.read(plist_fw))
    except Exception as e:
        errores.append(
            f"Info.plist de {fw}.framework ilegible: {e}")
        continue
    # r110-1: un plist lista/cadena reventaba en .get con
    # traceback y se perdian los errores acumulados.
    if not isinstance(datos_fw, dict):
        errores.append(
            f"Info.plist de {fw}.framework no es dict: "
            f"{type(datos_fw)}")
        continue
    if datos_fw.get("CFBundleExecutable") not in (
            None, fw):
        errores.append(
            f"{fw}.framework declara ejecutable "
            f"{datos_fw.get('CFBundleExecutable')!r}")
    if datos_fw.get("CFBundlePackageType") not in (
            None, "FMWK"):
        errores.append(
            f"{fw}.framework declara paquete "
            f"{datos_fw.get('CFBundlePackageType')!r}")
    minos_fw = datos_fw.get("MinimumOSVersion")
    if minos_fw is not None:
        # Tipo exacto (ronda 21): str(26.0) convertía
        if not isinstance(minos_fw, str):
            errores.append(
                f"{fw}.framework MinimumOSVersion "
                f"no string: {minos_fw!r}")
            continue
        # r110-10: forma exacta; «-1» y « 26» pasaban por
        # int() y «26.0.1» comparaba mayor que (26, 0) sin
        # decir que es forma no afirmada, no solo mayor.
        # r113-1: sin tope de digitos, un MinimumOSVersion
        # de 5000 digitos pasaba la forma y reventaba en
        # int() (limite de conversion), traceback.
        if not re.fullmatch(
                r"[0-9]{1,9}(\.[0-9]{1,9}){0,2}", minos_fw):
            errores.append(
                f"{fw}.framework MinimumOSVersion "
                f"sin forma x[.y[.z]]: {minos_fw!r}")
            continue
        partes = tuple(int(p) for p in
                       minos_fw.split("."))
        partes += (0,) * (3 - len(partes))
        if partes > (26, 0, 0):
            errores.append(
                f"{fw}.framework MinimumOSVersion "
                f"{minos_fw} > 26.0")
# Python que viaja fuera de tools.zip (ronda 14): la
n_py_ipa = 0
conjunto_nombres = set(nombres)
for n in sorted(nombres):
    bajo = n.lower()
    nombre_bajo = bajo.rsplit("/", 1)[-1]
    if nombre_bajo.endswith(".pth") or nombre_bajo in (
            "sitecustomize.py", "usercustomize.py",
            "sitecustomize.pyc", "usercustomize.pyc"):
        errores.append(
            f"auto-ejecutable Python en la IPA: {n}")
    if bajo.endswith(".pyc"):
        if "/__pycache__/" in bajo:
            carpeta, archivo = n.rsplit(
                "/__pycache__/", 1)
            fuente = (carpeta + "/" +
                      archivo.split(".")[0] + ".py")
        else:
            fuente = n[:-4] + ".py"
        if fuente not in conjunto_nombres:
            errores.append(
                f"bytecode sin fuente en la IPA: {n}")
    if not n.endswith(".py") or n.startswith(
            base + "pack/"):
        continue
    if {"test", "tests", "idle_test"} & \
            set(n.split("/")):
        continue
    n_py_ipa += 1
    # r120-3: z.read() sin tope antes de ast.parse: un
    # .py plantado enorme se descomprimia entero (y el
    # AST lo multiplicaba) en la puerta.
    if z.getinfo(n).file_size > (16 << 20):
        errores.append(f"Python de mas de 16 MiB en la IPA: {n}")
        continue
    try:
        ast.parse(z.read(n), filename=n,
                  feature_version=(3, 14))
    except (SyntaxError, ValueError, RecursionError,
            MemoryError) as e:  # r111-2: 1+1+... profundo
        errores.append(
            f"Python no parsea en la IPA: {n}: {e}")
print(f"IPA: {n_py_ipa} .py fuera de tools.zip "
      "parsean (3.14)")
if n_py_ipa < 400:
    errores.append(
        f"IPA con {n_py_ipa} .py < suelo 400 "
        "(stdlib a medias)")
for info in z.infolist():
    nombre = info.filename.rsplit("/", 1)[-1]
    if info.file_size == 0 and (
            re.search(r"\.(so|dylib)(\.|$)", nombre)
            or re.search(r"/([^/]+)\.framework/\1$",
                         info.filename)):
        errores.append(
            f"Mach-O vacío en la IPA: {info.filename}")
for f in ("PeanutsIOS", "Info.plist", "Assets.car", "catalogo.json",
          "interruptores.json", "amiibo_db.tsv", "root_keys.toml",
          "standard.ttf", "OFL.txt", "controller-art.txt",
          "nintendo_ext.ttf", "LICENSE", "NOTICE",
          "LICENSE-MIT-nxnative", "pack/tools.zip", "pack/version.txt",
          "python/lib/python3.14/os.py",
          "python/lib/python3.14/encodings/__init__.py",
          "python/lib/python3.14/runpy.py",
          "python/lib/python3.14/json/__init__.py",
          "python/lib/python3.14/zipfile/__init__.py",
          "python/lib/python3.14/ctypes/__init__.py",
          "Frameworks/Python.framework/Python",
          "Frameworks/libcapstone.dylib"):
    if base + f not in nombres:
        errores.append(f"falta {f} en la IPA")
    elif z.getinfo(base + f).file_size == 0:
        # Existir vacío pasaba: catálogo/interruptores/
        errores.append(f"{f} vacío en la IPA")
# JSON del bundle parseable y con contenido: un
ids_catalogo = None
for f, suelo in (("catalogo.json", 250),
                 ("interruptores.json", 600)):
    if base + f in nombres:
        if z.getinfo(base + f).file_size > (32 << 20):
            errores.append(f"{f} pasa de 32 MiB en la IPA")
            continue
        try:
            # r113-3: sin object_pairs_hook, una clave
            # repetida en una fila (titleID/nombre) se
            # quedaba con la ultima en silencio y la IPA
            # pasaba; comprobar_app ya lo afirma en la
            # fuente, esta puerta es independiente.
            def _sin_duplicadas(pares):
                # r116-1: count() por clave era cuadratico
                # (gemelo de r115-6 en comprobar_app); una
                # pasada con vistos/duplicadas.
                vistos, duplicadas = set(), set()
                for c, _v in pares:
                    if c in vistos:
                        duplicadas.add(c)
                    vistos.add(c)
                if duplicadas:
                    raise ValueError(
                        "claves JSON duplicadas "
                        f"{sorted(duplicadas)}")
                return dict(pares)
            datos = json.loads(
                z.read(base + f),
                object_pairs_hook=_sin_duplicadas,
                parse_constant=lambda c: (_ for _ in ()).throw(
                    ValueError(f"constante JSON no estricta {c}")))
            if not isinstance(datos, list) \
                    or len(datos) < suelo:
                errores.append(f"{f} con "
                               f"{len(datos) if isinstance(datos, list) else '?'} "
                               f"filas < suelo {suelo}")
            else:
                # r110-2: el set de ids perdia duplicados y
                # las filas no-dict se saltaban en silencio;
                # un catalogo/interruptores con la fila
                # repetida pasaba la puerta de la IPA.
                _clave = ("titleID" if f == "catalogo.json"
                          else "nombre")
                _ids = [j.get(_clave) if isinstance(j, dict)
                        else None for j in datos]
                if any(not isinstance(i, str) or not i
                       for i in _ids):
                    errores.append(
                        f"{f} con filas sin {_clave} string")
                # r111-6: la forma que emite el generador;
                # un titleID en minusculas o duplicado solo
                # en caja pasaba r110-2 y moria despues en
                # la igualdad contra perfiles (en mayusculas)
                # con un mensaje que no nombraba la causa.
                _forma = (r"[0-9A-F]{16}"
                          if f == "catalogo.json"
                          else r"[A-Z][A-Z0-9_]*(<n>)?")
                if any(isinstance(i, str) and i
                       and not re.fullmatch(_forma, i)
                       for i in _ids):
                    errores.append(
                        f"{f} con {_clave} sin la forma "
                        f"del generador ({_forma})")
                if len(_ids) != len(set(_ids)):
                    errores.append(
                        f"{f} con {_clave} repetidos")
                if f == "catalogo.json":
                    ids_catalogo = set(_ids)
        except Exception as e:
            errores.append(f"{f} no parsea como JSON: {e}")
if base + "amiibo_db.tsv" in nombres:
    lineas = 0
    with z.open(base + "amiibo_db.tsv") as _fh:
        while True:
            _trozo = _fh.read(1 << 20)
            if not _trozo:
                break
            lineas += _trozo.count(b"\n")
    if lineas < 1000:
        errores.append(f"amiibo_db.tsv con {lineas} "
                       "líneas < suelo 1000")
if not any(n.endswith("capstone/__init__.py")
           and z.getinfo(n).file_size > 0 for n in nombres):
    errores.append("falta paquete capstone en la IPA")
# La copia que el paquete carga por ctypes (ronda 21,
if not any(n.endswith("capstone/lib/libcapstone.dylib")
           and z.getinfo(n).file_size > 0 for n in nombres):
    errores.append(
        "falta capstone/lib/libcapstone.dylib en la IPA")
for modulo in ("_version", "block/_block", "frame/_frame"):
    # Mismo sufijo importable e identidad que en
    prefijo = base + "python/lib/python3.14/site-packages/lz4/" + modulo
    patron_lz4 = re.compile(
        re.escape(prefijo) +
        r"(\.so|\.abi3\.so|\.fwork|"
        r"\.cpython-314-[a-z0-9_-]+\.(so|fwork))$")
    entradas = [n for n in nombres
                if patron_lz4.fullmatch(n)
                and z.getinfo(n).file_size]
    # r111-9 ABIERTO: la etiqueta de plataforma del
    # cpython-314-<tag> es libre ([a-z0-9_-]+): una
    # extension de otra plataforma pasaria el conteo.
    # Inventario impreso para fijar la etiqueta exacta
    # con un log real, como frameworks r109-3.
    print(f"IPA: lz4/{modulo} {_corto(entradas)}")  # r120-8
    if len(entradas) != 1:
        errores.append(f"extensión lz4/{modulo} ausente o duplicada en la IPA")
    elif entradas[0].endswith(".fwork"):
        try:
            if z.getinfo(entradas[0]).file_size > 4096:
                raise ValueError("marcador pasa de 4 KiB")
            relativo = z.read(entradas[0]).decode(
                "utf-8").strip()
        except (UnicodeDecodeError, ValueError) as _e:
            relativo = ""
            errores.append(
                f"marcador {entradas[0]} no es UTF-8 "
                f"acotado: {_e}")
        esperado = {"lz4." + modulo.replace("/", "."),
                    modulo.rsplit("/", 1)[-1]}
        partes = relativo.split("/")
        destino = base + relativo
        if (len(partes) != 3 or partes[0] != "Frameworks"
                or partes[1] != partes[2] + ".framework"
                or partes[2] not in esperado
                or destino not in conjunto_nombres
                or not z.getinfo(destino).file_size):
            errores.append(f"marcador {entradas[0]} sin binario lz4 en la IPA: {relativo!r}")
# Módulos Python de capstone/lz4 (como en Meter Python):
for m in ("capstone/arm64.py", "lz4/__init__.py",
          "lz4/block/__init__.py", "lz4/frame/__init__.py"):
    if not any(n.endswith("/" + m)
               and z.getinfo(n).file_size > 0 for n in nombres):
        errores.append(f"falta {m} en la IPA")
# Licencias del bundle exactas contra el engine reunido
for f, origen in (("LICENSE", "../engine/peanuts/LICENSE"),
                  ("LICENSE-MIT-nxnative",
                   "../engine/apple/LICENSE")):
    if base + f in nombres and os.path.isfile(origen):
        if _ipa_igual_disco(z.getinfo(base + f), origen) \
                is False:  # r120-6: sin z.read() entero
            errores.append(f"{f} en la IPA != {origen}")
if base + "NOTICE" in nombres and not _entrada_contiene(
        z.getinfo(base + "NOTICE"), b"AmiiboAPI"):  # r120-6
    errores.append("NOTICE en la IPA sin el aviso de AmiiboAPI")
# NOTICE entero exacto contra su fuente (ronda 7): es
if base + "NOTICE" in nombres and os.path.isfile(
        "../ios/PeanutsIOS/NOTICE"):
    if _ipa_igual_disco(z.getinfo(base + "NOTICE"),
                        "../ios/PeanutsIOS/NOTICE") \
            is False:  # r120-6
        errores.append("NOTICE en la IPA != "
                       "../ios/PeanutsIOS/NOTICE")
# Licencias de capstone/lz4 dentro de la IPA (ronda 7):
for paquete in ("capstone", "lz4"):
    if not any(paquete in n.split("/")[-2:-1] or
               any(parte.startswith(paquete)
                   for parte in n.split("/")[:-1])
               for n in nombres
               if n.rsplit("/", 1)[-1].upper().startswith(
                   ("LICENSE", "COPYING"))
               and z.getinfo(n).file_size > 0):
        errores.append(f"sin licencia de {paquete} en la IPA")
# IPA == .app en disco, entrada a entrada: antes solo
app_disco = ("build/Build/Products/Release-iphoneos/"
             "PeanutsIOS.app")
for info in z.infolist():
    n = info.filename
    # Permisos legibles (ronda 9): solo se afirmaba el
    modo = info.external_attr >> 16
    if n.endswith("/"):
        if modo & 0o500 != 0o500:
            errores.append(
                f"carpeta sin r+x del dueño en la IPA: "
                f"{n} modo {modo & 0o7777:o}")
    elif not modo & 0o400:
        errores.append(
            f"archivo sin lectura del dueño en la IPA: "
            f"{n} modo {modo & 0o7777:o}")
    # Sin setuid/setgid/sticky ni escribible por todos
    if modo & 0o7000:
        errores.append(
            f"setuid/setgid/sticky en la IPA: {n} "
            f"modo {modo & 0o7777:o}")
    if modo & 0o002:
        errores.append(
            f"escribible por todos en la IPA: {n} "
            f"modo {modo & 0o7777:o}")
    if n.endswith("/") or not n.startswith(base):
        continue
    disco = os.path.join(app_disco, n[len(base):])
    if not os.path.lexists(disco):
        errores.append(f"en la IPA pero no en el .app: {n}")
    elif _ipa_igual_disco(info, disco) is False:
        # r116-2: por bloques y sin seguir symlinks
        # (ver _ipa_igual_disco); r112-4: ilegible va a
        # la lista, no traceback.
        errores.append(f"IPA != .app en disco: {n}")
    # Mach-O embebido con permiso de ejecución: solo se
    nombre = n.rsplit("/", 1)[-1]
    es_framework = re.search(
        r"/([^/]+)\.framework/\1$", n) is not None
    if (re.search(r"\.(so|dylib)(\.|$)", nombre)
            or es_framework) \
            and not (info.external_attr >> 16) & 0o111:
        errores.append(f"Mach-O sin permiso x en la IPA: {n}")
# Y al revés (ronda 6): la ronda 5 solo recorría las
en_ipa = set(nombres)
# r107-2: sin .app en disco, listdir reventaba y los
# errores acumulados nunca se imprimian.
# r116-3: isdir/isfile seguian el enlace: un symlink a
# carpeta se recorria como carpeta del .app y uno a
# archivo contaba como presente, sin nombrarlo,
# mientras la IPA si rechaza symlinks como entradas.
# Enlace (tambien la raiz) = error nombrado, sin
# descender.
if os.path.islink(app_disco):
    errores.append(f"symlink en el .app: {app_disco}")
elif not os.path.isdir(app_disco):
    errores.append(f"sin .app en disco: {app_disco}")
pila = [(app_disco, ())] if os.path.isdir(app_disco) \
    and not os.path.islink(app_disco) else []
while pila:
    carpeta, ancestros = pila.pop()
    real = os.path.realpath(carpeta)
    if real in ancestros:
        continue
    ancestros = ancestros + (real,)
    try:
        _nombres_disco = sorted(os.listdir(carpeta))
    except OSError as e:  # r112-4, como el hash de arriba
        errores.append(
            f"carpeta ilegible en el .app: {carpeta}: "
            f"{e.strerror or e}")
        continue
    for nombre in _nombres_disco:
        ruta = os.path.join(carpeta, nombre)
        rel = os.path.relpath(ruta, app_disco)
        if os.path.islink(ruta):  # r116-3
            errores.append(f"symlink en el .app: {rel}")
        elif os.path.isdir(ruta):
            if base + rel + "/" not in en_ipa:
                errores.append(
                    f"carpeta del .app sin entrada en la IPA: {rel}")
            pila.append((ruta, ancestros))
        elif os.path.isfile(ruta):
            if base + rel not in en_ipa:
                errores.append(
                    f"en el .app pero no en la IPA: {rel}")
        else:
            errores.append(f"no regular en el .app: {rel}")
# Recursos del bundle exactos contra su fuente en
for f in ("catalogo.json", "interruptores.json",
          "amiibo_db.tsv", "root_keys.toml",
          "standard.ttf", "OFL.txt",
          "controller-art.txt", "nintendo_ext.ttf",
          "pack/tools.zip", "pack/version.txt"):
    origen = os.path.join("../ios/PeanutsIOS", f)
    if base + f in nombres and os.path.isfile(origen):
        if _ipa_igual_disco(z.getinfo(base + f), origen) \
                is False:  # r120-6: sin z.read() entero
            errores.append(f"{f} en la IPA != {origen}")
# Y contra su origen real (ronda 8): exacto contra la
for f, origen in (
        ("root_keys.toml",
         "../engine/kits/trust/root_keys.toml"),
        ("standard.ttf", "../upstream/peanuts-native/"
         "third_party/fonts/"
         "NotoSans-Regular-subset.ttf"),
        ("OFL.txt", "../upstream/peanuts-native/"
         "third_party/fonts/OFL.txt")):
    if base + f in nombres:
        if not os.path.isfile(origen):
            errores.append(f"sin origen de {f}: {origen}")
        else:
            if _ipa_igual_disco(z.getinfo(base + f),
                                origen) is False:  # r120-6
                errores.append(f"{f} en la IPA != {origen}")
# tools.zip anidado entero, no solo no-vacío (ronda 4):
# r120-5: z.read() de tools.zip sin tope: una entrada
# plantada de GB se descomprimia entera en RAM antes
# de cualquier suelo. Tope holgado (real ~215 MB).
if base + "pack/tools.zip" in nombres and \
        z.getinfo(base + "pack/tools.zip").file_size > (1 << 30):
    errores.append("pack/tools.zip pasa de 1 GiB en la IPA")
if base + "pack/tools.zip" in nombres and \
        z.getinfo(base + "pack/tools.zip").file_size <= (1 << 30):
    datos_tools = z.read(base + "pack/tools.zip")
    try:
        tz = zipfile.ZipFile(io.BytesIO(datos_tools))
        corrupta = tz.testzip()
        if corrupta:
            errores.append(f"CRC roto en tools.zip: {corrupta}")
        tnombres = set(tz.namelist())
        for f in ("scripts/pack_ios.py",
                  "scripts/pack_android.py",
                  "scripts/pack_dump.py", "games/game.py",
                  "packer/patch_nso.py",
                  "packer/shader_split.py",
                  "kits/signing-key.pub",
                  "third_party/ryujinx/LICENSE.txt",
                  "third_party/zstd-zbic/LICENSE"):
            if f not in tnombres or tz.getinfo(f).file_size == 0:
                errores.append(f"tools.zip sin {f}")
        perfiles = sum(1 for n in tnombres if re.fullmatch(
            r"games/[0-9A-Fa-f]{16}/game\.tsv", n))
        if perfiles < 100:
            errores.append(f"tools.zip con {perfiles} perfiles "
                           "(bundled debe llevarlos todos)")
        print(f"tools.zip: {len(tnombres)} entradas, "
              f"{perfiles} perfiles")
        peso_tools = sum(tz.getinfo(n).file_size
                         for n in tnombres)
        print(f"tools.zip: {len(datos_tools)} B "
              f"comprimido, {peso_tools} B crudo")
        if len(tnombres) < 2400 or peso_tools < 500000000:
            errores.append(
                f"tools.zip {len(tnombres)} entradas/"
                f"{peso_tools} B < suelos 2400/"
                "500000000 B (¿tablas bundled "
                "caídas?)")
        # Perfiles exactos contra el catálogo y no
        ids_perfiles = {
            m.group(1).upper() for n in tnombres
            for m in [re.fullmatch(
                r"games/([0-9A-Fa-f]{16})/game\.tsv",
                n)] if m}
        if ids_catalogo is not None and \
                ids_perfiles != ids_catalogo:
            errores.append(
                "perfiles de tools.zip != catálogo: "
                f"solo en tools.zip "
                f"{sorted(ids_perfiles - ids_catalogo)[:5]}"
                f", solo en catálogo "
                f"{sorted(ids_catalogo - ids_perfiles)[:5]}")
        for n in tnombres:
            if re.fullmatch(
                    r"games/[0-9A-Fa-f]{16}/game\.tsv",
                    n) and tz.getinfo(n).file_size == 0:
                errores.append(
                    f"perfil vacío en tools.zip: {n}")
        # Modos del zip anidado (ronda 11): la IPA
        for info in tz.infolist():
            modo_t = info.external_attr >> 16
            if info.flag_bits & 0x1:
                errores.append(
                    "entrada cifrada en tools.zip: "
                    f"{info.filename}")
            # r112-2: la IPA afirmaba store/deflate y el
            # zip anidado no: un bzip2/lzma pasaba el CRC
            # aqui y el python del iPhone podia no abrirlo.
            if info.compress_type not in (0, 8):
                errores.append(
                    f"método de compresión "
                    f"{info.compress_type} en tools.zip "
                    f"(solo store/deflate): {info.filename}")
            if modo_t & 0o170000 == 0o120000:
                errores.append(
                    "symlink en tools.zip: "
                    f"{info.filename}")
            elif modo_t & 0o7777 != 0o644:
                errores.append(
                    f"modo {modo_t & 0o7777:o} != 644 "
                    f"en tools.zip: {info.filename}")
        # Prohibidos/duplicados/caja dentro del zip
        lista_t = tz.namelist()
        if len(lista_t) != len(set(lista_t)):
            errores.append("entradas duplicadas en tools.zip")
        _colision_ancestro(lista_t, "tools.zip")  # r111-1
        vistos_t = {}
        for n in lista_t:
            clave = unicodedata.normalize(
                "NFC", n).casefold()
            if clave in vistos_t and vistos_t[clave] != n:
                errores.append(
                    f"colisión caja/Unicode en tools.zip: "
                    f"{n} y {vistos_t[clave]}")
            vistos_t[clave] = n
            if n.startswith("/") or ".." in n.split("/"):
                errores.append(
                    f"ruta que escapa en tools.zip: {n}")
            # r112-2: espejo del chequeo de la IPA: «a//b»,
            # «./a», barra invertida o bidi en tools.zip
            # pasaban y al extraer se normalizaban/pisaban
            # o disfrazaban el nombre.
            _partes_t = n.rstrip("/").split("/")
            if "\\" in n or any(
                    p in ("", ".", "..") for p in _partes_t) \
                    or any(unicodedata.category(c) in
                           ("Cc", "Cf", "Zl", "Zp")
                           or (unicodedata.category(c)
                               == "Zs" and c != " ")
                           for c in n):
                errores.append(
                    "componente vacío/./.. o bidi en "
                    f"tools.zip: {n!r}")
            # Lista alineada con la de la IPA (ronda
            bajo_t = n.lower()
            nombre_t = bajo_t.rsplit("/", 1)[-1]
            if bajo_t.endswith(
                    (".keys", ".p12", ".mobileprovision",
                     ".nsp", ".xci", ".nsz", ".xcz",
                     ".ipa", ".nup", ".pnk", ".nca",
                     ".tik", ".wad", ".cia", ".iso",
                     ".pem", ".key", ".cer", ".der",
                     ".p8", ".jks", ".keystore",
                     ".pth")) \
                    or "/.git/" in n \
                    or bajo_t.endswith(".ds_store") \
                    or nombre_t.startswith(".env") \
                    or nombre_t in (
                        "sitecustomize.py",
                        "usercustomize.py",
                        "sitecustomize.pyc",
                        "usercustomize.pyc"):
                errores.append(
                    f"prohibido en tools.zip: {n}")
            if bajo_t.endswith(".pyc"):
                if "/__pycache__/" in bajo_t:
                    carpeta_t, archivo_t = n.rsplit(
                        "/__pycache__/", 1)
                    fuente_t = (
                        carpeta_t + "/" +
                        archivo_t.split(".")[0] + ".py")
                else:
                    fuente_t = n[:-4] + ".py"
                if fuente_t not in tnombres:
                    errores.append(
                        "bytecode sin fuente en "
                        f"tools.zip: {n}")
        # Obligatorios exactos contra su fuente
        for f, origen in (
                ("scripts/pack_ios.py",
                 "../tools/pack_ios.py"),
                ("scripts/pack_android.py",
                 "../upstream/peanuts-native/"
                 "scripts/pack_android.py"),
                ("scripts/pack_dump.py",
                 "../upstream/peanuts-native/"
                 "scripts/pack_dump.py"),
                ("games/game.py",
                 "../upstream/peanuts-native/"
                 "games/game.py"),
                ("packer/patch_nso.py",
                 "../upstream/peanuts-native/"
                 "packer/patch_nso.py"),
                ("packer/shader_split.py",
                 "../upstream/peanuts-native/"
                 "packer/shader_split.py"),
                ("kits/signing-key.pub",
                 "../upstream/peanuts-native/"
                 "kits/signing-key.pub"),
                ("third_party/ryujinx/LICENSE.txt",
                 "../upstream/peanuts-native/"
                 "third_party/ryujinx/LICENSE.txt"),
                ("third_party/zstd-zbic/LICENSE",
                 "../upstream/peanuts-native/"
                 "third_party/zstd-zbic/LICENSE")):
            if f in tnombres:
                if not os.path.isfile(origen):
                    errores.append(
                        f"sin origen de {f} en "
                        f"tools.zip: {origen}")
                else:
                    if _ipa_igual_disco(tz.getinfo(f),
                                        origen, tz) \
                            is False:  # r120-7
                        errores.append(
                            f"{f} en tools.zip != {origen}")
        # Eslabón Metal en tools.zip (ronda 23, sobre
        apple_fuente = {}
        carpeta_apple = "../engine/apple/tools"
        if os.path.isdir(carpeta_apple):
            try:  # r113-2: ilegible entre isdir y listdir
                _nombres_apple = sorted(os.listdir(
                    carpeta_apple))
            except OSError as e:
                errores.append(
                    f"carpeta ilegible: {carpeta_apple}: "
                    f"{e.strerror or e}")
                _nombres_apple = []
            for nombre in _nombres_apple:
                if re.fullmatch(r"dmsh_.*\.py", nombre) \
                        or nombre == "dmsh_pull.metal":
                    apple_fuente["apple-tools/" + nombre] = \
                        os.path.join(carpeta_apple, nombre)
        apple_fuente["engine/apple/gfx/nvn/"
                     "dmsh_chain.h"] = (
            "../engine/apple/gfx/nvn/dmsh_chain.h")
        if len(apple_fuente) < 20:
            errores.append(
                f"solo {len(apple_fuente)} piezas Apple "
                "en la fuente (suelo 20; ¿carpeta "
                "engine/apple/tools a medias?)")
        apple_zip = {n for n in tnombres
                     if n.startswith("apple-tools/")
                     or n == "engine/apple/gfx/nvn/"
                             "dmsh_chain.h"}
        if apple_zip != set(apple_fuente):
            errores.append(
                "apple-tools/dmsh_chain.h en tools.zip "
                "!= fuente: solo en tools.zip "
                f"{sorted(apple_zip - set(apple_fuente))[:5]}"
                ", solo en fuente "
                f"{sorted(set(apple_fuente) - apple_zip)[:5]}")
        for f, origen in sorted(apple_fuente.items()):
            if f not in tnombres:
                continue
            if not os.path.isfile(origen):
                errores.append(
                    f"sin origen de {f} en tools.zip: "
                    f"{origen}")
            elif tz.getinfo(f).file_size == 0:
                errores.append(f"tools.zip con {f} vacío")
            else:
                if _ipa_igual_disco(tz.getinfo(f), origen,
                                    tz) is False:  # r120-7
                    errores.append(
                        f"{f} en tools.zip != {origen}")
        cabecera_zip = "engine/apple/gfx/nvn/dmsh_chain.h"
        if cabecera_zip in tnombres:
            # r120-7: cabecera leida entera sin tope.
            m_cadena = re.search(
                rb'#define DMSH_CHAIN "([0-9a-f]{12})"',
                tz.read(cabecera_zip)
                if tz.getinfo(cabecera_zip).file_size
                <= (1 << 20) else b"")
            if not m_cadena:
                errores.append(
                    "dmsh_chain.h en tools.zip sin "
                    "DMSH_CHAIN de 12 hex (¿cabecera de "
                    "otra cadena o truncada?)")
            else:
                print("tools.zip: apple-tools "
                      f"{len(apple_zip)} piezas exactas, "
                      "DMSH_CHAIN "
                      f"{m_cadena.group(1).decode()}")
        # Sintaxis de todo el Python que viaja (ronda
        n_py = 0
        for n in sorted(tnombres):
            if not n.endswith(".py"):
                continue
            n_py += 1
            # r120-4: gemelo de r120-3 en tools.zip.
            if tz.getinfo(n).file_size > (16 << 20):
                errores.append(
                    f"Python de mas de 16 MiB en tools.zip: {n}")
                continue
            try:
                ast.parse(tz.read(n), filename=n,
                          feature_version=(3, 14))
            except (SyntaxError, ValueError, RecursionError,
                    MemoryError) as e:  # r111-2
                errores.append(
                    f"Python no parsea en tools.zip: "
                    f"{n}: {e}")
        print(f"tools.zip: {n_py} .py parsean (3.14)")
        if n_py < 100:
            errores.append(
                f"tools.zip con {n_py} .py < suelo 100")
    except Exception as e:
        errores.append(f"tools.zip ilegible: {e}")
    if base + "pack/version.txt" in nombres:
        _tam_sello = z.getinfo(
            base + "pack/version.txt").file_size
        sello = z.read(base + "pack/version.txt").decode(
            "utf-8", "replace").strip() \
            if _tam_sello <= 4096 else f"<{_tam_sello} bytes>"
        esperado = hashlib.sha256(
            b"tools.zip" + datos_tools).hexdigest()[:16]
        if sello != esperado:
            errores.append(f"version.txt {sello} != digest de "
                           f"tools.zip {esperado}")
for info in z.infolist():
    if (info.external_attr >> 16) & 0o170000 == 0o120000:
        errores.append(f"symlink en la IPA (sin materializar): {info.filename}")
# r107-2: getinfo/read sin la pieza lanzaban KeyError y
# los errores acumulados nunca se imprimian.
if base + "PeanutsIOS" in nombres:
    info = z.getinfo(base + "PeanutsIOS")
    if not (info.external_attr >> 16) & 0o111:
        errores.append("ejecutable sin permiso de ejecución en la IPA")
    if info.file_size == 0:
        errores.append("ejecutable vacío en la IPA")
plist = {}
if base + "Info.plist" in nombres:
    if z.getinfo(base + "Info.plist").file_size > (1 << 20):
        errores.append("Info.plist de la IPA pasa de 1 MiB")
    try:
        plist = plistlib.loads(z.read(base + "Info.plist")) \
            if z.getinfo(base + "Info.plist").file_size \
            <= (1 << 20) else {}
    except Exception as e:
        errores.append(f"Info.plist de la IPA ilegible: {e}")
    if not isinstance(plist, dict):
        errores.append(f"Info.plist de la IPA no es dict: {type(plist)}")
        plist = {}
if plist.get("CFBundleIdentifier") != "dev.peanuts.ios":
    errores.append(f"bundle id en IPA: {plist.get('CFBundleIdentifier')}")
if version_esperada is not None and \
        plist.get("CFBundleShortVersionString") != version_esperada:
    errores.append(f"versión en IPA: {plist.get('CFBundleShortVersionString')} != {version_esperada}")
if build_esperado is not None and \
        plist.get("CFBundleVersion") != build_esperado:
    errores.append(f"build en IPA: {plist.get('CFBundleVersion')} != {build_esperado}")
# Peso por pieza (r82/r83), forma bundled actual:
# tools.zip = 282 perfiles+tablas, 675 MiB crudos,
# deflate 150-215 MB (suelo 100 MB; sin tablas
# ~7,6 MB, pasaba el suelo r82 de 4 MB). .app
# 235-265 MB (suelo 170), IPA 190-210 (suelo 120).
# Si Sebastián elige remote, revertir estos suelos.
# Inventario impreso:
peso = {}
for info in z.infolist():
    if info.filename.startswith(base) and \
            not info.filename.endswith("/"):
        pieza = info.filename[len(base):].split("/")[0]
        peso[pieza] = peso.get(pieza, 0) + info.file_size
# r120-8: una linea por pieza sin tope (millones de
# primer nivel plantados inundaban el log; r117-1
# acoto errores, no este inventario) y nombre sin cota.
for pieza in sorted(peso, key=lambda p: (-peso[p], p))[:20]:  # r270 cierre: desempate por nombre restaurado (r248)
    print(f"peso .app {_corto(pieza)}: {peso[pieza]} B")
if len(peso) > 20:
    print(f"peso .app: ... y {len(peso) - 20} piezas mas")
print(f"peso .app total sin comprimir: "
      f"{sum(peso.values())} B")
suelos_peso = {
    "PeanutsIOS": 20000000, "pack": 100000000,
    "python": 15000000, "Frameworks": 8000000,
    "catalogo.json": 50000,
    "interruptores.json": 250000,
    "amiibo_db.tsv": 60000, "standard.ttf": 200000,
    "LICENSE": 20000, "NOTICE": 1000, "OFL.txt": 2000,
    "controller-art.txt": 250000,
    "nintendo_ext.ttf": 2000,
    "root_keys.toml": 100, "Assets.car": 10000,
    "Info.plist": 500}
for pieza, suelo in suelos_peso.items():
    if peso.get(pieza, 0) < suelo:
        errores.append(
            f"peso {pieza} {peso.get(pieza, 0)} B < "
            f"suelo {suelo} B (¿pieza caída o a medias?)")
if sum(peso.values()) < 170000000:
    errores.append(
        f"peso .app {sum(peso.values())} B < suelo "
        "170000000 B (¿tablas bundled/tools fuera?)")
for ruta, suelo in (
        ("pack/tools.zip", 100000000),
        ("Frameworks/Python.framework/Python", 3000000),
        ("Frameworks/libcapstone.dylib", 1000000)):
    if base + ruta not in nombres or \
            z.getinfo(base + ruta).file_size < suelo:
        errores.append(
            f"peso {ruta} < suelo {suelo} B en la IPA")
for n in nombres:
    if n.endswith("capstone/lib/libcapstone.dylib") and \
            z.getinfo(n).file_size < 1000000:
        errores.append(
            f"peso {n} < suelo 1000000 B en la IPA")
# r121-8: version/build del plist (hasta 1 MiB) salian
# enteros en la linea final, fuera del _corto de errores.
print(f"IPA: {len(nombres)} entradas, versión {_corto(plist.get('CFBundleShortVersionString'))} build {_corto(plist.get('CFBundleVersion'))}")
_imprimir_errores(errores)  # r117-1
sys.exit(1 if errores else 0)
