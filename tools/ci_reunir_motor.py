#!/usr/bin/env python3
"""Reúne engine/ en CI desde los upstream fijados (tanda 7).

El repo lleva solo código nuestro; el resto de engine/ (66 MB) no
cabe en la subida (máx. 2000 archivos / 16 MiB). En CI se clonan los
upstream fijados abajo y este script copia según motor-origenes.tsv
(destino, repo, origen, sha256) verificando cada hash; los «propio»
solo se verifican, salvo el parcheado de PARCHES (r95, recorte
ci-repo): nvn_mtl.m viaja como parche U0 en tools/parches/ y aquí
se reconstruye desde la base upstream fijada, verificando el hash
de la base y el hash final del manifiesto. También copia
controller-art.txt del upstream fijado a la raíz del bundle (no
viaja en ci-repo). Manifiesto local
legible; el que sube va compacto sin pérdida y leer_manifiesto
acepta ambas formas con la misma validación, nunca mezcladas.

Uso:
    python3 tools/ci_reunir_motor.py                 # reunir (CI)
    python3 tools/ci_reunir_motor.py --check         # sin red: compara
        engine/ actual contra el manifiesto y fuentes-motor.txt
    python3 tools/ci_reunir_motor.py --check --upstream-dir upstream
        además verifica que cada origen existe en el clon local con
        el hash fijado
    python3 tools/ci_reunir_motor.py --generar-manifiesto
        regenera motor-origenes.tsv casando engine/ contra upstream/
        por sha256 (solo al actualizar el motor; revisar el diff)

Origen fijado (el árbol del que se copió engine/ en la tanda 5):
  - Peanuts Native v0.2.3-1 (VERSION 0.2.3), commit posterior a la
    release solo de catálogo: 075173975b2d06fda1cf72c465c8d3d70d5a3538
    https://github.com/igawa6/peanuts-native
  - nxnative: 67b5e6d21c2100f9362bf4fde9692e05b6276059
    https://github.com/seedds/nxnative
"""
import argparse
import base64
import difflib
import hashlib
import os
import re
import shutil
import sys
import tempfile
import unicodedata
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from empaquetar_tools_ios import CARPETAS_SENSIBLES  # noqa: E402

RAIZ = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MANIFIESTO = os.path.join(RAIZ, "tools", "motor-origenes.tsv")
FUENTES = os.path.join(RAIZ, "engine", "manifests", "fuentes-motor.txt")

_BLOQUEO = None

# r121-2/6/7: errores de comprobar sin tope de guardado
# ni de impresion (millones de archivos fuera de
# manifiesto inundaban RAM y log), y reprs enteros de
# lineas de parche (hasta 16 MiB) y campos de manifiesto
# (hasta 8192) en los errores. Guardar 1000, imprimir
# 100 y acotar cada repr a 80.
def _corto(texto):
    # r122-2: repr() se construia entero (linea de parche
    # de 16 MiB) antes de cortar a 80: cortar la fuente
    # antes del repr, no el repr despues.
    if isinstance(texto, (str, bytes)):
        texto = texto[:100]
    elif isinstance(texto, (list, tuple)):
        texto = [str(x)[:40] for x in texto[:5]]
    texto = repr(texto)
    return texto if len(texto) <= 82 else texto[:80] + "..."

class _Errores(list):
    def __init__(self):
        super().__init__()
        self.total = 0
    def append(self, e):
        # r122-2: gemelo de r122-1, tamano guardado.
        self.total += 1
        if len(self) < 1000:
            e = str(e)
            super().append(e if len(e) <= 300
                           else e[:300] + "...")

