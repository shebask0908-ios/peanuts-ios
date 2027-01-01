# Familias por patron + props MSBuild (ronda 34)
# HOME/workspace/temp antes que PATH
# PATH normalizado + ancestros + .git/config (ronda 34)
# Marcadores: .editorconfig cargo.toml .config.js .config/git/config
if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then
  /bin/echo "ERROR: tools/guardia_ci.sh se carga desde el workflow, no se ejecuta suelto"
  exit 2
fi
HOGAR=$(/usr/bin/python3 -I -S -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
[ "$HOME" = "$HOGAR" ] || { echo "ERROR: HOME=$HOME != $HOGAR (config de herramientas y caché redirigidas por el entorno)"; exit 1; }
case "$GITHUB_WORKSPACE" in "$HOME"/work/*) REL_WS=${GITHUB_WORKSPACE#"$HOME"/work/};; *) REL_WS=;; esac
case "$REL_WS" in */*/*|''|/*|*/) echo "ERROR: GITHUB_WORKSPACE=$GITHUB_WORKSPACE fuera de $HOME/work/<repo>/<repo>"; exit 1;; */*) ;; *) echo "ERROR: GITHUB_WORKSPACE=$GITHUB_WORKSPACE fuera de $HOME/work/<repo>/<repo>"; exit 1;; esac
case "$PWD" in "$GITHUB_WORKSPACE"|"$GITHUB_WORKSPACE"/*) ;; *) echo "ERROR: PWD=$PWD fuera de GITHUB_WORKSPACE=$GITHUB_WORKSPACE"; exit 1;; esac
case "${PWD#"$GITHUB_WORKSPACE"}" in /*/*/*) echo "ERROR: PWD=$PWD demasiado bajo GITHUB_WORKSPACE=$GITHUB_WORKSPACE"; exit 1;; esac
[ "$RUNNER_TEMP" = "${GITHUB_WORKSPACE%/*/*}/_temp" ] || { echo "ERROR: RUNNER_TEMP=$RUNNER_TEMP != ${GITHUB_WORKSPACE%/*/*}/_temp"; exit 1; }
case "${TMPDIR:-}" in ''|/var/folders/*|/private/var/folders/*) ;; *) echo "ERROR: TMPDIR=$TMPDIR fuera de /var/folders (temporales en carpeta plantada)"; exit 1;; esac
# Ronda 41: el prefijo solo no basta, /var/folders/../../tmp/x
case "/${TMPDIR:-}/" in */../*) echo "ERROR: TMPDIR=$TMPDIR con .. sale de /var/folders (temporales en carpeta plantada)"; exit 1;; esac
for V in GITHUB_ENV GITHUB_PATH GITHUB_OUTPUT GITHUB_STATE GITHUB_STEP_SUMMARY GITHUB_EVENT_PATH; do
  case "${!V:-}" in ''|"$RUNNER_TEMP"/*) ;; *) echo "ERROR: $V=${!V} fuera de RUNNER_TEMP (file-command redirigido por el entorno)"; exit 1;; esac
  case "/${!V:-}/" in */../*) echo "ERROR: $V=${!V} con .. sale de RUNNER_TEMP (file-command redirigido)"; exit 1;; esac
done
case "${RUNNER_WORKSPACE:-}" in ''|"${GITHUB_WORKSPACE%/*}") ;; *) echo "ERROR: RUNNER_WORKSPACE=$RUNNER_WORKSPACE != ${GITHUB_WORKSPACE%/*} (workspace del runner redirigido)"; exit 1;; esac
case "${RUNNER_TOOL_CACHE:-}" in ''|"$HOME"/hostedtoolcache) ;; *) echo "ERROR: RUNNER_TOOL_CACHE=$RUNNER_TOOL_CACHE != $HOME/hostedtoolcache (tool cache plantada)"; exit 1;; esac
case "${RUNNER_OS:-}" in ''|macOS) ;; *) echo "ERROR: RUNNER_OS=$RUNNER_OS != macOS (plataforma falseada por el entorno)"; exit 1;; esac
case "${RUNNER_ARCH:-}" in ''|ARM64) ;; *) echo "ERROR: RUNNER_ARCH=$RUNNER_ARCH != ARM64 (arquitectura falseada por el entorno)"; exit 1;; esac
case "${RUNNER_ENVIRONMENT:-}" in ''|github-hosted) ;; *) echo "ERROR: RUNNER_ENVIRONMENT=$RUNNER_ENVIRONMENT != github-hosted (entorno falseado)"; exit 1;; esac
case "${AGENT_TOOLSDIRECTORY:-}" in ''|"$HOME"/hostedtoolcache) ;; *) echo "ERROR: AGENT_TOOLSDIRECTORY=$AGENT_TOOLSDIRECTORY != $HOME/hostedtoolcache (tool cache plantada por alias)"; exit 1;; esac
case "${AGENT_TEMPDIRECTORY:-}" in ''|"$RUNNER_TEMP") ;; *) echo "ERROR: AGENT_TEMPDIRECTORY=$AGENT_TEMPDIRECTORY != $RUNNER_TEMP (temp plantado por alias)"; exit 1;; esac
case "${GITHUB_API_URL:-}" in ''|https://api.github.com) ;; *) echo "ERROR: GITHUB_API_URL=$GITHUB_API_URL != https://api.github.com (API desviada por el entorno)"; exit 1;; esac
case "${GITHUB_SERVER_URL:-}" in ''|https://github.com) ;; *) echo "ERROR: GITHUB_SERVER_URL=$GITHUB_SERVER_URL != https://github.com (servidor desviado por el entorno)"; exit 1;; esac
case "${GITHUB_GRAPHQL_URL:-}" in ''|https://api.github.com/graphql) ;; *) echo "ERROR: GITHUB_GRAPHQL_URL=$GITHUB_GRAPHQL_URL != https://api.github.com/graphql (API desviada por el entorno)"; exit 1;; esac
# r305: el runner macos-26 legitimo trae PATH con carpetas
PEANUTS_PATH_ORIGINAL=$PATH
export PEANUTS_PATH_ORIGINAL
PATH="$HOME/.cargo/bin:$HOME/.dotnet:$HOME/.dotnet/tools:$HOME/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/usr/local/share/dotnet:/opt/homebrew/share/dotnet:/opt/homebrew/opt/dotnet/libexec:/Library/Apple/usr/bin:/System/Cryptexes/App/usr/bin:/usr/bin:/bin:/usr/sbin:/sbin:/var/run/com.apple.security.cryptexd/codex.system/bootstrap/usr/local/bin:/var/run/com.apple.security.cryptexd/codex.system/bootstrap/usr/bin:/var/run/com.apple.security.cryptexd/codex.system/bootstrap/usr/appleinternal/bin"
case ":$PEANUTS_PATH_ORIGINAL:" in
  *:/Applications/Xcode*.app/Contents/Developer/usr/bin:*)
    PEANUTS_XCODE_BIN=$(/usr/bin/python3 -I -S -c 'import os,re; print(next((e for e in os.environ["PEANUTS_PATH_ORIGINAL"].split(":") if re.fullmatch(r"/Applications/Xcode[^/]*\.app/Contents/Developer/usr/bin", e)), ""))' 2>/dev/null)
    case "$PEANUTS_XCODE_BIN" in /Applications/Xcode*.app/Contents/Developer/usr/bin) PATH="$PEANUTS_XCODE_BIN:$PATH";; esac
    unset PEANUTS_XCODE_BIN;;
esac
export PATH
hash -r
# Ronda 73: lista de apps compartida (auto-imports,
APPS_GUARDIA="knip lefthook renovate rspack rolldown parcel swc vitest jest trivy grype syft selenium karma jasmine cucumber protractor testcafe nightwatch wdio kustomize helmfile goreleaser spectral sinon enzyme tape qunit chromatic percy backstop happo argos codacy qodana veracode istanbul bugsnag rollbar honeybadger airbrake raygun logrocket fullstory amplitude mixpanel launchdarkly statsig splitio optimizely growthbook flagsmith configcat unleash flipt devcycle eppo vwo abtasty kameleoon heapio segmentio rudderstack snowplow matomo piwik clicky chartbeat parsely comscore nielsen quantcast umami fathom pirsch goatcounter ackee shynet tinylytics webalizer awstats simpleanalytics counterdev countly hotjar mouseflow luckyorange smartlook inspectlet crazyegg sessioncam quantummetric contentsquare medallia qualtrics survicate trackjs loggly papertrail splunk scalyr axiom betterstack highlight openreplay mparticle tealium dynamicyield hubspot marketo pardot eloqua braze iterable customerio onesignal pushwoosh airship clevertap moengage intercom zendesk freshdesk helpscout chatwoot mailchimp sendgrid mailgun postmark sparkpost klaviyo activecampaign drift crisp olark smartsupp livechat tawkto gosquared userlike helpshift kayako deskpro groovehq statuspage pagerduty opsgenie victorops xmatter incidentio rootly firehydrant blameless alertops squadcast ilert pipedrive closeio freshsales zoho insightly nutshell sugarcrm vtenext odoo erpnext attio capsulecrm gusto rippling deel hibob personio factorialhr workable greenhouse leverhq ashbyhq smartrecruiters bamboohr quickbooks xero freshbooks waveapps sageintacct netsuite dynamics365 sapconcur expensify ramp brex relay docusign pandadoc hellosign dropboxsign adobesign signnow eversign rightsignature signaturit yousign scrivle anvilapi"
guardia_path() {
  /usr/bin/python3 -I -S - "$APPS_GUARDIA" <<'PYEOF'
import os, stat, sys
apps = sys.argv[1].split()
# r122-4: errores sin tope de guardado ni de impresion
# r121-1/2/3, que no llego a la guardia). Guardar 1000
class _Errores(list):
    def __init__(self):
        super().__init__(); self.total = 0
    def append(self, e):
        self.total += 1
        if len(self) < 1000:
            e = str(e)
            super().append(e if len(e) <= 300
                           else e[:300] + "...")
errores = _Errores()
def _leer_config(ruta):
    # r122-5: open().read() sin tope siguiendo symlink:
    # un settings/config enorme se cargaba entero y un
    # FIFO plantado bloqueaba la guardia para siempre.
    # Sin seguir enlaces, regular afirmado, 1 MiB; None
    # si no se puede afirmar (el llamante falla cerrado).
    try:
        fd = os.open(ruta, os.O_RDONLY
                     | getattr(os, "O_NOFOLLOW", 0)
                     | getattr(os, "O_NONBLOCK", 0))
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        datos = os.read(fd, (1 << 20) + 1)
        if len(datos) > (1 << 20):
            return None
        return datos.decode("utf-8", "replace")
    except OSError:
        return None
    finally:
        os.close(fd)
hogar = os.environ["HOME"]
ws = os.environ["GITHUB_WORKSPACE"]
temp = os.environ["RUNNER_TEMP"]
pwd = os.environ["PWD"]
nombres = ("python3 git tee grep sed awk find xcrun xcodebuild "
           "codesign nm otool lipo vtool zip unzip shasum brew "
           "cmake make xcodegen cat ls cp rm mv mkdir head tail tr wc sort "
           "uniq cut basename dirname file strings du "
           "stat cmp xargs chmod touch ln diff date env sh bash "
           "dyld_info assetutil metal metallib vtool libtool "
           "install_name_tool dsymutil "
           "curl wget tar gzip openssl jq ar ranlib strip ld ditto "
           "plutil security dotnet cargo rustc rustup comm xattr mktemp cc clang clang++ swiftc python").split()
sistema = set((
           "/usr/bin /bin /usr/sbin /sbin /library/apple/usr/bin "
           "/system/cryptexes/app/usr/bin "
           "/var/run/com.apple.security.cryptexd/codex.system/bootstrap/usr/local/bin "
           "/var/run/com.apple.security.cryptexd/codex.system/bootstrap/usr/bin "
           "/var/run/com.apple.security.cryptexd/codex.system/bootstrap/usr/appleinternal/bin "
           ).split())
brew = set((
           "python3 git tee grep sed awk find zip unzip shasum brew cmake "
           "make xcodegen bash wget jq python "
           ).split())
hogar_k = os.path.normpath(hogar).casefold()
en_hogar = {hogar_k + "/.cargo/bin": {"cargo", "rustc", "rustup"},
            hogar_k + "/.dotnet": {"dotnet"},
            hogar_k + "/.dotnet/tools": set(),
            hogar_k + "/.local/bin": set()}
for entrada in os.environ.get("PATH", "").split(":"):
    if not entrada:
        errores.append("PATH con entrada vacía (cwd implícito)")
        continue
    if not entrada.startswith("/"):
        errores.append("PATH con carpeta vacía/relativa "
                       f"(cwd implícito): {entrada}")
        continue
    norm = os.path.normpath(entrada)
    clave = norm.casefold()
    for raiz in (ws, temp, "/tmp", "/private/tmp"):
        raiz_k = os.path.normpath(raiz).casefold()
        if clave == raiz_k or clave.startswith(raiz_k + "/"):
            errores.append("PATH con carpeta escribible por "
                           f"pasos anteriores: {entrada}")
    if clave == hogar_k or clave.startswith(hogar_k + "/"):
        if clave not in en_hogar:
            errores.append(f"PATH con carpeta de HOME no afirmada: {entrada}")
            continue
        exentos = en_hogar[clave]
    elif clave in ("/opt/homebrew/bin", "/opt/homebrew/sbin",
                   "/usr/local/bin", "/usr/local/sbin"):
        # r305: brew/usr-local es la fuente designada de
        # herramientas del runner (curl/openssl/tar/...);
        # su contenido legitimo no es un plantado.
        exentos = set(nombres)
    elif clave in ("/usr/local/share/dotnet",
                   "/opt/homebrew/share/dotnet",
                   "/opt/homebrew/opt/dotnet/libexec"):
        exentos = {"dotnet"}
    elif clave in sistema or (
            clave.startswith("/applications/xcode")
            and ".app/contents/developer/" in clave):
        continue
    else:
        exentos = set()
    for nombre in nombres:
        if nombre not in exentos and os.path.lexists(
                os.path.join(norm, nombre)):
            errores.append(f"{nombre} plantado en carpeta escribible de PATH: {norm}/{nombre}")
# Auto-imports de ancestro (r56: copia de la lista
auto = set((
           ".bazelversion .buckconfig .buckroot .buildpacks .clang-format "
           ".clang-tidy .clangd .classpath .credo.exs .editorconfig .env "
           ".env.ci .env.development .env.local .env.production .env.staging "
           ".env.test .flake8 .flowconfig .formatter.exs .fossil-settings "
           ".gclient .git-blame-ignore-revs .gitlint .globalconfig .isort.cfg "
           ".justfile .mailmap .mypy.ini .nvim.lua .ocamlformat .plzconfig "
           ".pnpmfile.cjs .project .prototools .rbenv-vars .rspec .ruby-gemset "
           ".simplecov .style.yapf .swiftformat .tern-config .tern-project "
           ".terraform.lock.hcl .tflint.hcl .vale.ini .watchmanconfig "
           ".yamllint .ycm_extra_conf.py _coqproject ansible.cfg appfile "
           "brewfile browserslist buck build build.bazel build.gradle "
           "build.gradle.kts build.plz build.sbt build.sc build.xml build.zig "
           "build.zig.zon bun.lockb cabal.project capfile cartfile "
           "compile_flags.txt conanfile.py conanfile.txt conftest.py "
           "containerfile csc.rsp default.nix deno.jsonc devenv.nix "
           "directory.build.props directory.build.rsp directory.build.targets "
           "directory.packages.props directory.solution.props "
           "directory.solution.rsp directory.solution.targets dockerfile "
           "dub.sdl dune-project dune-workspace earthfile fastfile flake.nix "
           "fsc.rsp gemfile gnumakefile go.mod go.work "
           "gradle-wrapper.properties guardfile gymfile home.nix jenkinsfile "
           "justfile lakefile.lean lean-toolchain manifest.in matchfile "
           "meson.build meson_options.txt mintfile mix.exs module.bazel "
           "mypy.ini nim.cfg noxfile.py nuget.config package.swift "
           "packages.config phpunit.xml pipfile pluginfile pnpmfile.cjs "
           "podfile pom.xml premake4.lua premake5.lua procfile project.swift "
           "pylintrc pytest.ini rakefile rebar.config rust-toolchain scanfile "
           "sconscript sconstruct settings.gradle settings.gradle.kts "
           "setup.cfg setup.py shell.nix steepfile targets terragrunt.hcl "
           "thorfile tiltfile tox.ini tuist.swift v.mod vagrantfile vale.ini "
           "vbc.rsp workspace workspace.bazel workspace.swift wrangler.jsonc "
           "wscript xmake.lua cargo.toml "
           "gradle.properties .browserslist .ansible.cfg .ccls .cquery go.sum go.work.sum requirements.txt constraints.txt .factorypath .buildpath .merlin .ktlint checkstyle.xml pmd.xml spotbugs.xml psalm.xml .php-cs-fixer.php .dialyzer_ignore.exs "
           "bunfig.toml .bunfig.toml .condarc deliverfile snapfile berksfile puppetfile saltfile caskfile dune mlproject .replit v.sum fabfile.py dodo.py dangerfile "
           # Ronda 60: snakefile/doit/kbuild/pants/
           "snakefile doitfile dofile kbuild kconfig pants bazelisk tool-versions .volta .snyk .ghci sonar-project.properties cabal.config encrypted_data_bag_secret build.scala build.kt build.groovy erlang.mk .nanorc .psqlrc .sqliterc .duckdbrc .mongorc.js .irbrc .pryrc "
           # Ronda 61: codeowners sin extension.
           "codeowners repo.bazel cheffile meson.cross meson.native emakefile ivy.xml makefile.am configure.ac taskfile moonfile "
           ).split())
auto |= {a + "file" for a in apps}
actual = os.path.normpath(pwd)
while True:
    # r305: HOME del runner trae rc/config legitimos; se
    # neutralizan abajo apartandolos, no barriendo HOME
    # como ancestro auto-importado. Workspace y padres
    # intermedios si se barren.
    if actual.casefold() == hogar_k:
        break
    try:
        entradas = os.listdir(actual)
    except OSError:
        entradas = []
    for nombre in entradas:
        baja = nombre.casefold()
        if (baja in auto or
                (baja.startswith(".") and baja.endswith(
                    ("-version", "-versions"))) or
                baja.endswith(
                    (".globalconfig",
                     ".config.js", ".config.cjs",
                     ".config.mjs", ".config.ts",
                     ".runtimeconfig.template.json",
                     # Ronda 53: un .csproj/.props/
                     ".csproj", ".props",
                     ".targets",
                     # Ronda 54: .gemspec/.podspec se
                     ".gemspec", ".podspec",
                     # Ronda 55: .fsproj/.vbproj/
                     ".fsproj", ".vbproj",
                     ".vcxproj",
                     # Ronda 57: sufijos/prefijos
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
                     *("." + a for a in apps)))
                or (baja.endswith(("ignore", "rc"))
                    and baja != ".gitignore")
                or baja.startswith((
                    "dockerfile.", "containerfile.",
                    "gatsby-", "procfile.",
                    ".eslintrc.", ".prettierrc.",
                    ".babelrc.", ".stylelintrc.",
                    ".mocharc.", ".nycrc.",
                    ".postcssrc.", ".commitlintrc.",
                    ".releaserc.", ".markdownlint.",
                    ".textlintrc.", ".lighthouserc."))) and \
                os.path.join(actual, nombre).casefold() not in (
                    os.path.join(ws, "engine/kits",
                                 "rust-toolchain.toml").casefold(),
                    os.path.join(ws, "engine/kits",
                                 "rust-toolchain").casefold(),
                    os.path.join(
                        ws, "engine/traductor",
                        "dmsh_xlate_ios.csproj").casefold(),
                    os.path.join(
                        ws, "engine/apple/tools/dmsh_xlate",
                        "dmsh_xlate.csproj").casefold(),
                    # Ronda 54: Cargo.toml de kits y de
                    os.path.join(ws, "engine/kits",
                                 "Cargo.toml").casefold(),
                    os.path.join(
                        ws, "engine/kits/ios-pack-ffi",
                        "Cargo.toml").casefold(),
                    os.path.join(hogar,
                                 ".npmrc").casefold(),
                    os.path.join(ws, "engine/kits",
                                 "Cargo.lock").casefold(),
                    os.path.join(
                        ws, "engine/apple/tools",
                        "dmsh_chain.lock").casefold(),
                    os.path.join(
                        ws,
                        ".peanuts-ios.lock").casefold(),
                    # Ronda 57: json/toml/yaml por
                    os.path.join(ws, "ios",
                                 "project.yml").casefold(),
                    os.path.join(
                        ws, ".github/workflows",
                        "ios.yml").casefold(),
                    os.path.join(
                        ws, "audit/solucion-total",
                        "nativeaot-ci.yml").casefold(),
                    os.path.join(
                        ws, "ios/PeanutsIOS",
                        "catalogo.json").casefold(),
                    os.path.join(
                        ws, "ios/PeanutsIOS",
                        "interruptores.json").casefold(),
                    os.path.join(
                        ws, "ios/PeanutsIOS",
                        "root_keys.toml").casefold(),
                    os.path.join(
                        ws, "engine/kits/trust",
                        "root_keys.toml").casefold()):
            errores.append(f"configuración auto-importada en ancestro: {actual}/{nombre}")
    if os.path.lexists(os.path.join(
            actual, ".config", "dotnet-tools.json")):
        errores.append(
            "configuración auto-importada en ancestro: "
            f"{actual}/.config/dotnet-tools.json")
    # Ronda 54: mvn busca .mvn/ hacia arriba igual
    for _anidado in (".mvn/maven.config",
                     ".mvn/jvm.config",
                     ".mvn/extensions.xml",
                     ".mvn/wrapper/"
                     "maven-wrapper.properties",
                     ".bundle/config",
                     "gradle/wrapper/gradle-wrapper.properties",
                     # Ronda 57: anidados que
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
                     # Ronda 59: hooks buildkite/
                     ".buildkite/hooks/pre-command",
                     ".githooks/pre-commit"):
        if os.path.lexists(os.path.join(
                actual, *_anidado.split("/"))):
            errores.append(
                "configuración auto-importada en "
                f"ancestro: {actual}/{_anidado}")
    # Ronda 60: carpetas CI/editor de ancestro.
    for _dir in (".husky", ".storybook", ".idea",
                 ".settings", ".gitlab", ".forgejo",
                 ".gitea", ".teamcity",
                 ".azure-pipelines", ".woodpecker",
                 ".drone", ".circleci",
                 ".devcontainer", ".changeset",
                 ".moon", ".buildkite", ".githooks",
                 ".sourcehut", ".codefresh",
                 ".harness", ".tekton", ".semaphore",
                 ".bitbucket", ".expo", ".eas",
                 ".fastlane", ".tuist", ".mint",
                 ".carthage", ".nx", ".turbo"):
        if os.path.lexists(os.path.join(actual, _dir)):
            errores.append(
                "configuración auto-importada en "
                f"ancestro: {actual}/{_dir}")
    # Ronda 62: carpetas CI/cache/version-manager de
    if actual.casefold() != hogar_k:
        for _dir in (".swiftpm", ".sccache", ".coursier", ".metals", ".bloop", ".ammonite", ".pub-cache", ".dart_tool", ".metro", ".bazel", ".buckd", ".pants.d", ".kotlin", ".scala-build", ".nuget", ".dotnet", ".paket", ".appveyor", ".travis", ".jenkins", ".argo", ".flux", ".platform", ".ddev", ".lando", ".gitpod", ".idx", ".codesandbox", ".stackblitz", ".volta", ".proto", ".rtx", ".phpenv", ".goenv", ".tfenv", ".gradle", ".cursor", ".windsurf", ".continue", ".vercel", ".netlify", ".firebase", ".supabase", ".wrangler", ".cache", ".local", ".ollama", ".lmstudio", ".comfyui", ".huggingface", ".torch", ".wandb", ".mlflow", ".dvc", ".lerna", ".rush", ".biome", ".eslint", ".prettier", ".stylelint", ".oxlint", ".vite", ".webpack", ".rollup", ".esbuild", ".babel", ".tailwind", ".postcss", *("." + a for a in apps)):
            if os.path.lexists(os.path.join(actual, _dir)):
                errores.append(
                    "configuración auto-importada en "
                    f"ancestro: {actual}/{_dir}")
    if actual.casefold() != hogar_k and not actual.casefold(
            ).endswith("/engine/kits"):
        for cfg in ("config", "config.toml"):
            ruta = os.path.join(actual, ".cargo", cfg)
            if os.path.lexists(ruta):
                errores.append(f"config de cargo en ancestro: {ruta}")
    if actual.casefold() == hogar_k or actual == "/":
        break
    padre = os.path.dirname(actual)
    if padre == actual:
        break
    actual = padre
# Config de usuario (r56: rutas relativas split; suma
for _rel in (
           ".Renviron|.Rprofile|.Xresources|.ansible.cfg|.aria2/aria2.conf|"
           ".aws/credentials|.azure/accessTokens.json|.azure/config|"
           ".bash_profile|.bashrc|.bunfig.toml|.composer/auth.json|"
           ".conan/conan.conf|.conan2/global.conf|.condarc|"
           ".config/NuGet/NuGet.Config|.config/argocd/config|"
           ".config/composer/auth.json|.config/containers/auth.json|"
           ".config/containers/registries.conf|.config/doctl/config.yaml|"
           ".config/fish/config.fish|.config/fontconfig/fonts.conf|"
           ".config/gcloud/application_default_credentials.json|"
           ".config/gcloud/configurations/config_default|"
           ".config/gh/config.yml|.config/gh/hosts.yml|"
           ".config/glab-cli/config.yml|.config/go/env|"
           ".config/helm/repositories.yaml|.config/homebrew/brew.env|"
           ".config/hub|.config/jupyter/jupyter_server_config.py|"
           ".config/mise/config.toml|.config/mpv/mpv.conf|"
           ".config/nvim/init.lua|.config/op/config|"
           ".config/openstack/clouds.yaml|.config/pdm/config.toml|"
           ".config/pip/pip.conf|.config/pypoetry/config.toml|"
           ".config/rclone/rclone.conf|.config/starship.toml|"
           ".config/uv/uv.toml|.config/yt-dlp/config|.curlrc|"
           ".docker/config.json|.emacs|.fetchmailrc|.fly/config.yml|.gdbinit|"
           ".git-credentials|.gnupg/gpg-agent.conf|.gnupg/gpg.conf|"
           ".gradle/init.d|.gradle/init.gradle|.hgrc|.inputrc|"
           ".ipython/profile_default/ipython_config.py|.ivy2/ivysettings.xml|"
           ".julia/config/startup.jl|.kube/config|.lldbinit|.m2/settings.xml|"
           ".msmtprc|.netrc|.nuget/NuGet/NuGet.Config|.oci/config|.octaverc|"
           ".profile|.pydistutils.cfg|.pypirc|.sbt/1.0/global.sbt|"
           ".ssh/config|.subversion/config|"
           ".terraform.d/credentials.tfrc.json|.terraformrc|.tmux.conf|"
           ".vagrant.d/Vagrantfile|.vault-token|.vimrc|.wgetrc|.yarnrc|"
           ".yarnrc.yml|.zshenv|Library/Application Support/pip/pip.conf|"
           ".zshrc|.zprofile|.zlogin|.bash_login|.kshrc|.mkshrc|.cshrc|"
           ".tcshrc|.login|.logout|.editrc|.authinfo|.authinfo.gpg|.rhosts|"
           ".shosts|.forward|.gitconfig|.aws/config|.config/git/config|"
           ".config/git/credentials|.config/git/attributes|"
           ".config/elvish/rc.elv|.config/nushell/config.nu|"
           ".config/nushell/env.nu|.xonshrc|"
           ".config/powershell/Microsoft.PowerShell_profile.ps1|"
           ".ssh/authorized_keys|.ssh/known_hosts|"
           ".config/gcloud/credentials.db|"
           ".config/gcloud/access_tokens.db|"
           # Ronda 58: wget-hsts/gitcookies/known_hosts2/
           ".wget-hsts|.gitcookies|_netrc|.ssh/known_hosts2|"
           ".gnupg/dirmngr.conf|.gnupg/scdaemon.conf|"
           ".m2/settings-security.xml|.gradle/gradle.properties|"
           ".sbt/repositories|.config/helm/registry/config.json|"
           ".config/fly/config.yml|.argocd/config|.hub/config|"
           ".config/tea/config.yml|.config/jj/config.toml|"
           ".jjconfig.toml|.fossil-settings|.config/git/ignore|"
           # Ronda 59: config XDG que las
           ".config/ripgrep/config|.config/bat/config|"
           ".config/clangd/config.yaml|"
           ".config/ccache/ccache.conf|"
           ".config/direnv/direnvrc|.config/hg/hgrc|"
           ".config/containers/containers.conf|"
           ".config/containers/policy.json|"
           ".config/hatch/config.toml|.config/pnpm/rc|"
           ".config/virtualenv/virtualenv.ini|"
           ".config/fd/ignore|.config/aria2/aria2.conf|"
           ".config/curlrc|.config/wget/wget2rc|"
           # Ronda 60: config IA/editor/cloud/DB.
           ".config/codex/config.toml|.codex/config.toml|"
           ".claude/settings.json|.config/claude/settings.json|"
           ".cursor/settings.json|.config/zed/settings.json|"
           ".config/helix/config.toml|.config/kak/kakrc|"
           ".config/micro/settings.json|.nanorc|"
           ".config/nano/nanorc|.emacs.d/init.el|"
           ".config/emacs/init.el|.vim/vimrc|"
           ".config/vim/vimrc|.config/atuin/config.toml|"
           ".psqlrc|.my.cnf|.sqliterc|.duckdbrc|"
           ".config/aws/config|.config/aws/credentials|"
           ".config/azure/config|.config/oci/config|"
           ".config/linode/config|.config/vultr/config|"
           ".config/hetzner/config|.config/scaleway/config|"
           ".config/ovh/config|.aliyun/config|"
           ".config/openai/config|.openai/config|"
           ".config/anthropic/config|.anthropic/config|"
           ".config/gemini/settings.json|.gemini/settings.json|"
           ".config/copilot/config|.copilot/config|"
           ".config/windsurf/settings.json|"
           ".windsurf/settings.json|.aider.conf.yml|"
           ".continue/config.json|.codeium/config|"
           ".tabnine/config|.sourcegraph/config|"
           ".cody/config|.config/railway/config|"
           ".config/render/config|.config/vercel/config|"
           ".config/netlify/config|.config/heroku/config|"
           ".config/supabase/config|.config/firebase/config|"
           ".config/cloudflare/config|.wrangler/config|"
           ".config/gitlab/config|.config/bitbucket/config|"
           ".config/gitea/config|.config/forgejo/config|"
           ".config/poetry/config.toml|.config/rye/config.toml|"
           ".config/pixi/config.toml|.mambarc|.asdfrc|"
           ".tool-versions|.direnvrc|.envrc|"
           # Ronda 61: config bazel/swiftpm/pods/fastlane/sccache.
           ".bazelrc|.config/bazel/bazelrc|.swiftpm/config|"
           ".config/swiftpm/config|.cocoapods/config|"
           ".config/cocoapods/config|.fastlane/config|"
           ".config/fastlane/config|.config/sccache/config|"
           ".config/coursier/config|.coursier/config|"
           ".config/metals/config|.metals/config|"
           ".pub-cache/config|.config/dart/config|"
           ".config/flutter/config|.config/expo/config|"
           ".mise.toml|.config/rtx/config.toml|.rtx.toml|"
           ".proto/config.toml|.config/proto/config.toml|"
           ".volta/hooks/config|.config/volta/config|"
           ".config/turbo/config|.turbo/config|"
           ".config/nx/config|.nx/config|.ollama/config|"
           ".config/ollama/config|.huggingface/token|"
           ".cache/huggingface/token|.wandb/config|"
           ".config/wandb/config|.dvc/config|"
           ".config/biome/config|.biome/config|"
           ".config/eslint/config|.eslint/config|"
           ".config/prettier/config|.prettier/config|"
           ".config/stylelint/config|.stylelint/config|"
           ".config/oxlint/config|.oxlint/config|"
           ".config/vite/config|.vite/config|"
           ".config/webpack/config|.webpack/config|"
           ".config/rollup/config|.rollup/config|"
           ".config/esbuild/config|.esbuild/config|"
           ".config/babel/config|.babel/config|"
           ".config/tailwind/config|.tailwind/config|"
           ".config/postcss/config|.postcss/config|"
           + "|".join(
               f".config/{a}/config|.{a}/config"
               for a in apps) + "|"
           ).rstrip("|").split("|"):
    ruta = os.path.join(hogar, *_rel.split("/"))
    if os.path.lexists(ruta):
        # r305: config preinstalada del runner macos-26:
        # apartarla a RUNNER_TEMP para que ninguna
        # herramienta la lea, en vez de tumbar la CI.
        # Si no se puede apartar, sigue siendo error.
        destino = os.path.join(
            temp, "peanuts-config-apartada",
            *_rel.split("/"))
        try:
            os.makedirs(os.path.dirname(destino),
                        exist_ok=True)
            if os.path.islink(os.path.join(
                    temp, "peanuts-config-apartada")):
                raise OSError("apartada es enlace")
            if os.path.lexists(destino):
                raise OSError("destino ya existe")
            os.rename(ruta, destino)
            print("config de usuario apartada: "
                  f"{ruta} -> {destino}")
        except OSError as _e305:
            errores.append(
                f"config de usuario presente: {ruta} "
                f"(no apartable: {_e305})")
ruta_rustup = os.path.join(hogar, ".rustup", "settings.toml")
if os.path.lexists(ruta_rustup):
    ajustes = _leer_config(ruta_rustup)  # r122-5
    if ajustes is None:
        ajustes = "[overrides]\nx = 1"
    en_overrides = False
    for linea in ajustes.splitlines():
        pelada = linea.strip().casefold()
        if pelada.startswith("["):
            en_overrides = pelada.startswith("[overrides")
            continue
        if not pelada or pelada.startswith("#"):
            continue
        if en_overrides or (pelada.startswith("overrides")
                            and pelada.rstrip() not in (
                                "overrides = {}",
                                "overrides={}")):
            errores.append(
                f"override de rustup en {ruta_rustup} "
                "(redirige rustc/cargo de kits a otro "
                "toolchain sin pasar por el entorno)")
            break
gitdir = os.path.join(ws, ".git")
if os.path.islink(gitdir) or not os.path.isdir(gitdir):
    errores.append(".git del workspace no es carpeta real")
else:
    cfg_git = _leer_config(  # r122-5
        os.path.join(gitdir, "config"))
    if cfg_git is None:
        # Antes ilegible = "" (sin clave mala): un config
        # enorme/FIFO/symlink pasaba la guardia sin mirar.
        errores.append(".git/config no afirmable "
                       "(enorme, enlace o no regular)")
        cfg_git = ""
    for linea in cfg_git.splitlines():
        pelada = linea.strip().casefold()
        if pelada.startswith(("[filter", "[credential", "[include",
                              "[url", "[protocol", "[diff",
                              "[merge", "[mergetool",
                              "[difftool", "[sendemail")) or any(
                k in pelada for k in ("fsmonitor", "hookspath",
                                      "sshcommand", "gitproxy",
                                      "attributesfile", "excludesfile",
                                      "insteadof", "external",
                                      "pager", "askpass", "editor",
                                      "worktreeconfig")):
            errores.append(f".git/config con clave que ejecuta o redirige: {linea.strip()}")
for ruta_g in (os.path.join(gitdir, "info", "attributes"),
               os.path.join(gitdir, "objects", "info",
                            "alternates")):
    if os.path.lexists(ruta_g):
        errores.append(f"configuración git plantada: {ruta_g}")
# r306: actions/checkout crea .git/config.worktree legitimo;
ruta_wt = os.path.join(gitdir, "config.worktree")
if os.path.lexists(ruta_wt):
    cfg_wt = _leer_config(ruta_wt)
    if cfg_wt is None:
        errores.append(".git/config.worktree no afirmable "
                       "(enorme, enlace o no regular)")
    else:
        for linea in cfg_wt.splitlines():
            pelada = linea.strip().casefold()
            if pelada.startswith(("[filter", "[credential",
                                  "[include", "[url",
                                  "[protocol", "[diff",
                                  "[merge", "[mergetool",
                                  "[difftool",
                                  "[sendemail")) or any(
                    k in pelada for k in (
                        "fsmonitor", "hookspath",
                        "sshcommand", "gitproxy",
                        "attributesfile", "excludesfile",
                        "insteadof", "external", "pager",
                        "askpass", "editor",
                        "worktreeconfig")):
                errores.append(
                    ".git/config.worktree con clave que "
                    f"ejecuta o redirige: {linea.strip()}")
stdlib_g = set(getattr(sys, "stdlib_module_names", ())) | {
    "sitecustomize", "usercustomize"}
if len(stdlib_g) < 100:
    # /usr/bin/python3 de macOS puede ser 3.9, sin
    import sysconfig
    ruta_stdlib = sysconfig.get_path("stdlib")
    try:
        entradas_stdlib = os.listdir(ruta_stdlib)
    except OSError:
        entradas_stdlib = []
    for nombre in entradas_stdlib:
        if nombre.endswith(".py"):
            stdlib_g.add(nombre[:-3])
        elif os.path.isfile(os.path.join(
                ruta_stdlib, nombre, "__init__.py")):
            stdlib_g.add(nombre)
stdlib_baja = {n.casefold() for n in stdlib_g}
# Ronda 51: tools/tests es el start dir de unittest
for carpeta in (ws, ws + "/ios", ws + "/tools",
                ws + "/tools/tests",
                ws + "/engine/apple/tools", ws + "/engine/kits",
                ws + "/engine/traductor"):
    if not os.path.isdir(carpeta):
        continue
    for nombre in os.listdir(carpeta):
        baja = nombre.casefold()
        base = baja.split(".")[0]
        ruta_s = os.path.join(carpeta, nombre)
        if base in stdlib_baja and (
                baja == base + ".py"
                or (baja.startswith(base + ".")
                    and baja.endswith((".so", ".pyd")))
                or (os.path.isdir(ruta_s) and any(
                    e.casefold() == "__init__.py"
                    for e in os.listdir(ruta_s)))):
            errores.append(f"sombra de la stdlib plantada tras el checkout: {carpeta}/{nombre}")
for nombre in os.listdir(temp):
    ruta_t = os.path.join(temp, nombre)
    if os.path.islink(ruta_t) or not (os.path.isfile(ruta_t) or os.path.isdir(ruta_t)):
        errores.append(f"enlace/especial plantado en RUNNER_TEMP: {nombre}")
for carpeta in (ws, ws + "/ios", ws + "/tools", ws + "/tools/tests", ws + "/engine/apple/tools", ws + "/engine/kits", ws + "/engine/traductor"):
    for nombre in os.listdir(carpeta) if os.path.isdir(carpeta) else ():
        # Caja (ronda 39): la ruta de caché que construye
        if nombre.casefold() == "__pycache__" or \
                nombre.casefold().endswith(".pyc"):
            errores.append(f"bytecode plantado junto a fuentes: {carpeta}/{nombre}")
for nombre in ("build.log", "linkmap.txt"):
    ruta_l = os.path.join(ws, nombre)
    if os.path.lexists(ruta_l) and (
            os.path.islink(ruta_l)
            or not os.path.isfile(ruta_l)):
        errores.append(f"{nombre} es enlace plantado (tee/upload lo siguen) o no regular (FIFO/carpeta cuelga tee)")
for e in errores[:100]:  # r122-4
    print("ERROR:", e)
if errores.total > 100:
    print(f"ERROR: ... y {errores.total - 100} "
          f"errores mas (total {errores.total})")
if not errores:
    print("PATH normalizado, ancestros sin auto-imports y "
          ".git/config limpio OK")
sys.exit(1 if errores else 0)
PYEOF
}
if [ -n "$GUARDIA_LOG" ]; then
  guardia_path 2>&1 | tee -a "$GUARDIA_LOG" || exit 1
else
  guardia_path || exit 1
fi
unset -f guardia_path
unset PEANUTS_PATH_ORIGINAL
for T in $GUARDIA_HERRAMIENTAS; do
  R=$(command -v "$T" || true)
  case "$R" in "$GITHUB_WORKSPACE"/*|"$RUNNER_TEMP"/*|/tmp/*|/private/tmp/*|"")
    echo "ERROR: herramienta $T resuelve a $R" | tee -a "${GUARDIA_LOG:-build.log}"; exit 1;; esac
done
case "${CARGO_HOME:-}" in ''|"$HOME"/.cargo) ;; *) echo "ERROR: CARGO_HOME=$CARGO_HOME != $HOME/.cargo (config/credenciales cargo plantadas)"; exit 1;; esac
case "${RUSTUP_HOME:-}" in ''|"$HOME"/.rustup) ;; *) echo "ERROR: RUSTUP_HOME=$RUSTUP_HOME != $HOME/.rustup (toolchain plantado)"; exit 1;; esac
case "${DOTNET_ROOT:-}" in ''|"$HOME"/.dotnet|/usr/local/share/dotnet|/opt/homebrew/share/dotnet|/opt/homebrew/opt/dotnet/libexec) ;; *) echo "ERROR: DOTNET_ROOT=$DOTNET_ROOT fuera de las rutas de instalación conocidas (redirige dotnet)"; exit 1;; esac
# r308: runner trae DOTNET_MULTILEVEL_LOOKUP; afirmar 0 (solo
# típicos del runner: neutralizar (unset), no confiar.
case "${DOTNET_MULTILEVEL_LOOKUP:-}" in ''|0) ;; *) echo "ERROR: DOTNET_MULTILEVEL_LOOKUP=$DOTNET_MULTILEVEL_LOOKUP != 0"; exit 1;; esac
export DOTNET_MULTILEVEL_LOOKUP=0
for V in DOTNET_CLI_TELEMETRY_OPTOUT DOTNET_NOLOGO DOTNET_SKIP_FIRST_TIME_EXPERIENCE HOMEBREW_NO_AUTO_UPDATE HOMEBREW_NO_ANALYTICS; do case "${!V:-}" in ''|1) ;; *) echo "ERROR: $V=${!V} != 1"; exit 1;; esac; done; unset V
unset HOMEBREW_PREFIX HOMEBREW_CELLAR HOMEBREW_REPOSITORY POWERSHELL_DISTRIBUTION_CHANNEL VCPKG_INSTALLATION_ROOT PIPX_HOME PIPX_BIN_DIR GRADLE_HOME DEVELOPER_DIR XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME AZURE_EXTENSION_DIR CONDA CONDA_PREFIX CONDA_DEFAULT_ENV PYTHON_ROOT_DIR Python_ROOT_DIR NODE_PATH NODE_OPTIONS JAVA_HOME JDK_HOME JRE_HOME M2_HOME MAVEN_HOME ANT_HOME ANDROID_HOME ANDROID_SDK_ROOT ANDROID_NDK_HOME ANDROID_NDK_ROOT GOROOT GOPATH SWIFTLY_HOME_DIR RUSTUP_TOOLCHAIN CARGO_TARGET_DIR
# r309: env del runner neutralizados (ENABLE_RUNNER_TRACING)
for V in $(compgen -e); do case "$V" in
DOTNET_ROOT|DOTNET_MULTILEVEL_LOOKUP|DOTNET_CLI_TELEMETRY_OPTOUT|DOTNET_NOLOGO|DOTNET_SKIP_FIRST_TIME_EXPERIENCE|HOMEBREW_NO_*) ;;
ENABLE_RUNNER_*|RUNNER_DEBUG|ACTIONS_*_DEBUG|ACTIONS_RUNTIME_*|ACTIONS_ID_TOKEN_*|Image*|AGENT_*|HOMEBREW_*|JAVA_HOME_*|ANDROID_*|XCODE_*_DEVELOPER_DIR|SELENIUM_*|VCPKG_*|AZURE_*|CONDA_*|PIPX_*|GRADLE_*|SWIFTLY_*|DOTNET_*|NODE_*|POWERSHELL_*) unset "$V";;
esac; done; unset V
# IPHONEOS_DEPLOYMENT_TARGET por valor (ronda 41): el patrón
case "${IPHONEOS_DEPLOYMENT_TARGET:-}" in ''|26.0) ;; *) echo "ERROR: IPHONEOS_DEPLOYMENT_TARGET=$IPHONEOS_DEPLOYMENT_TARGET != 26.0 (pisa el minos afirmado)"; exit 1;; esac
# r114-1: los pines de entorno del workflow (preparar
# _pines_run) no se afirmaban por valor aqui: LC_ALL estaba
# exento con cualquier valor y LANG/SHELL/TZ/LANGUAGE ni se
# miraban, asi que un env de paso podia cambiar locale
# (sort/grep -i), shell de herramientas o zona horaria con
# la guardia verde. Y al reves: BASH_ENV="" fijado por el
case "${BASH_ENV:-}" in '') ;; *) echo "ERROR: BASH_ENV=$BASH_ENV != vacio (bash lo carga al arrancar cada paso)"; exit 1;; esac
case "${LANG:-}" in ''|en_US.UTF-8) ;; *) echo "ERROR: LANG=$LANG != en_US.UTF-8 (locale no fijado)"; exit 1;; esac
case "${LC_ALL:-}" in ''|en_US.UTF-8) ;; *) echo "ERROR: LC_ALL=$LC_ALL != en_US.UTF-8 (locale no fijado)"; exit 1;; esac
case "${SHELL:-}" in ''|/bin/bash) ;; *) echo "ERROR: SHELL=$SHELL != /bin/bash (shell de herramientas no fijada)"; exit 1;; esac
case "${TZ:-}" in ''|UTC) ;; *) echo "ERROR: TZ=$TZ != UTC (zona horaria no fijada)"; exit 1;; esac
case "${LANGUAGE:-}" in '') ;; *) echo "ERROR: LANGUAGE=$LANGUAGE != vacio (idioma gettext no fijado)"; exit 1;; esac
for O in ${BASHOPTS//:/ }; do case "$O" in checkwinsize|cmdhist|complete_fullquote|extquote|force_fignore|hostcomplete|interactive_comments|progcomp|promptvars|sourcepath) ;; *) echo "ERROR: BASHOPTS $O"; exit 1;; esac; done
for O in ${SHELLOPTS//:/ }; do case "$O" in braceexpand|hashall|interactive-comments|errexit|pipefail) ;; *) echo "ERROR: SHELLOPTS $O"; exit 1;; esac; done
unset O
for V in ENV ZDOTDIR CC CXX CPPFLAGS CFLAGS CXXFLAGS LDFLAGS RUSTFLAGS TOOLCHAINS SDKROOT CODESIGN_ALLOCATE MAKEFLAGS MFLAGS ZIPOPT REQUESTS_CA_BUNDLE http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY all_proxy MSBuildSDKsPath SelfContained OptimizationPreference CDPATH GLOBIGNORE POSIXLY_CORRECT BASH_COMPAT CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH MAGIC RUSTDOCFLAGS NUGET_PACKAGES DM_TABLES_STORE SOURCE_DATE_EPOCH PostBuildEvent PreBuildEvent MSBuildExtensionsPath NUGET_HTTP_CACHE_PATH NUGET_FALLBACK_PACKAGES CONFIG_SITE PKG_CONFIG AR RANLIB LD NM STRIP LIBTOOL GNUMAKEFLAGS UNZIP ZIPINFO GZIP DESTDIR MAKEOVERRIDES VIRTUAL_ENV __PYVENV_LAUNCHER__ ARFLAGS RANLIBFLAGS NVCC OBJCFLAGS OBJCXXFLAGS ASMFLAGS RCFLAGS FFLAGS FCFLAGS TEMP TMP TEMPDIR MAKELEVEL MAKEFILES AS ASFLAGS LDLIBS LOADLIBES LFLAGS YFLAGS PFLAGS RFLAGS GFLAGS RM YACC LEX FC CO GET LINT MAKEINFO TEXI2DVI CONFIG_SHELL SSLKEYLOGFILE XCODE_XCCONFIG_FILE AWKPATH AWKLIBPATH XZ_OPT XZ_DEFAULTS BZIP2 BZIP COPYFILE_DISABLE COPYFILE_EXTENDED_ATTRIBUTES_DISABLE NETRC GNUPGHOME LESSOPEN LESSCLOSE PAGER MANPAGER EDITOR VISUAL JAVA_TOOL_OPTIONS _JAVA_OPTIONS JDK_JAVA_OPTIONS ACTIONS_ALLOW_UNSECURE_COMMANDS $GUARDIA_EXTRA; do
  if [ -n "${!V+x}" ]; then
    if [ -n "$GUARDIA_LOG" ]; then echo "ERROR: $V en el entorno $GUARDIA_MSG" | tee -a "$GUARDIA_LOG"; else echo "ERROR: $V en el entorno $GUARDIA_MSG"; fi; exit 1
  fi
done
shopt -s nocasematch
for V in $(compgen -e); do
  case "$V" in DOTNET_ROOT|DOTNET_MULTILEVEL_LOOKUP|DOTNET_CLI_TELEMETRY_OPTOUT|DOTNET_NOLOGO|DOTNET_SKIP_FIRST_TIME_EXPERIENCE|CARGO_HOME|RUSTUP_HOME|HOMEBREW_NO_AUTO_UPDATE|HOMEBREW_NO_ANALYTICS|LC_ALL|IPHONEOS_DEPLOYMENT_TARGET|BASH_ENV|BASHOPTS|SHELLOPTS) continue;; esac
  case "$V" in DOTNET_*|CARGO_*|RUSTUP_*|RUSTC_*|CMAKE_*|GIT_*|PYTHON*|HOMEBREW_*|OPENSSL_*|NODE_*|PERL*|RUBY*|DYLD_*|LD_*|XDG_*|LC_*|SSL_*|CURL_*|WGET*|NuGet*|MSBUILD*|Ilc*|Restore*|CustomBefore*|CustomAfter*|Configuration|Platform|OutDir|LangVersion|Nullable|Optimize|Deterministic|PathMap|ContinuousIntegrationBuild|TreatWarningsAsErrors|NoWarn|PeanutsSrc|RyuSrc|AppleMinOSVersion|Publish*|Trim*|UseAppHost|Invariant*|ServerGarbageCollection|TieredCompilation|ReadyToRun*|CC_*|CXX_*|CFLAGS_*|CXXFLAGS_*|CPPFLAGS_*|LDFLAGS_*|OBJCFLAGS_*|OBJCXXFLAGS_*|PIP_*|AR_*|RANLIB_*|CRATE_CC_*|BINDGEN_*|LIBCLANG_PATH|PKG_CONFIG_*|RUSTC|RUSTDOC|CARGO|CPP|CROSS_COMPILE|COMPILER_PATH|SYSROOT|ARCHFLAGS|DEVELOPER_*|TOOLCHAIN_*|DT_*|*_DEPLOYMENT_TARGET|LLVM_*|CLANG_*|SWIFT_*|ASAN_*|UBSAN_*|TSAN_*|LSAN_*|MSAN_*|FTP_*|DotNetRoot|Linker*|Native*|Target*|Runtime*|Assembly*|Package*|Source*|Repository*|Enable*|Generate*|Append*|Embed*|Define*|Debug*|Warning*|Analysis*|CodeAnalysis*|NETCore*|SupportedOS*|EventSource*|Metadata*|StackTrace*|Autorelease*|Interop*|AotCompilerPath|CrossCompile*|ObjCopy*|Strip*|Symbol*|COMPlus_*|COREHOST_*|CORECLR_*|CCACHE_*|SCCACHE_*|DISTCC_*|TAR_*|ICECC_*|Project*|Import*|Csc*|Vbc*|Fsc*|ResGen*|SGen*|Microsoft*|Roslyn*|Artifacts*|Include*|Exclude*|Sign*|Default*|Output*|Additional*|Allow*|Framework*|Known*|Bundled*|Mono*|Workload*|UseSharedCompilation|UseArtifactsOutput|UseSystemResourceKeys|IsPublishable|IsPackable|StartupObject|DocumentationFile|CompilerResponseFile|ALToolPath|LCToolPath|Win32Resource|DelaySign|PublicSign|Features|RunAnalyzers|RunAnalyzersDuringBuild|*DependsOn|Skip*|Disable*|Sdk*|Global*|Emit*|Produce*|Reference*|FSharp*|Implicit*|CentralPackage*|GCC_*|SWIFTPM_*|UseWPF|UseWindowsForms|UseMaui|UseDefaultManifest|RunPostBuildEvent|RunPreBuildEvent|SearchPaths|LockFilePath|ContentTargetFolders|BuildOutputTargetFolder|TreatWarningsNotAsErrors|SpecificWarningsAsErrors|VSToolsPath|VsInstallRoot|DevEnvDir|ExtensionSdkDir|CheckEolWorkloads|OBJC_*|NSZombie*|NSDebug*|CFLog*|INPUT_*|STATE_*|BUNDLE_*|BUNDLER_*|Malloc*|MTL_*|METAL_*|NSUnbufferedIO|NSDeallocateZombies|NSHangOnUncaughtException|CFFIXED_USER_HOME|CFPREFERENCES_*|CFNETWORK_*|HOST_*|ASMFLAGS_*|ASFLAGS_*|FFLAGS_*|FCFLAGS_*|RCFLAGS_*|UV_*|NPM_CONFIG_*|YARN_*|PNPM_*|COREPACK_*|GOFLAGS|GOPROXY|GOSUMDB|GOPRIVATE|GONOSUMDB|GONOSUMCHECK|GO111MODULE|GOCACHE|GOMODCACHE|CONAN_*|VCPKG_*|MESON_*|NINJA_*|BAZEL_*|GRADLE_*|DOCKER_*|BUILDKIT_*|AWS_*|AZURE_*|GOOGLE_*|GCP_*|SSH_*|GPG_*|KRB5_*|TZDIR|RES_OPTIONS|HOSTALIASES|TERMINFO|TERMCAP|HOST|OUT_DIR|OPT_LEVEL|PROFILE|NUM_JOBS|DEP_*|MAKE|CTEST_*|CPACK_*|POETRY_*|PDM_*|DENO_*|BUN_*|MAVEN_OPTS|MAVEN_ARGS|MAVEN_CONFIG|ANT_OPTS|LESS|MORE|MANOPT|KUBECONFIG|GOENV|GOTOOLCHAIN|GOWORK|GOTMPDIR|JAVA_OPTS|CLASSPATH|BISON|FLEX|READELF|ADDR2LINE|OBJC|OBJCXX|F77|M2C|PC|INSTALL_PROGRAM|INSTALL_DATA|TERMINFO_DIRS|LESSKEY|MANPATH|GH_CONFIG_DIR|GH_HOST|LUA_*|TCLLIBPATH|JULIA_*|ANSIBLE_*|TF_*|HELM_*|VAULT_*|KUBECTL_*|CLOUDSDK_*|OCI_*|PODMAN_*|FLY_*|NETLIFY_*|VERCEL_*|SUPABASE_*|HEROKU_*|RAILWAY_*|RENDER_*|DIGITALOCEAN_*|LINODE_*|HCLOUD_*|OPENAI_*|ANTHROPIC_*|HF_*|SUDO_ASKPASS|CGO_*|GOOS|GOARCH|GODEBUG|GOEXPERIMENT|GOBIN|COMPOSER_*|PHPRC|PHP_INI_SCAN_DIR|GROOVY_*|SCALA_*|KOTLIN_*|SBT_*|MILL_*|ERL_*|ELIXIR_*|GHC_*|CABAL_*|STACK_*|OPAM*|OCAML*|NIMBLE_*|CRYSTAL_*|ZIG_*|R_*|OCTAVE_*|MATLAB*|COHERE_*|MISTRAL_*|GROQ_*|TOGETHER_*|REPLICATE_*|OPENROUTER_*|DEEPSEEK_*|XAI_*|GEMINI_*|HUGGINGFACE_*|PULUMI_*|SENTRY_*|DATADOG_*|NEW_RELIC_*|GRAFANA_*|DATABASE_URL|REDIS_URL|MONGODB_*|PGHOST|PGPORT|PGUSER|PGPASSWORD|PGDATABASE|PGSSLMODE|MYSQL_*|SQLITE_*|FFREPORT|MAGICK_*|GREP_OPTIONS|SOCKS_PROXY|RSYNC_PROXY|GNUTLS_*|JAVAC|JAVA|JAR|INSTALL_SCRIPT|TANGLE|WEAVE|CTANGLE|CWEAVE|TEX|PDFTEX|DVIPS|MAKEINDEX|BIBTEX|GFORTRAN|DMD|LDC|GDC|NIM|CRYSTAL|ZIG|CF_*|OS_ACTIVITY_*|OS_LOG_*|LIBDISPATCH_*|PYENV_*|RBENV_*|NODENV_*|JENV_*|ASDF_*|VOLTA_*|FNM_*|MISE_*|DIRENV_*|CONDA_*|MAMBA_*|NIX_*|GUIX_*|SPACK_*|CUDA_*|HIP_*|ROCM_*|VULKAN_*|VK_*|MESA_*|LIBGL_*|EGL_*|SDL_*|QT_*|GTK_*|GDK_*|FONTCONFIG_*|AV_LOG_*|WINE*|PROTON_*|DBUS_*|CLOUDFLARE_*|FASTLY_*|FIREBASE_*|POSTHOG_*|SNOWFLAKE_*|CLICKHOUSE_*|ELASTIC*|OPENSEARCH_*|KAFKA_*|RABBITMQ_*|AMQP_*|ETCD*|CONSUL_*|NOMAD_*|CEREBRAS_*|FIREWORKS_*|PERPLEXITY_*|ELEVENLABS_*|LANGSMITH_*|WANDB_*|MLFLOW_*|TORCH_*|JAX_*|XLA_*|NLSPATH|LOCPATH|INPUTRC|HISTFILE|PROMPT_COMMAND|PS4|RVM_*|SWIFTLY_*|TUIST_*|FASTLANE_*|COCOAPODS_*|CARTHAGE_*|FLUTTER_*|DART_*|PUB_*|MICROMAMBA_*|PIXI_*|HATCH_*|RYE_*|SETUPTOOLS_*|TWINE_*|NVM_*|ZSH_*|FISH_*|POWERSHELL_*|RUST_*|ASPNETCORE_*|SOLUTION_*|SolutionDir|SolutionName|SolutionPath|APPLICATION_*|DIRECTORY_*|MANAGE_*|BASE_*|INTERMEDIATE_*|ROOT_*|EXTRA_*|DMSH_*|OTHER_*|INFOPLIST_*|CODE_SIGN_*|DEVELOPMENT_TEAM|PROVISIONING_*|PRODUCT_*|EXECUTABLE_*|WRAPPER_*|ARCHS|VALID_ARCHS|SUPPORTED_PLATFORMS|EXCLUDED_ARCHS|ONLY_ACTIVE_ARCH|*_SEARCH_PATHS|ASSETCATALOG_*|*_FOLDER_PATH|DERIVED_*|BUILT_PRODUCTS_DIR|OBJROOT|SYMROOT|DSTROOT|SRCROOT|TEMP_DIR|BUILD_DIR|CONFIGURATION_*|PLATFORM_*|SDK_*|GO386|GOARM|GOAMD64|GOMIPS*|GOPPC64|GORISCV64|GOWASM|GOMAXPROCS|GOMEMLIMIT|GOGC|GOTRACEBACK|GOCOVERDIR|GOFIPS140|GOHOSTOS|GOHOSTARCH|UseRIDGraph|UseNuGet*|UseLockFile|UsePackageDownload|UseReferenceAssembly|UseCentralPackage*|KRB5CCNAME|TCL_*|TK_*|NSAutorelease*|SANITIZER_*|NO_PROXY|INFOPATH|FORCE_COLOR|CLICOLOR*|NO_COLOR|COLORTERM|CHROME_*|CHROMIUM_*|ELECTRON_*|VSCODE_*|PLAYWRIGHT_*|PUPPETEER_*|CYPRESS_*|EXECIGNORE|BASH_LOADABLES_PATH|GOAUTH|GOCACHEPROG|GOVCS|GOINSECURE|GOTELEMETRY*|SDKMAN_*|MINT_*|PACKER_*|RSYNC_CONNECT_PROG|BROWSER|JDK_HOME|JRE_HOME|MAVEN_HOME|ANT_HOME|M2_HOME|OMP_*|KMP_*|GIO_*|ANGLE_*|MVK_*|OPENCL_*|OCL_*|__CF_USER_TEXT_ENCODING|NSShow*|BREW_*|PIPENV_*|VIRTUALENV_*|WORKON_HOME|FPATH|PSModulePath|ASKPASS|LOCALDOMAIN|SSLEAY_CONF|ZSTD_*|LZ4_*|MAKE_TERMOUT|MAKE_TERMERR|MATCH_*|GYM_*|SCAN_*|PILOT_*|DELIVER_*|CERT_*|SIGH_*|SNAP_*|FRAMEIT_*|PRECHECK_*|DANGER_*|SONAR_*|CODECOV_*|CHEF_*|PUPPET_*|SALT_*|VAGRANT_*|BUILDAH_*|SKOPEO_*|GITLAB_*|CIRCLE_*|TRAVIS_*|JENKINS_*|BUILDKITE_*|DRONE_*|TEAMCITY_*|TRANSFORMERS_*|TOKENIZERS_*|MKL_*|OPENBLAS_*|SCUDO_OPTIONS|HWASAN_*|DFSAN_*|G_SLICE|G_DEBUG|PANGO_*|CAIRO_*|DISPLAY|XAUTHORITY|RUSTFMT|CLIPPY_*|MIRI_*|PHP_*|SWIFTC|CLANG|GCC|METAL|METALLIB|OTOOL|LIPO|DSYMUTIL|CODESIGN|PLUTIL|DITTO|XCRUN|XCODEBUILD|GPERF|RPCGEN|MIG|REZ|DOCC|TAPI|LLDB|OBJCOPY|SIZE|STRINGS|OBJDUMP|INSTALL|PREFIX|LIBDIR|INCLUDEDIR|BINDIR|MANDIR|DATADIR|SYSCONFDIR|SBINDIR|LIBEXECDIR|LINTFLAGS|COFLAGS|SCCSFLAGS|GETFLAGS|GH_TOKEN|GH_ENTERPRISE_TOKEN|GITHUB_TOKEN|GITHUB_ENTERPRISE_TOKEN|ACTIONS_ID_TOKEN_REQUEST_URL|ACTIONS_ID_TOKEN_REQUEST_TOKEN|IPHONEOS_*|TVOS_*|WATCHOS_*|VISIONOS_*|XROS_*|MACOSX_*|SWIFT|CMAKE|NINJA|MESON|BAZEL|GRADLE|MVN|ANT|SBT|GO|NODE|NPM|YARN|PNPM|BUN|DENO|GEM|POD|BREW|JQ|FFMPEG|SQLITE3|XCODEGEN|CARTHAGE|FASTLANE|TUIST|MINT|CURL|WGET|GIT|DOCKER|PODMAN|KUBECTL|HELM|TERRAFORM|ANSIBLE|VAULT|OPENSSL|GPG|SSH|RSYNC|DOTNET|MSBUILD|BASH|SH|ZSH|FISH|KSH|CSH|TCSH|NU|ELVISH|XONSH|TAR|ZIP|KOTLINC|HOSTCC|HOSTCXX|IFS|BASH_ENV|SHELLOPTS|BASHOPTS|PS1|PS2|GEM_HOME|GEM_PATH|XCODEGEN_*|__XPC_DYLD_*|ACTIONS_RUNTIME_TOKEN|GUNZIP|BUNZIP2|UNXZ|GTAR|GNUTAR|CPIO|PAX|BASH_XTRACEFD|PS0|GEMRC|JVM_OPTS|BUILDCACHE_*|XCCACHE_*|XCODE_INSTALL_*|XCODES_*|PS3|HGRCPATH|PSQLRC|UNZIPOPT|ANT_ARGS|PIPX_*|TURBO_*|NX_*|LERNA_*|RUSH_*|WRANGLER_*|GCLOUD_*|DOCTL_*|FLYCTL_*|SWIFTFORMAT_*|SWIFTLINT_*|SWIFTGEN_*|MOCKOLO_*|PERIPHERY_*|XCPRETTY_*|XCBEAUTIFY_*|MONGO_*|REDIS_*|FCEDIT|HGEDITOR|SVN_EDITOR|GREP_COLOR|GREP_COLORS|MODULEPATH|BIOME_*|ESLINT_*|PRETTIER_*|STYLELINT_*|OXLINT_*|VITE_*|WEBPACK_*|ROLLUP_*|ESBUILD_*|BABEL_*|TAILWIND_*|POSTCSS_*|DAGGER_*|EARTHLY_*|SKAFFOLD_*|TILT_*|SHELLCHECK_*|HADOLINT_*|ACTIONLINT_*|GITLEAKS_*|SEMGREP_*|CODEQL_*|BUF_*|PRISMA_*|SUDO_EDITOR|SELECTED_EDITOR|SYSTEMD_PAGER|DELTA_PAGER|BAT_PAGER|GH_PAGER|GLAB_PAGER|PSQL_PAGER|VIMINIT|EXINIT|MYVIMRC|GVIMINIT|EMACSLOADPATH|SSH_ASKPASS|SSH_ASKPASS_REQUIRE|GPG_TTY|PINENTRY_USER_DATA|ICEAUTHORITY|KRB5_CONFIG|RANDFILE|CURL_HOME|WGETRC|LESSCHARSET|PYTHONSTARTUP|PYTHONBREAKPOINT|RUBYOPT|MPV_HOME|LESSHISTFILE|LESSEDIT|LESSSECURE|REDISCLI_HISTFILE|CVSEDITOR|SVN_DIFF|CVS_RSH|CVSROOT|RCSINIT|DIFF_EXTERNAL|FZF_DEFAULT_OPTS|FZF_DEFAULT_COMMAND|SKIM_DEFAULT_OPTIONS|HELIX_RUNTIME|PSQL_HISTORY|IRBRC|PRYRC|HISTCONTROL|HISTSIZE|HISTFILESIZE|SAVEHIST|FIGNORE|MAILCHECK|TIMEFORMAT|COMP_WORDBREAKS|HISTIGNORE|HISTTIMEFORMAT|GDBHISTFILE|PGPASSFILE|REDISCLI_AUTH|LLDB_DEBUGSERVER_PATH|XCODE_DEFAULT_TOOLCHAIN|WAYLAND_DISPLAY|IPYTHONDIR|JUPYTER_CONFIG_DIR|JUPYTER_DATA_DIR|MPLCONFIGDIR|NUMBA_CACHE_DIR|GOPATH|SCREENRC|TMUX_TMPDIR|BYOBU_CONFIG_DIR|PASSWORD_STORE_DIR|MINIKUBE_HOME|STARSHIP_CONFIG|ZELLIJ_CONFIG_DIR|WEZTERM_CONFIG_FILE|KITTY_CONFIG_DIRECTORY|ATUIN_CONFIG_DIR|ALACRITTY_*|GHOSTTY_*|FOOT_*|CONTOUR_*|WARP_*|TABBY_*|HYPER_*|ITERM_*|NVIM_*|NEOVIM_*|KITTY_*|WEZTERM_*|ZELLIJ_*|STARSHIP_*|ATUIN_*|EMACS_*|HELIX_*|TMUX_*|BYOBU_*|ZED_*|OHMYZSH_*|PREZTO_*|ANTIGEN_*|ZINIT_*|FISHER_*|POWERLEVEL9K_*|SPACESHIP_*|LIQUIDPROMPT_*|BASH_IT_*|CODEWHISPERER_*|ZOXIDE_*|MCFLY_*|HSTR_*|BROOT_*|YAZI_*|NNN_*|EZA_*|LAZYGIT_*|DUF_*|DUST_*|BTM_*|GLANCES_*|BANDWHICH_*|GREX_*|XPLR_*|RANGER_*|VIFM_*|PUEUE_*|FZF_*|BAT_*|DELTA_*|RIPGREP_*|LF_*|JQ_*|FD_*|SKIM_*|PROCS_*|GUM_*|CHOOSE_*|PASTEL_*|GOPING_*|TRIPPY_*|CURLIE_*|HTTPPIE_*|NAVI_*|XH_*)
    echo "ERROR: $V en el entorno pisa herramientas/compilacion por patron" | tee -a "${GUARDIA_LOG:-build.log}"; exit 1;;
  esac
  for A in $APPS_GUARDIA; do
    case "$V" in ${A}_*) echo "ERROR: $V en el entorno pisa herramientas/compilacion por patron" | tee -a "${GUARDIA_LOG:-build.log}"; exit 1;; esac
  done
done
shopt -u nocasematch
printf '[safe]\n\tdirectory = %s\n[core]\n\tattributesFile = /dev/null\n\texcludesFile = /dev/null\n\thooksPath = /dev/null\n\tfsmonitor = false\n' "$GITHUB_WORKSPACE" > "$RUNNER_TEMP/gitconfig-global" || exit 1
export GIT_CONFIG_GLOBAL="$RUNNER_TEMP/gitconfig-global" GIT_CONFIG_SYSTEM=/dev/null PYTHONNOUSERSITE=1 PYTHONDONTWRITEBYTECODE=1
python3() { command python3 -S "$@"; }
barrido_xcode() {
  shopt -s nocasematch
  for V in $(compgen -e); do
    case "$V" in INFOPLIST_*|OTHER_*|*_SEARCH_PATHS|SWIFT_*|CLANG_*|GCC_*|LD_*|MTL_*|ASSETCATALOG_*|PRODUCT_*|EXECUTABLE_*|MACH_O_*|GENERATE_*|ENABLE_*|DEPLOYMENT_*|STRIP_*|DEAD_CODE_*|SUPPORTED_*|IPHONEOS_*|MARKETING_*|CURRENT_*|FRAMEWORK_*|LIBRARY_*|HEADER_*|SDKROOT|ARCHS|CONFIGURATION|SRCROOT|BUILT_PRODUCTS_DIR|WRAPPER_*|TOOLCHAINS|CC|CXX|AR|LD|RANLIB|LIBTOOL|STRIP|MODULEMAP_*|HEADERMAP_*|SYMROOT|OBJROOT|DSTROOT|CONFIGURATION_*|INSTALL_*|EMBEDDED_*|DYLIB_*|VALIDATE_*|BUNDLE_*|METAL_*|ACTOOL_*|IBC_*|XIB_*|STORYBOARD_*|PRELINK_*|LOCALIZATION_*|KNOWN_REGIONS|ARCHS_*|PLATFORM_*|SDK_*|DERIVED_*|TEMP_*|PRECOMPILED_PREFIX_HEADER|APPLY_RULES_*|UNIFDEF_*|PROVISIONING_PROFILE*|ENTITLEMENTS_*|RESOURCES_*|PRECOMPS_*|DEBUG_*|DWARF_*|BUILD_*|PROJECT_*|FULL_PRODUCT_NAME|SHARED_*|PUBLIC_*|PRIVATE_*|PLIST_*|EFFECTIVE_*|*_DEPLOYMENT_TARGET|SUPPORTS_*|LLVM_*|LINKER_*|MERGEABLE_*|REEXPORTED_*|TAPI_*|BITCODE_*|SANITIZE_*|ANALYZER_*|WARNING_*|TREAT_WARNINGS_AS_ERRORS*|INDEX_*|ALWAYS_*|OBJC_*|ASM_*|DOCUMENTATION_*|DOCC_*|EXCLUDED_*|INCLUDED_*|DT_*|ADDITIONAL_*|*_FOLDER_PATH|XCSTRINGS_*|COREML_*|RUNTIME_*|ALTERNATE_*|TARGETNAME|PROJECT|CPP|NM|DSYMUTIL|LIPO|OTOOL|LEX|YACC|MIG|REZ|LOCALIZED_*|RESOURCE_*|DERIVE_*|THINNING_*|VARIANT_*|FILTER_*|XCODE_XCCONFIG_FILE|MAKE|CODESIGN|DITTO|PLUTIL|PBXCOPY|COPYSTRIP|ALTOOL|ACTOOL|IBC|AS|AWK|BC|CHMOD|CHOWN|CMP|CP|ECHO|ED|FLEX|GDB|GM4|GREP|GZIP|INSTALL|JAVAC|LDPLUSPLUS|LN|M4|MKDIR|RM|RPCGEN|SED|TAR|UNZIP|ZIP|APPLELINKER|CCACHE|VERSION_*|MAKE_MERGEABLE|MERGE_*|KEEP_*|PRESERVE_*|SEPARATE_*|IB_*|IBTOOL|INTENTS_*|IS_*|TEST_*|SYSTEM_*|SWIFTC|CLANG|GCC|METAL|METALLIB|DOCC|TAPI|LEX_*|MIG_*|REZ_*|CODESIGN_*|DSYMUTIL_*|PKGINFO_*|VARIANT|TARGET_*|TARGETED_*|USE_*|USER_*|SKIP_*|MODULE_*|UNEXPORTED_*|EXPORT_*|EMBED_*|COPY_*|CREATE_*|GENERATED_*|INCLUDE_*|LINK_*|TOOLCHAIN_*|APP_*|ASSET_*|COMPILE_*|COMPILER_*|DEFINES_*|FILE_*|IMPLICIT_*|INSTALLHDRS_*|MACOSX_*|OPTIMIZATION_*|PACKAGE_*|PROFILING_*|SCRIPT_*|SOURCE_*|DEVICE_*|UNSTRIPPED_*|OBJECT_*|DEVELOPMENT_*|COMBINE_*|COVERAGE_*|PROFILE_*|STANDARD_*|CHECK_*|CLEAN_*|DEPENDENCY_*|DIAGNOSTIC_*|DISTRIBUTION_*|EXPERIMENTAL_*|EXTENSION_*|GROUP_*|HARDENED_*|INTERNAL_*|KEYCHAIN_*|LAUNCH_*|LEGACY_*|LOCAL_*|MAIN_*|MANIFEST_*|ON_DEMAND_*|OPENMP_*|OVERRIDE_*|PARENT_*|PATH_*|PER_*|PREPROCESSOR_*|PRIORITY_*|RECOMMENDED_*|REGISTER_*|RELOCATABLE_*|REMOVE_*|REQUIRED_*|RESOLVE_*|RUN_*|SEARCH_*|SETTING_*|SHOW_*|SIGNING_*|SIMULATOR_*|STATIC_*|STRICT_*|SYMBOL_*|THUMB_*|TOOL_*|TYPE_*|UPLOAD_*|VALID_*|VERBOSE_*|VERIFY_*|VISIBLE_*|XPC_*|ZERO_*|BISON|GPERF|XCRUN|XCODEBUILD|SWIFT|STRINGS|SIZE|OBJDUMP|ALLOW_*|API_*|DEFAULT_*|EAGER_*|KERNEL_*|OPTIMIZE_*|OUTPUT_*|TVOS_*|WATCHOS_*|VISIONOS_*|XROS_*|VERSIONING_*|AD_HOC_CODE_SIGNING_ALLOWED|LLDB|PYTHON|PERL|RUBY|JAVA|JAR|OBJCOPY|READELF|ADDR2LINE|OBJC|OBJCXX|ACTION|APPLE_*|ARCHIVE_*|AUTOMATIC_*|BASE_*|CACHE_*|CODEGEN_*|CONDITIONAL_*|CORE_*|CUSTOM_*|DATA_*|DEBUGGER_*|DESTINATION_*|DEVELOPER_*|DISABLE_*|DOCUMENT_*|DYNAMIC_*|EMIT_*|ENVIRONMENT_*|EXPORTED_*|EXTERNAL_*|EXTRA_*|FEATURE_*|FORCE_*|FORMAT_*|FUNCTION_*|GLOBAL_*|HOST_*|ICON_*|IMAGE_*|IMPORT_*|INFO_*|INPUT_*|IOS_*|IPAD_*|IPHONE_*|LANGUAGE_*|LOAD_*|LOCATION_*|LOG_*|MAC_*|MANUAL_*|MEMORY_*|MESSAGE_*|METADATA_*|MODE_*|MODEL_*|NAME_*|NATIVE_*|NETWORK_*|NOTIFICATION_*|ONLY_*|OPEN_*|OPTION_*|ORDER_*|ORGANIZATION_*|OVERLAY_*|PERFORMANCE_*|PLUGIN_*|PREFIX_*|PREVIEW_*|PRIMARY_*|PRIVACY_*|PROCESS_*|PROGRAM_*|PROPERTY_*|PROTOCOL_*|QUERY_*|RELEASE_*|RENDER_*|REQUEST_*|REQUIRE_*|RESOLUTION_*|SolutionDir|SolutionName|SolutionPath|RESPONSE_*|RESTRICTED_*|RESULT_*|SCENE_*|SCHEMA_*|SCREEN_*|SECURITY_*|SELECT_*|SERVER_*|SERVICE_*|SESSION_*|SETUP_*|SIGN_*|SIMULATION_*|SINGLE_*|SIZE_*|SNAPSHOT_*|SOFTWARE_*|SOLUTION_*|SOUND_*|SPACE_*|SPECIAL_*|SPEED_*|STATE_*|STATUS_*|STORAGE_*|STORE_*|STRING_*|STRUCTURE_*|STYLE_*|SUPPORT_*|SURFACE_*|SWITCH_*|SYNC_*|TABLE_*|TASK_*|TEMPLATE_*|TEXT_*|THEME_*|THREAD_*|TIME_*|TITLE_*|TOKEN_*|TOTAL_*|TRACE_*|TRACK_*|TRANSFORM_*|TRANSLATE_*|TREE_*|TRIGGER_*|TRIM_*|UPDATE_*|USAGE_*|VALUE_*|VARIABLE_*|VIDEO_*|VIEW_*|VIRTUAL_*|VISUAL_*|VOLUME_*|WATCH_*|WEB_*|WINDOW_*|WORK_*|WORLD_*|WRITE_*|ZONE_*|CMAKE|NINJA|MESON|BAZEL|GRADLE|MVN|ANT|SBT|CARGO|RUSTC|RUSTUP|GO|NODE|NPM|YARN|PNPM|BUN|DENO|PHP|COMPOSER|GEM|BUNDLE|POD|FASTLANE|XCODEGEN|TUIST|MINT|BREW|CURL|WGET|GIT|DOCKER|PODMAN|KUBECTL|HELM|TERRAFORM|ANSIBLE|VAULT|JQ|OPENSSL|GPG|SSH|RSYNC|FFMPEG|SQLITE3|DOTNET|MSBUILD|BASH|SH|ZSH|ENV|LS|CAT|HEAD|TAIL|SORT|DIFF|DATE|SHASUM|PLISTBUDDY|DEFAULTS|LAUNCHCTL|SW_VERS|UNAME|APPLICATION_*|ASSEMBLY_*|AUDIO_*|BACKGROUND_*|CATALOG_*|CERTIFICATE_*|CLASS_*|CODE_*|COMMAND_*|COMPONENT_*|CONFIG_*|CONTENT_*|DEFINITION_*|DESCRIPTION_*|DIRECTORY_*|DISPLAY_*|EDITOR_*|ENCRYPTION_*|ERROR_*|FOLDER_*|FONT_*|GRAPHICS_*|HELP_*|IDENTITY_*|INSTRUMENT_*|INTERFACE_*|LICENSE_*|MANAGE_*|MINIMUM_*|PUBLISH_*|QUALITY_*|REBUILD_*|REFERENCE_*|FILE|FIND|FISH|KSH|CSH|TCSH|NU|ELVISH|XONSH|MAKEINFO|TEXI2DVI|INFO|MAN|PAGER|LESS|MORE|VI|VIM|NANO|EMACS|CODE|XED|OPEN|SAY|SCREENCAPTURE|SIPS|QLMANAGE|MDLS|MDFIND|ACCOUNT_*|ANIMATION_*|APPEARANCE_*|ARCHITECTURE_*|ATTRIBUTE_*|AVAILABILITY_*|BINARY_*|BLOCK_*|CALL_*|CAMERA_*|CAPABILITY_*|CAPTURE_*|CATEGORY_*|CHANNEL_*|CHARACTER_*|CLIENT_*|CLOUD_*|CODEC_*|COLOR_*|COMPATIBILITY_*|COMPRESSION_*|COMPUTE_*|CONDITION_*|CONNECTION_*|CONTAINER_*|CONTEXT_*|CONTROL_*|COPYRIGHT_*|CRYPTO_*|CURSOR_*|DATABASE_*|DATE_*|DESIGN_*|DETAIL_*|DICTIONARY_*|DIMENSION_*|DIRECTION_*|DISK_*|DOMAIN_*|DOWNLOAD_*|ELEMENT_*|EMAIL_*|EMERGENCY_*|ENCODING_*|ENDPOINT_*|ENERGY_*|ENGINE_*|ENTITY_*|ENTRY_*|EVENT_*|EXCEPTION_*|EXECUTION_*|EXPERIMENT_*|FACTORY_*|FAILURE_*|FAMILY_*|FIELD_*|FIGURE_*|FINAL_*|FINANCE_*|FIRMWARE_*|FIRST_*|FLAG_*|FLOAT_*|FLOW_*|FOCUS_*|FORM_*|FOUNDATION_*|FRAME_*|GAME_*|GATE_*|GENERAL_*|GENERATION_*|GESTURE_*|GRAPH_*|GRID_*|HANDLER_*|HARDWARE_*|HASH_*|HEALTH_*|HEIGHT_*|HISTORY_*|HOME_*|HORIZONTAL_*|INFORMATION_*|INITIAL_*|INSTANCE_*|INSTRUCTION_*|INTEGER_*|INTERNET_*|INTERVAL_*|ITEM_*|KEY_*|LABEL_*|LAYER_*|LAYOUT_*|LEVEL_*|LIGHT_*|LIMIT_*|LINE_*|LIST_*|LOCK_*|LOGIC_*|MACHINE_*|MANAGER_*|MAP_*|MARK_*|MASTER_*|MATCH_*|MATERIAL_*|MAXIMUM_*|MEDIA_*|MENU_*|METHOD_*|MIDDLE_*|MOBILE_*|MONITOR_*|MOUSE_*|MOVIE_*|MULTIPLE_*|MUSIC_*|NAVIGATION_*|NODE_*|NOTE_*|NUMBER_*|OFFSET_*|OPERATION_*|ORIENTATION_*|ORIGIN_*|OWNER_*|PAGE_*|PANEL_*|PARAMETER_*|PART_*|PASSWORD_*|PATCH_*|PATTERN_*|PAUSE_*|PAYMENT_*|PERMISSION_*|PERSON_*|PHASE_*|PHONE_*|PHOTO_*|PLACE_*|PLAN_*|PLAYER_*|POINT_*|POLICY_*|POSITION_*|POWER_*|PRESENTATION_*|PRINT_*|PROGRESS_*|PROVIDER_*|QUEUE_*|QUICK_*|RADIO_*|RANGE_*|RATE_*|RATIO_*|READER_*|READY_*|REALM_*|REASON_*|RECORD_*|RECOVERY_*|REDIRECT_*|REFRESH_*|REGION_*|RELATIVE_*|REMOTE_*|REPEAT_*|REPLACE_*|REPORT_*|RESIZE_*|RESTORE_*|RETRY_*|REVISION_*|ROLE_*|ROOT_*|ROTATION_*|ROUTE_*|RULE_*|SAMPLE_*|SCALE_*|SCHEDULE_*|SCROLL_*|SECONDARY_*|SECRET_*|SECTION_*|SECURE_*|SEED_*|SEGMENT_*|SENSOR_*|SEQUENCE_*|SERIAL_*|SERIES_*|SET_*|SHADER_*|SHAPE_*|SHARE_*|SHELL_*|SHIFT_*|SHORTCUT_*|SIGNAL_*|SIGNATURE_*|SITE_*|SKIN_*|SLEEP_*|SLICE_*|SLOT_*|SOCKET_*|SORT_*|SPLIT_*|STACK_*|STAGE_*|START_*|STEP_*|STREAM_*|SUBJECT_*|SUBMIT_*|SUBSCRIPTION_*|SUFFIX_*|SUMMARY_*|SUPER_*|SURVEY_*|TAG_*|TERMINAL_*|TEXTURE_*|TIMER_*|TOP_*|TOPIC_*|TOUCH_*|TRANSACTION_*|TRANSFER_*|TRANSITION_*|TRANSPORT_*|TRAVEL_*|TRUST_*|UI_*|UNIT_*|UNIVERSAL_*|UNKNOWN_*|UNLOCK_*|URL_*|UTILITY_*|VALIDATION_*|VECTOR_*|VEHICLE_*|VENDOR_*|VERIFICATION_*|VERTICAL_*|VISION_*|VISIT_*|VOICE_*|VPN_*|WAIT_*|WALLPAPER_*|WATERMARK_*|WAVE_*|WEATHER_*|WEEK_*|WEIGHT_*|WELCOME_*|WIDGET_*|WIDTH_*|WIRELESS_*|WORKSPACE_*|XML_*|YAML_*|YEAR_*|CARTHAGE|PIP|PIP3|UV|POETRY|PDM|HATCH|RYE|CONDA|MAMBA|MICROMAMBA|PIXI|RAKE|LUA|TCLSH|WISH|EXPECT|XARGS|BZIP2|XZ|ZSTD|LZ4|HG|SVN|FOSSIL|JJ|PIJUL|YQ|SCP|SFTP|FTP|TELNET|NC|NETCAT|SOCAT|FFPROBE|MAGICK|CONVERT|GS|MYSQL|PSQL|REDIS_CLI|MONGO|MONGOSH|MILL|BLEEP|SCALA|KOTLIN|GROOVY|SWIFTFORMAT|SWIFTLINT|MATCH|GYM|SCAN|PILOT|DELIVER|FRAMEIT|CERT|SIGH|PEM|PRODUCE|PRECHECK|DANGER|SONAR|CODECOV|COVERALLS|FIREBASE|GCLOUD|AWS|AZ|DOCTL|FLYCTL|VERCEL|NETLIFY|HEROKU|RAILWAY|RENDER|SUPABASE|WRANGLER|TURBO|NX|LERNA|RUSH|XCODE_VERSION_*|XCODE_PRODUCT_*|XCODE_APP_*|XCODE_DEVELOPER_*|THINNING|INSTRUMENTS_*|EXPANDED_*|BUILT_*|UNLOCALIZED_*|CONTENTS_*|PLUGINS_*|FRAMEWORKS_*|HEADERS_*|MODULES_*|LIBRARIES_*|EXECUTABLES_*|PRODUCTS_*|TARGETS_*|SWIFTGEN|SOURCERY|MOCKOLO|PERIPHERY|XCPRETTY|XCBEAUTIFY|ARCH|FULL_PRODUCT_*|XCTEST_*|WHOLE_MODULE_*|IBSC_*|IBTOOL_*|LIBTOOL_*|DITTO_*|PLUTIL_*|PBXCOPY_*|COPYSTRIP_*|ALTOOL_*|XCRUN_*|XCODEBUILD_*|SWIFTC_*|METALLIB_*|BISON_*|GPERF_*|FLEX_*|M4_*|GM4_*|RPCGEN_*|AWK_*|SED_*|TAR_*|ZIP_*|UNZIP_*|GZIP_*|MAKE_*|CHMOD_*|CHOWN_*|CHGRP|CHGRP_*|BC_*|GREP_*|FIND_*|LS_*|CAT_*|HEAD_*|TAIL_*|DIFF_*|SHASUM_*|PLISTBUDDY_*|DEFAULTS_*|LAUNCHCTL_*|UNAME_*|RAKE_*|XARGS_*|BZIP2_*|XZ_*|HG_*|SVN_*|YQ_*|SCP_*|FFPROBE_*|PSQL_*|REDIS_*|MONGO_*|SWIFTFORMAT_*|SWIFTLINT_*|GCLOUD_*|AZ_*|DOCTL_*|FLYCTL_*|WRANGLER_*|TURBO_*|NX_*|LERNA_*|RUSH_*|SWIFTGEN_*|SOURCERY_*|MOCKOLO_*|PERIPHERY_*|XCPRETTY_*|XCBEAUTIFY_*|ARCH_*|REGULAR_*|RENAME_*|TEE|MV|TR|WC|UNIQ|CUT|BASENAME|DIRNAME|DU|STAT|TOUCH|DYLD_INFO|ASSETUTIL|VTOOL|COMM|XATTR|MKTEMP|SECURITY|TEE_*|MV_*|TR_*|WC_*|UNIQ_*|CUT_*|BASENAME_*|DIRNAME_*|DU_*|STAT_*|TOUCH_*|ASSETUTIL_*|VTOOL_*|COMM_*|XATTR_*|MKTEMP_*|SORT_*|DATE_*|BIOME|ESLINT|PRETTIER|STYLELINT|OXLINT|VITE|WEBPACK|ROLLUP|ESBUILD|BABEL|TAILWIND|POSTCSS|DAGGER|EARTHLY|SKAFFOLD|TILT|BIOME_*|ESLINT_*|PRETTIER_*|STYLELINT_*|OXLINT_*|VITE_*|WEBPACK_*|ROLLUP_*|ESBUILD_*|BABEL_*|TAILWIND_*|POSTCSS_*|DAGGER_*|EARTHLY_*|SKAFFOLD_*|TILT_*)
      echo "ERROR: $V en el entorno pisa un build setting de Xcode" | tee -a "$1"; exit 1;;
    esac
    for A in $APPS_GUARDIA; do
      case "$V" in $A|${A}_*) echo "ERROR: $V en el entorno pisa un build setting de Xcode" | tee -a "$1"; exit 1;; esac
    done
  done
  shopt -u nocasematch
}
unset GUARDIA_LOG GUARDIA_HERRAMIENTAS GUARDIA_EXTRA GUARDIA_MSG
