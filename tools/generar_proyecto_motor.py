#!/usr/bin/env python3
"""Genera ios/project.yml y engine/manifests/fuentes-motor.txt.

Fuentes de PeanutsMotor por reglas (espejo del CMakeLists original
con la mitad Apple de nxnative): nada a mano archivo a archivo, las
exclusiones explícitas y con motivo. Uso:

    python3 tools/generar_proyecto_motor.py           # escribe
    python3 tools/generar_proyecto_motor.py --check   # CI: sale 1 si caducó
"""
import argparse
import glob
import json
import os
import re
import struct
import sys
import tempfile

RAIZ = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
os.chdir(RAIZ)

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

# (patrón, motivo) — todo lo que el glob traería y NO entra, y por qué.
EXCLUIR = [
    ("engine/peanuts/gfx/nvn/nvn_tex.c", "duplicado: entra el de apple/gfx/nvn (mismos símbolos, layout Metal)"),
    ("engine/peanuts/gfx/tex/nvn_deswizzle.c", "duplicado: entra el de apple/gfx/tex"),
    ("engine/apple/front/front_peanuts.m", "front por defecto de la tanda 4: entra front_ios.m real"),
    ("engine/peanuts/peanuts/import/nximport_cli.c", "CLI de escritorio, no va en el IPA"),
    ("engine/peanuts/host/hle_audio.c", "versión Android (AAudio): entra la Apple de nxnative (CoreAudio)"),
    ("engine/peanuts/host/hle_movie.c", "versión Android (AMediaCodec): entra la Apple de nxnative"),
    ("engine/peanuts/host/hle_movie_av1.c", "versión Android (NdkMediaCodec): entra la Apple (VideoToolbox+dav1d)"),
    ("engine/peanuts/gfx/nvn/nvn_dirty.c", "versión anterior sin sparse/shadow/log: entra la de apple/gfx/nvn (nxnative + mp_fail/hold de Peanuts, tanda 32)"),
    ("engine/peanuts/peanuts/pack_worker/", "pack_worker.c del original no compila como TU: el runner en proceso es engine/puente/PackerBackend.c (CPython embebido) + scripts/pack_ios.py en tools.zip; comprobar_mods_estaticos afirma que PackerBackend.c sigue en las fuentes"),
    ("engine/peanuts/mods/", "mods ctgp/dbfz sin TU propia: van estáticos incluidos en la TU de engine/peanuts/host/hle_mod.c (g_static_mods, gates 35-37) como promete engine/manifests/peanuts-portable.md; comprobar_mods_estaticos afirma los tres #include y el registro, y CI afirma mk8_cups_attach/mk8_hud_attach/dbfz_aspect_attach desde hle_mod.o en el linkmap"),
]

# Reglas de inclusión (glob relativo a la raíz del repo). Globs por
INCLUIR = list((
    "engine/puente/*.c engine/puente/*.m engine/apple/plat/*.c "
    "engine/apple/plat/*.m engine/apple/gpb/*.c engine/apple/gpb/*.m "
    "engine/apple/front/*.m engine/apple/host/*.m "
    "engine/apple/host/*.c engine/apple/gfx/nvn/*.m "
    "engine/apple/gfx/nvn/*.c engine/apple/gfx/tex/*.c "
    "engine/apple/gfx/tex/*.m engine/apple/gfx/gl/*.m "
    "engine/apple/gfx/vk/*.m engine/apple/gfx/vk/*.cpp "
    "engine/peanuts/host/*.c engine/peanuts/host/entry.S "
    "engine/peanuts/gfx/*.c engine/peanuts/gfx/nvn/*.c "
    "engine/peanuts/gfx/nvn/*.S engine/peanuts/peanuts/*.c "
    "engine/peanuts/peanuts/profile/*.c "
    "engine/peanuts/peanuts/coop/*.c engine/peanuts/peanuts/net/*.c "
    "engine/peanuts/peanuts/import/*.c "
    "engine/peanuts/peanuts/rt/mods/*.cpp "
    "engine/peanuts/peanuts/rt/shim/*.cpp "
    "engine/peanuts/peanuts/rt/*.cpp "
    "engine/peanuts/third_party/libvpx/**/*.c "
    "engine/peanuts/third_party/dav1d/src/*.c "
    "engine/peanuts/third_party/dav1d/config/tmpl/*.c "
    "engine/peanuts/third_party/dav1d/src/arm/cpu.c "
    "engine/peanuts/third_party/dav1d/src/arm/64/*.S "
    "engine/peanuts/third_party/mbedtls/library/*.c "
    "engine/peanuts/third_party/zstd/zstddeclib.c "
    "engine/peanuts/third_party/bc_decoder/*.cpp "
    "engine/peanuts/third_party/astc/video_core/textures/astc.cpp "
    "engine/apple/third_party/spirv-cross/*.cpp "
    ).split())


def _excluida(f):
    # Exacta o carpeta (con / final)
    return any(f == e or (e.endswith("/") and f.startswith(e))
               for e, _ in EXCLUIR)


def comprobar_mods_estaticos(texto_hle_mod, fuentes_lista):
    """Ronda 102: las dos exclusiones de paridad no son huecos.

    ctgp/dbfz no tienen TU propia porque hle_mod.c los incluye
    estáticos y los registra en g_static_mods (gates 35-37); si un
    #include o el registro cae, la exclusión de EXCLUIR pasaría a
    esconder una función ausente con CI verde. pack_worker.c no
    compila porque el runner en proceso es PackerBackend.c: si
    esa fuente cae de la lista, el packer queda sin runner.
    """
    for pieza in ('#include "../mods/ctgp/mk8_cups.c"',
                  '#include "../mods/ctgp/mk8_hud.c"',
                  '#include "../mods/dbfz/dbfz_aspect.c"',
                  "g_static_mods", "mk8_cups_attach",
                  "mk8_hud_attach", "dbfz_aspect_attach"):
        if pieza not in texto_hle_mod:
            raise SystemExit(
                "mods ctgp/dbfz: hle_mod.c ya no trae "
                f"{pieza!r} (la exclusión de engine/peanuts/mods/ "
                "escondería la función; restaura el include/"
                "registro estático o compila los mods como TU)")
    if "engine/peanuts/host/hle_mod.c" not in fuentes_lista:
        raise SystemExit(
            "mods ctgp/dbfz: hle_mod.c fuera de las fuentes "
            "(los mods estáticos no enlazarían)")
    if "engine/puente/PackerBackend.c" not in fuentes_lista:
        raise SystemExit(
            "pack_worker: PackerBackend.c fuera de las fuentes "
            "(sin runner en proceso del packer; la exclusión de "
            "pack_worker/ escondería la función)")


# Centinelas: si el árbol está a medias
CENTINELAS = tuple((
    "engine/peanuts/host/main.c engine/apple/front/front_ios.m "
    "engine/apple/gfx/nvn/nvn_mtl.m engine/apple/plat/plat_apple.c "
    "engine/puente/PeanutsMotor.c "
    ).split())


# Patrones que hoy casan cero a propósito
PATRONES_FUTUROS = set((
    "engine/apple/gpb/*.m engine/apple/plat/*.m engine/puente/*.m "
    ).split())