def _imprimir_errores(errores):
    for e in errores[:100]:
        print("ERROR:", str(e)[:300])
    _total = getattr(errores, "total", len(errores))
    if _total > 100:
        print(f"ERROR: ... y {_total - 100} errores mas "
              f"(total {_total})")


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
    # r115-2: _BLOQUEO solo tras flock con exito; asignado
    # antes, un OSError de flock (ENOLCK, EINTR...) dejaba
    # _BLOQUEO puesto y la siguiente llamada retornaba en
    # la guarda inicial sin cerrojo alguno.
    try:
        _fh = os.fdopen(fd, "r+")
    except OSError as e:
        os.close(fd)
        raise SystemExit(
            f"cerrojo {ruta} no utilizable: "
            f"{e.strerror or e}")
    try:
        fcntl.flock(_fh, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        # Gemelo del de preparar (r86/r87): sin aviso, un
        # frente en paralelo colgaba mudo minutos.
        print("esperando cerrojo .peanuts-ios.lock "
              "(otro preparar/generar en marcha)...",
              file=sys.stderr, flush=True)
        try:
            fcntl.flock(_fh, fcntl.LOCK_EX)
        except OSError as e:
            _fh.close()
            raise SystemExit(
                f"cerrojo {ruta} no bloqueable: "
                f"{e.strerror or e}")
    except OSError as e:
        _fh.close()
        raise SystemExit(
            f"cerrojo {ruta} no bloqueable: "
            f"{e.strerror or e}")
    _BLOQUEO = _fh

REPOS = {
    "peanuts-native": {
        "url": "https://github.com/igawa6/peanuts-native",
        "commit": "075173975b2d06fda1cf72c465c8d3d70d5a3538",
        "nota": "Peanuts Native v0.2.3-1 (VERSION 0.2.3)",
    },
    "nxnative": {
        "url": "https://github.com/seedds/nxnative",
        "commit": "67b5e6d21c2100f9362bf4fde9692e05b6276059",
        "nota": "mitad Apple/Metal",
    },
}

# Auto-imports canonicos (r56)
AUTO_IMPORTADOS = frozenset((
    ".bazelversion .buckconfig .buckroot .clang-tidy .editorconfig .env "
    ".flake8 .formatter.exs .gitattributes .gitmodules .globalconfig "
    ".justfile .pnpmfile.cjs .prototools .rspec .swiftformat "
    "ansible.cfg appfile brewfile buck build build.bazel build.gradle "
    "build.gradle.kts build.sbt build.sc build.xml build.zig "
    "build.zig.zon cabal.project capfile cartfile conanfile.py "
    "conanfile.txt conftest.py csc.rsp deno.jsonc directory.build.props "
    "directory.build.rsp directory.build.targets "
    "directory.packages.props directory.solution.props "
    "directory.solution.rsp directory.solution.targets dockerfile "
    "dub.sdl dune-project earthfile fastfile flake.nix fsc.rsp gemfile "
    "gnumakefile go.mod go.work gradle-wrapper.properties guardfile "
    "gymfile jenkinsfile justfile matchfile meson.build mintfile "
    "mix.exs module.bazel mypy.ini noxfile.py nuget.config "
    "package.swift packages.config phpunit.xml pipfile pluginfile "
    "pnpmfile.cjs podfile pom.xml premake5.lua project.swift pytest.ini "
    "rakefile rebar.config rust-toolchain scanfile sconscript "
    "sconstruct settings.gradle settings.gradle.kts setup.cfg setup.py "
    "shell.nix targets terragrunt.hcl thorfile tiltfile tox.ini "
    "tuist.swift vagrantfile vbc.rsp workspace workspace.bazel "
    "workspace.swift wscript xmake.lua .clang-format .clangd .nvim.lua "
    ".ycm_extra_conf.py compile_flags.txt containerfile browserslist "
    ".flowconfig .watchmanconfig .gclient meson_options.txt "
    "premake4.lua dune-workspace .ocamlformat lean-toolchain "
    "lakefile.lean .mypy.ini pylintrc .isort.cfg manifest.in "
    "wrangler.jsonc procfile .buildpacks .ruby-gemset .rbenv-vars "
    ".simplecov steepfile .credo.exs nim.cfg v.mod _coqproject "
    ".vale.ini vale.ini .yamllint .gitlint .tflint.hcl default.nix "
    "home.nix devenv.nix .mailmap .git-blame-ignore-revs "
    ".fossil-settings .project .classpath .tern-project .tern-config "
    ".plzconfig build.plz .style.yapf bun.lockb .terraform.lock.hcl "
    ".env.local .env.production .env.development .env.test .env.staging "
    ".env.ci "
    "gradle.properties .browserslist .ansible.cfg .ccls .cquery go.sum go.work.sum requirements.txt constraints.txt .factorypath .buildpath .merlin .ktlint checkstyle.xml pmd.xml spotbugs.xml psalm.xml .php-cs-fixer.php .dialyzer_ignore.exs "
    "bunfig.toml .bunfig.toml .condarc deliverfile snapfile berksfile puppetfile saltfile caskfile dune mlproject .replit v.sum fabfile.py dodo.py dangerfile "
    "snakefile doitfile dofile kbuild kconfig pants bazelisk tool-versions .volta .snyk .ghci sonar-project.properties cabal.config encrypted_data_bag_secret build.scala build.kt build.groovy erlang.mk .nanorc .psqlrc .sqliterc .duckdbrc .mongorc.js .irbrc .pryrc "
    "codeowners repo.bazel cheffile meson.cross meson.native emakefile ivy.xml makefile.am configure.ac taskfile moonfile knipfile lefthookfile renovatefile rspackfile rolldownfile parcelfile swcfile vitestfile jestfile trivyfile grypefile syftfile seleniumfile karmafile jasminefile cucumberfile protractorfile testcafefile nightwatchfile wdiofile kustomizefile helmfilefile goreleaserfile spectralfile sinonfile enzymefile tapefile qunitfile chromaticfile percyfile backstopfile happofile argosfile codacyfile qodanafile veracodefile istanbulfile bugsnagfile rollbarfile honeybadgerfile airbrakefile raygunfile logrocketfile fullstoryfile amplitudefile mixpanelfile launchdarklyfile statsigfile splitiofile optimizelyfile growthbookfile flagsmithfile configcatfile unleashfile fliptfile devcyclefile eppofile vwofile abtastyfile kameleoonfile heapiofile segmentiofile rudderstackfile snowplowfile matomofile piwikfile clickyfile chartbeatfile parselyfile comscorefile nielsenfile quantcastfile umamifile fathomfile pirschfile goatcounterfile ackeefile shynetfile tinylyticsfile webalizerfile awstatsfile simpleanalyticsfile counterdevfile countlyfile hotjarfile mouseflowfile luckyorangefile smartlookfile inspectletfile crazyeggfile sessioncamfile quantummetricfile contentsquarefile medalliafile qualtricsfile survicatefile trackjsfile logglyfile papertrailfile splunkfile scalyrfile axiomfile betterstackfile highlightfile openreplayfile mparticlefile tealiumfile dynamicyieldfile hubspotfile marketofile pardotfile eloquafile brazefile iterablefile customeriofile onesignalfile pushwooshfile airshipfile clevertapfile moengagefile intercomfile zendeskfile freshdeskfile helpscoutfile chatwootfile mailchimpfile sendgridfile mailgunfile postmarkfile sparkpostfile klaviyofile activecampaignfile driftfile crispfile olarkfile smartsuppfile livechatfile tawktofile gosquaredfile userlikefile helpshiftfile kayakofile deskprofile groovehqfile statuspagefile pagerdutyfile opsgeniefile victoropsfile xmatterfile incidentiofile rootlyfile firehydrantfile blamelessfile alertopsfile squadcastfile ilertfile pipedrivefile closeiofile freshsalesfile zohofile insightlyfile nutshellfile sugarcrmfile vtenextfile odoofile erpnextfile attiofile capsulecrmfile gustofile ripplingfile deelfile hibobfile personiofile factorialhrfile workablefile greenhousefile leverhqfile ashbyhqfile smartrecruitersfile bamboohrfile quickbooksfile xerofile freshbooksfile waveappsfile sageintacctfile netsuitefile dynamics365file sapconcurfile expensifyfile rampfile brexfile relayfile docusignfile pandadocfile hellosignfile dropboxsignfile adobesignfile signnowfile eversignfile rightsignaturefile signaturitfile yousignfile scrivlefile anvilapifile "
    ).split())


def sha256(ruta):
    m = hashlib.sha256()
    with open(ruta, "rb") as f:
        for trozo in iter(lambda: f.read(1 << 20), b""):
            m.update(trozo)
    return m.hexdigest()


def _sha_o_none(ruta):
    # r114-7: ver comprobar; None nunca casa con un digest.
    try:
        return sha256(ruta)
    except OSError:
        return None


def _copymode_sin_especiales(fuente, destino):
    # r115-4: copymode copiaba setuid/setgid/sticky del
    # origen upstream al arbol engine/ y el manifiesto
    # afirma contenido por hash, no el modo: un origen
    # 4755 producia un archivo setuid sin que ninguna
    # puerta lo nombrara. Bits especiales = error con
    # el origen nombrado; el resto del modo, exacto.
    modo = os.stat(fuente).st_mode & 0o7777
    if modo & 0o7000:
        raise SystemExit(
            f"origen con bits setuid/setgid/sticky: "
            f"{fuente} modo {modo:o}")
    os.chmod(destino, modo)


# Arte de mandos (r83): raíz del bundle, fuera de ci-repo
# (328.106 B). CI lo copia del upstream fijado con sha antes de
# xcodegen; comprobar lo exige con --upstream-dir.
ARTE_ORIGEN = "app/src/main/assets/controller-art.txt"
ARTE_DESTINO = "ios/PeanutsIOS/controller-art.txt"
ARTE_SHA256 = ("a09b4b72386a2e0a7d2cac6f3eed15a0b7050f9a6ed28420"
               "01713f947399c530")


def _arte_error(upstream_dir, exigir_destino):
    base = os.path.join(RAIZ, upstream_dir, "peanuts-native")
    fuente = os.path.join(base, ARTE_ORIGEN)
    destino = os.path.join(RAIZ, ARTE_DESTINO)
    if _componente_symlink(base, ARTE_ORIGEN):
        return f"symlink en upstream: {ARTE_ORIGEN}"
    # r112-9: ilegible entre el isfile y el sha256 era
    # traceback en vez del error que esta funcion devuelve.
    try:
        _sha_fuente = sha256(fuente) \
            if os.path.isfile(fuente) else None
    except OSError:
        _sha_fuente = None
    if _sha_fuente != ARTE_SHA256:
        return f"falta o difiere en upstream: {ARTE_ORIGEN}"
    if _componente_symlink(RAIZ, ARTE_DESTINO):
        return f"symlink en destino: {ARTE_DESTINO}"
    if exigir_destino:
        try:
            _sha_destino = sha256(destino) \
                if os.path.isfile(destino) else None
        except OSError:
            _sha_destino = None
        if _sha_destino != ARTE_SHA256:
            return (f"falta o difiere tras reunir: "
                    f"{ARTE_DESTINO}")


# Propio parcheado (r95, recorte estructural ci-repo): el propio
# más grande (nvn_mtl.m, 3,46 MB) difiere de su base upstream en
# solo ~110 KB de diff U0; entero hacía superar los 16 MiB de la
# subida y las rondas siguientes no cabían. Viaja como parche en
# tools/parches/ (generado por preparar_ci_repo.py desde engine/ y
# la base local, nunca a mano: así no caduca al editar el motor) y
# reunir lo reconstruye en CI. Doble red: sha256 de la base fijado
# aquí y sha256 final del manifiesto; cualquier deriva para en
# seco. Extensión .parche, no .patch: .patch/.diff son extensiones
# sensibles y preparar las prohíbe en la subida. Al actualizar el
# commit upstream hay que actualizar base_sha256 (preparar/reunir
# lo nombran si no casa). El destino sigue «propio» en el
# manifiesto: en local el archivo existe entero y se verifica
# como siempre; el parche solo vive en ci-repo.
PARCHES = {
    "engine/apple/gfx/nvn/nvn_mtl.m": {
        "repo": "nxnative",
        "origen": "dm/gfx/nvn/nvn_mtl.m",
        "parche": "tools/parches/nvn_mtl.m.parche",
        "base_sha256": ("3dbc6ce7b49becfbe57425bcdfbae04d5ebcc437"
                        "03687fb5896307909f7d62be"),
    },
}


def _cabecera_parche(destino):
    info = PARCHES[destino]
    return [
        "# Parche generado por tools/preparar_ci_repo.py "
        "(r95, recorte ci-repo); no editar a mano",
        f"# base: {info['repo']} {info['origen']} "
        f"sha256 {info['base_sha256']}",
        f"# destino: {destino} (propio; sha256 final en "
        "tools/motor-origenes.tsv)",
    ]


def _lineas_parche(texto, que):
    # Solo \n como separador: splitlines() también partiría por
    # \f/\v/\x85 y el parche dejaría de ser byte a byte.
    if not texto.endswith("\n") or "\x00" in texto:
        raise ValueError(
            f"{que} sin salto de línea final o con NUL: el "
            "parche U0 exige texto acabado en \\n")
    return texto.split("\n")[:-1]


def generar_parche(destino, base, propio):
    """Diff U0 canónico base -> propio, con cabecera fijada."""
    info = PARCHES[destino]
    a = _lineas_parche(base, f"base {info['origen']}")
    b = _lineas_parche(propio, f"propio {destino}")
    if a == b:
        raise ValueError(
            f"{destino} idéntico a su base upstream: ya no es "
            "propio parcheado (regenera el manifiesto y quita "
            "su entrada de PARCHES)")
    diff = difflib.unified_diff(
        a, b, fromfile=f"a/{info['origen']}",
        tofile=f"b/{destino}", n=0, lineterm="")
    return "\n".join(_cabecera_parche(destino) + list(diff)) + "\n"


def aplicar_parche(destino, base, parche):
    """Aplica el parche U0 canónico; ValueError si no casa.

    Estricto a propósito (solo acepta lo que generar_parche
    emite): cabecera exacta, hunks sin contexto, líneas borradas
    idénticas a la base en su posición y cuentas exactas. Sin
    contexto no hay «casi»: o reconstruye el propio o para.
    """
    info = PARCHES[destino]
    a = _lineas_parche(base, f"base {info['origen']}")
    lineas = _lineas_parche(parche, f"parche {info['parche']}")
    cabecera = _cabecera_parche(destino) + [
        f"--- a/{info['origen']}", f"+++ b/{destino}"]
    if lineas[:len(cabecera)] != cabecera:
        raise ValueError(
            f"parche {info['parche']}: cabecera no canónica "
            "(¿editado a mano o de otra base/destino?)")
    i = len(cabecera)
    cursor = 0
    salida = []
    hunks = 0
    while i < len(lineas):
        # r113-4: forma canonica que emite generar_parche
        # (sin ceros a la izquierda ni miles de digitos):
        # «-001,01» se aceptaba pese a lo estricto, y un
        # numero de 5000 digitos reventaba en int().
        m = re.fullmatch(
            r"@@ -(0|[1-9][0-9]{0,9})"
            r"(?:,(0|[1-9][0-9]{0,9}))? "
            r"\+(0|[1-9][0-9]{0,9})"
            r"(?:,(0|[1-9][0-9]{0,9}))? @@",
            lineas[i])
        if not m:
            raise ValueError(
                f"parche {info['parche']} línea {i + 1}: "
                f"hunk no válido {_corto(lineas[i])}")  # r121-6
        # r114-2: difflib omite la cuenta 1 («@@ -2 +2 @@»);
        # la forma explicita «-2,1 +2,1» se aceptaba pese a
        # «solo lo que generar_parche emite» (r113-4 cerro
        # ceros a la izquierda y numeros enormes, no esta).
        if m.group(2) == "1" or m.group(4) == "1":
            raise ValueError(
                f"parche {info['parche']} línea {i + 1}: "
                f"cuenta 1 explicita no canonica "
                f"{_corto(lineas[i])}")  # r121-6
        i += 1
        hunks += 1
        ini_base = int(m.group(1))
        n_base = int(m.group(2)) if m.group(2) else 1
        ini_nuevo = int(m.group(3))
        n_nuevo = int(m.group(4)) if m.group(4) else 1
        if n_base == 0 and n_nuevo == 0:
            raise ValueError(
                f"parche {info['parche']} hunk {hunks}: vacío")
        # U0: con cuenta 0 el inicio es la línea anterior al
        # punto de inserción; con cuenta >0, la primera línea.
        pos = ini_base - 1 if n_base else ini_base
        pos_nuevo = ini_nuevo - 1 if n_nuevo else ini_nuevo
        if not cursor <= pos <= len(a) \
                or pos + n_base > len(a) \
                or pos_nuevo != len(salida) + (pos - cursor):
            raise ValueError(
                f"parche {info['parche']} hunk {hunks}: "
                f"posición -{ini_base},{n_base} "
                f"+{ini_nuevo},{n_nuevo} fuera de la base o "
                "desordenada")
        salida += a[cursor:pos]
        cursor = pos
        if i + n_base + n_nuevo > len(lineas):
            raise ValueError(
                f"parche {info['parche']} hunk {hunks}: "
                "truncado")
        borradas = lineas[i:i + n_base]
        i += n_base
        if borradas != ["-" + linea
                        for linea in a[cursor:cursor + n_base]]:
            raise ValueError(
                f"parche {info['parche']} hunk {hunks}: las "
                "líneas borradas no casan con la base "
                "(¿base de otro commit?)")
        cursor += n_base
        anadidas = lineas[i:i + n_nuevo]
        i += n_nuevo
        if any(not linea.startswith("+") for linea in anadidas):
            raise ValueError(
                f"parche {info['parche']} hunk {hunks}: "
                "línea añadida sin «+»")
        salida += [linea[1:] for linea in anadidas]
    if not hunks:
        raise ValueError(
            f"parche {info['parche']}: sin hunks (¿truncado?)")
    salida += a[cursor:]
    return "\n".join(salida) + "\n" if salida else ""


def _reconstruir_parcheado(destino, upstream_dir, digest):
    """(bytes, None) si base+parche reconstruyen el propio con
    el hash del manifiesto; (None, error) si no."""
    info = PARCHES[destino]
    base = os.path.join(RAIZ, upstream_dir, info["repo"],
                        info["origen"])
    parche = os.path.join(RAIZ, info["parche"])
    if _componente_symlink(
            os.path.join(RAIZ, upstream_dir, info["repo"]),
            info["origen"]):
        return None, (f"symlink en la base del parche: "
                      f"{info['repo']}:{info['origen']}")
    if _componente_symlink(RAIZ, info["parche"]):
        return None, f"symlink en el parche: {info['parche']}"
    if not os.path.isfile(base):
        return None, (f"falta la base del parche: "
                      f"{info['repo']}:{info['origen']} "
                      f"(¿clon en {upstream_dir}/?)")
    # r114-7: ilegible entre el isfile y el sha256 era
    # traceback, no el error que esta funcion devuelve
    # (como el arte en r112-9).
    try:
        _sha_base = sha256(base)
    except OSError:
        _sha_base = None
    if _sha_base != info["base_sha256"]:
        return None, (f"base del parche distinta de la fijada "
                      f"(¿commit equivocado?): "
                      f"{info['repo']}:{info['origen']}")
    if not os.path.isfile(parche):
        return None, (f"falta el parche {info['parche']} para "
                      f"reconstruir {destino} (¿ci-repo sin "
                      "preparar?)")
    try:
        # newline="" (r96): la traducción universal convertía
        # CRLF/CR a LF al leer y la reconstrucción dejaba de
        # ser byte a byte (hash final distinto en CI aunque
        # preparar se autoverificara en verde, porque también
        # leía traducido). El \r viaja como parte de la línea.
        # r117-10: base y parche se leian enteros sin
        # tope: un parche plantado enorme se cargaba en
        # memoria (y aplicar_parche construia la salida
        # linea a linea) en la puerta de reunir. La
        # base real son 3,46 MB y el parche ~110 KB;
        # topes holgados y error nombrado.
        with open(base, "rb") as f:
            _base_b = f.read((64 << 20) + 1)
        with open(parche, "rb") as f:
            _parche_b = f.read((16 << 20) + 1)
        if len(_base_b) > (64 << 20) or \
                len(_parche_b) > (16 << 20):
            return None, (f"base o parche de {destino} "
                          "pasa del tope (64/16 MiB); "
                          "no es el parche conocido")
        texto_base = _base_b.decode("utf-8")
        texto_parche = _parche_b.decode("utf-8")
        datos = aplicar_parche(
            destino, texto_base, texto_parche).encode("utf-8")
    except (OSError, UnicodeDecodeError, ValueError) as e:
        return None, f"parche no aplicable a {destino}: {e}"
    if hashlib.sha256(datos).hexdigest() != digest:
        return None, (f"parche reconstruye {destino} con hash "
                      "distinto del manifiesto (¿parche o "
                      "manifiesto caducado?; regenera con "
                      "preparar_ci_repo.py)")
    return datos, None


def _ruta_segura(ruta, prefijo=""):
    """Ruta relativa sin salir del árbol: sin absolutos, sin
    «..» y, si se pide, bajo el prefijo (engine/). El manifiesto
    es código del repo, pero una fila dañada no debe copiar ni
    verificar archivos fuera del workspace en CI."""
    partes = ruta.split("/")
    return (bool(ruta) and not ruta.startswith("/")
            and "\\" not in ruta
            and not any(c in ruta for c in "*?[]")
            and len(ruta.encode()) <= 4096
            and len(partes) <= 64
            and all(len(p.encode()) <= 255 for p in partes)
            and not any(unicodedata.category(c) in
                        ("Cc", "Cf", "Zl", "Zp") for c in ruta)
            and not any(unicodedata.category(c) == "Zs"
                        and c != " " for c in ruta)
            and all(p not in ("", ".", "..")
                    and not p.endswith((" ", "."))
                    and p.casefold() != ".git" for p in partes)
            and (not prefijo or ruta.startswith(prefijo)))


def _componente_symlink(base, ruta_rel):
    """Primer componente de base/ruta_rel que es symlink, o None.

    islink() del archivo final no basta: un directorio intermedio
    symlink (en el clon o en engine/) haría leer/escribir fuera del
    árbol siguiendo su destino.
    """
    actual = base
    for parte in ruta_rel.split("/"):
        actual = os.path.join(actual, parte)
        if os.path.islink(actual):
            return actual
    return None


# Generados en CI/local, nunca fuente. r90 (tamaño ci-repo):
# host_msl_gen.h lo regenera el workflow con el Metal toolchain
# (121 KB que viajaban para ser sobrescritos) y fuentes-motor.txt
# lo genera generar_proyecto_motor.py tras reunir (26 KB); fuera
# del manifiesto como target/packer-stage, nunca propio.
GENERADOS = ("engine/kits/target/", "engine/packer-stage/")
GENERADOS_ARCHIVOS = ("engine/gen/host_msl_gen.h",
                      "engine/manifests/fuentes-motor.txt")


def _es_generado(rel):
    """GENERADOS o salida dotnet del traductor (ronda 47):
    bin/obj del traductor solo caia como destino del
    manifiesto (r46), pero archivos_engine los listaba y
    --check los nombraba extras para siempre tras un
    publish local, y --generar-manifiesto los absorbía
    como propio para que leer_manifiesto lo rechazara
    despues. Y el destino archivo engine/kits/target o
    engine/packer-stage sin barra no casaba el prefijo
    con barra y pasaba como propio."""
    baja = rel.casefold()
    return baja in ("engine/kits/target",
                    "engine/packer-stage") \
        or baja in GENERADOS_ARCHIVOS \
        or baja.startswith(GENERADOS) \
        or (baja.startswith("engine/traductor/")
            and {"bin", "obj"} & set(baja.split("/")))


_CODIGO_REPO = {"p": "propio", "g": "peanuts-native",
                "n": "nxnative"}
_REPO_CODIGO = {v: k for k, v in _CODIGO_REPO.items()}


def _prefijo_comun(a, b):
    n = 0
    while n < min(len(a), len(b)) and a[n] == b[n]:
        n += 1
    return n


def compactar_manifiesto(filas):
    # r90: prefijo común en 1 carácter (chr(33+n), n<=93 en este
    # manifiesto), repo pegado al origen y sha256 en base85
    # (40 caracteres, no 43): -28 KB sin pérdida; el lector
    # valida forma canónica y las mismas filas que el TSV local.
    lineas = ["# destino\trepo+origen\tsha256 — compacto "
              "sin pérdida (rondas 40/90) de la copia que sube; "
              "el TSV legible vive en local"]
    for repo, info in REPOS.items():
        lineas.append(f"# {repo} {info['url']} commit "
                      f"{info['commit']} ({info['nota']})")
    lineas.append("# propio = código nuestro/modificado, "
                  "vive en el repo")
    destino_prev = origen_prev = ""
    for destino, repo, origen, digest in filas:
        n = _prefijo_comun(destino_prev, destino)
        if n > 93:
            raise SystemExit(
                f"prefijo destino {n} > 93: compacto r90 "
                "no lo codifica en 1 carácter")
        if repo == "propio":
            campo_origen = "-"
        else:
            m = _prefijo_comun(origen_prev, origen)
            if m > 93:
                raise SystemExit(
                    f"prefijo origen {m} > 93: compacto r90 "
                    "no lo codifica en 1 carácter")
            campo_origen = f"{chr(33 + m)}{origen[m:]}"
            origen_prev = origen
        destino_prev = destino
        hash40 = base64.b85encode(
            bytes.fromhex(digest)).decode()
        lineas.append(f"{chr(33 + n)}{destino[n:]}\t"
                      f"{_REPO_CODIGO[repo]}{campo_origen}\t"
                      f"{hash40}")
    return "\n".join(lineas) + "\n"


def _descompactar(campos, numero, destino_prev, origen_prev):
    def _expandir(campo, previo, que):
        if not campo or not 33 <= ord(campo[0]) <= 126:
            raise SystemExit(
                f"manifiesto línea {numero}: {que} compacto "
                f"no válido {_corto(campo)}")
        n = ord(campo[0]) - 33
        sufijo = campo[1:]
        # Canónico: prefijo máximo (el escritor usa el común
        # entero); uno corto es otra codificación de la fila.
        if n > len(previo) or (sufijo and n < len(previo)
                               and previo[n] == sufijo[0]):
            raise SystemExit(
                f"manifiesto línea {numero}: {que} compacto "
                f"no válido {_corto(campo)}")
        return previo[:n] + sufijo

    destino = _expandir(campos[0], destino_prev, "destino")
    repo = _CODIGO_REPO.get(campos[1][:1])
    if repo is None or len(campos[1]) < 2:
        raise SystemExit(
            f"manifiesto línea {numero}: repo compacto "
            f"desconocido {_corto(campos[1])}")
    campo_origen = campos[1][1:]
    if repo == "propio":
        if campo_origen != "-":
            raise SystemExit(
                f"manifiesto línea {numero}: propio con origen "
                f"{_corto(campo_origen)}")
        origen = "-"
    elif campo_origen == "-":
        raise SystemExit(
            f"manifiesto línea {numero}: {repo} sin origen")
    else:
        origen = _expandir(campo_origen, origen_prev, "origen")
    if not re.fullmatch(
            r"[0-9A-Za-z!#$%&()*+\-;<=>?@^_`{|}~]{40}",
            campos[2]):
        raise SystemExit(
            f"manifiesto línea {numero}: sha256 compacto "
            "no válido")
    try:
        crudo = base64.b85decode(campos[2])
    except ValueError:
        crudo = b""
    if len(crudo) != 32 or base64.b85encode(
            crudo).decode() != campos[2]:
        raise SystemExit(
            f"manifiesto línea {numero}: sha256 compacto "
            "no canónico")
    return destino, repo, origen, crudo.hex()


def leer_manifiesto(ruta=None):  # r121-7: campos con _corto
    filas, vistos, vistos_caja = [], set(), {}
    cabeceras = set()
    compacto = None
    destino_prev = origen_prev = ""
    _ruta_m = ruta or MANIFIESTO
    if os.path.islink(_ruta_m) or not os.path.isfile(_ruta_m):
        raise SystemExit(
            f"manifiesto no es un archivo regular: {_ruta_m}")
    try:  # r113-9: getsize entre isfile y open, sin red
        _tam_m = os.path.getsize(_ruta_m)
    except OSError as e:
        raise SystemExit(
            f"manifiesto ilegible: {_ruta_m} "
            f"({e.strerror or e})")
    if _tam_m > (16 << 20):
        raise SystemExit(
            f"manifiesto de {_tam_m} "
            f"bytes > 16 MiB: {_ruta_m}")
    try:
        _fh_m = open(_ruta_m, encoding="utf-8")
    except OSError as e:
        raise SystemExit(
            f"manifiesto ilegible: {_ruta_m} "
            f"({e.strerror or e})")
    with _fh_m as f:
      try:
        for numero, linea in enumerate(f, 1):
            if len(linea.encode()) > 8192:
                raise SystemExit(
                    f"manifiesto línea {numero}: línea de "
                    f"{len(linea.encode())} bytes > 8192")
            linea = linea.rstrip("\n")
            if linea.startswith("#"):
                if "compacto sin pérdida" in linea:
                    if compacto is not None:
                        raise SystemExit(
                            f"manifiesto línea {numero}: "
                            "cabecera compacta duplicada o "
                            "tras las filas")
                    compacto = True
                m = re.match(r"# (peanuts-native|nxnative) (\S+) commit "
                             r"([0-9a-f]{40})\b", linea)
                if m:
                    if m.group(1) in cabeceras:
                        raise SystemExit(
                            f"manifiesto línea {numero}: "
                            f"cabecera {m.group(1)} duplicada")
                    cabeceras.add(m.group(1))
                    if REPOS[m.group(1)]["url"] != m.group(2):
                        raise SystemExit(
                            f"manifiesto línea {numero}: cabecera "
                            f"{m.group(1)} URL {m.group(2)} != REPOS "
                            f"{REPOS[m.group(1)]['url']}")
                    if REPOS[m.group(1)]["commit"] != m.group(3):
                        raise SystemExit(
                            f"manifiesto línea {numero}: cabecera "
                            f"{m.group(1)} commit {m.group(3)} != REPOS "
                            f"{REPOS[m.group(1)]['commit']}")
                continue
            if not linea:
                continue
            campos = linea.split("\t")
            if compacto is None:
                compacto = False
            if len(campos) != (3 if compacto else 4):
                raise SystemExit(
                    f"manifiesto línea {numero}: se esperaban "
                    f"{3 if compacto else 4} campos")
            if compacto:
                destino, repo, origen, digest = _descompactar(
                    campos, numero, destino_prev, origen_prev)
                destino_prev = destino
                if repo != "propio":
                    origen_prev = origen
            else:
                destino, repo, origen, digest = campos
            if not _ruta_segura(destino, "engine/"):
                raise SystemExit(
                    f"manifiesto línea {numero}: destino inseguro {_corto(destino)}")
            if _es_generado(destino):
                raise SystemExit(
                    f"manifiesto línea {numero}: destino en "
                    f"generados {_corto(destino)} (target/packer-stage/"
                    "traductor bin-obj nunca es fuente ni "
                    "propio)")
            _baja = destino.casefold()
            _nombre = _baja.rsplit("/", 1)[-1]
            if _baja not in (
                    "engine/kits/.cargo/config.toml "
                    "engine/kits/rust-toolchain.toml "
                    "engine/kits/cargo.lock "
                    "engine/apple/tools/dmsh_chain.lock "
                    "engine/kits/cargo.toml "
                    "engine/kits/ios-pack-ffi/cargo.toml "
                    "ios/project.yml "
                    ".github/workflows/ios.yml "
                    "audit/solucion-total/nativeaot-ci.yml "
                    "ios/peanutsios/catalogo.json "
                    "ios/peanutsios/interruptores.json "
                    "ios/peanutsios/root_keys.toml "
                    "engine/kits/trust/root_keys.toml "
                    "ios/peanutsios/assets.xcassets/"
                    "contents.json "
                    "ios/peanutsios/assets.xcassets/"
                    "appicon.appiconset/contents.json"
                    ).split() \
                    and not _baja.startswith(
                        "engine/kits/vendor/") and (
                    CARPETAS_SENSIBLES & set(
                        _baja.split("/"))
                    or _nombre in AUTO_IMPORTADOS
                    or (_nombre.startswith(".")
                        and _nombre.endswith(
                            ("-version", "-versions")))
                    or _nombre.endswith(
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
                         ".json", ".toml", ".yaml",
                         ".yml", ".sln", ".slnx",
                         ".xcconfig", ".pbxproj",
                         ".xcscheme", ".xcworkspacedata",
                         ".xcsettings", ".xcuserstate",
                         ".xcplayground", ".playground",
                         ".ninja", ".conf.js",
                         ".conf.cjs", ".conf.mjs",
                         ".conf.ts", ".dockerfile",
                         ".containerfile", ".modulemap",
                         ".apinotes", ".pcm",
                         ".swiftmodule",
                         ".swiftinterface", ".gyp",
                         ".gypi", ".cmake", ".pyx",
                         ".pxd", ".zon", ".sc", ".just",
                         ".hocon", ".cfg", ".ini",
                         ".knip", ".lefthook", ".renovate", ".rspack", ".rolldown", ".parcel", ".swc", ".vitest", ".jest", ".trivy", ".grype", ".syft", ".selenium", ".karma", ".jasmine", ".cucumber", ".protractor", ".testcafe", ".nightwatch", ".wdio", ".kustomize", ".helmfile", ".goreleaser", ".spectral", ".sinon", ".enzyme", ".tape", ".qunit", ".chromatic", ".percy", ".backstop", ".happo", ".argos", ".codacy", ".qodana", ".veracode", ".istanbul", ".bugsnag", ".rollbar", ".honeybadger", ".airbrake", ".raygun", ".logrocket", ".fullstory", ".amplitude", ".mixpanel", ".launchdarkly", ".statsig", ".splitio", ".optimizely", ".growthbook", ".flagsmith", ".configcat", ".unleash", ".flipt", ".devcycle", ".eppo", ".vwo", ".abtasty", ".kameleoon", ".heapio", ".segmentio", ".rudderstack", ".snowplow", ".matomo", ".piwik", ".clicky", ".chartbeat", ".parsely", ".comscore", ".nielsen", ".quantcast", ".umami", ".fathom", ".pirsch", ".goatcounter", ".ackee", ".shynet", ".tinylytics", ".webalizer", ".awstats", ".simpleanalytics", ".counterdev", ".countly", ".hotjar", ".mouseflow", ".luckyorange", ".smartlook", ".inspectlet", ".crazyegg", ".sessioncam", ".quantummetric", ".contentsquare", ".medallia", ".qualtrics", ".survicate", ".trackjs", ".loggly", ".papertrail", ".splunk", ".scalyr", ".axiom", ".betterstack", ".highlight", ".openreplay", ".mparticle", ".tealium", ".dynamicyield", ".hubspot", ".marketo", ".pardot", ".eloqua", ".braze", ".iterable", ".customerio", ".onesignal", ".pushwoosh", ".airship", ".clevertap", ".moengage", ".intercom", ".zendesk", ".freshdesk", ".helpscout", ".chatwoot", ".mailchimp", ".sendgrid", ".mailgun", ".postmark", ".sparkpost", ".klaviyo", ".activecampaign", ".drift", ".crisp", ".olark", ".smartsupp", ".livechat", ".tawkto", ".gosquared", ".userlike", ".helpshift", ".kayako", ".deskpro", ".groovehq", ".statuspage", ".pagerduty", ".opsgenie", ".victorops", ".xmatter", ".incidentio", ".rootly", ".firehydrant", ".blameless", ".alertops", ".squadcast", ".ilert", ".pipedrive", ".closeio", ".freshsales", ".zoho", ".insightly", ".nutshell", ".sugarcrm", ".vtenext", ".odoo", ".erpnext", ".attio", ".capsulecrm", ".gusto", ".rippling", ".deel", ".hibob", ".personio", ".factorialhr", ".workable", ".greenhouse", ".leverhq", ".ashbyhq", ".smartrecruiters", ".bamboohr"))
                    or (_nombre.endswith(("ignore", "rc"))
                        and _nombre != ".gitignore")
                    or _nombre.startswith((
                        "dockerfile.", "containerfile.",
                         "gatsby-", "procfile.",
                        ".eslintrc.", ".prettierrc.",
                        ".babelrc.", ".stylelintrc.",
                        ".mocharc.", ".nycrc.",
                        ".postcssrc.", ".commitlintrc.",
                        ".releaserc.", ".markdownlint.",
                        ".textlintrc.", ".lighthouserc."))
                    or "/.github/actions/" in _baja
                    or "/.github/workflows/" in _baja
                    or (_nombre.endswith(".csproj")
                        and _baja not in (
                            "engine/traductor/"
                            "dmsh_xlate_ios.csproj",
                            "engine/apple/tools/"
                            "dmsh_xlate/"
                            "dmsh_xlate.csproj"))
                    or _baja.endswith(("/.cargo/config",
                                       "/.cargo/config.toml"))
                    or _nombre == "build.rs"
                    or _baja.endswith(
                        "/.config/dotnet-tools.json")
                    or _baja.endswith((
                        "/.mvn/maven.config",
                        "/.mvn/jvm.config",
                        "/.mvn/extensions.xml",
                        "/.mvn/wrapper/"
                        "maven-wrapper.properties",
                        "/.bundle/config",
                        "/gradle/wrapper/gradle-wrapper.properties"))
                    or (_nombre == "cargo.toml"
                        and _baja not in (
                            "engine/kits/cargo.toml",
                            "engine/kits/ios-pack-ffi/"
                            "cargo.toml"))
                    or _baja.endswith(
                        ("/.cargo/credentials",
                         "/.cargo/credentials.toml"))
                    # bin/obj del traductor son salida de
                    or (_baja.startswith("engine/traductor/")
                        and {"bin", "obj"} & set(
                            _baja.split("/")))):
                raise SystemExit(
                    f"manifiesto línea {numero}: destino "
                    f"auto-importado/git/generado {_corto(destino)} "
                    "(fuera de vendor nadie lo afirma)")
            if repo == "propio" and _nombre == ".gitignore":
                raise SystemExit(
                    f"manifiesto línea {numero}: destino "
                    f"propio .gitignore {_corto(destino)} (anula "
                    "las negaciones del .gitignore de "
                    "ci-repo)")
            if repo != "propio" and repo not in REPOS:
                raise SystemExit(
                    f"manifiesto línea {numero}: repo desconocido {_corto(repo)}")
            if repo != "propio" and (origen == "-"
                                     or not _ruta_segura(origen)):
                raise SystemExit(
                    f"manifiesto línea {numero}: origen inseguro {_corto(origen)}")
            if repo == "propio" and origen != "-":
                raise SystemExit(
                    f"manifiesto línea {numero}: propio con origen "
                    f"{_corto(origen)} != '-'")
            if destino in vistos:
                raise SystemExit(
                    f"manifiesto línea {numero}: destino duplicado "
                    f"{destino}")
            # macOS/APFS es case-insensitive y normaliza Unicode:
            clave = unicodedata.normalize("NFC", destino).casefold()
            if clave in vistos_caja:
                raise SystemExit(
                    f"manifiesto línea {numero}: destino {destino} "
                    f"colisiona en mayúsculas/Unicode con "
                    f"{vistos_caja[clave]}")
            vistos.add(destino)
            vistos_caja[clave] = destino
            if not re.fullmatch(r"[0-9a-f]{64}", digest):
                raise SystemExit(
                    f"manifiesto línea {numero}: sha256 no válido")
            filas.append((destino, repo, origen, digest))
            if len(filas) > 20000:
                raise SystemExit(
                    "manifiesto con mas de 20000 filas")
      except UnicodeDecodeError:
        raise SystemExit(
            f"manifiesto no es UTF-8: {_ruta_m}")
      except OSError as e:
        raise SystemExit(
            f"manifiesto ilegible: {_ruta_m} "
            f"({e.strerror or e})")
    if cabeceras != set(REPOS):
        raise SystemExit(
            f"manifiesto sin cabecera repo+commit de "
            f"{sorted(set(REPOS) - cabeceras)} (¿cabecera "
            "borrada o deformada al regenerar a mano?)")
    # Un destino no puede ser ancestro de otro
    # Todos los ancestros (r26).
    for clave, destino in vistos_caja.items():
        # r119-6: "/".join(partes[:i]) por nivel era
        # cuadratico en un destino profundo del
        # manifiesto (16 MiB admiten decenas de miles de
        # componentes; gemelo de r118-6 en verificar_ipa)
        # y el error volcaba ambos destinos enteros.
        # Prefijo incremental y destinos acotados.
        prefijo = ""
        for parte in clave.split("/")[:-1]:
            prefijo = parte if not prefijo else \
                prefijo + "/" + parte
            if prefijo in vistos_caja:
                raise SystemExit(
                    f"manifiesto: destino "
                    f"{vistos_caja[prefijo][:200]} es ancestro "
                    f"de {destino[:200]}")
    return filas


