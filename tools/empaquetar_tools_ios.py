#!/usr/bin/env python3
"""Empaqueta tools.zip del packer iOS, espejo de nxPackTools de
app/build.gradle del original (APK bundled: perfiles completos en el
zip, sin descargar nada para construir).

    python3 tools/empaquetar_tools_ios.py --upstream upstream/peanuts-native \
        --salida ios/PeanutsIOS/pack

Escribe <salida>/tools.zip y version.txt. Falla ruidosamente si
falta cualquier pieza que el packer en dispositivo necesita.
"""
import argparse
import ast
import atexit
import errno
import fcntl
import fnmatch
import hashlib
import os
import re
import shutil
import stat
import struct
import sys
import unicodedata
import zipfile
from pathlib import Path

RAIZ = Path(__file__).resolve().parent.parent

# Includes de nxPackTools (build.gradle)
INCLUIR = [
    "packer/formats/*.py",
    "scripts/pack_android.py", "scripts/pack_dump.py",
    "scripts/dump_layout.py", "scripts/nsp_extract.py",
    "scripts/nup_meta.py", "scripts/log_digest.py",
    "scripts/packer_env.py",
    "packer/*.py", "games/*.py", "engine/gfx/nvn/*.h",
    "engine/peanuts/profile/mod_memory.tsv",
    "engine/peanuts/profile/gen_runtime_profile.py",
    "peanuts-docs/reference/env_switches.tsv",
    "peanuts-docs/reference/env_gates_retired.tsv",
    "engine/peanuts/nsp_romfs.py",
    "engine/peanuts/reuse/*.py", "engine/peanuts/reuse/equiv.tsv",
    "engine/peanuts/mods/*.py",
    "packer/rewriter_equiv/*",
    "packer/sdk_patches.tsv",
    "games/*/patches.py", "games/*/patches.tsv",
    "packer/*.lock", "packer/vk_android_same.tsv",
    "packer/dmsh_chain_same.tsv",
    "packer/dmsh_xlate/Program.cs", "packer/dmsh_xlate/*.csproj",
    "third_party/ryujinx/src/**/*.cs",
    "third_party/ryujinx/src/**/*.csproj",
    "packer/dmsh_xlate_android/*.cs", "packer/dmsh_xlate_android/*.csproj",
    "packer/vk_android_spv_native/spvn.c",
    "packer/rwspin_native/rwspin.c",
    "kits/signing-key.pub",
    # Licencias de lo que viaja compilado o en el zip
    "third_party/ryujinx/LICENSE.txt",
    "third_party/ryujinx/COPYING.GPL-3.0",
    "third_party/zstd-zbic/LICENSE",
]
# Perfiles completos (bundled)
EXCLUIR_JUEGO = ("README.md", "vk_prewarm.bin", "vk_programs.bin",
                 "pc_build.tsv", "thread_cuts.py")
OBLIGATORIOS = (
    ['scripts/' + _n + '.py' for _n in (
        "pack_ios pack_android pack_dump dump_layout nsp_extract nup_meta "
        "log_digest packer_env "
        ).split()] +
    ['games/game.py'] +
    ['packer/' + _n + '.py' for _n in (
        "patch_nso shader_split dmsh_build dmsh_chain dmsh_abi "
        "dmsh_ampere dmsh_facts nso nso_asm nso_code ue_cvar ue_malloc "
        "ue_region fps_target loader_census sdk_patches cnmt nsp nup "
        "romfs romfs_image shader_readers nro_collect xmod "
        ).split()] +
    ['games/profile_guess.py'] +
    ['packer/sdk_patches.tsv'] +
    ['packer/' + _n + '.py' for _n in (
        "nso_match vk_android_delta boot_nro nso_syms smash_arc "
        "env_switches uepak cpk mvgl ttdat d3cpk cra frostbite unityfs "
        "eabig ycd hvp ue_ondevice "
        ).split()] +
    ['packer/formats/ssr_' + _n + '.py' for _n in (
        "arh bdt bea bl bnd2 bnd2_v2 cpk cra d3cpk drp eabig frostbite "
        "fzlc gfpak heaps hvp idcl idrk iga kpka kt linkdata mtarc mvgl "
        "nlg nmpl p3a pdat pkd pkz rdhs rfrm rfx rpf6 smash_arc snowdrop "
        "telltale tiger trinity ttdat ue3 ue_io ue_legacy vbf vc2k "
        "vc2k_main vfs3 ycd zip "
        ).split()] +
    ['packer/' + _n + '.py' for _n in (
        "scene_res ue_ui_aspect romfs_rows "
        ).split()] +
    ['engine/apple/gfx/nvn/dmsh_chain.h'] +
    ['nvn/dmsh_abi.h'] +
    ['apple-tools/dmsh_' + _n + '.py' for _n in (
        "abi alpha ampere atomic build chain entry fetch geometry logic "
        "mesh meshstage metalwa pull "
        ).split()] +
    ['apple-tools/dmsh_pull.metal'] +
    ['apple-tools/dmsh_' + _n + '.py' for _n in (
        "pvm reflect rewrite side tess vin wide wrap "
        ).split()] +
    ['engine/peanuts/profile/gen_runtime_profile.py'] +
    ['engine/peanuts/profile/mod_memory.tsv'] +
    ['kits/signing-key.pub'])


def _symlink_en_camino(upstream, f):
    """Symlink en cualquier componente, no solo el final: una
    carpeta enlace (packer/formats -> fuera) metía archivos de
    fuera del upstream con ruta de dentro."""
    rel = f.relative_to(upstream)
    actual = upstream
    for parte in rel.parts:
        actual = actual / parte
        if actual.is_symlink():
            return actual
    return None


def _store_tablas(upstream):
    """El store de tablas grandes, como games/game.py
    tables_store: DM_TABLES_STORE, else peanuts-tables en el
    .git del clon (o el commondir del worktree), else caché."""
    if os.environ.get("DM_TABLES_STORE"):
        return Path(os.environ["DM_TABLES_STORE"])
    dot = upstream / ".git"
    if dot.is_dir():
        return dot / "peanuts-tables"
    if dot.is_file():
        try:
            # r118-9: read_text() sin tope de .git y
            # commondir (dos lineas cortas en un clon
            # real): un archivo plantado enorme se
            # cargaba entero antes de caer a la cache.
            def _corto(ruta):
                with open(ruta, "rb") as _f:
                    _d = _f.read(65537)
                if len(_d) > 65536:
                    raise OSError("pasa de 64 KiB")
                return _d.decode("utf-8")
            propio = (upstream / _corto(dot).split(
                "gitdir:", 1)[1].strip()).resolve()
            comun = propio / "commondir"
            return ((propio / _corto(comun).strip()).resolve()
                if comun.is_file() else propio) / "peanuts-tables"
        # r112-8: un .git/commondir no UTF-8 lanzaba
        # UnicodeDecodeError (traceback) en vez de caer
        # a la cache, como un .git ilegible.
        except (OSError, IndexError, UnicodeDecodeError):
            pass
    cache = os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache"
    return Path(cache) / "peanuts-native" / "tables"


def _blob_id(ruta):
    """El git blob id de los bytes (sha1 de «blob <n>\\0» + datos)."""
    h = hashlib.sha1(b"blob %d\0" % ruta.stat().st_size)
    with open(ruta, "rb") as f:
        for trozo in iter(lambda: f.read(1 << 20), b""):
            h.update(trozo)
    return h.hexdigest()


def _abrir_parcial(ruta, modo):
    """Un .parcial FIFO colgaba el empaquetador al abrirlo y uno
    enlace escribía fuera: se retira lo que no es regular y se
    abre sin seguir enlaces ni bloquear."""
    if ruta.is_symlink() or (os.path.lexists(ruta)
                             and not ruta.is_file()):
        raise SystemExit(
            f"tools.zip: {ruta} no es un archivo regular "
            "(carpeta/FIFO/enlace); no se toca")
    try:
        ruta.unlink(missing_ok=True)
        fd = os.open(ruta, os.O_WRONLY | os.O_CREAT
                     | os.O_EXCL
                     | getattr(os, "O_NONBLOCK", 0)
                     | getattr(os, "O_NOFOLLOW", 0),
                     0o644)
    except OSError as e:
        raise SystemExit(
            f"tools.zip: parcial {ruta} no utilizable: "
            f"{e.strerror or e}")
    if not stat.S_ISREG(os.fstat(fd).st_mode):
        os.close(fd)
        raise SystemExit(f"tools.zip: {ruta} no es un archivo regular")
    return os.fdopen(fd, modo)


# Nada de claves/secretos/datos del juego en
NOMBRES_SENSIBLES = set((
    ".ash_history|.authinfo|.bash_history|.bash_sessions|.boto|"
    ".bunfig.toml|.condarc|.csh_history|.curlrc|.dockercfg|"
    ".duckdb_history|.env|.envrc|.fish_history|.gdb_history|.gdbinit|"
    ".gemrc|.git-credentials|.gitconfig|.gitmodules|"
    ".gnuplot_history|.history|"
    ".htpasswd|.irb_history|.julia_history|.ksh_history|.lesshst|"
    ".lldbinit|.mongosh_repl_history|.my.cnf|.mysql_history|.netrc|"
    ".node_repl_history|.npmrc|.nu_history|.octave_hist|.pgpass|"
    ".pry_history|.psql_history|.pypirc|.python_history|"
    ".rediscli_history|.renviron|.rhistory|.rprofile|.s3cfg|"
    ".scala_history|.sh_history|.sqlite_history|.tcsh_history|"
    ".terraformrc|.vault-token|.viminfo|.wgetrc|.xonsh_history|"
    ".yarnrc|.yarnrc.yml|.zsh_history|.zsh_sessions|_netrc|adbkey|"
    "application_default_credentials.json|auth.json|authorized_keys|"
    "bookmarks|bunfig.toml|cookies|cookies.txt|credentials|"
    "credentials.json|credentials.tfrc.json|curlrc|current session|"
    "current tabs|deploy_key|root_key|dev.keys|envrc|favicons|global.sbt|"
    "gradle.properties|gshadow|history|hosts.yaml|hosts.yml|htpasswd|"
    "id_dsa|id_ecdsa|id_ecdsa_sk|id_ed25519|id_ed25519_sk|id_rsa|"
    "id_xmss|init.gradle|ivysettings.xml|key.properties|known_hosts|"
    "kubeconfig|last session|last tabs|local.properties|login data|"
    "logins.json|main.npdm|main.shada|master.passwd|netrc|npmrc|"
    "nuget.config|passwd|password|passwords|pip.conf|privkey|"
    "prod.keys|pypirc|secret|settings.xml|shadow|shortcuts|"
    "signing-key|terraform.rc|title.keys|token.json|top sites|"
    "vault-token|wallet.dat|wallet.json|web data|wgetrc|"
    ".elvish_history|.ion_history|.jshell_history|.jupyter_history|"
    ".ipython_history|.node_history|.deno_history|.bun_history|"
    ".go_history|.cargo_history|.php_history|.perl_history|"
    ".lua_history|.kubectl_history|.docker_history|.git_history|"
    ".hg_history|.terraform_history|.ansible_history|.aws_history|"
    ".gcloud_history|consolehost_history.txt|prefs.js|addons.json|"
    "extensions.json|key4.db|cert9.db|places.sqlite|"
    "sessionstore.jsonlz4|recovery.jsonlz4|search.json.mozlz4|"
    ".wget-hsts|.gitcookies|key_datas|repositories.yaml|"
    "clouds.yaml|rclone.conf|.rclone.conf|"
    "known_hosts2|secure preferences|"
    ".codex|.claude|.cursor|.windsurf|.aider|"
    ".continue|.copilot|.gemini|.openai|"
    ".anthropic|.codeium|.tabnine|.sourcegraph|"
    ".cody|.zed|.helix|.kak|.micro|.nanorc|"
    ".psqlrc|.sqliterc|.duckdbrc|.mongorc.js|"
    ".irbrc|.pryrc|"
    "network persistent state|transportsecurity|"
    ".parentlock|"
    ".cocoapods|.fastlane|.sccache|.coursier|"
    ".metals|.bloop|.ammonite|.pub-cache|"
    ".dart_tool|.expo|.metro|.swiftpm|.tuist|"
    ".mint|.carthage|"
    ).rstrip("|").split("|"))
