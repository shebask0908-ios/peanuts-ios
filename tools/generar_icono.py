#!/usr/bin/env python3
"""Genera el icono de la app: cacahuete simple sobre crema, 1024x1024.

Escribe ios/PeanutsIOS/Assets.xcassets/AppIcon.appiconset/ con el PNG
(sin canal alfa: actool lo exige para el icono) y su Contents.json.
Solo stdlib (r90): CI lo genera sin Pillow ni red, así el PNG
(150 KB) no viaja en ci-repo. Mismo diseño y mismos puntos que la
versión Pillow; solo cambia el antialias de la rotación (bilineal).
Determinista: imprime el sha256 de los píxeles RGB y el workflow
lo afirma exacto.

Uso: python3 tools/generar_icono.py
"""
import hashlib
import json
import math
import os
import random
import struct
import sys
import tempfile
import zlib

RAIZ = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DESTINO = os.path.join(RAIZ, "ios", "PeanutsIOS", "Assets.xcassets",
                       "AppIcon.appiconset")
LADO = 1024
CREMA = (255, 243, 214)
CASCARA = (217, 160, 91)
CASCARA_OSCURA = (138, 90, 43)
PUNTO = (176, 116, 54)
# Dos lóbulos (arriba algo menor) unidos por la cintura central.
LOBULOS = [(322, 150, 702, 560), (297, 440, 727, 900)]


def _intervalos(y, encoger=0):
    """Intervalos x de la unión de lóbulos en la fila y."""
    out = []
    for x0, y0, x1, y1 in LOBULOS:
        cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
        rx, ry = (x1 - x0) / 2 - encoger, (y1 - y0) / 2 - encoger
        d = (y + 0.5 - cy) / ry
        if abs(d) < 1:
            dx = rx * math.sqrt(1 - d * d)
            out.append((cx - dx, cx + dx))
    out.sort()
    union = []
    for a, b in out:
        if union and a <= union[-1][1]:
            union[-1] = (union[-1][0], max(union[-1][1], b))
        else:
            union.append((a, b))
    return union


def _rellenar(fila, intervalos, color):
    for a, b in intervalos:
        ia = max(0, math.ceil(a - 0.5))
        ib = min(LADO - 1, math.floor(b - 0.5))
        for x in range(ia, ib + 1):
            fila[x * 4:x * 4 + 4] = bytes(color + (255,))


def _capa():
    """Cacahuete vertical RGBA: silueta oscura, interior, puntos.

    El contorno es la banda entre la silueta y su erosión (11 px,
    como el MinFilter(23) de Pillow), así la cintura queda limpia
    sin líneas de unión entre elipses.
    """
    capa = [bytearray(LADO * 4) for _ in range(LADO)]
    interiores = []
    for y in range(LADO):
        _rellenar(capa[y], _intervalos(y), CASCARA_OSCURA)
        interior = _intervalos(y, 11)
        interiores.append(interior)
        _rellenar(capa[y], interior, CASCARA)
    # Textura de cáscara: puntos deterministas dentro del interior.
    rng = random.Random(20261227)
    for x0, y0, x1, y1 in LOBULOS:
        for _ in range(170):
            ang = rng.uniform(0, 2 * math.pi)
            radio = math.sqrt(rng.uniform(0, 0.8))
            px = (x0 + x1) / 2 + radio * (x1 - x0) / 2 * math.cos(ang)
            py = (y0 + y1) / 2 + radio * (y1 - y0) / 2 * math.sin(ang)
            r = rng.uniform(4, 8)
            for y in range(max(0, int(py - r)),
                           min(LADO - 1, int(py + r) + 1)):
                dy = y + 0.5 - py
                if abs(dy) >= r:
                    continue
                dx = math.sqrt(r * r - dy * dy)
                recorte = [(max(a, px - dx), min(b, px + dx))
                           for a, b in interiores[y]]
                _rellenar(capa[y],
                          [(a, b) for a, b in recorte if a <= b], PUNTO)
    return capa


def pixeles():
    """RGB 1024x1024: la capa girada 18° sobre crema (bilineal)."""
    capa = _capa()
    ang = math.radians(18)
    ca, sa = math.cos(ang), math.sin(ang)
    filas = []
    for y in range(LADO):
        fila = bytearray(LADO * 3)
        dy = y + 0.5 - LADO // 2
        # Rotación inversa incremental por x.
        sx = LADO // 2 + (0.5 - LADO // 2) * ca - dy * sa - 0.5
        sy = LADO // 2 + (0.5 - LADO // 2) * sa + dy * ca - 0.5
        for x in range(LADO):
            if -1 < sx < LADO and -1 < sy < LADO:
                x0, y0 = math.floor(sx), math.floor(sy)
                fx, fy = sx - x0, sy - y0
                r = g = b = alfa = 0.0
                for yy, wy in ((y0, 1 - fy), (y0 + 1, fy)):
                    if 0 <= yy < LADO:
                        crow = capa[yy]
                        for xx, wx in ((x0, 1 - fx), (x0 + 1, fx)):
                            if 0 <= xx < LADO:
                                w = wx * wy
                                i = xx * 4
                                aa = crow[i + 3] / 255
                                r += crow[i] * aa * w
                                g += crow[i + 1] * aa * w
                                b += crow[i + 2] * aa * w
                                alfa += aa * w
                fila[x * 3] = round(r + CREMA[0] * (1 - alfa))
                fila[x * 3 + 1] = round(g + CREMA[1] * (1 - alfa))
                fila[x * 3 + 2] = round(b + CREMA[2] * (1 - alfa))
            else:
                fila[x * 3:x * 3 + 3] = bytes(CREMA)
            sx += ca
            sy += sa
        filas.append(bytes(fila))
    return filas