# Extensiones vigiladas: si ningun glob las incluye
EXTENSIONES_VIGILADAS = frozenset((
    "3ds 3gp 7z a aab aac aar ac ada adb adoc ads agda age ai aiff "
    "air am amr anyhit apikey apk apks app appex appimage applescript "
    "arrow asc asf asm aspx astc auth avi avif avro awk azw3 bak bash "
    "basis bat bazel bc beam bib bin blend bmp bp build bundle bz2 "
    "bzl c c++ c4d cab cabal caffemodel callable capnp car cc ccache "
    "cci ccm cer cfg cg cginc chd chm cia cjs ckpt cl clap class clj "
    "cljc cljs closesthit cmake cmd com command comp compute conf "
    "cookie core cp cpp cppm cr cr2 crate crt crx cs csh cshtml cso "
    "csproj css csv cts cu cubin cue cuh cxi cxx d dae dart dat db "
    "dds deb def der dex dext di diff djvu dll dmg dmx dng doc docx "
    "dol ds dsym duckdb dxil dylib ear efi el elf elm entitlements "
    "env epub erb erl ex exe exp exr exs f f03 f08 f18 f77 f90 f95 "
    "fatbin fbs fbx feather fig fish flac flatpak flv for frag "
    "framework fs fsh fsi fsproj fsx ftn fx g4 gb gba gcda gch gcm "
    "gcno gcz gem gemspec geom gguf gif glb gleam glsl glslf glslv "
    "gltf gn gni go gpg gpr gql gradle graphql groovy gs gsh gyp gypi "
    "gz h5 hdf5 hdr heic heif hi hip hlsl hlsli hrl hs hta htm html "
    "hx i ico idb idr ii ilk img indd inf ini intentdefinition ipa "
    "ipp ips iso ispc ixx jar java jks jl joblib jpeg jpg js json5 "
    "jsonc jsonlz4 jsx jxl kdbx kernel kext key keystore ko ksh kt "
    "kts ktx ktx2 l la lalrpop ldb ldf lean less lhs lib lisp ll lo "
    "log lua luac lz4 lzma m m4 m4a m4v manifest map mat max md2 md3 "
    "mdf mds mesh metal metallib mi mid midi mii minisig mjs mk mkv "
    "ml mli mlir mlmodel mlmodelc mlpackage mm mobi modulemap mojo "
    "mom momd mov move mp3 mp4 msi msl mts nasm nca ncz nds nef nes "
    "nib nim nimble ninja node npdm npy npz nrg nro nso nsp nsz nupkg "
    "o obj odin odp ods odt ogg onnx opus orc org orig otf ova ovf "
    "ovpn p12 pak parquet pas patch pbp pch pcm pdb pdf pem pest pfx "
    "pgp phar php pkg pkl pl plist plugin ply pm png podspec ppk ppt "
    "pptx prefpane pri private pro profdata profraw properties props "
    "proto ps ps1 psd psd1 psm1 pt pth ptx pup purs pvr pxd pyc pyd "
    "pyo pyx qcow2 qlgenerator r rahit rake rar raw razor rb rc rcall "
    "rchit re reality reg rei rej res resx rgen rint rkt rlib rmeta "
    "rmiss rom rpl rpm rpx rs rsp rst rtf rvz s safetensors sass "
    "saver sbt sc scala scm scn scnp scpt scss secrets self session "
    "sfc shader sig sketch slang sln smd sml snap snupkg so sol spirv "
    "sprx spv spvasm sql sqlite sst stl storyboard strings "
    "stringsdict sv svelte svg svh swf swift swiftinterface "
    "swiftmodule swp sx sycl sys systemextension tact tar targets "
    "task tbd tbz2 tcl tcs tcsh td tes tesc tese tex tflite tga tgz "
    "thrift tif tiff tik tlb tmp tokens tpp ts tsx ttf txz usda usdc "
    "usdz v vala vb vbproj vbs vcxproj vdi vert vhd vhdl vhdx vmdk "
    "vob vpk vs vsh vsix vst3 vue vy wad war wasm wav wbfs webm webp "
    "weights wgsl whl wma wmv woff woff2 wsf wsh wud wux xaml xapk "
    "xbe xbel xcarchive xcassets xcconfig xcdatamodel xcdatamodeld "
    "xcfilelist xcframework xci xcmappingmodel xcodeproj xcprivacy "
    "xcscheme xcstrings xctest xcworkspace xcz xd xex xib xls xlsx "
    "xml xpc xpi xz y zig zip zon zsh zst "
    "sh ash dash mksh pwsh nu xonsh elvish cob cbl crl csr p7b p7c "
    "p7m p7s p8 p10 sigstore lzo arj appx msix appxbundle "
    "msixbundle nix apinotes xctestplan dump crash icns caf eps xcf "
    "mdb accdb wallet keychain mobileprovision provisionprofile "
    "mobileconfig truststore cacerts bks jceks keytab krb5cc hex "
    "srec s19 fw fd drv ocx mui cat msp vcproj filters suo "
    "xcuserstate xcsettings xcworkspacedata mdimporter lv2 vst aax "
    "dssi ladspa component dill hprof jfr etl evtx mdmp vmx nvram "
    "bios cap axf out btm kix jse sct mst cpl olb sty cls dtx qmd "
    "rmd fnl janet hy awb dvf ra rm aif au snd mka ogv spx ora kra "
    "sai ma mb lwo off wrl x3d abc vdb etc1 pkm hh hxx inl idl "
    "webidl avdl avsc ddl prisma ipynb pyi pyw fxh psh hsaco "
    "coreml "
    "1pux adf agekey atr br ccd cdi cert certificate cookies "
    "cred credentials creds dmp dms dsk ecdsa ed25519 enc "
    "encrypted gbc gdi gg har hdf hmac ipf jag jwk jwks kdb "
    "keychain-db keyfile keyring keys lnx minisign mnemonic "
    "n64 ndf ngp nkit nup otp p7 passwd pcap pcapng pce "
    "pickle pk3 pk4 pkcs12 pkcs8 pnk priv rsa scr secret shm "
    "signature smc sms spc sqlite3 tap tfplan tfstate tfvars "
    "token totp tzx v64 vault wal wsc x509 z64 zso cosign "
    "sbom spdx cdx vex seed xprv wif mozlz4 ciso wia sfo cetk "
    "h3 sna z80 trd scl fdi sparseimage tlz lz pxi ply oga "
    "m4b ape wv dsf dff kar "
    "tf hcl rego dhall jsonnet libsonnet kdl ron "
    "hjson cson sdf dbf journal torrent aria2 "
    "crdownload download part lnk url egg warc "
    "cbz cbr xps azw fb2 lit hlp dvi aux m3u m3u8 "
    "pls xspf mpg mpeg m2ts f4v mxf ac3 dts jp2 "
    "qoi pcx pfm pam pbm pgm ppm pnm xbm xpm mng "
    "apng cur ani aep prproj drp fcpxml als flp "
    "rpp cpr band aup3 sesx musicxml mxl mscz sib "
    "musx gp5 cr3 crw arw srf sr2 raf orf rw2 pef "
    "srw x3f iiq 3fr kdc dcr mos erf mef nrw ast "
    "omp mpi fftw3 blas lapack pkcs7 p7r srl rnd "
    "sec mem dd qcow box hdd pvm utm ace zoo arc "
    "lha sit hqx uue par2 z01 d64 prg adz rap rif "
    "kip kirbi psafe3 intoto dsse pprof "
    "heapsnapshot cpuprofile "
    "msc sar dwp yasm gas fasm masm tasm rgs tlh tli odl midl acf rpc xdr dml psql mysql nc cdf rds rdata keras pb param mnn tnn uff plan trt openvino star starlark nf cwl wdl smk sas sps do dta sav por mlx slx mdl swiftdoc clip csp procreate ram nomad consul neon dist markdown ins ltx wiki creole textile pod man text err trace debug info warn psv ssv xlsm numbers pages keynote wpd usd eot fon fnt bdf pcf wat wast wit cairo fe huff yul pp dpr dfm lpr hsc mly mll bas frm ctl pag dsr dob dsn dws edn rktl scrbl ss php3 php4 php5 phps phtml ctp ru haml slim moon tl teal sed dbml astro mdx coffee litcoffee iced ls styl stylus postcss xhtml xsl xslt rss atom jsonl user adm adml admx gpo pol appinstaller mpkg sub vxd swiftpm macho flatbuf meson mill bazelrc buckconfig plzconfig "
    "3dsx smdh dsi mai xcp tbz litertlm engine bip39 nuspec apkm odex vdex art qml qrc ui vapi eex heex leex gd rpy ink mdc mod xm it s3m ttc dfont dwg dxf step stp iges igs 3mf amf gcode scad fcstd kfx azw4 cb7 xlsb pptm docm dotx xltx potx shp shx prj geojson kml gpx ipc zarr mar rockspec uc gdscript tscn tres unity prefab uasset umap intersect nims "
    "slnx pbxproj xcplayground playground ld ggml bsp dem srm mcr gci dockerfile containerfile dfy fst fsti sci sce wxm gms mzn dzn zpl lp mps cip fzn func circom clar "
    "sz zz zpaq lzh webloc desktop service socket timer mount automount swap target path slice scope device nspawn container volume network kube fift tolk sway noir leo conda "
    "lidr lagda opam just hocon litert dockerignore npmignore eslintignore prettierignore code-workspace sublime-project sublime-workspace packer vagrant ansible helm k8s editorconfig "
    "knip lefthook renovate rspack rolldown parcel swc vitest jest trivy grype syft nickel ncl dhall jsonnet kdl ron hjson cson bzl selenium karma jasmine cucumber protractor testcafe nightwatch wdio kustomize helmfile goreleaser spectral kson tml pyson hcl2 sinon enzyme tape qunit chromatic percy backstop happo argos codacy qodana veracode stories golden baseline fixture spy fake dummy istanbul bugsnag rollbar honeybadger airbrake raygun logrocket fullstory amplitude mixpanel launchdarkly statsig splitio optimizely growthbook flagsmith configcat unleash flipt devcycle eppo vwo abtasty kameleoon rollout cohort audience targeting allocation lcov junit cobertura jacoco gcov heapio segmentio rudderstack snowplow matomo piwik clicky chartbeat parsely comscore nielsen quantcast funnel conversion churn ltv engagement umami fathom pirsch goatcounter ackee shynet tinylytics webalizer awstats simpleanalytics counterdev countly heatmap sessionreplay visitor pageview bounce hotjar mouseflow luckyorange smartlook inspectlet crazyegg sessioncam quantummetric contentsquare medallia qualtrics survicate csat questionnaire respondents satisfaction testimonial trackjs loggly papertrail splunk scalyr axiom betterstack highlight openreplay mparticle tealium dynamicyield clickstream scrolldepth deadclick formanalytics userjourney hubspot marketo pardot eloqua braze iterable customerio onesignal pushwoosh airship clevertap moengage journeys campaigns audiences segments webpush intercom zendesk freshdesk helpscout chatwoot mailchimp sendgrid mailgun postmark sparkpost klaviyo activecampaign inbox tickets helpdesk newsletters subscribers drift crisp olark smartsupp livechat tawkto gosquared userlike helpshift kayako deskpro groovehq statuspage pagerduty opsgenie victorops xmatter incidentio rootly firehydrant blameless alertops squadcast ilert incidents escalations rotations postmortems responders pipedrive closeio freshsales zoho insightly nutshell sugarcrm vtenext odoo erpnext attio capsulecrm deals leads quotes invoices opportunities gusto rippling deel hibob personio factorialhr workable greenhouse leverhq ashbyhq smartrecruiters bamboohr payrolls payslips employees candidates timesheets quickbooks xero freshbooks waveapps sageintacct netsuite dynamics365 sapconcur expensify ramp brex relay ledgers journals receipts expenses budgets forecasts taxreturns docusign pandadoc hellosign dropboxsign adobesign signnow eversign rightsignature signaturit yousign scrivle anvilapi covenants agreements signatures clauses addendums exhibits affidavits notaries "
    ).split())


def _walk_error_engine(e):
    # r115-5: el barrido de fuentes() caminaba engine/
    # sin onerror; una subcarpeta ilegible se saltaba en
    # silencio y la fuente no incluida dentro de ella
    # nunca se nombraba (justo lo que el barrido busca).
    raise SystemExit(
        f"engine/ ilegible en el barrido de fuentes: "
        f"{e.filename or e}: {e.strerror or e}")


