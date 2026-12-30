#!/bin/sh
set -eu
case "${1:-}" in
    -h|--help) [ $# -eq 1 ] || { echo "uso: sh tools/preparar_packer_ios.sh [upstream/peanuts-native]" >&2; exit 1; }; echo "uso: sh tools/preparar_packer_ios.sh [upstream/peanuts-native]"; exit 0;;
    -*) echo "uso: sh tools/preparar_packer_ios.sh [upstream/peanuts-native]" >&2; exit 1;;
esac
[ $# -le 1 ] || { echo "uso: sh tools/preparar_packer_ios.sh [upstream/peanuts-native]" >&2; exit 1; }
UPSTREAM=${1:-upstream/peanuts-native}
RAIZ=$(pwd)
# Desde otra carpeta, STAGE/rm -rf caían en un árbol ajeno y el
[ -f "$RAIZ/tools/pack_ios.py" ] && [ -d "$RAIZ/ios/PeanutsIOS" ] || {
    echo "ERROR packer: hay que correrlo desde la raíz de peanuts-ios" >&2; exit 1; }
[ -d "$UPSTREAM/packer" ] || {
    echo "ERROR packer: no existe $UPSTREAM/packer (upstream sin clonar)" >&2; exit 1; }
STAGE=$RAIZ/engine/packer-stage
DL=$STAGE/dl
# Stage por enlace: rm -rf app_packages y las descargas caían
if [ -L "$RAIZ/engine" ] || [ -L "$STAGE" ] || [ -L "$DL" ]; then
    echo "ERROR packer: engine/packer-stage es un enlace; no se toca" >&2; exit 1
fi
for _d in "$RAIZ/engine" "$STAGE" "$DL"; do
    if [ -L "$_d" ]; then
        echo "ERROR packer: $_d es un enlace; no se toca" >&2; exit 1
    fi
    [ -d "$_d" ] || mkdir "$_d" || {
        echo "ERROR packer: no se pudo crear $_d" >&2; exit 1; }
    [ -d "$_d" ] && [ ! -L "$_d" ] || {
        echo "ERROR packer: $_d no es carpeta real" >&2; exit 1; }
done
# Dos preparar a la vez sobre el mismo stage se borraban
[ -L "$STAGE/.preparar.lock" ] && {
    echo "ERROR packer: $STAGE/.preparar.lock es un enlace; no se toca" >&2; exit 1; }
if [ -e "$STAGE/.preparar.lock" ] && [ ! -f "$STAGE/.preparar.lock" ]; then
    echo "ERROR packer: $STAGE/.preparar.lock no es un archivo regular; no se toca" >&2; exit 1
fi
exec 9>"$STAGE/.preparar.lock"
python3 -I -S -c 'import fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(3)' || {
    echo "ERROR packer: ya hay un preparar_packer_ios en marcha sobre $STAGE" >&2
    exit 1
}
# app_packages se limpia más abajo
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
CC="xcrun --sdk iphoneos clang -target arm64-apple-ios26.0 -isysroot $SDK"
PYV=3.14.6

falla() { echo "ERROR packer: $1" >&2; exit 1; }
comprueba_macho() { # archivo simbolo
    [ -f "$1" ] || falla "falta $1"
    [ "$(lipo -archs "$1")" = "arm64" ] || falla "$1 no es arm64: $(lipo -archs "$1")"
    [ "$(xcrun vtool -show-build "$1" | awk '$1 == "platform" {print $2}')" = "IOS" ] \
        || falla "$1 no es para dispositivo iOS"
    MINOS=$(xcrun vtool -show-build "$1" | awk '$1 == "minos" {print $2}')
    echo "$1: arm64, minos $MINOS"
    # 26.0 exacto o anterior: 26.1 ya no arrancaría en iOS 26.0.
    # r120-9: [0-9].* casaba «27.0»/«99.0» (digito +
    # resto): un minos mayor que 26.0 pasaba la puerta
    # que existe para rechazarlo. Forma exacta <= 26.0.
    case "$MINOS" in 26|26.0|26.0.0|2[0-5]|2[0-5].[0-9][0-9]*|2[0-5].[0-9][0-9]*.[0-9][0-9]*|1[0-9]|1[0-9].[0-9][0-9]*|1[0-9].[0-9][0-9]*.[0-9][0-9]*|[0-9]|[0-9].[0-9][0-9]*|[0-9].[0-9][0-9]*.[0-9][0-9]*) ;; *) falla "$1 minos $MINOS > 26.0";; esac
    if [ -n "${2:-}" ]; then
        nm -gU "$1" | grep -q " _$2\$" || falla "$1 no exporta $2"
    fi
}
mv_seguro() { # origen destino
    if [ -L "$2" ] || [ -d "$2" ]; then rm -rf "$2"; fi
    mv "$1" "$2"
    [ -f "$2" ] && [ ! -L "$2" ] \
        || falla "destino $2 no es archivo regular tras mv"
}
cp_seguro() { # destino_dir fuentes...
    _dir=$1; shift
    # el temporal en la victima.
    [ -d "$_dir" ] && [ ! -L "$_dir" ] \
        || falla "destino $_dir no es carpeta real"
    for _src in "$@"; do
        _tmp=$(mktemp "$_dir/.cp.XXXXXX") || falla "sin temporal en $_dir"
        # r119-10: cp/chmod/mv fallando con set -e dejaba
        # el .cp.XXXXXX a medias dentro del destino
        # (app_packages/stage): el siguiente preparar o
        # el empaquetado lo veia como un archivo mas.
        # Retirar el temporal y nombrar la fuente.
        if ! cp "$_src" "$_tmp" || ! chmod 644 "$_tmp"; then
            rm -f "$_tmp"
            falla "no se pudo copiar $_src a $_dir"
        fi
        mv_seguro "$_tmp" "$_dir/$(basename "$_src")" || {
            rm -f "$_tmp"
            falla "no se pudo publicar $_src en $_dir"
        }
    done
}
mkdir_seguro() { # destino
    rm -rf "$1"
    mkdir "$1" || falla "no se pudo crear $1"
    [ -d "$1" ] && [ ! -L "$1" ] \
        || falla "$1 no es carpeta real"
}
mv_dir_seguro() { # origen destino
    if [ -e "$2" ] || [ -L "$2" ]; then
        falla "destino $2 ya existe o es enlace; no se mueve"
    fi
    mv -n "$1" "$2"
    [ ! -e "$1" ] && [ -d "$2" ] && [ ! -L "$2" ] \
        && [ ! -e "$2/$(basename "$1")" ] \
        || falla "no se pudo mover $1 a $2"
}
# Un tarball con rutas absolutas
valida_tar() { # tarball destino
    python3 -I -S - "$1" "$2" <<'PYEOF'
import gzip, os, sys, tarfile, unicodedata
# miembro se salta por seek, no por read.
class _Acotado:
    def __init__(self, f):
        self.f = f
        self.lecturas = []
        self.total_leido = 0
    def read(self, n=-1):
        if n < 0 or n > (1 << 20):
            raise ValueError(
                "cabecera pax/longname de mas de 1 MiB")
        _pos = self.f.tell()
        _datos = self.f.read(n)
        self.total_leido += len(_datos)
        if self.total_leido > (64 << 20):
            raise ValueError(
                "cabeceras tar de mas de 64 MiB")
        self.lecturas.append((_pos, _datos))
        return _datos
    def seek(self, *a):
        return self.f.seek(*a)
    def tell(self):
        return self.f.tell()
raiz = os.path.realpath(sys.argv[2])
try:
  _crudo = open(sys.argv[1], 'rb')
  _gz = gzip.GzipFile(fileobj=_crudo)
  _acotado = _Acotado(_gz)
  _t = tarfile.open(fileobj=_acotado, mode='r:')
except Exception as e:
  print(f"ERROR: tarball ilegible {sys.argv[1]}: {e}",
        file=sys.stderr)
  sys.exit(1)
try:
    with _crudo, _gz, _t as t:
        # En streaming y con topes al leer cada cabecera:
        cuenta, total = 0, 0
        vistos = {}
        enlaces = {}
        originales = {}
        duros = []
        duros_grafo = {}
        dev_ino = {}
        def resolver(base, destino_enlace):
            pila = [] if base in ('', '.') else base.split('/')
            for comp in destino_enlace.split('/'):
                if comp in ('', '.'):
                    continue
                if comp == '..':
                    if not pila:
                        return None
                    pila.pop()
                    continue
                pila.append(unicodedata.normalize(
                    'NFC', comp).casefold())
                for _salto in range(41):
                    for i in range(len(pila), 0, -1):
                        prefijo = '/'.join(pila[:i])
                        if prefijo in enlaces:
                            resto = pila[i:]
                            resuelto = enlaces[prefijo]
                            pila = ([] if resuelto in ('', '.')
                                    else resuelto.split('/')) + resto
                            break
                    else:
                        break
                else:
                    return None
            return '/'.join(pila)
        while (m := t.next()) is not None:
            cuenta += 1
            total += max(m.size, 0)
            if cuenta > 20000 or total > (2 << 30) or m.size < 0:
                sys.exit(1)
            # Nombre/objetivo sin tope
            if len(m.linkname.split('/')) > 64 \
                    or len(m.name.encode('utf-8', 'surrogateescape')) > 4096 \
                    or len(m.linkname.encode('utf-8', 'surrogateescape')) > 4096 \
                    or any(len(c.encode('utf-8', 'surrogateescape')) > 255
                           for c in m.name.split('/')) \
                    or any(len(c.encode('utf-8', 'surrogateescape')) > 255
                           for c in m.linkname.split('/')):
                sys.exit(1)
            if any(ord(c) < 32 or ord(c) == 127
                   or unicodedata.category(c) in
                   ("Cc", "Cf", "Zl", "Zp", "Cs")
                   or (unicodedata.category(c) == "Zs"
                       and c != " ")
                   for c in (m.name + m.linkname
                             + m.uname + m.gname)):
                sys.exit(1)
            for cabeceras_pax in (m.pax_headers,
                                  t.pax_headers):
                if len(cabeceras_pax) > 32 or sum(
                        len(k) + len(v.encode())
                        for k, v in cabeceras_pax.items()
                        ) > 16384:
                    sys.exit(1)
            if m.mode & 0o6000:
                sys.exit(1)
            if m.mode & ~0o7777:
                sys.exit(1)
            if any(('xattr' in k.lower()
                    and not k.lower().endswith(
                        '.com.apple.provenance'))
                   or 'acl' in k.lower()
                   or k.lower().startswith('security.')
                   or 'fflags' in k.lower()
                   or 'filemode' in k.lower()
                   or k.lower().startswith('gnu.sparse')
                   or 'realsize' in k.lower()
                   or 'holes' in k.lower()
                   or 'label' in k.lower()
                   or 'schily.priv' in k.lower()
                   or 'mac_metadata' in k.lower()
                   or 'dumpdir' in k.lower()
                   or 'gnu.volume.label' in k.lower()
                   or 'mswindows.rawdata' in k.lower()
                   or 'mswindows.fileattr' in k.lower()
                   or 'mswindows.mountpoint' in k.lower()
                   or 'capability' in k.lower()
                   or 'selinux' in k.lower()
                   or 'filetype' in k.lower()
                   or 'archtype' in k.lower()
                   or 'schily.offset' in k.lower()
                   or 'devmajor' in k.lower()
                   or 'devminor' in k.lower()
                   or 'linktype' in k.lower()
                   or 'volhdr' in k.lower()
                   or k.lower() in ('schily.dir',
                                    'sun.dir')
                   or any(_s in k.lower() for _s in (
                       'schily.major', 'schily.minor',
                       'schily.chown', 'schily.logname',
                       'schily.name', 'schily.size',
                       'schily.uid', 'schily.gid',
                       'schily.mode', 'schily.type',
                       'schily.linkname', 'schily.path',
                       'schily.mtime', 'schily.atime',
                       'schily.ctime', 'longname',
                       'longlink',
                       'schily.uname', 'schily.gname',
                       'schily.nlink', 'sun.uname',
                       'sun.gname', 'sun.nlink',
                       'sun.major', 'sun.minor',
                       'sun.uid', 'sun.gid', 'sun.mode',
                       'sun.path', 'sun.name',
                       'sun.size', 'sun.mtime',
                       'sun.type', 'sun.linkname',
                       'multi-volume', 'hardlinktarget',
                       'symlinktarget',
                       'sun.atime', 'sun.ctime',
                       'sun.birthtime',
                       'schily.birthtime',
                       'sun.creationtime',
                       'schily.creationtime',
                       'libarchive.birthtime',
                       'volume.header',
                       'schily.rdev', 'sun.rdev',
                       'schily.devname',
                       'sun.devname',
                       'schily.inode', 'sun.inode',
                       'libarchive.dev',
                       'libarchive.ino',
                       'libarchive.rdev', 'gnu.dev',
                       'gnu.ino',
                       'sun.logname', 'sun.chown',
                       'libarchive.major',
                       'libarchive.minor',
                       'libarchive.uid', 'libarchive.gid',
                       'libarchive.mode',
                       'libarchive.type',
                       'libarchive.path',
                       'libarchive.name',
                       'libarchive.size',
                       'libarchive.mtime',
                       'libarchive.atime',
                       'libarchive.ctime',
                       'libarchive.uname',
                       'libarchive.gname',
                       'libarchive.nlink',
                       'libarchive.linkname',
                       'libarchive.logname',
                       'libarchive.chown',
                       'libarchive.inode', 'gnu.major',
                       'gnu.minor', 'gnu.uid', 'gnu.gid',
                       'gnu.mode', 'gnu.type', 'gnu.path',
                       'gnu.name', 'gnu.size',
                       'gnu.mtime', 'gnu.uname',
                       'gnu.gname', 'gnu.nlink',
                       'gnu.linkname', 'gnu.logname',
                       'gnu.chown', 'gnu.inode',
                       'mswindows.reparse',
                       'schily.hardlink',
                       'sun.hardlink',
                       'gnu.birthtime',
                       'gnu.creationtime',
                       'libarchive.hardlink',
                       'gnu.hardlink', 'schily.symlink',
                       'sun.symlink',
                       'libarchive.symlink',
                       'gnu.symlink',
                       'mswindows.symlink',
                       'schily.sparse', 'sun.sparse',
                       'libarchive.sparse',
                       'schily.flags', 'sun.flags',
                       'libarchive.flags', 'gnu.flags',
                       'mswindows.flags',
                       'gnu.atime', 'gnu.ctime',
                       'mswindows.hardlink',
                       'mswindows.sparse',
                       'mswindows.birthtime',
                       'mswindows.creationtime',
                       'mswindows.major',
                       'mswindows.minor', 'mswindows.uid',
                       'mswindows.gid', 'mswindows.mode',
                       'mswindows.type', 'mswindows.path',
                       'mswindows.name', 'mswindows.size',
                       'mswindows.mtime',
                       'mswindows.atime',
                       'mswindows.ctime',
                       'mswindows.uname',
                       'mswindows.gname',
                       'mswindows.nlink',
                       'mswindows.linkname',
                       'mswindows.logname',
                       'mswindows.chown',
                       'mswindows.inode', 'mswindows.dev',
                       'mswindows.ino', 'mswindows.rdev',
                       'mswindows.devname',
                       '.offset', '.priv', '.volume',
                       '.reparse', '.rawdata',
                       '.fileattr', '.mountpoint',
                       '.major', '.minor', '.uid',
                       '.gid', '.inode', '.rdev',
                       '.devname',
                       '.mode', '.type', '.size',
                       '.nlink', '.linkname',
                       '.logname', '.chown',
                       '.uname', '.gname', '.path',
                       '.name', '.mtime', '.atime',
                       '.ctime', '.birthtime',
                       '.hardlink', '.symlink',
                       '.sparse', '.flags',
                       '.linkpath', '.owner',
                       '.group',
                       '.target', '.destination',
                       '.permissions', '.perm',
                       '.readonly', '.hidden',
                       '.checksum', '.digest'))
                   or (k.lower().endswith(
                       ('.creationtime', '.dev',
                        '.ino'))
                       and k.lower() not in (
                           'libarchive.creationtime',
                           'schily.dev', 'schily.ino',
                           'sun.dev', 'sun.ino'))
                   or any('charset' in k.lower()
                          and cabeceras[k].casefold()
                          not in ('utf-8', 'utf8',
                                  'iso-ir 10646 2000 utf-8')
                          for cabeceras in
                          (m.pax_headers, t.pax_headers)
                          for k in cabeceras)
                   or k.lower().startswith((
                       'path.', 'linkpath.', 'size.',
                       'mtime.', 'uid.', 'gid.',
                       'atime.', 'ctime.',
                       'birthtime.', 'schily.dev.',
                       'schily.ino.', 'sun.dev.',
                       'sun.ino.',
                       'schily.nlink.', 'sun.nlink.',
                       'uname.', 'gname.',
                       'hdrcharset.', 'charset.', 'comment.',
                       'libarchive.creationtime.'))
                   or (k.lower().startswith('charset')
                       and cabeceras[k].casefold()
                       not in ('utf-8', 'utf8'))
                   or (k.lower().startswith('hdrcharset')
                       and cabeceras[k].casefold()
                       not in ('utf-8', 'utf8',
                               'iso-ir 10646 2000 utf-8'))
                   for cabeceras in (m.pax_headers,
                                     t.pax_headers)
                   for k in cabeceras):
                sys.exit(1)
            if (m.isfile() or m.isdir() or m.islnk()) and (
                    (m.mode & 0o600) != 0o600 or m.mode & 0o1022
                    or (m.isdir() and not m.mode & 0o100)):
                sys.exit(1)
            if not 0 <= m.mtime <= 4102444800:
                sys.exit(1)
            _baja_pax = {k.lower(): v for k, v in
                         {**t.pax_headers,
                          **m.pax_headers}.items()}
            _dev = _baja_pax.get('schily.dev') or _baja_pax.get('sun.dev')
            _ino = _baja_pax.get('schily.ino') or _baja_pax.get('sun.ino')
            if _dev is not None and _ino is not None \
                    and m.isfile():
                if (_dev, _ino) in dev_ino:
                    sys.exit(1)
                dev_ino[(_dev, _ino)] = m.name
            for _k in ('atime', 'ctime', 'birthtime',
                       'libarchive.creationtime'):
                for _cab in (m.pax_headers,
                             t.pax_headers):
                    _cab = {k.lower(): v for k, v
                            in _cab.items()}
                    if _k in _cab:
                        try:
                            _v = float(_cab[_k])
                        except ValueError:
                            sys.exit(1)
                        if not 0 <= _v <= 4102444800:
                            sys.exit(1)
            if m.type not in (tarfile.REGTYPE,
                              tarfile.AREGTYPE,
                              tarfile.DIRTYPE,
                              tarfile.SYMTYPE,
                              tarfile.LNKTYPE):
                sys.exit(1)
            if (m.isdir() or m.issym()
                    or m.islnk()) and m.size != 0:
                sys.exit(1)
            if m.name.endswith('/') and not m.isdir():
                sys.exit(1)
            if m.islnk() and m.linkname.endswith('/'):
                sys.exit(1)
            if not (0 <= m.uid <= 1000000
                    and 0 <= m.gid <= 1000000) \
                    or len(m.uname) > 64 \
                    or len(m.gname) > 64:
                sys.exit(1)
            if not m.name.strip('./') and not m.isdir():
                sys.exit(1)
            if (m.issym() or m.islnk()) and not m.linkname:
                sys.exit(1)
            # Solo archivo/carpeta/enlace
            if not (m.isfile() or m.isdir() or m.issym() or m.islnk()):
                sys.exit(1)
            destino = os.path.normpath(os.path.join(raiz, m.name))
            if os.path.isabs(m.name) or not (
                    destino == raiz or destino.startswith(raiz + os.sep)):
                sys.exit(1)
            if '..' in m.name.split('/'):
                sys.exit(1)
            if m.issym() or m.islnk():
                base = raiz if m.islnk() else os.path.dirname(destino)
                objetivo = os.path.normpath(os.path.join(base, m.linkname))
                if os.path.isabs(m.linkname) or not (
                        objetivo == raiz
                        or objetivo.startswith(raiz + os.sep)):
                    sys.exit(1)
            # Duplicado
            clave = unicodedata.normalize(
                'NFC', os.path.normpath(m.name)).casefold()
            # Padre implícito («a/b» sin miembro «a»)
            if clave in vistos and not (
                    vistos[clave] == 'implicita' and m.isdir()):
                sys.exit(1)
            partes = clave.split(os.sep)
            if len(partes) > 64:
                sys.exit(1)
            padre = ''
            for parte in partes[:-1]:
                padre = parte if not padre else padre + os.sep + parte
                if padre in vistos and vistos[padre] not in (
                        'dir', 'implicita'):
                    sys.exit(1)
                vistos.setdefault(padre, 'implicita')
            if len(vistos) > 40000:
                sys.exit(1)
            if m.islnk():
                objetivo_clave = resolver('', m.linkname)
                if objetivo_clave is None:
                    sys.exit(1)
                if objetivo_clave == clave:
                    sys.exit(1)
                duros_grafo[clave] = objetivo_clave
                originales[clave] = ('', m.linkname)
                if objetivo_clave in vistos and \
                        vistos[objetivo_clave] != 'archivo':
                    sys.exit(1)
                duros.append(objetivo_clave)
            if m.issym():
                objetivo_clave = resolver(
                    os.path.dirname(clave), m.linkname)
                if objetivo_clave is None:
                    sys.exit(1)
                originales[clave] = (os.path.dirname(clave),
                                     m.linkname)
                cadena, visto_c = objetivo_clave, set()
                while cadena in enlaces and cadena not in visto_c:
                    visto_c.add(cadena)
                    cadena = enlaces[cadena]
                if cadena == clave:
                    sys.exit(1)
                enlaces[clave] = objetivo_clave
            if len(enlaces) + len(duros_grafo) > 2000:
                sys.exit(1)
            vistos[clave] = ('dir' if m.isdir()
                             else 'enlace' if m.issym()
                             else 'archivo')
        _segs = dict(_acotado.lecturas)
        def _leer(_pos, _tam):
            _salida = bytearray()
            while len(_salida) < _tam:
                _seg = _segs.get(_pos + len(_salida))
                if _seg is None:
                    # Segmento que empieza antes y cubre.
                    for _ini, _datos in _segs.items():
                        if _ini <= _pos + len(_salida) < \
                                _ini + len(_datos):
                            _seg = _datos[
                                _pos + len(_salida) - _ini:]
                            break
                if not _seg:
                    break
                _salida += _seg[:_tam - len(_salida)]
            return bytes(_salida)
        _pos = 0
        _x_pendiente = None
        _l_pendiente = _k_pendiente = False
        _g_claves = set()
        while True:
            _cab = _leer(_pos, 512)
            if len(_cab) < 512 or not any(_cab):
                break
            try:
                _suma = int(_cab[148:156].split(
                    b"\0")[0].strip() or b"0", 8)
            except ValueError:
                sys.exit(1)
            _calc = sum(_cab[:148]) + 8 * 32 + sum(_cab[156:])
            _calc_s = sum(b if b < 128 else b - 256
                          for b in _cab[:148]) + 8 * 32 + sum(
                              b if b < 128 else b - 256
                              for b in _cab[156:])
            if _suma not in (_calc, _calc_s):
                sys.exit(1)
            if _cab[257:265] not in (b'ustar\x0000',
                                     b'ustar  \x00') and (
                    any(_cab[329:345]) or
                    any(_cab[345:500])):
                sys.exit(1)
            import re as _re
            for _off, _len in ((100, 8), (108, 8),
                               (116, 8), (124, 12),
                               (136, 12), (148, 8),
                               (329, 8), (337, 8)):
                _campo = _cab[_off:_off + _len]
                if _campo[0] & 0x80:
                    continue
                if not _re.fullmatch(
                        rb' *[0-7]+[ \x00]*|[ \x00]*',
                        _campo):
                    sys.exit(1)
            if _cab[124] & 0x80:
                _tam = int.from_bytes(
                    bytes([_cab[124] & 0x7f]) + _cab[125:136],
                    "big")
            else:
                try:
                    _tam = int(_cab[124:136].split(
                        b"\0")[0].strip() or b"0", 8)
                except ValueError:
                    sys.exit(1)
            _tipo = _cab[156:157]
            _tam_efectivo = _tam
            if _tipo not in (b"x", b"X", b"g", b"L", b"K"):
                if _x_pendiente is not None:
                    if b"size" in _x_pendiente:
                        try:
                            _tam_efectivo = int(
                                _x_pendiente[b"size"])
                        except ValueError:
                            sys.exit(1)
                        if _tam_efectivo < 0:
                            sys.exit(1)
                    _x_pendiente = None
                _l_pendiente = _k_pendiente = False
            if _tipo in (b"x", b"X", b"g"):
                _datos = _leer(_pos + 512, _tam)
                if len(_datos) != _tam:
                    sys.exit(1)
                _claves = {}
                _i = 0
                while _i < _tam:
                    _sp = _datos.find(b" ", _i)
                    if _sp < 0 or not _datos[_i:_sp].isdigit():
                        sys.exit(1)
                    _largo = int(_datos[_i:_sp])
                    if _largo <= _sp - _i + 2 or \
                            _i + _largo > _tam or \
                            _datos[_i + _largo - 1:_i + _largo] \
                            != b"\n":
                        sys.exit(1)
                    _cuerpo = _datos[_sp + 1:_i + _largo - 1]
                    _eq = _cuerpo.find(b"=")
                    _clave = _cuerpo[:_eq]
                    if _eq <= 0 or b"\0" in _cuerpo or any(
                            not 33 <= _b <= 126 or _b == 61
                            for _b in _clave) or \
                            _clave.lower() in _claves:
                        sys.exit(1)
                    _claves[_clave.lower()] = _cuerpo[_eq + 1:]
                    _i += _largo
                for _k in (b"size", b"uid", b"gid",
                           b"schily.dev", b"schily.ino",
                           b"schily.nlink", b"sun.dev",
                           b"sun.ino"):
                    if _k in _claves and not \
                            _claves[_k].isdigit():
                        sys.exit(1)
                for _k in (b"mtime", b"atime",
                           b"ctime", b"birthtime",
                           b"libarchive.creationtime"):
                    if _k in _claves and not \
                            _claves[_k].replace(
                                b".", b"", 1).isdigit():
                        sys.exit(1)
                if _tipo == b"g":
                    if _x_pendiente is not None:
                        sys.exit(1)
                    if _claves.keys() & {
                            b"path", b"linkpath",
                            b"size"} or _claves.keys() \
                            & _g_claves:
                        sys.exit(1)
                    _g_claves |= _claves.keys()
                else:
                    if _x_pendiente is not None or (
                            _l_pendiente
                            and b"path" in _claves) or (
                            _k_pendiente
                            and b"linkpath" in _claves):
                        sys.exit(1)
                    _x_pendiente = _claves
            elif _tipo in (b"L", b"K"):
                if _x_pendiente is not None:
                    sys.exit(1)
                if (_tipo == b"L" and (
                        _l_pendiente or (
                            _x_pendiente is not None
                            and b"path"
                            in _x_pendiente))) or (
                        _tipo == b"K" and (
                            _k_pendiente or (
                                _x_pendiente is not None
                                and b"linkpath"
                                in _x_pendiente))):
                    sys.exit(1)
                if _tipo == b"L":
                    _l_pendiente = True
                else:
                    _k_pendiente = True
            _pos += 512 + ((_tam_efectivo + 511)
                           // 512) * 512
        for inicio in enlaces:
            ruta_c, estados = inicio, set()
            for _salto in range(41):
                if ruta_c in estados:
                    sys.exit(1)
                estados.add(ruta_c)
                partes_c = ruta_c.split('/')
                for i in range(len(partes_c), 0, -1):
                    prefijo = '/'.join(partes_c[:i])
                    if prefijo in enlaces:
                        resto = partes_c[i:]
                        ruta_c = os.path.normpath(
                            enlaces[prefijo] + (
                                '/' + '/'.join(resto)
                                if resto else ''))
                        break
                else:
                    break
            else:
                sys.exit(1)
        for base_o, link_o in originales.values():
            if resolver(base_o, link_o) is None:
                sys.exit(1)
        if any(vistos.get(o) != 'archivo' for o in duros):
            sys.exit(1)
        for inicio in duros_grafo:
            cadena, vistos_c = inicio, set()
            while cadena in duros_grafo:
                if cadena in vistos_c:
                    sys.exit(1)
                vistos_c.add(cadena)
                cadena = duros_grafo[cadena]
        _cola = 0
        while True:
            _trozo = _gz.read(65536)
            if not _trozo:
                break
            _cola += len(_trozo)
            if _cola > (10 << 20) or any(_trozo):
                print("ERROR: datos tras el fin del "
                      "tarball (segundo tar/miembro "
                      "gzip o basura)", file=sys.stderr)
                sys.exit(1)
except SystemExit:
    raise
except Exception as e:
    print(f"ERROR: tarball no valido {sys.argv[1]}: {e}",
          file=sys.stderr)
    sys.exit(1)
PYEOF
}
# Cancelar (Ctrl-C/CI) a mitad de una descarga dejaba el temporal
PARTE_DESCARGA=
DESCARGA_RUTA=
trap '[ -n "$PARTE_DESCARGA" ] && rm -f "$PARTE_DESCARGA"' EXIT
trap 'exit 130' INT TERM
descarga() { # url sha256|-
    f=$DL/$(basename "$1")
    # Una caché que es un enlace no se sigue
    [ -L "$f" ] && rm -f "$f"
    # Una carpeta/FIFO con el nombre de la caché
    [ -e "$f" ] && [ ! -f "$f" ] && rm -rf "$f"
    # Una caché plantada de decenas de GB
    if [ -f "$f" ] && [ "$(wc -c < "$f")" -gt 1073741824 ]; then
        rm -f "$f"
    fi
    # Antes: «[ -f ] || curl && mv» movía un .part viejo sobre la
    if [ -f "$f" ] && [ "$2" != "-" ] && echo "$2  $f" | shasum -a 256 -c - >/dev/null 2>&1; then
        DESCARGA_RUTA=$f; return
    fi
    # Sin SHA fijado
    if [ -f "$f" ] && [ "$2" = "-" ] && ! { gzip -t "$f" 2>/dev/null && tar -tzf "$f" >/dev/null 2>&1; }; then
        rm -f "$f"
    fi
    if [ ! -f "$f" ] || [ "$2" != "-" ]; then
        # Temporal impredecible creado por mktemp
        parte=$(mktemp "$DL/.descarga.XXXXXX") || falla "sin temporal en $DL"
        PARTE_DESCARGA=$parte
        # -q primero: sin ~/.curlrc
        if ! curl -q -fSL --noproxy '*' --proto '=https' --proto-redir '=https' --tlsv1.2 \
            --connect-timeout 30 --max-time 1800 --max-filesize 1073741824 \
            -o "$parte" "$1"; then
            rm -f "$parte"; PARTE_DESCARGA=
            falla "no se pudo descargar $1"
        fi
        mv_seguro "$parte" "$f"
        sync # r61: nombre sobrevive al corte
        PARTE_DESCARGA=
    fi
    if [ "$2" != "-" ]; then
        # A stderr: stdout es la ruta que captura quien llama.
        echo "$2  $f" | shasum -a 256 -c - >&2 || falla "SHA-256 de $f no coincide"
    else
        # Ronda 102, abierto: descarga SIN sha256 fijado (hoy
        # solo el tarball CPython de abajo; su utils.sh se
        # ejecuta en CI y Python.framework entra en la IPA).
        # El hash oficial no se localizó en python.org y no se
        # inventa: se imprime etiquetado para fijarlo en
        # cuanto conste de fuente oficial, como capstone/lz4.
        echo "AVISO r102: descarga sin SHA-256 fijado: $1" >&2
        shasum -a 256 "$f" >&2
    fi
    DESCARGA_RUTA=$f
}

# --- CPython 3.14 oficial
descarga "https://www.python.org/ftp/python/$PYV/python-$PYV-iOS-XCframework.tar.gz" -
XCF_TAR=$DESCARGA_RUTA
# El XCFramework bueno anterior se aparta solo tras validar y
mkdir_seguro "$STAGE/xcf"
if ! valida_tar "$XCF_TAR" "$STAGE/xcf"; then
    # Caché sin SHA envenenada: sin borrarla
    rm -f "$XCF_TAR"
    falla "tarball de CPython no válido; caché borrada, vuelve a correr para rebajarlo"
fi
tar -xzf "$XCF_TAR" -C "$STAGE/xcf" || falla "no se pudo extraer el tarball de CPython"  # r121-10
# El slice de dispositivo manda (ronda 26)
XCF=
# Por archivo, no $(find …)
XCF_TXT=$(mktemp "$STAGE/.xcf.XXXXXX") || falla "sin temporal en $STAGE"
# r120-10: temporales mktemp que un fallo (set -e)
# dejaba en stage/app_packages/ios (gemelo de
# r119-10 en cp_seguro): retirar y nombrar.
find "$STAGE/xcf" -maxdepth 3 -name Python.xcframework -type d > "$XCF_TXT" || { rm -f "$XCF_TXT"; falla "find del XCFramework fallo"; }
while IFS= read -r candidato; do
    if [ -f "$candidato/ios-arm64/Python.framework/Headers/Python.h" ]; then
        [ -z "$XCF" ] || falla "el tarball trae dos Python.xcframework con slice ios-arm64"
        XCF=$candidato
    fi
done < "$XCF_TXT"
rm -f "$XCF_TXT"
[ -n "$XCF" ] || falla "el tarball de python.org no trae Python.xcframework con slice ios-arm64"
[ -f "$XCF/ios-arm64/Python.framework/Headers/Python.h" ] || falla "sin Headers/Python.h en el slice ios-arm64"
[ -f "$XCF/build/utils.sh" ] || falla "sin build/utils.sh (install_python) en el XCFramework"
comprueba_macho "$XCF/ios-arm64/Python.framework/Python" Py_InitializeFromConfig
rm -rf "$STAGE/Python.xcframework"
mv_dir_seguro "$XCF" "$STAGE/Python.xcframework"
sync # r61
FW=$STAGE/Python.xcframework/ios-arm64/Python.framework
INC=$FW/Headers

# --- Capstone 5.0.7 y python-lz4 4.4.5
descarga "https://files.pythonhosted.org/packages/dd/9c/28b11f64e2425774efb21c206a6e952cfce6e3e2ef3e4b63cdae32ccd8a5/capstone-5.0.7.tar.gz" \
    796bdd69b05fa124fc2aa2e74b9a0b3d4c4e7f3e02add5e583cf2f3bca282ede
CAP_TAR=$DESCARGA_RUTA
descarga "https://files.pythonhosted.org/packages/57/51/f1b86d93029f418033dddf9b9f79c8d2641e7454080478ee2aab5123173e/lz4-4.4.5.tar.gz" \
    5f0b9e53c1e82e88c10d7c180069363980136b9d7a8306c4dca4f760d60c39f0
LZ4_TAR=$DESCARGA_RUTA
mkdir_seguro "$STAGE/src"
valida_tar "$CAP_TAR" "$STAGE/src"
tar -xzf "$CAP_TAR" -C "$STAGE/src" || falla "no se pudo extraer el tarball de capstone"  # r121-10
valida_tar "$LZ4_TAR" "$STAGE/src"
tar -xzf "$LZ4_TAR" -C "$STAGE/src" || falla "no se pudo extraer el tarball de lz4"  # r121-10

# Capstone C, solo AArch64
mkdir_seguro "$STAGE/build-capstone"
CAP_LOG=$(mktemp "$STAGE/.capstone.XXXXXX") || falla "sin temporal en $STAGE"
cmake -S "$STAGE/src/capstone-5.0.7/src" -B "$STAGE/build-capstone" \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 -DCMAKE_OSX_SYSROOT=iphoneos \
    -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=ON \
    -DCAPSTONE_ARCHITECTURE_DEFAULT=OFF -DCAPSTONE_ARM64_SUPPORT=ON \
    -DCAPSTONE_BUILD_TESTS=OFF -DCAPSTONE_BUILD_CSTOOL=OFF \
    -DCAPSTONE_INSTALL=OFF > "$CAP_LOG" || falla "cmake de capstone fallo (ver $CAP_LOG)"
cmake --build "$STAGE/build-capstone" >> "$CAP_LOG" || falla "build de capstone fallo (ver $CAP_LOG)"
# Nombre exacto primero (ronda 26)
CAP_LIB=$(find "$STAGE/build-capstone" -name 'libcapstone.dylib' -type f | sort | head -1)
[ -n "$CAP_LIB" ] || CAP_LIB=$(find "$STAGE/build-capstone" -name 'libcapstone*.dylib' | sort | head -1)
[ -n "$CAP_LIB" ] || falla "capstone no produjo libcapstone.dylib (ver $CAP_LOG)"
CAP_NUEVO=$(mktemp "$STAGE/.libcapstone.XXXXXX") || falla "sin temporal en $STAGE"
cp -L "$CAP_LIB" "$CAP_NUEVO" || { rm -f "$CAP_NUEVO"; falla "no se pudo copiar libcapstone.dylib"; }
comprueba_macho "$CAP_NUEVO" cs_version
mv_seguro "$CAP_NUEVO" "$STAGE/libcapstone.dylib"
sync # r61
# app_packages es salida de esta corrida
mkdir_seguro "$STAGE/app_packages"
# Paquete Python de capstone en app_packages
rm -rf "$STAGE/app_packages/capstone"
CAP_PKG=$(mktemp -d "$STAGE/app_packages/.capstone.XXXXXX") || falla "sin temporal en app_packages"
cp -R "$STAGE/src/capstone-5.0.7/capstone/." "$CAP_PKG/" || { rm -rf "$CAP_PKG"; falla "no se pudo copiar el paquete capstone"; }
chmod 755 "$CAP_PKG"
rm -rf "$STAGE/app_packages/capstone"
mv_dir_seguro "$CAP_PKG" "$STAGE/app_packages/capstone"
# Licencia BSD de capstone junto al paquete que viaja en el IPA.
LIC=0
for lic in "$STAGE/src/capstone-5.0.7"/LICENSE* "$STAGE/src/capstone-5.0.7"/COPYING* \
        "$STAGE/src/capstone-5.0.7"/license* "$STAGE/src/capstone-5.0.7"/copying*; do
    if [ -f "$lic" ]; then cp_seguro "$STAGE/app_packages/capstone" "$lic"; LIC=1; fi
done
[ "$LIC" = 1 ] || falla "capstone sin licencia en el tarball; no viaja sin aviso"
mkdir_seguro "$STAGE/app_packages/capstone/lib"
CAP_DEST=$(mktemp "$STAGE/app_packages/capstone/lib/.dylib.XXXXXX") || falla "sin temporal en capstone/lib"
cp "$STAGE/libcapstone.dylib" "$CAP_DEST" || { rm -f "$CAP_DEST"; falla "no se pudo copiar libcapstone.dylib al paquete"; }
mv_seguro "$CAP_DEST" "$STAGE/app_packages/capstone/lib/libcapstone.dylib"

# lz4: _version, block y frame
L=$STAGE/src/lz4-4.4.5
mkdir_seguro "$STAGE/app_packages/lz4"
mkdir "$STAGE/app_packages/lz4/block" "$STAGE/app_packages/lz4/frame"
cp_seguro "$STAGE/app_packages/lz4" "$L/lz4/__init__.py" "$L/lz4/version.py"
cp_seguro "$STAGE/app_packages/lz4/block" "$L/lz4/block/__init__.py"
cp_seguro "$STAGE/app_packages/lz4/frame" "$L/lz4/frame/"*.py
# Licencia BSD de python-lz4 junto al paquete que viaja en el IPA.
LIC=0
for lic in "$L"/LICENSE* "$L"/COPYING* "$L"/license* "$L"/copying*; do
    if [ -f "$lic" ]; then cp_seguro "$STAGE/app_packages/lz4" "$lic"; LIC=1; fi
done
[ "$LIC" = 1 ] || falla "python-lz4 sin licencia en el tarball; no viaja sin aviso"
# El sufijo de extensión depende de la ABI del intérprete embebido.
SFX=$(python3 -I -S - "$STAGE/Python.xcframework/ios-arm64" <<'PYEOF'
import ast, os, pathlib, re, stat, sys
valores = set()
# r122-8: read_bytes()+ast.parse sin tope ni identidad
# sobre cada _sysconfigdata*.py del XCFramework (sin
# SHA fijado): uno enorme/enlace se cargaba entero y
# el repr de valores/sufijo salia entero al log.
_rutas = sorted(pathlib.Path(sys.argv[1]).rglob(
    "_sysconfigdata*.py"))
if len(_rutas) > 64:
    sys.exit("ERROR: mas de 64 _sysconfigdata*.py en "
             "ios-arm64")
for ruta in _rutas:
    try:
        _fd = os.open(ruta, os.O_RDONLY
                      | getattr(os, "O_NOFOLLOW", 0)
                      | getattr(os, "O_NONBLOCK", 0))
        try:
            if not stat.S_ISREG(os.fstat(_fd).st_mode):
                continue
            _datos = os.read(_fd, (1 << 20) + 1)
        finally:
            os.close(_fd)
    except OSError:
        continue
    if len(_datos) > (1 << 20):
        sys.exit(f"ERROR: {ruta} pasa de 1 MiB; no es "
                 "un _sysconfigdata del XCFramework")
    for nodo in ast.parse(_datos, filename=str(ruta)).body:
        if (isinstance(nodo, ast.Assign) and isinstance(nodo.value, ast.Dict)
                and any(isinstance(t, ast.Name) and t.id == "build_time_vars"
                        for t in nodo.targets)):
            for k, v in zip(nodo.value.keys, nodo.value.values):
                if isinstance(k, ast.Constant) and k.value == "EXT_SUFFIX":
                    valores.add(ast.literal_eval(v))
if len(valores) != 1:
    sys.exit("ERROR: EXT_SUFFIX ausente o ambiguo en "
             f"ios-arm64: {sorted(str(v)[:80] for v in valores)[:5]!r}")  # r122-8
sufijo = valores.pop()
if not isinstance(sufijo, str) or not re.fullmatch(r"\.cpython-314-(?:[a-z0-9_]+-)*(?:ios|iphoneos)\.so", sufijo):
    sys.exit("ERROR: EXT_SUFFIX ajeno a CPython 3.14 "
             f"iOS: {str(sufijo)[:80]!r}")  # r122-8
print(sufijo[1:])
PYEOF
)
EXT="-shared -fPIC -O2 -I$INC -I$L/lz4libs -undefined dynamic_lookup"
# Con -shared, ld usa por defecto la ruta absoluta de salida como
lz4_so() { # destino nombre fuentes...
    _destino=$1; _nombre=$2; shift 2
    _tmp=$(mktemp "$(dirname "$_destino")/.so.XXXXXX") || falla "sin temporal junto a $_destino"
    # shellcheck disable=SC2086
    $CC $EXT -Wl,-install_name,"@rpath/$_nombre.$SFX" -o "$_tmp" "$@" || { rm -f "$_tmp"; falla "no compilo $_nombre.$SFX"; }  # r120-10
    mv_seguro "$_tmp" "$_destino"
}
lz4_so "$STAGE/app_packages/lz4/_version.$SFX" _version \
    "$L/lz4/_version.c" "$L/lz4libs/lz4.c" "$L/lz4libs/lz4hc.c"
lz4_so "$STAGE/app_packages/lz4/block/_block.$SFX" _block \
    "$L/lz4/block/_block.c" "$L/lz4libs/lz4.c" "$L/lz4libs/lz4hc.c"
lz4_so "$STAGE/app_packages/lz4/frame/_frame.$SFX" _frame \
    "$L/lz4/frame/_frame.c" "$L/lz4libs/lz4.c" "$L/lz4libs/lz4hc.c" \
    "$L/lz4libs/lz4frame.c" "$L/lz4libs/xxhash.c"
comprueba_macho "$STAGE/app_packages/lz4/_version.$SFX" PyInit__version
comprueba_macho "$STAGE/app_packages/lz4/block/_block.$SFX" PyInit__block
comprueba_macho "$STAGE/app_packages/lz4/frame/_frame.$SFX" PyInit__frame
sync # r62: app_packages sobrevive al corte

# --- Helpers C del original
OBJ=$STAGE/obj; mkdir_seguro "$OBJ"
cc_obj() { # destino flags... fuente
    _destino=$1; shift
    _tmp=$(mktemp "$OBJ/.o.XXXXXX") || falla "sin temporal en $OBJ"
    # shellcheck disable=SC2086
    $CC "$@" -o "$_tmp" || { rm -f "$_tmp"; falla "no compilo $_destino"; }  # r120-10
    mv_seguro "$_tmp" "$_destino"
}
Z=$UPSTREAM/third_party/zstd-zbic
[ -d "$Z" ] || falla "falta $Z en el upstream fijado"
for f in lib/common/debug.c lib/common/error_private.c \
         lib/common/fse_decompress.c lib/common/xxhash.c \
         lib/common/zstd_common.c lib/decompress/huf_decompress.c \
         lib/decompress/zstd_ddict.c lib/decompress/zstd_decompress_block.c \
         zbic/zbic_entropy.c zbic/zbic_frame.c zbic/zbic_ncount.c zbic/zbic.c; do
    cc_obj "$OBJ/$(basename "$f" .c).o" -c -O2 -DNDEBUG \
        -fvisibility=hidden -DZSTD_LEGACY_SUPPORT=0 \
        -DZSTD_DISABLE_ASM -DZSTD_TRACE=0 -DDEBUGLEVEL=0 \
        -DZSTDLIB_VISIBLE= -DZSTDERRORLIB_VISIBLE= \
        -DXXH_NAMESPACE=ZBIC_ "$Z/$f"
done
cc_obj "$OBJ/cra.o" -c -O2 -Wall -Werror \
    "$UPSTREAM/packer/cra_unscramble.c"
RW_SHA=$(grep -o "RWSPIN_SHA = '[0-9a-f]*'" "$UPSTREAM/packer/patch_nso.py" | grep -o '[0-9a-f]\{64\}')
[ -n "$RW_SHA" ] || falla "patch_nso.py no nombra RWSPIN_SHA"
REAL_SHA=$(shasum -a 256 "$UPSTREAM/packer/rwspin_native/rwspin.c" | cut -d' ' -f1)
[ "$REAL_SHA" = "$RW_SHA" ] || falla "rwspin.c no es el que patch_nso.py nombra ($REAL_SHA != $RW_SHA)"
cc_obj "$OBJ/rwspin.o" -c -O2 -std=gnu11 \
    -fvisibility=hidden -DRWS_SOURCE="\"$RW_SHA\"" \
    "$UPSTREAM/packer/rwspin_native/rwspin.c"
PN_NUEVO=$(mktemp "$STAGE/.libpn.XXXXXX") || falla "sin temporal en $STAGE"
xcrun libtool -static -o "$PN_NUEVO" "$OBJ"/*.o || { rm -f "$PN_NUEVO"; falla "libtool de libpn_helpers fallo"; }
for simbolo in zbic_decompress zbic_error_name cra_unscramble rws_source rws_heads; do
    nm -gU "$PN_NUEVO" | grep -q " _$simbolo\$" \
        || falla "libpn_helpers.a no trae $simbolo"
done
mv_seguro "$PN_NUEVO" "$STAGE/libpn_helpers.a"
sync # r61
echo "libpn_helpers.a: zbic/cra/rwspin presentes"

# --- tools.zip
python3 -S "$UPSTREAM/scripts/tables.py" get --for "$UPSTREAM" \
    || falla "no se pudo llenar el store de tablas del upstream"
python3 -I -S tools/empaquetar_tools_ios.py --upstream "$UPSTREAM" \
    --salida ios/PeanutsIOS/pack
[ -f ios/PeanutsIOS/pack/tools.zip ] || falla "sin tools.zip"
[ -f ios/PeanutsIOS/pack/version.txt ] || falla "sin pack/version.txt"
# --- nintendo_ext.ttf (iconos de botón, tipo 5) ---
# El APK la genera con make_ext_font.py sobre su Noto Sans;
# upstream no trae el .ttf y CI no instala fontTools: sdist
# PyPI fijado por sha256
# en la IPA), como capstone/lz4. Sin sha exacto de salida: la
# ruta temporal entra en la tabla name; se valida como TTF.
descarga "https://files.pythonhosted.org/packages/06/7a/83dd380d74b56a57c3eafce90265035d8727469d05ca4d2942d14367a6c7/fonttools-4.69.1.tar.gz" \
    d09a2ea8ed4c71ac52e789ba9313da3e26cee3f812400d7e8a8b3a38d0f98dfe
FT_TAR=$DESCARGA_RUTA
valida_tar "$FT_TAR" "$STAGE/src"
tar -xzf "$FT_TAR" -C "$STAGE/src" || falla "no se pudo extraer el tarball de fontTools"  # r121-10
[ -d "$STAGE/src/fonttools-4.69.1/Lib/fontTools" ] \
    || falla "el sdist de fontTools no trae Lib/fontTools"
[ ! -L ios/PeanutsIOS ] && [ -d ios/PeanutsIOS ] \
    || falla "ios/PeanutsIOS no es carpeta real"
_EXT_DIR=$(mktemp -d "ios/PeanutsIOS/.nintendo_ext.XXXXXX") \
    || falla "sin temporal para nintendo_ext.ttf"
_EXT_TMP=$_EXT_DIR/nintendo_ext.ttf
PYTHONPATH="$STAGE/src/fonttools-4.69.1/Lib" python3 \
    "$UPSTREAM/packer/make_ext_font.py" "$_EXT_TMP" \
    "$UPSTREAM/third_party/fonts/NotoSans-Regular-subset.ttf" \
    || { rm -rf "$_EXT_DIR"; falla "make_ext_font.py no generó nintendo_ext.ttf"; }  # r120-10: el temporal caia en ios/PeanutsIOS
python3 -I -S - "$_EXT_TMP" <<'PYEOF' || { rm -rf "$_EXT_DIR"; falla "nintendo_ext.ttf no es TTF usable"; }
import struct, sys
# r122-9: read() entero de la salida de make_ext_font
# (una salida desbocada de GB se cargaba en RAM) y
# tablas impresas enteras (n hasta 65535). Tope 16 MiB,
# directorio que cabe en el archivo y resumen acotado.
with open(sys.argv[1], "rb") as _f:
    d = _f.read((16 << 20) + 1)
if len(d) > (16 << 20):
    sys.exit("nintendo_ext.ttf: pasa de 16 MiB; no es "
             "la fuente de iconos")
n = struct.unpack(">H", d[4:6])[0] if len(d) > 6 else 0
if 12 + 16 * n > len(d):
    sys.exit(f"nintendo_ext.ttf: {len(d)} B, directorio "
             f"de {n} tablas truncado")
tablas = {d[12+16*i:16+16*i].decode("latin1") for i in range(n)}
if len(d) < 2000 or d[:4] not in (b"\x00\x01\x00\x00", b"true") \
        or not {"head", "cmap", "glyf", "loca", "maxp"} <= tablas:
    sys.exit(f"nintendo_ext.ttf: {len(d)} B, tablas "
             f"{sorted(tablas)[:10]} ({len(tablas)})")
print(f"nintendo_ext.ttf: {len(d)} B, tablas "
      f"{sorted(tablas)[:10]} ({len(tablas)})")
PYEOF
chmod 644 "$_EXT_TMP"
mv_seguro "$_EXT_TMP" ios/PeanutsIOS/nintendo_ext.ttf
rmdir "$_EXT_DIR"
echo "nintendo_ext.ttf generada del upstream fijado (fontTools 4.69.1 fijado)"
echo "packer preparado: Python $PYV, capstone 5.0.7, lz4 4.4.5, zbic/cra/rwspin, tools.zip"