# Canonico de sensibles (r56)
EXTENSIONES_SENSIBLES = tuple((
    ".1pux .3ds .aab .accdb .adf .age .agekey .apikey .apk .arrow "
    ".asc .atr .auth .avro .bios .bks .br .bz2 .cab .cacerts .ccache "
    ".ccd .cci .cdi .cer .cert .certificate .chd .cia .cookie "
    ".cookies .core .cred .credentials .creds .crl .crt .cso .csr "
    ".cue .cxi .db .deb .der .dll .dmg .dmp .dms .dol .dsk .duckdb "
    ".dump .ecdsa .ed25519 .elf .enc .encrypted .env .exe .feather "
    ".gb .gba .gbc .gcm .gcz .gdi .gg .gpg .har .hdf .hmac .img .ipa "
    ".ipf .ips .iso .jag .jceks .jks .joblib .jsonlz4 .jwk .jwks .kdb "
    ".kdbx .key .keychain .keychain-db .keyfile .keyring .keys "
    ".keystore .keytab .krb5cc .ldb .ldf .lnx .lz4 .mdb .mdf .mds "
    ".minisig .minisign .mnemonic .mobileconfig .mobileprovision .msi "
    ".n64 .nca .nacp .cnmt .ips32 .ncz .ndf .nds .nes .ngp .nkit .npdm .npy .npz .nrg "
    ".nro .nso .nsp .nsz .nup .orc .otp .ova .ovf .ovpn .p10 .p12 .p7 "
    ".p7b .p7c .p7m .p7s .p8 .pak .parquet .passwd .pbp .pcap .pcapng "
    ".pce .pem .pfx .pgp .pickle .pk3 .pk4 .pkcs12 .pkcs8 .pkg .pkl "
    ".pnk .ppk .priv .private .provisionprofile .pup .qcow2 .rar .rom "
    ".rpl .rpm .rpx .rsa .rvz .scr .secret .secrets .self .session "
    ".sfc .shm .sig .signature .sigstore .smc .sms .spc .sprx .sql "
    ".sqlite .sqlite3 .sst .sys .tap .tar .tbz2 .tfplan .tfstate "
    ".tfvars .tgz .tik .token .tokens .totp .truststore .txz .tzx "
    ".v64 .vault .vb .vdi .vhd .vhdx .vmdk .vpk .wad .wal .wallet "
    ".wbfs .wsc .wud .wux .x509 .xbe .xbel .xci .xcz .xex .z64 .zso "
    ".zst .appx .msix .arj .lzo .dill "
    ".hprof .etl .evtx .mdmp .ipynb .hex .srec .fw .vmx "
    ".nvram .crash .cosign .sbom .spdx .cdx .vex "
    ".bundle .seed .xprv .wif .mozlz4 "
    ".ciso .wia .sfo .cetk .h3 .sna .z80 .trd .scl .fdi "
    ".sparseimage .tlz .lz "
    ".pkcs7 .p7r .srl .rnd .sec .mem .dd .qcow "
    ".box .hdd .pvm .utm .ace .zoo .arc .lha .sit "
    ".hqx .uue .par2 .z01 .torrent .aria2 "
    ".crdownload .download .part .lnk .url .d64 "
    ".prg .adz .rap .rif .kip .kirbi .psafe3 "
    ".intoto .dsse .sdf .dbf .journal .pprof "
    ".heapsnapshot .cpuprofile .mdmp "
    ".msc .sar .dwp .yasm .gas .fasm .masm .tasm .rgs .tlh .tli .odl .midl .acf .rpc .xdr .dml .psql .mysql .nc .cdf .rds .rdata .keras .pb .param .mnn .tnn .uff .plan .trt .openvino .star .starlark .nf .cwl .wdl .smk .sas .sps .do .dta .sav .por .mlx .slx .mdl .swiftdoc .clip .csp .procreate .ram .nomad .consul .neon .dist .markdown .ins .ltx .wiki .creole .textile .pod .man .text .err .trace .debug .info .warn .psv .ssv .xlsm .numbers .pages .keynote .wpd .usd .eot .fon .fnt .bdf .pcf .wat .wast .wit .cairo .fe .huff .yul .pp .dpr .dfm .lpr .hsc .mly .mll .bas .frm .ctl .pag .dsr .dob .dsn .dws .edn .rktl .scrbl .ss .php3 .php4 .php5 .phps .phtml .ctp .ru .haml .slim .moon .tl .teal .sed .dbml .astro .mdx .coffee .litcoffee .iced .ls .styl .stylus .postcss .xhtml .xsl .xslt .rss .atom .jsonl .user .adm .adml .admx .gpo .pol .appinstaller .mpkg .sub .vxd .swiftpm .macho .flatbuf .meson .mill .bazelrc .buckconfig .plzconfig "
    ".3dsx .smdh .dsi .mai .xcp .tbz .litertlm .engine .bip39 .nuspec .apkm .odex .vdex .art .qml .qrc .ui .vapi .eex .heex .leex .gd .rpy .ink .mdc .mod .xm .it .s3m .ttc .dfont .dwg .dxf .step .stp .iges .igs .3mf .amf .gcode .scad .fcstd .kfx .azw4 .cb7 .xlsb .pptm .docm .dotx .xltx .potx .shp .shx .prj .geojson .kml .gpx .ipc .zarr .mar .rockspec .uc .gdscript .tscn .tres .unity .prefab .uasset .umap .intersect .nims "
    ".sln .slnx .xcconfig .pbxproj .xcscheme .xcworkspacedata .xcsettings .xcuserstate .xcplayground .playground .ninja .ld .def .exp .lib .res .tlb .ocx .cpl .drv .efi .wasm .bc .ll .obj .gguf .ggml .safetensors .onnx .pt .pth .ckpt .h5 .hdf5 .tflite .mlmodel .mlpackage .coreml .bsp .map .dem .srm .mcr .gci .dat .bak .tmp .swp .patch .diff .dockerfile .containerfile "
    ".pyx .pxd .pxi .gyp .gypi .cmake .rkt .cljs .cljc .ex .erl .hrl .ml .mli .awk .pl .pm .rake .sc .vbs .bat .cmd .psm1 .psd1 .dex .aar .apks .xapk .appimage .flatpak .snap .sz .zz .zpaq .lzh .webloc .desktop .service .socket .timer .mount .automount .swap .target .path .slice .scope .device .nspawn .container .volume .network .kube .fift .tolk .sway .noir .leo .move .sol .vy .tact .func .circom .clar .zon .conda "
    ".clj .scm .exs .fnl .janet .hy .gleam .rei .purs .idr .lidr .agda .lagda .v .sv .svh .vhdl .just .hocon .opam .litert .dockerignore .npmignore .eslintignore .prettierignore .code-workspace .sublime-project .sublime-workspace .packer .vagrant .ansible .helm .k8s .editorconfig "
    ".knip .lefthook .renovate .rspack .rolldown .parcel .swc .vitest .jest .trivy .grype .syft .nickel .ncl .dhall .jsonnet .kdl .ron .hjson .cson .bzl .selenium .karma .jasmine .cucumber .protractor .testcafe .nightwatch .wdio .kustomize .helmfile .goreleaser .spectral .kson .tml .rego .pyson .hcl2 .sinon .enzyme .tape .qunit .chromatic .percy .backstop .happo .argos .codacy .qodana .veracode .stories .golden .baseline .fixture .spy .fake .dummy .istanbul .bugsnag .rollbar .honeybadger .airbrake .raygun .logrocket .fullstory .amplitude .mixpanel .launchdarkly .statsig .lcov .junit .cobertura .jacoco .gcov .splitio .optimizely .growthbook .flagsmith .configcat .unleash .flipt .devcycle .eppo .vwo .abtasty .kameleoon .rollout .cohort .audience .targeting .allocation .heapio .segmentio .rudderstack .snowplow .matomo .piwik .clicky .chartbeat .parsely .comscore .nielsen .quantcast .funnel .conversion .churn .ltv .engagement .umami .fathom .pirsch .goatcounter .ackee .shynet .tinylytics .webalizer .awstats .simpleanalytics .counterdev .countly .heatmap .sessionreplay .visitor .pageview .bounce .hotjar .mouseflow .luckyorange .smartlook .inspectlet .crazyegg .sessioncam .quantummetric .contentsquare .medallia .qualtrics .survicate .csat .questionnaire .respondents .satisfaction .testimonial .trackjs .loggly .papertrail .splunk .scalyr .axiom .betterstack .highlight .openreplay .mparticle .tealium .dynamicyield .clickstream .scrolldepth .deadclick .formanalytics .userjourney .hubspot .marketo .pardot .eloqua .braze .iterable .customerio .onesignal .pushwoosh .airship .clevertap .moengage .journeys .campaigns .audiences .segments .webpush .intercom .zendesk .freshdesk .helpscout .chatwoot .mailchimp .sendgrid .mailgun .postmark .sparkpost .klaviyo .activecampaign .inbox .tickets .helpdesk .newsletters .subscribers .drift .crisp .olark .smartsupp .livechat .tawkto .gosquared .userlike .helpshift .kayako .deskpro .groovehq .statuspage .pagerduty .opsgenie .victorops .xmatter .incidentio .rootly .firehydrant .blameless .alertops .squadcast .ilert .incidents .escalations .rotations .postmortems .responders .pipedrive .closeio .freshsales .zoho .insightly .nutshell .sugarcrm .vtenext .odoo .erpnext .attio .capsulecrm .deals .leads .quotes .invoices .opportunities .gusto .rippling .deel .hibob .personio .factorialhr .workable .greenhouse .leverhq .ashbyhq .smartrecruiters .bamboohr .payrolls .payslips .employees .candidates .timesheets .quickbooks .xero .freshbooks .waveapps .sageintacct .netsuite .dynamics365 .sapconcur .expensify .ramp .brex .relay .ledgers .journals .receipts .expenses .budgets .forecasts .taxreturns .docusign .pandadoc .hellosign .dropboxsign .adobesign .signnow .eversign .rightsignature .signaturit .yousign .scrivle .anvilapi .covenants .agreements .signatures .clauses .addendums .exhibits .affidavits .notaries "
    # r94: las que faltaban de la clase del kit
    # (contenedor del juego, script y anidado).
    ".nrr .sarc .pack .sh .command .ps1 .jar .zip .7z "
    # r95: anidado/script que ni aquí estaban (.xz,
    # .crx, .whl, .js/.lua/.php/.scpt…); .cs/.swift
    # no, son código legítimo de INCLUIR.
    ".xz .crx .whl .egg .gem .nupkg .js .mjs .cjs "
    ".ts .tsx .jsx .rb .lua .php .wsf .hta .scpt "
    ".applescript .zsh .fish .ksh .csh .bash .class "
    # r96: bundle Apple con el binario sin extensión
    # dentro (evil.app/Contents/MacOS/evil, .framework,
    # .kext, .xpc…) y .ko/.edat/.psarc viajaban en
    # tools.zip/IPA dentro de un perfil; ninguna pieza
    # de INCLUIR ni del perfil legítimo los trae. El
    # .c/.h/.metal no: es código legítimo de INCLUIR.
    ".app .framework .kext .xpc .appex .plugin "
    ".prefpane .qlgenerator .saver .component "
    ".driver .dext .systemextension .wdgt "
    ".xcodeproj .xcworkspace .ko .edat .sdat "
    ".psarc .assets "
    # r97: activo del juego (.bfres/.bntx/.szs/
    # .byaml/.msbt/.bfstm), media (.png/.wav/.mp4/
    # .ttf), guardado (.state/.dsv), documento/3D
    # (.pdf/.docx/.fbx) y bundle ejecutable
    # (.swf/.appxbundle/.pck) viajaban en
    # tools.zip/IPA dentro de un perfil; ninguna
    # pieza de INCLUIR ni del perfil legitimo los
    # trae. El config generico (.xml/.yaml/.ini/
    # .plist) no: puede ser pieza de INCLUIR.
    ".bfres .bntx .szs .byaml .byml .msbt .msbp .bflim "
    ".bfstm .bcstm .bfsar .bfarc .bars .bwav .lopus .rstb "
    ".bftex .g1t .g1m .bfcha .bfcln .bffnt .bfrsd .yaz0 "
    ".png .jpg .jpeg .gif .webp .bmp .tga .dds "
    ".ktx .astc .wav .mp3 .ogg .flac .aac .opus "
    ".m4a .mp4 .mov .mkv .webm .avi .wmv .mpg "
    ".mpeg .mid .midi .ttf .otf .woff .woff2 .state "
    ".save .slot .dsv .duc .m3u .cht .eep .mpk "
    ".terminal .inetloc .wflow .alfredworkflow .pdf .doc .docx .docm "
    ".xls .xlsx .xlsm .ppt .pptx .pptm .odt .epub "
    ".mobi .azw3 .cbz .cbr .psd .ai .blend .fbx "
    ".gltf .glb .usdz .swf .air .appxbundle .msixbundle .eappx "
    ".xap .unity3d .pck "
    # r98: layout/audio que quedaba (.bflyt/.acb/
    # .wem), atajo .shortcut/.scptd, motor ajeno
    # (.utoc/.rpa/.rgssad), ROM retro (.a26/.fds),
    # archivo .cpio/.wim, firmware .dfu/.ota,
    # foto .heic/.avif, correo .eml/.pst y 3D
    # .stl/.dae viajaban en tools.zip/IPA dentro
    # de un perfil; ninguna pieza de INCLUIR ni
    # del perfil legitimo los trae. La web
    # (.html/.svg/.css) y el .log no: puede ser
    # fixture de INCLUIR (rewriter_equiv/*); en
    # el kit si caen desde esta ronda.
    ".bflyt .bflan .bfma .bgsh .acb .awb .hca "
    ".adx .vag .at3 .xma .wem .bnk .fsb .scd "
    ".strm .brstm .brsar .brfnt .tpl .bti .bmd "
    ".bdl .gtx .gsh .nut .pvr .pkm .etc2 "
    ".shortcut .scptd .quadlet .directory .link "
    ".node .xaml .axml .storyboard .xib "
    ".entitlements .apns .utoc .ucas .upk .rpa "
    ".rpyc .rgssad .rgss2a .rgss3a .rvdata2 .obb "
    ".tipa .cpio .xar .wim .esd .swm .shar .sitx "
    ".sea .s19 .dfu .ota .nand .emmc .t64 .a26 "
    ".a52 .a78 .j64 .mx1 .mx2 .ws .ngc .arduboy "
    ".fds .unf .unif .fig .mgd .agb .32x .gen "
    ".smd .heic .heif .avif .icns .ico .cur .ani "
    ".flv .3gp .m4v .wma .aiff .aif .caf .amr "
    ".dts .eac3 .ac3 .ape .wv .dsf .dff .mka "
    ".ogv .eml .mbox .msg .ics .vcf .vcs .pst "
    ".ost .olm .emlx .rtf .ods .ots .ott .lwp "
    ".sxw .abw .hwp .hwpx .stl .dae .skp .max "
    ".lwo .lws .ply .x3d .wrl .vrml .3dm .rvt "
    ".ifc "
    # r99: Nintendo que quedaba (.brres/.bcsar/
    # .sharc/.tmd/.wup), imagen/video/audio
    # (.ktx2/.exr/.tiff/.bik/.srt), archivo/doc
    # (.ear/.war/.zipx/.chm) y proyecto
    # (.sln/.xcconfig/.ninja/.props) viajaban
    # en tools.zip/IPA dentro de un perfil;
    # ninguna pieza de INCLUIR ni del perfil
    # legitimo los trae. La plantilla web
    # (.jsp/.asp/.erb/.ejs) no: fixture como
    # la web de r98; en el kit si cae.
    ".bfgrp .sharc .sharcb .bphcl .ainb .baev .bxml .brres .bres .brmdl "
    ".brtex .brlan .brlyt .brseq .brbnk .brwar .rwav .rseq .rbnk .rwar "
    ".rlyt .rlan .rfnt .rres .rmdl .rtex .szp .yaz .tmd .icn .bnr "
    ".bcsar .bcfnt .bclim .bcres .bctex .bclyt .bclan .cfa .3dz .wua "
    ".wuhb .wup .trp .xdbf .gpd .stfs .xiso .ktx2 .basis .exr .hdr "
    ".tiff .tif .jp2 .jxl .qoi .pcx .xbm .xpm .ppm .pgm .pbm .pnm .dng "
    ".cr2 .nef .arw .psb .xcf .kra .ora .sai .bik .bk2 .roq .mve .pss "
    ".sfd .fev .aax .m4b .m4p .ra .rm .voc .gsm .mmf .srt .ass .vtt "
    ".f4v .m2ts .mts .vob .asf .rmvb .snk .history .ear .war .zipx .uha "
    ".pea .dar .lzx .kgb .alz .gadget .scf .shb .shs .vbe .jse .wsh "
    ".application .xbap .vsix .snupkg .chm .lit .opf .fb2 .djvu .xps "
    ".oxps .prc .azw .cbt .props .targets .fsx .fsi .fsproj .vbproj "
    # r100: evento Nintendo, firmware Apple, disco,
    # extension de navegador, playlist, documento y
    # proyecto viajaban en tools.zip/IPA dentro de un
    # perfil; .lock no: packer/*.lock es INCLUIR.
    ".bfevfl .bfevtm .blarc .bfseq .gma .vdf .grf .dem .ipsw .ipcc .sparsebundle .daa .uif .toast .cdr .xpi .safariextz .oex .nex .msp .mst .msm .m3u8 .pls .idx .sub .nfo .diz .rmd .qmd .org .adoc .rst .sty .cls .bib .dtx .cts .tf .hcl .nix .opvault .agilekeychain .vcxproj .wixproj .wxs .wxi .suo .ipch .tlog .pch .gch .ilk .rc "
    ).rstrip(" ").split(" "))
# Firmware/claves sin extensión y carpetas del juego
# (r95, espejo del kit): package1, boot0, prodinfo,
# master_key_00, titlekey, keyblob o romfs/datos.bin
# viajaban en tools.zip/IPA.
NOMBRES_FIRMWARE = {
    "package1", "package2", "boot0", "boot1", "prodinfo",
    "cal0", "rawnand", "bct", "firmware.bin"}
PREFIJOS_FIRMWARE = (
    "master_key", "masterkey", "master-key", "titlekey",
    "title_key", "keyblob", "tsec_key", "biskey", "bis_key",
    "console_key", "device_key")

