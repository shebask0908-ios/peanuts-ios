#!/usr/bin/env python3
# The host's own Metal shaders (dm/gfx/msl/<name>.metal: clears, copies, the present, index conversions, geometry packing, ...), compiled when the host is built, so the host
# never compiles MSL source at run time. MTL4Compiler's newLibraryWithDescriptor: with a source compiles it through the MTLDevice (it calls newLibraryWithSource:), which
# the Metal performance HUD reports ("Compiled 2 shaders ... Consider adopting MTL4Compiler") and which held the submitting thread about 50 ms per library on an iPhone.
# Writes one C header (the host Makefile includes its directory; dm/gfx/nvn/host_msl.m reads it) with, per library, its name, its source (the fallback when the library
# is missing) and the metallib compiled for the SDK. Without the Metal toolchain the header has the sources only: the host then compiles them and says so in a [RED] line.
# Each run rechecks the compiler, SDK, deployment target and source contents. Matching inputs reuse the header without compiling; a toolchain installed after a source-only
# build regenerates the libraries. The header is written only when it changes, so an unchanged run does not rebuild the host.
# Usage: host_msl.py --sdk macosx|iphoneos [--min <OS version>] <header> <name.metal>...
import argparse, hashlib, os, re, stat, subprocess, sys, tempfile

ap = argparse.ArgumentParser()
ap.add_argument('--sdk', required=True, choices=['macosx', 'iphoneos'])
ap.add_argument('--min', help='the lowest OS version the libraries must load on (iphoneos: the app\'s deployment target)')
ap.add_argument('out')
ap.add_argument('sources', nargs='+')
a = ap.parse_args()
# r121-9: argv (--min, salida) entero en los errores:
# un valor de MB inundaba el log de CI. Acotar a 80.
def _corto(texto):
    # r143 (03-5): una ruta con saltos/ESC forjaba lineas del log de CI.
    texto = ''.join(c if 0x20 <= ord(c) < 0x7f else '?' for c in str(texto))
    return texto if len(texto) <= 80 else texto[:80] + '...'
# r116 (03-6): --min se interpolaba sin validar en el flag de version
# r122-6: la forma admitia MB de digitos (argv) que
# viajaban al flag del compilador y al error con el
# comando entero; una version real cabe en 3x3 digitos.
if a.min is not None and not re.fullmatch(r'\d{1,3}(\.\d{1,3}){0,2}', a.min):
    ap.error(f'--min {_corto(a.min)!r} no es una version (digitos y puntos)')  # r121-9

def c_str(data):
    # r102: escapar todo lo no imprimible sobre los bytes tal cual. Antes
    # solo se escapaban \\ y ": un .metal con CRLF dejaba un \r crudo en
    # el literal C (la fuente del fallback ya no era byte a byte la del
    # metallib) y lo no ASCII dependía de la codificación por defecto.
    def esc(line):
        out = []
        for b in line:
            if b == 0x5c: out.append('\\\\')
            elif b == 0x22: out.append('\\"')
            elif b == 0x0d: out.append('\\r')
            elif b == 0x09: out.append('\\t')
            elif 0x20 <= b < 0x7f: out.append(chr(b))
            else: out.append(f'\\{b:03o}')   # octal de 3 dígitos: inequívoco ante un dígito siguiente
        return ''.join(out)
    lines = data.split(b'\n')
    return '\n'.join(f'    "{esc(l)}\\n"' for l in lines[:-1]) + (f'\n    "{esc(lines[-1])}"' if lines[-1] else '') or '    ""'

def c_lit(s):
    return c_str(s.encode()).strip()  # r103: nombre/versión escapados como la fuente

def sym_name(name):
    # r102: el basename sin sanear generaba C inválido (mi-shader.metal ->
    # k_host_msl_src_mi-shader). El símbolo se sanea; el nombre en la tabla
    # sigue siendo el basename, que es lo que host_msl_lib busca.
    sym = re.sub(r'[^A-Za-z0-9_]', '_', name)
    return sym if sym and not sym[0].isdigit() else '_' + sym