def fuentes():
    # Exclusión que ya no existe = caducada
    for e, _m in EXCLUIR:
        if not os.path.exists(e.rstrip("/")):
            parcial = not os.path.exists("ios/project.yml")
            raise SystemExit(
                f"{'árbol sin reunir (parcial por diseño), exclusión aún sin destino' if parcial else 'exclusión caducada (no existe)'}: {e}")
    out = []
    # r116-10: «f not in out» sobre la lista era
    # cuadratico en el bucle de patrones y en el
    # barrido de engine/ (out supera las 400 fuentes);
    # conjunto espejo mantenido al anadir, sin cambiar
    # el orden de salida.
    out_set = set()
    for patron in INCLUIR:
        coincidencias = sorted(glob.glob(patron, recursive=True))
        if not coincidencias and patron not in PATRONES_FUTUROS:
            raise SystemExit(f"patrón sin coincidencias: {patron} "
                             "(¿carpeta renombrada en upstream?)")
        for f in coincidencias:
            if _excluida(f):
                continue
            if {p.casefold() for p in f.split("/")} & {
                    "tests", "test"} or (
                    "/dav1d/" in f and (
                        f.lower().endswith(
                            ("_tmpl.c", "_tmpl.s"))
                        or f.lower().endswith("/util.s"))):
                continue
            if os.path.islink(f):
                raise SystemExit(f"fuente symlink no admitida: {f}")
            if not os.path.isfile(f):
                # Un FIFO/carpeta con nombre de fuente
                raise SystemExit(f"fuente no regular: {f}")
            if f not in out_set:
                out.append(f)
                out_set.add(f)
    # r110-4: dos fuentes que solo difieren en caja son
    # el mismo archivo en APFS (las cabeceras ya se
    # afirmaban en comprobar_cabeceras; las fuentes no):
    # project.yml las listaba dos veces y Xcode compilaba
    # una sola en silencio.
    _por_caja = {}
    for f in out:
        _clave = f.casefold()
        if _clave in _por_caja and _por_caja[_clave] != f:
            raise SystemExit(
                f"fuentes que solo difieren en caja: "
                f"{_por_caja[_clave]} y {f}")
        _por_caja[_clave] = f
    faltan = [c for c in CENTINELAS if c not in out_set]
    if faltan or len(out) < 400:
        raise SystemExit(f"árbol incompleto: {len(out)} fuentes, "
                         f"faltan centinelas {faltan} (¿sin reunir "
                         "el motor? ci_reunir_motor.py primero)")
    # Carpeta del motor: todo fuente compila o
    NO_COMPILA = {
        # Incluido por los .S de dav1d/src/arm/64
        "engine/peanuts/third_party/dav1d/src/arm/asm.S",
        # Incluido como cabecera por el hle_movie de apple/host.
        "engine/peanuts/third_party/stb_vorbis/stb_vorbis.c",
        # Shader de la herramienta dmsh_pull.py
        "engine/apple/tools/dmsh_pull.metal",
    }
    for dp, dn, fn in os.walk(
            "engine", onerror=_walk_error_engine):
        # No descender a generados/vendor
        dn[:] = [d for d in dn
                 if os.path.join(dp, d).casefold() not in (
                     "engine/packer-stage", "engine/kits/target",
                     "engine/kits/vendor")
                 and not (os.path.join(dp, d).casefold()
                          .startswith("engine/traductor/")
                          and d.casefold() in ("bin", "obj"))]
        for d in dn:
            ruta_d = os.path.join(dp, d)
            if os.path.islink(ruta_d) and ruta_d != (
                    "engine/peanuts/peanuts/rt/include/"
                    "core/mods"):
                raise SystemExit(
                    f"symlink de carpeta en engine/: {ruta_d} "
                    "(esconde fuentes del barrido o las mete "
                    "por el enlace)")
        for nombre in sorted(dn + fn):
            f = os.path.join(dp, nombre)
            if ({p.casefold() for p in f.split("/")} & {
                    "tests", "test"}
                    or ("/dav1d/" in f and f.lower().endswith(
                        ("_tmpl.c", "_tmpl.s", "/util.s")))
                    or f.casefold() in {
                        n.casefold() for n in NO_COMPILA}
                    # Solo el primer nivel y .metal exacto
                    or (dp == "engine/apple/gfx/msl"
                        and nombre.endswith(".metal")
                        and not nombre.startswith("."))
                    # Único symlink de carpeta conocido:
                    or f == ("engine/peanuts/peanuts/rt/"
                             "include/core/mods")
                    or f.startswith(
                        "engine/peanuts/peanuts/rt/include/"
                        "core/mods/")
                    # Los .rs de kits los compila cargo
                    or (f.startswith("engine/kits/")
                        and nombre.lower().endswith(".rs"))
                    # Los .cs del traductor los compila
                    or (f.startswith("engine/traductor/")
                        and nombre.lower().endswith(".cs"))
                    or f == ("engine/apple/tools/dmsh_xlate/"
                             "Program.cs")
                    or f in ("engine/traductor/"
                             "dmsh_xlate_ios.csproj",
                             "engine/apple/tools/dmsh_xlate/"
                             "dmsh_xlate.csproj")):
                continue
            if ("." in nombre
                    and nombre.rsplit(".", 1)[-1].lower() in EXTENSIONES_VIGILADAS
                    and f not in out_set and not _excluida(f)):
                raise SystemExit(
                    f"fuente en engine/ que ningún glob incluye: "
                    f"{f} (añade el patrón a INCLUIR o exclúyela "
                    "en EXCLUIR con motivo)")
    # Ronda 102: exclusiones de paridad vigiladas, no huecos
    # silenciosos (ver comprobar_mods_estaticos y EXCLUIR).
    # r118-10: hle_mod.c se leia entero sin tope ni
    # red (ausente/ilegible = traceback tras el
    # barrido entero). Acotado y nombrado.
    try:
        with open("engine/peanuts/host/hle_mod.c", "rb") as fh:
            _hle = fh.read((16 << 20) + 1)
    except OSError as e:
        raise SystemExit(
            f"hle_mod.c ilegible: {e.strerror or e}")
    if len(_hle) > 16 << 20:
        raise SystemExit("hle_mod.c pasa de 16 MiB")
    comprobar_mods_estaticos(
        _hle.decode("utf-8", errors="replace"), out)
    print("exclusiones de paridad vigiladas: mods ctgp/dbfz "
          "estáticos en hle_mod.c; pack_worker sustituido por "
          "PackerBackend.c + pack_ios.py")
    seguras = set(
        "abcdefghijklmnopqrstuvwxyz"
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./+-")
    for f in out:
        if any(c not in seguras for c in f) or any(
                parte in ("", ".", "..")
                or parte.endswith(".")
                for parte in f.split("/")):
            raise SystemExit(
                f"ruta de fuente no segura como escalar YAML "
                f"plano ni patrón .gitignore: {f!r} (renómbrala; "
                "project.yml la emite sin comillas)")
    return out


def flags(f):
    if f == "engine/peanuts/host/main.c":
        return ["-Dmain=peanuts_host_main"]
    if "/third_party/" in f:
        # r107-10 ABIERTO: -w ciega la puerta de avisos de
        # ios.yml para lo vendorizado; clang no reactiva
        # categorias tras -w (probado local), asi que
        # exceptuar exige enumerar -Wno-* y medir en CI.
        fl = ["-w", "-O2"]
        if "/dav1d/" in f:
            fl.append("-D_GNU_SOURCE")
        return fl
    if "/peanuts/rt/" in f:
        return ["-Wno-unused-parameter", "-Wno-unused-function",
                "-Wno-unused-variable", "-Wno-unused-but-set-variable",
                "-Wno-missing-field-initializers"]
    return []


INCLUDES = ["$(SRCROOT)/../" + _s for _s in (
    "engine/gen engine/puente engine/kits/include engine/apple/host "
    "engine/peanuts/host engine/peanuts/gfx/nvn "
    "engine/peanuts/gfx/nvn/include engine/peanuts/gfx/tex "
    "engine/peanuts/peanuts engine/peanuts/peanuts/profile "
    "engine/peanuts/peanuts/coop engine/peanuts/peanuts/net "
    "engine/peanuts/peanuts/import engine/peanuts/peanuts/rt "
    "engine/peanuts/peanuts/rt/shim engine/peanuts/peanuts/rt/include "
    "engine/apple/gfx/nvn engine/apple/gfx/tex engine/apple/gfx/gl "
    "engine/apple/gfx/vk engine/apple/front engine/apple/gpb "
    "engine/peanuts/third_party engine/peanuts/third_party/libvpx "
    "engine/peanuts/third_party/libvpx/config "
    "engine/peanuts/third_party/dav1d "
    "engine/peanuts/third_party/dav1d/include "
    "engine/peanuts/third_party/dav1d/config "
    "engine/peanuts/third_party/dav1d_config "
    "engine/peanuts/third_party/mbedtls/include "
    "engine/peanuts/third_party/stb "
    "engine/peanuts/third_party/stb_vorbis "
    "engine/peanuts/third_party/bc_decoder "
    "engine/peanuts/third_party/astc "
    "engine/peanuts/third_party/vulkan-headers/include "
    "engine/apple/third_party/spirv-cross "
    "engine/packer-stage/Python.xcframework/ios-arm64/Python.framework/Headers "
    ).split()]

# Espejo iOS de HOST_FRAMEWORKS
FRAMEWORKS = list((
    "Metal MetalFX QuartzCore CoreAudio AudioToolbox AVFoundation "
    "AVFAudio VideoToolbox CoreMedia CoreVideo CoreGraphics "
    "GameController CoreMotion CoreHaptics CoreBluetooth CoreText "
    "ImageIO UniformTypeIdentifiers Network UIKit Foundation "
    "CoreFoundation Security WebKit UserNotifications Photos "
    "SystemConfiguration CFNetwork "
    # r128 (01-6): los que Swift importa (SwiftUI/CryptoKit/
    # BackgroundTasks y Combine por ObservableObject), explicitos
    # en vez de depender solo del autolink de modulos Swift.
    "SwiftUI CryptoKit BackgroundTasks Combine "
    # r238 (02-6): MADimFlashingLightsEnabled en front_ios.m
    "MediaAccessibility "
    ).split())


def project_yml(fs):
    lineas = []
    a = lineas.append
    lineas += """# Generado por tools/generar_proyecto_motor.py — no editar a mano.
# Motor entero en PeanutsMotor, enlazado con -force_load: los
# servicios se registran por secciones Mach-O/constructores sin
# referencias y la extracción normal los tiraba. Dead-strip sí.
name: PeanutsIOS
options:
  bundleIdPrefix: dev.peanuts
  deploymentTarget:
    iOS: "26.0"
targets:
  PeanutsMotor:
    type: library.static
    platform: iOS
    sources:""".splitlines()
    for f in fs:
        fl = flags(f)
        if fl:
            a(f"      - path: ../{f}")
            a(f"        compilerFlags: [{', '.join(repr(x) for x in fl)}]")
        else:
            a(f"      - ../{f}")
    lineas += """    settings:
      base:
        PRODUCT_NAME: PeanutsMotor""".splitlines()
    a("        HEADER_SEARCH_PATHS: " + " ".join(INCLUDES))
    lineas += """        GCC_C_LANGUAGE_STANDARD: gnu11
        CLANG_CXX_LANGUAGE_STANDARD: gnu++20
        CLANG_ENABLE_OBJC_ARC: YES""".splitlines()
    a('        GCC_OPTIMIZATION_LEVEL: "2"')
    a("        DEAD_CODE_STRIPPING: YES")
    lineas += """        ENABLE_NS_ASSERTIONS: NO
        ONLY_ACTIVE_ARCH: NO
        ENABLE_TESTABILITY: NO
        COPY_PHASE_STRIP: NO""".splitlines()
    # _DARWIN_C_SOURCE: sin él
    a('        GCC_PREPROCESSOR_DEFINITIONS: _GNU_SOURCE _DARWIN_C_SOURCE _XOPEN_SOURCE=700 DM_NUP_ZSTD DM_NSP_DIRECT PN_AMIIBO NX_COOP_VENDOR=1 PNRT=1 EDEN_DSMOD_BUILD_DEV_TOOLS=0 MBEDTLS_USER_CONFIG_FILE=\\"pn_mbedtls_config.h\\"')
    # r107-4 ABIERTO: -mcpu=apple-m1 con deployment 26.0 y
    # suelo de dispositivo sin declarar (iOS 26 llega a
    # A13/iPhone 11, anterior a M1/A14). No bajar a ciegas:
    # hay que declarar el minimo soportado o probar un
    # -mcpu que cubra A13 conservando LSE en ese iPhone.
    a("        OTHER_CFLAGS: -Wno-unused-function -Wno-format -fvisibility=hidden -mcpu=apple-m1")  # LSE: el asm del host las usa y la base por defecto no las acepta (dm/ios/project.yml)
    lineas += """        OTHER_CPLUSPLUSFLAGS: -Wno-unused-function -Wno-format -fvisibility=hidden -fvisibility-inlines-hidden -mcpu=apple-m1 -fexperimental-library
        CODE_SIGNING_ALLOWED: NO
        SDKROOT: iphoneos
        ARCHS: arm64
        SUPPORTED_PLATFORMS: iphoneos
        IPHONEOS_DEPLOYMENT_TARGET: "26.0"
  PeanutsIOS:
    type: application
    platform: iOS
    sources:
      - path: PeanutsIOS""".splitlines()
    # Info.plist/entitlements: una sola fuente
    # Recursos explícitos (r83), también en excludes para que el
    # glob no los duplique: catalogo/interruptores ya no dependen
    # de la clasificación .json de XcodeGen.
    a("        excludes: [Info.plist, PeanutsIOS.entitlements, LICENSE, NOTICE, LICENSE-MIT-nxnative, root_keys.toml, amiibo_db.tsv, standard.ttf, OFL.txt, catalogo.json, interruptores.json, controller-art.txt, nintendo_ext.ttf, pack]")
    for recurso in ("LICENSE", "NOTICE", "LICENSE-MIT-nxnative",
                    "root_keys.toml", "amiibo_db.tsv",
                    "standard.ttf", "OFL.txt", "catalogo.json",
                    "interruptores.json", "controller-art.txt",
                    "nintendo_ext.ttf"):
        a(f"      - path: PeanutsIOS/{recurso}")
        a("        buildPhase: resources")
    # Packer en dispositivo: tools.zip
    lineas += """      - path: PeanutsIOS/pack
        type: folder
        buildPhase: resources
    dependencies:
      - target: PeanutsMotor""".splitlines()
    # CPython 3.14 oficial (python.org) embebido
    lineas += """      - framework: ../engine/packer-stage/Python.xcframework
        embed: true
        codeSign: false""".splitlines()
    for fw in FRAMEWORKS:
        a(f"      - sdk: {fw}.framework")
    lineas += """      - sdk: libz.tbd
      - sdk: libsqlite3.tbd
      - sdk: libresolv.tbd
      - sdk: libiconv.tbd
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: dev.peanuts.ios
        PRODUCT_NAME: PeanutsIOS""".splitlines()
    # Versión del original fijado
    lineas += """        MARKETING_VERSION: "0.2.3"
        CURRENT_PROJECT_VERSION: "1"
        INFOPLIST_FILE: PeanutsIOS/Info.plist""".splitlines()
    # Explícito, no solo el bloque entitlements de xcodegen
    lineas += """        CODE_SIGN_ENTITLEMENTS: PeanutsIOS/PeanutsIOS.entitlements
        CODE_SIGNING_ALLOWED: NO
        TARGETED_DEVICE_FAMILY: "1,2"
        SWIFT_VERSION: "5.0\"""".splitlines()
    lineas += """        SWIFT_OPTIMIZATION_LEVEL: "-O"
        SWIFT_COMPILATION_MODE: wholemodule
        GCC_OPTIMIZATION_LEVEL: "2"
        DEAD_CODE_STRIPPING: YES""".splitlines()
    lineas += """        ENABLE_NS_ASSERTIONS: NO
        ONLY_ACTIVE_ARCH: NO
        ENABLE_TESTABILITY: NO
        COPY_PHASE_STRIP: NO
        STRIP_SWIFT_SYMBOLS: NO""".splitlines()
    a('        ASSETCATALOG_COMPILER_APPICON_NAME: "AppIcon"')  # PeanutsIOS/Assets.xcassets (tools/generar_icono.py)
    lineas += """        ENABLE_BITCODE: NO
        SDKROOT: iphoneos
        ARCHS: arm64
        SUPPORTED_PLATFORMS: iphoneos
        IPHONEOS_DEPLOYMENT_TARGET: "26.0\"""".splitlines()
    a("        LD_GENERATE_MAP_FILE: YES")   # mapa de enlace como artefacto (tanda 13)
    # Python.framework y libcapstone.dylib viven en Frameworks/:
    a('        LD_RUNPATH_SEARCH_PATHS: "@executable_path/Frameworks"')
    # DEC-1 (audit/solucion-total/05-integracion.md §3)
    lineas += """        DEPLOYMENT_POSTPROCESSING: NO
        STRIP_INSTALLED_PRODUCT: NO
        SWIFT_OBJC_BRIDGING_HEADER: PeanutsIOS/PeanutsIOS-Bridging-Header.h
        HEADER_SEARCH_PATHS: $(SRCROOT)/../engine/puente $(SRCROOT)/../engine/kits/include""".splitlines()
    # -force_load del motor entero
    raices = ["pnk_version", "pnk_caracteristicas", "pnk_verificar",
              "pnk_instalar", "pnk_compilar_perfil", "pnk_diferencia",
              "pnk_desde_carpeta", "pnk_fijar_confianza", "pnk_verificar_feed",
              "pnk_verificar_feed_con_confianza",
              "pnk_tomar_cerrojo_confianza",
              "pnk_soltar_cerrojo_confianza",
              "pnk_gpu_metal", "pnk_liberar",
              "pn_constructor_encolar", "pn_constructor_estado_json",
              "pn_constructor_responder_permiso_kit", "pn_constructor_cancelar",
              "pn_constructor_registrar_backend", "pn_constructor_capacidades",
              "pn_constructor_vaciar_cola", "pn_constructor_etapa_texto",
              "pn_constructor_progreso", "pn_constructor_cancelado",
              "pn_packer_registrar",
              "pn_motor_version_original", "pn_motor_version_puente",
              "pn_motor_estado", "pn_motor_estado_texto",
              "pn_motor_parar",
              "pn_motor_registro", "pn_motor_sonda",
              "pn_arranque_preparar", "pn_arranque_estado",
              "pn_arranque_estado_texto", "pn_arranque_mensaje",
              "pn_arranque_codigo_salida", "pn_arranque_vista_raiz",
              "pn_arranque_evento_foco", "pn_arranque_nota",
              "pn_arranque_hz_pantalla", "pn_arranque_parar",
              "pn_arranque_ruta_registro",  # r205: declarada en ArranqueHost.h
              "nxhost_peanuts_snapshot", "nxhost_peanuts_frame_size",
              "nxhost_peanuts_frame", "nxhost_peanuts_frame_again",
              "nxhost_peanuts_frame_new",
              "nxhost_peanuts_touch", "nxhost_peanuts_panel",
              "nxhost_peanuts_present", "nxhost_peanuts_rt_state",
              "nxhost_peanuts_rt_title",
              "nxhost_peanuts_haptic", "nxhost_peanuts_local_room",
              "nxhost_peanuts_local_kick", "nxhost_peanuts_local_hosts",
              "nxhost_peanuts_amiibo_place", "nxhost_peanuts_amiibo_remove",
              "nxhost_peanuts_amiibo_status", "nxhost_peanuts_amiibo_wait_lib",
              "nxhost_drs_set", "nxhost_exec_program_callback",
              "nxhost_graphics_mode_set",
              # Solo lo busca Swift por dlsym
              "nxhost_cheat_set"]
    # Débiles sin definición en el árbol
    debiles = ["dmsh_xlate_main", "Py_InitializeFromConfig",
               "nxhost_fps", "nxhost_overlay_set", "nxhost_overlay_state",
               "vka_pso_watch", "vka_pso_watch_learn",
               # shim_readback.cpp (companion)
               "vka_rb_available", "vka_rb_submit",
               # r294: weak_import sin definición garantizada en
               # el enlace final (hook oe sin implementar, cola
               # NVN no compilada en iOS, depth-bounds del
               # backend y libcompression no enlazada): sin -U,
               # weak_import solo tumba el enlace (CI #110).
               "dm_oe_push_exit_request", "nvn_queue_wait_range",
               "mtl_depth_bounds_hw", "compression_encode_buffer",
               "compression_decode_buffer"]
    # Packer: traductor C# NativeAOT estático
    packer_ld = ("-force_load $(SRCROOT)/../engine/packer-stage/dmsh/dmsh_xlate.a "
                 "$(SRCROOT)/../engine/packer-stage/dmsh/bootstrapper.o "
                 "-force_load $(SRCROOT)/../engine/packer-stage/dmsh/libdmsh_runtime_support.a "
                 "-force_load $(SRCROOT)/../engine/packer-stage/libpn_helpers.a "
                 "-Wl,-exported_symbol,_dmsh_xlate_main "
                 "-Wl,-exported_symbol,_zbic_decompress "
                 "-Wl,-exported_symbol,_zbic_error_name "
                 "-Wl,-exported_symbol,_cra_unscramble "
                 "-Wl,-exported_symbol,_rws_source "
                 "-Wl,-exported_symbol,_rws_new "
                 "-Wl,-exported_symbol,_rws_free "
                 "-Wl,-exported_symbol,_rws_heads "
                 "-Wl,-exported_symbol,_rws_asked "
                 "-Wl,-exported_symbol,_rws_word")
    # Importador por ctypes: pack_ios.py
    importador = ["nximport_keys", "nximport_write_nup",
                  "nximport_extract_exefs", "nximport_last_error",
                  "nximport_cancel", "nximport_romfs_open",
                  "nximport_romfs_close", "nximport_romfs_count",
                  "nximport_romfs_entries", "nximport_romfs_names",
                  "nximport_romfs_find", "nximport_romfs_read"]
    spv_msl = ["pn_spv_msl_main"]
    for lista, motivo in (
            (raices, "raíz -u duplicada"),
            (debiles, "débil -U duplicado"),
            (importador, "nximport duplicado"),
            (spv_msl, "spv_msl duplicado")):
        if len(lista) != len(set(lista)):
            raise SystemExit(motivo)
    if set(raices) & set(debiles):
        raise SystemExit("símbolo raíz y débil a la vez")
    if set(importador) & (set(raices) | set(debiles)):
        raise SystemExit("nximport ya raíz/débil")
    if set(spv_msl) & (set(raices) | set(importador)
                       | set(debiles)):
        raise SystemExit("pn_spv_msl_main ya raíz/importador/débil")
    # Raíz -u conserva el símbolo pero NO lo exporta
    a("        OTHER_LDFLAGS: -lc++ -force_load $(BUILT_PRODUCTS_DIR)/libPeanutsMotor.a -force_load $(SRCROOT)/../engine/kits/target/aarch64-apple-ios/release/libpeanuts_kits.a "
      + packer_ld + " "
      + " ".join(f"-Wl,-u,_{s} -Wl,-exported_symbol,_{s}"
                 for s in raices + importador + spv_msl)
      + " " + " ".join(f"-Wl,-U,_{s}" for s in debiles))
    lineas += """    entitlements:
      path: PeanutsIOS/PeanutsIOS.entitlements
      properties:
        com.apple.developer.kernel.increased-memory-limit: true""".splitlines()
    return "\n".join(lineas) + "\n"


def manifiesto(fs):
    lineas = ["# Fuentes del target PeanutsMotor (generado por tools/generar_proyecto_motor.py)",
              f"# {len(fs)} archivos. Exclusiones con motivo:"]
    for e, m in EXCLUIR:
        lineas.append(f"#   {e} — {m}")
    lineas += fs
    return "\n".join(lineas) + "\n"


# Cabeceras con el mismo nombre en más de una carpeta de INCLUDES,
CABECERAS_DUPLICADAS = {
    "config.h": ("engine/peanuts/third_party/dav1d/config",
                 "engine/peanuts/third_party/dav1d_config"),
    "dm.h": ("engine/apple/host", "engine/peanuts/host"),
    "dm_input.h": ("engine/apple/host", "engine/peanuts/host",
                   "engine/apple/front"),
    "dmsh_abi.h": ("engine/peanuts/gfx/nvn", "engine/apple/gfx/nvn"),
    "dmsh_chain.h": ("engine/peanuts/gfx/nvn",
                     "engine/apple/gfx/nvn"),
    "front.h": ("engine/apple/host", "engine/peanuts/host",
                "engine/apple/front"),
    "hle.h": ("engine/apple/host", "engine/peanuts/host"),
    "hle_movie_yuv.h": ("engine/apple/host", "engine/peanuts/host"),
    "nvn_capture.h": ("engine/peanuts/gfx/nvn",
                      "engine/apple/gfx/nvn"),
    "nvn_count.h": ("engine/peanuts/gfx/nvn", "engine/apple/gfx/nvn"),
    "nvn_deswizzle.h": ("engine/peanuts/gfx/tex",
                        "engine/apple/gfx/tex"),
    "nvn_dirty.h": ("engine/peanuts/gfx/nvn", "engine/apple/gfx/nvn"),
    "nvn_fstep.h": ("engine/peanuts/gfx/nvn", "engine/apple/gfx/nvn"),
    "nvn_hmap.h": ("engine/peanuts/gfx/nvn", "engine/apple/gfx/nvn"),
    "nvn_obj.h": ("engine/peanuts/gfx/nvn", "engine/apple/gfx/nvn"),
    "nvn_pace.h": ("engine/peanuts/gfx/nvn", "engine/apple/gfx/nvn"),
    "nvn_protos.h": ("engine/peanuts/gfx/nvn",
                     "engine/apple/gfx/nvn"),
    "nvn_tex.h": ("engine/peanuts/gfx/nvn", "engine/apple/gfx/nvn"),
    "nvn_timestamp.h": ("engine/peanuts/gfx/nvn",
                        "engine/apple/gfx/nvn"),
    "pad_slots.h": ("engine/apple/host", "engine/peanuts/host"),
    "romfs_image.h": ("engine/apple/host", "engine/peanuts/host"),
    "save_sync.h": ("engine/apple/host", "engine/peanuts/host",
                    "engine/apple/front"),
}
# Planas de sistema/SDK/libreria
CABECERAS_SISTEMA = set((
    "AssertMacros.h AudioConverter.h AudioFile.h AudioFormat.h "
    "AudioQueue.h AudioServices.h Availability.h "
    "AvailabilityInternal.h AvailabilityMacros.h Block.h "
    "Block_private.h CAAnimation.h CADisplayLink.h CAEmitterLayer.h "
    "CAGradientLayer.h CALayer.h CAMediaTiming.h "
    "CAMediaTimingFunction.h CAMetalLayer.h CAReplicatorLayer.h "
    "CAScrollLayer.h CAShapeLayer.h CATextLayer.h CATiledLayer.h "
    "CATransaction.h "
    "ConditionalMacros.h CoreFoundation.h CoreGraphics.h "
    "DirectXMath.h Foundation.h "
    "MacTypes.h Metal.h "
    "Python.h QuartzCore.h SDL.h SecCertificate.h SecIdentity.h "
    "SecItem.h SecKey.h SecKeychain.h SecPolicy.h SecRandom.h "
    "SecTrust.h Security.h TargetConditionals.h UIAlertController.h "
    "UIApplication.h UIBarButtonItem.h UIBezierPath.h UIButton.h "
    "UICollectionView.h UIColor.h UIControl.h UIDatePicker.h "
    "UIDevice.h UIEvent.h UIFont.h UIGestureRecognizer.h UIGraphics.h "
    "UIImage.h UIImageView.h UIKit.h UILabel.h UINavigationBar.h "
    "UINavigationController.h UIPickerView.h UIResponder.h UIScreen.h "
    "UIScrollView.h UISlider.h UIStackView.h UISwitch.h UITabBar.h "
    "UITabBarController.h UITableView.h UITextField.h UITextView.h "
    "UIToolbar.h UITouch.h UIView.h UIViewController.h UIWindow.h "
    "aio.h alloca.h altivec.h archive.h ares.h argp.h argz.h asl.h "
    "asoundlib.h assert.h avif.h backtrace.h basetsd.h bcrypt.h "
    "bootstrap.h bson.h byteswap.h bzlib.h cJSON.h cairo.h capstone.h "
    "cet.h cfgmgr32.h combaseapi.h commctrl.h commdlg.h complex.h "
    "copyfile.h cpio.h cpu-features.h cpuid.h crt_externs.h crtdbg.h "
    "ctype.h curl.h curses.h d2d1.h db.h dbghelp.h dbm.h ddraw.h "
    "devguid.h dinput.h direct.h dirent.h dispatch.h dlfcn.h dns_sd.h "
    "dsound.h duckdb.h dwrite.h dxgi.h dyld.h egl.h elf.h emmintrin.h "
    "endian.h enet.h envz.h err.h errno.h error.h ev.h event.h "
    "execinfo.h expat.h fcntl.h features.h fenv.h float.h fltKernel.h "
    "fmtmsg.h fnmatch.h fontconfig.h form.h fstab.h ft2build.h fts.h "
    "ftw.h gcrypt.h gdbm.h getopt.h gif_lib.h gl.h glad.h glew.h "
    "glfw3.h glib.h glob.h grp.h gssapi.h guiddef.h hb.h heif.h "
    "hidclass.h hidsdi.h hidusage.h hiredis.h histedit.h history.h "
    "http.h ia32intrin.h iconv.h ifaddrs.h immintrin.h intrinsics.h "
    "intsafe.h inttypes.h io.h iphlpapi.h iso646.h jansson.h jni.h "
    "jpeglib.h khrplatform.h krb5.h langinfo.h launch.h launchd.h "
    "ldap.h lddk.h libgen.h libproc.h libutil.h limits.h link.h "
    "lmdb.h locale.h lz4.h lz4frame.h lz4hc.h lzma.h mach.h malloc.h "
    "math.h membership.h memory.h menu.h miniz.h mmintrin.h mmreg.h "
    "mmsystem.h mntent.h monetary.h mongoc.h mpg123.h mqueue.h "
    "mshtml.h mstcpip.h mysql.h ncurses.h ndbm.h ndis.h netdb.h "
    "netlistmgr.h nl_types.h nmmintrin.h notify.h notify_keys.h "
    "nvme.h oaidl.h objbase.h objc.h objidl.h obstack.h ocidl.h ogg.h "
    "ole2.h oleacc.h oleauto.h olectl.h oleidl.h openjpeg.h opus.h "
    "panel.h pango.h paths.h pcap.h pcre.h pcre2.h pmmintrin.h png.h "
    "poll.h portaudio.h printf.h process.h processthreadsapi.h "
    "propidl.h propsys.h psapi.h pthread.h pwd.h raylib.h readline.h "
    "readpassphrase.h regex.h resolv.h richedit.h sal.h sandbox.h "
    "sasl.h sched.h scsi.h search.h semaphore.h setjmp.h setupapi.h "
    "sgtty.h shadow.h shellapi.h shlguid.h shlobj.h shlwapi.h "
    "shobjidl.h signal.h simdjson.h smmintrin.h snappy.h sndfile.h "
    "sodium.h spawn.h spirv.h sqlite3.h sqlite3ext.h srb.h "
    "steam_api.h storport.h string.h strings.h stropts.h strsafe.h "
    "sysexits.h syslog.h tar.h tchar.h term.h termio.h termios.h "
    "tgmath.h threads.h tiff.h tiffio.h time.h tinfo.h tlhelp32.h "
    "tmmintrin.h toml.h trace.h ttyent.h turbojpeg.h tzfile.h uchar.h "
    "ucontext.h ulimit.h unistd.h unknwn.h urlmon.h usb.h usbdlib.h "
    "utf8proc.h util.h utime.h utmp.h utmpx.h uv.h vis.h vorbisfile.h "
    "vulkan.h wchar.h wctype.h wdf.h wdm.h wdmsec.h wmmintrin.h "
    "wordexp.h ws2def.h ws2tcpip.h wspiapi.h x3daudio.h xaudio2.h "
    "xinput.h xlocale.h xxhash.h yaml.h yyjson.h zconf.h zip.h zlib.h "
    "zstd.h sfml.h bgfx.h sokol.h wgpu.h webgpu.h dawn.h ANGLE.h GLES3.h OpenGL.h MetalKit.h PencilKit.h RealityKit.h SceneKit.h StoreKit.h PassKit.h HealthKit.h HomeKit.h MapKit.h CoreLocation.h CoreMotion.h CoreBluetooth.h ExternalAccessory.h MultipeerConnectivity.h Network.h godot.h unity.h unreal.h bevy.h macroquad.h raygui.h nuklear.h microui.h imgui.h imconfig.h miniaudio.h assimp.h bullet.h box2d.h chipmunk.h physx.h havok.h glfw.h gtk.h QtWidgets.h QtCore.h QtGui.h wxWidgets.h fltk.h allegro.h allegro5.h irrlicht.h ogre.h panda3d.h cocos2d.h love.h renpy.h defold.h corona.h solar2d.h stencyl.h gamemaker.h gdevelop.h construct.h clickteam.h fusion.h rpgmaker.h haxe.h openfl.h lime.h kha.h armory.h coppercube.h playcanvas.h babylon.h three.h pixi.h phaser.h melonjs.h kaplay.h flecs.h ozz.h recast.h detour.h jolt.h steamworks.h yojimbo.h entt.h ode.h reactphysics3d.h fmod.h wwise.h soloud.h irrklang.h bass.h audiere.h rtaudio.h libsndfile.h spatialaudio.h resonanceaudio.h steamaudio.h gamenetworkingsockets.h "
    "AVAudioSession.h AVAudioPlayer.h AVAudioRecorder.h "
    "AVAudioEngine.h AVPlayer.h AVPlayerItem.h AVAsset.h "
    "AVFoundation.h CLLocation.h CLLocationManager.h CIImage.h "
    "CIContext.h CIFilter.h SKScene.h SKView.h SKSpriteNode.h "
    "SpriteKit.h PHAsset.h PHPhotoLibrary.h INIntent.h "
    "INInteraction.h MPVolumeView.h MPMusicPlayerController.h "
    "MediaPlayer.h CNContact.h CNContactStore.h ARSession.h "
    "ARWorldTrackingConfiguration.h ARKit.h errhandlingapi.h "
    "fileapi.h handleapi.h heapapi.h ioapiset.h jobapi.h "
    "libloaderapi.h memoryapi.h namedpipeapi.h profileapi.h "
    "securitybaseapi.h synchapi.h sysinfoapi.h threadpoolapiset.h "
    "timezoneapi.h utilapiset.h share.h a.out.h ar.h gelf.h "
    "libelf.h stab.h coff.h "
    "CAKeyframeAnimation.h CABasicAnimation.h "
    "CAPropertyAnimation.h CATransition.h CAEmitterCell.h "
    "CAEAGLLayer.h UIActivity.h UIAction.h UIAlertAction.h "
    "UITableViewCell.h UICollectionViewCell.h UISearchBar.h "
    "UIPageControl.h UISegmentedControl.h UIStepper.h "
    "UIProgressView.h UIActivityIndicatorView.h "
    "UIRefreshControl.h UITabBarItem.h UIBarItem.h "
    "UITapGestureRecognizer.h UIPanGestureRecognizer.h "
    "AVPlayerViewController.h AVPictureInPictureController.h "
    "CLGeocoder.h CLPlacemark.h CLRegion.h CIDetector.h "
    "SKNode.h SKAction.h SKPhysicsBody.h PHImageManager.h "
    "PHFetchResult.h INPerson.h MPNowPlayingInfoCenter.h "
    "MPRemoteCommandCenter.h CNPhoneNumber.h ARAnchor.h "
    "ARFrame.h ARConfiguration.h "
    "CTFont.h CTLine.h CTRun.h CTFramesetter.h "
    "CTParagraphStyle.h CTFontManager.h "
    "CVPixelBuffer.h CVMetalTexture.h "
    "CVDisplayLink.h CVBuffer.h CVImageBuffer.h "
    "CMTime.h CMSampleBuffer.h "
    "CMFormatDescription.h CMAttachment.h "
    "CMClock.h AUGraph.h AUMIDIController.h "
    "AudioUnit.h OSLog.h xpc.h nw_connection.h "
    "nw_endpoint.h nw_listener.h nw_parameters.h "
    "audit.h bsm.h quarantine.h syscall.h "
    "sysctl.h dxcompiler.h dxil.h dxcapi.h omp.h "
    "fftw3.h blas.h lapack.h mpi.h "
    "sched.h syslog.h stat.h wait.h socket.h mman.h ioctl.h ptrace.h resource.h utsname.h times.h timeb.h queue.h tree.h cdefs.h param.h file.h mount.h msg.h sem.h shm.h ipc.h un.h acct.h debugapi.h fibersapi.h specstrings.h vadefs.h corecrt.h mbstring.h minwindef.h apiset.h ustat.h values.h varargs.h CAValueFunction.h CAConstraint.h CAAction.h "
    "pty.h mmdeviceapi.h audioclient.h endpointvolume.h propkey.h devpkey.h ksmedia.h mfapi.h mfidl.h mfreadwrite.h dshow.h CATransformLayer.h CAAnimationGroup.h UICollectionReusableView.h UITableViewHeaderFooterView.h UISearchController.h UIPinchGestureRecognizer.h UISwipeGestureRecognizer.h UIRotationGestureRecognizer.h UILongPressGestureRecognizer.h AVCaptureSession.h AVCaptureDevice.h AVPlayerLayer.h CLCircularRegion.h CLBeacon.h CLHeading.h CIColor.h CIVector.h SKTexture.h SKLabelNode.h SKShapeNode.h SKCameraNode.h SKPhysicsWorld.h PHAssetCollection.h PHFetchOptions.h PHLivePhoto.h INExtension.h INMediaItem.h MPMediaItem.h MPMediaQuery.h CNPostalAddress.h CNMutableContact.h ARCamera.h ARPlaneAnchor.h ARFaceAnchor.h ARMeshAnchor.h CTFontDescriptor.h CTTypesetter.h CVPixelBufferPool.h CVMetalTextureCache.h CMBlockBuffer.h CMTimeRange.h CMTimebase.h AUComponent.h AUAudioUnit.h AudioComponent.h AudioOutputUnit.h ExtendedAudioFile.h MusicPlayer.h nw_protocol_options.h nw_path.h nw_interface.h nw_browser.h archive_entry.h "
    "UIActivityViewController.h UIImagePickerController.h UISplitViewController.h UITableViewController.h UICollectionViewLayout.h UIMenu.h UIHoverGestureRecognizer.h AVSpeechSynthesizer.h AVAssetReader.h AVAssetWriter.h CLMonitor.h CIFeature.h SKPaymentQueue.h SKProduct.h PHAssetResource.h PHCollection.h MPRemoteCommand.h CNGroup.h ARWorldMap.h CTFontCollection.h CMMotionManager.h CMPedometer.h AUParameterTree.h nw_framer.h nw_txt_record.h audiopolicy.h strmif.h mferror.h dxva2api.h "
    "UIPopoverPresentationController.h UISearchTextField.h UIContentConfiguration.h AVCapturePhotoOutput.h AVMediaSelection.h CLServiceSession.h CIKernel.h SKProductDiscount.h PHContentEditingInput.h MPPlayableContentManager.h CNLabeledValue.h ARBodyAnchor.h CTGlyphInfo.h CMAltimeter.h CMDeviceMotion.h AUParameter.h nw_protocol_metadata.h nw_resolver.h mftransform.h evr.h ksproxy.h "
    "d3d9.h d3d10.h d3d11.h d3d12.h dxgi1_2.h dxgi1_3.h dxgi1_4.h dxgi1_5.h dxgi1_6.h d3dcompiler.h d3dx9.h mfplay.h wmcodecdsp.h WKWebView.h SFSafariViewController.h ASWebAuthenticationSession.h LAContext.h UNUserNotificationCenter.h BGTaskScheduler.h HKHealthStore.h CBCentralManager.h CBPeripheral.h EKEventStore.h MFMailComposeViewController.h QLPreviewController.h PHPickerViewController.h VNDetectFaceRectanglesRequest.h MLModel.h SCNScene.h GKLocalPlayer.h WCSession.h HKWorkout.h CMHeadphoneMotionManager.h AUParameterNode.h CIWarpKernel.h CLBeaconRegion.h PHLivePhotoView.h MPNowPlayingSession.h CNContactPickerViewController.h "
    "select.h metal_irconverter.h mswsock.h conio.h dos.h AppKit.h AudioToolbox.h BeaEngine.h Carbon.h Cocoa.h CommonCrypto.h CoreAudio.h CoreImage.h CoreMedia.h CoreText.h CoreVideo.h IOCFPlugIn.h IOGraphicsLib.h IOHIDLib.h IOKit.h IOKitLib.h IOPMLib.h IOUSBLib.h ImageIO.h Imath.h JavaScriptCore.h OpenEXR.h SDL2.h SDL3.h UniformTypeIdentifiers.h VideoToolbox.h aes.h aria2.h arrow.h asn1.h avro.h bearssl.h bio.h bn.h boringssl.h botan.h brotli.h capnp.h catgets.h cms.h cryptopp.h decoder.h dh.h distorm.h dsa.h ec.h ecdsa.h editline.h encoder.h evp.h flatbuffers.h freetype.h gdal.h geos.h gettext.h glslang.h half.h harfbuzz.h hdf5.h hmac.h hsearch.h hyperscan.h icu.h jpeg.h jsc.h json.h jxl.h kdf.h keystone.h leveldb.h libintl.h liboqs.h libpq-fe.h libressl.h libunwind.h libxml.h lsquic.h lua.h luajit.h mariadb.h mbedtls.h md5.h memcached.h msgpack.h netcdf.h nettle.h nfs.h nghttp2.h nghttp3.h ngtcp2.h node.h ocsp.h onigmo.h oniguruma.h parquet.h pem.h perl.h php.h picoquic.h pixman.h pkcs12.h pkcs7.h pq-fe.h proj.h protobuf.h pugixml.h quic.h quiche.h rand.h rapidxml.h re2.h redis.h rocksdb.h rpc.h rsa.h ruby.h s2n.h sha.h shaderc.h shapelib.h spirv_cross.h srp.h srtp.h ssl.h ssl3.h termcap.h thrift.h tinyxml2.h tls1.h tre.h tsearch.h uio.h unicode.h unicorn.h unwind.h v8.h webp.h wget.h wolfssl.h x509.h xercesc.h xml2.h zydis.h bink.h granny.h newton.h mujoco.h crowd.h navmesh.h playfab.h gamesparks.h nakama.h photon.h fishnet.h netcode.h agones.h openmatch.h steamnetworking.h normcore.h coherence.h edgegap.h hathora.h multiplay.h gameye.h darkrift.h lidgren.h litenetlib.h photonengine.h fusionnet.h accela.h playflow.h rivet.h gamelift.h beamable.h lootlocker.h braincloud.h xsolla.h accelbyte.h pragma.h heroiclabs.h epicgames.h eosdk.h facepunch.h modio.h goggalaxy.h itchio.h kongregate.h crazygames.h appodeal.h ironsource.h unityads.h chartboost.h vungle.h tapjoy.h fyber.h admob.h applovin.h mintegral.h pangle.h inmobi.h smaato.h pubmatic.h magnite.h ogury.h teads.h criteo.h taboola.h outbrain.h revcontent.h moloco.h liftoff.h adcolony.h anzu.h bidstack.h superawesome.h kidoz.h verve.h inmarket.h xandr.h foursquare.h factual.h placeiq.h braintree.h squareup.h plaid.h dwolla.h marqeta.h lithic.h checkoutcom.h rapyd.h nuvei.h dlocal.h ebury.h airwallex.h mapbox.h maplibre.h leaflet.h openlayers.h turfjs.h geolib.h proj4js.h rbush.h supercluster.h kdbush.h earcut.h polylabel.h "
    ).split())
_CARPETA_ZLIB = "engine/peanuts/peanuts/rt/shim"
_CARPETA_PYTHON = ("engine/packer-stage/Python.xcframework/"
                   "ios-arm64/Python.framework/Headers")
# Cabeceras C++ sin extensión y carpetas-prefijo del sistema
CABECERAS_CPP = set((
    "algorithm any array atomic barrier bit bitset cassert ccomplex "
    "cctype cerrno cfenv cfloat charconv chrono cinttypes ciso646 "
    "climits clocale cmath codecvt compare complex concepts "
    "condition_variable contracts coroutine csetjmp csignal cstdalign "
    "cstdarg cstdbool cstddef cstdint cstdio cstdlib cstring "
    "cstring_view ctgmath ctime cuchar cwchar cwctype debugging deque "
    "exception execution expected filesystem flat_map flat_multimap "
    "flat_multiset flat_set format forward_list fstream function_ref "
    "functional future generator hash_map hash_set hazard_pointer "
    "hive initializer_list inplace_string inplace_vector iomanip ios "
    "iosfwd iostream istream iterator latch limits linalg list locale "
    "map mdarray mdspan memory memory_resource mutex new numbers "
    "numeric optional ostream print queue random ranges ratio rcu "
    "regex scoped_allocator semaphore set shared_mutex simd "
    "source_location span spanstream sstream stack stacktrace "
    "stdexcept stdfloat stop_token streambuf string string_view "
    "strstream submdspan syncstream system_error text_encoding thread "
    "tuple type_traits typeindex typeinfo unordered_map unordered_set "
    "utility valarray variant vector version zstring_view "
    ).split())
PREFIJOS_SISTEMA = set((
    "ARKit AVFoundation AVKit Accelerate Accessibility "
    "AccessorySetupKit Accounts ActivityKit AdAttributionKit "
    "AdSupport AddressBook AddressBookUI AppClip AppIntents AppKit "
    "AppTrackingTransparency ApplicationServices AssetsLibrary "
    "AudioUnit AuthenticationServices BackgroundAssets "
    "BackgroundTasks BrowserEngineKit BusinessChat CallKit CarPlay "
    "Carbon CarbonCore Charts ClassKit ClockKit CloudKit Cocoa "
    "Combine CommonCrypto CompositorServices Contacts ContactsUI "
    "CoreAnimation CoreAudioKit CoreAudioTypes CoreBluetooth CoreData "
    "CoreHID CoreHaptics CoreImage CoreLocation CoreLocationUI "
    "CoreMIDI CoreML CoreMotion CoreNFC CoreServices CoreSpotlight "
    "CoreTelephony CreateML CryptoKit CryptoTokenKit Darwin "
    "DeviceActivity DeviceCheck DiskArbitration DockKit DriverKit EGL "
    "EventKit EventKitUI ExtensionFoundation ExtensionKit "
    "ExternalAccessory FLAC FamilyControls FileProvider "
    "FileProviderUI FinanceKit FoundationModels GL GLES GLES2 GLES3 "
    "GLFW GLKit GLUT GameController GameKit GameplayKit "
    "GroupActivities HealthKit HealthKitUI HomeKit IOBluetooth IOKit "
    "IOSurface IdentityDocumentServices IdentityLookup Intents "
    "IntentsUI JavaScriptCore KHR Kernel LaunchServices "
    "LinkPresentation LocalAuthentication MLCompute ManagedSettings "
    "MapKit Matter MediaAccessibility MediaPlayer MediaSetup MessageUI Messages MetalKit "
    "MetalPerformanceShaders MetalPerformanceShadersGraph MetricKit "
    "MobileCoreServices ModelIO MultipeerConnectivity MusicKit "
    "MusicUnderstanding NaturalLanguage NearbyInteraction "
    "NetworkExtension NotificationCenter OSLog Observation OpenAL "
    "OpenCL OpenDirectory OpenEXR OpenGL OpenGLES PDFKit PassKit "
    "PencilKit PermissionKit Photos PhotosUI ProximityReader PushKit "
    "PushToTalk Quartz QuickLook QuickLookThumbnailing "
    "RealityFoundation RealityKit ReplayKit RoomPlan SDL2 SDL3 SFML "
    "SPIRV SafariServices SafetyKit SceneKit ScreenCaptureKit "
    "ScreenTime Security SensitiveContentAnalysis SensorKit "
    "SharedWithYou SharedWithYouCore ShazamKit Social SoundAnalysis "
    "Spatial Speech SpriteKit StoreKit SwiftData SwiftUI SwiftUICore "
    "Symbols SystemConfiguration SystemExtensions TVServices TVUIKit "
    "Testing ThreadNetwork TipKit UserNotifications "
    "UserNotificationsUI VideoSubscriberAccount Vision VisionKit "
    "WatchConnectivity WeatherKit WidgetKit XCTest aaudio absl "
    "allegro5 alsa android ankerl aom arpa asm assimp atk avif bgfx "
    "bits boost brotli bsm bson cairo capstone curl dav1d dispatch "
    "duckdb enet event2 experimental ext flatbuffers fmt fontconfig "
    "freetype freetype2 gdbm gdk gif gio glad glew glib glib-2.0 "
    "glslang gnutls gobject grpc gssapi gtk-3.0 gtk-4.0 harfbuzz heif "
    "hiredis jansson jpeg json json-c jxl khrplatform leveldb "
    "libavcodec libavformat libavutil libjpeg libkern libpng libpng16 "
    "libswresample libswscale libtiff libxml libxml2 libxslt lz4 lzma "
    "mach mach-o machine malloc mbedtls media mongoc mpg123 msgpack "
    "mysql net netinet nettle nfs nghttp2 nlohmann objc ogg openjpeg "
    "openssl opus os pango pcap pcre pcre2 platform portaudio "
    "protocols psa pthread pulse rapidjson raylib readline rocksdb "
    "rpc rpcsvc sanitizer sasl servers shaderc simd simdjson snappy "
    "sndfile sodium spirv-tools spirv_cross sqlite3 stb steam sys "
    "tiff turbojpeg unicode utf8proc uuid vecLib vk_video vorbis "
    "vulkan webp wolfssl xpc yaml yaml-cpp yyjson zircon zlib "
    "WatchKit Synchronization RegexBuilder Distributed PaperKit "
    "_Concurrency _StringProcessing CL cuda hip sycl tbb folly "
    "glm eigen Eigen sokol jack pipewire x264 x265 "
    "libssh libgit2 libuv "
    "google protobuf capnp thrift arrow "
    "parquet avro hdf5 netcdf gdal proj geos sqlite lmdb gcrypt "
    "bearssl boringssl libressl krb5 ldap tr1 tr2 "
    "opencv2 opencv spdlog doctest catch2 gtest gmock "
    "benchmark asio re2 icu zstd tomlplusplus magic_enum "
    "entt cpr httplib websocketpp libpq redis "
    "toml expat pugixml tinyxml2 rapidxml xercesc "
    "glog gflags botan cryptopp liboqs s2n aws "
    "azure cassandra rdkafka amqp rabbitmq nats "
    "mqtt paho mosquitto zeromq zmq nanomsg nng "
    "raknet dawn webgpu wgpu angle moltenvk dxc "
    "directx omp openmp mpi openmpi mpich fftw3 "
    "blas lapack openblas mkl armadillo xtensor "
    "tensorflow torch onnxruntime onnx ncnn "
    "paddle mxnet darknet raylib swiftgen sourcery "
    "xcb X11 wayland drm gbm audit selinux systemd dbus skia nss libarchive oiio OpenImageIO ocio pxr usd alembic openvdb embree tint raqm fribidi graphite2 woff2 zopfli minizip parson jsmn glaze "
    "asm-generic linux netlink netpacket Imath Python SDL archive aria2 bz2 cJSON cpio db distorm ev event exr ffmpeg firebase gcp git2 hyperscan jni jsc keystone libavdevice libavfilter libde265 libev libevent libexif libgif libheif libjxl libpostproc libraw libwebp lsquic lua luajit mariadb memcached miniz node onigmo oniguruma perl php picoquic pixman png postgres postgresql python quiche rav1e ruby ssh supabase tar tre unicorn uv v8 wget zip zydis SVT-AV1 "
    "blake3 libsodium BNNS arm64 sandbox xxhash de265 theora speex "
    "kvazaar openh264 fdkaac faad mad mp3lame lame shine twolame soxr samplerate rubberband soundtouch aubio chromaprint ebur128 "
    "avcodec avformat avutil swscale swresample avfilter avdevice postproc lcms2 gtk Qt QtCore QtGui QtWidgets QtNetwork QtSql QtXml QtSvg QtOpenGL QtVulkan wx wxWidgets fltk imgui epoxy d3d dxgi winrt win32 godot unity unreal cryengine o3de stride flax bevy macroquad ggez nannou processing openframeworks cinder libgdx monogame fna raygui nuklear dearimgui microui irrlicht panda3d cocos2d defold gdevelop renpy love solar2d stencyl gamemaker clickteam rpgmaker corona haxe openfl lime kha armory babylonjs threejs pixijs phaser playcanvas melonjs kaplay flecs ozz recast detour jolt steamworks yojimbo bullet box2d chipmunk ode physx havok reactphysics3d fmod wwise soloud irrklang bass audiere rtaudio miniaudio libsndfile spatialaudio resonanceaudio steamaudio gamenetworkingsockets "
    "bink granny newton mujoco crowd navmesh playfab gamesparks nakama photon fishnet netcode agones openmatch steamnetworking "
    "normcore coherence edgegap hathora multiplay gameye darkrift lidgren litenetlib photonengine fusionnet accela playflow rivet gamelift beamable lootlocker braincloud xsolla accelbyte pragma heroiclabs epicgames eosdk facepunch modio goggalaxy itchio kongregate crazygames appodeal ironsource unityads chartboost vungle tapjoy fyber admob applovin mintegral pangle inmobi smaato pubmatic magnite ogury teads criteo taboola outbrain revcontent moloco liftoff adcolony anzu bidstack superawesome kidoz verve inmarket xandr foursquare factual placeiq braintree squareup plaid dwolla marqeta lithic checkoutcom rapyd nuvei dlocal ebury airwallex mapbox maplibre leaflet openlayers turfjs geolib proj4js rbush supercluster kdbush earcut polylabel "
    ).split()) | set(FRAMEWORKS)
# Carpetas-prefijo conocidas y a propósito
PREFIJOS_CONOCIDOS = {
    ("engine/peanuts/peanuts", "net"),
    ("engine/peanuts/peanuts/rt/shim", "openssl"),
}
PREFIJOS_CONOCIDOS |= {
    ("engine/peanuts/third_party", "mbedtls"),
    ("engine/peanuts/third_party/mbedtls/include",
     "mbedtls"),
    ("engine/peanuts/third_party/mbedtls/include", "psa"),
    ("engine/peanuts/third_party/vulkan-headers/include",
     "vulkan"),
    ("engine/peanuts/third_party/vulkan-headers/include",
     "vk_video"),
    ("engine/peanuts/third_party", "nlohmann"),
    ("engine/peanuts/peanuts/rt/shim", "fmt"),
    ("engine/peanuts/third_party/astc", "boost"),
    ("engine/peanuts/third_party", "ankerl"),
    ("engine/peanuts/third_party", "dav1d"),
    ("engine/peanuts/third_party/dav1d/include", "dav1d"),
    ("engine/peanuts/third_party", "stb"),
    ("engine/peanuts/third_party", "zstd"),
}
_CABECERAS_CPP_BAJA = {n.lower() for n in CABECERAS_CPP}
_PREFIJOS_BAJA = {n.lower() for n in PREFIJOS_SISTEMA}
_PREFIJOS_CONOCIDOS_BAJA = {(c, n.lower())
                           for c, n in PREFIJOS_CONOCIDOS}
_CABECERAS_SISTEMA_BAJA = {n.lower()
                           for n in CABECERAS_SISTEMA}
# Familias planas por patron
_PATRON_CABECERA = re.compile(
    r"^(std[a-z]*|win[a-z0-9]*|nt[a-z]*|d3d[a-z0-9]*|"
    r"arm(_(neon|acle|sve|sme|mve|bf16|fp16)[a-z0-9_]*|64[a-z0-9_]*)|avx[a-z0-9]*|sse[a-z0-9]*|"
    r"ssse[a-z0-9]*|x86[a-z0-9]*|s390[a-z0-9]*|"
    r"(ns|cf|mtl|cg|wk|mk|scn|hk|gc|ek|cx)[a-z]*|"
    r"(pthread|mach|os|dispatch|objc|sdl)_[a-z0-9_]*)"
    r"\.h$|intrin\.h$")


def _es_cabecera_sistema(nombre):
    baja = nombre.lower()
    return baja in _CABECERAS_SISTEMA_BAJA or \
        bool(_PATRON_CABECERA.match(baja))


def comprobar_cabeceras(fs):
    vistas = {}
    for inc in INCLUDES:
        carpeta = inc.replace("$(SRCROOT)/../", "")
        # r114-8: la carpeta de INCLUDES enlazada no se
        # rechazaba (fuentes() poda packer-stage, asi que
        # un Headers -> /tmp/evil con su Python.h pasaba y
        # el compilador leia cabeceras de fuera del arbol);
        # y listdir sin red era traceback si la carpeta
        # existia pero no se podia leer.
        _actual = ""
        for _parte in carpeta.split("/"):
            _actual = os.path.join(_actual, _parte) \
                if _actual else _parte
            if os.path.islink(_actual):
                raise SystemExit(
                    f"symlink en carpeta de INCLUDES: "
                    f"{_actual} (para {carpeta})")
        if not os.path.isdir(carpeta):
            # Solo puede faltar el XCFramework
            if carpeta != _CARPETA_PYTHON:
                raise SystemExit(f"carpeta de INCLUDES ausente: "
                                 f"{carpeta}")
            continue
        try:
            _nombres_inc = sorted(os.listdir(carpeta))
        except OSError as e:
            raise SystemExit(
                f"carpeta de INCLUDES ilegible: {carpeta}: "
                f"{e.strerror or e}")
        for nombre in _nombres_inc:
            ruta = os.path.join(carpeta, nombre)
            # Modulemap/apinotes/módulo precompilado en una
            if nombre.startswith("__") and \
                    nombre.casefold() not in (
                        "__pycache__", "__init__.py"):
                raise SystemExit(
                    f"interno libc++ en INCLUDES: {ruta} "
                    f"(tapa <{nombre}> de libc++)")
            if nombre.lower() == "module.map" or \
                    nombre.lower().endswith(
                    (".modulemap", ".apinotes", ".pcm",
                     ".swiftmodule", ".swiftinterface")):
                raise SystemExit(
                    f"modulemap/módulo precompilado en INCLUDES: "
                    f"{ruta} (puede sombrear un módulo del SDK)")
            if nombre.lower().endswith(
                    (".framework", ".xcframework")):
                raise SystemExit(
                    f"framework en INCLUDES: {ruta} (puede "
                    "sombrear un framework del SDK en los "
                    "#include <…/…>)")
            if os.path.isdir(ruta) \
                    and nombre.rsplit(".", 1)[-1].lower() not in (
                        "h", "hh", "hpp", "hxx", "inl", "inc"):
                if nombre.lower() in _PREFIJOS_BAJA and (
                        carpeta, nombre.lower()) not in \
                        _PREFIJOS_CONOCIDOS_BAJA:
                    raise SystemExit(
                        f"carpeta con nombre de prefijo del sistema "
                        f"en INCLUDES: {ruta}/ (tapa los "
                        f"#include <{nombre}/…> del SDK)")
                continue
            if "." not in nombre:
                if (nombre.lower() in _CABECERAS_CPP_BAJA
                        or nombre.lower().startswith(
                            "metal_")) \
                        and os.path.isfile(ruta):
                    raise SystemExit(
                        f"cabecera C++ sin extensión en INCLUDES: "
                        f"{ruta} (tapa <{nombre}> de libc++)")
                continue
            if nombre.rsplit(".", 1)[-1].lower() not in (
                    "h", "hh", "hpp", "hxx", "inl", "inc"):
                continue
            if os.path.islink(ruta) or not os.path.isfile(ruta):
                raise SystemExit(f"cabecera symlink/no regular en "
                                 f"INCLUDES: {ruta}")
            if _es_cabecera_sistema(nombre) \
                    and not (nombre == "Python.h"
                             and carpeta == _CARPETA_PYTHON) \
                    and not (nombre == "zlib.h"
                             and carpeta == _CARPETA_ZLIB):
                raise SystemExit(f"cabecera con nombre de sistema "
                                 f"en INCLUDES: {ruta} (tapa la "
                                 "del SDK en los #include <…>)")
            vistas.setdefault(nombre, []).append(carpeta)
    # Colisión de caja: Foo.h y foo.h son el mismo archivo en el
    por_caja = {}
    for nombre in vistas:
        por_caja.setdefault(nombre.lower(), set()).add(nombre)
    for baja, nombres in sorted(por_caja.items()):
        if len(nombres) > 1:
            raise SystemExit(f"cabeceras que solo difieren en caja "
                             f"en INCLUDES: {sorted(nombres)}")
    duplicadas = {n: tuple(c) for n, c in vistas.items()
                  if len(c) > 1}
    if duplicadas != CABECERAS_DUPLICADAS:
        raise SystemExit(
            f"cabeceras duplicadas en INCLUDES {duplicadas} != "
            f"conocidas {CABECERAS_DUPLICADAS} (una nueva sombrea "
            "a la de la carpeta posterior; si es a propósito, "
            "actualiza CABECERAS_DUPLICADAS en el generador)")
    # Cabeceras junto a las fuentes
    carpetas_inc = {inc.replace("$(SRCROOT)/../", "")
                    for inc in INCLUDES}
    vistas_baja = {n.lower() for n in vistas}
    for carpeta in sorted({os.path.dirname(f) for f in fs}
                          - carpetas_inc):
        try:  # r114-8: ilegible era traceback
            _nombres_ady = sorted(os.listdir(carpeta))
        except OSError as e:
            raise SystemExit(
                f"carpeta junto a las fuentes ilegible: "
                f"{carpeta}: {e.strerror or e}")
        for nombre in _nombres_ady:
            ruta = os.path.join(carpeta, nombre)
            if nombre.startswith("__") and \
                    nombre.casefold() not in (
                        "__pycache__", "__init__.py"):
                raise SystemExit(
                    f"interno libc++ junto a las fuentes: "
                    f"{ruta} (tapa <{nombre}> en esa carpeta)")
            if nombre.lower() == "module.map" or \
                    nombre.lower().endswith(
                    (".modulemap", ".apinotes", ".pcm",
                     ".swiftmodule", ".swiftinterface")):
                raise SystemExit(
                    f"modulemap/módulo precompilado junto a las "
                    f"fuentes: {ruta}")
            if os.path.isdir(ruta) \
                    and nombre.lower() in _PREFIJOS_BAJA and (
                        carpeta, nombre.lower()) not in \
                    _PREFIJOS_CONOCIDOS_BAJA:
                raise SystemExit(
                    f"carpeta con nombre de prefijo del sistema "
                    f"junto a las fuentes: {ruta}/ (tapa los "
                    f"#include \"{nombre}/…\" de esa carpeta)")
            if nombre.lower().endswith(
                    (".framework", ".xcframework")):
                raise SystemExit(
                    f"framework junto a las fuentes: {ruta} "
                    "(puede sombrear un framework del SDK)")
            if "." not in nombre:
                if (nombre.lower() in _CABECERAS_CPP_BAJA
                        or nombre.lower().startswith(
                            "metal_")) \
                        and os.path.isfile(ruta):
                    raise SystemExit(
                        f"cabecera C++ sin extensión junto a las "
                        f"fuentes: {ruta} (tapa <{nombre}> en los "
                        "#include \"…\" de esa carpeta)")
                continue
            if nombre.rsplit(".", 1)[-1].lower() not in (
                    "h", "hh", "hpp", "hxx", "inl", "inc"):
                continue
            if os.path.islink(ruta) or not os.path.isfile(ruta):
                raise SystemExit(
                    f"cabecera symlink/no regular junto a las "
                    f"fuentes: {ruta}")
            if _es_cabecera_sistema(nombre) \
                    or nombre in vistas \
                    or nombre.lower() in vistas_baja:
                raise SystemExit(
                    f"cabecera adyacente que sombrea a otra: "
                    f"{ruta} (el #include \"{nombre}\" de esa "
                    "carpeta gana a INCLUDES y al SDK)")


def comprobar_app():
    for ruta in ("ios", "engine", "engine/manifests",
                 "engine/manifests/fuentes-motor.txt",
                 "ios/project.yml", "ios/PeanutsIOS"):
        if os.path.islink(ruta):
            raise SystemExit(f"symlink en la raíz de la app: {ruta}")
    try:  # r113-5: sin ios/ o ilegible era traceback
        _nombres_ios = sorted(os.listdir("ios"))
    except OSError as e:
        raise SystemExit(
            f"ios/ ilegible: {e.strerror or e}")
    for nombre in _nombres_ios:
        if os.path.islink(os.path.join("ios", nombre)) and (
                nombre.casefold() in (
                    "build", "payload",
                    "peanutsnative-ios.ipa",
                    "peanutsnative-ios.ipa.sha256")
                or nombre.casefold().endswith(
                    ".xcodeproj")):
            raise SystemExit(
                f"symlink en ios/: ios/{nombre} "
                "(xcodegen/xcodebuild escriben fuera)")
        if nombre.casefold() in (
                "project.yml", "peanutsios", "build",
                "payload", "peanutsnative-ios.ipa",
                "peanutsnative-ios.ipa.sha256", ".ds_store") \
                or nombre.casefold().endswith(".xcodeproj"):
            continue
        raise SystemExit(f"en ios/ pero fuera de la forma conocida: "
                         f"ios/{nombre} (¿segunda spec de XcodeGen, "
                         "xcconfig o workspace que nadie afirma?)")
    conocidos = {
        "Info.plist", "PeanutsIOS-Bridging-Header.h", "LICENSE",
        "NOTICE", "LICENSE-MIT-nxnative", "root_keys.toml",
        "amiibo_db.tsv", "standard.ttf", "OFL.txt",
        "catalogo.json", "interruptores.json",
        # Generados en CI (ci_reunir/preparar_packer)
        # ci-repo; en local pueden no existir todavía (r83).
        "controller-art.txt", "nintendo_ext.ttf",
        # Generado por xcodegen de project.yml
        "PeanutsIOS.entitlements",
    }
    carpetas = {"Assets.xcassets", "pack",
                "Assets.xcassets/AppIcon.appiconset"}
    archivos = {
        "Assets.xcassets/Contents.json",
        "Assets.xcassets/AppIcon.appiconset/Contents.json",
        "Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png",
        # Generados por CI antes de xcodegen
        "pack/tools.zip", "pack/version.txt",
    }
    vistos = set()
    _vistos_caja = {}
    # r244 (09-2): sin onerror, una subcarpeta ilegible se
    # saltaba en silencio: pack/ a 000 pasaba comprobar_app
    # (tools.zip/version son opcionales en faltan) y un extra
    # dentro viajaba por el recurso carpeta sin afirmar.
    def _walk_error_app(e):
        raise SystemExit(
            f"ios/PeanutsIOS ilegible en comprobar_app: "
            f"{e.filename or e}: {e.strerror or e}")
    for dp, dn, fn in os.walk("ios/PeanutsIOS",
                              onerror=_walk_error_app):
        for nombre in sorted(dn + fn):
            ruta = os.path.join(dp, nombre)
            rel = os.path.relpath(ruta, "ios/PeanutsIOS")
            # r111-7: solo el .DS_Store archivo regular se
            # salta; un symlink o carpeta con ese nombre
            # se saltaba antes de mirar islink/isdir y el
            # escaneo de XcodeGen lo veia igual.
            if nombre.casefold() == ".ds_store" \
                    and not os.path.islink(ruta) \
                    and os.path.isfile(ruta):
                continue
            if os.path.islink(ruta):
                raise SystemExit(f"symlink en la carpeta de la app: "
                                 f"{ruta}")
            if os.path.isdir(ruta):
                if rel not in carpetas:
                    raise SystemExit(
                        f"carpeta fuera de la forma conocida en la "
                        f"app: {ruta} (un .swift ahí compila sin "
                        "pasar por el cruce dlsym de CI)")
                continue
            if not os.path.isfile(ruta):
                raise SystemExit(f"no regular en la carpeta de la "
                                 f"app: {ruta}")
            vistos.add(rel)
            # r110-4: Foo.swift/foo.swift en APFS son uno;
            # el escaneo de carpeta los listaba dos veces.
            _clave = rel.casefold()
            if _clave in _vistos_caja and \
                    _vistos_caja[_clave] != rel:
                raise SystemExit(
                    f"archivos de la app que solo difieren "
                    f"en caja: {_vistos_caja[_clave]} y {rel}")
            _vistos_caja[_clave] = rel
            if rel in archivos or rel in conocidos:
                continue
            if "/" not in rel and nombre.endswith(".swift"):
                continue
            raise SystemExit(
                f"archivo fuera de la forma conocida en la app: "
                f"{ruta} (compilaría o viajaría por el escaneo de "
                "carpeta de XcodeGen sin pasar por este frente; "
                "si es a propósito, actualiza comprobar_app)")
    faltan = ((conocidos - {"PeanutsIOS.entitlements",
                             "controller-art.txt",
                             "nintendo_ext.ttf"})
              | (archivos - {"pack/tools.zip",
                             "pack/version.txt"})) - vistos
    if faltan:
        raise SystemExit(f"faltan archivos conocidos de la app: "
                         f"{sorted(faltan)}")
    import xml.etree.ElementTree as ET
    def _dicts_sin_duplicadas(elem, ruta):
        if elem.tag == "dict":
            # r115-6: conjunto de vistos, no count() por
            # clave (cuadratico en un dict grande).
            _vistas, _dup = set(), set()
            for h in elem:
                if h.tag != "key":
                    continue
                if h.text in _vistas:
                    _dup.add(h.text)
                _vistas.add(h.text)
            # r117-8: una <key/> sin texto da None y
            # sorted({None, 'x'}) moria con TypeError
            # (traceback) en vez de nombrar duplicadas.
            dup = sorted(_dup, key=lambda v: (v is None, v))
            if dup:
                raise SystemExit(
                    f"{ruta} con claves duplicadas {dup} "
                    "(plistlib/Xcode se quedan con la última "
                    "en silencio)")
        for hijo in elem:
            _dicts_sin_duplicadas(hijo, ruta)
    try:  # r113-5: Info.plist mal formado/ilegible
        # r115-6: tope de tamano como el JSON de r114-9;
        # ET.parse cargaba un plist arbitrariamente
        # grande entero en memoria. El real son ~3 KB.
        with open("ios/PeanutsIOS/Info.plist", "rb") as fh:
            _datos_plist = fh.read((32 << 20) + 1)
        if len(_datos_plist) > 32 << 20:
            raise SystemExit(
                "ios/PeanutsIOS/Info.plist pasa de "
                "32 MiB; no es el plist conocido")
        _raiz_plist = ET.fromstring(_datos_plist)
    except SystemExit:
        raise
    except Exception as e:
        raise SystemExit(
            f"ios/PeanutsIOS/Info.plist ilegible: {e}")
    try:
        _dicts_sin_duplicadas(
            _raiz_plist, "ios/PeanutsIOS/Info.plist")
    except RecursionError:
        # r114-9: un plist anidado miles de niveles parsea
        # pero la recursion de _dicts moria con traceback
        # (el gemelo JSON _finitos ya tenia red en r113-5).
        raise SystemExit(
            "ios/PeanutsIOS/Info.plist con anidado "
            "demasiado profundo")
    def _json_sin_duplicadas(ruta):
        dup = set()
        def gancho(pares):
            # r115-6: gemelo del plist, conjunto de
            # vistos en vez de count() por clave.
            # r117-8: dup era lista y «c not in dup»
            # recorria las duplicadas ya vistas por cada
            # repeticion (cuadratico con muchas claves
            # duplicadas distintas en 32 MiB).
            _vistas = set()
            for c, _v in pares:
                if c in _vistas:
                    dup.add(c)
                _vistas.add(c)
            return dict(pares)
        def _constante(c):
            raise SystemExit(
                f"{ruta} con constante JSON no estricta {c}")
        try:  # r113-5: JSON roto/no UTF-8/profundo
            # r114-9: sin tope de tamano, un catalogo/
            # interruptores plantado enorme se cargaba
            # entero en memoria aqui y en el iPhone; los
            # reales son ~1,7 MB y ~0,35 MB.
            with open(ruta, "rb") as fh:
                _datos = fh.read((32 << 20) + 1)
            if len(_datos) > 32 << 20:
                raise SystemExit(
                    f"{ruta} pasa de 32 MiB; no es el JSON "
                    "generado conocido")
            valor = json.loads(
                _datos.decode("utf-8"),
                object_pairs_hook=gancho,
                parse_constant=_constante)
        except SystemExit:
            raise
        except Exception as e:
            raise SystemExit(f"{ruta} ilegible: {e}")
        def _finitos(v):
            if isinstance(v, float) and not (
                    -float("inf") < v < float("inf")):
                raise SystemExit(
                    f"{ruta} con número JSON no finito {v}")
            if isinstance(v, dict):
                for x in v.values():
                    _finitos(x)
            elif isinstance(v, list):
                for x in v:
                    _finitos(x)
        try:  # r113-5: anidado profundo, RecursionError
            _finitos(valor)
        except RecursionError:
            raise SystemExit(
                f"{ruta} con anidado JSON demasiado "
                "profundo")
        if dup:
            raise SystemExit(
                f"{ruta} con claves JSON duplicadas "
                f"{sorted(dup)[:10]} (json.load se queda con "
                "la última en silencio)")
        return valor
    for ruta_json in ("ios/PeanutsIOS/catalogo.json",
                      "ios/PeanutsIOS/interruptores.json"):
        _json_sin_duplicadas(ruta_json)
    # Contents.json exactos: el PNG del icono se afirma por chunks
    esperado_icono = {
        "images": [{"filename": "AppIcon-1024.png",
                    "idiom": "universal", "platform": "ios",
                    "size": "1024x1024"}],
        "info": {"author": "xcode", "version": 1},
    }
    esperado_catalogo = {"info": {"author": "xcode", "version": 1}}
    for ruta, esperado in (
            ("ios/PeanutsIOS/Assets.xcassets/AppIcon.appiconset/"
             "Contents.json", esperado_icono),
            ("ios/PeanutsIOS/Assets.xcassets/Contents.json",
             esperado_catalogo)):
        if _json_sin_duplicadas(ruta) != esperado:
                raise SystemExit(f"{ruta} != Contents.json conocido "
                                 f"{esperado}")
    icono = ("ios/PeanutsIOS/Assets.xcassets/"
             "AppIcon.appiconset/AppIcon-1024.png")
    # r117-7: solo se miraban los 29 B del IHDR: un PNG
    # truncado tras la cabecera (sin IDAT/IEND o con
    # CRC roto) pasaba comprobar_app y moria en
    # actool sin nombrar el icono. Recorrer los chunks
    # con CRC, IDAT presente e IEND exacto al final;
    # el real son ~150 KB, tope holgado 4 MiB.
    import zlib as _zlib
    try:  # r113-5: icono ilegible entre walk y open
        with open(icono, "rb") as fh:
            datos_icono = fh.read((4 << 20) + 1)
    except OSError as e:
        raise SystemExit(
            f"{icono} ilegible: {e.strerror or e}")
    def _icono_mal(que):
        raise SystemExit(f"{icono} no es PNG 1024x1024 RGB "
                         f"sin alfa: {que}")
    if len(datos_icono) > (4 << 20):
        _icono_mal("pasa de 4 MiB")
    if len(datos_icono) < 29 \
            or not datos_icono.startswith(
                b"\x89PNG\r\n\x1a\n") \
            or datos_icono[12:16] != b"IHDR" \
            or struct.unpack(">IIBBBBB",
                             datos_icono[16:29]) \
            != (1024, 1024, 8, 2, 0, 0, 0):
        _icono_mal("IHDR")
    _pos, _idat, _iend = 8, False, False
    while _pos + 12 <= len(datos_icono):
        _tam = struct.unpack(
            ">I", datos_icono[_pos:_pos + 4])[0]
        _tipo = datos_icono[_pos + 4:_pos + 8]
        _fin = _pos + 12 + _tam
        if _fin > len(datos_icono):
            _icono_mal(f"chunk {_tipo!r} truncado")
        if struct.unpack(
                ">I", datos_icono[_fin - 4:_fin])[0] != \
                _zlib.crc32(
                    datos_icono[_pos + 4:_fin - 4]) \
                & 0xFFFFFFFF:
            _icono_mal(f"CRC roto en {_tipo!r}")
        if _tipo == b"IDAT":
            _idat = True
        _pos = _fin
        if _tipo == b"IEND":
            _iend = True
            break
    if not _idat or not _iend or _pos != len(datos_icono):
        _icono_mal("sin IDAT/IEND o con cola tras IEND")


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 allow_abbrev=False)
    ap.add_argument("--check", action="store_true",
                    help="no escribe; sale 1 si caducó")
    if any(a in ("-h", "--help")
           for a in sys.argv[1:]) and len(sys.argv) > 2:
        ap.error("--help con argumentos extra")
    if sys.argv[1:].count("--check") > 1:
        ap.error("--check repetido")
    args = ap.parse_args()
    if not args.check:
        # Antes de leer el árbol, no solo al escribir
        _bloquear()
    # Ancestros symlink (r93): la salida se rechazaba si era
    # enlace, pero con ios/ o engine/manifests enlazados se
    # escribia (o el --check leia) fuera del arbol con rc 0,
    # como catalogo/interruptores/icono.
    for _carpeta in ("ios", "engine", "engine/manifests"):
        if os.path.islink(_carpeta):
            raise SystemExit(
                f"{_carpeta}: symlink no admitido en el proyecto")
    fs = fuentes()
    comprobar_cabeceras(fs)
    comprobar_app()
    salidas = {"ios/project.yml": project_yml(fs),
               "engine/manifests/fuentes-motor.txt": manifiesto(fs)}
    if args.check:
        mal = []
        for p, c in salidas.items():
            if os.path.islink(p) or not os.path.isfile(p):
                mal.append(p)
                continue
            # r111-3: una salida no UTF-8 moria con
            # UnicodeDecodeError (traceback) en vez de
            # «caducado», y una enorme se cargaba entera;
            # comparar en bytes con tope, como r110-3.
            esperado = c.encode("utf-8")
            # r112-7: ilegible entre el isfile y el open
            # (permiso/carrera) era traceback, no caducado.
            try:
                with open(p, "rb") as fh:
                    if fh.read(len(esperado) + 1) != esperado:
                        mal.append(p)
            except OSError:
                mal.append(p)
        if mal:
            print("caducado:", ", ".join(mal),
                  "— regenera con tools/generar_proyecto_motor.py")
            return 1
        print(f"al día: {len(fs)} fuentes")
        return 0
    # Temporales únicos y las dos salidas escritas antes de
    for p in salidas:
        if os.path.islink(p) or (os.path.lexists(p)
                                 and not os.path.isfile(p)):
            raise SystemExit(
                f"salida no regular: {p} (carpeta/FIFO/"
                "enlace); no se escribe nada")
    temporales = {}
    try:
        for p, c in salidas.items():
            fd, temporal = tempfile.mkstemp(
                dir=os.path.dirname(p) or ".",
                prefix="." + os.path.basename(p) + ".")
            temporales[p] = temporal
            os.chmod(temporal, 0o644)
            with os.fdopen(fd, "w", encoding="utf-8",
                           newline="\n") as fh:
                fh.write(c)
                fh.flush()
                os.fsync(fh.fileno())
        for p, temporal in temporales.items():
            os.replace(temporal, p)
            _fd = os.open(os.path.dirname(p) or ".",
                          os.O_RDONLY)
            try:
                os.fsync(_fd)
            finally:
                os.close(_fd)
            print("escrito", p)
    except OSError as e:
        # r118-10: mkstemp/escritura/replace/fsync sin
        # red morian con traceback (icono/catalogo ya
        # nombran el fallo); el parcial propio se
        # retira en el finally.
        raise SystemExit(
            f"proyecto: no se pudo escribir: "
            f"{e.strerror or e}")
    finally:
        for temporal in temporales.values():
            try:
                if os.path.lexists(temporal):
                    os.unlink(temporal)
            except OSError:
                pass
    print(len(fs), "fuentes")
    return 0


if __name__ == "__main__":
    sys.exit(main())