def _walk_error(e):
    # r114-6: os.walk sin onerror se traga el scandir que
    # falla y la carpeta ilegible desaparece del barrido:
    # un archivo extra plantado dentro no salia como «en
    # engine/ pero no en manifiesto» ni su symlink de
    # carpeta, y comprobar podia dar verde sobre un arbol
    # que no habia mirado entero.
    raise SystemExit(
        f"engine/ ilegible en el barrido: "
        f"{e.filename or e}: {e.strerror or e}")


def _walk_error_upstream(e):
    # r115-3: el indice upstream de generar_manifiesto
    # caminaba sin onerror; una subcarpeta ilegible
    # desaparecia del indice y un engine/ identico a un
    # archivo de ahi se clasificaba propio en silencio.
    raise SystemExit(
        f"upstream ilegible en el barrido: "
        f"{e.filename or e}: {e.strerror or e}")


def archivos_engine():
    out = []
    for dp, dn, fn in os.walk(os.path.join(RAIZ, "engine"),
                              onerror=_walk_error):
        # Cachés locales: sin esto
        dn[:] = [d for d in dn if d.casefold() != "__pycache__"]
        for nombre in fn:
            if nombre.casefold() == ".ds_store" or \
                    nombre.casefold().endswith(".pyc"):
                continue
            rel = os.path.relpath(os.path.join(dp, nombre), RAIZ)
            if not _es_generado(rel):
                out.append(rel)
    return sorted(out)