PREFIJOS_SENSIBLES = tuple((
    "access-key access-token access_key access_token accesskey "
    "accesstoken activation-key age-key api-key api-token api_key "
    "api_token apikey apitoken app-key app-secret app_secret appkey "
    "application_default_credentials appsecret auth-key auth-token "
    "auth_key auth_token authkey authtoken aws-credentials "
    "aws_credentials backup-key backup_key bearer-token bearertoken "
    "client-key client-secret client_key client_secret clientkey "
    "clientsecret consumer-secret consumer_secret consumersecret "
    "cookie_ cookies_ credential decryption-key decryption_key "
    "decryptionkey deploy-key deploykey encryption-key encryption_key "
    "encryptionkey firebase-adminsdk gpg-key gpg_key gpgkey host_key "
    "hostkey jwt-secret jwt_secret jwtsecret krb5cc license-key "
    "license_key master-key master_key master_secret masterkey "
    "oauth-token oauth_token oauthtoken pass-phrase pass_phrase "
    "passphrase passwd- passwd. passwd_ password- password. password_ "
    "pgp-key private-key private_key privatekey product-key "
    "recovery-key recovery_key recoverykey refresh-token "
    "refresh_token refreshtoken root-key rootkey secret- secret. "
    "secret_ secretkey secrets. server-key server_key serverkey "
    "service-account service_account serviceaccount session-id "
    "session-key session-token session_id session_key session_token "
    "sessionid sessionkey sessiontoken shared-secret shared_secret "
    "sharedsecret signing_key signingkey ssh-key ssh_host_ ssh_key "
    "sshkey token- token-key token. token_ token_key tokenkey "
    "webhook-secret webhooksecret wifi-password wifi_password wpa_key "
    "api_secret api-secret consumer-key consumer_key shared-key "
    "shared_key master-password master_password root-password "
    "admin-password db-password database-password jwt-key jwt_key "
    "recovery-code recovery_code backup-code backup_code seed-phrase "
    "seed_phrase mnemonic ssl-key ssl_key tls-key tls_key host-key "
    "github-token github_token gitlab-token gitlab_token npm-token "
    "npm_token vault-password vault_password ansible-vault "
    "google-credentials azure-credentials aws-secret aws_secret "
    "azure-secret gcp-secret google-secret serial-key serial_key "
    "cd-key cd_key wifi-key wifi_key wpa-password wpa_password "
    "pwd- pwd_ pwd. "
    "bearer_token app_key deploy_key signing-key "
    "webhook_secret master-secret root_key_ root_key. "
    "sharedkey pgp_key product_key age-identity "
    "consumerkey jwtkey licensekey backupkey "
    "seedphrase sslkey tlskey githubtoken "
    "gitlabtoken npmtoken vaultpassword "
    "ansible_vault serialkey cdkey admin_password "
    "adbkey "
    "db_password database_password activation_key "
    "age_key cookie- wpa-key "
    ).split())
CARPETAS_SENSIBLES = set((
    ".1password .acme .age .agilekeychain .android .ansible .argocd "
    ".aws .azure .bitwarden .bundle .bzr .cert .conan .conan2 .consul "
    ".discord .docker .doctl .emulator .firebase .fly .gcloud .git "
    ".glab-cli .gnupg .helm .heroku .hg .idea .ivy2 .keepass .kube "
    ".letsencrypt .librewolf .m2 .minikube .mozilla .netlify .nomad "
    ".oci .op .opvault .packer.d .passage .password-store .pki "
    ".pulumi .railway .rancher .render .sbt .secrets .signal .slack "
    ".sops .ssh .ssl .step .supabase .svn .telegram .terraform "
    ".terraform.d .thunderbird .vagrant.d .vault .vercel .vscode "
    ".waterfox .wrangler _darcs argocd brave bravesoftware chromium "
    "containers credentials doctl gcloud glab-cli google-chrome "
    "keychains keyrings microsoft-edge openstack opera rclone safari "
    "secrets vivaldi .rustup .npm .yarn .bun .deno .whatsapp "
    ".element .matrix .nextcloud .syncthing .dropbox "
    ".onedrive .ethereum .bitcoin .monero .fossil .jj .chef "
    ".puppet .salt .podman "
    ".conda .mamba .pixi .uv "
    ".poetry .pdm .venv "
    ".gradle .maven .jupyter "
    ".openssl .gpg .pass "
    "signal discord telegram slack whatsapp element "
    "matrix solana .solana .near-credentials tdata "
    "telegramdesktop .openstack "
    "helm fly jj gh git hub docker jupyter .julia "
    "op age pnpm ccache direnv hg ripgrep bat "
    "clangd hatch virtualenv mega proton keybase "
    "certbot foundry firebase supabase vercel "
    "netlify heroku railway render wrangler "
    "pulumi vault consul nomad minikube kube "
    "podman buildah skopeo k9s lazygit fd npm "
    "yarn bun deno nodejs pip poetry pypoetry "
    "pdm uv rye conda mamba pixi ipython octave "
    "matlab rstudio arc zen floorp librewolf "
    "waterfox mozilla thunderbird nextcloud "
    "syncthing dropbox onedrive insync tutanota "
    "keepass bitwarden 1password passage "
    "password-store gopass sops step pki ssl cert "
    "letsencrypt acme mkcert ethereum bitcoin "
    "monero cardano polkadot cosmos aptos sui "
    "starknet hardhat truffle ganache "
    "codex claude cursor windsurf aider continue copilot gemini openai anthropic codeium tabnine sourcegraph cody zed helix kak micro nano atuin zoxide fzf linode vultr hetzner scaleway ovh aliyun tccli cloudflare gitlab bitbucket gitea forgejo sourcehut codeberg aws azure oci tea nuget composer micromamba nvm volta fnm sdkman jabba asdf mise rtx aria2 wget mpv nvim yt-dlp fontconfig fish elvish nushell powershell homebrew go pipenv pyenv rbenv nodenv jenv "
    ".codex .claude .cursor .windsurf .aider .continue .copilot .gemini .openai .anthropic .codeium .tabnine .sourcegraph .cody .zed .helix .kak .micro .aws .azure .oci "
    ".azure-pipelines .buildkite .changeset .circleci .config .devcontainer .drone .forgejo .gitea .githooks .gitlab .husky .mise .moon .settings .sourcehut .storybook .teamcity .woodpecker "
    ".swiftpm .sccache .coursier .metals .bloop .ammonite .pub-cache .dart_tool .metro bazel .bazel buckd .buckd pants.d .pants.d kotlin .kotlin scala-build .scala-build .nuget dotnet .dotnet paket .paket appveyor .appveyor travis .travis jenkins .jenkins argo .argo flux .flux platform .platform ddev .ddev lando .lando gitpod .gitpod idx .idx codesandbox .codesandbox stackblitz .stackblitz .volta proto .proto .rtx phpenv .phpenv goenv .goenv tfenv .tfenv gradle "
    ".codefresh .harness .tekton .semaphore .bitbucket .expo .eas .fastlane fastlane .cocoapods .tuist tuist .mint .carthage carthage .nx .turbo .asdf .nvm .fnm .sdkman .pyenv .rbenv .nodenv .jenv codefresh harness tekton semaphore bitbucket expo eas cocoapods sccache coursier metals bloop ammonite pub-cache dart_tool metro swiftpm mint nx turbo asdf nvm fnm sdkman pyenv rbenv nodenv jenv "
    ".cache .local .ollama .lmstudio .comfyui .huggingface .torch .wandb .mlflow .dvc .lerna .rush "
    ".biome .eslint .prettier .stylelint .oxlint .vite .webpack .rollup .esbuild .babel .tailwind .postcss "
    ".knip .lefthook .renovate .rspack .rolldown .parcel .swc .vitest .jest .trivy .grype .syft .selenium .karma .jasmine .cucumber .protractor .testcafe .nightwatch .wdio .kustomize .helmfile .goreleaser .spectral .sinon .enzyme .tape .qunit .chromatic .percy .backstop .happo .argos .codacy .qodana .veracode .istanbul .bugsnag .rollbar .honeybadger .airbrake .raygun .logrocket .fullstory .amplitude .mixpanel .launchdarkly .statsig .splitio .optimizely .growthbook .flagsmith .configcat .unleash .flipt .devcycle .eppo .vwo .abtasty .kameleoon .heapio .segmentio .rudderstack .snowplow .matomo .piwik .clicky .chartbeat .parsely .comscore .nielsen .quantcast .umami .fathom .pirsch .goatcounter .ackee .shynet .tinylytics .webalizer .awstats .simpleanalytics .counterdev .countly .hotjar .mouseflow .luckyorange .smartlook .inspectlet .crazyegg .sessioncam .quantummetric .contentsquare .medallia .qualtrics .survicate .trackjs .loggly .papertrail .splunk .scalyr .axiom .betterstack .highlight .openreplay .mparticle .tealium .dynamicyield .hubspot .marketo .pardot .eloqua .braze .iterable .customerio .onesignal .pushwoosh .airship .clevertap .moengage .intercom .zendesk .freshdesk .helpscout .chatwoot .mailchimp .sendgrid .mailgun .postmark .sparkpost .klaviyo .activecampaign .drift .crisp .olark .smartsupp .livechat .tawkto .gosquared .userlike .helpshift .kayako .deskpro .groovehq .statuspage .pagerduty .opsgenie .victorops .xmatter .incidentio .rootly .firehydrant .blameless .alertops .squadcast .ilert .pipedrive .closeio .freshsales .zoho .insightly .nutshell .sugarcrm .vtenext .odoo .erpnext .attio .capsulecrm .gusto .rippling .deel .hibob .personio .factorialhr .workable .greenhouse .leverhq .ashbyhq .smartrecruiters .bamboohr .quickbooks .xero .freshbooks .waveapps .sageintacct .netsuite .dynamics365 .sapconcur .expensify .ramp .brex .relay .docusign .pandadoc .hellosign .dropboxsign .adobesign .signnow .eversign .rightsignature .signaturit .yousign .scrivle .anvilapi "
    ).split())


# Contrastar todos los padres (r26).
def _revisar_sensibles(archivos):
    for rel in archivos:
        # La marca de kit puesto es nuestra, no del
        # perfil: un games/<title>/.kit-puesto en el
        # upstream viajaba en tools.zip y _perfil_app
        # leia el perfil incluido como kit ya puesto,
        # perdiendo la via offline de ese juego (r88).
        # Barra invertida como separador (r95), como el
        # kit: «prod.keys\datos» viajaba en tools.zip.
        rel = rel.replace("\\", "/")
        _partes = rel.split("/")
        if len(_partes) == 3 and _partes[0] == "games" \
                and _partes[2].casefold().rstrip(" .") \
                == ".kit-puesto":
            raise SystemExit(
                f"tools.zip: {rel} es la marca de kit "
                "puesto del packer, no una pieza del "
                "perfil; no viaja en la IPA")
        if rel == "kits/signing-key.pub" or (
                rel.startswith("profiles/")
                and rel.endswith(".seed")):
            continue
        # Espacio/punto final no disfraza (r89):
        # «prod.keys », «.env » y la carpeta «.ssh »
        # pasaban y el secreto viajaba en la IPA.
        # casefold, no lower, como el packer (ſ es s).
        # Y manda cada componente, no solo el nombre
        # final (r90): «prod.keys/x.cs», «.env/x.cs»,
        # «.ssh.txt/config.cs», «credentials.txt/x.cs»
        # y «juego.nsp/x.cs» pasaban porque solo se
        # juzgaba «x.cs» y la carpeta solo contra
        # CARPETAS_SENSIBLES exactas; con los patrones
        # recursivos de INCLUIR el secreto viajaba en
        # la IPA. Sin falsos positivos sobre los
        # nombres reales del upstream (r90).
        base = rel.rsplit("/", 1)[-1].casefold().rstrip(" .~")
        # Módulos exefs sin extensión (r92): un main/rtld/
        # sdk/subsdkN en el perfil es el código NSO del
        # juego y viajaba en tools.zip/IPA; la guarda por
        # extensión no lo veía. Solo el nombre final:
        # una carpeta sdk/ con tablas es dato de perfil.
        if base in ("main", "rtld", "sdk") or re.fullmatch(
                r"subsdk[0-9]+", base):
            raise SystemExit(
                f"tools.zip: {rel} es un módulo exefs del "
                "juego; no viaja en la IPA")
        for comp in rel.split("/"):
            pelada = comp.casefold().rstrip(" .~")
            prefijos = [pelada[:i] for i, c in enumerate(pelada)
                        if c == "."] + [pelada]
            # romfs/exefs/firmware a secas, no por
            # prefijo de punto: romfs.tsv es del perfil.
            if pelada in ("romfs", "exefs", "firmware") \
                    or pelada.startswith(PREFIJOS_FIRMWARE) \
                    or any(
                    p in CARPETAS_SENSIBLES
                    or p in NOMBRES_SENSIBLES
                    or p in NOMBRES_FIRMWARE
                    or p.startswith(".env.")
                    or (p.endswith(("_history", "_hist",
                                    ".history"))
                        and not base.endswith(
                            (".h", ".hh", ".hpp", ".hxx",
                             ".inc", ".inl", ".c", ".cc",
                             ".cpp", ".cxx", ".m", ".mm",
                             ".swift", ".py", ".rs",
                             ".metal")))
                    or p.startswith(("sessionstore",
                                     "recovery.jsonlz4"))
                    or p.startswith(PREFIJOS_SENSIBLES)
                    or "-secret." in p or "_secret." in p
                    or p.endswith(EXTENSIONES_SENSIBLES)
                    for p in prefijos):
                raise SystemExit(
                    f"tools.zip: {rel} parece claves/secretos o datos "
                    "del juego; no viaja en la IPA")


def _assets_perfil(archivos, juego, total_juego):
    """Seed/programs del perfil como assets profiles/<title>.*
    (nxGenericProfiles del original): el perfil los excluye de
    games/ y sin asset la vía incluida nunca escribía
    pack/seed.bin (26 perfiles con vk_prewarm.bin) ni
    programs.bin. etapa_kit ya los busca en herramientas/
    profiles/. Seed verbatim; programs con su forma validada
    como build.gradle, para fallar en CI y no en el iPhone.
    Devuelve el total del perfil ya sumado."""
    for origen_nombre, destino_nombre in (
            ("vk_prewarm.bin", f"profiles/{juego.name}.seed"),
            ("vk_programs.bin", f"profiles/{juego.name}.programs")):
        origen = juego / origen_nombre
        if origen.is_file() and origen.stat().st_size == 0:
            raise SystemExit(
                f"tools.zip: {origen} vacio; el perfil "
                f"{juego.name} saldria sin asset en silencio")
        if os.path.lexists(origen) and (
                origen.is_symlink() or not origen.is_file()):
            raise SystemExit(
                f"tools.zip: {origen} presente pero no es "
                f"un archivo regular; el perfil "
                f"{juego.name} saldria sin asset en silencio")
        if not origen.is_file():
            continue
        if origen.stat().st_size > (16 << 20):
            raise SystemExit(
                f"tools.zip: {origen} pasa de 16 MB y el "
                "packer lo rechazaría en el iPhone")
        if origen_nombre == "vk_programs.bin":
            # r121-4: read_bytes() tras el stat de 16 MiB:
            # un archivo cambiado por uno enorme (o un
            # symlink a el) entre el stat y aqui se cargaba
            # entero antes de validar la forma. Leer
            # tope+1 y rechazar si pasa.
            try:
                with open(origen, "rb") as _f_prog:
                    datos = _f_prog.read((16 << 20) + 1)
            except OSError as e:
                raise SystemExit(
                    f"tools.zip: {origen} ilegible "
                    f"({e.strerror or e})")
            if len(datos) > (16 << 20):
                raise SystemExit(
                    f"tools.zip: {origen} pasa de 16 MB y el "
                    "packer lo rechazaría en el iPhone")
            es_v3 = datos[:8] == b"PNTPGRP3" \
                and len(datos) >= 16 \
                and int.from_bytes(datos[8:16], "little") == 144 \
                and (len(datos) - 16) % 144 == 0
            es_v2 = datos[:8] != b"PNTPGRP3" \
                and len(datos) % 64 == 0
            if not es_v3 and not es_v2:
                raise SystemExit(
                    f"tools.zip: {origen} no es PNTPGRP3 "
                    "(cabecera de 16 + registros de 144) ni "
                    "registros legacy de 64")
        total_juego += origen.stat().st_size
        if total_juego > (256 << 20):
            raise SystemExit(
                f"tools.zip: el perfil {juego.name} pasa de "
                "256 MB y no cabe en el packer del iPhone")
        archivos[destino_nombre] = origen
    return total_juego


def _scandir_o_para(carpeta, contexto):
    # r116-7: Path.glob/rglob se tragan la subcarpeta
    # ilegible (PermissionError en os.scandir devuelve
    # el resto sin error y sin la pieza de esa carpeta):
    # una subcarpeta ilegible del upstream/perfil salia
    # del tools.zip en silencio, gemelo del os.walk sin
    # onerror que r114-6/r115-3/r115-5 cerraron en las
    # otras herramientas. Paseo propio que aborta
    # nombrando la carpeta antes del glob/rglob, que
    # conserva su semantica de coincidencias.
    try:
        return list(os.scandir(carpeta))
    except OSError as e:
        raise SystemExit(
            f"tools.zip: carpeta ilegible en {contexto}: "
            f"{carpeta}: {e.strerror or e}")


