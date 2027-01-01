#!/usr/bin/env python3
"""Prepara ci-repo/: lo único que se sube a GitHub (tanda 7).

La subida por conector admite máx. 2000 archivos y 16 MiB UTF-8, y
engine/ entero pesa 66 MB. El repo lleva solo código nuestro: ios/,
tools/, .github/, los «propio» de engine/ según motor-origenes.tsv
y las licencias. Fuera: audit/ (evidencia local), catalogo.json,
interruptores.json (r85), amiibo_db.tsv (r89), standard.ttf,
controller-art.txt y nintendo_ext.ttf (los genera/
copia CI del upstream fijado), el PNG del icono, las copias de
licencias en ios/, project.yml, fuentes-motor.txt y
host_msl_gen.h (r90: los genera/copia CI; sin binarios en la
subida), el manifiesto compacto sin pérdida (el TSV legible vive
en local) y nvn_mtl.m como parche U0 generado aquí en
tools/parches/ (r95: entero, 3,46 MB, hacía superar los 16 MiB;
el parche son ~110 KB y reunir lo reconstruye desde la base
upstream fijada verificando hash de base y hash final). CI clona
los upstream fijados y reconstruye engine/ con
ci_reunir_motor.py verificando hashes. Generar el parche exige
el clon local upstream/ fijado.

Uso: python3 tools/preparar_ci_repo.py   (reconstruye ci-repo/ entero)
     python3 tools/preparar_ci_repo.py --solo-marcas
         (r102, para CI: solo la puerta de marcas/invariantes
         del workflow sobre el checkout, sin tocar el árbol:
         sin staging, sin limpieza, sin cerrojo creado)
     python3 tools/preparar_ci_repo.py --check
         (valida y compara con ci-repo/ sin tocarlo; sale 1 si
         ci-repo/ falta o difiere de lo que se subiría)
Sale 1 si se supera algún límite o aparece un binario/secreto/juego.
"""
import hashlib
import os
import re
import shutil
import stat
import sys
import unicodedata
import uuid

RAIZ = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DESTINO = os.path.join(RAIZ, "ci-repo")
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from empaquetar_tools_ios import (  # noqa: E402
    CARPETAS_SENSIBLES, EXTENSIONES_SENSIBLES,
    NOMBRES_SENSIBLES, PREFIJOS_SENSIBLES)
from ci_reunir_motor import (  # noqa: E402
    ARTE_SHA256, AUTO_IMPORTADOS, PARCHES)

_BLOQUEO = None