def symlinks_carpeta_engine():
    """Symlinks de carpeta en engine/ fuera de los generados.

    Ronda 37: el barrido entraba en engine/packer-stage/ y
    engine/kits/target/ (GENERADOS, excluidos de
    archivos_engine) y sus symlinks legítimos —el
    Versions/Current del Python.xcframework, enlaces de
    cargo en target/— tumbaban --check, --generar-manifiesto
    y preparar --check en local tras preparar el packer,
    aunque en CI (sin stage al reunir) salía verde: falso
    rojo que enseñaba a ignorar la puerta. La raíz generada
    como symlink sí se nombra (no se poda: preparar_packer
    también la rechaza); dentro de un generado real no se
    desciende, como en archivos_engine/generar fuentes."""
    out = []
    for dp, dn, _fn in os.walk(os.path.join(RAIZ, "engine"),
                               onerror=_walk_error):
        dn[:] = [d for d in dn
                 if not _es_generado(os.path.relpath(
                     os.path.join(dp, d), RAIZ))
                 or os.path.islink(os.path.join(dp, d))]
        for nombre in dn:
            ruta = os.path.join(dp, nombre)
            rel = os.path.relpath(ruta, RAIZ)
            if os.path.islink(ruta) and rel != (
                    "engine/peanuts/peanuts/rt/include/core/mods"):
                out.append(rel)
    # r248 (09-4): como archivos_engine, orden fijo y no
    # el del walk (el primer error nombrado variaba).
    return sorted(out)