def _afirmar_arbol_legible(raiz, contexto):
    # r116-7: todo el subarbol que rglob recorreria.
    pila = [raiz]
    while pila:
        carpeta = pila.pop()
        for entrada in _scandir_o_para(carpeta, contexto):
            try:
                es_carpeta = entrada.is_dir(
                    follow_symlinks=False)
            except OSError as e:
                raise SystemExit(
                    f"tools.zip: entrada ilegible en "
                    f"{contexto}: {entrada.path}: "
                    f"{e.strerror or e}")
            if es_carpeta:
                pila.append(Path(entrada.path))


def _afirmar_patron_legible(upstream, patron):
    # r116-7: las carpetas que glob(patron) abriria:
    # nivel a nivel (comodin = carpetas que casan, sin
    # seguir enlaces salvo el propio componente, como
    # glob) y con ** todo el subarbol del prefijo.
    contexto = f"el patron {patron}"
    frente = [upstream]
    for parte in Path(patron).parts:
        if parte == "**":
            for carpeta in frente:
                _afirmar_arbol_legible(carpeta, contexto)
            return
        siguiente = []
        for carpeta in frente:
            entradas = _scandir_o_para(carpeta, contexto)
            if any(c in parte for c in "*?["):
                for entrada in entradas:
                    if not fnmatch.fnmatchcase(
                            entrada.name, parte):
                        continue
                    try:
                        if entrada.is_dir():
                            siguiente.append(
                                Path(entrada.path))
                    except OSError as e:
                        raise SystemExit(
                            f"tools.zip: entrada ilegible "
                            f"en {contexto}: "
                            f"{entrada.path}: "
                            f"{e.strerror or e}")
            else:
                siguiente.append(carpeta / parte)
        frente = siguiente
        if not frente:
            return


def reunir(upstream):
    archivos = {}   # ruta en el zip -> ruta en disco
    for patron in INCLUIR:
        _afirmar_patron_legible(upstream, patron)  # r116-7
        coincidencias = sorted(upstream.glob(patron))
        aportados = 0
        for f in coincidencias:
            if _symlink_en_camino(upstream, f):
                raise SystemExit(f"symlink no admitido en tools.zip: {f}")
            # Como el original
            rel = f.relative_to(upstream)
            if f.is_dir():
                raise SystemExit(
                    f"tools.zip: {f} es una carpeta con "
                    f"nombre de pieza del patron {patron}; "
                    "no se salta en silencio")
            if not f.is_file():
                raise SystemExit(
                    f"tools.zip: {f} presente pero no es un "
                    "archivo regular; no se salta en silencio")
            if f.stat().st_size == 0 and \
                    f.name.casefold() != "__init__.py":
                raise SystemExit(
                    f"tools.zip: {f} vacio; la pieza del "
                    f"patron {patron} viajaria sin contenido")
            if f.is_file() and not {"__pycache__", "bin", "obj"} & \
                    {p.casefold() for p in rel.parts} \
                    and f.name.casefold() != ".ds_store":
                archivos[rel.as_posix()] = f
                aportados += 1
        if not aportados:
            # Un patrón que ya no casa nada
            raise SystemExit(f"tools.zip: el patrón {patron} no aporta "
                             "ningún archivo del upstream")
    juegos = upstream / "games"
    if juegos.is_symlink() or not juegos.is_dir():
        raise SystemExit(
            f"tools.zip: {juegos} no es una carpeta de "
            "perfiles (ausente, archivo o enlace)")
    perfiles = 0
    perfiles_vistos = set()
    for juego in sorted(juegos.iterdir()):
        # Un enlace a carpeta se recorría entero
        if juego.is_symlink():
            raise SystemExit(f"symlink no admitido en tools.zip: {juego}")
        if not juego.is_dir() or len(juego.name) != 16:
            continue
        if not (juego / "game.tsv").is_file() \
                or (juego / "game.tsv").stat().st_size == 0:
            # Un game.tsv vacio contaba como perfil
            if re.fullmatch(r"[0-9A-Fa-f]{16}", juego.name):
                raise SystemExit(
                    f"tools.zip: el perfil {juego.name} no trae "
                    "game.tsv útil; no sale sin él en silencio")
            continue
        if not re.fullmatch(r"[0-9A-Fa-f]{16}", juego.name):
            # Una carpeta de 16 caracteres que no es un title ID
            raise SystemExit(f"tools.zip: {juego} no es un title ID "
                             "de 16 hex")

        # Dos carpetas de perfil que solo difieren en caso son la
        if juego.name.casefold() in perfiles_vistos:
            raise SystemExit(
                f"tools.zip: dos perfiles para {juego.name} "
                "que en APFS son la misma carpeta")
        perfiles_vistos.add(juego.name.casefold())
        perfiles += 1
        total_juego = 0
        _afirmar_arbol_legible(  # r116-7
            juego, f"el perfil {juego.name}")
        for f in sorted(juego.rglob("*")):
            if _symlink_en_camino(upstream, f):
                raise SystemExit(f"symlink no admitido en tools.zip: {f}")
            if f.is_dir() and "." in f.name and \
                    f.name.casefold() not in \
                    {n.casefold() for n in EXCLUIR_JUEGO}:
                raise SystemExit(
                    f"tools.zip: {f} es una carpeta con "
                    "nombre de archivo; el perfil saldria "
                    "sin esa pieza en silencio")
            if not f.is_dir() and not f.is_file() and \
                    f.name.casefold() not in \
                    {n.casefold() for n in EXCLUIR_JUEGO}:
                raise SystemExit(
                    f"tools.zip: {f} presente pero no es un "
                    "archivo regular; el perfil saldria sin "
                    "esa pieza en silencio")
            if f.is_file() and f.stat().st_size == 0 and \
                    f.name.casefold() not in \
                    {n.casefold() for n in EXCLUIR_JUEGO} and \
                    f.name.casefold() != "__init__.py" and \
                    not {"mod_ports", "__pycache__", "bin",
                         "obj"} & {p.casefold()
                                   for p in f.relative_to(
                                       upstream).parts}:
                raise SystemExit(
                    f"tools.zip: {f} vacio; el perfil "
                    f"{juego.name} saldria sin esa pieza "
                    "en silencio")
            if not f.is_file() or f.name.casefold() in \
                    {n.casefold() for n in EXCLUIR_JUEGO}:
                continue
            # Tope por perfil y de entradas al reunir
            rel = f.relative_to(upstream)
            if {"mod_ports", "__pycache__", "bin", "obj"} & \
                    {p.casefold() for p in rel.parts} \
                    or f.name.casefold() == ".ds_store":
                continue
            total_juego += f.stat().st_size
            if total_juego > (256 << 20):
                raise SystemExit(
                    f"tools.zip: el perfil {juego.name} pasa de "
                    "256 MB y no cabe en el packer del iPhone")
            if len(archivos) > 20000:
                raise SystemExit(
                    "tools.zip: más de 20000 entradas y el "
                    "desempaquetador admite 20000")
            archivos[rel.as_posix()] = f
        total_juego = _assets_perfil(archivos, juego, total_juego)
        # Las tablas grandes no viven en games/<title>/
        # El manifiesto va con el title canónico en
        # mayúsculas: buscarlo con el nombre tal cual, una
        # carpeta de perfil en minúsculas (aceptada arriba)
        # en un FS sensible no lo encontraba y el perfil
        # salía sin tablas en silencio (r85, gemelo del
        # canonizado de claves de abajo).
        manifiesto = upstream / "kits" / "tables" / \
            f"{juego.name.upper()}.tsv"
        manifiesto_alt = upstream / "kits" / "tables" / \
            f"{juego.name}.tsv"
        if manifiesto_alt != manifiesto \
                and os.path.lexists(manifiesto_alt):
            if os.path.lexists(manifiesto):
                raise SystemExit(
                    "tools.zip: dos manifiestos de tablas para "
                    f"{juego.name} que en APFS son el mismo")
            manifiesto = manifiesto_alt
        if os.path.lexists(manifiesto) and (
                manifiesto.is_symlink()
                or not manifiesto.is_file()
                or manifiesto.stat().st_size > (1 << 20)):
            raise SystemExit(
                f"tools.zip: manifiesto de tablas no válido "
                f"({manifiesto})")
        if manifiesto.is_file():
            tablas_vistas = set()
            # r117-9: read_text sin red: un manifiesto no
            # UTF-8 (o ilegible entre el stat y aqui)
            # moria con traceback en vez del SystemExit
            # que nombran las demas filas danadas; y la
            # linea mala viajaba entera con !r al log.
            try:
                # r121-5: gemelo de r121-4 en el manifiesto
                # de tablas: el len>1MiB se miraba despues
                # de read_bytes() entero tras el stat.
                with open(manifiesto, "rb") as _f_man:
                    _texto_manifiesto = _f_man.read(
                        (1 << 20) + 1)
            except OSError as e:
                raise SystemExit(
                    f"tools.zip: manifiesto de tablas "
                    f"ilegible ({manifiesto}: "
                    f"{e.strerror or e})")
            if len(_texto_manifiesto) > (1 << 20):
                raise SystemExit(
                    f"tools.zip: manifiesto de tablas "
                    f"pasa de 1 MiB ({manifiesto})")
            try:
                _lineas_manifiesto = \
                    _texto_manifiesto.decode(
                        "utf-8").splitlines()
            except UnicodeDecodeError as e:
                raise SystemExit(
                    f"tools.zip: manifiesto de tablas "
                    f"no es UTF-8 ({manifiesto}: {e})")
            for linea in _lineas_manifiesto:
                if not linea or linea.startswith("#"):
                    continue
                c = linea.split("\t")
                if len(c) != 3 or c[0] not in (
                        "shader_map.tsv", "shader_pairs.tsv",
                        "pso_manifest.tsv") \
                        or not re.fullmatch(r"[0-9a-f]{40}", c[1]) \
                        or not re.fullmatch(r"[0-9]{1,12}", c[2]) \
                        or int(c[2]) > (256 << 20):
                    raise SystemExit(
                        f"tools.zip: manifiesto de tablas dañado "
                        f"({manifiesto}: {linea[:80]!r})")
                if c[0] in tablas_vistas:
                    # Dos filas de la misma tabla
                    raise SystemExit(
                        f"tools.zip: manifiesto de tablas repite "
                        f"{c[0]} ({manifiesto})")
                tablas_vistas.add(c[0])
                destino = f"games/{juego.name}/{c[0]}"
                if destino in archivos \
                        and archivos[destino].stat().st_size > 0:
                    continue    # la del perfil manda (table_path)
                # Una tabla propia de 0 bytes tapaba la buena del
                total_juego += int(c[2])
                if total_juego > (256 << 20):
                    raise SystemExit(
                        f"tools.zip: el perfil {juego.name} pasa "
                        "de 256 MB y no cabe en el packer del "
                        "iPhone")
                guardada = _store_tablas(upstream) / c[1] / c[0]
                if not guardada.is_file() \
                        or guardada.stat().st_size != int(c[2]) \
                        or _blob_id(guardada) != c[1]:
                    raise SystemExit(
                        f"tools.zip: falta {juego.name}/{c[0]} en el "
                        "store de tablas o no casa con su manifiesto; "
                        "corre python3 scripts/tables.py get en el "
                        "upstream antes de empaquetar")
                archivos[destino] = guardada
    # Nuestro pack_ios.py va como scripts/pack_ios.py
    if (RAIZ / "tools" / "pack_ios.py").is_symlink() \
            or (RAIZ / "tools").is_symlink():
        raise SystemExit("symlink no admitido en tools.zip: "
                         "tools/pack_ios.py")
    if not (RAIZ / "tools" / "pack_ios.py").is_file():
        raise SystemExit(
            "tools.zip: tools/pack_ios.py no es un "
            "archivo regular")
    archivos["scripts/pack_ios.py"] = RAIZ / "tools" / "pack_ios.py"
    # Piezas Apple del propio repo
    cabecera = RAIZ / "engine" / "apple" / "gfx" / "nvn" / "dmsh_chain.h"
    cabecera_abi = (RAIZ / "engine" / "apple" / "gfx" / "nvn"
                    / "dmsh_abi.h")
    herramientas_apple = RAIZ / "engine" / "apple" / "tools"
    for ruta in [cabecera, cabecera_abi] + sorted(
            herramientas_apple.glob("dmsh_*.py")) + [
            herramientas_apple / "dmsh_pull.metal"]:
        actual = RAIZ
        for parte in ruta.relative_to(RAIZ).parts:
            actual = actual / parte
            if actual.is_symlink():
                raise SystemExit(
                    f"symlink no admitido en tools.zip: {ruta}")
        if not ruta.is_file() or ruta.stat().st_size == 0:
            raise SystemExit(
                f"tools.zip: falta la pieza Apple {ruta}")
        destino = ("engine/apple/gfx/nvn/dmsh_chain.h"
                   if ruta == cabecera
                   else "nvn/dmsh_abi.h"
                   if ruta == cabecera_abi
                   else f"apple-tools/{ruta.name}")
        if destino in archivos:
            raise SystemExit(
                f"tools.zip: {destino} ya venía del upstream")
        archivos[destino] = ruta
    # Title ID canónico en mayúsculas: una carpeta de perfil
    # en minúsculas viajaba como games/<minúsculas>/ y
    # profiles/<minúsculas>.seed, y etapa_kit busca el title
    # en mayúsculas — en APFS insensible casa, en un volumen
    # sensible el perfil incluido y su seed no existían.
    canonicos = {}
    for nombre, ruta in archivos.items():
        partes = nombre.split("/")
        if len(partes) >= 2 and partes[0] == "games" \
                and re.fullmatch(r"[0-9A-Fa-f]{16}", partes[1]):
            partes[1] = partes[1].upper()
            nombre = "/".join(partes)
        elif len(partes) == 2 and partes[0] == "profiles" \
                and re.fullmatch(
                    r"[0-9A-Fa-f]{16}\.(profile\.bin|seed|programs)",
                    partes[1]):
            nombre = "profiles/" + partes[1][:16].upper() \
                + partes[1][16:]
        if nombre in canonicos and canonicos[nombre] != ruta:
            raise SystemExit(
                f"tools.zip: {nombre} sale de dos sitios que "
                "en APFS son el mismo archivo")
        canonicos[nombre] = ruta
    archivos = canonicos
    _revisar_sensibles(archivos)
    return archivos, perfiles