def _bloquear(crear=True):
    global _BLOQUEO
    if _BLOQUEO is not None:
        return
    import fcntl
    import stat as _stat
    ruta = os.path.join(RAIZ, ".peanuts-ios.lock")
    if not crear and not os.path.lexists(ruta):
        return
    try:
        fd = os.open(ruta, os.O_RDWR
                     | (os.O_CREAT if crear else 0)
                     | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_NONBLOCK", 0), 0o644)
    except OSError as e:
        raise SystemExit(
            f"cerrojo {ruta} no utilizable: "
            f"{e.strerror or e}")
    if not _stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise SystemExit(
            f"cerrojo {ruta} no es un archivo regular "
            "(carpeta/FIFO/enlace); no se toca")
    _BLOQUEO = os.fdopen(fd, "r+")
    try:
        fcntl.flock(_BLOQUEO, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        # Sin aviso, un preparar en paralelo colgaba mudo
        # minutos (r86: >100 s sin salida en --check).
        print("esperando cerrojo .peanuts-ios.lock "
              "(otro preparar/generar en marcha)...",
              file=sys.stderr, flush=True)
        fcntl.flock(_BLOQUEO, fcntl.LOCK_EX)


def _walk_error_preparar(e):
    # r244 (09-1): os.walk sin onerror se tragaba la subcarpeta
    # ilegible: en copiar, sus archivos salian de ci-repo en
    # silencio con preparar en verde (y las puertas .git/dotfile/
    # auto-importado ni la veian); en staging/destino era
    # traceback de listdir o fsync a medias. audit/ ausente es
    # legitimo (no sube y en CI no existe): solo ese ENOENT de
    # la raiz se tolera.
    import errno as _errno
    if e.errno == _errno.ENOENT and e.filename == "audit":
        return
    raise SystemExit(
        f"carpeta ilegible al preparar ci-repo/: "
        f"{e.filename or e}: {e.strerror or e}")


def _rmtree_o_aviso(ruta, que):
    # r244 (09-3): rmtree(ignore_errors=True) a secas dejaba el
    # .old/staging sin borrar sin decirlo: cada preparar sumaba
    # otro arbol de ~17 MB y el verde no lo contaba. El destino
    # ya es el nuevo, asi que no es error: aviso nombrado.
    shutil.rmtree(ruta, ignore_errors=True)
    if os.path.lexists(ruta):
        print(f"AVISO: no se pudo borrar {que} ({ruta}); "
              f"queda en disco, borralo a mano")


MAX_ARCHIVOS = 2000
MAX_BYTES = 16 * 1024 * 1024


# r121-3: los errores del barrido del staging se
# guardaban e imprimian todos: un staging con millones
# de archivos malos inundaba RAM y log antes del ERROR
# final (gemelo de r121-1/2). Guardar 1000, contar total.
class _Errores(list):
    def __init__(self):
        super().__init__()
        self.total = 0
    def append(self, e):
        # r122-3: gemelo de r122-1/2, tamano guardado
        # (r121-3 solo acoto el numero).
        self.total += 1
        if len(self) < 1000:
            e = str(e)
            super().append(e if len(e) <= 300
                           else e[:300] + "...")


def _leer_texto_acotado(ruta, tope, newline=None):
    """Texto UTF-8 acotado o None (r119-1/2/4).

    Varias lecturas de la puerta de marcas hacían
    open().read() sin tope y solo cazaban OSError: un
    workflow/guardia/verificar/marca plantado enorme se
    cargaba entero en RAM y uno no UTF-8 moría con
    traceback (UnicodeDecodeError no es OSError),
    perdiendo el ERROR limpio que preparar existe para
    dar. Leer tope+1 caracteres basta para rechazar.
    """
    try:
        with open(ruta, encoding="utf-8",
                  newline=newline) as f:
            texto = f.read(tope + 1)
    except (OSError, UnicodeDecodeError):
        return None
    return texto if len(texto) <= tope else None


def _bytes_igual_acotado(ruta, esperado):
    """True si ruta es regular (sin symlink) y sus bytes
    son esperado, leyendo como mucho len(esperado)+1
    (r120-2: la reafirmacion del staging hacia
    open().read() sin tope ni red: un workflow/parche
    cambiado por enorme/FIFO entre copia y recheck se
    cargaba entero, bloqueaba o era traceback)."""
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_NONBLOCK", 0))
    except OSError:
        return False
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return False
        trozos, total = [], 0
        while total <= len(esperado):
            trozo = os.read(fd, min(1 << 20,
                                    len(esperado) + 1 - total))
            if not trozo:
                break
            total += len(trozo)
            trozos.append(trozo)
        return b"".join(trozos) == esperado
    except OSError:
        return False
    finally:
        os.close(fd)

README = """# Peanuts Native para iOS

Traducción de Peanuts Native v0.2.3-1 (Android) para que haga
exactamente lo mismo en iOS, con la interfaz en español, para
instalar sin firmar en LiveContainer. Solo cambian las adaptaciones
que iOS obliga: Metal en vez de Vulkan/Turnip, el companion como
panel en una pantalla y los selectores de archivos de iOS.

## Qué hay en este repo (y qué no)

Solo código nuestro: app SwiftUI en español (`ios/`), herramientas
(`tools/`) y archivos propios/modificados del motor. Auditorías en
local (límite 16 MiB); `catalogo.json`, `interruptores.json`,
`amiibo_db.tsv`, `standard.ttf`, `controller-art.txt`,
`nintendo_ext.ttf`, el PNG del icono, las copias de licencias
en `ios/`, `project.yml`, `fuentes-motor.txt` y
`host_msl_gen.h` los genera/copia CI (del upstream fijado o
con las herramientas del repo). El motor completo no se sube:
CI clona Peanuts
Native y nxnative fijados y reconstruye `engine/` según
`tools/motor-origenes.tsv` (compacto sin pérdida), verificando el
sha256 de cada copia (`tools/ci_reunir_motor.py`); el propio más
grande, `nvn_mtl.m`, viaja como parche en `tools/parches/` y se
reconstruye desde la base fijada con doble verificación de hash.

**Sin juegos, sin claves, sin firmware.** Como el original, cada
jugador aporta los archivos de su propia consola; nunca salen del
iPhone y nada se descarga sin su permiso.

## Licencia

GPL-3.0-or-later (ver `LICENSE` y el aviso en `NOTICE`), como
Peanuts Native. La mitad Apple/Metal viene de nxnative (MIT, ver
`LICENSE-MIT-nxnative`) y los terceros vendored conservan cada uno
su licencia.

## Compilar

GitHub Actions (`workflow_dispatch` o push): dmsh compila el
traductor NativeAOT; build clona upstream fijado, reúne el motor,
pasa tests Rust de kits, compila kits/packer/app en macOS, firma
ad-hoc con Increased Memory Limit, verifica Mach-O e IPA y sube
`PeanutsNative-iOS.ipa` (+ `.sha256`) y `build.log`.
"""

# Cotas en prefijos (r88): sin ellas, una tirada larga sin
# espacios era cuadratica (20.000 «a» = 8 s; 100.000 no
# acababa) y preparar colgaba con el cerrojo retenido. La
# busqueda casa el sufijo, asi que acotar no pierde el secreto.
# Nombres compuestos (r93): las alternativas genericas de
# abajo exigen el nombre exacto en snake_case, y escapaban
# las formas camelCase (accessToken, clientSecret...), kebab
# y con punto (api-key, api.key), con prefijo o sufijo
# (MYAPP_API_KEY, API_KEY_PROD, DB_PASSWORD), pwd pelado, el
# bloque YAML (valor en la linea siguiente), el plist
# (<key>/<string>), define() de PHP, ENV de Dockerfile sin
# igual, := de Makefile, => de Ruby, valor entre backticks y
# la cabecera bearer en minuscula. Un propio asi subia al
# repo publico sin que el barrido lo viera. Mismo valor que
# r91 (sin punto, con digito en los primeros 128) y prefijo
# acotado a 32 para no reintroducir lo cuadratico de r88.
_NOMBRES_SECRETOS = (
    r"api[._-]?key|access[._-]?token|refresh[._-]?token|"
    r"auth[._-]?token|client[._-]?secret|"
    r"secret[._-]?access[._-]?key|secret[._-]?key|"
    r"private[._-]?key|session[._-]?secret|"
    r"signing[._-]?key|encryption[._-]?key|"
    r"webhook[._-]?secret|master[._-]?key|"
    r"bearer[._-]?token|session[._-]?token|id[._-]?token|"
    r"access[._-]?key|shared[._-]?secret|app[._-]?secret|"
    r"consumer[._-]?secret|jwt[._-]?secret|"
    r"cookie[._-]?secret|csrf[._-]?secret|api[._-]?secret|"
    r"password|passwd|pwd")
SECRETOS = re.compile(
    r"BEGIN (?:[A-Z0-9]+ ){0,4}PRIVATE KEY"
    r"|ghp_[A-Za-z0-9]{20,}"
    r"|gh[ousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}"
    r"|AKIA[0-9A-Z]{16}|ASIA[0-9A-Z]{16}"
    r"|whsec_[A-Za-z0-9]{16,}|xox[baprs]-[A-Za-z0-9-]{10,}"
    r"|sk-(ant-)?[A-Za-z0-9_-]{20,}|AIza[0-9A-Za-z_-]{35}"
    r"|[sr]k_(live|test)_[A-Za-z0-9]{16,}|glpat-[A-Za-z0-9_-]{20,}"
    r"|npm_[A-Za-z0-9]{20,}|hf_[A-Za-z0-9]{20,}"
    r"|SG\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}"
    r"|pypi-[A-Za-z0-9_-]{20,}"
    r"|[a-z][a-z0-9+.-]{0,31}://[^/\s\"']{0,256}:[^/@\s\"']{1,256}@"
    r"|gsk_[A-Za-z0-9]{20,}|dckr_pat_[A-Za-z0-9_-]{20,}"
    r"|lin_api_[A-Za-z0-9]{20,}|AGE-SECRET-KEY-1[A-Z0-9]{20,}"
    r"|xoxe(\.xox[bp])?-[A-Za-z0-9-]{10,}"
    r"|hooks\.slack\.com/services/[A-Za-z0-9/]+"
    r"|discord(?:app)?\.com/api/webhooks/\d+/[\w-]+"
    r"|api\.telegram\.org/bot\d+:[\w-]+"
    r"|shpat_[0-9a-fA-F]{32}|dop_v1_[0-9a-f]{64}"
    r"|ATATT[0-9A-Za-z_-]{20,}|sq0(?:atp|csp)-[0-9A-Za-z_-]{20,}"
    r"|ya29\.[0-9A-Za-z_-]{20,}|1//0[0-9A-Za-z_-]{20,}"
    r"|xapp-\d-[0-9A-Za-z-]{20,}"
    r"|(?i:(?:master_key|titlekek|header_key|sd_seed|"
    r"key_area_key|package2_key|aes_kek|eticket_rsa_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"
    r"|GOCSPX-[A-Za-z0-9_-]{20,}|sb_secret_[A-Za-z0-9_-]{16,}"
    r"|xai-[A-Za-z0-9]{20,}|pplx-[A-Za-z0-9]{20,}"
    r"|(?:ABIA|ACCA)[0-9A-Z]{16}|gl(?:soat|ldt)-[A-Za-z0-9_-]{16,}"
    r"|do[or]_v1_[0-9a-f]{64}|shp(?:ca|pa|ss)_[0-9a-fA-F]{32}"
    r"|key-[0-9a-f]{32}|r8_[A-Za-z0-9]{20,}"
    r"|AccountKey=[A-Za-z0-9+/]{40,}={0,2}"
    r"|SharedAccessKey=[A-Za-z0-9+/]{20,}={0,2}"
    r"|PrivateKey\s*=\s*[A-Za-z0-9+/]{43}="
    r"|sbp_[0-9a-f]{40}|glrt-[A-Za-z0-9_-]{16,}"
    r"|PuTTY-User-Key-File[-]"
    r"|minisign encrypted secret ke[y]"
    r"|PresharedKey\s*=\s*[A-Za-z0-9+/]{43}="
    r"|BEGIN OpenVPN Static ke[y] V1"
    r"|hv[sb]\.[A-Za-z0-9_-]{20,}|re_[A-Za-z0-9]{20,}"
    r"|rnd_[A-Za-z0-9]{20,}|glsa_[A-Za-z0-9_]{20,}"
    r"|sntrys_[A-Za-z0-9_-]{20,}|pul-[0-9a-f]{40}"
    r"|NRAK-[A-Z0-9]{20,}|gl(?:agent|cbt)-[A-Za-z0-9_-]{16,}"
    r"|oy2[a-z0-9]{43}"
    r"|(?i:(?:bis_key|device_key|mariko_kek|mariko_bek|"
    r"tsec_root|package1_key|master_kek|sd_card|"
    r"common_key|save_mac_key|save_key|fuse_key|"
    r"key_source|kek_source|ssl_key|rsa_private_kek|"
    r"bootloader_key|spl_key|trustzone_key|"
    r"aes_key|rsa_key|hmac_key|amiibo[a-z_]*|"
    r"nca_key|ticket_key|"
    r"keyblob|encrypted_keyblob|rsa_oaep_kek|"
    r"ssl_rsa_kek|header_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|Bearer\s+[A-Za-z0-9._~+/=-]{16,}"
    r"|ops_ey[A-Za-z0-9_-]{20,}"
    r"|dp\.(?:st|pt|ct|sa|scim)\.[A-Za-z0-9_.-]{20,}"
    r"|pscale_(?:tkn|pw|oauth)_[A-Za-z0-9_-]{16,}"
    r"|ph[cx]_[A-Za-z0-9]{20,}|nfp_[A-Za-z0-9]{20,}"
    r"|SharedAccessSignature=[^\s\"']{20,}"
    r"|(?i:aws_secret_access_key\s*[:=]\s*"
    r"\"?[A-Za-z0-9/+=]{40})"
    r"|(?i:authorization:\s*Basic\s+"
    r"[A-Za-z0-9+/]{16,}={0,2})"
    r"|(?i:x-api-key:\s*[A-Za-z0-9_.-]{16,})"
    r"|(?i:client_secret\s*[:=]\s*[\'\"]"
    r"[A-Za-z0-9_-]{16,}[\'\"])"
    r"|tskey-(?:api|auth|client|scim)-[A-Za-z0-9_-]{16,}"
    r"|ntn_[A-Za-z0-9]{20,}|figd_[A-Za-z0-9_-]{20,}"
    r"|HRKU-[0-9a-f-]{20,}|dapi[0-9a-f]{32}"
    r"|SK[0-9a-f]{32}"
    r"|secret_[A-Za-z0-9]{20,}|sk_[A-Za-z0-9]{20,}"
    r"|fw_[A-Za-z0-9]{20,}"
    r"|pat[A-Za-z0-9]{14}\.[0-9a-f]{64}"
    r"|dt0c01\.[A-Za-z0-9_-]{20,}"
    r"|glc_eyJ[A-Za-z0-9_-]{20,}"
    r"|NR(?:JS|AA)-[A-Za-z0-9_-]{20,}"
    r"|[A-Za-z0-9]{14,64}\.atlasv1\.[A-Za-z0-9_-]{40,}"
    r"|(?i:(?:x-auth-token|api-key|auth-token):"
    r"\s*[A-Za-z0-9_-]{20,})"
    r"|(?i:(?:api_key|access_token|refresh_token|"
    r"auth_token|secret_key|encryption_key|"
    r"private_key_id|consumer_key|"
    r"aws_session_token|"
    r"signing_key|webhook_secret|session_secret|"
    r"jwt_secret|private_key)\s*[:=]\s*['\"]"
    r"[A-Za-z0-9_./+=-]{16,}['\"])"
    # Sin comillas (r91): las asignaciones genericas de arriba
    # exigian comillas y un valor pelado estilo .env/.ini en un
    # propio subia a ci-repo sin que el barrido lo viera. Valor
    # sin punto (una referencia a variable no casa) y con algun
    # digito en los primeros 128 (un nombre de variable tampoco).
    # r92: la comilla del valor es opcional — en JSON la clave va
    # entrecomillada ("api_key": "…") y las genericas de arriba
    # no admiten comilla tras el nombre, asi que escapaba; y la
    # forma XML <password>…</password> tampoco casaba ninguna.
    r"|(?i:\b(?:api_key|access_token|refresh_token|"
    r"auth_token|secret_key|encryption_key|signing_key|"
    r"webhook_secret|session_secret|jwt_secret|private_key|"
    r"client_secret|passphrase|consumer_secret|app_secret|"
    r"shared_secret|master_secret|recovery_key|license_key|"
    r"api_secret|github_token|gitlab_token|npm_token|apikey|"
    r"bearer_token|session_token|id_token|access_key|"
    r"secret_access_key|shared_key|auth_key|decryption_key|"
    r"signing_secret|jwt_key|session_key|master_key|"
    r"cookie_secret|csrf_secret|token|secret|password|passwd)"
    r"[\"']?\s*[:=]\s*[\"']?"
    r"(?=[A-Za-z0-9_+/=-]{0,128}\d)[A-Za-z0-9_+/=-]{16,})"
    r"|(?i:<(?:password|passwd|api[_-]?key|client_secret|"
    r"access_token|auth_token|secret_key|private_key|token|"
    r"secret)>\s*[^<\s]{8,})"
    r"|X-(?:Amz|Goog)-Signature=[0-9a-f]{64}"
    r"|https://[0-9a-f]{32}@[A-Za-z0-9.-]*"
    r"sentry\.io/|[0-9a-f]{32}-us\d{1,2}\b"
    r"|(?i:(?:tsec_secret|save_mac_kek|title_key|"
    r"prod_key|dev_key|retail_key|firmware_key|"
    r"boot_key|kernel_key|otp_key)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:\w{0,64}password|passwd|pwd)\s*[:=]\s*"
    r"['\"][^'\"]{8,}['\"])"
    r"|(?i:(?:x-goog-api-key|x-amz-security-token|"
    r"x-session-token):\s*[A-Za-z0-9_-]{20,})"
    r"|(?i:authorization:\s*(?:Token|ApiKey)\s+"
    r"[A-Za-z0-9._~+/=-]{20,})"
    r"|FlyV1\s+[A-Za-z0-9_-]{20,}"
    r"|\b\d{8,10}:[A-Za-z0-9_-]{35}\b"
    r"|\b[A-Za-z0-9_-]{24}\.[A-Za-z0-9_-]{6}\."
    r"[A-Za-z0-9_-]{27,}\b"
    r"|glwt-[A-Za-z0-9_-]{16,}"
    r"|[?&]sig=[A-Za-z0-9%+/=]{20,}"
    r"|A(?:GPA|IDA|IPA|NPA|NVA|ROA|SCA)[0-9A-Z]{16}"
    r"|sq[au]_[0-9a-f]{40}|sqp_[0-9a-f]{40}"
    r"|bkua_[A-Za-z0-9]{20,}|syt_[A-Za-z0-9_-]{20,}"
    r"|rzp_(?:live|test)_[A-Za-z0-9]{10,}"
    r"|FLWSECK-[A-Za-z0-9_-]{10,}"
    r"|APP_USR-\d+-[A-Za-z0-9-]{20,}"
    r"|pdl_(?:live|test)_apikey_[A-Za-z0-9_-]{10,}"
    r"|c[ks]_[0-9a-f]{40}"
    r"|lsv2_(?:pt|sk)_[A-Za-z0-9_-]{20,}"
    r"|csk-[A-Za-z0-9_-]{20,}|API-[A-Z0-9]{26}"
    r"|AKCp[A-Za-z0-9]{20,}"
    r"|pat-(?:na1|eu1)-[0-9a-f-]{36}"
    r"|EAA[A-Za-z0-9]{20,}"
    r"|(?i:(?:x-access-token|x-refresh-token|"
    r"ocp-apim-subscription-key|x-functions-key|"
    r"cf-access-client-secret|x-vault-token|"
    r"x-consul-token|x-nomad-token|private-token|"
    r"job-token|apikey):\s*[A-Za-z0-9_./+=-]{16,})"
    r"|(?i:\b(?:token|secret|credential|credentials|"
    r"cookie|session_id|passphrase|consumer_secret|"
    r"app_secret|shared_secret|master_secret|"
    r"recovery_key|license_key)[\"']?\s*[:=]\s*"
    r"['\"][A-Za-z0-9_./+=-]{16,}['\"])"
    r"|[?&](?:access_token|api_key|apikey|"
    r"client_secret|password|secret|token)="
    r"[A-Za-z0-9_./+=-]{16,}"
    r"|(?i:(?:^|[;\s])password\s*=\s*[^\s;'\"]{8,})"
    r"|\w{1,64}:[^@\s]{1,1024}@tcp\("
    r"|outlook\.office\.com/webhook/"
    r"[0-9a-f-]{36}@"
    r"|chat\.googleapis\.com/v1/spaces/"
    r"[A-Za-z0-9_-]+/messages\?key="
    r"|open\.feishu\.cn/open-apis/bot/v2/hook/"
    r"[0-9a-f-]{36}"
    r"|oapi\.dingtalk\.com/robot/send\?"
    r"access_token=[0-9a-f]{32,}"
    r"|qyapi\.weixin\.qq\.com/cgi-bin/webhook/send\?"
    r"key=[0-9a-f-]{36}"
    r"|BEGIN PGP MESSAG[E]"
    r"|BEGIN AGE ENCRYPTED FIL[E]"
    r"|\b[5KL][1-9A-HJ-NP-Za-km-z]{50,51}\b"
    r"|[xyzt]prv[0-9A-Za-z]{100,}"
    r"|v[1-4]\.(?:local|public)\.[A-Za-z0-9_-]{20,}"
    r"|mfa\.[A-Za-z0-9_-]{20,}|IGQVJ[A-Za-z0-9_-]{20,}"
    r"|access_token\$production\$[A-Za-z0-9$]{10,}"
    r"|SCWSECRET-[0-9a-f-]{36}"
    r"|hooks\.zapier\.com/hooks/catch/\d+/[A-Za-z0-9]+"
    r"|(?:chat|hooks)\.[A-Za-z0-9.-]{1,128}/hooks/[A-Za-z0-9/]{20,}"
    r"|hook\.[A-Za-z0-9.-]{0,64}make\.com/[A-Za-z0-9]{10,}"
    r"|[?&]Signature=[A-Za-z0-9%+/=]{20,}"
    r"|\b0x[0-9a-fA-F]{64}\b"
    r"|(?i:client-(?:key|certificate)-data\s*[:=]\s*"
    r"[A-Za-z0-9+/=]{20,})"
    r"|(?i:x-[a-z0-9-]{0,64}(?:token|key|secret):"
    r"\s*[A-Za-z0-9_./+=-]{16,})"
    r"|(?i:\b(?:api_secret|app_key|client_key|"
    r"server_key|host_key|deploy_key|root_key|"
    r"backup_key|recovery_code|backup_code|"
    r"seed_phrase|mnemonic|ssl_key|tls_key|"
    r"github_token|gitlab_token|npm_token|"
    r"ansible_vault|google_credentials|"
    r"azure_credentials|aws_secret|azure_secret|"
    r"gcp_secret|google_secret|serial_key|cd_key|"
    r"wifi_key|apikey|bearer_token|session_token|"
    r"id_token|access_key|secret_access_key|db_pass|"
    r"psk|pre_shared_key|preshared_key|shared_key)"
    r"[\"']?\s*[:=]\s*"
    r"['\"][A-Za-z0-9_./+=-]{16,}['\"])"
    r"|[?&](?:api_secret|auth_token|refresh_token|"
    r"session_id|cookie|passphrase|consumer_secret|"
    r"app_secret|shared_secret|master_secret|"
    r"recovery_key|license_key|signature|key)="
    r"[A-Za-z0-9_./+=-]{20,}"
    r"|BEGIN (?:SSH|TSS) PRIVATE KE[Y]"
    r"|BEGIN (?:[A-Z0-9]+ ){0,4}(?:SECRET|SEED|MNEMONIC)"
    r"(?: KEY)?\b"
    r"|00D[0-9A-Za-z]{12,15}![A-Za-z0-9._-]{20,}"
    r"|sk_sbox_[A-Za-z0-9_-]{16,}|AQE[A-Za-z0-9_-]{30,}"
    r"|(?:pi|seti)_[A-Za-z0-9]{10,}_secret_"
    r"[A-Za-z0-9]{10,}|cs_(?:live|test)_[A-Za-z0-9]{20,}"
    r"|rk_(?:live|test)_[A-Za-z0-9]{20,}"
    r"|\b00[A-Za-z0-9_-]{40}\b"
    r"|secret-(?:test|live)-[A-Za-z0-9_-]{20,}"
    r"|xnd_(?:development|production)_[A-Za-z0-9]{20,}"
    r"|BEGIN (?:RECOVERY|PASSWORD|PASSPHRASE|"
    r"CREDENTIALS|TOKEN|API KEY|ACCESS KEY|"
    r"ENCRYPTION KEY|SIGNING KEY|MASTER KEY|"
    r"ROOT KEY)\b"
    r"|(?i:\b(?:auth_key|decryption_key|"
    r"signing_secret|jwt_key|session_key|"
    r"master_key|secure_auth_key|logged_in_key|"
    r"nonce_key|auth_salt|secure_auth_salt|"
    r"logged_in_salt|nonce_salt|cookie_secret|"
    r"csrf_secret)[\"']?\s*[:=]\s*"
    r"['\"][A-Za-z0-9_./+=-]{16,}['\"])"
    r"|[?&](?:session_token|id_token|access_key|"
    r"secret_access_key|private_key|"
    r"encryption_key|signing_key|webhook_secret|"
    r"jwt_secret|session_secret|consumer_key|"
    r"aws_session_token|X-Amz-Security-Token)="
    r"[A-Za-z0-9_./+=-]{20,}"
    r"|(?i:authorization:\s*Digest\s+[^\n]{0,512}"
    r"response=[\"']?[0-9a-f]{32})"
    r"|(?i:(?:set-)?cookie:\s*[^=\s]+="
    r"[A-Za-z0-9_./+=-]{20,})"
    r"|nsec1[0-9a-z]{20,}|suiprivkey1[0-9a-z]{20,}"
    r"|edsk[A-Za-z0-9]{40,}|ed25519:[A-Za-z0-9]{40,}"
    r"|(?i:(?:cpu_key|dvd_key|hdd_key|klicensee|"
    r"idps|sd_key|key_x|key_y|tsec_key|"
    r"eid_root_key|per_console_key|metldr_key|"
    r"bootldr_key|lv0_key|lv1_key|lv2_key|"
    r"npdrm_key|starbuck_key|ancast_key|"
    r"movable_sed)[a-z0-9_]*\s*[:=]\s*"
    r"\"?[0-9a-f]{32,})"
    r"|AAAA[A-Za-z0-9_-]{7}:APA91b[A-Za-z0-9_-]{100,}"
    r"|\b6L[0-9A-Za-z_-]{38}\b"
    r"|Signature=[0-9a-f]{64}\b"
    r"|(?i:authorization:\s*(?:Signature|Hawk)\s+"
    r"[^ \n]*(?:signature|mac)=\"?[A-Za-z0-9+/=]{20,})"
    r"|[?&](?:code|otp|totp|mfa_code|"
    r"verification_code|reset_token|"
    r"confirm_token|invite_token|magic_token)="
    r"[A-Za-z0-9_./+=-]{16,}"
    r"|(?i:InstrumentationKey\s*=\s*[0-9a-f-]{36})"
    r"|\[(?:\d{1,3},){63}\d{1,3}\]"
    r"|(?i:(?:keyvault_key|seeprom_key|nand_key|"
    r"nand_hmac|twl_key|ctr_key|firm_key|"
    r"bootrom_key|sighax_key|slot_key|keyslot|"
    r"eid[0-5]_key|act_key|smc_key|1bl_key|"
    r"wiiu_key|vwii_key|3ds_key|n3ds_key)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|GR1348941[0-9A-Za-z_-]{20,}"
    r"|hooks\.slack\.com/(?:triggers|workflows)/[A-Za-z0-9/]+"
    r"|DefaultEndpointsProtocol=https;AccountNam[e]="
    r"|(?i:(?:primary|secondary)key\s*=\s*"
    r"[A-Za-z0-9+/]{40,}={0,2})"
    r"|[?&](?:GoogleAccessId|AWSAccessKeyId|"
    r"api-key|access-token|x-api-key|"
    r"X-Amz-Credential|X-Goog-Credential)="
    r"[A-Za-z0-9_./+=-]{16,}"
    r"|[\w.-]{1,63}\.webhook\.office\.com/webhookb2/"
    r"[A-Za-z0-9/]+"
    r"|cf(?:at|ut)_[A-Za-z0-9_-]{20,}"
    r"|4/0A[A-Za-z0-9_-]{20,}"
    # key+14 de Airtable exige digito: sin el,
    # keyChangedHandler (DmGamepad.m) caia.
    r"|\bkey(?=[A-Za-z0-9]{14}\b)"
    r"[A-Za-z0-9]*[0-9][A-Za-z0-9]*\b"
    r"|(?i:(?:appldr_key|isoldr_key|rvk_key|"
    r"spp_key|lv3_key|eticket_key|ssl_rsa_key)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:xci_key|gamecard_key|lotus_key|"
    r"mariko_master_kek|keyblob_mac_key|"
    r"master_key_source|package2_key_source|"
    r"titlekek_source|header_key_source|"
    r"nca_header_key|rif_key|kv_key|fcrt_key|"
    r"ecc_key|ng_key|openpsid|psid|nand_cid)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|\bLTAI[0-9A-Za-z]{12,20}\b"
    r"|\bAKID[0-9A-Za-z]{13,20}\b"
    r"|\bA21AA[0-9A-Za-z_-]{20,}"
    r"|(?i:(?:eticket_rsa_key|rsa_oaep_key)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|tgp_v1_[A-Za-z0-9_-]{20,}"
    r"|(?i:(?:sd_kek|sd_mac_key|package1_mac_key|"
    r"package2_mac_key|key_area_kek|title_kek|"
    r"bis_kek|device_kek|fuse_kek|ticket_kek|"
    r"nca_kek|ssl_kek|device_mac_key|bis_mac_key|"
    r"save_kek|eticket_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:package2_kek|mariko_aes_kek|tsec_kek|"
    r"common_kek|spl_kek|bootloader_kek|master_mac_key|"
    r"package1_kek|fuse_mac_kek|device_mac_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:package1_mac_kek|package2_mac_kek|"
    r"sd_mac_kek|ticket_mac_key|nca_mac_key|"
    r"header_mac_key|title_mac_key|ssl_mac_key|"
    r"eticket_mac_key|ticket_mac_kek|nca_mac_kek|"
    r"common_mac_key|tsec_mac_key)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:spl_mac_key|spl_mac_kek|"
    r"bootloader_mac_key|mariko_mac_key|"
    r"mariko_mac_kek|keyblob_kek|keyblob_mac_kek|"
    r"rsa_mac_key|aes_mac_key|hmac_kek|"
    r"tsec_mac_kek|key_area_mac_key|"
    r"key_area_mac_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:trustzone_kek|trustzone_mac_key|"
    r"secure_boot_kek|secure_boot_mac_key|otp_kek|"
    r"otp_mac_key|kernel_kek|kernel_mac_key|"
    r"boot_kek|boot_mac_key|firmware_kek|"
    r"firmware_mac_key|prod_kek|retail_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:factory_kek|factory_mac_key|"
    r"secure_element_kek|se_mac_key|trustlet_kek|"
    r"drm_kek|drm_mac_key|hdcp_kek|hdcp_mac_key|"
    r"widevine_kek|playready_kek|fairplay_kek|"
    r"attestation_kek|provisioning_kek|efuse_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:dev_kek|dev_mac_key|debug_kek|"
    r"debug_mac_key|test_kek|staging_kek|oem_kek|"
    r"oem_mac_key|vendor_kek|vendor_mac_key|"
    r"field_kek|rma_kek|rma_mac_key|service_kek|"
    r"diag_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:platform_kek|platform_mac_key|soc_kek|"
    r"soc_mac_key|chip_kek|chip_mac_key|"
    r"activation_kek|pairing_kek|lockdown_kek|"
    r"secure_enclave_kek|sep_kek|sep_mac_key)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:root_kek|signing_kek|encryption_kek|"
    r"wrapping_kek|storage_kek|data_kek|content_kek|"
    r"license_kek|account_kek|user_kek|session_kek|"
    r"transport_kek|backup_kek|recovery_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:tenant_kek|org_kek|project_kek|"
    r"workspace_kek|environment_kek|region_kek|"
    r"cluster_kek|node_kek|host_kek|server_kek|"
    r"client_kek|app_kek|api_kek|namespace_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:database_kek|cache_kek|queue_kek|"
    r"stream_kek|bucket_kek|volume_kek|disk_kek|"
    r"file_kek|object_kek|record_kek|message_kek|"
    r"payload_kek|secret_kek|token_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:archive_kek|snapshot_kek|image_kek|"
    r"media_kek|audio_kek|video_kek|document_kek|"
    r"mail_kek|chat_kek|cookie_kek|password_kek|"
    r"credential_kek|auth_kek|login_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:incident_kek|alert_kek|oncall_kek|"
    r"escalation_kek|webhook_kek|notification_kek|"
    r"pager_kek|status_kek|monitor_kek|telemetry_kek|"
    r"metrics_kek|tracing_kek|logging_kek|audit_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:sales_kek|crm_kek|deal_kek|"
    r"pipeline_kek|lead_kek|contact_kek|"
    r"customer_kek|quote_kek|invoice_kek|"
    r"billing_kek|payment_kek|order_kek|cart_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:payroll_kek|salary_kek|employee_kek|"
    r"candidate_kek|hiring_kek|hr_kek|"
    r"benefits_kek|pension_kek|tax_kek|"
    r"wage_kek|bonus_kek|equity_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:finance_kek|accounting_kek|ledger_kek|"
    r"journal_kek|receipt_kek|expense_kek|"
    r"budget_kek|forecast_kek|treasury_kek|"
    r"bank_kek|card_kek|loan_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:(?:legal_kek|contract_kek|signature_kek|"
    r"notary_kek|clause_kek|exhibit_kek|"
    r"affidavit_kek|agreement_kek|counsel_kek|"
    r"docket_kek|filing_kek|escrow_kek)"
    r"[a-z0-9_]*\s*[:=]\s*\"?[0-9a-f]{32,})"
    r"|(?i:\b\w{0,32}?(?:" + _NOMBRES_SECRETOS + r")"
    r"(?:[_-]\w{1,16})?[\"']?\s*(?:[:=]=?|=>)\s*[\"'`(]?"
    r"(?=[A-Za-z0-9_+/=-]{0,128}\d)[A-Za-z0-9_+/=-]{16,})"
    r"|(?i:\b\w{0,32}?(?:" + _NOMBRES_SECRETOS + r")"
    r"[\"']?\s*:\s*[|>][+-]?\s*\n\s*"
    r"(?=[A-Za-z0-9_+/=-]{0,128}\d)[A-Za-z0-9_+/=-]{16,})"
    r"|(?i:<key>\s*(?:\w{0,32}[_-])?(?:"
    + _NOMBRES_SECRETOS
    + r")\s*</key>\s*<string>\s*[^<\s]{8,})"
    r"|(?i:\bdefine\(\s*[\"'](?:\w{0,32}[_-])?(?:"
    + _NOMBRES_SECRETOS
    + r")[\"']\s*,\s*[\"'][^\"']{8,})"
    r"|(?i:\bENV\s+(?:\w{0,32}[_-])?(?:"
    + _NOMBRES_SECRETOS + r")\s+[^\s]{8,})"
    r"|(?i:\bauthorization:\s*bearer\s+"
    r"[A-Za-z0-9._~+/=-]{16,})"
    r"|(?i:\bset\(\s*(?:\w{0,32}[_-])?(?:"
    + _NOMBRES_SECRETOS + r")\s+[\"'][^\"']{8,})"
    r"|(?i:\b(?:requirepass|masterauth)\s+[^\s]{8,})"
    # Valor con simbolos/puntos (r94): las alternativas de
    # arriba exigen el valor en [A-Za-z0-9_+/=-], asi que un
    # token con !#$%~^.:@ o escape \uXXXX, pelado o entre
    # comillas, escapaba entero (probado: 11 de 18 formatos
    # nuevos). Se exige digito y simbolo en los primeros 128
    # y se excluyen la referencia punteada sin digito en el
    # primer segmento (configuracion.delUsuario1, r92) y la
    # URL; la concatenacion de dos literales tambien casa.
    r"|(?i:\b\w{0,32}?(?:"
    + _NOMBRES_SECRETOS
    + r"|token|secret|credentials?|passphrase|cookie)"
    r"(?:[_-]\w{1,16})?[\"']?\s*"
    r"(?:[:=]=?|=>|&#61;|&equals;)\s*[\"'`]?"
    r"(?![A-Za-z_][A-Za-z_]*\.[A-Za-z_])"
    r"(?![a-z][a-z0-9+.-]*://)"
    r"(?=[A-Za-z0-9!#$%~^.:/_+=@\\-]{0,128}\d)"
    r"(?=[A-Za-z0-9!#$%~^.:/_+=@\\-]{0,128}"
    r"[!#$%~^.:@\\])"
    r"[A-Za-z0-9][A-Za-z0-9!#$%~^.:/_+=@\\-]{15,})"
    r"|(?i:\b\w{0,32}?(?:"
    + _NOMBRES_SECRETOS
    + r"|token|secret)[\"']?\s*[:=]\s*"
    r"(?=[^;\n]{0,160}\d)"
    r"[\"'][A-Za-z0-9_+/=-]{8,}[\"']\s*\+\s*"
    r"[\"'][A-Za-z0-9_+/=-]{8,}[\"'])"
    r"|(?i:\b\w{0,32}?(?:"
    + _NOMBRES_SECRETOS
    + r"|token|secret)(?:[_-]\w{1,16})?"
    r"(?:&#61;|&equals;)\s*[\"']?"
    r"(?=[A-Za-z0-9_+/=-]{0,128}\d)"
    r"[A-Za-z0-9_+/=-]{16,})"
    # Credenciales en línea de comandos/netrc (r98): el
    # valor no lleva nombre de secreto delante y escapaba
    # entero (sshpass/curl/docker/netrc probados). La
    # referencia a variable ($…) no casa: no es el valor.
    r"|(?i:\bsshpass\s+-p\s*(?![\"']?\$)\S{8,})"
    r"|(?i:\b(?:curl|wget)\b[^\n]{0,256}?"
    r"(?:\s-u\s*|\s--user(?:=|\s+))"
    r"[^\s:'\"]{1,64}:(?!\$)[^\s'\"]{8,})"
    r"|(?i:\bdocker\s+login\b[^\n]{0,256}?"
    r"(?:\s-p\s*|\s--password(?:=|\s+))"
    r"(?![\"']?\$)\S{8,})"
    r"|(?i:\bmachine\s+\S+\s+login\s+\S+\s+"
    r"password\s+\S{8,})"
    # Concatenación corta y frase sin comillas (r99): la
    # concatenación de r94 exigía 8+8 y un prefijo partido
    # («ghp_» + resto, api_key = «Ab3d» + resto) escapaba;
    # y una passphrase YAML sin comillas con espacios no
    # casaba ninguna alternativa de valor sin espacios.
    # Barrido del árbol que sube: sin falsos positivos.
    r"|[\"'](?:ghp_|github_pat_|gh[ousr]_|sk-(?:ant-)?|"
    r"AKIA|ASIA|xox[baprs]-|glpat-|npm_|hf_|AIza)"
    r"[A-Za-z0-9_-]{0,19}[\"']\s*\+\s*"
    r"[\"'][A-Za-z0-9_-]{8,}[\"']"
    r"|(?i:\b\w{0,32}?(?:api[._-]?key|access[._-]?token|"
    r"client[._-]?secret|secret[._-]?key|private[._-]?key|"
    r"password|passwd|pwd|token|secret)[\"']?\s*[:=]\s*"
    r"[\"'][A-Za-z0-9_+/=-]{1,7}[\"']\s*\+\s*"
    r"[\"'][A-Za-z0-9_+/=-]{12,}[\"'])"
    r"|(?i:\b(?:password|passwd|pwd)[\"']?\s*[:=]\s*"
    r"(?![\"']?\$)(?:[A-Za-z0-9]+[ ]){2,}[A-Za-z0-9]+)")
# r94: .sh entró en EXTENSIONES_SENSIBLES (kits sin
# scripts), pero ci-repo lleva tools/*.sh propios
# legítimos; aquí no se prohíbe.
PROHIBIDOS = tuple(
    e for e in EXTENSIONES_SENSIBLES if e != ".sh") + (
    ".zip", ".gz", ".xz", ".7z", ".dylib",
    ".so", ".a", ".o")
NOMBRES_PROHIBIDOS = NOMBRES_SENSIBLES
# Icono (r90): fuera de ci-repo, lo genera CI con
# tools/generar_icono.py (stdlib) afirmando este sha256 RGB;
# en local debe existir idéntico (sin binarios en la subida).
ICONO = "ios/PeanutsIOS/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
ICONO_RGB_SHA256 = ("8a939cc6725b9f50818eab949494571895a719899"
                    "ffd6ca655f8baaa4b1ca592")
FUENTE = "ios/PeanutsIOS/standard.ttf"
FUENTE_SHA256 = ("5d9684f477933f00bf42bd8d6a0c3fba4609f9c052db285820dfdb"
                 "377c310f9d")  # = third_party/fonts/NotoSans-Regular-subset.ttf del upstream fijado
AMIIBO = "ios/PeanutsIOS/amiibo_db.tsv"
# = app/src/main/res/raw/amiibo_db.tsv del upstream fijado (r89:
# idéntica byte a byte, fuera de ci-repo como standard.ttf).
AMIIBO_SHA256 = ("8a19b1b227deccaf8482a68ac33d307cf6ba2e97c0f8ba66f9a"
                 "4c9f55ad6a98f")

# Caché local del barrido de secretos (r87): SECRETOS prueba 208
# alternativas en cada posición y barrer los 16 MiB costaba ~160 s
# en cada preparar/--check, con el cerrojo retenido y los frentes
# en paralelo esperando en silencio. Se memoiza por sha256 del
# contenido: lo ya barrido limpio con este mismo patrón no se
# rebarre; un archivo cambiado tiene otro hash y se barre entero.
# Solo vive en local (fuera de ci-repo y en el .gitignore
# generado), se invalida si cambia el patrón o Python, y una
# caché con forma mala se ignora entera (se barre todo).
_CACHE_SECRETOS = os.path.join(RAIZ, ".peanuts-secretos-cache")
_CACHE_CABECERA = "v1 {} {}.{}".format(
    hashlib.sha256(SECRETOS.pattern.encode()).hexdigest(),
    *sys.version_info[:2])


def _cache_secretos_leer():
    try:
        fd = os.open(_CACHE_SECRETOS, os.O_RDONLY
                     | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_NONBLOCK", 0))
    except OSError:
        return set()
    try:
        import stat as _stat
        st = os.fstat(fd)
        if not _stat.S_ISREG(st.st_mode) \
                or st.st_size > 1 << 20:
            return set()
        datos = os.read(fd, (1 << 20) + 1)
    except OSError:
        return set()
    finally:
        os.close(fd)
    try:
        lineas = datos.decode("ascii").splitlines()
    except UnicodeDecodeError:
        return set()
    if not lineas or lineas[0] != _CACHE_CABECERA:
        return set()
    hashes = set(lineas[1:])
    if len(hashes) > 10000 or any(
            not re.fullmatch(r"[0-9a-f]{64}", h)
            for h in hashes):
        return set()
    return hashes


def _cache_secretos_guardar(hashes):
    tmp = _CACHE_SECRETOS + f".tmp-{os.getpid()}"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT
                     | os.O_EXCL
                     | getattr(os, "O_NOFOLLOW", 0), 0o644)
        with os.fdopen(fd, "w", encoding="ascii",
                       newline="\n") as f:
            f.write(_CACHE_CABECERA + "\n"
                    + "\n".join(sorted(hashes)) + "\n")
        os.replace(tmp, _CACHE_SECRETOS)
    except OSError:
        try:
            os.unlink(tmp)
        except OSError:
            pass


def manifiesto():
    """({propio: sha256}, {destino: sha256}) del manifiesto.

    Se lee con el lector de ci_reunir_motor.py, no con uno propio
    recortado: el anterior solo validaba las filas «propio» y una
    colisión propio/upstream (duplicado, caja/Unicode, ancestro)
    pasaba aquí y solo caía al reunir en CI, tras subir. Y sin la
    lista entera de destinos no se puede cazar el archivo de
    engine/ que no está en el manifiesto (abajo).
    """
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from ci_reunir_motor import leer_manifiesto
    filas = leer_manifiesto()
    propios = {d: h for d, repo, _o, h in filas if repo == "propio"}
    return propios, {d: h for d, _r, _o, h in filas}


def sha256(ruta):
    m = hashlib.sha256()
    with open(ruta, "rb") as f:
        for trozo in iter(lambda: f.read(1 << 20), b""):
            m.update(trozo)
    return m.hexdigest()


def _ruta_no_subible(rel):
    """Motivo si rel no debe viajar en ci-repo, o None (r97).

    La forma se afirma al recoger y otra vez sobre el staging
    ya copiado: las comprobaciones tempranas (solo ios.yml en
    .github, sin dotfiles ni parciales) quedaban lejos de la
    copia, y un archivo plantado entre ambas —otro frente en
    paralelo editando el árbol— subía sin pasar por ellas.
    Los invisibles/bidi en el nombre tampoco se miraban fuera
    del manifiesto (que sí los prohíbe, _ruta_segura): un
    «Vista\\u202Etxt.swift» o un «json\\u200B.py» viajaban
    disfrazados al repo público y al checkout de CI.
    """
    if any(unicodedata.category(c) in ("Cc", "Cf", "Zl", "Zp")
           or (unicodedata.category(c) == "Zs" and c != " ")
           for c in rel):
        return f"nombre con invisibles/bidi: {rel!r}"
    if rel.startswith(".github/") and rel != (
            ".github/workflows/ios.yml"):
        return f"segundo archivo en .github/: {rel}"
    partes = rel.split("/")
    if any(p.startswith(".") for p in partes) and rel not in (
            ".gitignore", ".github/workflows/ios.yml",
            "engine/kits/.cargo/config.toml"):
        return f"dotfile en la subida: {rel}"
    if any(".parcial-" in p or p.endswith(".parcial")
           for p in partes):
        return f"parcial de generador en la subida: {rel}"
    return None


def gitignore(lista_propios):
    lineas = [
        "# Generado por tools/preparar_ci_repo.py (tanda 7)",
        "# Upstream y motor reunido en CI: no se suben, se reconstruyen",
        "upstream/",
        ".peanuts-secretos-cache",
        # Cerrojo y parciales de los generadores (r94): si se
        # corren tools dentro de ci-repo no quedan untracked
        # listos para commitear (r92 lo dejo como menor).
        ".peanuts-ios.lock",
        "*.parcial-*.tmp",
        "*.parcial",
        "build.log",
        "linkmap.txt",
        "ios/build/",
        "ios/Payload/",
        "ios/PeanutsIOS/pack/",
        # Generado por xcodegen de project.yml
        "ios/PeanutsIOS/PeanutsIOS.entitlements",
        "ios/*.xcodeproj/",
        ".DS_Store",
        "*.ipa",
        "engine/kits/target/",
        "__pycache__/",
        "audit/",
        "ios/PeanutsIOS/catalogo.json",
        "ios/PeanutsIOS/interruptores.json",
        "ios/PeanutsIOS/standard.ttf",
        "ios/PeanutsIOS/controller-art.txt",
        "ios/PeanutsIOS/nintendo_ext.ttf",
        "ios/PeanutsIOS/amiibo_db.tsv",
        "engine/**",
    ]
    # Parcheado (r95): no viaja entero, lo reconstruye reunir
    # en CI; no se des-ignora (queda bajo engine/** y además
    # explícito al final, tras los !propio).
    lista_propios = [r for r in lista_propios if r not in PARCHES]
    # Des-ignorar los directorios padre y cada archivo propio.
    dirs = set()
    for ruta in lista_propios:
        # r119-7: "/".join(partes[:i]) por nivel era
        # cuadratico en una ruta profunda del manifiesto
        # (gemelo de r118-6 en verificar_ipa). Prefijo
        # incremental, mismo conjunto.
        prefijo = ""
        for parte in ruta.split("/")[:-1]:
            prefijo = parte if not prefijo else \
                prefijo + "/" + parte
            dirs.add(prefijo)
    for d in sorted(dirs):
        lineas.append(f"!{d}/")
    for ruta in sorted(lista_propios):
        lineas.append(f"!{ruta}")
    # Generados en CI (r90): al final, tras los !propio, para
    # que engine/gen y engine/manifests des-ignorados como
    # padres no los vuelvan tracked.
    lineas += [
        "ios/project.yml",
        "ios/PeanutsIOS/LICENSE",
        "ios/PeanutsIOS/LICENSE-MIT-nxnative",
        "ios/PeanutsIOS/Assets.xcassets/AppIcon.appiconset/"
        "AppIcon-1024.png",
        "engine/gen/host_msl_gen.h",
        "engine/manifests/fuentes-motor.txt",
    ]
    # Reconstruido desde parche en CI (r95): tracked entero
    # sería reintroducir los 3,46 MB que el recorte quita.
    lineas += sorted(PARCHES)
    return "\n".join(lineas) + "\n"


def _main(check=False, solo_marcas=False):
    os.chdir(RAIZ)
    # --solo-marcas (r102): ni recuperación ni limpieza de
    # staging; el checkout de CI no se toca, solo se valida.
    viejos = [] if (check or solo_marcas) else [
        n for n in os.listdir(RAIZ)
        if n.startswith(".ci-repo.old-")]
    if not os.path.lexists(DESTINO) and viejos:
        viejos.sort(key=lambda n: (os.path.getmtime(
            os.path.join(RAIZ, n)), n))  # r270 cierre: desempate por nombre restaurado (r248)
        os.replace(os.path.join(RAIZ, viejos.pop()), DESTINO)
        _fd_rec = os.open(RAIZ, os.O_RDONLY)
        try:
            os.fsync(_fd_rec)
        finally:
            os.close(_fd_rec)
        print("ci-repo/ recuperado de un intercambio "
              "cancelado")
    # Staging obsoleto (r87): con el cerrojo retenido, todo
    # .ci-repo.tmp-* presente es de un preparar muerto (17 MB
    # cada uno); --check no lo limpiaba y se acumulaban. El
    # .old-* solo se toca sin --check (recuperación de arriba).
    for nombre in ([] if solo_marcas else os.listdir(RAIZ)):
        if nombre.startswith((".ci-repo.tmp-",
                               ".peanuts-secretos-cache.tmp-")) \
                or (not check and (
                    nombre.startswith(".ci-repo.old-")
                    or nombre == "ci-repo.tmp")):
            ruta = os.path.join(RAIZ, nombre)
            if os.path.isdir(ruta) \
                    and not os.path.islink(ruta):
                _rmtree_o_aviso(ruta, "el staging obsoleto")
            elif os.path.lexists(ruta):
                os.unlink(ruta)
    en_github = []
    for dp, dn, fn in os.walk(
            ".github", onerror=_walk_error_preparar):
        en_github += [os.path.join(dp, n) for n in dn + fn]
    if sorted(en_github) != [".github/workflows",
                              ".github/workflows/ios.yml"]:
        print(f"ERROR: .github/ no es solo workflows/ios.yml: "
              f"{sorted(en_github)}")
        return 1
    for base in ("ios", "tools", "audit", ".github"):
        for dp, dn, fn in os.walk(
                base, onerror=_walk_error_preparar):
            for nombre in dn + fn:
                if nombre.casefold() in (".git", ".gitattributes",
                              ".gitmodules"):
                    print(f"ERROR: {nombre} dentro de la subida: "
                          f"{os.path.join(dp, nombre)}")
                    return 1
    for base in ("ios", "tools", "audit"):
        for dp, dn, fn in os.walk(
                base, onerror=_walk_error_preparar):
            for nombre in dn + fn:
                if nombre.startswith(".") \
                        and nombre != ".DS_Store":
                    print(f"ERROR: dotfile dentro de la subida: "
                          f"{os.path.join(dp, nombre)}")
                    return 1
                # Parcial huerfano (r94): un generador muerto
                # (kill/corte) deja catalogo.json.parcial-*.tmp
                # en ios/PeanutsIOS, que no es dotfile y la
                # recogida de abajo lo copiaba a ci-repo como
                # archivo extra de ~350 KB. Con el cerrojo
                # retenido ningun generador vivo lo tiene
                # abierto: se para y se nombra, no se sube ni
                # se borra a ciegas. pack/build/Payload quedan
                # fuera: son artefactos excluidos de la subida.
                if base in ("ios", "tools") \
                        and (".parcial-" in nombre
                             or nombre.endswith(".parcial")) \
                        and not dp.startswith(
                            ("ios/PeanutsIOS/pack", "ios/build",
                             "ios/Payload")):
                    print(f"ERROR: parcial huerfano de un "
                          f"generador dentro de la subida: "
                          f"{os.path.join(dp, nombre)} "
                          f"(borralo y regenera)")
                    return 1
    for _ruta_wf in (".github/workflows/ios.yml",
                     "tools/guardia_ci.sh",
                     "tools/verificar_ipa.py"):
        if os.path.islink(_ruta_wf) or \
                not os.path.isfile(_ruta_wf):
            print(f"ERROR: {_ruta_wf} no es un archivo "
                  "regular (carpeta/FIFO/enlace)")
            return 1
    # newline="" (r96): con traducción universal un workflow/
    # guardia CRLF pasaba aquí (marcas y hash de la guardia
    # sobre el texto LF) pero CI hashea los bytes crudos de la
    # guardia y bash la carga con \r: falso verde local y
    # caída en el primer paso. Se lee tal cual viaja.
    # r119-1: sin tope y el workflow sin red: uno enorme
    # se cargaba entero y uno no UTF-8 era traceback.
    wf = _leer_texto_acotado(
        ".github/workflows/ios.yml", 4 << 20, newline="")
    if wf is None:
        print("ERROR: .github/workflows/ios.yml ilegible, "
              "no UTF-8 o de mas de 4 MiB")
        return 1
    guardia = _leer_texto_acotado(
        "tools/guardia_ci.sh", 4 << 20, newline="") or ""
    # verificar_ipa.py lleva el heredoc que vivía en el paso
    # Empaquetar IPA: el run: con expresiones pasaba de
    # 21000 caracteres (límite de expresión de GitHub
    # Actions) y el workflow ni arrancaba. Sus marcadores
    # cuentan igual que cuando vivían en el workflow.
    verificar_ipa = _leer_texto_acotado(
        "tools/verificar_ipa.py", 4 << 20, newline="") or ""
    texto_marcas = wf + "\n" + guardia + "\n" + verificar_ipa
    problemas_wf = []
    lineas_wf = wf.splitlines()
    if re.search(r"(?m)^\s*[\"']?(pull_request(_target)?|"
                 r"workflow_run)[\"']?\s*:", wf):
        problemas_wf.append("disparador pull_request/"
                            "workflow_run en el workflow")
    if re.search(r"secrets\s*(\.|\[|:)", wf):
        problemas_wf.append("secrets en el workflow (ningún "
                            "job necesita secretos)")
    if not re.search(r"(?m)^permissions:\n  contents: read$",
                     wf):
        problemas_wf.append("permissions no es contents: read")
    acciones_conocidas = {"actions/checkout",
                          "actions/cache/restore",
                          "actions/cache/save",
                          "actions/download-artifact",
                          "actions/upload-artifact",
                          "actions/setup-dotnet"}
    n_checkout = n_persist = 0
    paso = None  # [línea, nombre, tiene timeout]
    pasos = []
    claves_paso = set()
    claves_with = set()
    paso_dup = None
    claves_raiz, claves_nivel2, claves_nivel4 = [], [], []
    claves_nivel6, lineas_nivel12 = [], []
    n_runs_on = n_timeout_job = 0
    en_run = False
    for linea in lineas_wf:
        # Bloque run: su contenido va a 10+ espacios y no es
        if en_run and (not linea.strip()
                       or linea.startswith(" " * 10)):
            continue
        en_run = False
        sangria = len(linea) - len(linea.lstrip(" "))
        if linea.startswith("\t") or (
                sangria < 10 and re.match(
                    r"\s*-?\s*[\"'][A-Za-z][\w-]*[\"']\s*:",
                    linea)) or (
                sangria == 10 and re.match(
                    r" {10}[\"'][A-Za-z][\w-]*[\"']\s*:",
                    linea)) or (
                sangria in (0, 2, 4, 8) and re.match(
                    r" {0,8}[A-Za-z][\w-]*\s+:", linea)):
            problemas_wf.append(
                "clave YAML entrecomillada/no canónica fuera "
                f"de la forma cerrada: {linea.strip()}")
        pelada = linea.strip()
        if pelada and not pelada.startswith("#"):
            if linea.startswith(("%", "---", "...")):
                problemas_wf.append(
                    "documento/directiva YAML fuera de la "
                    f"forma cerrada: {pelada}")
            elif "\t" in linea:
                problemas_wf.append(
                    "tabulador en línea estructural YAML: "
                    f"{pelada}")
            elif sangria not in (0, 2, 4, 6, 8, 10, 12):
                problemas_wf.append(
                    "sangría estructural fuera de "
                    f"0/2/4/6/8/10/12: {pelada}")
            elif sangria == 12:
                lineas_nivel12.append(pelada)
            elif sangria == 6 and linea.startswith("      - "):
                pass  # paso; su forma exacta se afirma abajo
            else:
                m_clave = re.match(
                    r" *([A-Za-z_][\w-]*):(.*)$", linea)
                if not m_clave:
                    problemas_wf.append(
                        "línea estructural sin clave canónica "
                        f"en su sangría: {pelada}")
                else:
                    clave27, valor27 = m_clave.groups()
                    if sangria == 6:
                        claves_nivel6.append(clave27)
                    if (sangria, clave27) in (
                            (0, "on"), (0, "permissions"),
                            (0, "env"), (0, "concurrency"),
                            (0, "jobs"),
                            (2, "workflow_dispatch"),
                            (2, "push"), (2, "build"),
                            (2, "dmsh-xlate-ios"),
                            (4, "steps"), (4, "env"),
                            (8, "with"), (8, "env")) and \
                            valor27.strip() and not \
                            valor27.strip().startswith("#"):
                        problemas_wf.append(
                            "contenedor YAML con valor en " "flujo/alias/etiqueta fuera de la "
                            f"forma cerrada: {pelada}")
                    if sangria == 0 and clave27 == "name" \
                            and linea != \
                            "name: Peanuts Native iOS":
                        problemas_wf.append(
                            "name raíz fuera del exacto: "
                            f"{pelada}")
        if re.match(r" {6}-", linea) and not re.match(
                r" {6}- (?:name: .+|uses: \S+)", linea):
            problemas_wf.append(
                "paso fuera de la forma exacta "
                f"(- name:/- uses:): {linea.strip()}")
        if linea == "        run: |":
            en_run = True
        m_raiz = re.match(r"([A-Za-z_][\w-]*):", linea)
        if m_raiz:
            claves_raiz.append(m_raiz.group(1))
        m_n2 = re.match(r"  ([A-Za-z_][\w-]*):", linea)
        if m_n2:
            claves_nivel2.append(m_n2.group(1))
        m_n4 = re.match(r"    ([A-Za-z_][\w-]*):", linea)
        if m_n4:
            claves_nivel4.append(m_n4.group(1))
        if re.match(r"\s*runs-on\s*:", linea):
            n_runs_on += 1
            if not re.match(r"    runs-on: macos-26"
                            r"(?:\s+#.*)?$", linea):
                problemas_wf.append(
                    "runs-on fuera de macos-26 exacto: "
                    f"{linea.strip()}")
        if re.match(r"    timeout-minutes\s*:", linea):
            n_timeout_job += 1
            if linea != "    timeout-minutes: 180":
                problemas_wf.append(
                    "timeout de job != 180 exacto: "
                    f"{linea.strip()}")
        m_t8 = re.match(r"        timeout-minutes: (\d+)$",
                        linea)
        if m_t8 and not 1 <= int(m_t8.group(1)) <= 60:
            problemas_wf.append(
                "timeout de paso fuera de 1..60: "
                f"{linea.strip()}")
        m_inicio = re.match(
            r" {6}- (?:name: (.+)|uses: (\S+))", linea)
        if m_inicio:
            paso_dup = m_inicio.group(1) or m_inicio.group(2)
            claves_paso = {"name" if m_inicio.group(1)
                           else "uses"}
            claves_with = set()
        m_k8 = re.match(r"        ([A-Za-z_][\w-]*):(.*)$",
                        linea)
        if m_k8 and paso_dup is not None:
            if m_k8.group(1) in claves_paso:
                problemas_wf.append(
                    "clave de paso duplicada en el mismo paso "
                    f"({m_k8.group(1)} en {paso_dup}): "
                    f"{linea.strip()}")
            claves_paso.add(m_k8.group(1))
        if m_k8:
            if m_k8.group(1) not in (
                    "name", "uses", "timeout-minutes", "with",
                    "run", "env", "working-directory", "if",
                    "id", "continue-on-error"):
                problemas_wf.append(
                    "clave de paso fuera del conjunto cerrado "
                    f"(continue-on-error/shell/...): "
                    f"{linea.strip()}")
            elif m_k8.group(1) == "run" and \
                    m_k8.group(2).strip() != "|":
                problemas_wf.append(
                    "run fuera del bloque literal exacto "
                    f"(run: |): {linea.strip()}")
            elif m_k8.group(1) == "if" and \
                    m_k8.group(2).strip() not in (
                        "always()", "success()",
                        # Diagnóstico en fallo pero no tras
                        "${{ !cancelled() }}",
                        # Rellenar/guardar la caché solo en miss
                        "steps.cache-rustup.outputs." "cache-hit != 'true'",
                        # Identidad del restaurado solo en hit
                        # (r103: en miss Rellenar instala y
                        # afirma la versión antes de Guardar)
                        "steps.cache-rustup.outputs." "cache-hit == 'true'",
                        # Subida de log solo con expurgado
                        "${{ always() && " "steps.expurgar-log.outcome == "
                        "'success' }}"):
                problemas_wf.append(
                    "if de paso fuera de always()/success()/" "!cancelled()/cache-hit/expurgar-log "
                    f"(un if: false salta la verificación): "
                    f"{linea.strip()}")
            elif m_k8.group(1) == "id" and \
                    m_k8.group(2).strip() not in (
                        "cache-rustup", "expurgar-log"):
                problemas_wf.append(
                    "id de paso fuera de los admitidos "
                    f"(cache-rustup/expurgar-log): "
                    f"{linea.strip()}")
        m_k10 = re.match(r"          ([A-Za-z_][\w-]*):",
                         linea)
        if m_k10 and paso_dup is not None and \
                m_k10.group(1) not in ("else", "try"):
            if m_k10.group(1) in claves_with:
                problemas_wf.append(
                    "input/env duplicado en el mismo paso "
                    f"({m_k10.group(1)} en {paso_dup}): "
                    f"{linea.strip()}")
            claves_with.add(m_k10.group(1))
        if m_k10 and m_k10.group(1) not in (
                # else/try son de los heredocs Python
                "else", "try",
                "persist-credentials", "path", "key", "name",
                "if-no-files-found", "retention-days",
                "overwrite", "compression-level", "repository",
                "ref", "sparse-checkout", "dotnet-version",
                "IPHONEOS_DEPLOYMENT_TARGET",
                "HOMEBREW_NO_AUTO_UPDATE",
                "HOMEBREW_NO_ANALYTICS",
                "DOTNET_CLI_TELEMETRY_OPTOUT", "DOTNET_NOLOGO",
                "DOTNET_SKIP_FIRST_TIME_EXPERIENCE",
                "BASH_ENV", "SHELLOPTS", "BASHOPTS",
                "LANG", "LC_ALL", "SHELL", "TZ", "LANGUAGE",
                "NODE_OPTIONS",
                "NODE_TLS_REJECT_UNAUTHORIZED",
                "NODE_EXTRA_CA_CERTS", "NODE_PATH",
                "OPENSSL_CONF",
                "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH",
                "DYLD_FRAMEWORK_PATH",
                "PEANUTS_SHA", "NXNATIVE_SHA"):
            problemas_wf.append(
                "input/env de paso fuera del conjunto cerrado "
                f"(restore-keys/pattern/token/...): "
                f"{linea.strip()}")
        # uses: a cualquier indentación o en flujo: solo vale
        if re.search(r"(?:^|\{)\s*[\"']?uses[\"']?\s*:",
                     linea) and not re.match(
                r"(?: {6}- | {8})uses: ", linea):
            problemas_wf.append(
                "uses fuera de la forma de paso exacta: "
                f"{linea.strip()}")
        if re.match(r" {0,6}- \{", linea):
            problemas_wf.append(
                f"paso/job en flujo no admitido: "
                f"{linea.strip()}")
        if re.match(r" {0,8}[^\s#].*<<\s*:", linea) or \
                re.match(r" {0,8}[\w-]+:\s*&", linea):
            problemas_wf.append(
                "ancla/merge YAML no admitido: "
                f"{linea.strip()}")
    if claves_raiz != ["name", "on", "permissions", "env",
                       "concurrency", "jobs"]:
        problemas_wf.append(
            f"claves raíz del workflow {claves_raiz} != "
            "conjunto cerrado (¿defaults/segundo on?)")
    if claves_nivel2 != ["workflow_dispatch", "push",
                         "contents", "PEANUTS_SHA",
                         "NXNATIVE_SHA", "group",
                         "cancel-in-progress", "build",
                         "dmsh-xlate-ios"]:
        problemas_wf.append(
            f"claves de nivel 2 {claves_nivel2} != conjunto "
            "cerrado (¿disparador/job/env nuevo?)")
    if claves_nivel4 != ["paths", "needs", "runs-on",
                         "timeout-minutes", "steps", "runs-on",
                         "timeout-minutes", "env", "steps"]:
        problemas_wf.append(
            f"claves de job {claves_nivel4} != conjunto "
            "cerrado (¿environment/container/strategy?)")
    if claves_nivel6 != ["IPHONEOS_DEPLOYMENT_TARGET",
                         "DOTNET_CLI_TELEMETRY_OPTOUT",
                         "DOTNET_NOLOGO",
                         "DOTNET_SKIP_FIRST_TIME_EXPERIENCE"]:
        problemas_wf.append(
            f"claves de nivel 6 {claves_nivel6} != env del "
            "job dmsh exacto (¿env de job nuevo a 6 " "espacios sin conjunto cerrado?)")
    if lineas_nivel12 != [
            "ios/PeanutsNative-iOS.ipa",
            "ios/PeanutsNative-iOS.ipa.sha256",
            "packer/dmsh_xlate",
            "packer/dmsh_xlate_android",
            "third_party/ryujinx",
            "${{ runner.temp }}/dmsh-static/dmsh_xlate.a",
            "${{ runner.temp }}/libdmsh_runtime_support.a",
            "${{ runner.temp }}/bootstrapper.o",
            "${{ runner.temp }}/dmsh-shared/dmsh_xlate.dylib",
            "${{ runner.temp }}/tree.sha"]:
        problemas_wf.append(
            f"líneas a 12 espacios {lineas_nivel12} != "
            "ítems path/sparse exactos (¿mapa anidado o "
            "continuación de escalar fuera de la forma?)")
    if n_runs_on != 2 or n_timeout_job != 2:
        problemas_wf.append(
            f"{n_runs_on} runs-on y {n_timeout_job} timeouts "
            "de job (esperados 2 y 2)")
    for sha_env in ("PEANUTS_SHA", "NXNATIVE_SHA"):
        if not re.search(rf"(?m)^  {sha_env}: [0-9a-f]{{40}}$",
                         wf):
            problemas_wf.append(
                f"env {sha_env} no es un SHA de 40 hex exacto")
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from ci_reunir_motor import REPOS
    for sha_env, repo in (("PEANUTS_SHA", "peanuts-native"),
                          ("NXNATIVE_SHA", "nxnative")):
        m_sha = re.search(rf"(?m)^  {sha_env}: ([0-9a-f]{{40}})$",
                          wf)
        if m_sha and m_sha.group(1) != REPOS[repo]["commit"]:
            problemas_wf.append(
                f"env {sha_env} {m_sha.group(1)} != commit de "
                f"{repo} en ci_reunir_motor.py "
                f"{REPOS[repo]['commit']} (mezcla de "
                "revisiones: regenera el manifiesto o revierte " "el SHA)")
    for linea in lineas_wf:
        if re.match(r"\s*permissions\s*:", linea) \
                and linea != "permissions:":
            problemas_wf.append(
                f"permissions fuera de la forma exacta: "
                f"{linea.strip()}")
        if re.search(r":\s*(\{[^}]*\bwrite\b|write\b|"
                     r"write-all\b)", linea) \
                or "write-all" in linea:
            problemas_wf.append(
                f"permiso write en el workflow: {linea.strip()}")
        if re.match(r" {4}uses\s*:", linea):
            problemas_wf.append(
                "job reutilizable (uses a nivel de job) no "
                f"admitido: {linea.strip()}")
        m = re.match(r"(?: {6}- | {8})uses\s*:\s*(\S+)"
                     r"(?:\s+#.*)?$", linea)
        if re.match(r"(?: {6}- | {8})uses\s*:", linea):
            if not m or not re.fullmatch(
                    r"[\w.-]+/[\w./-]+@[0-9a-f]{40}",
                    m.group(1)):
                problemas_wf.append(
                    f"action sin SHA fijado: {linea.strip()}")
            elif m.group(1).rsplit("@", 1)[0] \
                    not in acciones_conocidas:
                problemas_wf.append(
                    f"action fuera del conjunto conocido: "
                    f"{m.group(1)}")
            elif m.group(1).startswith("actions/checkout@"):
                n_checkout += 1
        if re.match(r"\s*persist-credentials\s*:", linea):
            if linea == "          persist-credentials: false":
                n_persist += 1
            else:
                problemas_wf.append(
                    "persist-credentials fuera de la forma "
                    f"exacta: {linea.strip()}")
        if re.match(r" {10}(token|github-token|ssh-key|"
                    r"ssh-known-hosts|submodules|lfs|"
                    r"source-url|run-id|owner|config-file)\s*:",
                    linea):
            problemas_wf.append(
                f"input de action no admitido: {linea.strip()}")
        if re.match(r" {10}repository\s*:", linea) and \
                linea != ("          repository: "
                          "igawa6/peanuts-native"):
            problemas_wf.append(
                f"checkout de otro repo: {linea.strip()}")
        if re.match(r" {10}ref\s*:", linea) and linea != \
                "          ref: ${{ env.PEANUTS_SHA }}":
            problemas_wf.append(
                f"checkout con ref no fijado: {linea.strip()}")
        if re.match(r"\s*(with|env|inputs)\s*:\s*\{", linea) \
                or re.match(r" {4}inputs\s*:", linea):
            problemas_wf.append(
                "with/env/inputs en flujo o inputs de "
                f"workflow_dispatch no admitidos: "
                f"{linea.strip()}")
        if re.match(r"\s*(LD_PRELOAD|DYLD_INSERT_LIBRARIES|"
                    r"DYLD_LIBRARY_PATH|PYTHONPATH|PYTHONHOME|"
                    r"NODE_OPTIONS|GIT_SSH_COMMAND|"
                    r"GIT_ASKPASS|SSH_AUTH_SOCK|"
                    r"ACTIONS_ALLOW_UNSECURE_COMMANDS)\s*:",
                    linea) and linea.strip() not in (
                'NODE_OPTIONS: ""',
                'DYLD_INSERT_LIBRARIES: ""',
                'DYLD_LIBRARY_PATH: ""'):
            problemas_wf.append(
                f"env que secuestra herramientas: "
                f"{linea.strip()}")
        m_paso = re.match(r" {6}- (?:name: (.+)|uses: (\S+))",
                          linea)
        if m_paso:
            paso = [m_paso.group(1) or m_paso.group(2), False,
                    None]
            pasos.append(paso)
        elif paso is not None and re.match(
                r" {8}timeout-minutes: \d+$", linea):
            paso[1] = True
        elif paso is not None and re.match(
                r" {8}continue-on-error:", linea):
            paso[2] = linea.strip()
    for nombre_paso, con_timeout, _coe in pasos:
        if not con_timeout:
            problemas_wf.append(
                f"paso sin timeout-minutes: {nombre_paso}")
    if n_persist != n_checkout:
        problemas_wf.append(
            f"{n_checkout} checkout con {n_persist} "
            "persist-credentials: false exactos (token en "
            ".git/config mientras corre código upstream)")
    for marca in ("::set-env", "::add-path", "/.ssh",
                  ".aws/credentials"):
        if marca in wf:
            problemas_wf.append(
                f"{marca} en el workflow no admitido")
    # El disparador push tiene que ver los archivos que las
    m_paths = re.search(r"(?m)^    paths: \[(.*)\]$", wf)
    for patron in (".[gG][iI][tT][hH][uU][bB]/**", "*.[pP][rR][oO][pP][sS]", "*.[rR][sS][pP]", "*.[jJ][sS][oO][nN]", "*.[zZ][iI][gG]"):
        if not m_paths or patron not in m_paths.group(1):
            problemas_wf.append(
                f"paths del push sin {patron} (un archivo "
                "prohibido aterrizaría sin CI que lo nombre)")
    if re.search(r"(?m)^\s*set\s+(-\w*x\b|-o\s+xtrace\b)",
                 wf):
        problemas_wf.append(
            "set -x/xtrace en el workflow (traza valores del " "entorno y rutas al log)")
    if "actions/cache@" in wf:
        problemas_wf.append(
            "actions/cache plana (guarda en el post del job, "
            "tras código de kits/packer: caché envenenable)")
    if wf.count("actions/cache/restore@") != 1 or \
            wf.count("actions/cache/save@") != 1:
        problemas_wf.append(
            "caché rustup sin exactamente un restore y un " "save explícitos")
    claves_cache = re.findall(r"(?m)^          key: (.+)$", wf)
    _clave_cache = ("cargo-v3-${{ runner.os }}-"
                    "${{ runner.arch }}-${{ hashFiles("
                    "'engine/kits/rust-toolchain.toml') }}")
    if claves_cache != [_clave_cache, _clave_cache]:
        problemas_wf.append(
            f"claves de caché restore/save {claves_cache} != "
            "cargo-v3- exacta e idéntica con hash solo de "
            "rust-toolchain.toml (la caché guarda solo "
            "~/.rustup/toolchains: Cargo.lock no cambia el "
            "toolchain y solo invalidaba, r104-5)")
    if wf.count("          path: ~/.rustup/toolchains") != 2:
        problemas_wf.append(
            "ruta de caché != ~/.rustup/toolchains exacta en " "restore y save")
    for linea in lineas_wf:
        if linea.strip() in ("~/.cargo/registry",
                             "~/.cargo/git") or \
                re.match(r" {10}path: ~/\.cargo/", linea):
            problemas_wf.append(
                "caché de ~/.cargo (kits es offline/vendor: "
                f"no se usa y solo infla la caché): "
                f"{linea.strip()}")
    retenciones = re.findall(r"(?m)^          retention-days: "
                             r"(\d+)$", wf)
    if retenciones != ["30", "30", "30", "7"]:
        problemas_wf.append(
            f"retention-days {retenciones} != [30, 30, 30, 7] "
            "(IPA/linkmap/build.log 30; dmsh 7 por cola macOS)")
    if wf.count("http.lowSpeedLimit") != 2:
        problemas_wf.append(
            "fetch upstream sin lowSpeedLimit en los dos " "clones (conexión muerta quema el paso)")
    if "HOMEBREW_NO_AUTO_UPDATE" not in wf:
        problemas_wf.append(
            "brew sin HOMEBREW_NO_AUTO_UPDATE (brew update " "en el primer paso)")
    if wf.count("  group: ${{ github.workflow }}-"
                "${{ github.ref }}-"
                "${{ github.event_name }}  #") != 1 or \
            wf.count("  cancel-in-progress: "
                     "${{ github.event_name == 'push' }}  #") != 1:
        problemas_wf.append(
            "concurrency no es grupo workflow-ref-evento con "
            "cancel-in-progress solo en push exactos (con "
            "grupo único un push cancelaba el dispatch en "
            "curso, r105; sin grupo, runs del mismo ref en "
            "paralelo)")
    overwrites = re.findall(r"(?m)^          overwrite: "
                            r"(\w+)$", wf)
    if overwrites != ["true"] * 4:
        problemas_wf.append(
            f"overwrite {overwrites} != true x4 (el re-run "
            "cae al subir sobre el artefacto del intento " "anterior)")
    nombres_artefacto = re.findall(r"(?m)^          name: "
                                   r"(.+)$", wf)
    intento = ("${{ github.run_number }}."
               "${{ github.run_attempt }}")
    if nombres_artefacto != [
            "dmsh-xlate-ios",
            f"PeanutsNative-iOS-{intento}",
            f"linkmap-{intento}",
            f"build-log-{intento}",
            "dmsh-xlate-ios"]:
        problemas_wf.append(
            f"nombres de artefacto {nombres_artefacto} != "
            "dmsh fijo + IPA/linkmap/build-log con "
            "run_number.run_attempt (artefacto del intento " "anterior indistinguible)")
    ifs = re.findall(r"(?m)^        if: (.+)$", wf)
    if sorted(ifs) != sorted(
            ["always()", "always()", "success()"]
            + ["${{ !cancelled() }}"] * 2
            + ["${{ always() && "
               "steps.expurgar-log.outcome == 'success' }}"] * 2
            + ["steps.cache-rustup.outputs.cache-hit "
               "!= 'true'"] * 2
            + ["steps.cache-rustup.outputs.cache-hit "
               "== 'true'"]):
        problemas_wf.append(
            f"if de paso {ifs} != always x2 (resumen/expurgar) "
            "+ success x1 (IPA) + !cancelled x2 " "(verificación) + expurgar-log x2 "
            "(subida de log) + cache-hit != x2 "
            "(rellenar/guardar) + == x1 (identidad)")
    con_coe = [(n, c) for n, _t, c in pasos if c]
    if sorted(n for n, _c in con_coe) != sorted([
            "Restaurar caché de rustup (solo toolchain)",
            "Guardar caché de rustup (antes de ejecutar "
            "kits)"]) or any(
            c != "continue-on-error: true"
            for _n, c in con_coe):
        problemas_wf.append(
            f"continue-on-error en {con_coe} != solo "
            "restore/save de caché a true (fuera de ahí " "convierte un fallo en verde)")
    for linea in lineas_wf:
        if re.search(r"grep\b.*build\.log.*\|.*tee -a "
                     r"(\.\./)?build\.log", linea):
            problemas_wf.append(
                "grep sobre build.log con tee -a al mismo "
                f"archivo (se realimenta): {linea.strip()}")
    nombres_pasos = [n for n, _t, _c in pasos]
    if nombres_pasos != [
            "actions/checkout@" "3d3c42e5aac5ba805825da76410c181273ba90b1",
            "Herramientas y versiones (primero, fallo barato)",
            "Clonar upstream fijado (Peanuts v0.2.3-1 + " "nxnative)",
            "Generar catálogo y fuente desde el upstream " "fijado",
            "Reunir motor según manifiesto (hashes exactos)",
            "Pruebas locales del port (tools/tests)",
            "Comprobar piezas del motor",
            "Comprobar schema_stamp.h",
            "Comprobar proyecto generado al día",
            "Generar host_msl_gen.h con Metal toolchain",
            "Comprobar kits .pnk",
            "Restaurar caché de rustup (solo toolchain)",
            "Identidad del toolchain restaurado (r103)",
            "Rellenar caché de rustup (antes de ejecutar kits)",
            "Guardar caché de rustup (antes de ejecutar kits)",
            "Tests Rust de kits (host)",
            "Compilar libpeanuts_kits.a (iPhone)",
            "Traductor NativeAOT (artefacto del job " "dmsh-xlate-ios)",
            "Preparar packer (CPython 3.14, capstone5, lz4, " "zbic, tools.zip)",
            "Generar proyecto",
            "Compilar motor+app (sin firmar, para " "LiveContainer)",
            "Meter Python en el .app (stdlib + capstone/lz4)",
            "Firmar ad-hoc el ejecutable con entitlements",
            "Verificar Mach-O (plataforma, arquitectura, " "dependencias)",
            "Verificar Info.plist (BGTask del feed + Archivos)",
            "Empaquetar IPA",
            "Subir IPA (solo si todo verificó)",
            "Acotar y expurgar build.log/linkmap antes de subir",
            "Subir mapa de enlace (siempre que exista)",
            "Subir build.log (siempre)",
            "Checkout del port",
            "Checkout limpio (sin artefactos preexistentes)",
            "Checkout fijado del original (solo fuentes del " "traductor)",
            "Comprobar rutas que el csproj y el digest asumen",
            ".NET 10 SDK",
            "Versión de .NET (queda en el log)",
            "Workload NativeAOT (mobile-librarybuilder)",
            "Digest del árbol de fuentes (--tree-sha)",
            "Publicar NativeAOT ios-arm64 estático (forma de " "la app)",
            "Publicar NativeAOT ios-arm64 compartido (prueba y " "plan B1)",
            "Comprobar export y Mach-O (arm64, iOS 26.0, sin " "JIT)",
            "Soporte del runtime + bootstrapper + sonda de " "enlace",
            "Humo AOT en macOS del mismo código (ejecuta, no " "es iOS)",
            "Comprobar artefacto del traductor completo",
            "Artefacto del traductor (lo consume build)",
            "Resumen honesto"]:
        problemas_wf.append(
            f"orden de pasos {nombres_pasos} != el afirmado "
            "(reordenar caché/verificación/subida reabre " "envenenamiento o sube sin verificar)")
    valores_with = []
    i_wf = 0
    while i_wf < len(lineas_wf):
        m_w = re.match(
            r"          (path|sparse-checkout|dotnet-version|"
            r"compression-level|if-no-files-found): ?(.*)$",
            lineas_wf[i_wf])
        if m_w:
            valores_with.append(lineas_wf[i_wf].strip())
            if m_w.group(2) == "|":
                i_wf += 1
                while i_wf < len(lineas_wf) and re.match(
                        r"            \S", lineas_wf[i_wf]):
                    valores_with.append(
                        "  " + lineas_wf[i_wf].strip())
                    i_wf += 1
                continue
        i_wf += 1
    if valores_with != [
            "path: ~/.rustup/toolchains",
            "path: ~/.rustup/toolchains",
            "path: engine/packer-stage/dmsh",
            "path: |",
            "  ios/PeanutsNative-iOS.ipa",
            "  ios/PeanutsNative-iOS.ipa.sha256",
            "if-no-files-found: error",
            "compression-level: 0",
            "path: linkmap.txt",
            "if-no-files-found: ignore",
            "path: build.log",
            "if-no-files-found: error  # r103: sin log = "
            "fallo visible",
            "path: upstream/peanuts-native",
            "sparse-checkout: |",
            "  packer/dmsh_xlate",
            "  packer/dmsh_xlate_android",
            "  third_party/ryujinx",
            'dotnet-version: "10.0.405"  # SDK exacto '
            "(10.0.16, 2026-12-08); 10.0.x flotaba",
            "path: |",
            "  ${{ runner.temp }}/dmsh-static/dmsh_xlate.a",
            "  ${{ runner.temp }}/libdmsh_runtime_support.a",
            "  ${{ runner.temp }}/bootstrapper.o",
            "  ${{ runner.temp }}/dmsh-shared/" "dmsh_xlate.dylib",
            "  ${{ runner.temp }}/tree.sha",
            "if-no-files-found: error"]:
        problemas_wf.append(
            f"valores path/sparse/dotnet {valores_with} != "
            "los afirmados (un path ensanchado filtra al "
            "artefacto; un sparse ancho trae upstream sin " "puerta)")
    valores_env = [l.strip() for l in lineas_wf if re.match(
        r" {6,10}(HOMEBREW_NO_AUTO_UPDATE|"
        r"HOMEBREW_NO_ANALYTICS|IPHONEOS_DEPLOYMENT_TARGET|"
        r"DOTNET_CLI_TELEMETRY_OPTOUT|DOTNET_NOLOGO|"
        r"DOTNET_SKIP_FIRST_TIME_EXPERIENCE):", l)]
    if valores_env != [
            'HOMEBREW_NO_AUTO_UPDATE: "1"',
            'HOMEBREW_NO_ANALYTICS: "1"',
            'IPHONEOS_DEPLOYMENT_TARGET: "26.0"',
            'IPHONEOS_DEPLOYMENT_TARGET: "26.0"',
            'DOTNET_CLI_TELEMETRY_OPTOUT: "1"',
            'DOTNET_NOLOGO: "1"',
            'DOTNET_SKIP_FIRST_TIME_EXPERIENCE: "1"']:
        problemas_wf.append(
            f"valores env {valores_env} != los afirmados "
            "(brew update/telemetría/deployment flotantes)")
    dirs_trabajo = [l.strip() for l in lineas_wf if re.match(
        r"        working-directory:", l)]
    if dirs_trabajo != (["working-directory: engine/kits"] * 3
                        + ["working-directory: ios"] * 3
                        + ["working-directory: "
                           "engine/traductor"] * 5):
        problemas_wf.append(
            f"working-directory {dirs_trabajo} != los "
            "afirmados (un paso ejecutando en otra carpeta " "lee/escribe otro árbol)")
    # Cada run desactiva el token runtime antes de ejecutar
    n_run = n_unset = 0
    for i_wf, linea in enumerate(lineas_wf):
        if linea == "        run: |":
            n_run += 1
            if i_wf + 3 < len(lineas_wf) and lineas_wf[
                    i_wf + 3] == ("          unset "
                                  "ACTIONS_RUNTIME_TOKEN"):
                n_unset += 1
    if n_run != 35 or n_unset != n_run:
        problemas_wf.append(
            f"{n_unset}/{n_run} bloques run desactivan "
            "ACTIONS_RUNTIME_TOKEN en su tercera línea "
            "(código de terceros con token de artefactos/" "caché del run)")
    if wf.count('rm -rf "$HOME/.rustup/toolchains"') != 5:
        problemas_wf.append(
            "purga de ~/.rustup/toolchains != x5 (antes de "
            "instalar/guardar la caché y al descartar un "
            "restaurado no usable en Identidad: toolchain "
            "plantado o de otra version no se ejecuta)")
    if wf.count('for CFG in "$HOME/.cargo/config.toml"') != 3:
        problemas_wf.append(
            "guardia de config de cargo en HOME != x3 "
            "(rellenar/tests/compilar kits; solo el benigno "
            "[net] git-fetch-with-cli=true de imagen, " "rustc-wrapper sin pasar por el entorno)")
    def _marcas(ronda, tuplas):
        for marca, cuenta, motivo in tuplas:
            if texto_marcas.count(marca) != cuenta:
                problemas_wf.append(
                    f"marcador ronda {ronda} {marca!r} x"
                    f"{texto_marcas.count(marca)} "
                    f"!= x{cuenta} ({motivo})")
    _marcas(20, (
            ("PATH con entrada vacía", 1,
             "entrada vacía de PATH = cwd implícito"),
            ("carpeta vacía/relativa", 1,
             "carpeta relativa de PATH = cwd implícito"),
            ("${!V+x}", 2,
             "variable de secuestro presente pero vacía (r310: pre-chequeo GUARDIA_EXTRA + bucle)"),
            ("${CARGO_HOME+x}", 3,
             "CARGO_HOME solo con su valor por defecto"),
            ("${RUSTUP_HOME+x}", 3,
             "RUSTUP_HOME solo con su valor por defecto"),
            ("valor >> 9 & 0x7FFFFF", 1,
             "name_offset real de chained fixups (u32)"),
            ("revisados < 10", 1,
             "suelo de undefined nm -m revisados")))
    # IPA que LiveContainer puede abrir + suelos anti-vacío
    _marcas(21, (
            ("len(fuentes) < 400", 1,
             "suelo de fuentes del motor en el linkmap"),
            ('N_PY_EMB" -ge 3', 1,
             "suelo de embebidos con Py_* importados"),
            ("sin la copia capstone/lib", 1,
             "copia capstone/lib que carga el paquete Python"),
            ('BARRIDOS" -ge 6', 1,
             "suelo del barrido shell de Mach-O"),
            ("procesados < 6", 1,
             "suelo del resolvedor de dependencias"),
            ("firmados + sin_firmar < 6", 1,
             "suelo de firma/segmentos"),
            ("visto_main != 1", 1,
             "ejecutable principal visto en firma/segmentos"),
            ("len(machos) < 6", 1,
             "suelo de Mach-O en el cruce de undefined"),
            ('"UIFileSharingEnabled": True', 1,
             "tipos exactos del Info.plist, no PlistBuddy"),
            ('p.get("DTPlatformName", "iphoneos")', 1,
             "comodín DT* sin simulador"),
            ("entrada cifrada en la IPA", 1,
             "IPA sin entradas cifradas (ZIPOPT)"),
            ("compress_type not in (0, 8)", 2,  # r123-1: dos sitios en verificar_ipa (IPA y tools.zip)
             "IPA solo store/deflate para LiveContainer"),
            ("PkgInfo != APPL", 2,  # r123-1: dos mensajes en verificar_ipa
             "PkgInfo con tipo APPL, no solo el nombre"),
            ("falta capstone/lib/libcapstone.dylib en la IPA", 1,
             "copia capstone/lib dentro de la IPA"),
            ("isinstance(minos_fw, str)", 1,
             "MinimumOSVersion de framework string"),
            ("isinstance(ident, str)", 1,
             "CFBundleIdentifier de framework string"),
            ("Python.framework sin Info.plist", 1,
             "Python por nombre en identidad de frameworks")))
    # Pendientes r21 resueltos + assert capstone r21
    _marcas(22, (
            ("módulos binarios stdlib: fuente tarball", 1,
             "suelo de módulos stdlib derivado del tarball"),
            ("suelo = max(20, len(fuente) // 2)", 1,
             "suelo stdlib mitad del tarball, mínimo 20"),
            ("rendición AppIcon en Assets.car: OK", 1,
             "rendición AppIcon por assetutil, no solo nombre"),
            ("max(pixeles) < 180", 1,
             "AppIcon con píxeles de icono en Assets.car"),
            ("firma embebida {ruta}", 1,
             "flags/equipo de embebidos firmados parseados"),
            ('"library-validation"', 1,
             "sin library-validation en embebidos firmados"),
            ("firma adhoc ", 1,
             "adhoc con equipo es contradicción"),
            ("['@executable_path/Frameworks']", 1,
             "LC_RPATH del ejecutable exacto, sin sombra"),
            ("sombra: {candidatas}", 1,
             "sombra @rpath con copias distintas"),
            ("capstone/lib con núcleo cs_* (siguiendo symlink)", 1,
             "capstone/lib concreto siguiendo symlink"),
            ("Frameworks/libcapstone.dylib sin $S", 1,
             "capstone de Frameworks concreto siguiendo symlink")))
    _marcas(23, (
            ("apple-tools/dmsh_chain.h en tools.zip", 1,
             "apple-tools y cabecera de cadena exactos en tools.zip"),
            ("len(apple_fuente) < 20", 1,
             "suelo de piezas Apple derivadas de la fuente"),
            ('rb\'#define DMSH_CHAIN "([0-9a-f]{12})"\'', 1,
             "DMSH_CHAIN de 12 hex en la cabecera de tools.zip"),
            ("(nximport|zbic|cra|rws|dmsh|pnk|pn)_[a-z0-9_]*", 1,
             "prefijos pnk_/pn_ en el cruce ctypes del packer"),
            ("clase ObjC genérica/del anfitrión", 1,
             "sin clases ObjC genéricas/LC* contra LiveContainer"),
            ("categoría ObjC genérica sobre clase del", 1,
             "sin categorías ObjC genéricas sobre el sistema"),
            ("clase ObjC definida en ejecutable y", 1,
             "sin clase ObjC duplicada ejecutable/embebido"),
            ("len(clases) < 10", 1,
             "suelo de clases ObjC definidas en el ejecutable"),
            ("con esa caja exacta en la raíz del .app", 2,
             "caja exacta de recursos y CFBundleExecutable"),
            ("firma ad-hoc sin certificado ni caducidad", 1,
             "Signature=adhoc sin Authority/Timestamp que caduque"),
            ('firma_f == "adhoc" and', 1,
             "contradicción adhoc+Authority en embebidos"),
            ('[ "$N_METAL" -ge 10 ]', 1,
             "suelo de .metal del host"),
            ("pack/ debe contener solo tools.zip y "
             "version.txt no vacíos", 1,
             "pack/ carpeta exacta al preparar el packer " "(subsume el test -s de ronda 23)")))
    # pn_spv_msl_main exportado + renombrado ObjC Pn*
    # r205: 78 pares = 65 raíces + 12 importador + 1 spv (r108: 77)
    # (frentes 07-08: +3 pnk de confianza sobre los 74 de
    # frentes 09-10); exportados = 78 + 10 del packer.
    _marcas(24, (
            ('(r"-Wl,-u,_", 78)', 1,
             "78 raíces -u en project.yml (pn_spv y pnk "
             "confianza incluidos)"),
            ('(r"-Wl,-exported_symbol,_", 88)', 1,
             "88 exportados en project.yml (pn_spv y pnk "
             "confianza incluidos)"),
            ('("-Wl,-u,_", 78)', 1,
             "78 raíces -u en ajustes efectivos de Xcode"),
            ('("-Wl,-exported_symbol,_", 88)', 1,
             "88 exportados en ajustes efectivos de Xcode"),
            ("_pn_spv_msl_main", 2,
             "pn_spv en la lista de la trie y en su assert"),
            ("pn_spv_msl_main no aparece en fuentes", 1,
             "uso pn_spv en fuentes exigido, no huérfano"),
            ("pn_spv_msl_main exportado en la trie", 1,
             "pn_spv exportado en la trie para ctypes"),
            ("clase ObjC sin renombrar a Pn*", 2,
             "sin nombre viejo ObjC en ejecutable ni embebido"),
            ("clase ObjC renombrada Pn* ausente", 1,
             "las 20 Pn* renombradas definidas en el binario"),
            ("clases ObjC renombradas Pn* presentes", 1,
             "cuenta Pn* presentes en el log del primer run")))
    # Guardia env completa, pipefail en los 35 run,
    _marcas(25, (
            ("PYTHON*|HOMEBREW_*", 1,
             "PYTHONOPTIMIZE evapora los assert verificadores"),
            ("CMAKE_*|GIT_*|PYTHON*", 1,
             "GIT_DIR redirige los git de clon/catálogo"),
            ("RUSTUP_*|RUSTC_*|CMAKE_*", 1,
             "RUSTFLAGS pisa la compilación de kits"),
            ("          set -o pipefail", 35,
             "pipefail explícito en los 35 bloques run"),
            ("veraz no hay verde", 3,
             "otool/nm sin returncode no dan verde vacío"),
            ("ent.returncode", 1,
             "codesign --entitlements sin returncode no afirma vacío"),
            ("r_nm.returncode", 1,
             "nm -m de reserva con returncode"),
            ("no rule to process file", 1,
             "Xcode salta el archivo y solo avisa"),
            ("(pnk|nximport|zbic|cra|rws|dmsh_xlate)_", 1,
             "literales de símbolo ctypes con prefijo reservado"),
            ("getattr|hasattr", 1,
             "getattr/hasattr(lib, literal) en el cruce ctypes"),
            ('N_DLSYM_SITIOS" -eq 6', 1,
             "sitios dlsym Swift exactos, helper nuevo revisado"),
            ("nm falló en", 1,
             "nm ObjC con returncode en ejecutable y embebidos"),
            ("protocolo ObjC genérico/del ", 2,
             "protocolos genéricos/LC en ejecutable y embebido"),
            ("clase buscada por nombre ausente", 1,
             "NSClassFromString no devuelve nil en silencio"),
            ("protocolos & protocolos_e", 1,
             "protocolo duplicado ejecutable/embebido")))
    _marcas(26, (
            ("CMAKE_*|GIT_*|PYTHON*", 1,
             "config git por entorno secuestra clon/catálogo"),
            ("LC_*|SSL_*|CURL_*|WGET*", 1,
             "CA por entorno desvía descargas sin SHA"),
            ("unittest discover -s tools/tests", 1,
             "paso de pruebas locales ejecutando tools/tests"),
            ("Ran 26 tests", 3,
             "cuenta exacta de pruebas locales, discover vacío no verde"),
            ("extensión lz4/{modulo} importable con PyInit", 1,
             "lz4 .so/.fwork importable con PyInit en el .app"),
            ("sin binario lz4 en la IPA", 1,
             "marcador lz4 .fwork con identidad en la IPA"),
            ("__DATA_CONST escribible sin SG_READ_ONLY", 2,
             "DATA_CONST solo error sin SG_READ_ONLY, ejecutable y embebidos"),
            ("(maxprot | initprot) & 0x2", 2,
             "DATA_CONST escribible por maxprot o initprot"),
            ("ld-warnings.txt", 3,
             "ld: warning a archivo temporal, sin realimentar build.log"),
            ('PY_VERSION[[:space:]]+\"3\\.14\\.6\"', 1,
             "PY_VERSION anclada a 3.14.6 en patchlevel.h"),
            ("capstone-lz4.txt", 2,
             "find capstone/lz4 a archivo antes de head, sin SIGPIPE"),
            ("pyc.txt", 4,
             "find de bytecode a archivo antes de head en los dos jobs"),
            ("no-regulares.txt", 2,
             "find de no regulares a archivo antes de head"),
            ("comandos Mach-O truncados", 3,
             "parsers Mach-O acotados con error nombrado"),
            ("superblob de firma con slots truncados", 1,
             "superblob de firma acotado por cuenta de slots"),
            ("constante JSON no estricta", 1,
             "JSON de la IPA sin NaN/Infinity que Swift rechaza")))
    _marcas(27, (
            ('[ "$HOME" = "$HOGAR" ]', 1,
             "HOME contra el passwd en las 30 guardias"),
            ("RUBY*|DYLD_*|LD_*|XDG_*", 1, "frameworks por entorno en dyld"),
            ("CMAKE_*|GIT_*|PYTHON*", 1,
             "git redirigido por common-dir/object-dir"),
            ("OPENSSL_*|NODE_*|PERL*|RUBY*", 1,
             "compilador/flags por entorno en cmake/xcode")))
    _paths = [
        "".join(
            f"[{_c.lower()}{_c.upper()}]"
            if _c.isalpha() else _c
            for _c in _p)
        for _p in (
            "ios/** engine/** tools/** .github/** *.props *.targets *.rsp "
            "*.globalconfig *.csproj *.gemspec *.podspec *.fsproj *.vbproj "
            "*.vcxproj rust-toolchain* .cargo/** .gitattributes .gitmodules "
            ".gitignore .config/** *.json *.jsonc *.toml *.yaml *.yml .*.yaml "
            ".*.yml *.cfg *.ini *.py *.txt *.hcl *.swift *file *file.* .*version* "
            "*config .*config *.lock *.rs *.work *.build *.bazel *.gradle *.kts "
            "*.mod *.exs *.xml *.zig *.zon *.sbt *.sc *.sdl *.nix *.lua "
            ".mise.toml .buckroot .justfile .env .flake8 .rspec .swiftformat "
            ".clang-tidy .prototools workspace build buck targets sconstruct "
            "sconscript wscript gradle/wrapper/** .bundle/** .mvn/** .*rc "
            "*.build.* *.solution.* *.ts *.js *.cjs *.mjs *project *.edn *.clj "
            "*.mill *.gn *.conf *.resolved *.rb "
            "*.scm *rc *ignore .*ignore .env.* .*.json .*.toml "
            "browserslist .mailmap .simplecov .yamllint .gitlint "
            ".buildpacks .clang-format .clangd .vscode/** .devcontainer/** "
            ".circleci/** .husky/** .mise/** " ".zed/** .idea/** .settings/** "
            ".*.cfg .*.ini .*.py .*.hcl .*.exs " "*.properties *.sum .classpath .gclient "
            ".browserslist " "*.* .*.* "
            "dune dune-workspace lean-toolchain snakefile doitfile dofile kbuild kconfig pants bazelisk tool-versions .volta .snyk .ghci .changeset/** .moon/** .buildkite/** .githooks/** .storybook/** .gitlab/** .forgejo/** .gitea/** .teamcity/** .azure-pipelines/** .woodpecker/** .drone/** "
            "codeowners .gn .codefresh/** .harness/** .tekton/** .semaphore/** .bitbucket/** .expo/** .eas/** .fastlane/** fastlane/** .cocoapods/** .tuist/** .mint/** .carthage/** .nx/** .turbo/** .asdf/** .nvm/** .fnm/** .sdkman/** .pyenv/** .rbenv/** .nodenv/** .jenv/** "
            ".swiftpm/** .sccache/** .coursier/** .metals/** .bloop/** .ammonite/** .pub-cache/** .dart_tool/** .metro/** .bazel/** .buckd/** .pants.d/** .kotlin/** .scala-build/** .nuget/** .dotnet/** .paket/** .appveyor/** .travis/** .jenkins/** .argo/** .flux/** .platform/** .ddev/** .lando/** .gitpod/** .idx/** .codesandbox/** .stackblitz/** .volta/** .proto/** .rtx/** .phpenv/** .goenv/** .tfenv/** .gradle/** .cursor/** .windsurf/** .continue/** .vercel/** .netlify/** .firebase/** .supabase/** .wrangler/** "
            ".cache/** .local/** .ollama/** .lmstudio/** .comfyui/** .huggingface/** .torch/** .wandb/** .mlflow/** .dvc/** .lerna/** .rush/** "
            ".biome/** .eslint/** .prettier/** .stylelint/** .oxlint/** .vite/** .webpack/** .rollup/** .esbuild/** .babel/** .tailwind/** .postcss/** "
            ".knip/** .lefthook/** .renovate/** .rspack/** .rolldown/** .parcel/** .swc/** .vitest/** .jest/** .trivy/** .grype/** .syft/** "
            ".selenium/** .karma/** .jasmine/** .cucumber/** .protractor/** .testcafe/** .nightwatch/** .wdio/** .kustomize/** .helmfile/** .goreleaser/** .spectral/** "
            ".sinon/** .enzyme/** .tape/** .qunit/** .chromatic/** .percy/** .backstop/** .happo/** .argos/** .codacy/** .qodana/** .veracode/** "
            ".istanbul/** .bugsnag/** .rollbar/** .honeybadger/** .airbrake/** .raygun/** .logrocket/** .fullstory/** .amplitude/** .mixpanel/** .launchdarkly/** .statsig/** "
            ".splitio/** .optimizely/** .growthbook/** .flagsmith/** .configcat/** .unleash/** .flipt/** .devcycle/** .eppo/** .vwo/** .abtasty/** .kameleoon/** "
            ".heapio/** .segmentio/** .rudderstack/** .snowplow/** .matomo/** .piwik/** .clicky/** .chartbeat/** .parsely/** .comscore/** .nielsen/** .quantcast/** "
            ".umami/** .fathom/** .pirsch/** .goatcounter/** .ackee/** .shynet/** .tinylytics/** .webalizer/** .awstats/** .simpleanalytics/** .counterdev/** .countly/** "
            ".hotjar/** .mouseflow/** .luckyorange/** .smartlook/** .inspectlet/** .crazyegg/** .sessioncam/** .quantummetric/** .contentsquare/** .medallia/** .qualtrics/** .survicate/** "
            ".trackjs/** .loggly/** .papertrail/** .splunk/** .scalyr/** .axiom/** .betterstack/** .highlight/** .openreplay/** .mparticle/** .tealium/** .dynamicyield/** "
            ".hubspot/** .marketo/** .pardot/** .eloqua/** .braze/** .iterable/** .customerio/** .onesignal/** .pushwoosh/** .airship/** .clevertap/** .moengage/** "
            ".intercom/** .zendesk/** .freshdesk/** .helpscout/** .chatwoot/** .mailchimp/** .sendgrid/** .mailgun/** .postmark/** .sparkpost/** .klaviyo/** .activecampaign/** "
            ".drift/** .crisp/** .olark/** .smartsupp/** .livechat/** .tawkto/** .gosquared/** .userlike/** .helpshift/** .kayako/** .deskpro/** .groovehq/** "
            ".statuspage/** .pagerduty/** .opsgenie/** .victorops/** .xmatter/** .incidentio/** .rootly/** .firehydrant/** .blameless/** .alertops/** .squadcast/** .ilert/** "
            ".pipedrive/** .closeio/** .freshsales/** .zoho/** .insightly/** .nutshell/** .sugarcrm/** .vtenext/** .odoo/** .erpnext/** .attio/** .capsulecrm/** "
            ".gusto/** .rippling/** .deel/** .hibob/** .personio/** .factorialhr/** .workable/** .greenhouse/** .leverhq/** .ashbyhq/** .smartrecruiters/** .bamboohr/** "
            ".quickbooks/** .xero/** .freshbooks/** .waveapps/** .sageintacct/** .netsuite/** .dynamics365/** .sapconcur/** .expensify/** .ramp/** .brex/** .relay/** "
            ".docusign/** .pandadoc/** .hellosign/** .dropboxsign/** .adobesign/** .signnow/** .eversign/** .rightsignature/** .signaturit/** .yousign/** .scrivle/** .anvilapi/** license* notice"
            ).split()]
    if wf.count('    paths: [' + ", ".join(
            f'"{_p}"' for _p in _paths) + ']') != 1:
        problemas_wf.append(
            "paths del push != lista exacta (una negación "
            "!** al final apaga el disparador con los " "patrones exigidos presentes)")
    if wf.count("    needs: dmsh-xlate-ios") != 1:
        problemas_wf.append(
            "needs de build != dmsh-xlate-ios exacto "
            "(build desacoplado del traductor que consume)")
    expresiones = {}
    for expr in re.findall(r"\$\{\{.*?\}\}", wf, re.S):
        expresiones[expr] = expresiones.get(expr, 0) + 1
    if expresiones != {
            "${{ github.workflow }}": 1,
            "${{ github.ref }}": 1,
            "${{ github.event_name }}": 1,
            "${{ github.event_name == 'push' }}": 1,
            "${{ runner.os }}": 2,
            "${{ runner.arch }}": 2,
            "${{ hashFiles('engine/kits/"
            "rust-toolchain.toml') }}": 2,
            "${{ github.run_number }}": 6,
            "${{ github.run_attempt }}": 6,
            "${{ !cancelled() }}": 2,
            "${{ always() && "
            "steps.expurgar-log.outcome == 'success' }}": 2,
            "${{ env.PEANUTS_SHA }}": 1,
            "${{ runner.temp }}": 5,
            "${{ job.status }}": 1}:
        problemas_wf.append(
            f"expresiones del workflow {expresiones} != "
            "inventario exacto (github.token/secrets/inputs "
            "se interpolan antes del shell y esquivan el " "unset del token runtime)")
    # Límite de expresión de GitHub Actions: un run: que
    # contiene expresiones se evalúa entero como plantilla
    # y no puede pasar de 21000 caracteres (Empaquetar IPA
    # llegó a 44315 y el workflow ni arrancaba; su heredoc
    # vive ahora en tools/verificar_ipa.py).
    _i_expr = 0
    while _i_expr < len(lineas_wf):
        _m_expr = re.match(r"^( *)run: \|$",
                           lineas_wf[_i_expr])
        if not _m_expr:
            _i_expr += 1
            continue
        _sangria = len(_m_expr.group(1))
        _j_expr = _i_expr + 1
        _cuerpo = []
        while _j_expr < len(lineas_wf) and (
                not lineas_wf[_j_expr].strip()
                or len(lineas_wf[_j_expr])
                - len(lineas_wf[_j_expr].lstrip(" "))
                > _sangria):
            _cuerpo.append(lineas_wf[_j_expr])
            _j_expr += 1
        _texto_run = "\n".join(_cuerpo)
        if "${{" in _texto_run and len(_texto_run) > 21000:
            problemas_wf.append(
                f"run: de la línea {_i_expr + 1} con "
                f"expresiones y {len(_texto_run)} caracteres "
                "> 21000 (límite de expresión de GitHub "
                "Actions: mover el bloque a un script del "
                "repo, como tools/verificar_ipa.py)")
        _i_expr = _j_expr
    if wf.count("tools/verificar_ipa.py") != 1 or \
            "${{" in verificar_ipa or \
            "secrets" in verificar_ipa or \
            "github.token" in verificar_ipa:
        problemas_wf.append(
            "tools/verificar_ipa.py no invocado exactamente "
            "una vez desde el workflow o con expresiones/"
            "secretos dentro (el script no interpola nada: "
            "recibe versión y build por argv)")
    por_paso = {}
    paso_actual = None
    for linea in lineas_wf:
        m_p28 = re.match(r" {6}- (?:name: (.+)|uses: (\S+))",
                         linea)
        if m_p28:
            paso_actual = m_p28.group(1) or m_p28.group(2)
            por_paso[paso_actual] = (
                {"uses": m_p28.group(2)}
                if m_p28.group(2) else {})
            continue
        m_k28 = re.match(r" {8}(uses|if|id): (.+)$", linea)
        if m_k28 and paso_actual is not None:
            por_paso[paso_actual][m_k28.group(1)] = \
                m_k28.group(2).split(" #")[0]
    _checkout = ("actions/checkout@"
                 "3d3c42e5aac5ba805825da76410c181273ba90b1")
    _subir = ("actions/upload-artifact@"
              "cf430e030ddbb5b0abf93d22962f4752f3646cd9")
    _cache_hit = ("steps.cache-rustup.outputs.cache-hit "
                  "!= 'true'")
    _no_cancel = "${{ !cancelled() }}"
    esperado_por_paso = {
        _checkout: {"uses": _checkout},
        "Restaurar caché de rustup (solo toolchain)": {
            "id": "cache-rustup",
            "uses": "actions/cache/restore@"
                    "55cc8345863c7cc4c66a329aec7e433d2d1c52a9"},
        "Identidad del toolchain restaurado (r103)":
            {"if": "steps.cache-rustup.outputs.cache-hit "
                   "== 'true'"},
        "Rellenar caché de rustup (antes de ejecutar kits)":
            {"if": _cache_hit},
        "Guardar caché de rustup (antes de ejecutar kits)": {
            "if": _cache_hit,
            "uses": "actions/cache/save@"
                    "55cc8345863c7cc4c66a329aec7e433d2d1c52a9"},
        "Traductor NativeAOT (artefacto del job "
        "dmsh-xlate-ios)": {
            "uses": "actions/download-artifact@"
                    "9000827ccba6bdab643e8b6fd33ac0654aef8333"},
        "Verificar Mach-O (plataforma, arquitectura, "
        "dependencias)": {"if": _no_cancel},
        "Verificar Info.plist (BGTask del feed + Archivos)":
            {"if": _no_cancel},
        "Subir IPA (solo si todo verificó)": {
            "if": "success()", "uses": _subir},
        "Acotar y expurgar build.log/linkmap antes de subir":
            {"id": "expurgar-log", "if": "always()"},
        "Subir mapa de enlace (siempre que exista)": {
            "if": "${{ always() && "
                  "steps.expurgar-log.outcome == 'success' }}",
            "uses": _subir},
        "Subir build.log (siempre)": {
            "if": "${{ always() && "
                  "steps.expurgar-log.outcome == 'success' }}",
            "uses": _subir},
        "Checkout del port": {"uses": _checkout},
        "Checkout fijado del original (solo fuentes del "
        "traductor)": {"uses": _checkout},
        ".NET 10 SDK": {
            "uses": "actions/setup-dotnet@"
                    "0f4a354dd5547a28c70b7853dbd95d5b67886e73"},
        "Artefacto del traductor (lo consume build)": {
            "uses": _subir},
        "Resumen honesto": {"if": "always()"},
    }
    con_valores = {n: v for n, v in por_paso.items() if v}
    if con_valores != esperado_por_paso:
        problemas_wf.append(
            f"uses/if/id por paso {con_valores} != los "
            "afirmados por sitio (intercambiar success()/" "restore/save/id entre pasos pasaba el "
            "multiconjunto)")
    # Guardia env familia toolchain/CA/proxy/cmake/make/
    _marcas(28, (
            ("DEVELOPER_*|TOOLCHAIN_*|DT_*", 1,
             "xcrun/nm/otool redirigidos a otro toolchain"),
            ("LC_*|SSL_*|CURL_*|WGET*", 1,
             "CA por entorno con proxy desvía descargas"),
            ("https_proxy HTTP_PROXY HTTPS_PROXY", 1,
             "proxy por entorno desvía descargas/clones"),
            ("MAKEFLAGS MFLAGS ZIPOPT", 1,
             "make/zip por entorno pisan capstone e IPA"),
            ("RUSTC_*|CMAKE_*|GIT_*", 1,
             "generador/rutas cmake por entorno en capstone"),
            ("Ilc*|Restore*|CustomBefore*", 1,
             "propiedades MSBuild/NuGet por entorno en dmsh"),
            ("CARGO_PROFILE_*|CARGO_ALIAS_*", 2,
             "perfil/alias cargo y CC_<target> por entorno " "en tests y compilación de kits")))
    # Shell/node por entorno + HOME/PATH/temp
    _pines_run = ['BASH_ENV: ""',
                  'SHELLOPTS: "braceexpand:hashall:'
                  'interactive-comments"',
                  'BASHOPTS: "checkwinsize:cmdhist:'
                  'complete_fullquote:extquote:'
                  'force_fignore:hostcomplete:'
                  'interactive_comments:progcomp:'
                  'promptvars:sourcepath"',
                  'LANG: "en_US.UTF-8"',
                  'LC_ALL: "en_US.UTF-8"',
                  'SHELL: "/bin/bash"', 'TZ: "UTC"',
                  'LANGUAGE: ""']
    _pines_uses = ['NODE_OPTIONS: ""',
                   'NODE_TLS_REJECT_UNAUTHORIZED: "1"',
                   'NODE_EXTRA_CA_CERTS: ""',
                   'NODE_PATH: ""',
                   'OPENSSL_CONF: "/dev/null"',
                   'DYLD_INSERT_LIBRARIES: ""',
                   'DYLD_LIBRARY_PATH: ""',
                   'DYLD_FRAMEWORK_PATH: ""']
    _paso29 = None
    _pines_por_paso = {}
    for linea in lineas_wf:
        m29 = re.match(r" {6}- (?:name: (.+)|uses: (\S+))",
                       linea)
        if m29:
            _paso29 = m29.group(1) or m29.group(2)
            _pines_por_paso[_paso29] = []
            continue
        if _paso29 is not None and linea.strip() in (
                _pines_run + _pines_uses):
            _pines_por_paso[_paso29].append(linea.strip())
    for _nombre29, _pines29 in _pines_por_paso.items():
        _esperados29 = (_pines_uses if _nombre29.startswith(
            "actions/") or _pines29 == _pines_uses
            else _pines_run)
        if _pines29 != _esperados29:
            problemas_wf.append(
                f"pines env de {_nombre29} {_pines29} != "
                f"{_esperados29} (shell/node importados por "
                "$GITHUB_ENV secuestran el paso)")
    if sum(1 for v in _pines_por_paso.values()
           if v == _pines_run) != 35 or sum(
            1 for v in _pines_por_paso.values()
            if v == _pines_uses) != 11:
        problemas_wf.append(
            "pines env r29 != 35 pasos run + 11 uses " "(un paso sin pin hereda el $GITHUB_ENV)")
    _marcas(29, (
            ("builtin compgen -A function", 70,
             "guardia de funciones importadas en la " "primera línea de los 35 run"),
            ("HOME/workspace/temp antes que PATH", 1,
             "HOME/workspace/temp/TMPDIR validados antes " "de comparar PATH contra ellos"),
            ("/usr/bin/python3 -I -S -c 'import os,pwd", 1,
             "HOME contra el passwd sin el python3 de PATH"),
            ("fuera de $HOME/work/<repo>/<repo>", 2,
             "GITHUB_WORKSPACE hosted exacto, no plantado"),
            ("TMPDIR fuera de /var/folders", 1,
             "TMPDIR solo el de macOS o ausente"),
            ("PATH con carpeta de HOME no afirmada", 1,
             "carpetas de HOME en PATH solo las afirmadas"),
            ("plantado en carpeta escribible de PATH", 1,
             "sin python3/nm/zip plantados en PATH " "escribible (cargo/bin, homebrew)"),
            ("CDPATH GLOBIGNORE POSIXLY_CORRECT", 1,
             "cd/glob por entorno en grep/sort (locale " "pinado en el env de paso, ronda 30)"),
            ("NODE_*|PERL*|RUBY*|DYLD_*", 1,
             "perl/ruby por entorno en shasum/brew"),
            ("DOTNET_*|CARGO_*|RUSTUP_*", 1,
             "startup hooks en cada dotnet de dmsh"),
            ("GIT_*|PYTHON*|HOMEBREW_*", 1,
             "codificación Python por entorno")))
    _marcas(30, (
            ("/usr/bin/printf '\\n'; /usr/bin/env", 35,
             "guardia de funciones por entorno absoluto en "
             "la primera línea de los 35 run (builtin " "tapable dejaba la r29 en verde)"),
            ("PEANUTS_FUNCIONES_IMPORTADAS", 70,
             "error fatal de expansión sin exit tapable"),
            ("BASH_COMPAT CPATH C_INCLUDE_PATH", 1,
             "compat bash y rutas clang por entorno"),
            ("HOMEBREW_*|OPENSSL_*|NODE_*", 1,
             "openssl/CA por entorno en descargas y node"),
            ("LD_*|XDG_*|LC_*|SSL_*", 1,
             "config git/caché por XDG en el entorno"),
            ("CMAKE_*|GIT_*|PYTHON*", 1,
             "ssh/proxy/trace git por entorno en clones"),
            ("DOTNET_*|CARGO_*|RUSTUP_*", 1,
             "rustc/runner cargo y mirror rustup por " "entorno"),
            ("GIT_*|PYTHON*|HOMEBREW_*", 1,
             "pycache/hash/warnings Python por entorno"),
            ("XDG_*|LC_*|SSL_*|CURL_*", 1,
             "LC_* sueltos con el locale pinado")))
    for marca in ("BASH_ENV ENV ZDOTDIR",
                  "LC_ALL CDPATH GLOBIGNORE"):
        if marca in texto_marcas:
            problemas_wf.append(
                f"{marca!r} en la guardia: variable pinada "
                "en el env de paso rechazada por presencia "
                "tumba el primer run legítimo (ronda 30)")
    _marcas(31, (
            ("Restore*|CustomBefore*|CustomAfter*", 1,
             "targets MSBuild importados por entorno en dmsh"),
            ("PostBuildEvent PreBuildEvent "
             "MSBuildExtensionsPath", 1,
             "eventos/extensiones MSBuild por entorno"),
            ("NUGET_HTTP_CACHE_PATH NUGET_FALLBACK_PACKAGES",
             1, "caché/fallback NuGet plantados por entorno"),
            ("CONFIG_SITE PKG_CONFIG AR", 1,
             "minos host/autoconf/pkg-config por entorno"),
            ("SSL_*|CURL_*|WGET*|NuGet*", 1,
             "openssl/config de descarga/prompt git por " "entorno"),
            ("CARGO_SOURCE_*|CARGO_REGISTRIES_*|"
             "CARGO_NET_*", 2,
             "fuente/registro/red cargo por entorno en kits"),
            ("CARGO_BUILD_TARGET|CARGO_INCREMENTAL", 2,
             "target/incremental cargo por entorno en kits")))
    # Sombra PATH completa + toolchain por entorno + SHA
    _marcas(32, (
            ("cat ls cp rm mv mkdir head tail tr wc sort",
             1, "sombra PATH de comandos de verificación"),
            ("dotnet cargo rustc rustup comm xattr mktemp cc "
             "clang clang++ swiftc python\").split()",
             1, "sombra dotnet/cargo/comm/xattr/mktemp/cc "
             "fuera de su carpeta (ronda 33: comm en la "
             "verificación Py fingía verde, mktemp en el "
             "packer y cc en unittest sin buscarlos)"),
            ('hogar_k + "/.cargo/bin": '
             '{"cargo", "rustc", "rustup"}', 1,
             "cargo/rustc/rustup legítimos solo en " ".cargo/bin"),
            ('hogar_k + "/.dotnet": {"dotnet"}', 1,
             "dotnet legítimo solo en .dotnet"),
            ("AR RANLIB LD NM STRIP LIBTOOL", 1,
             "archiver/linker/strip por entorno en " "cmake/make/autoconf")))
    _marcas(33, (
            ("DOTNET_*|CARGO_*|RUSTUP_*", 1,
             "config/lookup dotnet por entorno en dmsh"),
            ("DOTNET_ROOT fuera de las rutas de instalación",
             1, "DOTNET_ROOT solo en rutas conocidas, no "
             "en un SDK plantado por $GITHUB_ENV")))
    _marcas(34, (
            ("PATH normalizado + ancestros + .git/config "
             "(ronda 34)", 1,
             "sombra PATH normalizada en toda carpeta no "
             "del sistema, no solo homebrew/usr-local"),
            ("configuración auto-importada en ancestro", 2,
             "Directory.Build/global.json/nuget.config en "
             "ancestros hasta HOME, sin distinguir caja"),
            ("config de cargo en ancestro", 1,
             ".cargo/config(.toml) en ancestros de cargo, " "no solo raiz/engine/HOME"),
            ("config de usuario presente", 1,
             "NuGet.Config de usuario plantado redirige " "el restore del publish"),
            (".git/config con clave que ejecuta o redirige",
             1, "filter/credential/include/url en "
             ".git/config del workspace"),
            ("Familias por patron + props MSBuild (ronda 34)",
             1, "DOTNET_*/CARGO_*/GIT_*/PYTHON*/HOMEBREW_* "
             "y props MSBuild por entorno"),
            ("shopt -s nocasematch\n"
             "for V in $(compgen -e); do", 1,
             "props MSBuild en minusculas tambien caen"),
            ("GIT_CONFIG_GLOBAL=\"$RUNNER_TEMP/"
             "gitconfig-global\"", 1,
             "config global de git neutralizada, no la " "plantada en HOME"),
            ('python3() { command python3 -S "$@"; }', 1,
             "python3 sin site: sitecustomize/.pth " "plantados no corren la verificacion"),
            ("rm -rf upstream/peanuts-native "
             "upstream/nxnative", 1,
             ".git/config plantado no sobrevive al clon")))
    # Enlaces en temp, bytecode, GNUMAKEFLAGS y appends
    _marcas(35, (
            ("enlace/especial plantado en RUNNER_TEMP", 1,
             "symlink/FIFO en temp no trunca ni descarta " "la verificacion"),
            ("bytecode plantado junto a fuentes", 1,
             "__pycache__/.pyc plantado no ejecuta en vez " "de la fuente"),
            ("es enlace plantado (tee/upload lo siguen)", 1,
             "build.log/linkmap.txt no son symlink a otro " "archivo"),
            ("PYTHONDONTWRITEBYTECODE=1", 1,
             "los pasos no crean __pycache__ que el barrido " "tumbe en el siguiente"),
            ("GNUMAKEFLAGS UNZIP ZIPINFO", 1,
             "GNUMAKEFLAGS -i/-t/-e no secuestra make de " "capstone"),
            ('tee "$RUNNER_TEMP/cargo-test.log" | tee -a', 1,
             "cargo-test.log truncado: un 30 passed plantado " "no suma al suelo"),
            ('read -r f || [ -n "$f" ]', 1,
             "ultima fuente sin salto tambien se comprueba")))
    for sha_env, repo in (("PEANUTS_SHA", "peanuts-native"),
                          ("NXNATIVE_SHA", "nxnative")):
        pin = (f"          {sha_env}: "
               f"{REPOS[repo]['commit']}")
        if wf.count(pin) != 1:
            problemas_wf.append(
                f"pin de paso {sha_env} x{wf.count(pin)} "
                f"!= x1 con el commit de REPOS (un "
                "$GITHUB_ENV de brew pisaría el env del " "workflow antes del clon)")
    # Piezas Codex fuera del workflow
    for ruta_marca, marca, motivo in (
            ("tools/preparar_packer_ios.sh", "EXT_SUFFIX",
             "sufijo lz4 dinámico del XCFramework"),
            ("tools/preparar_packer_ios.sh",
             '@rpath/$_nombre.$SFX',
             "install_name lz4 @rpath, no ruta del runner"),
            ("tools/preparar_packer_ios.sh", '"IOS"',
             "platform IOS en vtool del packer"),
            ("tools/preparar_packer_ios.sh",
             '[ -L "$STAGE/.preparar.lock" ] && {',
             "lock symlink cae sin borrarlo: borrarlo abría "
             "la carrera de dos preparar (ronda 38)"),
            ("tools/preparar_packer_ios.sh",
             'CAP_LOG=$(mktemp "$STAGE/.capstone.XXXXXX")',
             "capstone.log mktemp, symlink no se sigue (r73)"),
            ("tools/preparar_packer_ios.sh",
             'PN_NUEVO=$(mktemp "$STAGE/.libpn.XXXXXX")',
             ".nuevo mktemp, symlink no se escribe a traves " "(r73)"),
            ("tools/preparar_packer_ios.sh",
             'lz4_so "$STAGE/app_packages/lz4/_version.$SFX"',
             "lz4 .so a mktemp+mv, symlink no se sigue (r74)"),
            ("tools/empaquetar_tools_ios.py",
             "Contrastar todos los padres",
             "padres de clave en tools.zip sin archivo ancestro"),
            ("tools/ci_reunir_motor.py", "Todos los ancestros",
             "destino ancestro de otro en el manifiesto"),
            ("tools/generar_proyecto_motor.py",
             "        type: folder",
             "pack/ como carpeta en project.yml"),
            ("tools/tests/test_port_ios.py", "class PruebasIOS",
             "pruebas locales presentes en la subida"),
            ("tools/tests/arranque_host.c", "int main",
             "sonda C de las pruebas locales presente")):
        # r119-2: fh.read() sin tope ni red UTF-8.
        texto_marca = _leer_texto_acotado(
            ruta_marca, MAX_BYTES) or ""
        if marca not in texto_marca:
            problemas_wf.append(
                f"marcador ronda 26 {marca!r} ausente en "
                f"{ruta_marca} ({motivo})")
    _extra_dmsh = (
        "ExtraDefineConstants PeanutsSrc RyuSrc AppleMinOSVersion "
        "DMSH_NATIVE_LIB NativeLib PublishAot")
    _def36 = ('build.log', '', '',
              'secuestra herramientas')
    _sin36 = ('', '', '',
              'secuestra herramientas')
    _dmsh36 = ('', '', _extra_dmsh,
               'secuestra herramientas')
    _params36 = [_def36] * 8 + [
        ('build.log', '',
         'RUSTUP_TOOLCHAIN CARGO_TARGET_DIR',
         'redirige rustup/cargo'),
        ('../../build.log', 'rustup',
         'RUSTUP_TOOLCHAIN CARGO_TARGET_DIR',
         'redirige rustup/cargo'),
        ('../../build.log', 'cargo rustc rustup python3',
         'RUSTFLAGS CARGO_BUILD_RUSTFLAGS RUSTC_WRAPPER '
         'RUSTC RUSTUP_TOOLCHAIN CARGO_TARGET_DIR CC CXX '
         'AR CFLAGS CXXFLAGS LDFLAGS',
         'pisa la compilación afirmada'),
        ('../../build.log', 'cargo rustc rustup',
         'RUSTFLAGS CARGO_BUILD_RUSTFLAGS RUSTC_WRAPPER '
         'RUSTC RUSTUP_TOOLCHAIN CARGO_TARGET_DIR '
         'CARGO_TARGET_AARCH64_APPLE_IOS_LINKER CC CXX AR '
         'CFLAGS CXXFLAGS LDFLAGS',
         'pisa la compilación afirmada'),
        _def36,
        ('../build.log', '', '',
         'secuestra herramientas'),
        ('../build.log', 'xcodebuild xcodegen python3',
         'OTHER_LDFLAGS OTHER_CFLAGS '
         'OTHER_CPLUSPLUSFLAGS '
         'GCC_PREPROCESSOR_DEFINITIONS '
         'HEADER_SEARCH_PATHS SWIFT_VERSION '
         'SWIFT_OPTIMIZATION_LEVEL DEAD_CODE_STRIPPING '
         'STRIP_INSTALLED_PRODUCT '
         'IPHONEOS_DEPLOYMENT_TARGET SDKROOT ARCHS '
         'LD_RUNPATH_SEARCH_PATHS',
         'pisa la compilación afirmada'),
        _def36,
        ('build.log', 'codesign python3 xattr', '',
         'secuestra herramientas'),
        ('build.log',
         'python3 otool nm file lipo xcrun codesign', '',
         'secuestra herramientas'),
        _def36,
        ('../build.log', 'python3 zip shasum', '',
         'secuestra herramientas'),
        _def36, _dmsh36, _dmsh36, _sin36, _dmsh36,
        _dmsh36, _dmsh36, _dmsh36, _dmsh36, _sin36]
    _invocaciones = [l.strip() for l in lineas_wf
                     if l.startswith("          GUARDIA_LOG=")]
    _esperadas = [
        'GUARDIA_LOG="%s" GUARDIA_HERRAMIENTAS="%s" '
        'GUARDIA_EXTRA="%s" GUARDIA_MSG="%s"' % p
        for p in _params36]
    if _invocaciones != _esperadas:
        problemas_wf.append(
            f"invocaciones de la guardia {_invocaciones} != las "
            "30 exactas en orden de paso (log/herramientas/"
            "extras/mensaje de un paso cambiados o guardia " "ausente en un paso)")
    _regular = ('[ -f "$GITHUB_WORKSPACE/tools/guardia_ci.sh" ] '
                '&& [ ! -L "$GITHUB_WORKSPACE/tools/guardia_ci.sh" ]')
    _carga = '. "$GITHUB_WORKSPACE/tools/guardia_ci.sh"'
    _secuencia = 0
    for _i36, _l36 in enumerate(lineas_wf):
        if _l36.startswith("          GUARDIA_LOG=") and \
                _i36 + 3 < len(lineas_wf) and \
                _regular in lineas_wf[_i36 + 1] and \
                "no casa con el sha256 fijado" in \
                lineas_wf[_i36 + 2] and \
                lineas_wf[_i36 + 3].strip() == _carga:
            _secuencia += 1
    if _secuencia != 30:
        problemas_wf.append(
            f"{_secuencia}/30 invocaciones de la guardia con "
            "archivo regular + hash + carga consecutivos (sin "
            "hash, un paso anterior reescribe la guardia y el " "paso la carga en verde)")
    _hashes = re.findall(
        r'read\(262144\).*?in ([0-9a-f]{64})\)', wf, re.S)
    _hash_guardia = hashlib.sha256(
        guardia.encode("utf-8")).hexdigest()
    if len(_hashes) != 30 or set(_hashes) != {_hash_guardia}:
        problemas_wf.append(
            f"sha256 fijado de la guardia x{len(_hashes)} "
            f"{sorted(set(_hashes))} != sha256 de "
            f"tools/guardia_ci.sh {_hash_guardia} (guardia "
            "editada sin actualizar el hash x30, o hash de un " "paso distinto)")
    if os.path.islink("tools/guardia_ci.sh") or \
            not os.path.isfile("tools/guardia_ci.sh"):
        problemas_wf.append(
            "tools/guardia_ci.sh no es archivo regular en la "
            "subida (symlink/ausente: el hash de CI no lo " "cargaria)")
    if len(guardia.encode("utf-8")) > 65536 or \
            len(wf.encode("utf-8")) > 650000:
        problemas_wf.append(
            f"tamano workflow {len(wf.encode('utf-8'))} B / "
            f"guardia {len(guardia.encode('utf-8'))} B sobre el "
            "techo ronda 36 (650 KB / 64 KB: volver a copiar la "
            "guardia por paso agota el margen de ci-repo)")
    for marca36 in ("${{", "::set-env", "::add-path", "secrets",
                    "github.token"):
        if marca36 in guardia:
            problemas_wf.append(
                f"{marca36} en tools/guardia_ci.sh no admitido "
                "(la guardia no interpola expresiones ni toca " "secretos)")
    _marcas(36, (
            ("se carga desde el workflow, no se ejecuta suelto",
             1, "guardia cargada en el shell del paso, no "
             "ejecutada suelta perdiendo export/funcion"),
            ("guardia_path() {", 1,
             "heredoc PATH una sola vez en la guardia"),
            ("unset GUARDIA_LOG GUARDIA_HERRAMIENTAS", 1,
             "parametros de la guardia no se filtran al paso"),
            ("Pines shell/node (rondas 29/30; explicaci\u00f3n en",
             39, "comentario de pines corto x39 + entero x1")))
    _marcas(37, (
            ("CLASS_*|CODE_*|COMMAND_*", 1,
             "símbolos exportados/orden de enlace por entorno"),
            ("MODULEMAP_*|HEADERMAP_*", 1,
             "modulemap/headermap por entorno"),
            ("SYMROOT|OBJROOT|DSTROOT|CONFIGURATION_*", 1,
             "productos/objetos movidos por entorno"),
            ("DYLIB_*|VALIDATE_*", 1,
             "embed/dylib por entorno"),
            ("ronda 37: faltaban CODE_SIGNING_*", 1,
             "comentario del patrón ampliado en Generar"),
            ("mismo patrón ampliado que en Generar", 1,
             "comentario del patrón ampliado en Compilar")))
    # Plantados tras el checkout + familias r38
    _marcas(38, (
            ("sombra de la stdlib plantada tras el "
             "checkout", 1,
             "json.py plantado tras el checkout no tapa " "la stdlib de los heredocs"),
            ("configuración git plantada", 1,
             "info/attributes/alternates/config.worktree " "plantados caen en la guardia"),
            ('"[diff"', 2,
             "[diff] external en .git/config no ejecuta " "ni tapa el git diff del catálogo"),
            ("UNZIP ZIPINFO GZIP DESTDIR MAKEOVERRIDES", 1,
             "opciones zip/gzip, DESTDIR y MAKEOVERRIDES " "por entorno fuera"),
            ("Publish*|Trim*|UseAppHost", 1,
             "props MSBuild Publish/Trim por entorno"),
            ("CRATE_CC_*|BINDGEN_*|LIBCLANG_PATH|PKG_CONFIG_*", 1,
             "cc-crate/bindgen/pkg-config por entorno"),
            ("DEBUG_*|DWARF_*|BUILD_*|PROJECT_*", 1,
             "dSYM/productos/proyecto Xcode por entorno"),
            ("*_FOLDER_PATH|XCSTRINGS_*",
             1, "carpetas del bundle movidas por entorno"),
            ("*_DEPLOYMENT_TARGET|SUPPORTS_*", 1,
             "plataforma Xcode por entorno"),
            ("ronda 38: DEBUG_*/DWARF_*", 1,
             "comentario del patrón r38 en Generar"),
            ("Ronda 38: patrón ampliado igual que en Generar",
             1, "comentario del patrón r38 en Compilar")))
    # Caja APFS + familias r39
    _marcas(39, (
            ("bajas = [p.casefold() for p in partes]", 2,
             ".GITATTRIBUTES anidado en el checkout cae"),
            ("-iname __pycache__ -o -iname '*.pyc'", 4,
             "bytecode con caja distinta en el checkout cae"),
            ('nombre.casefold() == "__pycache__"', 1,
             "__PYCACHE__ plantado tras el checkout cae"),
            ("EXCLUDED_*|INCLUDED_*|DT_*|ADDITIONAL_*", 1,
             "fuentes/toolchain Xcode por entorno"),
            ("*_FOLDER_PATH|XCSTRINGS_*", 1,
             "carpetas/catálogos Xcode por entorno"),
            ("ronda 39: EXCLUDED_*/INCLUDED_*", 1,
             "comentario del patrón r39 en Generar"),
            ("Ronda 39: patrón ampliado igual que en Generar",
             1, "comentario del patrón r39 en Compilar"),
            ("RUSTC|RUSTDOC|CARGO|CPP|CROSS_COMPILE", 1,
             "compilador exacto por entorno en la guardia"),
            ("*_DEPLOYMENT_TARGET|LLVM_*|CLANG_*|SWIFT_*", 1,
             "clang/deployment por entorno en la guardia"),
            ("Linker*|Native*|Target*|Runtime*", 1,
             "props MSBuild Native/Target por entorno")))
    _marcas(40, (
            ("git ls-files audit ios/PeanutsIOS/catalogo.json",
             1, "audit/catálogo/fuente no vuelven tracked"),
            ("python3 tools/generar_catalogo.py "
             "upstream/peanuts-native", 1,
             "catálogo generado en CI del upstream fijado"),
            ("5d9684f477933f00bf42bd8d6a0c3fba4609f9c052db"
             "285820dfdb377c310f9d", 1,
             "sha256 de standard.ttf fijado en el workflow")))
    # Falso rojo + familias r41
    _marcas(41, (
            ('case "${IPHONEOS_DEPLOYMENT_TARGET:-}" in '
             "''|26.0)", 1,
             "deployment legítimo 26.0 por valor, no por "
             "presencia (falso rojo r39 en 10 pasos)"),
            ("|LC_ALL|IPHONEOS_DEPLOYMENT_TARGET|BASH_ENV|BASHOPTS|SHELLOPTS) continue",  # r123-2
             1, "allowlist del deployment afirmado por valor"),
            ("|XCODE_XCCONFIG_FILE|", 1,
             "xcconfig entero por entorno en Generar/Compilar"),
            ("VIRTUAL_ENV __PYVENV_LAUNCHER__", 1,
             "venv plantado no redirige el python3 de la " "guardia"),
            ("|COMPlus_*|COREHOST_*|", 1,
             "runtime .NET por entorno en el publish"),
            ('case "/${TMPDIR:-}/" in */../*)', 1,
             "TMPDIR con .. no sale de /var/folders")))
    # Familias r42: props MSBuild de compilador/targets/
    _marcas(42, (
            ("|Project*|Import*|Csc*|", 1,
             "props MSBuild de assets/targets/compilador " "por entorno en el publish"),
            ("|UseSharedCompilation|UseArtifactsOutput|", 1,
             "compiler server y salida de artefactos por " "entorno sin tumbar USER legítimo"),
            ("ARFLAGS RANLIBFLAGS NVCC OBJCFLAGS", 1,
             "flags cc/cmake por entorno en kits/capstone")))
    _marcas(43, (
            ("MAKEFILES AS ASFLAGS LDLIBS", 1,
             "makefile plantado e implicitas make por " "entorno en kits/capstone"),
            ("|*DependsOn|Skip*|Disable*|Sdk*|", 1,
             "props MSBuild que saltan compilacion o " "referencias por entorno en el publish"),
            ('DYLD_INSERT_LIBRARIES: ""', 11,
             "dylib plantada por $GITHUB_ENV no carga en " "el node de las actions"),
            ("dyld_info assetutil metal metallib", 1,
             "herramientas xcrun de verificacion en la " "sombra PATH de la guardia")))
    _marcas(44, (
            ("AWKPATH AWKLIBPATH XZ_OPT XZ_DEFAULTS", 1,
             "gawk/descompresion por entorno en " "verificacion/brew"),
            ("|INPUT_*|STATE_*|BUNDLE_*|BUNDLER_*|Malloc*|", 1,
             "inputs de action y ruby de brew plantados " "por $GITHUB_ENV"),
            ('case "${CARGO_HOME:-}" in', 1,
             "CARGO_HOME solo la ruta de la imagen, sin " "config plantada"),
            ('case "${RUSTUP_HOME:-}" in', 1,
             "RUSTUP_HOME solo la ruta de la imagen, sin " "toolchain plantado"),
            ("vtool libtool", 1,
             "herramientas xcrun vtool/libtool en la " "sombra PATH de la guardia")))
    _marcas(45, (
            ("GITHUB_STEP_SUMMARY GITHUB_EVENT_PATH", 1,
             "file-commands del runner solo bajo " "RUNNER_TEMP, sin redirigir por $GITHUB_ENV"),
            ("ACTIONS_ALLOW_UNSECURE_COMMANDS", 1,
             "sin reactivar ::set-env/::add-path de la " "salida de terceros por entorno"),
            (".editorconfig", 3,
             "editorconfig/globalconfig auto-importados " "en ancestros del publish")))
    _marcas(46, (
            ("RUNNER_WORKSPACE:-", 1,
             "RUNNER_WORKSPACE solo la forma hosted, sin " "redirigir por $GITHUB_ENV"),
            ("RUNNER_TOOL_CACHE:-", 1,
             "RUNNER_TOOL_CACHE solo hostedtoolcache de " "la imagen, sin tool cache plantada"),
            ("Malloc*|", 1,
             "MallocLogFile/MallocStackLogging fuera de " "la verificacion por entorno"),
            ("MAKE|CODESIGN|DITTO|PLUTIL|PBXCOPY", 1,
             "herramientas de Xcode como build setting " "por entorno en Generar/Compilar"),
            (".*[cC][oO][nN][fF][iI][gG]", 1,
             "paths del push ve .editorconfig en " "cualquier caja")))
    _marcas(47, (
            ("cargo test --locked", 1,
             "tests de kits con Cargo.lock fijado"),
            ("cargo build --locked --release --target "
             "aarch64-apple-ios -p ios-pack-ffi", 1,
             "build de kits con Cargo.lock fijado"),
            ("cargo rustc --locked", 1,
             "native-static-libs con Cargo.lock fijado " "(--locked x3 entre test/build/rustc)"),
            ("command -v xcodegen >/dev/null || "
             "brew install xcodegen\n", 1,
             "xcodegen de brew en el paso que genera el " "proyecto"),
            ("remote add origin "
             "https://github.com/igawa6/peanuts-native", 1,
             "remoto del clon peanuts fijado"),
            ("remote add origin "
             "https://github.com/seedds/nxnative", 1,
             "remoto del clon nxnative fijado"),
            ('fetch -q --depth 1 origin "$PEANUTS_SHA"', 1,
             "fetch del commit peanuts fijado"),
            ('fetch -q --depth 1 origin "$NXNATIVE_SHA"', 1,
             "fetch del commit nxnative fijado"),
            ("DMSH_NATIVE_LIB=Static \"$DOTNET_ROOT/dotnet\" publish " "dmsh_xlate_ios.csproj -c Release "
             "-r ios-arm64", 1,
             "publish NativeAOT estatico del traductor"),
            ("DMSH_NATIVE_LIB=Shared \"$DOTNET_ROOT/dotnet\" publish " "dmsh_xlate_ios.csproj -c Release "
             "-r ios-arm64", 1,
             "publish NativeAOT compartido del traductor"),
            ("DMSH_NATIVE_LIB=Shared \"$DOTNET_ROOT/dotnet\" publish " "dmsh_xlate_ios.csproj -c Release "
             "-r osx-arm64", 1,
             "publish del traductor de verificacion macOS"),
            ("codesign --force --sign - --identifier "
             "dev.peanuts.ios", 1,
             "firma ad-hoc con identifier fijado"),
            ("OBJC_*|NSZombie*|NSDebug*|CFLog*", 1,
             "runtime ObjC/Foundation fuera de la " "verificacion por entorno"),
            ("AGENT_TOOLSDIRECTORY:-", 1,
             "alias Azure del tool cache solo la ruta de " "la imagen"),
            ("AGENT_TEMPDIRECTORY:-", 1,
             "alias Azure del temp solo RUNNER_TEMP"),
            ("GITHUB_API_URL:-", 1,
             "base de la API de GitHub fijada por valor"),
            ("GITHUB_SERVER_URL:-", 1,
             "servidor de GitHub fijado por valor"),
            ("GITHUB_GRAPHQL_URL:-", 1,
             "GraphQL de GitHub fijado por valor")))
    _marcas(48, (
            ("rustup toolchain install 2>&1 | tee -a "
             "../../build.log", 3,
             "toolchain de kits desde rust-toolchain.toml "
             "(rellenar con un reintento y reinstalar en "
             "Tests si Identidad purgo el restaurado)"),
            ("rustup target add aarch64-apple-ios", 1,
             "target iOS de kits fijado"),
            ("\"$DOTNET_ROOT/dotnet\" workload install "
             "mobile-librarybuilder", 1,
             "workload NativeAOT fijado"),
            ("\"$DOTNET_ROOT/dotnet\" workload restore "
             "dmsh_xlate_ios.csproj", 1,
             "restore de workload del traductor"),
            ("xcodegen generate 2>&1 | tee -a "
             "../build.log", 1,
             "generacion del proyecto desde project.yml"),
            ("zip -qr PeanutsNative-iOS.ipa Payload", 1,
             "empaquetado de la IPA sin banderas extra"),
            ("shasum -a 256 PeanutsNative-iOS.ipa", 1,
             "sha256 de la IPA que sube como artefacto"),
            ("checkout -q FETCH_HEAD", 2,
             "checkout de los dos clones al commit fijado"),
            ("python3 tools/ci_reunir_motor.py "
             "--upstream-dir upstream", 1,
             "reunir el motor segun manifiesto"),
            ("python3 tools/generar_proyecto_motor.py "
             "--check", 1,
             "proyecto generado al dia en CI"),
            ("sh tools/preparar_packer_ios.sh "
             "upstream/peanuts-native", 2,
             "preparar el packer desde el upstream fijado "
             "con un reintento de descarga/cache"),
            ("MTL_*|METAL_*|NSUnbufferedIO", 1,
             "Metal/Foundation fuera de la verificacion " "por entorno"),
            ("dotnet-tools.json", 3,
             "auto-import dotnet-tools en guardia, " "preparar y paths del push (r50)")))
    _marcas(49, (
            ("-configuration Release -sdk iphoneos", 3,
             "Release iphoneos en showBuildSettings x2 "
             "y build"),
            ("-derivedDataPath build "
             "CODE_SIGNING_ALLOWED=NO", 1,
             "build sin firma, firma ad-hoc despues"),
            ("-derivedDataPath build -showBuildSettings",
             2, "ajustes efectivos de app y motor"),
            ('codesign --verify "$APP/PeanutsIOS"', 1,
             "verificacion de la firma ad-hoc"),
            ("install_python "
             "engine/packer-stage/Python.xcframework", 1,
             "stdlib de CPython en el .app"),
            ("host_msl.py --sdk iphoneos --min 26.0", 1,
             "host_msl_gen.h para iphoneos 26.0"),
            ("python3 tools/generar_catalogo.py "
             "upstream/peanuts-native", 1,
             "catalogo desde el upstream fijado"),
            ("regenerar_schema_stamp.py --check", 1,
             "schema_stamp al dia en CI"),
            ("python3 tools/ci_reunir_motor.py --check "
             "--upstream-dir upstream", 1,
             "motor reunido contra manifiesto y clon"),
            ("xlate_tree.py > obj/tree.sha", 1,
             "digest del arbol del traductor"),
            ("CORECLR_*|CCACHE_*|SCCACHE_*|DISTCC_*", 1,
             "profiler .NET y caches de compilador "
             "fuera por entorno"),
            ("csc.rsp", 1,
             "auto-import Roslyn en guardia")))
    _marcas(50, (
            ("TAR_*|ICECC_*", 1,
             "bsdtar/icecream fuera por entorno"),
            ("stdlib_baja = {n.casefold() for n in "
             "stdlib}", 2,
             "sombra stdlib sin caja en workflow x2"),
            ("*.[rR][sS][pP]", 1,
             "paths del push ve csc.rsp de la raiz"),
            ("python3 -B -m unittest discover -s "
             "tools/tests", 1,
             "pruebas locales del port en CI"),
            ("Ran 26 tests in", 1,
             "cuenta exacta de pruebas locales"),
            ('[ "$(dotnet --version)" = "10.0.405" ]', 1,
             "SDK .NET exacto, no solo impreso"),
            ("git ls-files -s -z", 2,
             "forma del checkout en los dos jobs"),
            ("codesign -d --entitlements", 2,
             "entitlements firmados/verificados")))
    _marcas(51, (
            ("CPPFLAGS_*|LDFLAGS_*|OBJCFLAGS_*|"
             "OBJCXXFLAGS_*|PIP_*", 1,
             "flags por target y pip fuera por entorno"),
            ("tools/tests", 6,
             "sombra stdlib/bytecode en tools/tests y "
             "unittest discover"),
            ("VERSION_*|MAKE_MERGEABLE", 1,
             "build settings Xcode en barrido guardia"),
            ("[gG][iI][tT][iI][gG][nN][oO][rR][eE]", 1,
             "paths del push ve .gitignore de la raiz"),
            ("*.[tT][oO][mM][lL]", 2,
             "paths del push ve Cargo.toml de la raiz")))
    _marcas(52, (
            ("HOST_*|ASMFLAGS_*|ASFLAGS_*", 1,
             "flags host/asm por target en la guardia"),
            ("UV_*|NPM_CONFIG_*|YARN_*", 1,
             "index/registry de instaladores en guardia"),
            ("brew.env", 1,
             "config brew.env de usuario en guardia"),
            ("TARGET_*|TARGETED_*|USE_*", 1,
             "build settings Xcode en barrido guardia"),
            ("*.[sS][wW][iI][fF][tT]", 1,
             "paths del push ve Package.swift raiz"),
            ("package.swift", 1,
             "auto-import Package.swift en guardia"),
            ("gnumakefile", 1,
             "auto-import GNUmakefile en guardia")))
    _marcas(53, (
            ("HOST|OUT_DIR|OPT_LEVEL|PROFILE|"
             "NUM_JOBS|DEP_*|MAKE|CTEST_*", 1,
             "env cargo/make/cmake en la guardia"),
            (".curlrc", 1,
             "config .curlrc de usuario en guardia"),
            ("DEVICE_*|UNSTRIPPED_*|OBJECT_*|"
             "DEVELOPMENT_*|COMBINE_*", 1,
             "build settings Xcode en barrido guardia"),
            ("*.[jJ][sS][oO][nN]", 3,
             "paths del push ve package.json raiz"),
            ("package.json", 1,
             "auto-import package.json en guardia"),
            ("build.gradle", 3,
             "auto-import build.gradle en guardia")))
    _marcas(54, (
            ("GOENV|GOTOOLCHAIN|GOWORK", 1,
             "env go/java en la guardia"),
            ("JAVA_OPTS|CLASSPATH", 1,
             "env java en la guardia"),
            (".kube", 1,
             "config .kube de usuario en guardia"),
            ("ALLOW_*|API_*|DEFAULT_*", 1,
             "build settings Xcode en barrido guardia"),
            ("LLDB|PYTHON|PERL", 1,
             "herramientas Xcode en barrido guardia"),
            ("module.bazel", 1,
             "auto-import MODULE.bazel en guardia"),
            ("cargo.toml", 2,
             "auto-import Cargo.toml en guardia"),
            (".nvmrc", 1,
             "auto-import .nvmrc en guardia/paths"),
            (".gemspec", 3,
             "auto-import .gemspec en guardia/paths"),
            (".mvn", 6,
             ".mvn hacia arriba en guardia/paths")))
    _marcas(55, (
            ("CGO_*|GOOS|GOARCH", 1,
             "env go en la guardia"),
            ('-version", "-versions"', 1,
             "auto-import .swift-version en guardia"),
            (".envrc", 1,
             "config usuario .envrc en guardia r60"),
            (".inputrc", 1,
             "config .inputrc de usuario en guardia"),
            ("CMAKE|NINJA", 2,
             "herramientas en barrido Xcode y env r60"),
            (".*[vV][eE][rR][sS][iI][oO][nN]*", 1,
             "paths del push ve .*-version raiz")))
    _marcas(56, (
            ("PYENV_*|RBENV_*", 1,
             "version-managers fuera por entorno"),
            ("build.zig", 2,
             "auto-import zig en guardia"),
            (".config.js", 3,
             "auto-import config JS en guardia"),
            (".zshenv", 1,
             "config .zshenv de usuario en guardia"),
            ("APPLICATION_*|ASSEMBLY_*", 1,
             "build settings Xcode en barrido guardia"),
            ("*.[zZ][iI][gG]", 1,
             "paths del push ve build.zig raiz")))
    _marcas(57, (
            ("RVM_*|SWIFTLY_*|TUIST_*", 1,
             "version-managers/Xcode por entorno"),
            ("compile_flags.txt", 1,
             "auto-import compile_flags/containerfile"),
            (".config/git/config", 2,
             "config git de usuario en guardia"),
            ("ACCOUNT_*|ANIMATION_*", 1,
             "build settings Xcode en barrido guardia"),
            ("barrido_xcode ../build.log", 2,
             "barrido solo en Generar/Compilar"),
            ("*.[eE][dD][nN]", 1,
             "paths del push ve .edn raiz"),
            (".[vV][sS][cC][oO][dD][eE]/**", 1,
             "paths del push ve .vscode raiz")))
    _marcas(58, (
            ("KRB5CCNAME|TCL_*|TK_*", 1,
             "env sin guion bajo que la familia no veia"),
            ("XCODE_VERSION_*|XCODE_PRODUCT_*", 1,
             "build settings Xcode en barrido guardia"),
            ("gradle.properties .browserslist", 1,
             "auto-import gradle/browserslist en guardia"),
            (".wget-hsts|.gitcookies", 1,
             "config de usuario wget/git en guardia"),
            (".*.[cC][fF][gG]", 1,
             "paths del push ve .ansible.cfg raiz"),
            ("*.[pP][rR][oO][pP][eE][rR][tT][iI][eE][sS]", 1,
             "paths del push ve gradle.properties raiz")))
    _marcas(59, (
            ("EXECIGNORE|BASH_LOADABLES_PATH|GOAUTH|GOCACHEPROG", 1,
             "env que ejecuta o secuestra shell/go"),
            ("bunfig.toml .bunfig.toml .condarc", 1,
             "auto-import bunfig/condarc en guardia"),
            (".config/ripgrep/config", 1,
             "config XDG de usuario en guardia"),
            ("EXPANDED_*|BUILT_*|UNLOCALIZED_*", 1,
             "build settings Xcode en barrido guardia"),
            ('"*.*", ".*.*"', 1,
             "paths del push ve raiz con extension"),
            ('".jsonc", ".json5", ".hcl", ".exs"', 1,
             "auto-import jsonc/hcl/exs en guardia")))
    _marcas(60, (
            ("GITHUB_TOKEN|GITHUB_ENTERPRISE_TOKEN", 1,
             "token GitHub por entorno en guardia"),
            ("snakefile doitfile dofile kbuild", 1,
             "auto-import snakefile/doit en guardia"),
            (".config/codex/config.toml", 1,
             "config IA de usuario en guardia"),
            ("ARCH|FULL_PRODUCT_*", 1,
             "build settings Xcode en barrido guardia"),
            ('".[cC][hH][aA][nN][gG][eE][sS][eE][tT]/**"', 1,
             "paths del push ve .changeset raiz"),
            ('".nix", ".lua", ".scala"', 1,
             "auto-import nix/lua/scala en guardia")))
    _marcas(61, (
            ("TAR|ZIP|KOTLINC|HOSTCC", 1,
             "herramientas TAR/ZIP por entorno en guardia"),
            ('"codeowners repo.bazel', 1,
             "auto-import codeowners en guardia"),
            (".bazelrc|.config/bazel/bazelrc", 1,
             "config bazel de usuario en guardia"),
            ('".sourcehut", ".codefresh"', 1,
             "carpetas CI de ancestro en guardia"),
            ("XCTEST_*|WHOLE_MODULE_*", 1,
             "build settings XCTEST en barrido guardia"),
            ('"[cC][oO][dD][eE][oO][wW][nN][eE][rR][sS]"', 1,
             "paths del push ve codeowners raiz")))
    _marcas(62, (
            ("GUNZIP|BUNZIP2|UNXZ", 1,
             "herramientas de archivo por entorno en guardia"),
            ('"codeowners repo.bazel cheffile', 1,
             "auto-import repo.bazel/cheffile en guardia"),
            (".mise.toml|.config/rtx/config.toml", 1,
             "config mise/rtx de usuario en guardia"),
            ('".swiftpm", ".sccache"', 1,
             "carpetas cache de ancestro en guardia"),
            ("BC_*|GREP_*|FIND_*", 1,
             "build settings BC/GREP/FIND en barrido guardia"),
            ('".[sS][wW][iI][fF][tT][pP][mM]/**"', 1,
             "paths del push ve .swiftpm raiz")))
    _marcas(63, (
            ("PS3|HGRCPATH|PSQLRC", 1,
             "env shell/hg/psql en guardia"),
            ('"codeowners repo.bazel cheffile '
             'meson.cross meson.native emakefile', 1,
             "auto-import emakefile en guardia"),
            (".config/turbo/config|.turbo/config", 1,
             "config turbo de usuario en guardia"),
            ('".cache", ".local", ".ollama"', 1,
             "carpetas cache de ancestro en guardia"),
            ("TEE|MV|TR|WC|UNIQ", 1,
             "herramientas TEE/MV en barrido guardia"),
            ('".[cC][aA][cC][hH][eE]/**"', 1,
             "paths del push ve .cache raiz")))
    _marcas(64, (
            ("FCEDIT|HGEDITOR|SVN_EDITOR", 1,
             "env editor en guardia"),
            ('"codeowners repo.bazel cheffile '
             'meson.cross meson.native emakefile '
             'ivy.xml makefile.am configure.ac '
             'taskfile moonfile', 1,
             "auto-import taskfile en guardia"),
            (".config/biome/config|.biome/config", 1,
             "config biome de usuario en guardia"),
            ('".biome", ".eslint", ".prettier"', 1,
             "carpetas lint de ancestro en guardia"),
            ("BIOME|ESLINT|PRETTIER|STYLELINT", 1,
             "herramientas BIOME/ESLINT en barrido guardia"),
            ('".[bB][iI][oO][mM][eE]/**"', 1,
             "paths del push ve .biome raiz")))
    _marcas(65, (
            ("SUDO_EDITOR|SELECTED_EDITOR|SYSTEMD_PAGER", 1,
             "env editor/pager en guardia"),
            ("knip lefthook renovate rspack", 1,
             "auto-import knipfile en guardia"),
            ("lefthook renovate rspack rolldown", 1,
             "config knip de usuario en guardia"),
            ("renovate rspack rolldown parcel", 1,
             "carpetas test de ancestro en guardia"),
            ("rspack rolldown parcel swc", 1,
             "herramientas KNIP/LEFTHOOK en barrido guardia"),
            ('".[kK][nN][iI][pP]/**"', 1,
             "paths del push ve .knip raiz")))
    _marcas(66, (
            ("SSH_ASKPASS|SSH_ASKPASS_REQUIRE|GPG_TTY", 1,
             "env askpass/gpg en guardia"),
            ("syft selenium karma jasmine", 1,
             "auto-import seleniumfile en guardia"),
            ("selenium karma jasmine cucumber", 1,
             "config selenium de usuario en guardia"),
            ("karma jasmine cucumber protractor", 1,
             "carpetas test de ancestro/sufijo en guardia"),
            ("jasmine cucumber protractor testcafe", 1,
             "herramientas SELENIUM/KARMA en barrido guardia"),
            ('".[sS][eE][lL][eE][nN][iI][uU][mM]/**"', 1,
             "paths del push ve .selenium raiz")))
    _marcas(67, (
            ("LESSHISTFILE|LESSEDIT|LESSSECURE", 1,
             "env less/redis/cvs en guardia"),
            ("spectral sinon enzyme tape", 1,
             "auto-import sinonfile en guardia"),
            ("sinon enzyme tape qunit", 1,
             "config sinon de usuario en guardia"),
            ("enzyme tape qunit chromatic", 1,
             "carpetas test de ancestro/sufijo en guardia"),
            ("tape qunit chromatic percy", 1,
             "herramientas SINON/ENZYME en barrido guardia"),
            ('".[sS][iI][nN][oO][nN]/**"', 1,
             "paths del push ve .sinon raiz")))
    _marcas(68, (
            ("PSQL_HISTORY|IRBRC|PRYRC", 1,
             "env historial/rc en guardia"),
            ("veracode istanbul bugsnag rollbar", 1,
             "auto-import istanbulfile en guardia"),
            ("istanbul bugsnag rollbar honeybadger", 1,
             "config istanbul de usuario en guardia"),
            ("bugsnag rollbar honeybadger airbrake", 1,
             "carpetas cobertura de ancestro/sufijo en guardia"),
            ("rollbar honeybadger airbrake raygun", 1,
             "herramientas ISTANBUL/BUGSNAG en barrido guardia"),
            ('".[iI][sS][tT][aA][nN][bB][uU][lL]/**"', 1,
             "paths del push ve .istanbul raiz")))
    _marcas(69, (
            ("GDBHISTFILE|PGPASSFILE|REDISCLI_AUTH", 1,
             "env historial/credenciales en guardia"),
            ("statsig splitio optimizely growthbook", 1,
             "auto-import splitiofile en guardia"),
            ("splitio optimizely growthbook flagsmith", 1,
             "config splitio de usuario en guardia"),
            ("optimizely growthbook flagsmith configcat", 1,
             "carpetas flags de ancestro/sufijo en guardia"),
            ("growthbook flagsmith configcat unleash", 1,
             "herramientas SPLITIO/OPTIMIZELY en barrido guardia"),
            ('".[sS][pP][lL][iI][tT][iI][oO]/**"', 1,
             "paths del push ve .splitio raiz")))
    _marcas(70, (
            ("IPYTHONDIR|JUPYTER_CONFIG_DIR", 1,
             "env config/historial en guardia"),
            ("kameleoon heapio segmentio rudderstack", 1,
             "auto-import heapiofile en guardia"),
            ("heapio segmentio rudderstack snowplow", 1,
             "config heapio de usuario en guardia"),
            ("segmentio rudderstack snowplow matomo", 1,
             "carpetas analitica de ancestro/sufijo en guardia"),
            ("rudderstack snowplow matomo piwik", 1,
             "herramientas HEAPIO/SEGMENTIO en barrido guardia"),
            ('".[hH][eE][aA][pP][iI][oO]/**"', 1,
             "paths del push ve .heapio raiz")))
    _marcas(71, (
            ("SCREENRC|TMUX_TMPDIR|BYOBU_CONFIG_DIR", 1,
             "env config/historial en guardia"),
            ("quantcast umami fathom pirsch", 1,
             "auto-import umamifile en guardia"),
            ("umami fathom pirsch goatcounter", 1,
             "config umami de usuario en guardia"),
            ("fathom pirsch goatcounter ackee", 1,
             "carpetas analitica de ancestro/sufijo en guardia"),
            ("pirsch goatcounter ackee shynet", 1,
             "herramientas UMAMI/FATHOM en barrido guardia"),
            ('".[uU][mM][aA][mM][iI]/**"', 1,
             "paths del push ve .umami raiz")))
    _marcas(72, (
            ("STARSHIP_CONFIG|ZELLIJ_CONFIG_DIR|WEZTERM_CONFIG_FILE", 1,
             "env config de terminal en guardia"),
            ("countly hotjar mouseflow luckyorange", 1,
             "auto-import hotjarfile en guardia"),
            ("hotjar mouseflow luckyorange smartlook", 1,
             "config hotjar de usuario en guardia"),
            ("mouseflow luckyorange smartlook inspectlet", 1,
             "carpetas sesion de ancestro/sufijo en guardia"),
            ("luckyorange smartlook inspectlet crazyegg", 1,
             "herramientas HOTJAR/MOUSEFLOW en barrido guardia"),
            ('".[hH][oO][tT][jJ][aA][rR]/**"', 1,
             "paths del push ve .hotjar raiz")))
    _marcas(73, (
            ("ALACRITTY_*|GHOSTTY_*|FOOT_*", 1,
             "env terminal en guardia"),
            ("survicate trackjs loggly papertrail", 1,
             "auto-import trackjs en guardia"),
            ("trackjs loggly papertrail splunk", 1,
             "config trackjs de usuario en guardia"),
            ("loggly papertrail splunk scalyr", 1,
             "carpetas registro de ancestro/sufijo en guardia"),
            ("papertrail splunk scalyr axiom", 1,
             "herramientas TRACKJS/LOGGLY en barrido guardia"),
            ('".[tT][rR][aA][cC][kK][jJ][sS]/**"', 1,
             "paths del push ve .trackjs raiz")))
    _marcas(74, (
            ("KITTY_*|WEZTERM_*|ZELLIJ_*", 1,
             "env terminal/editor en guardia"),
            ("dynamicyield hubspot marketo pardot", 1,
             "auto-import hubspot en guardia"),
            ("hubspot marketo pardot eloqua", 1,
             "config hubspot de usuario en guardia"),
            ("marketo pardot eloqua braze", 1,
             "carpetas marketing de ancestro/sufijo en guardia"),
            ("pardot eloqua braze iterable", 1,
             "herramientas HUBSPOT/MARKETO en barrido guardia"),
            ('".[hH][uU][bB][sS][pP][oO][tT]/**"', 1,
             "paths del push ve .hubspot raiz")))
    _marcas(75, (
            ("OHMYZSH_*|PREZTO_*|ANTIGEN_*", 1,
             "env shell en guardia"),
            ("moengage intercom zendesk freshdesk", 1,
             "auto-import intercom en guardia"),
            ("intercom zendesk freshdesk helpscout", 1,
             "config intercom de usuario en guardia"),
            ("zendesk freshdesk helpscout chatwoot", 1,
             "carpetas soporte de ancestro/sufijo en guardia"),
            ("freshdesk helpscout chatwoot mailchimp", 1,
             "herramientas INTERCOM/ZENDESK en barrido guardia"),
            ('".[iI][nN][tT][eE][rR][cC][oO][mM]/**"', 1,
             "paths del push ve .intercom raiz")))
    _marcas(76, (
            ("ZOXIDE_*|MCFLY_*|HSTR_*", 1,
             "env shell en guardia"),
            ("activecampaign drift crisp olark", 1,
             "auto-import drift en guardia"),
            ("drift crisp olark smartsupp", 1,
             "config drift de usuario en guardia"),
            ("crisp olark smartsupp livechat", 1,
             "carpetas chat de ancestro/sufijo en guardia"),
            ("olark smartsupp livechat tawkto", 1,
             "herramientas DRIFT/CRISP en barrido guardia"),
            ('".[dD][rR][iI][fF][tT]/**"', 1,
             "paths del push ve .drift raiz")))
    _marcas(77, (
            ("EZA_*|LAZYGIT_*|DUF_*", 1,
             "env shell en guardia"),
            ("groovehq statuspage pagerduty opsgenie", 1,
             "auto-import statuspage en guardia"),
            ("statuspage pagerduty opsgenie victorops", 1,
             "config statuspage de usuario en guardia"),
            ("pagerduty opsgenie victorops xmatter", 1,
             "carpetas incident de ancestro/sufijo en guardia"),
            ("opsgenie victorops xmatter incidentio", 1,
             "herramientas STATUSPAGE/PAGERDUTY en barrido guardia"),
            ('".[sS][tT][aA][tT][uU][sS][pP][aA][gG][eE]/**"', 1,
             "paths del push ve .statuspage raiz")))
    _marcas(78, (
            ("BANDWHICH_*|GREX_*|XPLR_*", 1,
             "env shell en guardia"),
            ("ilert pipedrive closeio freshsales", 1,
             "auto-import pipedrive en guardia"),
            ("pipedrive closeio freshsales zoho", 1,
             "config pipedrive de usuario en guardia"),
            ("closeio freshsales zoho insightly", 1,
             "carpetas CRM de ancestro/sufijo en guardia"),
            ("freshsales zoho insightly nutshell", 1,
             "herramientas PIPEDRIVE/CLOSEIO en barrido guardia"),
            ('".[pP][iI][pP][eE][dD][rR][iI][vV][eE]/**"', 1,
             "paths del push ve .pipedrive raiz")))
    _marcas(79, (
            ("FZF_*|BAT_*|DELTA_*", 1,
             "env shell en guardia"),
            ("capsulecrm gusto rippling deel", 1,
             "auto-import gusto en guardia"),
            ("gusto rippling deel hibob", 1,
             "config gusto de usuario en guardia"),
            ("rippling deel hibob personio", 1,
             "carpetas RRHH de ancestro/sufijo en guardia"),
            ("deel hibob personio factorialhr", 1,
             "herramientas GUSTO/RIPPLING en barrido guardia"),
            ('".[gG][uU][sS][tT][oO]/**"', 1,
             "paths del push ve .gusto raiz")))
    _marcas(80, (
            ("FD_*|SKIM_*|PROCS_*", 1,
             "env shell en guardia"),
            ("bamboohr quickbooks xero freshbooks", 1,
             "auto-import quickbooks en guardia"),
            ("quickbooks xero freshbooks waveapps", 1,
             "config quickbooks de usuario en guardia"),
            ("xero freshbooks waveapps sageintacct", 1,
             "carpetas finanzas de ancestro/sufijo en guardia"),
            ("freshbooks waveapps sageintacct netsuite", 1,
             "herramientas QUICKBOOKS/XERO en barrido guardia"),
            ('".[qQ][uU][iI][cC][kK][bB][oO][oO][kK][sS]/**"', 1,
             "paths del push ve .quickbooks raiz")))
    _marcas(81, (
            ("GOPING_*|TRIPPY_*|CURLIE_*", 1,
             "env shell en guardia"),
            ("relay docusign pandadoc hellosign", 1,
             "auto-import docusign en guardia"),
            ("docusign pandadoc hellosign dropboxsign", 1,
             "config docusign de usuario en guardia"),
            ("pandadoc hellosign dropboxsign adobesign", 1,
             "carpetas legal de ancestro/sufijo en guardia"),
            ("hellosign dropboxsign adobesign signnow", 1,
             "herramientas DOCUSIGN/PANDADOC en barrido guardia"),
            ('".[dD][oO][cC][uU][sS][iI][gG][nN]/**"', 1,
             "paths del push ve .docusign raiz")))
    # Ronda 82: suelos de peso IPA/.app/piezas
    # la IPA pesaba poco; existir no basta).
    _marcas(82, (
            ("suelos_peso = {", 1,
             "suelos de peso por pieza del .app en la IPA"),
            ("peso .app total sin comprimir", 1,
             "inventario de peso del .app impreso en el log"),
            ('"pack/tools.zip", 100000000', 1,
             "suelo tools.zip bundled 100 MB en la IPA (r83)"),
            ('TAM_IPA" -ge 120000000', 1,
             "suelo total IPA bundled 120 MB (r83)"),
            ("dmsh_xlate.a 2000000", 1,
             "suelo NativeAOT dmsh antes de enlazar"),
            ("libpeanuts_kits.a)\" -ge 500000", 1,
             "suelo kits Rust antes de enlazar")))
    # Ronda 83: suelos bundled (tablas shader dentro).
    _marcas(83, (
            ("pack/tools.zip 100000000", 1,
             "suelo tools.zip 100 MB antes de empaquetar"),
            ('"pack": 100000000', 1,
             "suelo carpeta pack/ 100 MB en la IPA"),
            ("len(tnombres) < 2400 or peso_tools < 500000000", 1,
             "interior tools.zip >=2400 entradas/500 MB crudos"),
            ('PESO_APP" -ge 170000000', 1,
             "suelo .app bundled 170 MB"),
            ("sum(peso.values()) < 170000000", 1,
             "suelo .app bundled en el inventario Python"),
            ("forma bundled actual", 1,
             "suelos atados a la forma bundled"),
            ("revertir estos suelos", 1,
             "si se elige remote, revertir suelos bundled")))
    # Ronda 84: cola macOS, log en cancelación, disco.
    _marcas(84, (
            ("disco libre build:", 1,
             "suelo de disco 8 GiB antes de brew/packer"),
            ("disco libre dmsh:", 1,
             "suelo de disco 6 GiB en el job dmsh"),
            ("retention-days: 7", 1,
             "artefacto dmsh 7 días por cola/re-run tardío"),
            ("    timeout-minutes: 180", 2,
             "timeout de job 180 en build y dmsh"),
            ("${{ always() && steps.expurgar-log.outcome "
             "== 'success' }}", 2,
             "log sube tras timeout/cancelación si expurgó")))
    # Ronda 85: interruptores.json generado en CI (tamaño).
    _marcas(85, (
            ("python3 tools/generar_interruptores.py "
             "upstream/peanuts-native", 1,
             "interruptores generados en CI del upstream "
             "fijado, fuera de ci-repo (r85)"),
            ("ios/PeanutsIOS/interruptores.json "
             "ios/PeanutsIOS/standard.ttf", 1,
             "interruptores no vuelve tracked al repo"),
            ("interruptores.json generado no es lista de "
             ">=600", 1,
             "suelo de filas del interruptores generado")))
    # Ronda 86: checkout limpio (find sin audit, pruebas
    # tras reunir motor, cuenta de tests).
    _marcas(86, (
            ('for d in ios tools audit engine; do if [ -d "$d" ]',
             2,
             "find de bytecode no muere sin audit/ en el "
             "checkout limpio de ci-repo (bash -e)"),
            ("Tras Reunir motor (r86)", 1,
             "pruebas locales tras reunir: test_r85 exige "
             "dmsh_chain.h de nxnative, no del checkout"),
            ("Ran 26 tests", 3,
             "cuenta exacta con test_r86_packer")))
    # Ronda 89: amiibo_db.tsv copiada en CI (tamaño ci-repo).
    _marcas(89, (
            ('cp "$AMIIBO_UPSTREAM" '
             "ios/PeanutsIOS/amiibo_db.tsv", 1,
             "amiibo copiada en CI del upstream fijado, "
             "fuera de ci-repo (r89)"),
            ("ios/PeanutsIOS/nintendo_ext.ttf "
             "ios/PeanutsIOS/amiibo_db.tsv", 1,
             "amiibo no vuelve tracked al repo"),
            ("8a19b1b227deccaf8482a68ac33d307cf6ba2e97c0f8ba"
             "66f9a4c9f55ad6a98f", 1,
             "sha256 de amiibo_db.tsv fijado en el "
             "workflow")))
    # Ronda 90: recorte estructural ci-repo (icono/licencias/
    # proyecto generados en CI, host_msl/fuentes fuera del
    # manifiesto, compacto v2) sin cambio de comportamiento.
    _marcas(90, (
            ("python3 tools/generar_icono.py", 1,
             "icono generado en CI con stdlib, fuera de "
             "ci-repo (r90)"),
            ("8a939cc6725b9f50818eab949494571895a719899"
             "ffd6ca655f8baaa4b1ca592", 1,
             "sha256 RGB del icono fijado en el workflow"),
            ("cp LICENSE ios/PeanutsIOS/LICENSE\n", 1,
             "LICENSE de la app copiada de la raíz en CI"),
            ("cp LICENSE-MIT-nxnative "
             "ios/PeanutsIOS/LICENSE-MIT-nxnative", 1,
             "LICENSE-MIT de la app copiada de la raíz en CI"),
            ("python3 tools/generar_proyecto_motor.py 2>&1", 1,
             "project.yml/fuentes generados tras reunir, "
             "fuera de ci-repo (r90)"),
            ("ios/PeanutsIOS/amiibo_db.tsv "
             "ios/PeanutsIOS/Assets.xcassets/"
             "AppIcon.appiconset/AppIcon-1024.png", 1,
             "icono no vuelve tracked al repo"),
            ("ios/project.yml engine/gen/host_msl_gen.h "
             "engine/manifests/fuentes-motor.txt", 1,
             "proyecto/host_msl/fuentes no vuelven tracked")))
    # Ronda 95: recorte estructural ci-repo (nvn_mtl.m viaja
    # como parche U0 generado, lo reconstruye reunir).
    _marcas(95, (
            ("engine/manifests/fuentes-motor.txt "
             "engine/apple/gfx/nvn/nvn_mtl.m", 1,
             "nvn_mtl.m entero no vuelve tracked al repo "
             "(viaja como parche, r95)"),
            ("tools/parches/nvn_mtl.m.parche", 1,
             "parche de nvn_mtl.m nombrado en el workflow "
             "(r95)")))
    # Ronda 97: cuenta de tests con test_r97_packer y
    # entradas de la IPA sin componentes que colisionen al
    # extraer ni nombres disfrazados.
    _marcas(97, (
            ("Ran 26 tests", 3,
             "cuenta exacta con test_r97_packer"),
            ("componente vacío/./.. o bidi en la", 1,
             "entradas IPA sin ./, //, barra invertida ni "
             "invisibles/bidi (r97)")))
    # Ronda 98: cuenta con test_r98_packer (21), OK exacto
    # sin skipped en CI y checkout sin invisibles/bidi.
    _marcas(98, (
            ("Ran 26 tests", 3,
             "cuenta exacta con test_r98_packer"),
            ("sin OK exacto", 1,
             "pruebas locales sin skipped/expectedFailure "
             "en CI (r98)"),
            ("invisibles/bidi en el checkout", 2,
             "checkout sin nombres disfrazados ni no-UTF8 "
             "en los dos jobs (r98)")))
    # Ronda 99: cuenta con test_r99_packer (22) y resumen
    # de pruebas no falsificable por un test que imprime.
    _marcas(99, (
            ("Ran 26 tests", 3,
             "cuenta exacta con test_r99_packer"),
            ("sin OK exacto único", 1,
             "pruebas locales con OK único en CI (r99)"),
            ("líneas test_ del discover", 1,
             "pruebas locales con 22 líneas test_ (r99)")))
    _marcas(100, (
            ("pins node24 (node20 retirado", 1,
             "actions node24 tras retirar node20 (r100)"),
            ("actions/checkout@"
             "3d3c42e5aac5ba805825da76410c181273ba90b1", 3,
             "checkout v7.0.1 node24 x3 (r100)"),
            ("actions/upload-artifact@"
             "cf430e030ddbb5b0abf93d22962f4752f3646cd9", 4,
             "upload-artifact v7.0.2 node24 x4 (r100)"),
            ("actions/cache/restore@"
             "55cc8345863c7cc4c66a329aec7e433d2d1c52a9", 1,
             "cache v6.1.0 node24 restore (r100)"),
            ("actions/download-artifact@"
             "9000827ccba6bdab643e8b6fd33ac0654aef8333", 1,
             "download-artifact v8.0.2 node24 (r100)"),
            ("actions/setup-dotnet@"
             "0f4a354dd5547a28c70b7853dbd95d5b67886e73", 1,
             "setup-dotnet v6.1.0 node24 (r100)"),
            ("Ran 26 tests", 3,
             "cuenta exacta con test_r100_packer (r100)")))
    # Ronda 102 (frente CI/enlazador): identidad símbolo→objeto
    # en el linkmap, DEBIL del shim definidos, weak de
    # embebidos nombrados y marcas ejecutadas también en CI.
    _marcas(102, (
            ("identidad símbolo→objeto (r102)", 1,
             "stubs débiles: el linkmap afirma el objeto que "
             "definió cada símbolo de la lista cerrada (r102)"),
            ("DEBIL del shim Metal definidos", 1,
             "weak_import del shim usados definidos en el "
             "binario final (r102)"),
            ("weak undefined de embebidos (r102)", 1,
             "weak de Mach-O embebidos contados y nombrados, "
             "no saltados en silencio (r102)"),
            ("preparar_ci_repo.py --solo-marcas", 1,
             "marcas de preparar ejecutadas en CI sobre el "
             "checkout (r102)"),
            ("Ran 26 tests", 3,
             "cuenta exacta con test_r102_ci_enlazador "
             "(r102)")))
    timeouts_paso = re.findall(
        r"(?m)^        timeout-minutes: (\d+)$", wf)
    if timeouts_paso != [
            "10", "15", "15", "10", "15", "5", "5", "5",
            "10", "20", "10", "15", "5", "15", "15", "30",
            "30", "10", "30", "15", "60", "15", "10", "20", "10",
            "20", "15", "5", "10", "10",
            "10", "5", "15", "10", "15", "5", "30", "10",
            "40", "40", "10", "20", "40", "5", "15", "5"]:
        problemas_wf.append(
            f"timeouts de paso {timeouts_paso} != los "
            "afirmados por sitio (intercambiar el 60 de "
            "Compilar con un 5 pasaba el rango 1..60)")
    if problemas_wf:
        for p in problemas_wf:
            print(f"ERROR: {p}")
        return 1
    if solo_marcas:
        print("solo-marcas OK: marcas e invariantes del "
              "workflow del checkout (sin tocar el árbol)")
        return 0
    auto_import = AUTO_IMPORTADOS
    permitidos = set((
        "engine/kits/.cargo/config.toml "
        "engine/kits/rust-toolchain.toml "
        "engine/kits/cargo.lock "
        "engine/apple/tools/dmsh_chain.lock "
        ".peanuts-ios.lock .peanuts-secretos-cache "
        "engine/kits/cargo.toml "
        "engine/kits/ios-pack-ffi/cargo.toml "
        "ios/project.yml .github/workflows/ios.yml "
        "audit/solucion-total/nativeaot-ci.yml "
        "ios/peanutsios/catalogo.json "
        "ios/peanutsios/interruptores.json "
        "ios/peanutsios/root_keys.toml "
        "engine/kits/trust/root_keys.toml "
        "ios/peanutsios/assets.xcassets/contents.json "
        "ios/peanutsios/assets.xcassets/"
        "appicon.appiconset/contents.json").split())

    def _auto_import(ruta):
        baja = ruta.replace(os.sep, "/").lower()
        if baja in permitidos:
            return False
        nombre = baja.rsplit("/", 1)[-1]
        return (CARPETAS_SENSIBLES & set(baja.split("/"))
                or nombre in auto_import
                or (nombre.startswith(".")
                    and nombre.endswith(
                        ("-version", "-versions")))
                or nombre.endswith(
                    (".globalconfig",
                     ".config.js", ".config.cjs",
                     ".config.mjs", ".config.ts",
                     ".runtimeconfig.template.json",
                     ".props", ".targets",
                     ".gemspec", ".podspec",
                     ".fsproj", ".vbproj",
                     ".vcxproj",
                     ".lock", ".resolved", ".locked",
                     ".scm", ".edn", ".clj", ".mill",
                     ".gn", ".options", ".conf",
                     ".rb", ".nims", ".gemset",
                     ".vars", ".private",
                     ".config.json", ".config.yaml",
                     ".config.yml", ".config.toml",
                     ".opam", ".cabal", ".nimble",
                     ".hxml", ".ipkg", ".agda-lib",
                     ".asd", ".tf", ".neon",
                     ".xml.dist", ".neon.dist",
                     ".jsonc", ".json5", ".hcl", ".exs",
                     ".sbt", ".gradle", ".kts",
                     ".config.mts", ".config.cts",
                     ".conf.py", ".nix", ".lua", ".scala",
                     ".kt", ".groovy", ".properties",
                     ".mk", ".rules", ".rego", ".dhall",
                     ".jsonnet", ".libsonnet", ".kdl",
                     ".ron", ".hjson", ".cson", ".tfvars",
                     ".json", ".toml", ".yaml", ".yml",
                     ".sln", ".slnx", ".xcconfig",
                     ".pbxproj", ".xcscheme",
                     ".xcworkspacedata", ".xcsettings",
                     ".xcuserstate", ".xcplayground",
                     ".playground", ".ninja",
                     ".conf.js", ".conf.cjs",
                     ".conf.mjs", ".conf.ts",
                     ".dockerfile", ".containerfile",
                     ".modulemap", ".apinotes",
                     ".pcm", ".swiftmodule",
                     ".swiftinterface", ".gyp",
                     ".gypi", ".cmake", ".pyx",
                     ".pxd", ".zon", ".sc", ".just",
                     ".hocon", ".cfg", ".ini",
                     ".knip", ".lefthook", ".renovate", ".rspack", ".rolldown", ".parcel", ".swc", ".vitest", ".jest", ".trivy", ".grype", ".syft", ".selenium", ".karma", ".jasmine", ".cucumber", ".protractor", ".testcafe", ".nightwatch", ".wdio", ".kustomize", ".helmfile", ".goreleaser", ".spectral", ".sinon", ".enzyme", ".tape", ".qunit", ".chromatic", ".percy", ".backstop", ".happo", ".argos", ".codacy", ".qodana", ".veracode", ".istanbul", ".bugsnag", ".rollbar", ".honeybadger", ".airbrake", ".raygun", ".logrocket", ".fullstory", ".amplitude", ".mixpanel", ".launchdarkly", ".statsig", ".splitio", ".optimizely", ".growthbook", ".flagsmith", ".configcat", ".unleash", ".flipt", ".devcycle", ".eppo", ".vwo", ".abtasty", ".kameleoon", ".heapio", ".segmentio", ".rudderstack", ".snowplow", ".matomo", ".piwik", ".clicky", ".chartbeat", ".parsely", ".comscore", ".nielsen", ".quantcast", ".umami", ".fathom", ".pirsch", ".goatcounter", ".ackee", ".shynet", ".tinylytics", ".webalizer", ".awstats", ".simpleanalytics", ".counterdev", ".countly", ".hotjar", ".mouseflow", ".luckyorange", ".smartlook", ".inspectlet", ".crazyegg", ".sessioncam", ".quantummetric", ".contentsquare", ".medallia", ".qualtrics", ".survicate", ".trackjs", ".loggly", ".papertrail", ".splunk", ".scalyr", ".axiom", ".betterstack", ".highlight", ".openreplay", ".mparticle", ".tealium", ".dynamicyield", ".hubspot", ".marketo", ".pardot", ".eloqua", ".braze", ".iterable", ".customerio", ".onesignal", ".pushwoosh", ".airship", ".clevertap", ".moengage", ".intercom", ".zendesk", ".freshdesk", ".helpscout", ".chatwoot", ".mailchimp", ".sendgrid", ".mailgun", ".postmark", ".sparkpost", ".klaviyo", ".activecampaign", ".drift", ".crisp", ".olark", ".smartsupp", ".livechat", ".tawkto", ".gosquared", ".userlike", ".helpshift", ".kayako", ".deskpro", ".groovehq", ".statuspage", ".pagerduty", ".opsgenie", ".victorops", ".xmatter", ".incidentio", ".rootly", ".firehydrant", ".blameless", ".alertops", ".squadcast", ".ilert", ".pipedrive", ".closeio", ".freshsales", ".zoho", ".insightly", ".nutshell", ".sugarcrm", ".vtenext", ".odoo", ".erpnext", ".attio", ".capsulecrm", ".gusto", ".rippling", ".deel", ".hibob", ".personio", ".factorialhr", ".workable", ".greenhouse", ".leverhq", ".ashbyhq", ".smartrecruiters", ".bamboohr", ".quickbooks", ".xero", ".freshbooks", ".waveapps", ".sageintacct", ".netsuite", ".dynamics365", ".sapconcur", ".expensify", ".ramp", ".brex", ".relay", ".docusign", ".pandadoc", ".hellosign", ".dropboxsign", ".adobesign", ".signnow", ".eversign", ".rightsignature", ".signaturit", ".yousign", ".scrivle", ".anvilapi"))
                or (nombre.endswith(("ignore", "rc"))
                    and nombre != ".gitignore")
                or nombre.startswith((
                    "dockerfile.", "containerfile.",
                     "gatsby-", "procfile.",
                    ".eslintrc.", ".prettierrc.",
                    ".babelrc.", ".stylelintrc.",
                    ".mocharc.", ".nycrc.",
                    ".postcssrc.", ".commitlintrc.",
                    ".releaserc.", ".markdownlint.",
                    ".textlintrc.", ".lighthouserc."))
                or "/.github/actions/" in baja
                or baja.startswith(".github/actions/")
                or (nombre.endswith(".csproj")
                    and baja not in (
                        "engine/traductor/"
                        "dmsh_xlate_ios.csproj",
                        "engine/apple/tools/dmsh_xlate/"
                        "dmsh_xlate.csproj"))
                or baja.endswith(("/.cargo/config",
                                  "/.cargo/config.toml"))
                # XcodeGen también lee spec .yaml/.json
                or baja in ("ios/project.yaml", "ios/project.json")
                # Cargo autodisubre build.rs en la raíz del
                or (baja.startswith("engine/kits/")
                    and not baja.startswith(
                        "engine/kits/vendor/")
                    and nombre == "build.rs")
                or baja.endswith("/.config/dotnet-tools.json")
                or baja == ".config/dotnet-tools.json"
                or baja.endswith((
                    "/.mvn/maven.config",
                    "/.mvn/jvm.config",
                    "/.mvn/extensions.xml",
                    "/.mvn/wrapper/"
                    "maven-wrapper.properties",
                    "/.bundle/config",
                    "/gradle/wrapper/gradle-wrapper.properties"))
                or baja in (".mvn/maven.config",
                            ".mvn/jvm.config",
                            ".mvn/extensions.xml",
                            ".mvn/wrapper/"
                            "maven-wrapper.properties",
                            ".bundle/config",
                            "gradle/wrapper/gradle-wrapper.properties")
                or (nombre == "cargo.toml"
                    and baja not in (
                        "engine/kits/cargo.toml",
                        "engine/kits/ios-pack-ffi/"
                        "cargo.toml")
                    and not baja.startswith(
                        "engine/kits/vendor/"))
                or baja.endswith(
                    ("/.cargo/credentials",
                     "/.cargo/credentials.toml"))
                or baja in (".cargo/credentials",
                            ".cargo/credentials.toml"))

    sospechosos = []
    for base in ("ios", "tools", "audit", ".github"):
        for dp, dn, fn in os.walk(
                base, onerror=_walk_error_preparar):
            sospechosos += [os.path.join(dp, n) for n in dn + fn
                            if _auto_import(os.path.join(dp, n))]
    # Raíz y ancestros del csproj/cargo: no suben
    for carpeta in ("", "engine", "engine/traductor"):
        if os.path.isdir(carpeta or "."):
            sospechosos += [os.path.join(carpeta, n)
                            for n in os.listdir(carpeta or ".")
                            if _auto_import(os.path.join(carpeta, n))]
            for anidado in (".cargo/config",
                            ".cargo/config.toml",
                            ".config/dotnet-tools.json",
                            ".mvn/maven.config",
                            ".mvn/jvm.config",
                            ".mvn/extensions.xml",
                            ".mvn/wrapper/"
                            "maven-wrapper.properties",
                            ".bundle/config",
                            "gradle/wrapper/gradle-wrapper.properties",
                            ".vscode/tasks.json",
                            ".vscode/settings.json",
                            ".vscode/launch.json",
                            ".devcontainer/devcontainer.json",
                            ".circleci/config.yml",
                            ".changeset/config.json",
                            ".moon/workspace.yml",
                            ".mise/config.toml",
                            ".zed/tasks.json",
                            ".zed/settings.json",
                            ".husky/pre-commit",
                            ".storybook/main.js",
                            ".idea/workspace.xml",
                            ".gitlab/ci/config.yml",
                            ".forgejo/workflows/ci.yml",
                            ".gitea/workflows/ci.yml"):
                ruta_a = os.path.join(carpeta, anidado)
                if os.path.lexists(ruta_a):
                    sospechosos.append(ruta_a)
    mapa_temprano, _destinos = manifiesto()
    sospechosos += [r for r in mapa_temprano if _auto_import(r)]
    sospechosos += [n for n in os.listdir(".")
                    if n.casefold() in (".gitattributes",
                                        ".gitmodules")]
    sospechosos += [r for r in mapa_temprano
                    if r.rsplit("/", 1)[-1].casefold() in
                    (".gitattributes", ".gitmodules", ".git",
                     ".gitignore")]
    stdlib = set(getattr(sys, "stdlib_module_names", ())) | {
        "sitecustomize", "usercustomize"}
    stdlib_baja = {n.casefold() for n in stdlib}
    for carpeta in ("", "ios", "tools", "tools/tests",
                    "engine/traductor",
                    "engine/apple/tools", "engine/kits"):
        if not os.path.isdir(carpeta or "."):
            continue
        for nombre in os.listdir(carpeta or "."):
            ruta = os.path.join(carpeta, nombre)
            baja = nombre.casefold()
            base = baja.split(".")[0]
            if base in stdlib_baja and (
                    baja == base + ".py"
                    or (baja.startswith(base + ".")
                        and baja.endswith((".so", ".pyd")))
                    or (os.path.isdir(ruta) and any(
                        e.casefold() == "__init__.py"
                        for e in os.listdir(ruta)))):
                sospechosos.append(ruta)
    if sospechosos:
        for ruta in sorted(set(sospechosos)):
            print(f"ERROR: configuración auto-importada no "
                  f"admitida: {ruta} (una herramienta la leería "
                  "sin pasar por este frente)")
        return 1
    # Staging: antes se borraba ci-repo/ entero antes de validar
    staging = os.path.join(
        RAIZ, f".ci-repo.tmp-{os.getpid()}-"
              f"{uuid.uuid4().hex[:8]}")
    mapa_propios, destinos = manifiesto()
    lista_propios = sorted(mapa_propios)
    dot_propios = [rel for rel in lista_propios
                   if rel != "engine/kits/.cargo/config.toml"
                   and any(parte.startswith(".")
                           for parte in rel.split("/"))]
    if dot_propios:
        for rel in dot_propios:
            print(f"ERROR: dotfile propio en la subida: {rel} "
                  "(solo se admite engine/kits/.cargo/"
                  "config.toml)")
        return 1
    # Parcheado (r95): destino propio en el manifiesto y parche
    # solo generado en ci-repo; un parche local sería una segunda
    # copia que puede caducar sin que nadie la mire.
    for _destino, _info in PARCHES.items():
        if _destino not in mapa_propios:
            print(f"ERROR: parcheado {_destino} no es propio en "
                  "el manifiesto (regenera el manifiesto o quita "
                  "su entrada de PARCHES en ci_reunir_motor.py)")
            return 1
        if os.path.lexists(os.path.join(RAIZ, _info["parche"])):
            print(f"ERROR: parche local {_info['parche']} "
                  "presente: solo vive generado en ci-repo/ "
                  "(bórralo; preparar lo regenera desde engine/ "
                  "y la base upstream fijada)")
            return 1
    # Archivo de engine/ fuera del manifiesto
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    from ci_reunir_motor import (archivos_engine,
                                 symlinks_carpeta_engine)
    extras = [rel for rel in archivos_engine() if rel not in destinos]
    extras += [f"{rel} (symlink de carpeta)"
               for rel in symlinks_carpeta_engine()]
    if extras:
        for rel in extras:
            print(f"ERROR: en engine/ pero no en el manifiesto: {rel} "
                  "(regenera el manifiesto o quítalo; si es propio "
                  "nuevo, sin esto no subiría)")
        return 1
    # Deriva silenciosa (CI #23)
    deriva = []
    for ruta, digest in mapa_propios.items():
        local = os.path.join(RAIZ, ruta)
        if os.path.islink(local):
            deriva.append(f"propio es symlink (no se sigue): {ruta}")
        elif not os.path.isfile(local):
            deriva.append(f"propio ausente en local: {ruta}")
        elif sha256(local) != digest:
            deriva.append(f"propio local != manifiesto: {ruta} "
                          f"(local {sha256(local)[:12]}…, "
                          f"manifiesto {digest[:12]}…); regenera el "
                          "manifiesto y sube también este archivo")
    if deriva:
        for e in deriva:
            print("ERROR:", e)
        return 1
    copiar = []
    excluidos_audit = 0
    excluidos_generados = excluidos_opcionales = 0
    for base in ("ios", "tools", "audit", ".github"):
        for dp, dn, fn in os.walk(
                base, onerror=_walk_error_preparar):
            # Artefactos locales de build
            for d in dn:
                if os.path.islink(os.path.join(dp, d)):
                    print(f"ERROR: symlink de carpeta no admitido en "
                          f"la subida: {os.path.join(dp, d)}")
                    return 1
            # build/Payload/.xcodeproj solo son artefactos bajo
            dn[:] = [d for d in dn
                     if d.casefold() != "__pycache__"
                     and not (dp == "ios" and (
                         d.casefold().endswith(".xcodeproj")
                         or d.casefold() in ("build", "payload")))
                     and not (dp == "ios/PeanutsIOS"
                              and d.casefold() == "pack")]
            for nombre in fn:
                ruta = os.path.join(dp, nombre)
                # Un symlink se copiaría siguiendo su destino,
                if os.path.islink(ruta):
                    print(f"ERROR: symlink no admitido en la subida: "
                          f"{os.path.relpath(ruta, RAIZ)}")
                    return 1
                if not os.path.isfile(ruta):
                    # FIFO/socket/dispositivo: getsize da 0 y
                    print(f"ERROR: no regular en la subida: "
                          f"{os.path.relpath(ruta, RAIZ)}")
                    return 1
                # PeanutsIOS.entitlements lo genera xcodegen de
                rel_copia = os.path.relpath(ruta, RAIZ)
                if base == "audit":
                    excluidos_audit += 1
                elif rel_copia.casefold() in (
                        "ios/peanutsios/catalogo.json",
                        "ios/peanutsios/interruptores.json",
                        "ios/peanutsios/amiibo_db.tsv",
                        "ios/peanutsios/standard.ttf",
                        # r90: icono/licencias/project.yml los
                        # genera/copia CI; en local se afirman
                        # abajo (hash/identidad/deriva).
                        "ios/peanutsios/assets.xcassets/"
                        "appicon.appiconset/appicon-1024.png",
                        "ios/peanutsios/license",
                        "ios/peanutsios/license-mit-nxnative",
                        "ios/project.yml"):
                    excluidos_generados += 1
                elif rel_copia.casefold() in (
                        "ios/peanutsios/controller-art.txt",
                        "ios/peanutsios/nintendo_ext.ttf"):
                    # Generados en CI (r83): no suben.
                    excluidos_opcionales += 1
                elif nombre.casefold() != ".ds_store" \
                        and not nombre.casefold().endswith(
                            ".ipa.sha256") \
                        and rel_copia.casefold() not in (
                            "ios/peanutsios/"
                            "peanutsios.entitlements",
                            # Artefacto en forma de archivo
                            "ios/build", "ios/payload",
                            "ios/peanutsios/pack") \
                        and not (dp == "ios"
                                 and nombre.casefold().endswith(
                                     ".xcodeproj")):
                    copiar.append(rel_copia)
    # Parcheado (r95): el entero no sube; sube su parche
    # generado (abajo, como el manifiesto compacto).
    copiar += [rel for rel in lista_propios if rel not in PARCHES]
    copiar += [info["parche"] for info in PARCHES.values()]
    # Sin duplicados y sin colisión de mayúsculas/Unicode
    vistos, copiar_unico = {}, []
    for rel in sorted(copiar):
        if rel in vistos.values():
            continue
        clave = unicodedata.normalize("NFC", rel).casefold()
        if clave in vistos:
            print(f"ERROR: colisión de mayúsculas/Unicode: {rel} y "
                  f"{vistos[clave]}")
            return 1
        if any(c in rel for c in "*?[]\\") or any(
                parte.endswith((" ", "."))
                for parte in rel.split("/")):
            print(f"ERROR: ruta no negable literal en "
                  f".gitignore (glob/espacio/punto final): {rel}")
            return 1
        _no_subible = _ruta_no_subible(rel)
        if _no_subible:
            print(f"ERROR: {_no_subible}")
            return 1
        vistos[clave] = rel
        copiar_unico.append(rel)
    if excluidos_generados != 8:
        print(f"ERROR: generados en CI locales "
              f"({excluidos_generados} != 8; faltan o sobran "
              "catalogo/interruptores/amiibo/standard/icono/"
              "licencias/project.yml en ios/)")
        return 1
    if sha256(FUENTE) != FUENTE_SHA256:
        print("ERROR: standard.ttf local != fuente del "
              "upstream fijado (sha256)")
        return 1
    if not os.path.isfile(AMIIBO) \
            or sha256(AMIIBO) != AMIIBO_SHA256:
        print("ERROR: amiibo_db.tsv local != upstream "
              "fijado (sha256); se copia en CI, no se edita")
        return 1
    # controller-art local = upstream fijado
    # regenera en CI, sin sha exacto).
    ruta_arte = "ios/PeanutsIOS/controller-art.txt"
    if os.path.lexists(ruta_arte) and (
            os.path.islink(ruta_arte)
            or not os.path.isfile(ruta_arte)
            or sha256(ruta_arte) != ARTE_SHA256):
        print(f"ERROR: {ruta_arte} local != upstream fijado "
              "(sha256); se copia en CI, no se edita")
        return 1
    # r90: lo generado en CI se afirma en local antes de subir
    # (la deriva que antes cazaba el --check de CI sobre lo
    # commiteado la caza ahora preparar; CI genera y afirma).
    if os.path.islink(ICONO) or not os.path.isfile(ICONO):
        print(f"ERROR: icono local ausente/symlink: {ICONO} "
              "(regenera con tools/generar_icono.py)")
        return 1
    import struct as _struct
    import zlib as _zlib
    # r119-3: read() sin tope y decompress sin max_length:
    # un icono plantado enorme (o un IDAT que expande a
    # GB) se cargaba/descomprimia entero antes de caer
    # por el sha fijado. El real son ~150 KB y el raw
    # exacto 1024*3073.
    try:
        with open(ICONO, "rb") as _f_icono:
            _datos_icono = _f_icono.read((4 << 20) + 1)
    except OSError:
        _datos_icono = b""
    if len(_datos_icono) > (4 << 20):
        print(f"ERROR: icono local de mas de 4 MiB: {ICONO} "
              "(regenera con tools/generar_icono.py)")
        return 1
    _idat, _pos, _fin = b"", 8, False
    while _pos + 8 <= len(_datos_icono):
        _tam = _struct.unpack(
            ">I", _datos_icono[_pos:_pos + 4])[0]
        _tipo = _datos_icono[_pos + 4:_pos + 8]
        if _tipo not in (b"IHDR", b"IDAT", b"IEND") \
                or _pos + 12 + _tam > len(_datos_icono) \
                or _struct.unpack(
                    ">I", _datos_icono[
                        _pos + 8 + _tam:_pos + 12 + _tam])[0] != \
                _zlib.crc32(_datos_icono[
                    _pos + 4:_pos + 8 + _tam]) & 0xFFFFFFFF:
            break
        if _tipo == b"IDAT":
            _idat += _datos_icono[_pos + 8:_pos + 8 + _tam]
        _pos += 12 + _tam
        if _tipo == b"IEND":
            _fin = True
            break
    try:
        # decompressobj: zlib.decompress no admite
        # max_length (su segundo posicional es wbits).
        _raw = _zlib.decompressobj().decompress(
            _idat, 1024 * 3073 + 1) if _fin else b""  # r119-3
    except _zlib.error:
        _raw = b""
    _rgb = b"".join(
        _raw[i + 1:i + 1 + 3072]
        for i in range(0, len(_raw), 3073)) \
        if len(_raw) == 1024 * 3073 and all(
            _raw[i] == 0 for i in range(0, len(_raw), 3073)) \
        else b""
    if not _datos_icono.startswith(b"\x89PNG\r\n\x1a\n") \
            or len(_datos_icono) < 29 \
            or _struct.unpack(">IIBBBBB", _datos_icono[16:29]) \
            != (1024, 1024, 8, 2, 0, 0, 0) \
            or _pos != len(_datos_icono) \
            or hashlib.sha256(_rgb).hexdigest() \
            != ICONO_RGB_SHA256:
        print("ERROR: icono local != generado por "
              "tools/generar_icono.py (sha256 RGB fijado); "
              "regenera, no se edita a mano")
        return 1
    for _copia, _origen in (
            ("ios/PeanutsIOS/LICENSE", "engine/peanuts/LICENSE"),
            ("ios/PeanutsIOS/LICENSE-MIT-nxnative",
             "engine/apple/LICENSE")):
        if os.path.islink(_copia) or not os.path.isfile(_copia) \
                or sha256(_copia) != sha256(_origen):
            print(f"ERROR: {_copia} local != {_origen} "
                  "(en CI se copia de la raíz; no se edita)")
            return 1
    try:
        import generar_proyecto_motor as _gpm
        _fs = _gpm.fuentes()
        _gpm.comprobar_cabeceras(_fs)
        _gpm.comprobar_app()
        _esperado = {
            "ios/project.yml": _gpm.project_yml(_fs),
            "engine/manifests/fuentes-motor.txt":
                _gpm.manifiesto(_fs)}
    except SystemExit as _e:
        print(f"ERROR: generar_proyecto_motor: {_e}")
        return 1
    for _ruta, _contenido in _esperado.items():
        # r119-4: open().read() sin tope ni red: un
        # project.yml/fuentes-motor plantado enorme se
        # cargaba entero y uno no UTF-8/ilegible entre el
        # isfile y la lectura era traceback.
        if os.path.islink(_ruta) or not os.path.isfile(_ruta) \
                or _leer_texto_acotado(
                    _ruta, MAX_BYTES) != _contenido:
            print(f"ERROR: {_ruta} local caducado (en CI se "
                  "genera tras reunir; regenera con "
                  "tools/generar_proyecto_motor.py)")
            return 1
    from ci_reunir_motor import (_componente_symlink,
                                 aplicar_parche,
                                 compactar_manifiesto,
                                 generar_parche, leer_manifiesto)
    filas_manifiesto = leer_manifiesto()
    manifiesto_compacto = compactar_manifiesto(
        filas_manifiesto).encode("utf-8")
    # Parche generado (r95): desde el propio local (ya afirmado
    # contra el manifiesto) y la base del clon upstream/ fijado;
    # se autoverifica reconstruyendo el propio byte a byte. Sin
    # clon o con base de otro commit se para nombrándolo, no se
    # sube un parche contra una base que CI no tendrá.
    parches_generados = {}
    for _destino, _info in PARCHES.items():
        _base_rel = os.path.join("upstream", _info["repo"],
                                 _info["origen"])
        if _componente_symlink(
                os.path.join(RAIZ, "upstream", _info["repo"]),
                _info["origen"]) \
                or not os.path.isfile(
                    os.path.join(RAIZ, _base_rel)):
            print(f"ERROR: falta la base del parche "
                  f"{_base_rel} (clona el upstream fijado en "
                  "upstream/ para preparar)")
            return 1
        if sha256(os.path.join(RAIZ, _base_rel)) \
                != _info["base_sha256"]:
            print(f"ERROR: base del parche {_base_rel} != "
                  "sha256 fijado en PARCHES (¿clon en otro "
                  "commit?; si el upstream fijado cambió, "
                  "actualiza base_sha256 en ci_reunir_motor.py)")
            return 1
        try:
            # newline="" (r96): sin él, base/propio CRLF se
            # leían traducidos a LF, el parche generado y la
            # autoverificación casaban entre sí en LF y CI
            # reconstruía otro archivo (hash del manifiesto
            # distinto): preparar verde, reunir rojo.
            # r120-1: read() sin tope de base/propio: un
            # propio plantado enorme se cargaba entero
            # (y generar_parche lo duplicaba) antes del
            # tope de subida. Acotado a MAX_BYTES.
            _texto_base = _leer_texto_acotado(
                os.path.join(RAIZ, _base_rel),
                MAX_BYTES, newline="")
            _texto_propio = _leer_texto_acotado(
                os.path.join(RAIZ, _destino),
                MAX_BYTES, newline="")
            if _texto_base is None or _texto_propio is None:
                raise ValueError(
                    "base/propio ilegible, no UTF-8 o de "
                    f"mas de {MAX_BYTES} bytes")
            _parche = generar_parche(
                _destino, _texto_base, _texto_propio)
            if aplicar_parche(_destino, _texto_base, _parche) \
                    != _texto_propio:
                raise ValueError(
                    "el parche generado no reconstruye el propio")
        except (OSError, UnicodeDecodeError, ValueError) as _e:
            print(f"ERROR: parche de {_destino}: {_e}")
            return 1
        _datos_parche = _parche.encode("utf-8")
        if len(_datos_parche) >= len(_texto_propio.encode()):
            print(f"ERROR: parche de {_destino} "
                  f"({len(_datos_parche)} bytes) no libera "
                  "frente al entero; el recorte r95 ya no vale "
                  "para este archivo")
            return 1
        parches_generados[_info["parche"]] = _datos_parche
    # Tamaño antes de copiar: un archivo enorme suelto en
    total_previo = 0
    for rel in copiar_unico:
        tam = len(manifiesto_compacto) \
            if rel == "tools/motor-origenes.tsv" \
            else len(parches_generados[rel]) \
            if rel in parches_generados \
            else os.path.getsize(os.path.join(RAIZ, rel))
        total_previo += tam
        if tam > MAX_BYTES or total_previo > MAX_BYTES:
            print(f"ERROR: {rel} hace superar el límite de "
                  f"{MAX_BYTES} bytes de la subida "
                  f"(archivo {tam}, acumulado {total_previo})")
            return 1
    # Licencias de la raíz: se copiaban de engine/ sin mirar su
    for origen in ("engine/peanuts/LICENSE", "engine/peanuts/NOTICE",
                   "engine/apple/LICENSE"):
        ruta = os.path.join(RAIZ, origen)
        if os.path.islink(ruta) or not os.path.isfile(ruta):
            print(f"ERROR: licencia ausente o symlink: {origen}")
            return 1
        if os.path.getsize(ruta) > MAX_BYTES:
            print(f"ERROR: licencia enorme: {origen}")
            return 1
        if sha256(ruta) != destinos.get(origen):
            print(f"ERROR: licencia local != manifiesto: {origen} "
                  "(regenera el manifiesto o restaura el original)")
            return 1
    os.makedirs(staging)
    # Si este preparar muere a mitad, el staging no queda
    # huérfano (r87); tras el intercambio la ruta ya no existe
    # y el rmtree de salida es un no-op.
    import atexit
    atexit.register(shutil.rmtree, staging,
                    ignore_errors=True)
    for rel in copiar_unico:
        destino = os.path.join(staging, rel)
        os.makedirs(os.path.dirname(destino), exist_ok=True)
        if rel == "tools/motor-origenes.tsv":
            with open(destino, "wb") as f:
                f.write(manifiesto_compacto)
            shutil.copymode(os.path.join(RAIZ, rel), destino)
        elif rel in parches_generados:
            with open(destino, "wb") as f:
                f.write(parches_generados[rel])
            os.chmod(destino, 0o644)
        else:
            shutil.copyfile(os.path.join(RAIZ, rel), destino)
            # copyfile pierde el bit ejecutable
            shutil.copymode(os.path.join(RAIZ, rel), destino)
    # Licencias en la raíz (textos íntegros de los originales)
    for origen, nombre in (
            (os.path.join("engine", "peanuts", "LICENSE"), "LICENSE"),
            (os.path.join("engine", "peanuts", "NOTICE"), "NOTICE"),
            (os.path.join("engine", "apple", "LICENSE"),
             "LICENSE-MIT-nxnative")):
        if os.path.islink(os.path.join(RAIZ, origen)):
            print(f"ERROR: licencia es symlink: {origen}")
            _rmtree_o_aviso(staging, "el staging descartado")
            return 1
        shutil.copyfile(os.path.join(RAIZ, origen),
                        os.path.join(staging, nombre))
        shutil.copymode(os.path.join(RAIZ, origen),
                        os.path.join(staging, nombre))
    with open(os.path.join(staging, "README.md"), "w", encoding="utf-8",
              newline="\n") as f:
        f.write(README)
    with open(os.path.join(staging, ".gitignore"), "w", encoding="utf-8",
              newline="\n") as f:
        f.write(gitignore(lista_propios))

    # Verificación: conteo, tamaño, UTF-8, binarios, secretos, juegos.
    archivos, total, errores = [], 0, _Errores()  # r121-3
    cache_secretos = _cache_secretos_leer()
    limpios_secretos, aciertos_secretos = set(), 0
    barridos_secretos = 0
    for dp, dn, fn in os.walk(
            staging, onerror=_walk_error_preparar):
        # Recheck sobre lo copiado (r97): la forma afirmada al
        # principio (.github exacto, sin dotfiles/parciales/
        # auto-importados) y las marcas del workflow/guardia
        # se leyeron antes de copiar; un cambio entre medias
        # —otro frente en paralelo— subía sin afirmar. El
        # staging es lo que viaja: se reafirma aquí.
        for nombre_d in dn:
            ruta_d = os.path.join(dp, nombre_d)
            if os.path.islink(ruta_d) \
                    or not os.listdir(ruta_d):
                errores.append(
                    "carpeta symlink/vacía en ci-repo/: "
                    f"{os.path.relpath(ruta_d, staging)}")
        for nombre in fn:
            ruta = os.path.join(dp, nombre)
            rel = os.path.relpath(ruta, staging)
            # r119-5: read() sin tope ni red sobre el
            # staging ya copiado: un archivo cambiado por
            # uno enorme (o un FIFO, que bloquea al abrir)
            # entre la copia y este barrido se cargaba
            # entero o colgaba preparar, pese al tope
            # previo de la subida. O_NONBLOCK + regular +
            # tope MAX_BYTES, como _origen_igual.
            try:
                _fd_d = os.open(
                    ruta, os.O_RDONLY
                    | getattr(os, "O_NOFOLLOW", 0)
                    | getattr(os, "O_NONBLOCK", 0))
                try:
                    if not stat.S_ISREG(
                            os.fstat(_fd_d).st_mode):
                        raise OSError("no regular")
                    _trozos_d, _total_d = [], 0
                    while _total_d <= MAX_BYTES:
                        _trozo_d = os.read(
                            _fd_d, min(1 << 20,
                                       MAX_BYTES + 1
                                       - _total_d))
                        if not _trozo_d:
                            break
                        _total_d += len(_trozo_d)
                        _trozos_d.append(_trozo_d)
                    datos = (b"".join(_trozos_d)
                             if _total_d <= MAX_BYTES
                             else None)
                finally:
                    os.close(_fd_d)
            except OSError as _e_d:
                errores.append(
                    f"ilegible en ci-repo/: {rel} "
                    f"({_e_d.strerror or _e_d})")
                archivos.append(rel)
                continue
            if datos is None:
                errores.append(
                    f"de mas de {MAX_BYTES} bytes en "
                    f"ci-repo/: {rel}")
                archivos.append(rel)
                total += MAX_BYTES + 1
                continue
            archivos.append(rel)
            total += len(datos)
            _no_subible = _ruta_no_subible(rel)
            if _no_subible:
                errores.append(_no_subible)
            if _auto_import(rel):
                errores.append(
                    "configuración auto-importada en "
                    f"ci-repo/: {rel}")
            if SECRETOS.search(rel):
                errores.append(f"posible secreto en el nombre: {rel}")
            if any(ord(c) < 32 or ord(c) == 127 for c in rel):
                errores.append(
                    f"nombre con caracteres de control: {rel!r}")
            _baja = nombre.lower()
            _prefijos = [_baja[:_i] for _i, _c in
                         enumerate(_baja) if _c == "."] + [_baja]
            if rel.lower().endswith(PROHIBIDOS) \
                    or CARPETAS_SENSIBLES & set(
                        rel.lower().split("/")) \
                    or any(_p in NOMBRES_PROHIBIDOS
                           or _p.endswith(PROHIBIDOS)
                           or _p.startswith(".env.")
                           or _p.startswith(
                               PREFIJOS_SENSIBLES)
                           or "-secret." in _p
                           or "_secret." in _p
                           or (_p.endswith(
                               ("_history", "_hist",
                                ".history"))
                               and not _baja.endswith(
                                   (".h", ".hh", ".hpp",
                                    ".hxx", ".inc", ".inl",
                                    ".c", ".cc", ".cpp",
                                    ".cxx", ".m", ".mm",
                                    ".swift", ".py", ".rs",
                                    ".metal")))
                           or _p.startswith(
                               ("sessionstore",
                                "recovery.jsonlz4"))
                           for _p in _prefijos):
                errores.append(f"juego/clave prohibido: {rel}")
                continue
            if rel == ICONO:
                errores.append(
                    f"icono en ci-repo/ (r90: se genera en CI, "
                    f"sin binarios en la subida): {rel}")
                continue
            if rel == FUENTE:
                if hashlib.sha256(datos).hexdigest() != FUENTE_SHA256:
                    errores.append("standard.ttf != fuente del upstream "
                                   f"fijado (sha256): {rel}")
                continue
            try:
                texto = datos.decode("utf-8")
            except UnicodeDecodeError:
                errores.append(f"no UTF-8/binario: {rel}")
                continue
            if "\x00" in texto:
                errores.append(f"binario (NUL): {rel}")
            digest = hashlib.sha256(datos).hexdigest()
            if digest in cache_secretos:
                aciertos_secretos += 1
                limpios_secretos.add(digest)
            else:
                # Contar archivos, no hashes: con duplicados
                # salia «-3 barridos» (r88).
                barridos_secretos += 1
                if SECRETOS.search(texto):
                    errores.append(f"posible secreto: {rel}")
                else:
                    limpios_secretos.add(digest)
    # Workflow/guardia copiados = los validados por marcas
    # (r97): si cambiaron entre la lectura inicial y la
    # copia, el staging lleva otra cosa que la afirmada.
    for _rel_v, _texto_v in (
            (".github/workflows/ios.yml", wf),
            ("tools/guardia_ci.sh", guardia)):
        _copia_v = os.path.join(staging, _rel_v)
        if not _bytes_igual_acotado(
                _copia_v, _texto_v.encode("utf-8")):  # r120-2
            errores.append(
                f"{_rel_v} en ci-repo/ != validado por "
                "marcas (¿cambió durante preparar?)")
    for ruta, digest in mapa_propios.items():
        if ruta in PARCHES:
            # Parcheado (r95): el entero no debe estar; el
            # parche sí, idéntico al generado y autoverificado.
            if os.path.lexists(os.path.join(staging, ruta)):
                errores.append(
                    f"parcheado entero en ci-repo/: {ruta}")
            _parche_rel = PARCHES[ruta]["parche"]
            _copia_parche = os.path.join(staging, _parche_rel)
            if not _bytes_igual_acotado(
                    _copia_parche,
                    parches_generados[_parche_rel]):  # r120-2
                errores.append(
                    f"parche en ci-repo/ != generado: "
                    f"{_parche_rel}")
            continue
        copia = os.path.join(staging, ruta)
        if not os.path.isfile(copia) or sha256(copia) != digest:
            errores.append(f"propio en ci-repo/ != manifiesto: {ruta}")
    # Carrera con frentes en paralelo (r99): solo el
    # workflow/guardia y los propios se reafirmaban tras
    # copiar; un ios/tools editado mientras copyfile lo
    # leía subía rasgado o en una versión que nadie vio,
    # con los secretos ya barridos sobre esa copia. Se
    # rehashea cada fuente copiada contra su staging
    # (manifiesto/parche son generados y ya se afirman
    # arriba; las licencias raíz viajan con otro nombre).
    _pares_copia = [(rel, rel) for rel in copiar_unico
                    if rel != "tools/motor-origenes.tsv"
                    and rel not in parches_generados]
    _pares_copia += [("engine/peanuts/LICENSE", "LICENSE"),
                     ("engine/peanuts/NOTICE", "NOTICE"),
                     ("engine/apple/LICENSE",
                      "LICENSE-MIT-nxnative")]
    for _origen_c, _rel_c in _pares_copia:
        _fuente_c = os.path.join(RAIZ, _origen_c)
        _copia_c = os.path.join(staging, _rel_c)
        try:
            _igual_c = os.path.isfile(_fuente_c) \
                and not os.path.islink(_fuente_c) \
                and os.path.isfile(_copia_c) \
                and sha256(_fuente_c) == sha256(_copia_c) \
                and bool(os.stat(_fuente_c).st_mode & 0o111) \
                == bool(os.stat(_copia_c).st_mode & 0o111)
        except OSError:
            _igual_c = False
        if not _igual_c:
            errores.append(
                f"{_rel_c} en ci-repo/ != fuente local "
                f"(¿cambió durante preparar? reintenta "
                f"sin frentes editando el árbol)")
    try:
        if leer_manifiesto(os.path.join(
                staging, "tools/motor-origenes.tsv")) \
                != filas_manifiesto:
            errores.append("manifiesto compacto en ci-repo/ "
                           "!= manifiesto local")
    except SystemExit as e:
        errores.append(f"manifiesto compacto ilegible: {e}")
    if len(archivos) > MAX_ARCHIVOS:
        errores.append(f"{len(archivos)} archivos > {MAX_ARCHIVOS}")
    if total > MAX_BYTES:
        errores.append(f"{total} bytes > {MAX_BYTES}")
    _cache_secretos_guardar(limpios_secretos)
    for e in errores[:100]:  # r121-3
        print("ERROR:", str(e)[:300])
    if errores.total > 100:
        print(f"ERROR: ... y {errores.total - 100} "
              f"errores mas (total {errores.total})")
    print(f"ci-repo/: {len(archivos)} archivos, {total} bytes "
          f"({total / 1048576:.2f} MiB) de máx. {MAX_ARCHIVOS} archivos / "
          f"16 MiB; propios de engine/: {len(lista_propios)}")
    print(f"audit/: {excluidos_audit} en local, no suben; "
          "catalogo/interruptores/amiibo/standard/arte/ext/"
          "icono/licencias/project/fuentes/host_msl "
          "se generan en CI; manifiesto compacto "
          f"{len(manifiesto_compacto)} bytes; parche nvn_mtl.m "
          f"{sum(len(d) for d in parches_generados.values())} "
          "bytes (entero fuera, r95); secretos: "
          f"{aciertos_secretos} en caché, "
          f"{barridos_secretos} barridos")
    if errores:
        _rmtree_o_aviso(staging, "el staging descartado")
        print("ci-repo/ anterior intacto (staging descartado)")
        return 1
    for _dp, _dn, _fn in os.walk(
            staging, topdown=False,
            onerror=_walk_error_preparar):
        for _n in _fn + _dn:
            _fd = os.open(os.path.join(_dp, _n), os.O_RDONLY)
            try:
                os.fsync(_fd)
            finally:
                os.close(_fd)
    _fd = os.open(staging, os.O_RDONLY)
    try:
        os.fsync(_fd)
    finally:
        os.close(_fd)
    if check:
        diferencias = []
        if os.path.islink(DESTINO) or not os.path.isdir(DESTINO):
            diferencias.append("ci-repo/ ausente o no es carpeta")
            en_destino = {}
        else:
            en_destino = {}
            for dp, dn, fn in os.walk(
                    DESTINO, onerror=_walk_error_preparar):
                # r95: os.walk pone un symlink de carpeta en
                # dn y no desciende: sin esto, --check daba OK
                # con un enlace a fuera (o una carpeta vacia)
                # dentro de ci-repo, y la subida por conector
                # podia seguirlo o llevarse lo que no se afirmo.
                for nombre in dn:
                    ruta_d = os.path.join(dp, nombre)
                    rel_d = os.path.relpath(ruta_d, DESTINO)
                    if os.path.islink(ruta_d):
                        diferencias.append(
                            f"symlink de carpeta en "
                            f"ci-repo/: {rel_d}")
                    elif not os.listdir(ruta_d):
                        diferencias.append(
                            f"carpeta vacia en ci-repo/: "
                            f"{rel_d}")
                for nombre in fn:
                    ruta = os.path.join(dp, nombre)
                    rel = os.path.relpath(ruta, DESTINO)
                    en_destino[rel] = ruta
                    if os.path.islink(ruta) or not os.path.isfile(ruta):
                        diferencias.append(
                            f"no regular en ci-repo/: {rel}")
        en_staging = set(archivos)
        for rel in sorted(en_staging - set(en_destino)):
            diferencias.append(f"falta en ci-repo/: {rel}")
        for rel in sorted(set(en_destino) - en_staging):
            diferencias.append(f"sobra en ci-repo/: {rel}")
        for rel in sorted(en_staging & set(en_destino)):
            if os.path.isfile(en_destino[rel]) and \
                    not os.path.islink(en_destino[rel]) and \
                    sha256(os.path.join(staging, rel)) != \
                    sha256(en_destino[rel]):
                diferencias.append(f"difiere en ci-repo/: {rel}")
            if os.path.isfile(en_destino[rel]) and \
                    not os.path.islink(en_destino[rel]) and \
                    bool(os.stat(os.path.join(
                        staging, rel)).st_mode & 0o111) != \
                    bool(os.stat(en_destino[rel]).st_mode
                         & 0o111):
                diferencias.append(
                    f"modo ejecutable difiere en ci-repo/: {rel}")
        _rmtree_o_aviso(staging, "el staging descartado")
        for d in diferencias[:20]:
            print("ERROR check:", d)
        if len(diferencias) > 20:
            print(f"ERROR check: … y {len(diferencias) - 20} "
                  "diferencias más")
        if diferencias:
            print(f"check: ci-repo/ != lo que se subiría "
                  f"({len(diferencias)} diferencias; ci-repo/ "
                  "intacto, sin regenerar)")
            return 1
        print("check OK: ci-repo/ = lo que se subiría "
              "(sin regenerar)")
        return 0
    # Intercambio sin destruir el anterior antes de tiempo
    viejo = None
    if os.path.lexists(DESTINO):
        viejo = os.path.join(
            RAIZ, f".ci-repo.old-{os.getpid()}-"
                  f"{uuid.uuid4().hex[:8]}")
        os.replace(DESTINO, viejo)
        _fd_ap = os.open(RAIZ, os.O_RDONLY)
        try:
            os.fsync(_fd_ap)
        finally:
            os.close(_fd_ap)
    try:
        os.replace(staging, DESTINO)
        _fd_nuevo = os.open(RAIZ, os.O_RDONLY)
        try:
            os.fsync(_fd_nuevo)
        finally:
            os.close(_fd_nuevo)
    except OSError:
        if viejo is not None \
                and not os.path.lexists(DESTINO):
            os.replace(viejo, DESTINO)
            _fd_rec = os.open(RAIZ, os.O_RDONLY)
            try:
                os.fsync(_fd_rec)
            finally:
                os.close(_fd_rec)
        raise
    if viejo is not None:
        if os.path.isdir(viejo) \
                and not os.path.islink(viejo):
            _rmtree_o_aviso(viejo, "el ci-repo anterior")
        elif os.path.lexists(viejo):
            os.unlink(viejo)
    _fd_raiz = os.open(RAIZ, os.O_RDONLY)
    try:
        os.fsync(_fd_raiz)
    finally:
        os.close(_fd_raiz)
    return 0


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if argv in (["-h"], ["--help"]):
        print(__doc__)
        return 0
    if argv not in ([], ["--check"], ["--solo-marcas"]):
        print("uso: python3 tools/preparar_ci_repo.py "
              "[--check|--solo-marcas]", file=sys.stderr)
        return 2
    # Cerrojo tambien en --check (r88): sin archivo de
    # cerrojo no bloqueaba nada y su limpieza de staging
    # borraba el .ci-repo.tmp-* de un preparar en marcha.
    # --solo-marcas no crea cerrojo ni toca el árbol (CI).
    _bloquear(crear=argv != ["--solo-marcas"])
    return _main(check=argv == ["--check"],
                 solo_marcas=argv == ["--solo-marcas"])


if __name__ == "__main__":
    sys.exit(main())