def comprobar(upstream_dir=None, exigir_fuentes=True):
    """Compara engine/ contra el manifiesto. Devuelve lista de errores."""
    filas = leer_manifiesto()
    errores = _Errores()  # r121-2
    destinos = {}
    for destino, repo, origen, digest in filas:
        if destino in destinos:
            errores.append(f"destino duplicado en manifiesto: {destino}")
        destinos[destino] = (repo, origen, digest)
        ruta = os.path.join(RAIZ, destino)
        if _componente_symlink(RAIZ, destino):
            errores.append(f"symlink en engine/ (no se sigue): {destino}")
        elif not os.path.isfile(ruta):
            errores.append(f"falta en engine/: {destino} ({repo}:{origen})")
        # r114-7: ilegible entre el isfile y el sha256
        # (permiso/carrera) era traceback en vez de entrar
        # en la lista de errores que comprobar devuelve.
        elif _sha_o_none(ruta) != digest:
            errores.append(f"hash distinto o ilegible en engine/: {destino}")
        if upstream_dir and repo != "propio":
            fuente = os.path.join(RAIZ, upstream_dir, repo, origen)
            if _componente_symlink(os.path.join(RAIZ, upstream_dir, repo),
                                   origen):
                errores.append(f"symlink en upstream (no se sigue): {repo}:{origen}")
            elif not os.path.isfile(fuente):
                errores.append(f"falta origen upstream: {repo}:{origen} -> {destino}")
            elif _sha_o_none(fuente) != digest:
                errores.append(f"hash distinto o ilegible en upstream: {repo}:{origen} -> {destino}")
        if upstream_dir and destino in PARCHES:
            # Parcheado (r95): la base debe ser la fijada y, si
            # el parche está (ci-repo/CI), debe reconstruir el
            # propio con el hash del manifiesto. En local el
            # parche no vive (lo genera preparar en ci-repo) y
            # el propio entero ya se verificó arriba.
            _datos, _error = _reconstruir_parcheado(
                destino, upstream_dir, digest)
            if _error and os.path.lexists(
                    os.path.join(RAIZ, PARCHES[destino]["parche"])):
                errores.append(_error)
            elif _error and "base del parche" in _error:
                errores.append(_error)
    for rel in symlinks_carpeta_engine():
        errores.append(f"symlink de carpeta en engine/: {rel}")
    for rel in archivos_engine():
        if rel not in destinos:
            errores.append(f"en engine/ pero no en manifiesto: {rel}")
    # fuentes-motor.txt (lo que compila el target) debe estar cubierto.
    # r90: ya no viaja en ci-repo; lo genera generar_proyecto_motor
    # tras reunir, así que la autocomprobación de reunir lo tolera
    # ausente y el --check siguiente (exigir_fuentes) lo afirma.
    if (not _componente_symlink(RAIZ, os.path.relpath(FUENTES, RAIZ))
            and os.path.isfile(FUENTES)):
        vistas = set()
        # r114-7: ilegible o no UTF-8 entre el isfile y el
        # open era traceback, no un error de la lista.
        # r118-7: readlines() sin tope: un
        # fuentes-motor.txt plantado enorme se cargaba
        # entero y cada linea mala sumaba un error
        # entero a la lista (el manifiesto ya tiene
        # tope de 16 MiB/8192 por linea). Lectura en
        # bytes acotada y linea acotada en el error.
        try:
            with open(FUENTES, "rb") as f:
                _datos_fuentes = f.read((4 << 20) + 1)
            if len(_datos_fuentes) > 4 << 20:
                errores.append(
                    "fuentes-motor.txt pasa de 4 MiB")
                lineas_fuentes = []
            else:
                lineas_fuentes = _datos_fuentes.decode(
                    "utf-8").splitlines()
        except (OSError, UnicodeDecodeError) as e:
            errores.append(
                f"fuentes-motor.txt ilegible: {e}")
            lineas_fuentes = []
        for linea in lineas_fuentes:
            linea = linea.strip()
            if not linea or linea.startswith("#"):
                continue
            if linea in vistas:
                errores.append(
                    f"fuentes-motor.txt duplicada: {linea[:200]}")
            vistas.add(linea)
            if linea not in destinos:
                errores.append(
                    f"fuentes-motor.txt sin origen: {linea[:200]}")
    elif exigir_fuentes:
        errores.append("falta engine/manifests/fuentes-motor.txt")
    enlace = os.path.join(
        RAIZ, "engine/peanuts/peanuts/rt/include/core/mods")
    if not os.path.islink(enlace) or os.readlink(enlace) != "../../mods":
        errores.append("symlink ausente o distinto: "
                       "engine/peanuts/peanuts/rt/include/core/mods -> ../../mods")
    if upstream_dir:
        error = _arte_error(upstream_dir, exigir_destino=True)
        if error:
            errores.append(error)
    return filas, errores