# Peanuts iOS: fuera de macOS no hay xcrun; se genera la cabecera solo con
# fuentes (el host las compila en runtime y lo dice en [RED]) y CI macOS la
# regenera con el Metal toolchain.
def run_xcrun(cmd, timeout, **kw):
    # r115-10: xcrun sin timeout colgaba la generacion
    # hasta el timeout externo del job, sin mensaje
    # propio (cache corrupta, licencia pendiente).
    try:
        return subprocess.run(cmd, timeout=timeout, **kw)
    except subprocess.TimeoutExpired:
        sys.exit(f'host_msl.py: timeout ({timeout}s) en '
                 f'{_corto(" ".join(cmd))}')  # r122-6

def _xcrun_corto(cmd):
    # r122-7: capture_output cargaba la salida entera de
    # xcrun en RAM (un xcrun roto/plantado escupiendo GB
    # en --version) y ver viajaba entero al resumen y a
    # la cabecera. Salida a temporal, leer 64 KiB+1 y
    # descartar si pasa; OSError (sin permiso de
    # ejecucion, no solo ausente) = sin compilador.
    try:
        with tempfile.TemporaryFile() as _f:
            r = run_xcrun(cmd, 120, stdout=_f,
                          stderr=subprocess.DEVNULL)
            _f.seek(0)
            datos = _f.read(65537)
    except OSError:
        return 1, ''
    if len(datos) > 65536:
        return 1, ''
    return r.returncode, datos.decode('utf-8', 'replace')
_rc, _sal = _xcrun_corto(['xcrun', '-sdk', a.sdk, 'metal', '--version'])
if _rc != 0 or not _sal:
    _rc, _sal = _xcrun_corto(['xcrun', '--kill-cache', '-sdk', a.sdk, 'metal', '--version'])
ver = _sal.splitlines()[0].strip()[:200] if _rc == 0 and _sal else ''
_rc, _sal = _xcrun_corto(['xcrun', '-sdk', a.sdk, '--show-sdk-path'])
sdk = _sal.strip()[:4096] if _rc == 0 else ''
def leer_fuente(src):
    # r116-8: open(src, 'rb').read() sin red, tope ni
    # identidad: una fuente ausente/ilegible moria con
    # traceback (no con el error limpio de r115-10), un
    # symlink se seguia y un .metal enorme se cargaba
    # entero y viajaba escapado a la cabecera C.
    # O_NOFOLLOW, regular afirmado y tope holgado
    # (16 MiB, como leer_texto de generar_catalogo;
    # las fuentes reales son de pocos KB), con error
    # limpio que nombra la fuente.
    try:
        fd = os.open(src, os.O_RDONLY
                     | getattr(os, 'O_NOFOLLOW', 0)
                     | getattr(os, 'O_NONBLOCK', 0))
    except OSError as e:
        sys.exit(f'host_msl.py: {_corto(src)}: no se pudo leer '
                 f'({e.strerror or e})')
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            sys.exit(f'host_msl.py: {_corto(src)}: no es un '
                     'archivo regular')
        trozos, total = [], 0
        while True:
            trozo = os.read(fd, 65536)
            if not trozo:
                break
            total += len(trozo)
            if total > (16 << 20):
                sys.exit(f'host_msl.py: {_corto(src)}: pasa de '
                         '16 MiB; no es una fuente .metal '
                         'del host')
            trozos.append(trozo)
        return b''.join(trozos)
    except OSError as e:
        sys.exit(f'host_msl.py: {_corto(src)}: no se pudo leer '
                 f'({e.strerror or e})')
    finally:
        os.close(fd)
sources = [(src, leer_fuente(src)) for src in sorted(a.sources)]
# r102: dos fuentes con el mismo basename colisionaban en símbolos y en la
# tabla (host_msl_lib devolvía la primera); y dos basenames distintos pueden
# sanear al mismo símbolo. Ambos casos paran con el nombre culpable.
seen_names, seen_syms = {}, {}
for src, _ in sources:
    name = os.path.splitext(os.path.basename(src))[0]
    # r143 (03-5): ".metal" daba nombre ".metal" en la tabla, que
    # host_msl_lib nunca pide (pide el stem): biblioteca inalcanzable.
    if not name or name.startswith('.'): sys.exit(f'host_msl.py: {_corto(src)}: nombre de shader vacio')
    if name in seen_names: sys.exit(f'host_msl.py: duplicate shader name {_corto(name)} ({_corto(seen_names[name])} and {_corto(src)})')  # r122-6
    seen_names[name] = src
    sym = sym_name(name)
    if sym in seen_syms: sys.exit(f'host_msl.py: shader names {_corto(seen_syms[sym])} and {_corto(name)} both map to C symbol {_corto(sym)}')  # r122-6
    seen_syms[sym] = name