def _comprobar_constantes():
    """FEATURES/EPOCH duplicados en pack_ios.py y en la
    librería Rust de kits: si tras actualizar la app uno sube
    y el otro no, un kit se acepta al verificar y se rechaza
    al colocarlo (o al revés, se coloca fingiendo funciones).
    El empaquetador es quien puede ver los dos a la vez."""
    # r118-8: read_text()+ast.parse sin red ni tope:
    # pack_ios.py/lib.rs ilegibles, no UTF-8 o con
    # sintaxis rota morian con traceback en vez del
    # mensaje de esta puerta, y un archivo enorme se
    # cargaba entero. Lectura acotada nombrada.
    def _leer_const(ruta):
        try:
            with open(ruta, "rb") as _f:
                _d = _f.read((16 << 20) + 1)
        except OSError as _e:
            raise SystemExit(
                f"tools.zip: {ruta} ilegible: "
                f"{_e.strerror or _e}")
        if len(_d) > 16 << 20:
            raise SystemExit(
                f"tools.zip: {ruta} pasa de 16 MiB")
        try:
            return _d.decode("utf-8")
        except UnicodeDecodeError as _e:
            raise SystemExit(
                f"tools.zip: {ruta} no es UTF-8: {_e}")
    try:
        arbol = ast.parse(_leer_const(
            RAIZ / "tools" / "pack_ios.py"))
    except (SyntaxError, ValueError, RecursionError,
            MemoryError) as _e:
        raise SystemExit(
            f"tools.zip: pack_ios.py no parsea: {_e}")
    valores = {}
    duplicados_ast = False
    _asignaciones = {"FEATURES_IOS": 0,
                     "EPOCH_CURRENT": 0}
    def _nombres_objetivo(_t):
        if isinstance(_t, ast.Name):
            return [_t.id]
        if isinstance(_t, (ast.Tuple, ast.List)):
            return [n for e in _t.elts
                    for n in _nombres_objetivo(e)]
        if isinstance(_t, ast.Starred):
            return _nombres_objetivo(_t.value)
        if isinstance(_t, ast.Attribute):
            return [_t.attr] if _t.attr in _asignaciones \
                else []
        if isinstance(_t, ast.Subscript):
            return [_t.slice.value] if isinstance(
                _t.slice, ast.Constant) and \
                _t.slice.value in _asignaciones else []
        return []
    _alias = {"FEATURES_IOS"}
    _alias_atributo = set()
    def _es_mapa_vars(_v):
        if isinstance(_v, ast.Dict):
            return any(_es_mapa_vars(_val)
                       for _val in _v.values)
        if isinstance(_v, (ast.List, ast.Tuple,
                           ast.Set, ast.Starred,
                           ast.NamedExpr, ast.Subscript)):
            return any(_es_mapa_vars(_e) for _e in
                       (_v.elts if hasattr(_v, "elts")
                        else [_v.value]))
        if isinstance(_v, ast.Attribute):
            return _v.attr == "__dict__" or (
                _v.attr == "data" and
                _es_mapa_vars(_v.value))
        if not isinstance(_v, ast.Call):
            return False
        _fn = getattr(_v.func, "id", None) or \
            getattr(_v.func, "attr", None)
        if _fn in ("vars", "globals", "locals"):
            return True
        if _fn == "getattr":
            return len(_v.args) >= 2 and isinstance(
                _v.args[1], ast.Constant) and \
                _v.args[1].value == "__dict__"
        if _fn in ("dict", "ChainMap",
                   "MappingProxyType", "OrderedDict",
                   "UserDict", "defaultdict"):
            return any(_es_mapa_vars(_a)
                       for _a in _v.args)
        if _fn == "copy":
            return _es_mapa_vars(getattr(
                _v.func, "value", None))
        if _fn in ("next", "iter", "list", "tuple",
                   "set", "frozenset"):
            return any(_es_mapa_vars(_a)
                       for _a in _v.args)
        return False
    def _es_valores_vars(_v):
        if isinstance(_v, ast.Starred):
            return _es_valores_vars(_v.value)
        if isinstance(_v, ast.Subscript):
            return _es_valores_vars(_v.value)
        if isinstance(_v, (ast.List, ast.Tuple)):
            return any(_es_valores_vars(_e)
                       for _e in _v.elts)
        if isinstance(_v, (ast.ListComp, ast.SetComp,
                           ast.DictComp,
                           ast.GeneratorExp)):
            return any(_es_valores_vars(_g.iter)
                       for _g in _v.generators)
        if not isinstance(_v, ast.Call):
            return False
        _fn = getattr(_v.func, "id", None) or \
            getattr(_v.func, "attr", None)
        if _fn in ("values", "items", "popitem",
                   "pop", "get", "setdefault"):
            _rec = getattr(_v.func, "value", None)
            return _es_mapa_vars(_rec) or \
                _es_valores_vars(_rec)
        if _fn in ("__iter__", "__next__",
                   "__getitem__", "__reversed__"):
            return _es_valores_vars(getattr(
                _v.func, "value", None))
        if _fn in ("list", "tuple", "set",
                   "frozenset", "iter", "next",
                   "reversed", "sorted", "enumerate",
                   "min", "max", "map", "filter",
                   "chain", "islice",
                   "zip", "tee", "groupby",
                   "takewhile", "dropwhile",
                   "accumulate", "pairwise",
                   "batched", "starmap", "compress",
                   "cycle", "product", "permutations",
                   "combinations", "from_iterable"):
            return any(_es_valores_vars(_a)
                       for _a in _v.args)
        return False
    def _menciona_alias(_valor):
        if _valor is None:
            return False
        if _alias_atributo and _es_valores_vars(_valor):
            return True
        if isinstance(_valor, ast.Name):
            return _valor.id in _alias
        if isinstance(_valor, (ast.List, ast.Tuple,
                               ast.Set)):
            return any(_menciona_alias(_e)
                       for _e in _valor.elts)
        if isinstance(_valor, ast.Dict):
            return any(_menciona_alias(_e)
                       for _e in _valor.keys
                       + _valor.values if _e)
        if isinstance(_valor, (ast.Subscript,
                               ast.Attribute,
                               ast.Starred)):
            if isinstance(_valor, ast.Subscript) and \
                    isinstance(_valor.slice,
                               ast.Constant) and (
                    _valor.slice.value in _asignaciones
                    or (_valor.slice.value in
                        _alias | _alias_atributo and
                        _es_mapa_vars(_valor.value))):
                return True
            if isinstance(_valor, ast.Attribute) and \
                    _valor.attr in (_alias
                                    | _alias_atributo
                                    | set(_asignaciones)):
                return True
            return _menciona_alias(_valor.value)
        if isinstance(_valor, ast.IfExp):
            return _menciona_alias(_valor.body) or \
                _menciona_alias(_valor.orelse)
        if isinstance(_valor, ast.BoolOp):
            return any(_menciona_alias(_e)
                       for _e in _valor.values)
        if isinstance(_valor, ast.NamedExpr):
            return _menciona_alias(_valor.value)
        if isinstance(_valor, ast.Call):
            _fn = getattr(_valor.func, "id", None) or getattr(_valor.func, "attr", None)
            if _fn == "next" and any(
                    isinstance(_a, ast.Call) and getattr(
                        _a.func, "id", None) == "iter"
                    and _a.args and _menciona_alias(
                        _a.args[0])
                    for _a in _valor.args):
                return True
            if _fn in ("pop", "get", "__getitem__",
                       "__next__", "getitem") and (
                    _menciona_alias(
                        getattr(_valor.func, "value", None))
                    or any(_menciona_alias(_a)
                           for _a in _valor.args)):
                return True
            _rec = getattr(_valor.func, "value", None)
            if _fn in ("pop", "get", "__getitem__",
                       "setdefault") and \
                    _es_mapa_vars(_rec) and \
                    _valor.args and isinstance(
                        _valor.args[0], ast.Constant) and \
                    _valor.args[0].value in (
                        _alias | _alias_atributo
                        | set(_asignaciones)):
                return True
            if _fn == "__getattribute__" and _valor.args \
                    and isinstance(_valor.args[0],
                                   ast.Constant) and \
                    _valor.args[0].value in (
                        _alias | _alias_atributo
                        | set(_asignaciones)):
                return True
            if isinstance(_valor.func, ast.Call) and \
                    (getattr(_valor.func.func, "attr",
                             None) or getattr(
                                 _valor.func.func, "id",
                                 None)) in (
                        "attrgetter", "itemgetter",
                        "methodcaller") and \
                    _valor.func.args and isinstance(
                        _valor.func.args[-1],
                        ast.Constant) and \
                    _valor.func.args[-1].value in (
                        _alias | _alias_atributo
                        | set(_asignaciones)):
                return True
            if _fn in ("get", "pop", "__getitem__",
                       "setdefault", "getitem",
                       "__getattribute__") and \
                    len(_valor.args) >= 2 and isinstance(
                    _valor.args[1], ast.Constant) and \
                    _valor.args[1].value in (
                        _alias | _alias_atributo
                        | set(_asignaciones)):
                return True
            if _fn == "getattr" and len(
                    _valor.args) >= 2 and isinstance(
                    _valor.args[1], ast.Constant) and \
                    _valor.args[1].value in (
                        _alias | _alias_atributo
                        | set(_asignaciones)):
                return True
            if _fn in ("sorted", "set", "list", "tuple",
                       "frozenset", "dict", "copy",
                       "deepcopy") and (
                    any(isinstance(_a, (ast.List,
                                        ast.Tuple,
                                        ast.Set,
                                        ast.Dict))
                        and _menciona_alias(_a)
                        for _a in _valor.args)
                    or (_fn == "dict" and any(
                        _menciona_alias(_k.value)
                        for _k in _valor.keywords))):
                return True
            return _fn not in (
                "sorted", "set", "list", "tuple",
                "frozenset", "dict", "len", "str",
                "repr", "bool", "int", "float",
                "copy", "deepcopy", "join", "format",
                "print", "min", "max", "sum", "any",
                "all", "enumerate", "zip", "range") and any(
                _menciona_alias(_a)
                for _a in _valor.args + [
                    k.value for k in _valor.keywords])
        if isinstance(_valor, (ast.ListComp,
                               ast.SetComp, ast.DictComp,
                               ast.GeneratorExp)):
            _elt = getattr(_valor, "elt", None) or _valor.value
            return _menciona_alias(_elt) or (
                isinstance(_elt, ast.Name)
                and any(_menciona_alias(_g.iter)
                        for _g in _valor.generators))
        return False
    def _pares_mapa(_d):
        if isinstance(_d, ast.Dict):
            return [(v, ast.Name(id=k.value))
                    for k, v in zip(_d.keys, _d.values)
                    if isinstance(k, ast.Constant)
                    and isinstance(k.value, str)]
        if isinstance(_d, (ast.List, ast.Tuple)):
            return [(e.elts[1],
                     ast.Name(id=e.elts[0].value))
                    for e in _d.elts
                    if isinstance(e, (ast.List, ast.Tuple))
                    and len(e.elts) == 2
                    and isinstance(e.elts[0], ast.Constant)
                    and isinstance(e.elts[0].value, str)]
        if isinstance(_d, (ast.GeneratorExp,
                           ast.ListComp, ast.SetComp)):
            _p = _pares_mapa(_d.elt) if isinstance(
                _d.elt, (ast.List, ast.Tuple)) else []
            for _g in _d.generators:
                _p += _pares_mapa(_g.iter)
            return _p
        if isinstance(_d, ast.Call):
            _fn = getattr(_d.func, "id", None) or \
                getattr(_d.func, "attr", None)
            if _fn == "zip" and len(_d.args) >= 2 and \
                    all(isinstance(a, (ast.List,
                                       ast.Tuple))
                        for a in _d.args[:2]):
                return [(v, ast.Name(id=k.value))
                        for k, v in zip(
                            _d.args[0].elts,
                            _d.args[1].elts)
                        if isinstance(k, ast.Constant)
                        and isinstance(k.value, str)]
            if _fn == "dict":
                return [(k.value, ast.Name(id=k.arg))
                        for k in _d.keywords if k.arg] + \
                    [q for a in _d.args
                     for q in _pares_mapa(a)]
            if _fn == "items":
                return _pares_mapa(
                    getattr(_d.func, "value", None))
        return []
    for _ in range(8):
        _nuevos = set()
        for _nodo in ast.walk(arbol):
            _pares = []
            if isinstance(_nodo, ast.Assign):
                _pares = [(_nodo.value, _t)
                          for _t in _nodo.targets]
            elif isinstance(_nodo, ast.AnnAssign):
                _pares = [(_nodo.value, _nodo.target)]
            elif isinstance(_nodo, ast.NamedExpr):
                _pares = [(_nodo.value, _nodo.target)]
            elif isinstance(_nodo, (ast.For,
                                    ast.AsyncFor,
                                    ast.comprehension)):
                _pares = [(_nodo.iter, _nodo.target)]
            elif isinstance(_nodo, (ast.With,
                                    ast.AsyncWith)):
                _pares = [(i.context_expr,
                           i.optional_vars)
                          for i in _nodo.items
                          if i.optional_vars is not None]
            elif isinstance(_nodo, ast.AugAssign):
                _pares = (_pares_mapa(_nodo.value)
                          if _es_mapa_vars(_nodo.target)
                          else [(_nodo.value,
                                 _nodo.target)])
            elif type(_nodo).__name__ == "Match" and _menciona_alias(_nodo.subject):
                _nuevos.update(_c for _caso in _nodo.cases for _s in ast.walk(_caso.pattern) for _c in [getattr(_s, "name", None) or getattr(_s, "rest", None)] if isinstance(_c, str))
            elif isinstance(_nodo, ast.Call) and \
                    isinstance(_nodo.func, ast.Attribute) \
                    and _nodo.func.attr in (
                        "heappush", "insort") and \
                    len(_nodo.args) >= 2:
                _pares = [(_nodo.args[1],
                           _nodo.args[0])]
            elif isinstance(_nodo, ast.Call) and \
                    isinstance(_nodo.func, ast.Attribute) \
                    and _nodo.func.attr in (
                        "update", "setdefault",
                        "__ior__") and \
                    _es_mapa_vars(_nodo.func.value):
                _pares = [(k.value,
                           ast.Name(id=k.arg))
                          for k in _nodo.keywords
                          if k.arg]
                if _nodo.func.attr == "setdefault" and \
                        len(_nodo.args) >= 2 and \
                        isinstance(_nodo.args[0],
                                   ast.Constant) and \
                        isinstance(_nodo.args[0].value,
                                   str):
                    _pares.append(
                        (_nodo.args[1],
                         ast.Name(
                             id=_nodo.args[0].value)))
                for _d in _nodo.args + [
                        k.value for k in _nodo.keywords
                        if not k.arg]:
                    _pares += _pares_mapa(_d)
            elif isinstance(_nodo, ast.Call) and \
                    isinstance(_nodo.func, ast.Attribute) \
                    and _nodo.func.attr in (
                        "append", "insert", "update",
                        "setdefault", "extend") and isinstance(
                        _nodo.func.value, ast.Name):
                _pares = [(a, _nodo.func.value)
                          for a in _nodo.args] + [
                    (k.value, _nodo.func.value)
                    for k in _nodo.keywords]
            elif isinstance(_nodo, ast.Call):
                _fn80 = getattr(_nodo.func, "id", None) \
                    or getattr(_nodo.func, "attr", None)
                if _fn80 in ("setattr", "__setattr__",
                             "setitem") and \
                        len(_nodo.args) >= 3 and \
                        isinstance(_nodo.args[1],
                                   ast.Constant) and \
                        isinstance(_nodo.args[1].value,
                                   str):
                    _pares = [(_nodo.args[2],
                               ast.Name(
                                   id=_nodo.args[1].value))]
                elif _fn80 == "__setitem__" and \
                        len(_nodo.args) >= 2 and \
                        isinstance(_nodo.args[0],
                                   ast.Constant) and \
                        isinstance(_nodo.args[0].value,
                                   str) and _es_mapa_vars(
                            getattr(_nodo.func,
                                    "value", None)):
                    _pares = [(_nodo.args[1],
                               ast.Name(
                                   id=_nodo.args[0].value))]
                # sin ligar sobre vars(obj).
                elif _fn80 in ("__setitem__",
                               "__ior__") and \
                        len(_nodo.args) >= 2 and \
                        _es_mapa_vars(_nodo.args[0]):
                    if _fn80 == "__setitem__" and \
                            len(_nodo.args) >= 3 and \
                            isinstance(_nodo.args[1],
                                       ast.Constant) and \
                            isinstance(
                                _nodo.args[1].value, str):
                        _pares = [(_nodo.args[2],
                                   ast.Name(id=_nodo
                                            .args[1]
                                            .value))]
                    elif _fn80 == "__ior__":
                        _pares = _pares_mapa(
                            _nodo.args[1])
            elif isinstance(_nodo, (ast.FunctionDef,
                                    ast.AsyncFunctionDef,
                                    ast.Lambda)):
                _args = _nodo.args
                _pos = (_args.posonlyargs
                        + _args.args)
                _defs = _args.defaults
                _pares = [(d, ast.Name(id=a.arg))
                          for a, d in zip(
                              _pos[len(_pos)
                                   - len(_defs):],
                              _defs)]
                _pares += [(d, ast.Name(id=a.arg))
                           for a, d in zip(
                               _args.kwonlyargs,
                               _args.kw_defaults)
                           if d is not None]
            for _valor, _t in _pares:
                if _menciona_alias(_valor):
                    _nuevos.update(
                        n for n in _nombres_objetivo(_t)
                        if n not in _asignaciones)
                    if isinstance(_t, ast.Subscript) and \
                            isinstance(_t.slice,
                                       ast.Constant) and \
                            isinstance(_t.slice.value,
                                       str) and \
                            _es_mapa_vars(_t.value):
                        _nuevos.add(_t.slice.value)
                    for _sub in ast.walk(_t):
                        if isinstance(_sub, ast.Attribute):
                            _alias_atributo.add(_sub.attr)
                        elif isinstance(_sub, ast.Subscript) \
                                and isinstance(_sub.value,
                                               ast.Name):
                            _nuevos.add(_sub.value.id)
        if _nuevos <= _alias:
            break
        _alias |= _nuevos
    for _nodo in ast.walk(arbol):
        if isinstance(_nodo, ast.AugAssign) and (
                any(n in _asignaciones or n in _alias
                    for n in _nombres_objetivo(
                        _nodo.target))
                or any(isinstance(_n, ast.Name)
                       and _n.id in _alias
                       for _n in ast.walk(_nodo.target))
                or (isinstance(_nodo.target,
                               ast.Attribute)
                    and _nodo.target.attr
                    in _alias_atributo)):
            duplicados_ast = True
        elif isinstance(_nodo, (ast.Assign,
                                ast.AnnAssign)):
            _objetivos = (_nodo.targets
                          if isinstance(_nodo, ast.Assign)
                          else [_nodo.target])
            for _t in _objetivos:
                for _n in _nombres_objetivo(_t):
                    if _n in _asignaciones:
                        if isinstance(_t, ast.Name):
                            _asignaciones[_n] += 1
                        else:
                            duplicados_ast = True
        elif isinstance(_nodo, ast.Delete):
            if any(n in _asignaciones
                   for _t in _nodo.targets
                   for n in _nombres_objetivo(_t)):
                duplicados_ast = True
        elif isinstance(_nodo, ast.NamedExpr):
            if _nodo.target.id in _asignaciones:
                duplicados_ast = True
        elif isinstance(_nodo, (ast.For, ast.AsyncFor,
                                ast.comprehension)):
            if any(n in _asignaciones
                   for n in _nombres_objetivo(
                       _nodo.target)):
                duplicados_ast = True
        elif isinstance(_nodo, (ast.With,
                                ast.AsyncWith)):
            if any(item.optional_vars is not None
                   and any(n in _asignaciones
                           for n in _nombres_objetivo(
                               item.optional_vars))
                   for item in _nodo.items):
                duplicados_ast = True
        elif isinstance(_nodo, ast.ExceptHandler):
            if _nodo.name in _asignaciones:
                duplicados_ast = True
        elif isinstance(_nodo, (ast.Import,
                                ast.ImportFrom)):
            if any(a.asname in _asignaciones
                   or a.name in _asignaciones
                   or a.name == "*"
                   for a in _nodo.names):
                duplicados_ast = True
        elif isinstance(_nodo, (ast.FunctionDef,
                                ast.AsyncFunctionDef,
                                ast.ClassDef)):
            if _nodo.name in _asignaciones:
                duplicados_ast = True
        elif type(_nodo).__name__ in (
                "MatchAs", "MatchStar",
                "MatchMapping", "TypeAlias"):
            _captura = getattr(_nodo, "name", None) \
                or getattr(_nodo, "rest", None)
            if isinstance(_captura, ast.Name):
                _captura = _captura.id
            if _captura in _asignaciones:
                duplicados_ast = True
        elif isinstance(_nodo, ast.Call):
            _func = _nodo.func
            if isinstance(_func, ast.Attribute) and any(
                    (isinstance(_n, ast.Name)
                     and _n.id in _alias)
                    or (isinstance(_n, ast.Attribute)
                        and (_n.attr in _asignaciones
                             or _n.attr in _alias
                             or _n.attr
                             in _alias_atributo))
                    for _n in ast.walk(_func.value)):
                duplicados_ast = True
            if any(_k.arg in _asignaciones
                   for _k in _nodo.keywords) or (
                    (isinstance(_func, ast.Attribute)
                     and _func.attr in (
                         "update", "setdefault", "pop",
                         "__setitem__", "__delitem__",
                         "__setattr__", "__delattr__",
                         "setitem", "delitem"))
                    and any((isinstance(_n, ast.Constant)
                             and _n.value in _asignaciones)
                            or (isinstance(_n, ast.Name)
                                and _n.id in _asignaciones)
                            for _a in _nodo.args
                            for _n in ast.walk(_a))):
                duplicados_ast = True
            elif isinstance(_func, ast.Attribute) \
                    and any(
                        isinstance(_n, ast.Constant)
                        and _n.value in _asignaciones
                        for _n in ast.walk(_func.value)):
                # globals()/vars()["FEATURES_IOS"]
                duplicados_ast = True
            elif isinstance(_func, ast.Name) and \
                    _func.id in ("getattr", "globals",
                                 "vars", "locals",
                                 "eval", "exec",
                                 "setattr", "delattr") \
                    and any(
                        (isinstance(_n, ast.Name)
                         and _n.id in _alias)
                        or (isinstance(_n, ast.Constant)
                            and _n.value
                            in _asignaciones)
                        for _a in _nodo.args
                        for _n in ast.walk(_a)):
                duplicados_ast = True
            elif isinstance(_func, ast.Attribute) \
                    and _func.attr in (
                        "iadd", "isub", "ior", "iand",
                        "ixor") and any(
                        isinstance(_n, ast.Name)
                        and _n.id in _alias
                        for _a in _nodo.args
                        for _n in ast.walk(_a)):
                duplicados_ast = True
            if isinstance(_func, ast.Name) and \
                    _func.id in ("eval", "exec",
                                 "compile") and any(
                        isinstance(_n, ast.Constant)
                        and isinstance(_n.value, str)
                        and any(_c in _n.value
                                for _c in _asignaciones)
                        for _a in _nodo.args
                        for _n in ast.walk(_a)):
                duplicados_ast = True
            _fn = getattr(_func, "id", None) or getattr(_func, "attr", None)
            if _fn in ("partial", "methodcaller") and any(isinstance(_n, ast.Name) and _n.id in _alias for _a in _nodo.args for _n in ast.walk(_a)):
                duplicados_ast = True
            if isinstance(_func, ast.Attribute) and \
                    _func.attr in (
                        "add", "discard", "remove", "pop",
                        "clear", "update",
                        "intersection_update",
                        "difference_update",
                        "symmetric_difference_update") and \
                    (getattr(_func.value, "id", None)
                     or getattr(_func.value, "attr",
                                None)) in (
                        "set", "frozenset", "list",
                        "dict") and \
                    _nodo.args and isinstance(
                        _nodo.args[0], ast.Name) and \
                    _nodo.args[0].id in _alias:
                duplicados_ast = True
            if _fn in ("map", "filter", "starmap",
                       "itemgetter", "attrgetter") and any(
                    isinstance(_n, ast.Attribute)
                    and _n.attr in ("add", "discard",
                                    "remove", "pop",
                                    "clear", "update")
                    for _a in _nodo.args
                    for _n in ast.walk(_a)) and any(
                    isinstance(_n, ast.Name)
                    and _n.id in _alias
                    for _a in _nodo.args
                    for _n in ast.walk(_a)):
                duplicados_ast = True
            if any(isinstance(_n, ast.Attribute)
                   and _n.attr in (
                       "add", "discard", "remove", "pop",
                       "clear", "update",
                       "intersection_update",
                       "difference_update",
                       "symmetric_difference_update",
                       "__ior__", "__iand__", "__isub__",
                       "__ixor__")
                   and any(isinstance(_m, ast.Name)
                           and _m.id in _alias
                           for _m in ast.walk(_n.value))
                   for _a in _nodo.args
                   for _n in ast.walk(_a)):
                duplicados_ast = True
    if any(v != 1 for v in _asignaciones.values()):
        duplicados_ast = True
    for nodo in arbol.body:
        if isinstance(nodo, ast.Assign) and len(nodo.targets) == 1 \
                and isinstance(nodo.targets[0], ast.Name) \
                and nodo.targets[0].id in ("FEATURES_IOS",
                                           "EPOCH_CURRENT"):
            if isinstance(nodo.value, (ast.Set, ast.List,
                                       ast.Tuple)):
                _elts = [ast.literal_eval(e)
                         for e in nodo.value.elts
                         if isinstance(e, ast.Constant)]
                if len(_elts) != len(set(_elts)):
                    duplicados_ast = True
            try:
                valores[nodo.targets[0].id] = \
                    ast.literal_eval(nodo.value)
            except (ValueError, SyntaxError):
                raise SystemExit(
                    "tools.zip: FEATURES/EPOCH no "
                    "literales en pack_ios.py")
    rust = _leer_const(RAIZ / "engine" / "kits"
                       / "ios-pack-ffi" / "src" / "lib.rs")
    if len(re.findall(
            r"\bconst\s+FEATURES\s*:", rust)) != 1 \
            or len(re.findall(
                r"\bconst\s+FEATURES_NO_IOS\s*:",
                rust)) != 1 \
            or len(re.findall(
                r"\bconst\s+EPOCH_CURRENT\s*:",
                rust)) != 1:
        raise SystemExit(
            "tools.zip: FEATURES/EPOCH duplicados "
            "en engine/kits (cfg?)")
    bloque = re.search(
        r"\bconst\s+FEATURES\s*: &\[&str\] = &\[(.*?)\];",
        rust, re.S)
    epoch = re.search(
        r"\bconst\s+EPOCH_CURRENT\s*: u32 = (\d+);",
        rust)
    if not bloque or not epoch or set(valores) != {
            "FEATURES_IOS", "EPOCH_CURRENT"}:
        raise SystemExit("tools.zip: no se pudieron contrastar "
                         "FEATURES/EPOCH de pack_ios.py y kits")
    if duplicados_ast or not isinstance(
            valores["FEATURES_IOS"],
            (tuple, list, set, frozenset)) or not all(
            isinstance(f, str) and f
            for f in valores["FEATURES_IOS"]) or len(
            set(valores["FEATURES_IOS"])) != len(
            valores["FEATURES_IOS"]) or not valores[
            "FEATURES_IOS"] or isinstance(
            valores["EPOCH_CURRENT"], bool) or not isinstance(
            valores["EPOCH_CURRENT"], int) or valores[
            "EPOCH_CURRENT"] <= 0:
        raise SystemExit(
            "tools.zip: FEATURES_IOS no es tupla/lista/"
            "set de strings unicos o EPOCH_CURRENT no "
            "es int > 0 en pack_ios.py")
    lista_rust = re.findall(r'"([^"]*)"', bloque.group(1))
    features_rust = set(lista_rust)
    bloque_no = re.search(
        r"\bconst\s+FEATURES_NO_IOS\s*: &\[&str\] = &\[(.*?)\];",
        rust, re.S)
    lista_no = re.findall(r'"([^"]*)"',
                          bloque_no.group(1)) \
        if bloque_no else []
    no_ios = set(lista_no)
    if bloque_no is None \
            or len(lista_rust) != len(features_rust) \
            or not all(lista_rust) \
            or len(lista_no) != len(no_ios) \
            or not all(lista_no) \
            or features_rust & no_ios \
            or features_rust != set(valores["FEATURES_IOS"]) \
            or len(epoch.group(1)) > 10 \
            or int(epoch.group(1)) != valores["EPOCH_CURRENT"]:  # r118-8 digitos
        raise SystemExit(
            "tools.zip: FEATURES/EPOCH de pack_ios.py "
            f"({sorted(valores['FEATURES_IOS'])[:20]}, "
            f"{valores['EPOCH_CURRENT']}) no casan con los de "
            f"engine/kits ({sorted(features_rust)[:20]}, "
            f"{epoch.group(1)[:20]})")