def _ya_en_sitio(fuente, ruta, digest):
    # r243 (09-1): reunir recopiaba cada upstream y el
    # arte aunque el destino ya casara hash y modo:
    # re-ejecutar para recuperarse con el disco casi
    # lleno moria de ENOSPC a mitad (traceback) pese a
    # que el arbol ya era el afirmado, y cada pasada
    # reescribia el motor entero. Si el destino regular
    # (sin symlink) ya tiene el hash del manifiesto y
    # el modo exacto del origen, no hay nada que
    # escribir. Un origen con bits especiales no se
    # salta: _copymode_sin_especiales lo sigue
    # rechazando en la copia, como antes.
    # r245 (09-3): un destino hardlink al origen (mismo
    # hash y modo) se saltaba y quedaba alias del
    # upstream: editar un nombre cambiaba el otro sin
    # pasar por reunir. Antes la copia con replace
    # siempre rompia el enlace; con nlink > 1 se copia.
    try:
        modo_fuente = os.stat(fuente).st_mode & 0o7777
        datos_ruta = os.stat(ruta)
        if modo_fuente & 0o7000 or os.path.islink(ruta) \
                or not os.path.isfile(ruta) \
                or datos_ruta.st_nlink != 1 \
                or (datos_ruta.st_mode & 0o7777) \
                != modo_fuente:
            return False
    except OSError:
        return False
    return _sha_o_none(ruta) == digest