# The generator itself is an input too: a changed compile flag or header format must invalidate an existing library.
# r120 (03-9): open(__file__).read() sin red ni tope: un generador
# ilegible/enorme moria con traceback o se cargaba entero. Acotado
# como las fuentes (16 MiB) y con error limpio.
try:
    with open(__file__, 'rb') as _f:
        _propio = _f.read((16 << 20) + 1)
except OSError as e:
    sys.exit(f'host_msl.py: no se pudo leer el generador ({e.strerror or e})')
if len(_propio) > (16 << 20):
    sys.exit('host_msl.py: el generador pasa de 16 MiB; no es este script')
inputs = hashlib.sha256(repr((a.sdk, a.min, ver, sdk, sources)).encode() + _propio).hexdigest()
stamp = f'// Inputs: {inputs}'
# r143 (03-5): _tope_prev solo existia si la salida ya estaba al
# empezar; si aparecia durante la compilacion, la comparacion final
# moria con NameError en vez del error limpio de escritura.
_tope_prev = (sum(len(t) for _, t in sources) + (64 << 20)) * 4 + (1 << 20)
if os.path.exists(a.out):
    # r102: reutilizar solo si la cabecera entera casa con su hash; antes
    # bastaba la segunda línea (el stamp) y una cabecera truncada/corrupta
    # con el stamp intacto se reutilizaba tal cual.
    # r120 (03-9): la cabecera previa se leia entera sin tope (una
    # salida ajena enorme se cargaba en memoria dos veces). Tope
    # holgado: fuentes escapadas + metallibs escapados + margen.
    _tope_prev = (sum(len(t) for _, t in sources) + (64 << 20)) * 4 + (1 << 20)
    try:
        with open(a.out, encoding='utf-8', newline='') as f: prev = f.read(_tope_prev + 1)
        if len(prev) > _tope_prev: prev = ''
    except (OSError, UnicodeDecodeError):
        prev = ''
    plines = prev.split('\n')
    if len(plines) > 3 and plines[1] == stamp and plines[2].startswith('// Sha256: '):
        body = '\n'.join(plines[3:])
        if hashlib.sha256(body.encode()).hexdigest() == plines[2][len('// Sha256: '):].strip(): sys.exit(0)
if not ver: print(f'host_msl.py: no Metal compiler for {a.sdk} (xcodebuild -downloadComponent MetalToolchain): the host compiles its shaders at run time', file=sys.stderr)
out = ['// Generated by dm/gfx/tools/host_msl.py from dm/gfx/msl/*.metal: do not edit', stamp, '// Sha256: (relleno abajo)', f'#define HOST_MSL_SDK "{a.sdk}"', f'#define HOST_MSL_COMPILER {c_lit(ver or "none")}']
ents = []
with tempfile.TemporaryDirectory() as td:
    for src, text in sources:
        name = os.path.splitext(os.path.basename(src))[0]
        sym = sym_name(name)
        lib = b''
        if ver:
            ml = os.path.join(td, sym + '.metallib')
            # r119 (03-10): se compilaba src por path otra vez; si la
            # fuente cambiaba entre leerla y compilarla, el metallib
            # era de otros bytes que la fuente incrustada y el stamp.
            # Se compila la copia exacta leida (sin includes relativos:
            # las fuentes del host solo incluyen <metal_stdlib>).
            copia = os.path.join(td, sym + '.metal')
            try:
                with open(copia, 'wb') as _f:
                    _f.write(text)
            except OSError as e:
                sys.exit(f'host_msl.py: {_corto(src)}: no se pudo '
                         f'copiar al temporal ({e.strerror or e})')
            cmd = ['xcrun', '-sdk', a.sdk, 'metal'] + ([f'-m{"ios" if a.sdk == "iphoneos" else "macosx"}-version-min={a.min}'] if a.min else []) + ['-o', ml, copia]
            r = run_xcrun(cmd, 300)   # r115-10
            if r.returncode: sys.exit(f'host_msl.py: {_corto(src)} does not compile ({_corto(" ".join(cmd))})')  # r122-6
            # r117 (03-9): metal con retorno 0 sin metallib (o ilegible)
            # moria con traceback; y un metallib enorme viajaba entero
            # escapado a la cabecera. Error limpio y tope holgado.
            try:
                with open(ml, 'rb') as _f:
                    lib = _f.read((64 << 20) + 1)
            except OSError as e:
                sys.exit(f'host_msl.py: {_corto(src)}: metal no dejo metallib legible ({e.strerror or e})')
            if len(lib) > (64 << 20):
                sys.exit(f'host_msl.py: {_corto(src)}: metallib de mas de 64 MiB, no es un shader del host')
        out.append(f'static const char k_host_msl_src_{sym}[] =\n{c_str(text)};')
        out.append(f'static const unsigned char k_host_msl_lib_{sym}[] = {{' + ','.join(str(b) for b in lib or b'\0') + '};')
        ents.append(f'    {{{c_lit(name)}, k_host_msl_src_{sym}, k_host_msl_lib_{sym}, {len(lib)}}},')