def _chunk(tipo, datos):
    return (struct.pack(">I", len(datos)) + tipo + datos
            + struct.pack(">I", zlib.crc32(tipo + datos) & 0xFFFFFFFF))


def png(filas):
    raw = b"".join(b"\x00" + f for f in filas)
    return (b"\x89PNG\r\n\x1a\n"
            + _chunk(b"IHDR",
                     struct.pack(">IIBBBBB", LADO, LADO, 8, 2, 0, 0, 0))
            + _chunk(b"IDAT", zlib.compress(raw, 9))
            + _chunk(b"IEND", b""))


def main():
    # Sin argumentos (r91): antes argv se ignoraba y un --help o
    # un typo regeneraba y sobrescribia icono y Contents.json
    # con rc 0, como si se hubiera pedido.
    if len(sys.argv) > 1:
        sys.exit("uso: python3 tools/generar_icono.py")
    # Cerrojo (r93), como los demas generadores: sin el, el
    # parcial del icono caia dentro de la subida si preparar
    # caminaba ios/ a la vez.
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from ci_reunir_motor import _bloquear
    _bloquear()
    # r111-4: validar la cadena antes de pixeles() (el
    # calculo caro) y con salida limpia si un componente
    # existe y no es carpeta: makedirs moria con
    # FileExistsError/NotADirectoryError (traceback).
    _actual = RAIZ
    for _parte in ("ios", "PeanutsIOS", "Assets.xcassets",
                   "AppIcon.appiconset"):
        _actual = os.path.join(_actual, _parte)
        if os.path.islink(_actual):
            sys.exit(f"{_actual}: symlink no admitido en el icono")
        if os.path.lexists(_actual) \
                and not os.path.isdir(_actual):
            sys.exit(f"{_actual}: existe y no es carpeta; "
                     "no se escribe el icono")
    filas = pixeles()
    # Sin seguir symlinks ni dejar truncados (r92): era el unico
    # generador que escribia directo — un AppIcon.appiconset
    # enlazado redirigia el PNG fuera del arbol con rc 0, y un
    # corte a mitad dejaba el icono/Contents.json a medias para
    # que preparar lo leyera roto. Como generar_proyecto:
    # temporal unico en la misma carpeta + replace atomico.
    # r93: la cadena entera, no solo los dos ultimos niveles —
    # con ios/PeanutsIOS enlazado se escribia fuera igual
    # (probado en sandbox).
    _actual = RAIZ
    for _parte in ("ios", "PeanutsIOS", "Assets.xcassets",
                   "AppIcon.appiconset"):
        _actual = os.path.join(_actual, _parte)
        if os.path.islink(_actual):
            sys.exit(f"{_actual}: symlink no admitido en el icono")
    try:
        os.makedirs(DESTINO, exist_ok=True)
    except OSError as e:
        sys.exit(f"{DESTINO}: no se pudo crear: "
                 f"{e.strerror or e}")
    contenidos = {
        "images": [{"filename": "AppIcon-1024.png", "idiom": "universal",
                    "platform": "ios", "size": "1024x1024"}],
        "info": {"author": "xcode", "version": 1},
    }
    salidas = {
        os.path.join(DESTINO, "AppIcon-1024.png"): png(filas),
        os.path.join(DESTINO, "Contents.json"):
            (json.dumps(contenidos, indent=2) + "\n").encode(),
        os.path.join(os.path.dirname(DESTINO), "Contents.json"):
            (json.dumps({"info": {"author": "xcode", "version": 1}},
                        indent=2) + "\n").encode(),
    }
    # r109-1: validar las tres salidas antes de escribir
    # ninguna; el Contents.json padre enlazado se detectaba
    # con el PNG ya reemplazado (conjunto a medias).
    for ruta in salidas:
        if os.path.islink(ruta) or (os.path.lexists(ruta)
                                    and not os.path.isfile(ruta)):
            sys.exit(f"{ruta}: salida no regular; no se escribe")
    # r114-3: r109-1 validaba las tres antes de escribir,
    # pero se escribian y reemplazaban una a una: un fallo
    # de disco/permiso en la segunda dejaba el conjunto
    # mezclado nuevo/viejo, y mkstemp/chmod/replace/fsync
    # sin red morian con traceback. Como generar_proyecto:
    # los tres temporales completos y fsyncados primero,
    # luego los tres replace; error limpio y sin parciales.
    temporales = {}
    try:
        for ruta, datos in salidas.items():
            fd, temporal = tempfile.mkstemp(
                dir=os.path.dirname(ruta),
                prefix="." + os.path.basename(ruta) + ".")
            temporales[ruta] = temporal
            os.chmod(temporal, 0o644)
            with os.fdopen(fd, "wb") as f:
                f.write(datos)
                f.flush()
                os.fsync(f.fileno())
        for ruta, temporal in temporales.items():
            os.replace(temporal, ruta)
            # r112-6: el parcial iba fsyncado pero no la
            # carpeta: un corte podia perder el replace.
            _fd_dir = os.open(os.path.dirname(ruta),
                              os.O_RDONLY)
            try:
                os.fsync(_fd_dir)
            finally:
                os.close(_fd_dir)
    except OSError as e:
        sys.exit(f"icono: no se pudo escribir: "
                 f"{e.strerror or e}")
    finally:
        for temporal in temporales.values():
            try:
                if os.path.lexists(temporal):
                    os.unlink(temporal)
            except OSError:
                pass
    print("icono sha256 RGB",
          hashlib.sha256(b"".join(filas)).hexdigest())
    print("escrito", os.path.relpath(DESTINO, RAIZ))


if __name__ == "__main__":
    main()