def _escribir_tools_zip(parcial, archivos):
    escrito = 0
    with _abrir_parcial(parcial, "wb") as parcial_f, \
        zipfile.ZipFile(parcial_f, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for nombre in sorted(archivos):
            info = zipfile.ZipInfo(nombre, date_time=(2026, 1, 1, 0, 0, 0))
            info.create_system = 3      # Unix siempre: zip determinista
            info.external_attr = 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            # En trozos y contando lo escrito
            try:  # r113-8: stat sin red (carrera/permiso)
                antes = archivos[nombre].stat()
            except OSError as _e:
                raise SystemExit(
                    f"tools.zip: {nombre} no se pudo "
                    f"statar ({_e.strerror or _e}); "
                    "vuelve a empaquetar")
            marca_antes = (antes.st_size, antes.st_mtime_ns,
                           antes.st_ino)
            leido = 0
            # r109-2: abrir sin seguir enlaces y casar el
            # inode abierto con el stat previo; un symlink
            # plantado entre reunir y escribir se seguia.
            try:
                _fd = os.open(archivos[nombre],
                              os.O_RDONLY
                              | getattr(os, "O_NOFOLLOW", 0)
                              | getattr(os, "O_NONBLOCK", 0))
            except OSError as _e:
                raise SystemExit(
                    f"tools.zip: {nombre} no se pudo abrir "
                    f"sin seguir enlaces ({_e.strerror}); "
                    "vuelve a empaquetar")
            _st = os.fstat(_fd)
            if not stat.S_ISREG(_st.st_mode) or (
                    _st.st_size, _st.st_mtime_ns,
                    _st.st_ino) != marca_antes:
                os.close(_fd)
                raise SystemExit(
                    f"tools.zip: {nombre} cambio antes de "
                    "empaquetarse; vuelve a empaquetar")
            try:  # r113-8: lectura/escritura sin red
                _ctx_f = os.fdopen(_fd, "rb")
            except OSError as _e:
                os.close(_fd)
                raise SystemExit(
                    f"tools.zip: {nombre} no se pudo "
                    f"abrir ({_e.strerror or _e})")
            with _ctx_f as f, \
                    z.open(info, "w") as entrada:
                try:
                    while trozo := f.read(1 << 20):
                        escrito += len(trozo)
                        leido += len(trozo)
                        if escrito > (1 << 30):
                            raise SystemExit(
                                "tools.zip descomprime a más de "
                                "1 GiB y el desempaquetador "
                                "lo rechaza")
                        entrada.write(trozo)
                except OSError as _e:  # r113-8
                    raise SystemExit(
                        f"tools.zip: {nombre} no se pudo "
                        f"leer/escribir "
                        f"({_e.strerror or _e}); "
                        "vuelve a empaquetar")
            try:  # r113-8, como el stat de antes
                despues = archivos[nombre].stat()
            except OSError as _e:
                raise SystemExit(
                    f"tools.zip: {nombre} cambio o "
                    f"desaparecio al empaquetarse "
                    f"({_e.strerror or _e}); "
                    "vuelve a empaquetar")
            if leido != antes.st_size or marca_antes != (
                    despues.st_size, despues.st_mtime_ns,
                    despues.st_ino):
                raise SystemExit(
                    f"tools.zip: {nombre} cambió mientras se "
                    "empaquetaba; vuelve a empaquetar")
    try:  # r113-8: fsync del parcial sin red
        _fd_zip = os.open(parcial, os.O_RDONLY)
        try:
            os.fsync(_fd_zip)
        finally:
            os.close(_fd_zip)
    except OSError as _e:
        raise SystemExit(
            f"tools.zip: no se pudo fsyncar el parcial "
            f"({_e.strerror or _e})")



def _extra_zip(extra, info, central, saturado=False):
    """Extra fields bien formados y zip64 coherente.

    Ronda 56: el extra local/central se saltaba sin
    mirar: un zip64 local con tamanos distintos del
    central lo lee el lector secuencial del
    dispositivo y no ZipFile, y un extra mal formado
    o AES/strong-encryption pasaba con metodo/flags
    en regla. UT/Unix/NTFS legitimos solo se
    enmarcan; zip64 se contrasta campo a campo.
    """
    _y, _mo, _d, _h, _mi, _se = info.date_time
    _yy = _y - (_mo <= 2)
    _era = _yy // 400
    _yoe = _yy - _era * 400
    _mp = (_mo + 9) % 12
    _doy = (153 * _mp + 2) // 5 + _d - 1
    _dias = (_era * 146097 + _yoe * 365 + _yoe // 4
             - _yoe // 100 + _doy - 719468)
    _dos = _dias * 86400 + _h * 3600 + _mi * 60 + _se
    _ut = _ut_mtime(extra)
    if _ut is not None and abs(
            int.from_bytes(_ut, "little")
            - _dos) > 15 * 3600:
        return False
    if _ut is not None:
        _ref, _margen = int.from_bytes(_ut, "little"), 2
    else:
        _ref, _margen = _dos, 15 * 3600
    pos = 0
    vistos = set()
    while pos < len(extra):
        if pos + 4 > len(extra):
            return False
        ident, tam = struct.unpack_from("<HH", extra, pos)
        pos += 4
        if pos + tam > len(extra) or ident not in (
                0x0001, 0x000a, 0x000d, 0x5455) \
                or ident in vistos:
            return False
        vistos.add(ident)
        datos = extra[pos:pos + tam]
        if ident == 0x0001:
            # Orden zip64: sin comprimir
            campos = []
            if central:
                if info.file_size >= 0xFFFFFFFF or \
                        tam >= 8:
                    campos.append(info.file_size)
                if info.compress_size >= 0xFFFFFFFF or \
                        tam >= 16:
                    campos.append(info.compress_size)
                if info.header_offset >= 0xFFFFFFFF or \
                        tam >= 24:
                    campos.append(info.header_offset)
            else:
                campos = [info.file_size,
                          info.compress_size][:tam // 8]
            if tam not in (0, 8, 16, 24, 28) or (
                    not central and tam > 16) or (
                    saturado and tam < 16) or (
                    info.file_size >= 0xFFFFFFFF
                    and tam < 8) or (
                    info.compress_size >= 0xFFFFFFFF
                    and tam < 16):
                return False
            valores = [int.from_bytes(
                datos[i:i + 8], "little")
                for i in range(0, min(tam, 24), 8)]
            if valores[:len(campos)] != campos:
                return False
            if tam >= 28 and int.from_bytes(
                    datos[24:28], "little"):
                return False
        elif ident == 0x5455:
            if tam < 1 or (tam - 1) % 4 or \
                    datos[0] & ~7 or \
                    (central and tam not in (1, 5)) or \
                    bin(datos[0]).count("1") != \
                    (tam - 1) // 4 and not central or \
                    any(int.from_bytes(
                        datos[i:i + 4], "little")
                        > 4102444800
                        for i in range(1, tam - 3, 4)):
                return False
        elif ident == 0x000a:
            if tam < 4 or any(datos[:4]):
                return False
            _p, _sub = 4, 0
            while _p < tam:
                _sub += 1
                if _sub > 1:
                    return False
                if _p + 4 > tam:
                    return False
                _tag, _len = struct.unpack_from(
                    "<HH", datos, _p)
                _p += 4
                if _p + _len > tam or _tag != 1 or \
                        _len != 24:
                    return False
                _ft = int.from_bytes(
                    datos[_p:_p + 8], "little")
                if abs(_ft // 10**7 - 11644473600
                       - _ref) > _margen:
                    return False
                for _off in (8, 16):
                    _v = int.from_bytes(
                        datos[_p + _off:_p + _off + 8],
                        "little")
                    if _v and not 0 <= _v // 10**7 \
                            - 11644473600 <= 4102444800:
                        return False
                _p += _len
            if _p != tam:
                return False
        elif ident == 0x000d:
            if tam not in (8, 12) or \
                    int.from_bytes(datos[0:4],
                                   "little") \
                    > 4102444800 or abs(
                    int.from_bytes(datos[4:8],
                                   "little")
                    - _ref) > _margen or (
                    tam == 12 and not any(datos[8:12])):
                return False
        pos += tam
    return pos == len(extra)


def _extra_datos(extra, ident):
    pos = 0
    while pos + 4 <= len(extra):
        _id, tam = struct.unpack_from(
            "<HH", extra, pos)
        pos += 4
        if _id == ident:
            return extra[pos:pos + tam]
        pos += tam
    return None


def _extras_distintos(central, local):
    def _mapa(extra):
        pos, out = 0, {}
        while pos + 4 <= len(extra):
            _id, tam = struct.unpack_from(
                "<HH", extra, pos)
            pos += 4
            out[_id] = extra[pos:pos + tam]
            pos += tam
        return out
    _c, _l = _mapa(central), _mapa(local)
    _ids = (set(_c) | set(_l)) - {0x5455, 0x0001}
    if 0x5455 in _c and 0x5455 in _l and _c[0x5455] \
            and _l[0x5455] and bool(
                _c[0x5455][0] & 1) != bool(
                _l[0x5455][0] & 1) and max(
                len(_c[0x5455]), len(_l[0x5455])) >= 5:
        return True
    if 0x5455 in _c and 0x5455 in _l and bool(
            len(_c[0x5455]) >= 5
            and _c[0x5455][0] & 1) != bool(
            len(_l[0x5455]) >= 5
            and _l[0x5455][0] & 1):
        return True
    if bool(_c.get(0x5455)) != bool(_l.get(0x5455)):
        _ut = _c.get(0x5455) or _l.get(0x5455)
        if len(_ut) >= 5 and _ut[0] & 1:
            return True
    def _ut_campos(_d):
        _out, _p = {}, 1
        for _bit in (1, 2, 4):
            if _d and _d[0] & _bit and _p + 4 <= len(_d):
                _out[_bit] = _d[_p:_p + 4]
                _p += 4
        return _out
    _uc, _ul = _ut_campos(_c.get(0x5455, b"")), \
        _ut_campos(_l.get(0x5455, b""))
    if any(_uc[_b] != _ul[_b] for _b in _uc.keys()
           & _ul.keys()):
        return True
    return any(_c.get(_id) != _l.get(_id)
               for _id in _ids)


def _ut_mtime(extra):
    pos = 0
    while pos + 4 <= len(extra):
        ident, tam = struct.unpack_from(
            "<HH", extra, pos)
        pos += 4
        if ident == 0x5455 and tam >= 5 and \
                extra[pos] & 1:
            return extra[pos + 1:pos + 5]
        pos += tam
    return None


def _validar_python_zip(python_zip):
    """None si python.zip es desempaquetable en el
    dispositivo; mensaje de error si no. Ronda 51:
    vacio; r52: no zip/sin entradas; r53: CRC con
    testzip, duplicados NFC/caja y rutas que salen.
    Ronda 54: gemelas de contenedor que testzip no
    ve: symlink/especial/setuid en external_attr,
    entrada cifrada, metodo de compresion que el
    desempaquetador C no trae (solo stored/deflate),
    nombre imposible (vacio/./../control/>255/
    >=1024/drive), archivo antecesor de otra ruta
    (a y a/b, como tools.zip), topes 20000/1 GiB
    del desempaquetador, datos antes del primer
    local header (stub) o tras el EOCD (basura que
    ZipFile tolera buscando el indice), y metodo
    no soportado moria con NotImplementedError sin
    nombrar. Carpeta legitima (zip de Gradle) pasa
    si su nombre cabe y no pisa un archivo. Ronda 87:
    descriptor de datos (flag 0x08, CRC/tamanos locales
    a 0) y tamanos saturados 0xFFFFFFFF con extra
    ZIP64 pasaban aqui y el desempaquetador C, que
    exige local = central exacto y no trae ZIP64, los
    rechazaba en el dispositivo: se rechazan al
    empaquetar. Un extra ZIP64 con tamanos reales
    iguales en local y central sigue pasando, porque
    el C lo ignora salvo longitudes. Ronda 88: un zip
    desempaquetable pero sin lib/python3.14/os.py (o
    con el de otra version) se sellaba en version.txt
    y el centinela del dispositivo lo rechazaba como
    stdlib incompleta tras desempaquetarlo entero."""
    if python_zip.is_symlink() or (python_zip.exists()
                                   and not python_zip.is_file()):
        return "python.zip no es un archivo regular"
    if not python_zip.is_file():
        return None
    tamano = python_zip.stat().st_size
    if tamano == 0:
        return "python.zip vacio en la salida"
    if tamano > (1 << 30):
        return "python.zip pasa de 1 GiB"
    # Prechequeo del indice antes de ZipFile/testzip
    # (r86): zipfile sigue la ultima firma PK0506 aunque
    # su comentario no case y el localizador ZIP64 aunque
    # el EOCD normal declare poco, asi que un falso EOCD
    # en el comentario o un ZIP64 hacian parsear cientos
    # de miles de entradas en RAM antes del tope de
    # 20000, y testzip descomprimia entero un zip bomba
    # antes del tope de 1 GiB. Se cuenta el directorio
    # central real cabecera a cabecera, como _abrir_zip.
    with open(python_zip, "rb") as _f:
        _cola_len = min(tamano, 65557)
        _f.seek(tamano - _cola_len)
        _cola = _f.read()
        _base = tamano - _cola_len
        _pos = _cola.rfind(b"PK\x05\x06")
        while _pos >= 0:
            if _pos + 22 <= len(_cola) and _base + _pos + 22 \
                    + int.from_bytes(
                        _cola[_pos + 20:_pos + 22],
                        "little") == tamano:
                break
            _pos = _cola.rfind(b"PK\x05\x06", 0, _pos)
        if _pos < 0:
            return "python.zip con datos tras el EOCD"
        _eocd = _base + _pos
        if _eocd != tamano - 22 and \
                _cola.rfind(b"PK\x05\x06") != _pos:
            return ("python.zip con fin de directorio "
                    "falso en el comentario")
        if _eocd >= 20:
            _f.seek(_eocd - 20)
            _loc = _f.read(20)
            if len(_loc) == 20 and _loc[:4] == b"PK\x06\x07" \
                    and struct.unpack_from(
                        "<IQI", _loc, 4)[0] == 0 \
                    and struct.unpack_from(
                        "<IQI", _loc, 4)[2] <= 1:
                return "python.zip en ZIP64 no admitido"
        (_disco, _disco_cd, _n_disco, _n_total,
         _cd_tam, _cd_off) = struct.unpack_from(
            "<HHHHII", _cola, _pos + 4)
        if _disco or _disco_cd or _n_disco != _n_total \
                or _n_total > 20000 \
                or _cd_off + _cd_tam != _eocd:
            return ("python.zip multidisco o indice "
                    "central que no casa con el EOCD")
        _p, _contadas = _cd_off, 0
        while _p < _eocd:
            if _eocd - _p < 46:
                return "python.zip con indice central truncado"
            _f.seek(_p)
            _cab = _f.read(46)
            if len(_cab) < 46 or _cab[:4] != b"PK\x01\x02":
                return "python.zip con indice central danado"
            _p += 46 + sum(struct.unpack_from(
                "<HHH", _cab, 28))
            if _p > _eocd:
                return "python.zip con indice central truncado"
            _contadas += 1
            if _contadas > 20000:
                return "python.zip pasa de 20000 entradas"
    try:
        with zipfile.ZipFile(python_zip) as _pz:
            _infos = _pz.infolist()
            _entradas = [i.filename for i in _infos]
            _regulares = [i for i in _infos
                          if not i.is_dir()]
            # Topes antes de testzip: descomprimir para el
            # CRC un zip que ya pasa de entradas/tamano era
            # el coste que el tope existe para evitar.
            if len(_infos) > 20000 or sum(
                    i.file_size for i in _infos) > (1 << 30):
                return ("python.zip pasa de 20000 entradas o "
                        "1 GiB descomprimido")
            _malo = _pz.testzip()
    except (zipfile.BadZipFile, OSError,
            RuntimeError, NotImplementedError) as e:
        return f"python.zip no es un zip valido: {e}"
    for i in _infos:
        if (i.is_dir() and i.file_size) \
                or not i.filename.isascii() \
                or i.flag_bits & ~0x0806:
            return (f"python.zip con entrada "
                    f"imposible: {i.filename}")
    if not _entradas or not _regulares or \
            all(i.file_size == 0 for i in _regulares):
        return "python.zip sin entradas regulares con datos"
    # El centinela exacto de PackerBackend.c: sin el
    # os.py de la 3.14 no hay stdlib que arrancar,
    # aunque el zip desempaque perfecto (r88).
    _os_py = [i for i in _infos
              if i.filename == "lib/python3.14/os.py"]
    if len(_os_py) != 1 or _os_py[0].is_dir() \
            or not _os_py[0].file_size:
        return ("python.zip sin lib/python3.14/os.py: "
                "no es la stdlib que el packer busca")
    if _malo is not None:
        return f"python.zip corrupto en {_malo} (CRC)"
    if len(_infos) > 20000 or \
            sum(i.file_size for i in _infos) > (1 << 30):
        return ("python.zip pasa de 20000 entradas o "
                "1 GiB descomprimido")
    _claves = {}
    for i in _infos:
        n = i.filename
        _sin_barra = n[:-1] if n.endswith("/") else n
        _componentes = _sin_barra.split("/")
        if not _sin_barra or n.startswith("/") \
                or "\\" in n \
                or (len(n) > 1 and n[1] == ":") \
                or len(n.encode()) >= 1024 \
                or any(ord(c) < 0x20 or ord(c) == 0x7F
                       for c in n) \
                or any(c in ("", ".", "..")
                       or len(c.encode()) > 255
                       for c in _componentes):
            return ("python.zip con entradas duplicadas "
                    "o que salen del destino")
        _clave = unicodedata.normalize(
            "NFC", _sin_barra).casefold()
        if _clave in _claves:
            return ("python.zip con entradas duplicadas "
                    "o que salen del destino")
        _claves[_clave] = i
        if i.flag_bits & 0x1:
            return f"python.zip con entrada cifrada: {n}"
        if i.compress_type not in (zipfile.ZIP_STORED,
                                   zipfile.ZIP_DEFLATED):
            return (f"python.zip con metodo de "
                    f"compresion no admitido: {n}")
        if i.compress_type == zipfile.ZIP_STORED \
                and i.compress_size != i.file_size:
            return (f"python.zip stored con tamanos "
                    f"distintos: {n}")
        _a, _mes, _dia, _h, _min, _s = i.date_time
        try:
            import datetime as _dt
            _dt.date(_a, _mes, _dia)
        except ValueError:
            return f"python.zip con fecha DOS imposible: {n}"
        if not (1980 <= _a <= 2107 and _h <= 23
                and _min <= 59 and _s <= 59):
            return (f"python.zip con fecha DOS "
                    f"imposible: {n}")
        _modo = i.external_attr >> 16
        # unos extractores lo aplican y otros no.
        if _modo and i.create_system != 3:
            return (f"python.zip con modo Unix sin "
                    f"create_system Unix: {n}")
        if (i.external_attr & 0x18) and not i.is_dir() or (i.external_attr & 0x0F):
            return f"python.zip con atributo DOS carpeta/volumen: {n}"
        if _modo and (
                (_modo & 0o600) != 0o600 or _modo & 0o022
                or (i.is_dir() and not _modo & 0o100)
                or _modo & 0o7000
                or _modo & 0o170000 not in
                # Tipo 0: zipfile/Gradle no siempre
                (0, 0o100000, 0o040000)
                or ((_modo & 0o170000) == 0o040000)
                != i.is_dir()
                and (_modo & 0o170000) != 0):
            return (f"python.zip con entrada symlink/"
                    f"especial/setuid: {n}")
    for _clave, i in _claves.items():
        _padre = _clave.rpartition("/")[0]
        while _padre:
            _antecesor = _claves.get(_padre)
            if _antecesor is not None and \
                    not _antecesor.is_dir():
                return (f"python.zip con {i.filename} "
                        f"bajo el archivo "
                        f"{_antecesor.filename}")
            _padre = _padre.rpartition("/")[0]
    with open(python_zip, "rb") as _f:
        _cola_len = min(tamano, 65557)
        _f.seek(tamano - _cola_len)
        _cola = _f.read()
    _base = tamano - _cola_len
    _pos = _cola.rfind(b"PK\x05\x06")
    while _pos >= 0:
        if _pos + 22 <= len(_cola):
            _comentario = int.from_bytes(
                _cola[_pos + 20:_pos + 22], "little")
            if _base + _pos + 22 + _comentario == tamano:
                break
        _pos = _cola.rfind(b"PK\x05\x06", 0, _pos)
    if _pos < 0:
        return "python.zip con datos tras el EOCD"
    _eocd = _base + _pos
    (_disco, _disco_cd, _n_disco, _n_total,
     _cd_tam, _cd_off) = struct.unpack_from(
        "<HHHHII", _cola, _pos + 4)
    if _disco or _disco_cd or _n_disco != _n_total \
            or _n_total != len(_infos) \
            or _cd_off + _cd_tam != _eocd:
        return ("python.zip multidisco o indice "
                "central que no casa con el EOCD")
    _esperado = 0
    _versiones = {}
    _ut_local = {}
    with open(python_zip, "rb") as _f:
        for i in sorted(_infos,
                        key=lambda x: x.header_offset):
            if i.header_offset != _esperado:
                return ("python.zip con hueco/solape/"
                        "local oculto entre entradas")
            _f.seek(_esperado)
            _cab = _f.read(30)
            if len(_cab) < 30:
                return "python.zip truncado en local"
            (_sig, _ver, _flags, _metodo, _hora,
             _fecha, _crc, _comp, _tam, _nlen,
             _elen) = struct.unpack(
                "<IHHHHHIIIHH", _cab)
            _nombre = _f.read(_nlen)
            _extra = _f.read(_elen)
            # Local = central exacto (CRC y tamanos), como
            # exige desempaquetar_zip en C: descriptor con
            # locales a 0 o saturado 0xFFFFFFFF no vale
            # aunque zipfile lo resuelva (r87).
            if _sig != 0x04034b50 or _flags != i.flag_bits \
                    or _ver > 63 or _ver < (
                        20 if _metodo == 8 else 10) \
                    or len(_extra) != _elen \
                    or not _extra_zip(_extra, i, False) \
                    or _metodo != i.compress_type \
                    or _nombre != i.filename.encode() \
                    or _crc != i.CRC \
                    or _comp != i.compress_size \
                    or _tam != i.file_size:
                return (f"python.zip local != central: "
                        f"{i.filename}")
            _versiones[i.header_offset] = (
                _ver, _hora, _fecha)
            _ut_local[i.header_offset] = _extra
            _esperado = (_f.tell() + i.compress_size)
        if _esperado != _cd_off:
            return ("python.zip con datos entre la "
                    "ultima entrada y el indice")
        _f.seek(_cd_off)
        for i in _infos:
            _cab = _f.read(46)
            if len(_cab) < 46:
                return "python.zip truncado en central"
            (_sig, _hecho, _ver, _flags, _metodo,
             _hora, _fecha, _crc, _comp, _tam,
             _nlen, _elen, _clen, _disco_i,
             _interno, _externo,
             _offset) = struct.unpack(
                "<IHHHHHHIIIHHHHHII", _cab)
            _nombre = _f.read(_nlen)
            _extra = _f.read(_elen)
            _f.seek(_clen, 1)
            if _sig != 0x02014b50 or _disco_i \
                    or _interno & ~1 \
                    or _ver > 63 or len(_extra) != _elen \
                    or (_ver, _hora, _fecha) != \
                    _versiones.get(i.header_offset) \
                    or (_hecho & 0xFF) < _ver \
                    or (_hecho & 0xFF) > 63 \
                    or (_hecho >> 8) != i.create_system \
                    or not _extra_zip(_extra, i, True) \
                    or _flags != i.flag_bits \
                    or _metodo != i.compress_type \
                    or _crc != i.CRC \
                    or _comp != i.compress_size \
                    or _tam != i.file_size \
                    or _externo != i.external_attr \
                    or _offset != i.header_offset \
                    or (_ut_mtime(_extra) is not None
                        and _ut_mtime(_ut_local.get(
                            i.header_offset, b""))
                        is not None
                        and _ut_mtime(_extra) !=
                        _ut_mtime(_ut_local[
                            i.header_offset])) \
                    or _extras_distintos(
                        _extra, _ut_local.get(
                            i.header_offset, b"")) \
                    or _nombre != i.filename.encode():
                return (f"python.zip central que no "
                        f"casa: {i.filename}")
        if _f.tell() != _eocd:
            return ("python.zip con datos entre el "
                    "indice y el EOCD")
    return None


def main():
    ap = argparse.ArgumentParser(allow_abbrev=False)
    ap.add_argument("--upstream", required=True)
    ap.add_argument("--salida", required=True)
    if any(a in ("-h", "--help")
           for a in sys.argv[1:]) and len(sys.argv) > 2:
        ap.error("--help con argumentos extra")
    a = ap.parse_args()
    for _opcion in ("--upstream", "--salida"):
        if sum(1 for x in sys.argv[1:]
               if x == _opcion
               or x.startswith(_opcion + "=")) > 1:
            ap.error(f"{_opcion} repetido")
    if not a.upstream or not a.salida:
        ap.error("--upstream/--salida vacio")
    upstream = Path(a.upstream).resolve()
    salida = Path(a.salida)
    if salida.is_symlink() or (os.path.lexists(salida)
                               and not salida.is_dir()):
        print(f"ERROR: --salida {salida} no es una carpeta "
              "(archivo o enlace); no se escribe nada",
              file=sys.stderr)
        return 1
    try:
        salida.mkdir(parents=True, exist_ok=True)
    except OSError as e:
        print(f"ERROR: no se pudo crear --salida {salida}: "
              f"{e.strerror or e}", file=sys.stderr)
        return 1
    # Dos empaquetados sobre la misma salida se pisaban el
    cerrojo = salida / ".empaquetar.lock"
    if cerrojo.is_symlink() or (os.path.lexists(cerrojo)
                                and not cerrojo.is_file()):
        print(f"ERROR: el cerrojo {cerrojo} no es un archivo "
              "regular (carpeta o enlace); no se toca",
              file=sys.stderr)
        return 1
    fd_cerrojo = None
    for _intento in range(100):
        try:
            fd_cerrojo = os.open(cerrojo, os.O_RDWR | os.O_CREAT
                                 | getattr(os, "O_NOFOLLOW", 0)
                                 | getattr(os, "O_NONBLOCK", 0),
                                 0o644)
        except OSError as e:
            print(f"ERROR: no se pudo abrir el cerrojo "
                  f"{cerrojo}: {e.strerror or e}",
                  file=sys.stderr)
            return 1
        if not stat.S_ISREG(os.fstat(fd_cerrojo).st_mode):
            os.close(fd_cerrojo)
            print(f"ERROR: el cerrojo {cerrojo} no es un "
                  "archivo regular; no se toca",
                  file=sys.stderr)
            return 1
        try:
            fcntl.flock(fd_cerrojo,
                        fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(fd_cerrojo)
            print("ERROR: ya hay un empaquetado de tools.zip "
                  f"en marcha sobre {salida}",
                  file=sys.stderr)
            return 1
        try:
            vigente = os.stat(cerrojo)
        except OSError:
            vigente = None
        propio = os.fstat(fd_cerrojo)
        if vigente is not None and (
                vigente.st_ino, vigente.st_dev) == (
                propio.st_ino, propio.st_dev):
            break
        os.close(fd_cerrojo)
        fd_cerrojo = None
    if fd_cerrojo is None:
        print("ERROR: el cerrojo de empaquetado cambió 100 "
              f"veces sobre {salida}", file=sys.stderr)
        return 1
    def _soltar_cerrojo():
        try:
            cerrojo.unlink(missing_ok=True)
        except OSError:
            pass
        os.close(fd_cerrojo)
    atexit.register(_soltar_cerrojo)
    # r251 (09-2): un empaquetado muerto (kill/corte)
    # dejaba su tools.zip.parcial-<pid> de cientos de MB
    # en la carpeta que viaja: el pid nuevo no lo
    # reutiliza ni lo limpiaba nadie, y el parcial
    # huerfano entraba en la IPA (pack/ cerrado lo
    # caza en verificar, tarde y con la IPA hinchada).
    # Con el cerrojo retenido ningun parcial vivo es de
    # otro empaquetador: fuera los de este patron.
    for _huerfano in salida.iterdir():
        if _huerfano.name.startswith(
                ("tools.zip.parcial-",
                 "version.txt.parcial-")):
            if _huerfano.is_dir() \
                    and not _huerfano.is_symlink():
                print(f"ERROR: parcial huerfano "
                      f"{_huerfano} es una carpeta; "
                      "no se toca", file=sys.stderr)
                return 1
            _huerfano.unlink(missing_ok=True)
    _comprobar_constantes()
    archivos, perfiles = reunir(upstream)
    if perfiles < 100:
        print(f"ERROR: solo {perfiles} perfiles en {upstream}/games; "
              "tools.zip bundled debe llevarlos todos", file=sys.stderr)
        return 1
    for obligatorio in OBLIGATORIOS:
        try:  # r113-8: stat sin red tras reunir
            _tam_ob = (archivos[obligatorio].stat().st_size
                       if obligatorio in archivos else 0)
        except OSError:
            _tam_ob = 0
        if obligatorio not in archivos or _tam_ob == 0:
            print(f"ERROR: falta {obligatorio} para tools.zip", file=sys.stderr)
            return 1
    # Dos nombres que solo difieren en caso son el mismo archivo
    vistos = {}
    for nombre in archivos:
        clave = unicodedata.normalize("NFC", nombre).casefold()
        if clave in vistos:
            print(f"ERROR: {nombre} y {vistos[clave]} son "
                  "el mismo archivo en APFS", file=sys.stderr)
            return 1
        vistos[clave] = nombre
    # Un archivo y una ruta bajo él («a» y «a/b»)
    for clave, nombre in vistos.items():
        padre = clave.rpartition("/")[0]
        while padre:
            if padre in vistos:
                print(f"ERROR: {nombre} va bajo el archivo "
                      f"{vistos[padre]} en tools.zip", file=sys.stderr)
                return 1
            padre = padre.rpartition("/")[0]
    # Lo que el desempaquetador C del dispositivo acepta
    if len(archivos) > 20000:
        print(f"ERROR: tools.zip trae {len(archivos)} entradas y el "
              "desempaquetador admite 20000", file=sys.stderr)
        return 1
    total = 0
    for nombre, ruta in archivos.items():
        # Lo demás que desempaquetar_zip rechaza o no puede crear
        componentes = nombre.split("/")
        if len(nombre.encode()) >= 1024 or not nombre.isascii() \
                or "\\" in nombre \
                or any(ord(c) < 0x20 or ord(c) == 0x7F for c in nombre) \
                or any(c in ("", ".", "..") or len(c.encode()) > 255
                       for c in componentes):
            print(f"ERROR: {nombre} no cabe en el desempaquetador "
                  "del dispositivo (ruta ASCII de menos de 1024, "
                  "sin controles ni componentes imposibles)",
                  file=sys.stderr)
            return 1
        try:  # r113-8, como obligatorios arriba
            total += ruta.stat().st_size
        except OSError as e:
            print(f"ERROR: {nombre} no se pudo statar "
                  f"({e.strerror or e}); vuelve a "
                  "empaquetar", file=sys.stderr)
            return 1
    if total > (1 << 30):
        print("ERROR: tools.zip descomprime a más de 1 GiB y el "
              "desempaquetador lo rechaza", file=sys.stderr)
        return 1
    # python.zip se valida ANTES de tocar tools.zip/version.txt:
    python_zip = salida / "python.zip"
    def _huella_python():
        if not python_zip.is_file():
            return None
        _h = hashlib.sha256()
        try:  # r113-8: ilegible entre is_file y open
            with open(python_zip, "rb") as _fh:
                while _trozo := _fh.read(1 << 20):
                    _h.update(_trozo)
        except OSError:
            return "ilegible"
        return _h.hexdigest()
    _huella_antes = _huella_python()
    _error_python = _validar_python_zip(python_zip)
    if _error_python is not None:
        print(f"ERROR: {_error_python}", file=sys.stderr)
        return 1
    destino = salida / "tools.zip"
    for _salida_f in (destino, salida / "version.txt"):
        if _salida_f.is_symlink() or \
                (os.path.lexists(_salida_f)
                 and not _salida_f.is_file()):
            print(f"ERROR: {_salida_f} no es un archivo "
                  "regular (carpeta o enlace); no se "
                  "escribe nada", file=sys.stderr)
            return 1
    # Atómico: un corte a mitad dejaba un tools.zip truncado junto
    parcial = salida / f"tools.zip.parcial-{os.getpid()}"
    try:
        _escribir_tools_zip(parcial, archivos)
    except OSError as e:
        # Sin parcial de cientos de MB en la carpeta que viaja
        parcial.unlink(missing_ok=True)
        # r243 (09-2): disco lleno escribiendo el zip era
        # un traceback con el errno en ingles, aunque el
        # conjunto anterior (tools.zip+version.txt) queda
        # intacto y solo hay que liberar espacio y
        # re-ejecutar. Error limpio y fuera, sin tocar
        # la marca.
        if e.errno in (errno.ENOSPC, errno.EDQUOT):
            print(f"ERROR: no hay espacio libre en {salida} "
                  "para escribir tools.zip; libera espacio "
                  "y vuelve a empaquetar (el tools.zip y "
                  "version.txt anteriores quedan intactos)",
                  file=sys.stderr)
            return 1
        raise
    except BaseException:
        parcial.unlink(missing_ok=True)
        raise
    # La marca se invalida ANTES de poner el tools.zip nuevo:
    version_invalida = salida / f"version.txt.parcial-{os.getpid()}"
    try:
        with _abrir_parcial(version_invalida, "w") as f:
            f.write("incompleto\n")
            f.flush()
            os.fsync(f.fileno())
        version_invalida.replace(salida / "version.txt")
        _fd_inv = os.open(salida, os.O_RDONLY)
        try:
            os.fsync(_fd_inv)
        finally:
            os.close(_fd_inv)
    except BaseException:
        version_invalida.unlink(missing_ok=True)
        raise
    try:  # r113-8: replace/fsync/digest sin red; la
        # marca ya esta invalidada, error limpio y fuera
        parcial.replace(destino)
        _fd_zip = os.open(salida, os.O_RDONLY)
        try:
            os.fsync(_fd_zip)
        finally:
            os.close(_fd_zip)
        # version.txt: digest de python.zip + tools.zip
        h = hashlib.sha256()
        for nombre in ("python.zip", "tools.zip"):
            f = salida / nombre
            if f.is_file():
                h.update(nombre.encode())
                with open(f, "rb") as fh:
                    while trozo := fh.read(1 << 20):
                        h.update(trozo)
    except OSError as e:
        print(f"ERROR: no se pudo publicar tools.zip "
              f"en {salida} ({e.strerror or e}); "
              "version.txt queda invalidada",
              file=sys.stderr)
        return 1
    if _huella_python() != _huella_antes:
        print("ERROR: python.zip cambio entre la "
              "validacion y el digest; no se sella",
              file=sys.stderr)
        return 1
    version_parcial = salida / f"version.txt.parcial-{os.getpid()}"
    try:
        with _abrir_parcial(version_parcial, "w") as f:
            f.write(h.hexdigest()[:16] + "\n")
            f.flush()
            os.fsync(f.fileno())
        version_parcial.replace(salida / "version.txt")
    except BaseException:
        version_parcial.unlink(missing_ok=True)
        raise
    _fd_dir = os.open(salida, os.O_RDONLY)
    try:
        os.fsync(_fd_dir)
    finally:
        os.close(_fd_dir)
    print(f"tools.zip: {len(archivos)} archivos, {perfiles} perfiles, "
          f"{destino.stat().st_size / 2**20:.1f} MiB")
    return 0


if __name__ == "__main__":
    sys.exit(main())