def reunir(upstream_dir):
    _bloquear()
    error = _arte_error(upstream_dir, exigir_destino=False)
    if error:
        print(f"ERROR: {error}")
        return 1
    # Destinos estructurales antes de tocar engine/ (r97):
    # un destino upstream que ya era carpeta/FIFO, un
    # ancestro archivo, el arte sin carpeta destino o el
    # enlace mods ocupado solo caían en la segunda pasada
    # —traceback de os.replace/makedirs con la mitad del
    # motor ya copiada (árbol mezclado)—. Se nombran aquí,
    # en la primera pasada que ya verifica hashes.
    _arte_destino = os.path.join(RAIZ, ARTE_DESTINO)
    if not os.path.isdir(os.path.dirname(_arte_destino)) \
            or (os.path.lexists(_arte_destino)
                and not os.path.isfile(_arte_destino)):
        print(f"ERROR: destino del arte no utilizable: "
              f"{ARTE_DESTINO} (falta su carpeta o no es "
              "archivo regular)")
        return 1
    _enlace = os.path.join(
        RAIZ, "engine/peanuts/peanuts/rt/include/core/mods")
    if os.path.lexists(_enlace) and (
            not os.path.islink(_enlace)
            or os.readlink(_enlace) != "../../mods"):
        print("ERROR: symlink rt/include/core/mods apunta "
              "a otro sitio o está ocupado")
        return 1
    filas = leer_manifiesto()
    # Parcheado ausente (ci-repo/CI, r95): se reconstruye y
    # verifica entero antes de tocar engine/ (primera pasada);
    # si el propio está (local), se verifica como siempre y el
    # parche ni se mira.
    reconstruidos = {}
    for destino, repo, origen, digest in filas:
        ruta_p = os.path.join(RAIZ, destino)
        if _componente_symlink(RAIZ, destino):
            print(f"ERROR: symlink no admitido en el destino: {destino}")
            return 1
        if os.path.lexists(ruta_p) \
                and not os.path.isfile(ruta_p):
            print(f"ERROR: destino no es archivo regular: "
                  f"{destino} (carpeta/FIFO; no se toca "
                  "engine/)")
            return 1
        _ancestro = os.path.dirname(ruta_p)
        while _ancestro.startswith(RAIZ) \
                and _ancestro != RAIZ:
            if os.path.lexists(_ancestro) \
                    and not os.path.isdir(_ancestro):
                print(f"ERROR: ancestro del destino no es "
                      f"carpeta: {os.path.relpath(_ancestro, RAIZ)} "
                      f"(para {destino}; no se toca engine/)")
                return 1
            _ancestro = os.path.dirname(_ancestro)
        if repo == "propio":
            if destino in PARCHES \
                    and not os.path.lexists(ruta_p):
                datos, error = _reconstruir_parcheado(
                    destino, upstream_dir, digest)
                if error:
                    print(f"ERROR: {error}")
                    return 1
                reconstruidos[destino] = datos
                continue
            if not os.path.isfile(ruta_p):
                print(f"ERROR: archivo propio ausente del repo: {destino}")
                return 1
            if sha256(ruta_p) != digest:
                print(f"ERROR: archivo propio modificado: {destino} "
                      f"(repo {sha256(ruta_p)[:12]}…, "
                      f"manifiesto {digest[:12]}…; falta subir el "
                      f"archivo junto al manifiesto)")
                return 1
            continue
        fuente_p = os.path.join(RAIZ, upstream_dir, repo, origen)
        if _componente_symlink(
                os.path.join(RAIZ, upstream_dir, repo), origen):
            print(f"ERROR: symlink no admitido: {repo}:{origen} -> {destino}")
            return 1
        if not os.path.isfile(fuente_p):
            print(f"ERROR: falta origen {repo}:{origen} (¿clon en {upstream_dir}/?)")
            return 1
        if sha256(fuente_p) != digest:
            print(f"ERROR: hash de origen distinto (¿commit equivocado?): {repo}:{origen}")
            return 1
    copiados = propios = ya = 0
    _dirs_fsync = set()
    for destino, repo, origen, digest in filas:
        ruta = os.path.join(RAIZ, destino)
        if _componente_symlink(RAIZ, destino):
            print(f"ERROR: symlink no admitido en el destino: {destino}")
            return 1
        if repo == "propio":
            if destino in reconstruidos:
                # Escritura atómica como las copias upstream;
                # modo de la base (el propio local es 644).
                os.makedirs(os.path.dirname(ruta), exist_ok=True)
                fd, temporal = tempfile.mkstemp(
                    dir=RAIZ, prefix=".reunir-")
                try:
                    with os.fdopen(fd, "wb") as salida:
                        salida.write(reconstruidos[destino])
                        salida.flush()
                        os.fsync(salida.fileno())
                    _copymode_sin_especiales(
                        os.path.join(
                            RAIZ, upstream_dir,
                            PARCHES[destino]["repo"],
                            PARCHES[destino]["origen"]),
                        temporal)
                    # r251 (09-1): copymode tras el fsync
                    # sin re-fsync (la copia upstream y el
                    # manifiesto si lo hacen): un corte
                    # podia resucitar el modo 0600 del
                    # mkstemp y perder el bit ejecutable.
                    _fd_cm = os.open(temporal, os.O_RDONLY)
                    try:
                        os.fsync(_fd_cm)
                    finally:
                        os.close(_fd_cm)
                    if sha256(temporal) != digest:
                        print(f"ERROR: reconstrucción corrupta: "
                              f"{destino}")
                        return 1
                    os.replace(temporal, ruta)
                    _d = os.path.dirname(ruta)
                    while _d.startswith(RAIZ):
                        _dirs_fsync.add(_d)
                        if _d == RAIZ:
                            break
                        _d = os.path.dirname(_d)
                finally:
                    if os.path.lexists(temporal):
                        os.unlink(temporal)
                propios += 1
                continue
            if not os.path.isfile(ruta):
                print(f"ERROR: archivo propio ausente del repo: {destino}")
                return 1
            if sha256(ruta) != digest:
                print(f"ERROR: archivo propio modificado: {destino} "
                      f"(repo {sha256(ruta)[:12]}…, "
                      f"manifiesto {digest[:12]}…; falta subir el "
                      f"archivo junto al manifiesto)")
                return 1
            propios += 1
            continue
        fuente = os.path.join(RAIZ, upstream_dir, repo, origen)
        if _componente_symlink(os.path.join(RAIZ, upstream_dir, repo),
                               origen):
            print(f"ERROR: symlink no admitido: {repo}:{origen} -> {destino}")
            return 1
        if not os.path.isfile(fuente):
            print(f"ERROR: falta origen {repo}:{origen} (¿clon en {upstream_dir}/?)")
            return 1
        if sha256(fuente) != digest:
            print(f"ERROR: hash de origen distinto (¿commit equivocado?): {repo}:{origen}")
            return 1
        if _ya_en_sitio(fuente, ruta, digest):  # r243 (09-1)
            ya += 1
            continue
        os.makedirs(os.path.dirname(ruta), exist_ok=True)
        fd, temporal = tempfile.mkstemp(dir=RAIZ, prefix=".reunir-")
        try:
            with os.fdopen(fd, "wb") as salida, open(fuente, "rb") as entrada:
                shutil.copyfileobj(entrada, salida)
                salida.flush()
                os.fsync(salida.fileno())
            # copyfile pierde el bit ejecutable
            _copymode_sin_especiales(fuente, temporal)
            _fd_cm = os.open(temporal, os.O_RDONLY)
            try:
                os.fsync(_fd_cm)
            finally:
                os.close(_fd_cm)
            if sha256(temporal) != digest:
                print(f"ERROR: copia corrupta: {destino}")
                return 1
            os.replace(temporal, ruta)
            # tambien, no solo la carpeta destino.
            _d = os.path.dirname(ruta)
            while _d.startswith(RAIZ):
                _dirs_fsync.add(_d)
                if _d == RAIZ:
                    break
                _d = os.path.dirname(_d)
        finally:
            if os.path.lexists(temporal):
                os.unlink(temporal)
        copiados += 1
    for _dir in _dirs_fsync:
        _fd = os.open(_dir, os.O_RDONLY)
        try:
            os.fsync(_fd)
        finally:
            os.close(_fd)
    # Symlink propio del árbol local
    enlace = os.path.join(RAIZ, "engine/peanuts/peanuts/rt/include/core/mods")
    os.makedirs(os.path.dirname(enlace), exist_ok=True)
    if os.path.islink(enlace):
        if os.readlink(enlace) != "../../mods":
            print("ERROR: symlink rt/include/core/mods apunta a otro sitio")
            return 1
    elif os.path.exists(enlace):
        print("ERROR: rt/include/core/mods existe y no es el symlink esperado")
        return 1
    else:
        os.symlink("../../mods", enlace)
    _d = os.path.dirname(enlace)
    while _d.startswith(RAIZ):
        _fd_enlace = os.open(_d, os.O_RDONLY)
        try:
            os.fsync(_fd_enlace)
        finally:
            os.close(_fd_enlace)
        if _d == RAIZ:
            break
        _d = os.path.dirname(_d)
    # Arte de mandos: copia atómica como engine/.
    fuente = os.path.join(RAIZ, upstream_dir, "peanuts-native",
                          ARTE_ORIGEN)
    destino = os.path.join(RAIZ, ARTE_DESTINO)
    if _ya_en_sitio(fuente, destino, ARTE_SHA256):
        ya += 1  # r243 (09-1): el arte tambien
    else:
        fd, temporal = tempfile.mkstemp(dir=RAIZ, prefix=".reunir-")
        try:
            with os.fdopen(fd, "wb") as salida, \
                    open(fuente, "rb") as entrada:
                shutil.copyfileobj(entrada, salida)
                salida.flush()
                os.fsync(salida.fileno())
            _copymode_sin_especiales(fuente, temporal)
            _fd_cm = os.open(temporal, os.O_RDONLY)
            try:
                os.fsync(_fd_cm)
            finally:
                os.close(_fd_cm)
            if sha256(temporal) != ARTE_SHA256:
                print(f"ERROR: copia corrupta: {ARTE_DESTINO}")
                return 1
            os.replace(temporal, destino)
        finally:
            if os.path.lexists(temporal):
                os.unlink(temporal)
    _fd_dir = os.open(os.path.dirname(destino), os.O_RDONLY)
    try:
        os.fsync(_fd_dir)
    finally:
        os.close(_fd_dir)
    print(f"motor reunido: {copiados} copiados, {propios} propios"
          + (f", {ya} ya en su sitio" if ya else "")
          + (f" ({len(reconstruidos)} desde parche)"
             if reconstruidos else "")
          + f", {len(filas)} en total; controller-art.txt "
          "copiado (sha256 afirmado)")
    return 0