out.append('static const struct { const char *name, *src; const unsigned char *lib; unsigned long lib_len; } k_host_msl[] = {\n' + '\n'.join(ents) + '\n};\n')
out[2] = '// Sha256: ' + hashlib.sha256('\n'.join(out[3:]).encode()).hexdigest()
text = '\n'.join(out)
# r117 (03-9): a.out directorio/ilegible/no UTF-8 entre la comprobacion
# de reutilizacion y esta comparacion moria con traceback en vez del
# error limpio de escritura de abajo.
try:
    # r120 (03-9): misma cota que la reutilizacion de arriba.
    if os.path.exists(a.out):
        with open(a.out, encoding='utf-8', newline='') as _f: _prev = _f.read(_tope_prev + 1)
        if len(_prev) > _tope_prev: _prev = None
    else:
        _prev = None
except (OSError, UnicodeDecodeError):
    _prev = None
if _prev != text:
    out_dir = os.path.dirname(a.out) or '.'
    # r104: temporal único por proceso (O_EXCL vía NamedTemporaryFile)
    # en el mismo directorio: dos generaciones concurrentes sobre la
    # misma salida compartían a.out + '.tmp' y podían publicar una
    # cabecera mezclada o truncada de la otra.
    tmp = None
    try:
        # r118 (03-10): makedirs estaba fuera de este try: un
        # out_dir que existe como fichero o sin permiso moria con
        # traceback en vez del error limpio de escritura de abajo.
        os.makedirs(out_dir, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', newline='\n', dir=out_dir,
                                         prefix=os.path.basename(a.out) + '.', suffix='.tmp', delete=False) as f:
            tmp = f.name
            # NamedTemporaryFile crea 0600; la cabecera publicada
            # conserva el modo que daba open() con la umask vigente.
            um = os.umask(0); os.umask(um); os.chmod(tmp, 0o666 & ~um)
            f.write(text)
            # r116-9: sin fsync del temporal ni de la
            # carpeta, un corte podia perder el replace
            # y dejar la cabecera vieja como si fuera la
            # nueva generacion (r112-6 en los demas
            # generadores).
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, a.out)
        tmp = None
        _fd_dir = os.open(out_dir, os.O_RDONLY)
        try:
            os.fsync(_fd_dir)
        finally:
            os.close(_fd_dir)
    except OSError as e:
        sys.exit(f'host_msl.py: {_corto(a.out)}: no se pudo '  # r122-6
                 f'escribir ({e.strerror or e})')
    finally:
        if tmp is not None:
            try: os.unlink(tmp)
            except OSError: pass
print(f'host_msl.py: {len(ents)} libraries for {a.sdk}' + (f' ({ver})' if ver else ', sources only') + f' in {_corto(a.out)}', file=sys.stderr)  # r121-9