def _sufijo_comun(a, b):
    pa, pb = a.split("/"), b.split("/")
    n = 0
    while n < len(pa) and n < len(pb) and pa[-1 - n] == pb[-1 - n]:
        n += 1
    return n


def generar_manifiesto(upstream_dir):
    _bloquear()
    indice = {}
    for repo in REPOS:
        base = os.path.join(RAIZ, upstream_dir, repo)
        if not os.path.isdir(base):
            print(f"ERROR: no existe {base}")
            return 1
        for dp, dn, fn in os.walk(
                base, onerror=_walk_error_upstream):
            dn[:] = [d for d in dn if d.casefold() != ".git"
                     and not os.path.islink(os.path.join(dp, d))]
            for nombre in fn:
                ruta = os.path.join(dp, nombre)
                # Un symlink upstream indexado generaría una fila
                if os.path.islink(ruta) \
                        or not os.path.isfile(ruta):
                    continue
                indice.setdefault(sha256(ruta), []).append(
                    (repo, os.path.relpath(ruta, base)))
    for generado in GENERADOS:
        if os.path.isdir(os.path.join(RAIZ, generado)):
            print(f"AVISO: {generado} presente; generado, no entra "
                  "en el manifiesto")
    for rel_d in symlinks_carpeta_engine():
        print(f"ERROR: symlink de carpeta en engine/ "
              f"al generar: {rel_d}")
        return 1
    en_engine = archivos_engine()
    if len(en_engine) < 1000:
        print(f"ERROR: solo {len(en_engine)} archivos en "
              "engine/ al generar el manifiesto (¿sin reunir "
              "el motor?); no se escribe nada")
        return 1
    filas = []
    for rel in en_engine:
        if os.path.islink(os.path.join(RAIZ, rel)) \
                or not os.path.isfile(os.path.join(RAIZ, rel)):
            print(f"ERROR: symlink/no regular en engine/ al "
                  f"generar: {rel}")
            return 1
        digest = sha256(os.path.join(RAIZ, rel))
        candidatos = indice.get(digest, [])
        if not candidatos:
            filas.append((rel, "propio", "-", digest))
            continue
        preferido = ("nxnative" if rel.startswith("engine/apple/")
                     else "peanuts-native")
        candidatos.sort(key=lambda c: (c[0] != preferido,
                                       -_sufijo_comun(rel, c[1]),
                                       len(c[1]), c[1]))
        repo, origen = candidatos[0]
        filas.append((rel, repo, origen, digest))
    # Parcheado (r95): si el propio pasa a casar con upstream
    # o desaparece, PARCHES queda caducado y preparar/reunir
    # fallarían lejos de la causa; se para aquí, sin escribir.
    _por_destino = {f[0]: f for f in filas}
    for _destino in PARCHES:
        if _por_destino.get(_destino, (None, None))[1] \
                != "propio":
            print(f"ERROR: {_destino} ya no es propio en "
                  "engine/ (¿idéntico a upstream o ausente?); "
                  "quita su entrada de PARCHES en "
                  "ci_reunir_motor.py antes de regenerar")
            return 1
    # Aviso anti-deriva (CI #23)
    if sum(1 for f in filas if f[1] != "propio") < 1000:
        print("ERROR: menos de 1000 filas upstream al generar "
              "el manifiesto (¿clon vacío o en otro commit?); "
              "no se escribe nada")
        return 1
    anteriores = {}
    if os.path.isfile(MANIFIESTO):
        for destino, repo, _origen, digest in leer_manifiesto():
            if repo == "propio":
                anteriores[destino] = digest
    cambiados = [rel for rel, repo, _o, digest in filas
                 if repo == "propio" and anteriores.get(rel) != digest]
    fd, temporal = tempfile.mkstemp(
        dir=os.path.dirname(MANIFIESTO),
        prefix=".motor-origenes.tsv.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8",
                       newline="\n") as f:
            f.write("# destino\trepo\torigen\tsha256 — "
                    "generado por "
                    "tools/ci_reunir_motor.py "
                    "--generar-manifiesto\n")
            for repo, info in REPOS.items():
                f.write(f"# {repo} {info['url']} commit "
                        f"{info['commit']} ({info['nota']})\n")
            f.write("# propio = código nuestro/modificado, "
                    "vive en el repo\n")
            for fila in filas:
                f.write("\t".join(fila) + "\n")
            f.flush()
            os.fsync(f.fileno())
        os.chmod(temporal, 0o644)
        _fd_ch = os.open(temporal, os.O_RDONLY)
        try:
            os.fsync(_fd_ch)
        finally:
            os.close(_fd_ch)
        # Validar el temporal antes del replace
        try:
            if leer_manifiesto(temporal) != filas:
                print("ERROR: el manifiesto generado no "
                      "devuelve las filas exactas al "
                      "releerlo; no se escribe nada")
                return 1
        except SystemExit as e:
            print(f"ERROR: el manifiesto generado no "
                  f"valida ({e}); no se escribe nada")
            return 1
        os.replace(temporal, MANIFIESTO)
        _fd_dir = os.open(os.path.dirname(MANIFIESTO),
                          os.O_RDONLY)
        try:
            os.fsync(_fd_dir)
        finally:
            os.close(_fd_dir)
    finally:
        if os.path.lexists(temporal):
            os.unlink(temporal)
    propios = sum(1 for f in filas if f[1] == "propio")
    print(f"manifiesto: {len(filas)} archivos ({propios} propios, "
          f"{len(filas) - propios} de upstream)")
    for rel in cambiados:
        print(f"AVISO: propio nuevo o modificado, subir también: {rel}")
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 allow_abbrev=False)
    modo = ap.add_mutually_exclusive_group()
    modo.add_argument("--check", action="store_true",
                      help="solo comparar engine/ contra el manifiesto")
    modo.add_argument("--generar-manifiesto", action="store_true")
    if any(a in ("-h", "--help")
           for a in sys.argv[1:]) and len(sys.argv) > 2:
        ap.error("--help con argumentos extra")
    for _flag in ("--check", "--generar-manifiesto"):
        if sys.argv[1:].count(_flag) > 1:
            ap.error(f"{_flag} repetido")
    ap.add_argument("--upstream-dir",
                    help="carpeta con los clones peanuts-native/ y nxnative/")
    args = ap.parse_args()
    _up = [a for a in sys.argv[1:]
           if a == "--upstream-dir"
           or a.startswith("--upstream-dir=")]
    if len(_up) > 1 or args.upstream_dir == "":
        ap.error("--upstream-dir repetido o vacio")
    os.chdir(RAIZ)
    if args.generar_manifiesto:
        return generar_manifiesto(args.upstream_dir or "upstream")
    if args.check:
        # Sin --upstream-dir explícito no se exige el clon
        filas, errores = comprobar(args.upstream_dir)
        _imprimir_errores(errores)  # r121-2
        if errores:
            print(f"check: {errores.total} diferencias exactas (arriba)")
            return 1
        propios = sum(1 for f in filas if f[1] == "propio")
        print(f"check OK: engine/ = manifiesto ({len(filas)} archivos, "
              f"{propios} propios, hashes exactos) y fuentes-motor.txt cubierto")
        return 0
    upstream = args.upstream_dir or "upstream"
    rc = reunir(upstream)
    if rc:
        return rc
    _filas, errores = comprobar(upstream, exigir_fuentes=False)
    _imprimir_errores(errores)  # r121-2
    return 1 if errores else 0


if __name__ == "__main__":
    sys.exit(main())
