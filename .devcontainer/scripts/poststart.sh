#!/bin/bash

echo "PostStart"

# Get Odoo version
adhoc_oba_version(){
    if [ -f "$HOME/ODOO_BY_ADHOC_VERSION" ]; then
        tr -d '\n' < "$HOME/ODOO_BY_ADHOC_VERSION" | cut -d. -f1
    fi
}

ODOO_V="$(adhoc_oba_version)"
if [ -z "${ODOO_V:-}" ]; then
    echo "FALLO: no se pudo inferir la versión de Odoo"
    exit 1
fi
echo "Odoo version: $ODOO_V"

# Limpieza de artefactos de versiones anteriores del setup
rm -rf "$HOME/workspace"                                                   # viejo workspace dir
rm -rf "$HOME/custom/.claude" "$HOME/custom/.agents"                      # reset de las skills enlazadas (link_project_skills) y de las instaladas acá por error
rm -rf "$HOME/custom/.codex" "$HOME/custom/.gemini"
rm -f  "$HOME/custom/skills-lock.json"
rm -f  "$HOME/custom/GEMINI.md"                                            # pointer de gemini-cli (ver build_workspace)

# Overlay src/ dentro de custom/ — symlinks a repos baked de la imagen.
# Los symlinks apuntan a paths internos del container; son válidos solo adentro.
# Regla de dedup: si custom/<name> existe (repo local o symlink al host), no se monta en src/.
# Se rebuild completo en cada postCreate para limpiar symlinks stale.
build_workspace() {
    local CUSTOM="$HOME/custom"
    local CUSTOM_REPOS="$CUSTOM/repositories"
    local SRC="$HOME/src"

    # Rebuild desde cero; limpiar también adhoc/ de instalaciones anteriores
    rm -rf "$CUSTOM/src" "$CUSTOM/adhoc"
    mkdir -p "$CUSTOM/src"

    # Rastrear repos en custom/repositories para dedup de src/repositories/
    declare -A in_custom
    for repo in "$CUSTOM_REPOS"/*/; do
        [[ -d "$repo" ]] || continue
        name=$(basename "$repo")
        [[ $name == .* || $name == src || $name == tmp* ]] && continue
        in_custom[$name]=1
    done

    # Proyectos del ecosistema en custom/ — detección por presencia de
    # AGENTS.md en el dir top-level. Cualquier `custom/<project>/AGENTS.md`
    # marca al proyecto como "activo" (mounteado desde host vía docker-compose.
    # override.yml — ver decisión §6 #11-#15 del spec OBA bake). El listing
    # también incluye repos directos del dev que tengan AGENTS.md propio.
    #
    # Sin compat hacia atrás con `custom/<project>-ctx/` (decisión §6 #14):
    # los contextos viejos no se detectan más por sufijo. Si un dev tenía
    # un layout legacy con clones internos, lo migra a mounts post-rebuild.
    declare -A custom_others
    declare -A projects
    declare -A stale_mounts
    for d in "$CUSTOM"/*/; do
        [[ -d "$d" ]] || continue
        name=$(basename "$d")
        [[ $name == .* || $name == repositories || $name == src || $name == adhoc || $name == tmp* ]] && continue
        if [[ -f "$d/AGENTS.md" ]]; then
            projects[$name]="${d%/}"
        elif [[ -z "$(ls -A "$d" 2>/dev/null)" ]]; then
            # Dir vacío directo bajo custom/ = casi seguro un mountpoint viejo que
            # quedó tras sacar o renombrar un bind (p.ej. custom/oba-project tras
            # el rename del proyecto a oba). No es un repo: lo dejamos fuera del
            # listado de "otros repos". El AVISO accionable (con `sudo rmdir`) lo
            # da discover-mounts.sh en el HOST (initializeCommand, siempre visible
            # en el log del rebuild — el postStart lo colapsa VS Code).
            stale_mounts[$name]=1
        else
            custom_others[$name]=1
        fi
    done

    # src/ — espejo de /home/odoo/src/: solo repos con .git, deduplicados contra custom/
    local src_count=0
    for item in "$SRC"/*/; do
        [[ -d "$item" ]] || continue
        name=$(basename "$item")
        [[ $name == repositories ]] && continue       # se maneja separado
        [[ ! -d "$item/.git" ]] && continue           # omitir módulos sueltos sin repo git
        [[ -n "${in_custom[$name]:-}" || -d "$CUSTOM/$name" ]] && continue  # ya en custom/
        ln -sf "$item" "$CUSTOM/src/$name"
        (( src_count++ )) || true
    done

    # src/repositories/ — repos baked no en custom/repositories/
    local repo_count=0
    if [[ -d "$SRC/repositories" ]]; then
        mkdir -p "$CUSTOM/src/repositories"
        for repo in "$SRC/repositories"/*/; do
            [[ -d "$repo" ]] || continue
            name=$(basename "$repo")
            [[ -n "${in_custom[$name]:-}" ]] && continue
            ln -sf "$repo" "$CUSTOM/src/repositories/$name"
            (( repo_count++ )) || true
        done
    fi

    # workspace-map.md — las tres listas dinámicas del workspace (proyectos
    # montados, otros repos en custom/, repos del dev), generadas en cada
    # rebuild. La parte fija del AGENTS.md ya no se genera acá: vive
    # versionada en oba-project (workspace/custom-AGENTS.md) y se symlinkea
    # más abajo — mismo patrón que review/odoo-adhoc.md.
    {
        cat <<'MAPHEAD'
# Workspace map

_Generado por el postStart en cada rebuild — no editar. La parte fija del workspace está en [`AGENTS.md`](./AGENTS.md)._

## Proyectos del ecosistema montados

MAPHEAD
        if [[ ${#projects[@]} -eq 0 ]]; then
            echo "_Sin proyectos del ecosistema detectados en el host. \`discover-mounts.sh\` busca por default \`~/repositorios/{devops,adhoc-way,oba,...}\` — cloná alguno y rebuild, o agregá un mount custom en \`docker-compose.override.yml\`._"
        else
            for name in $(echo "${!projects[@]}" | tr ' ' '\n' | sort); do
                path="${projects[$name]}"
                echo "- **$name**: \`$path/\` — ver \`$path/AGENTS.md\`."
                # Nested clones with their own AGENTS.md (worktrees have a .git file, not a dir)
                for sub in "$path"/*/; do
                    [[ -f "$sub/AGENTS.md" && -d "$sub/.git" ]] || continue
                    echo "  - \`${sub%/}/\` — ver \`${sub%/}/AGENTS.md\`."
                done
            done
        fi
        cat <<'MAPOTHERS'

## Otros repos en custom/ (sin AGENTS.md, fuera de repositories/ y src/)

MAPOTHERS
        if [[ ${#custom_others[@]} -eq 0 ]]; then
            echo "_Ninguno todavía._"
        else
            for name in $(echo "${!custom_others[@]}" | tr ' ' '\n' | sort); do
                echo "- \`$name\`"
            done
        fi
        cat <<'MAPREPOS'

## Repos del dev en repositories/

MAPREPOS
        if [[ ${#in_custom[@]} -eq 0 ]]; then
            echo "_Ningún repo de módulos clonado todavía._"
        else
            for name in $(echo "${!in_custom[@]}" | tr ' ' '\n' | sort); do
                echo "- \`$name\`"
            done
        fi
    } > "$CUSTOM/workspace-map.md"

    # AGENTS.md — symlink a la parte fija versionada en oba-project.
    # rm previo: si quedó un symlink colgado (oba desmontado), el cat del
    # fallback escribiría a través de él; el rm deja ambos casos uniformes.
    local oba_custom_agents="$CUSTOM/oba/workspace/custom-AGENTS.md"
    rm -f "$CUSTOM/AGENTS.md"
    if [[ -f "$oba_custom_agents" ]]; then
        ln -s "$oba_custom_agents" "$CUSTOM/AGENTS.md"
        echo "AGENTS.md → $oba_custom_agents"
    else
        # Tres motivos distintos para el stub, con tres fixes distintos. El
        # estado de oba sale de los mapas que ya armó el loop de arriba: un
        # `-d custom/oba` a secas da true también para un mountpoint vacío
        # (bind sacado o renombrado en el host), y ahí mandaríamos al dev a
        # hacer `git pull` sobre un path que no existe.
        local stub_por
        if [[ -n "${projects[oba]:-}" ]]; then
            stub_por="el clone montado en \`custom/oba\` todavía no tiene ese archivo:
actualizalo (\`git pull\` en \`~/repositorios/oba\`) y rebuildeá."
            echo "AVISO: oba montado pero sin workspace/custom-AGENTS.md (clone viejo) — AGENTS.md stub generado."
        elif [[ -n "${stale_mounts[oba]:-}" ]]; then
            stub_por="\`custom/oba\` es un mountpoint vacío: el clone del host
desapareció o cambió de nombre. Verificá \`~/repositorios/oba\` y rebuildeá."
            echo "AVISO: custom/oba vacío (mount stale) — AGENTS.md stub generado."
        else
            stub_por="el proyecto \`oba\` no está montado: clonalo en
\`~/repositorios/oba\` y rebuildeá (\`discover-mounts.sh\` lo detecta solo)."
            echo "oba no montado — AGENTS.md stub generado."
        fi
        # Stub mínimo: apunta a la fuente en vez de duplicar su contenido.
        cat > "$CUSTOM/AGENTS.md" <<STUB
# Workspace OBA

La parte fija de este AGENTS.md vive versionada en \`ingadhoc/oba-project\`
(\`workspace/custom-AGENTS.md\`) y acá falta porque $stub_por

Los listados del workspace (proyectos del ecosistema montados, otros repos
en \`custom/\`, repos del dev) están en [\`workspace-map.md\`](./workspace-map.md).
STUB
    fi

    # El digest de oba es un componente clonado adentro (oba/digest/). Sin él,
    # la wiki de módulos desaparece en silencio — avisar loud. Va afuera del if
    # de arriba: es ortogonal al AGENTS.md, y un clone viejo sin digest también
    # tiene que verlo.
    if [[ -n "${projects[oba]:-}" ]] && [[ ! -f "$CUSTOM/oba/digest/README.md" ]]; then
        echo "AVISO: oba montado SIN digest/ (la wiki de módulos). Es un componente:"
        echo "       en el host, cloná ingadhoc/oba-project-memory en ~/repositorios/oba/digest"
    fi

    # Imperativo, no un puntero pasivo: es el único archivo del workspace que
    # el agente carga solo (los AGENTS.md de los proyectos montados son
    # carpetas hermanas y no se inyectan), así que si acá solo dice "ver
    # AGENTS.md" el ruteo por tema no llega a ocurrir.
    #
    # Pide UN archivo, no dos: el AGENTS.md es lectura irreducible (son las
    # instrucciones del workspace) y adentro está el ruteo, que decide si hace
    # falta el mapa. Exigir workspace-map.md acá le cobraba esa lectura al caso
    # default, que es justo el que el ruteo declara exento — detectado por el
    # eval OBA-E12 de oba-project.
    cat > "$CUSTOM/CLAUDE.md" <<'EOF'
# CLAUDE.md
**Antes de responder el primer mensaje de esta sesión, leé
[`AGENTS.md`](./AGENTS.md) con la tool Read** — es la fuente canónica de
instrucciones de este workspace, y trae el ruteo por tema: cuándo el pedido se
contesta acá mismo y cuándo hay que ir a leer el `AGENTS.md` de otro proyecto
montado. No adelantes otras lecturas: el ruteo dice qué hace falta según el
pedido.
EOF
    # Sin pointer equivalente para Antigravity CLI (`agy`, que reemplazó a
    # gemini-cli): lee AGENTS.md nativo en su discovery jerárquico — sus docs
    # listan `GEMINI.md`, `AGENTS.md` y `.agents/rules/*.md` como "Directory &
    # Project Rules" — así que el archivo puente sobraba. El GEMINI.md que
    # generaban versiones anteriores se borra arriba, en la limpieza.

    echo "Overlay construido: custom/src/ ($src_count repos directos, $repo_count en repositories/)"
}
build_workspace

# Compartir sesiones de Claude Code host↔container.
# Delegado al script standalone para que postStartCommand también pueda
# correrlo (en cada start del container, no solo en postCreate como
# poststart.sh) y captar proyectos nuevos del host sin necesidad de
# rebuild. Detalle de la lógica en share-claude-sessions.sh.
/scripts/share-claude-sessions.sh || true

# workspace-add / workspace-rm — comandos para traer/sacar repos de src/ bajo demanda
WORKSPACE_ADD="$HOME/.local/bin/workspace-add"
cat > "$WORKSPACE_ADD" <<'SCRIPT'
#!/bin/bash
set -e
name="${1:?Uso: workspace-add <repo-name>}"
CUSTOM="$HOME/custom"
SRC="$HOME/src"

if [[ -d "$SRC/$name" ]]; then
    candidate="$SRC/$name"
    target="$CUSTOM/src/$name"
elif [[ -d "$SRC/repositories/$name" ]]; then
    mkdir -p "$CUSTOM/src/repositories"
    candidate="$SRC/repositories/$name"
    target="$CUSTOM/src/repositories/$name"
else
    echo "No encontrado: $name"
    echo "Repos en src/: $(ls "$SRC" 2>/dev/null | tr '\n' ' ')"
    echo "Repos en src/repositories/: $(ls "$SRC/repositories" 2>/dev/null | tr '\n' ' ')"
    exit 1
fi

if [[ -e "$target" ]]; then
    echo "Ya está: $name"
else
    ln -sf "$candidate" "$target"
    echo "Agregado: $target"
fi
SCRIPT
chmod +x "$WORKSPACE_ADD"

WORKSPACE_RM="$HOME/.local/bin/workspace-rm"
cat > "$WORKSPACE_RM" <<'SCRIPT'
#!/bin/bash
set -e
name="${1:?Uso: workspace-rm <repo-name>}"
CUSTOM="$HOME/custom"

if [[ -d "$CUSTOM/repositories/$name" ]]; then
    echo "Error: '$name' es un repo del dev — no se puede remover."
    exit 1
fi

removed=0
for target in "$CUSTOM/src/$name" "$CUSTOM/src/repositories/$name" "$CUSTOM/adhoc/$name"; do
    if [[ -L "$target" ]]; then
        rm "$target"
        echo "Removido: $target"
        removed=1
    fi
done
[[ $removed -eq 0 ]] && echo "No encontrado en src/: $name"
SCRIPT
chmod +x "$WORKSPACE_RM"

echo "workspace-add y workspace-rm disponibles en $HOME/.local/bin/"

# Node y CLIs de agentes IA en ~/.local, que va antes que /usr/bin en el PATH:
# la imagen dev ya no los trae, y si los trae una imagen vieja, mandan estos,
# que se instalan en su última versión en cada postCreate.
export npm_config_prefix="$HOME/.local"
export N_PREFIX="$HOME/.local"
mkdir -p "$HOME/.local/bin"

# Node 24 con n, bajado por curl: no depende de que la imagen traiga npm.
echo "Instalando n y Node 24..."
if curl -fsSL --retry 3 -o "$HOME/.local/bin/n" https://raw.githubusercontent.com/tj/n/master/bin/n \
    && chmod +x "$HOME/.local/bin/n" \
    && n 24 >/dev/null; then
    hash -r
    echo "Node $(node -v) activo ($(command -v node))."
else
    echo "FALLO: no se pudo instalar Node 24 con n"
fi

install_cli() {
    # Uso: install_cli <cmd> <pkg>. Instala o actualiza siempre, en ~/.local.
    local cmd="$1" pkg="$2"
    echo "Instalando/actualizando $cmd ($pkg)..."
    npm install -g "$pkg" --quiet \
        && echo "$cmd OK ($(command -v "$cmd"), $($cmd --version 2>/dev/null || echo '?'))." \
        || echo "FALLO: no se pudo instalar/actualizar $pkg"
}
install_cli claude @anthropic-ai/claude-code
install_cli codex @openai/codex
install_cli opencode opencode-ai

# Antigravity CLI (`agy`) — binario nativo, no está en npm. El installer puede
# salir 0 aunque falle la descarga: el éxito se verifica por el binario.
echo "Instalando/actualizando agy (Antigravity CLI)..."
rm -f "$HOME/.local/bin/agy"
curl -fsSL --retry 3 -o /tmp/agy-install.sh https://antigravity.google/cli/install.sh \
    && bash /tmp/agy-install.sh --dir "$HOME/.local/bin" >/dev/null
rm -f /tmp/agy-install.sh
if [ -x "$HOME/.local/bin/agy" ]; then
    echo "agy OK ($HOME/.local/bin/agy, $(agy --version 2>/dev/null || echo '?'))."
else
    echo "FALLO: no se pudo instalar agy. A mano: curl -fsSL https://antigravity.google/cli/install.sh | bash"
fi

# Sandbox de codex — shim al backend Landlock cuando bubblewrap no puede.
#
# Desde 0.147 codex sandboxea con bubblewrap (lo vendorea en su paquete npm) en
# TODOS los modos, incluido read-only. bwrap necesita crear un user namespace y
# el perfil seccomp default de Docker lo bloquea: adentro del container codex no
# ejecuta ni un comando, o sea que tampoco lee archivos. Landlock no necesita
# namespaces y sigue enforceando read-only, así que el shim fuerza ese backend.
#
# Se autodesactiva: probamos el bwrap vendoreado y si funciona borramos el shim.
# Limitación conocida — Landlock solo soporta `-s read-only`; con
# `-s workspace-write` codex panickea (feature deprecada aguas arriba).
#
# El flag tiene fecha: 0.149.1 ya avisa en runtime que `use_legacy_landlock` se
# elimina pronto. Cuando pase, el `-c` queda como clave desconocida y codex
# vuelve a bubblewrap — o sea al estado roto de hoy, no a algo peor, y el probe
# de arriba no lo detecta porque mira bwrap y no el flag. El fix durable es otro:
# que el container gane el permiso de seccomp (descartado: hacen falta también
# apparmor y SYS_ADMIN, casi privilegiado), que codex arregle su backend, o correr
# codex en un container hermano sin credenciales montadas.
CODEX_SHIM="$HOME/.local/bin/codex"
CODEX_SHIM_MARK="# adhoc: codex landlock shim"

codex_real_bin() {
    local c
    for c in "$HOME/.local/bin/codex" /usr/local/bin/codex /usr/bin/codex; do
        [ -x "$c" ] || continue
        grep -q "$CODEX_SHIM_MARK" "$c" 2>/dev/null && continue
        echo "$c"
        return 0
    done
    return 1
}

drop_codex_shim() {
    if [ -f "$CODEX_SHIM" ] && grep -q "$CODEX_SHIM_MARK" "$CODEX_SHIM"; then
        rm -f "$CODEX_SHIM"
        echo "codex: sandbox nativo OK, shim de Landlock removido."
    fi
}

ensure_codex_landlock_shim() {
    local real pkg bw
    real="$(codex_real_bin)" || return 0
    if [ "$real" = "$CODEX_SHIM" ]; then
        echo "codex: instalado en $CODEX_SHIM, no puedo shimearlo ahí." \
             "Si el sandbox falla: codex -c features.use_legacy_landlock=true"
        return 0
    fi
    pkg="$(readlink -f "$real")"
    pkg="${pkg%/bin/*}"
    bw="$(find "$pkg" -type f -name bwrap -perm -u+x 2>/dev/null | head -1)"
    if [ -z "$bw" ] || "$bw" --dev-bind / / --proc /proc true 2>/dev/null; then
        drop_codex_shim
        return 0
    fi
    mkdir -p "$(dirname "$CODEX_SHIM")"
    cat > "$CODEX_SHIM" <<SHIM
#!/bin/bash
$CODEX_SHIM_MARK — bwrap no puede crear user namespaces en el devcontainer.
# Lo instala el poststart; para saltearlo, invocar $real directo.
exec "$real" -c features.use_legacy_landlock=true "\$@"
SHIM
    chmod +x "$CODEX_SHIM"
    echo "codex: bwrap no puede crear namespaces, shim de Landlock instalado en $CODEX_SHIM."
}
ensure_codex_landlock_shim

# gh CLI — binario directo, no está en npm. Va siempre a ~/.local, en su última versión.
echo "Instalando/actualizando gh CLI..."
GH_VERSION=$(curl -sf https://api.github.com/repos/cli/cli/releases/latest | grep '"tag_name"' | cut -d'"' -f4 | sed 's/v//')
if [ -n "$GH_VERSION" ]; then
    curl -sL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz" \
        | tar xz -C /tmp && \
        mv "/tmp/gh_${GH_VERSION}_linux_amd64/bin/gh" "$HOME/.local/bin/" && \
        echo "gh $GH_VERSION instalado." || echo "FALLO: no se pudo instalar gh"
else
    echo "FALLO: no se pudo obtener la versión de gh desde GitHub API"
fi

# Auth de git hacia GitHub — fallback a HTTPS cuando no hay clave SSH.
#
# VS Code copia el `~/.gitconfig` del host al crear el container (no lo
# montea), y en el host la clave SSH existe, así que nada declara el
# fallback a HTTPS acá adentro. Si el agente forwardeado no tiene clave
# utilizable para GitHub, todo remote `git@github.com:` falla: el
# `git ls-remote` de install_adhoc_way cae al fallback de reinstalar
# (WARN visible en el log del postCreate), y al dev le fallan fetch y
# pull en cada repo con remote SSH.
#
# Estrictamente aditivo, en dos condiciones:
#   1. Si SSH autentica contra GitHub, no se toca nada.
#   2. Si el dev ya declaró un insteadOf propio, se respeta.
# O sea: solo escribe donde hoy está roto. La reescritura reusa el
# credential helper que VS Code ya inyecta, y queda acotada a github.com.
ensure_github_https_fallback() {
    if ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new \
           -T git@github.com 2>&1 | grep -q "successfully authenticated"; then
        echo "git: SSH a GitHub autentica; dejo los remotes como están."
        return 0
    fi
    if [ -n "$(git config --global --get-all url."https://github.com/".insteadOf 2>/dev/null)" ]; then
        echo "git: insteadOf hacia GitHub ya declarado; no lo piso."
    else
        git config --global --add url."https://github.com/".insteadOf "git@github.com:"
        # npm resolves github URLs as ssh://git@github.com/...
        git config --global --add url."https://github.com/".insteadOf "ssh://git@github.com/"
        echo "git: SSH a GitHub no autentica; remotes git@github.com: y ssh://git@github.com/ reescritos a HTTPS."
    fi
    ensure_github_credential_helper
}

# Without VS Code (devcontainer CLI) nothing injects a credential helper for HTTPS.
ensure_github_credential_helper() {
    if git config --global --get-urlmatch credential.helper https://github.com >/dev/null 2>&1; then
        return 0
    fi
    if gh auth status --hostname github.com >/dev/null 2>&1 && gh auth setup-git --hostname github.com; then
        echo "git: sin credential helper para GitHub; uso el de gh."
    else
        echo "WARN: sin credential helper para GitHub ni sesión de gh; los remotes HTTPS van a fallar."
    fi
}
ensure_github_https_fallback

# Los hooks de git del workspace, en el primer arranque. El mismo script corre
# en cada postStart, así que los containers ya creados no necesitan rebuild.
/scripts/ensure-git-hooks-path.sh

# adhoc-way — CLI del patrón cross-vendor (ingadhoc/adhoc-way).
#
# Reinstalación condicional: comparamos el SHA del HEAD remoto contra
# el SHA cacheado tras el último install local. Solo corremos
# `npm install -g` si difieren o falta cualquiera de los dos. Esto
# evita el `npm install -g git+https://...` en cada arranque
# (medido ~6-11s incluso cuando no hay cambios) — el `git ls-remote`
# que reemplaza el check tarda ~2s.
#
# `git ls-remote` se eligió sobre la GitHub Contents API porque hereda
# la auth de git tal cual está configurada en el devcontainer: SSH key
# forwarded desde el host (caso típico en los devcontainers Adhoc).
# No requiere extraer tokens a mano.
#
# URL SSH para el check liviano (mismo patrón que el clone de skills
# más abajo). `git+https://` para el `npm install` porque npm necesita
# el prefijo `git+` y respeta `insteadOf` con GITHUB_BOT_TOKEN cuando
# está disponible (consistente con bake OCI #33).
#
# `GIT_TERMINAL_PROMPT=0` como red de seguridad: si la auth git falla
# por cualquier motivo, queremos que `git ls-remote` salga con error
# en silencio y caiga al fallback (reinstalar) — NO que abra
# `/dev/tty` para preguntar usuario y cuelgue el postCreate.
install_adhoc_way() {
    local pkg="git+https://github.com/ingadhoc/adhoc-way.git"
    local repo_url="git@github.com:ingadhoc/adhoc-way.git"
    local sha_file="$HOME/.cache/adhoc-way/installed.sha"
    local installed_sha="" remote_sha=""

    if command -v adhoc-way >/dev/null 2>&1; then
        installed_sha=$(cat "$sha_file" 2>/dev/null || true)
    fi

    remote_sha=$(GIT_TERMINAL_PROMPT=0 git ls-remote "$repo_url" HEAD 2>/dev/null | awk '{print $1; exit}' || true)

    if [ -n "$installed_sha" ] && [ -n "$remote_sha" ] && [ "$installed_sha" = "$remote_sha" ]; then
        echo "adhoc-way al día (sha ${remote_sha:0:7})."
        return 0
    fi

    if [ -z "$remote_sha" ]; then
        echo "WARN: no pude consultar SHA remoto de adhoc-way; reinstalo por las dudas."
    elif [ -z "$installed_sha" ]; then
        echo "Instalando adhoc-way (sin cache local; remoto ${remote_sha:0:7})..."
    else
        echo "Actualizando adhoc-way (${installed_sha:0:7} → ${remote_sha:0:7})..."
    fi

    if npm install -g "$pkg" --quiet; then
        echo "adhoc-way OK ($(command -v adhoc-way), $(adhoc-way --version 2>/dev/null || echo '?'))."
        if [ -n "$remote_sha" ]; then
            mkdir -p "$(dirname "$sha_file")"
            echo "$remote_sha" > "$sha_file"
        fi
    else
        echo "FALLO: no se pudo instalar/actualizar adhoc-way"
    fi
}
install_adhoc_way

if command -v gh &>/dev/null; then
    gh auth status &>/dev/null 2>&1 && echo "gh: autenticado OK." || echo "gh: no autenticado."
fi

# Extras CLI (jq, ripgrep, bat) — calidad de vida para workflow con agentes.
# Solo en imagen dev. Transitorio pre-bake OCI: cuando dev.packages los traiga,
# sacar este bloque.
CLI_EXTRAS=(jq ripgrep bat)
extras_missing=()
for pkg in "${CLI_EXTRAS[@]}"; do
    dpkg -s "$pkg" &>/dev/null || extras_missing+=("$pkg")
done
if [ "${#extras_missing[@]}" -gt 0 ]; then
    echo "Instalando extras CLI: ${extras_missing[*]}"
    sudo apt-get -qq update \
        && sudo apt-get -qq install -y --no-install-recommends "${extras_missing[@]}" \
        && echo "Extras CLI instalados." \
        || echo "FALLO: no se pudieron instalar ${extras_missing[*]}"
else
    echo "Extras CLI ya presentes (${CLI_EXTRAS[*]})."
fi

# Fix addons paths (symlinks)
for app in "/home/odoo/custom/repositories/"*; do
    if [[ -d $app ]]; then
        app_name=$(basename $app)
        [[ $app_name == .* || $app_name == src* || $app_name == tmp* ]] && continue
        echo "App: $app_name"
        for module in "$app/"*; do
            if [[ -d $module ]]; then
                module_name=$(basename $module)
                [[ $module_name == .* || $module_name == src* ]] && continue
                echo "ln -sf $module/ /home/odoo/src/$module_name"
                if [ ! -L /home/odoo/src/$module_name ]; then
                    ln -sf $module/ /home/odoo/src/$module_name
                    echo "Creating symlink for $module_name ln -sf $module/ /home/odoo/src/$module_name"
                fi
            fi
        done
    fi
done

# OdooLS config - only for Odoo 18+
if [ "$ODOO_V" -ge 18 ] 2>/dev/null; then
    echo "Configuring OdooLS for Odoo $ODOO_V"
    # Odoo 19+ ships init.py, OLS needs __init__.py; extend_path (as in 18) keeps the pip upgrade-util visible
    [ -f /home/odoo/src/odoo/odoo/init.py ] && \
        sed "1i __path__ = __import__('pkgutil').extend_path(__path__, __name__)" \
            /home/odoo/src/odoo/odoo/init.py > /home/odoo/src/odoo/odoo/__init__.py

    ODOOLS="/home/odoo/custom/repositories/odools.toml"
    paths=("/home/odoo/src/odoo/addons" "/home/odoo/src/odoo/odoo/addons" "/home/odoo/src/enterprise")
    declare -A seen

    # Custom repos first (priority)
    for dir in /home/odoo/custom/repositories/*; do
        [ -d "$dir" ] || continue
        name=$(basename "$dir")
        [[ $name == .* || $name == src* || $name == tmp* ]] && continue
        find "$dir" -maxdepth 2 -name '__manifest__.py' -print -quit | grep -q . && { paths+=("$dir"); seen[$name]=1; }
    done

    # Src repos (skip if already in custom)
    for dir in /home/odoo/src/repositories/*; do
        [ -d "$dir" ] || continue
        name=$(basename "$dir")
        [ -n "${seen[$name]:-}" ] && continue
        find "$dir" -maxdepth 2 -name '__manifest__.py' -print -quit | grep -q . && paths+=("$dir")
    done

    {
        echo '[[config]]'
        echo 'name = "default"'
        echo 'odoo_path = "/home/odoo/src/odoo"'
        echo 'python_path = "/home/odoo/venv/bin/python"'
        echo 'diag_missing_imports = "only_odoo"'
        echo 'addons_paths = ['
        for i in "${!paths[@]}"; do
            [ "$i" -lt $(( ${#paths[@]} - 1 )) ] && sep=',' || sep=''
            echo "    \"${paths[$i]}\"$sep"
        done
        echo ']'
    } > "$ODOOLS"
    echo "Generated $ODOOLS (${#paths[@]} paths)"
else
    echo "OdooLS no soportado para Odoo $ODOO_V (requiere v18+). Saltando configuración."
fi

# Skills del catálogo que declaran los proyectos montados
SKILL_PATH=".agents/"

# La lista de skills no vive en este script: cada proyecto montado declara las
# suyas en su `skills-lock.json`, el formato del CLI `npx skills` (tarea 73985).
# De cada entrada se leen el nombre, la fuente (`sourceUrl` o `source`) y el `ref`
# si lo trae; lo demás se ignora. El `ref` es el pin: se instala desde
# `fuente#ref`, la misma forma que arma el CLI al restaurar. Nunca se corre
# `experimental_install` adentro del repo montado: reescribiría su lock.

# Proyectos montados: dirs de custom/ con AGENTS.md. Lo usan esta sección y
# for_each_mounted_project, más abajo.
mounted_project_dirs() {
    local d name
    for d in "$HOME/custom"/*/; do
        [[ -d "$d" ]] || continue
        name=$(basename "$d")
        [[ $name == .* || $name == repositories || $name == src || $name == adhoc || $name == tmp* ]] && continue
        [[ -f "$d/AGENTS.md" ]] || continue
        echo "${d%/}"
    done
}

# Mismo conjunto, pero con oba adelante: ante el mismo nombre de skill gana el
# primero, y el conjunto común lo declara oba (punto 4 del ADR 0068). Entre los
# demás queda el orden del glob, alfabético, y el choque se avisa igual.
skills_decl_order() {
    local d dirs=()
    while IFS= read -r d; do
        if [[ "$(basename "$d")" == oba ]]; then
            dirs=("$d" "${dirs[@]}")
        else
            dirs+=("$d")
        fi
    done < <(mounted_project_dirs)
    [[ ${#dirs[@]} -gt 0 ]] && printf '%s\n' "${dirs[@]}"
    return 0
}

declare -A SKILL_SOURCE=() SKILL_ORIGIN=()
# Every name a mounted lock declares, other Odoo versions included: what the prune keeps.
declare -A SKILL_DECLARED=()
SKILL_NAMES=()
skills_decl_error=0
declara_version=0

# Presente pero ilegible es FALLO, no "el proyecto no declaró nada": si esto
# fuera silencioso, un typo de coma dejaría al equipo sin skills con el build
# verde. El FALLO saltea ese proyecto; los demás se instalan igual.
collect_declared_skills() {
    local dir name lock pares skill fuente ref
    local jq_prog='if (.skills | type) != "object" then ("la clave \"skills\" no es un objeto" | halt_error(1)) else .skills | to_entries[] | "\(.key)\u001f\(.value.sourceUrl // .value.source // "")\u001f\(.value.ref // "")" end'
    while IFS= read -r dir; do
        name=$(basename "$dir")
        lock="$dir/skills-lock.json"
        if [[ ! -f "$lock" ]]; then
            if [[ -f "$dir/.adhoc/skills.json" ]]; then
                echo "WARN: $name tiene .adhoc/skills.json y no skills-lock.json (clon viejo): actualizá su clon en el host (git pull) y rebuildeá. No instalo sus skills."
            fi
            continue
        fi
        if ! pares=$(jq -r "$jq_prog" "$lock" 2>&1); then
            echo "FALLO: no pude leer las skills declaradas en $lock: $pares" >&2
            skills_decl_error=1
            continue
        fi
        if [[ -z "$pares" ]]; then
            echo "FALLO: $lock está presente pero no declara ninguna skill." >&2
            skills_decl_error=1
            continue
        fi
        # Separador \x1f y no tab: con tab, `read` colapsa campos vacíos seguidos y
        # una entrada sin fuente pero con `ref` tomaría el ref como fuente.
        while IFS=$'\x1f' read -r skill fuente ref; do
            [[ -n "$skill" ]] || continue
            SKILL_DECLARED[$skill]=1
            if [[ -z "$fuente" ]]; then
                echo "FALLO: '$skill' en $lock no tiene fuente (source/sourceUrl) — la salteo." >&2
                skills_decl_error=1
                continue
            fi
            [[ -z "$ref" ]] || fuente="$fuente#$ref"
            # Las skills de versión (odoo-18, odoo-19): acá queda la del container.
            if [[ "$skill" =~ ^odoo-[0-9]+$ ]]; then
                declara_version=1
                [[ "$skill" == "odoo-$ODOO_V" ]] || continue
            fi
            if [[ -n "${SKILL_SOURCE[$skill]:-}" ]]; then
                if [[ "${SKILL_SOURCE[$skill]}" != "$fuente" ]]; then
                    echo "WARN: '$skill' la declaran ${SKILL_ORIGIN[$skill]} (${SKILL_SOURCE[$skill]}) y $name ($fuente) — gana ${SKILL_ORIGIN[$skill]}."
                fi
                continue
            fi
            SKILL_SOURCE[$skill]="$fuente"
            SKILL_ORIGIN[$skill]="$name"
            SKILL_NAMES+=("$skill")
        done <<< "$pares"
        echo "Skills declaradas por $name: $(grep -c . <<< "$pares") (fuente: $lock)"
    done < <(skills_decl_order)
    if [[ $declara_version -eq 1 && -z "${SKILL_SOURCE[odoo-$ODOO_V]:-}" ]]; then
        echo "WARN: ningún proyecto declara odoo-$ODOO_V — instalo el resto."
    fi
}

# Validación pre-install: confirmar que cada skill declarada exista en el
# catálogo vivo. Cuando se modifica el catálogo (rename, move, baja) y la
# declaración no se sincroniza, `npx skills add` ignora el nombre que sobra sin
# decir nada y sale 0: instala el resto y la skill que falta no aparece nunca.
# Origen: adhoc-way spec 0014 (política-skills-y-flujo-contributor), Eje 2.
#
# La lista vieja NO es un fallo de instalación: se reporta aparte para no
# disparar el "no se pudieron instalar las skills" cuando se instalaron todas
# menos la que ya no existe.
validate_ingadhoc_skills() {
    local dir out rc=0 missing
    dir=$(mktemp -d)
    if ! GIT_TERMINAL_PROMPT=0 git clone --quiet --depth=1 git@github.com:ingadhoc/skills.git "$dir" 2>/dev/null; then
        echo "WARN: no pude clonar ingadhoc/skills para validar la lista — sigo sin validación."
        rm -rf "$dir"
        return 0
    fi
    out=$(bash "$dir/scripts/validate-skill-list.sh" "$@" 2>&1) || rc=1
    rm -rf "$dir"
    echo "$out"
    if [[ $rc -ne 0 ]]; then
        echo "AVISO: hay skills declaradas que ya no están en ingadhoc/skills. El resto se instala igual; estas no:" >&2
        while IFS= read -r missing; do
            echo "       - $missing (declarada en ${SKILL_ORIGIN[$missing]:-?}: sacala de su skills-lock.json por PR)" >&2
        done < <(sed -n 's/^MISSING: //p' <<< "$out")
    fi
}

# find-skills (descubrimiento) y skill-creator (autoría) ya NO se auto-instalan
# acá: son tier "recommended" (pull, no push) de adhoc-way (ADR 0032). No son
# esenciales; `adhoc-way init` (que corre más abajo en este poststart) las
# surfacea con su comando de install y el dev las instala si quiere.

# `npx skills add` never uninstalls: a skill renamed, moved or dropped from every
# lock stays and the agent keeps loading it. ~/.claude and ~/.agents are the host's
# (bind mounts, shared by every container), so only names this script installed
# are pruned: the ones in its manifest and the ones from before the manifest.
SKILLS_MANIFEST="$HOME/.agents/.adhoc-poststart-skills"
RETIRED_SKILLS=(gcp-logs odoo-translator odoo-module-code-migration odoo-code-migration-batch odoo-upgrade-declarative-checks odoo-18 odoo-19)

remove_undeclared_skill() {
    local name=$1 dir
    # The name ends up in rm -rf: only plain skill names.
    [[ $name =~ ^[a-z0-9][a-z0-9._-]*$ ]] || return 0
    [[ -n "${SKILL_DECLARED[$name]:-}" ]] && return 0
    for dir in "$HOME/.agents/skills" "$HOME/.claude/skills" "$HOME/.codex/skills"; do
        if [[ -e "$dir/$name" || -L "$dir/$name" ]]; then
            rm -rf "${dir:?}/$name" && echo "Skill que ya no declara ningún proyecto, borrada: $dir/$name"
        fi
    done
}

prune_undeclared_skills() {
    local name tmp previous=()
    [[ -f "$SKILLS_MANIFEST" ]] && mapfile -t previous < "$SKILLS_MANIFEST"
    # Retired names go even if a lock is unreadable, unless the last good run saw
    # them declared: the unreadable lock may still declare them.
    for name in "${RETIRED_SKILLS[@]}"; do
        if [[ $skills_decl_error -eq 1 ]] && printf '%s\n' "${previous[@]}" | grep -qxF -- "$name"; then
            continue
        fi
        remove_undeclared_skill "$name"
    done
    if [[ $skills_decl_error -eq 1 ]]; then
        echo "WARN: no borro las skills que dejaron de declararse: alguna declaración no se pudo leer (motivo arriba)."
        return 0
    fi
    # No declarations at all looks like a mount problem: keep the manifest and its skills.
    [[ ${#SKILL_DECLARED[@]} -gt 0 ]] || return 0
    for name in "${previous[@]}"; do
        remove_undeclared_skill "$name"
    done
    mkdir -p "$(dirname "$SKILLS_MANIFEST")"
    # Unique temp file: containers of other versions write the same manifest.
    tmp=$(mktemp "$SKILLS_MANIFEST.XXXXXX") || return 0
    printf '%s\n' "${!SKILL_DECLARED[@]}" | sort > "$tmp" && mv "$tmp" "$SKILLS_MANIFEST" || rm -f "$tmp"
}

collect_declared_skills
prune_undeclared_skills

if [ "${#SKILL_NAMES[@]}" -eq 0 ]; then
    if [ "$skills_decl_error" -eq 1 ]; then
        echo "FALLO: no instalo skills del catálogo — ninguna declaración se pudo leer (motivo arriba)." >&2
    else
        echo "Ningún proyecto montado declara skills en skills-lock.json: nada que instalar del catálogo."
    fi
else
    # Desde $HOME → quedan en ~/.claude/skills/, ~/.agents/skills/, etc. (user-level, persisten)
    cd "$HOME"
    echo "Installing declared skills in $PWD"
    LOG_FILE="$PWD/install_skill.log"
    install_failed=0

    declare -A SKILLS_BY_SOURCE=()
    FUENTES=()
    for skill in "${SKILL_NAMES[@]}"; do
        fuente="${SKILL_SOURCE[$skill]}"
        [[ -n "${SKILLS_BY_SOURCE[$fuente]:-}" ]] || FUENTES+=("$fuente")
        SKILLS_BY_SOURCE[$fuente]+="$skill "
    done

    for fuente in "${FUENTES[@]}"; do
        read -r -a skills_fuente <<< "${SKILLS_BY_SOURCE[$fuente]}"
        if [[ "$fuente" == *#* ]]; then
            echo "Sin validación de nombres para $fuente (el chequeo mira la rama principal, no un ref fijo)."
        elif [[ "$fuente" =~ ^(git@github\.com:|https://github\.com/)?ingadhoc/skills(\.git)?$ ]]; then
            # validate-skill-list.sh es de ese catálogo: para otra fuente no sirve.
            validate_ingadhoc_skills "${skills_fuente[@]}"
        else
            echo "Sin validación de nombres para $fuente (el chequeo es del catálogo ingadhoc/skills)."
        fi
        SKILL_ARGS=()
        for skill in "${skills_fuente[@]}"; do
            SKILL_ARGS+=(--skill "$skill")
        done
        for agent in claude-code codex gemini-cli github-copilot; do
            if ! CI=true npx --yes skills add "$fuente" \
                "${SKILL_ARGS[@]}" \
                --agent "$agent" \
                --no-interactive \
                --yes >> "$LOG_FILE" 2>&1; then
                install_failed=1
                echo "FALLO: error instalando skills de $fuente para $agent"
            fi
        done
    done

    if [ "$install_failed" -eq 0 ] && [ -d "$PWD/$SKILL_PATH" ]; then
        echo "Skills installed."
    else
        echo "FALLO: no se pudieron instalar las skills. Mostrando últimas líneas del log de instalación:"
        tail -n 200 "$LOG_FILE" || true
    fi
    if [ "$skills_decl_error" -eq 1 ]; then
        echo "FALLO: alguna declaración no se pudo leer (motivo arriba); sus skills no se instalaron." >&2
    fi

    rm "$LOG_FILE" || true
fi

# Bootstrap mínimo de la capa Usuario adhoc-way.
#
# Post-PR ingadhoc/adhoc-way#134 (init progresivo, v0.4.0), `adhoc-way init`
# corre en dos stages:
#   - Stage 0 (siempre, no requiere user.json) escribe directiva user-level
#     + SessionStart hook en cada vendor detectado, sincroniza state.json.
#   - Stage 1 (read-only sobre user.json) reporta estado de identidad.
#     Si user.json no existe o está malformado, no falla — solo loguea
#     "identidad pendiente"; el primer "hola" al agente IA gatilla el menú
#     onboarding y la completa via tuqui-adhoc.
#
# Por eso el bootstrap acá se reduce a invocar el binario. Versiones previas
# creaban un user.json parcial desde git config — ya no hace falta y de
# hecho era contraproducente (el agente podía interpretarlo como "identidad
# completa" y saltearse el onboarding).
bootstrap_adhoc_way_user() {
    if ! command -v adhoc-way >/dev/null 2>&1; then
        echo "AVISO: binario adhoc-way no instalado — skip bootstrap capa Usuario."
        return 0
    fi
    echo "Binario adhoc-way disponible: $(command -v adhoc-way) ($(adhoc-way --version 2>/dev/null || echo 'version desconocida'))"

    echo "Bootstrap: corriendo 'adhoc-way init'..."
    if ! adhoc-way init; then
        echo "WARN: adhoc-way init falló — la capa Usuario puede quedar incompleta."
    fi
}
bootstrap_adhoc_way_user

# Wrapper refresh-workspace — re-aplica la capa Usuario sin rebuild del
# devcontainer. Útil cuando se actualizó la versión de conventions del
# paquete adhoc-way y el dev quiere bajar el bloque managed sin esperar
# la próxima sesión. En v0.4 `init` es progresivo (Stage 0 no requiere
# user.json), así que el wrapper es trivial.
REFRESH_BIN="$HOME/.local/bin/refresh-workspace"
mkdir -p "$(dirname "$REFRESH_BIN")"
cat > "$REFRESH_BIN" <<'REFRESH_EOF'
#!/bin/bash
set -e
if ! command -v adhoc-way >/dev/null 2>&1; then
    echo "ERROR: binario adhoc-way no encontrado en PATH. El postStart lo instala via install_adhoc_way; revisá el log del postStart o instalalo a mano con 'npm install -g git+https://github.com/ingadhoc/adhoc-way.git'." >&2
    exit 1
fi
exec adhoc-way init "$@"
REFRESH_EOF
chmod +x "$REFRESH_BIN"
echo "refresh-workspace disponible en $REFRESH_BIN"

# Detección de proyectos del ecosistema mounteados (decisión §6 #11-#15
# del spec OBA bake en ingadhoc/adhoc-way#99). Reemplaza el patrón viejo
# `init_<scope>_ctx + ensure_ctx_clones` que clonaba repos adentro de
# `custom/<project>-ctx/` durante el poststart.
#
# Los mounts se generan auto en el HOST pre-rebuild via
# `discover-mounts.sh` (initializeCommand de devcontainer.json), que
# detecta presencia de paths del ecosistema y los emite a
# `docker-compose.auto-mounts.yml`. Convención de paths host por defecto
# (catálogo hardcodeado en discover-mounts.sh — config de este devcontainer):
#
#   ${HOME}/repositorios/devops/              → /home/odoo/custom/devops
#   ${HOME}/repositorios/adhoc-way/           → /home/odoo/custom/adhoc-way
#   ${HOME}/repositorios/oba/                 → /home/odoo/custom/oba
#   ${HOME}/repositorios/odumbo/              → /home/odoo/custom/odumbo
#   ${HOME}/repositorios/consultoria-tecnica/ → /home/odoo/custom/consultoria-tecnica
#
# Para paths no-default o repos fuera del catálogo, el dev declara mounts
# manuales en `docker-compose.override.yml` (opt-in, gitignored).
#
# Sin compat hacia atrás con paths legacy `custom/<project>-ctx/` (decisión
# §6 #14): JJS y AZ adaptan sus setups locales post-merge.
#
# Este helper corre adentro del container, post-mount: itera
# `custom/<project>/` con `AGENTS.md` y registra qué proyectos están
# activos. Las listas dinámicas del workspace las regenera `build_workspace`
# aparte, en custom/workspace-map.md (el AGENTS.md es symlink a oba-project).
#
# Decisión sobre hooks opt-in:
#   Se evaluó ejecutar automáticamente `<project>/scripts/devcontainer-
#   postcontainer.sh` por cada proyecto detectado, pero eso permitiría
#   ejecución implícita de código desde cualquier repo mounteado en
#   `custom/` con un AGENTS.md. Aun cuando los mounts vienen del host
#   del dev (su threat model propio), preferimos opt-in explícito antes
#   de habilitar auto-ejecución. Si emerge necesidad concreta, sumar
#   declaración explícita por proyecto en discover-mounts.sh o en una
#   whitelist ~/.adhoc/.
#
# Enlaza las skills que un repo montado ya trae commiteadas, para que el agente
# parado en `custom/` las vea (tarea 73985). No instala nada. Enlazar no es
# ejecutar código del repo: la decisión de arriba, de no correr sus scripts,
# queda intacta.
#
# Este script es `postCreateCommand`: el enlazado se rehace al crear el
# container, no en cada start. Una skill que un proyecto agregue después no
# aparece hasta el próximo rebuild. El `rm -rf` del inicio limpia los dos
# destinos, así que la función es idempotente y no deja restos.
link_project_skills() {
    local dir=$1 name=$2
    local src="" cand skill sname dest linked=0
    for cand in "$dir/.agents/skills" "$dir/.claude/skills"; do
        [[ -d "$cand" ]] && { src="$cand"; break; }
    done
    [[ -n "$src" ]] || return 0
    # El glob es `*` y no `*/` porque un symlink roto no matchea el de
    # directorios, y ese es justo el caso que hay que reportar.
    for skill in "$src"/*; do
        [[ -e "$skill" || -L "$skill" ]] || continue   # el glob no matcheó nada
        [[ -d "$skill" || -L "$skill" ]] || continue   # archivo suelto: no es una skill
        sname=$(basename "$skill")
        if [[ ! -f "$skill/SKILL.md" ]]; then
            echo "    WARN: '$sname' de $name no tiene SKILL.md alcanzable (enlace roto?) — la salteo."
            continue
        fi
        # Primero en llegar gana. El -L es necesario: un enlace roto no existe
        # para -e y se pisaría sin aviso.
        local ocupado="" motivo=""
        for dest in "$HOME/custom/.claude/skills" "$HOME/custom/.agents/skills"; do
            if [[ -e "$dest/$sname" || -L "$dest/$sname" ]]; then
                ocupado="$dest"
                # Un directorio real ahí no es el enlace de otro proyecto: es
                # una skill instalada en custom/ por error. Contra eso ln
                # anidaría el enlace adentro y saldría 0.
                [[ -d "$dest/$sname" && ! -L "$dest/$sname" ]] && motivo=" (directorio real, no un enlace)"
            fi
        done
        if [[ -n "$ocupado" ]]; then
            echo "    WARN: '$sname' de $name ya está en ${ocupado#"$HOME"/}$motivo — no la piso."
            continue
        fi
        # Verificado en el devcontainer: ante nombres iguales gana la del
        # catálogo (user-level), no la del proyecto.
        if [[ -e "$HOME/.claude/skills/$sname" ]]; then
            echo "    WARN: '$sname' de $name queda tapada por la homónima del catálogo — la del proyecto no se usa."
        fi
        for dest in "$HOME/custom/.claude/skills" "$HOME/custom/.agents/skills"; do
            mkdir -p "$dest"
            if ! ln -sfn "$skill" "$dest/$sname"; then
                echo "    WARN: no pude enlazar '$sname' en ${dest#"$HOME"/}."
                continue 2
            fi
        done
        linked=$((linked + 1))
    done
    [[ $linked -gt 0 ]] && echo "    $linked skill(s) enlazadas desde ${src#"$HOME"/custom/}"
    return 0
}

for_each_mounted_project() {
    local count=0
    local d name
    while IFS= read -r d; do
        [[ -n "$d" ]] || continue
        name=$(basename "$d")
        echo "  Proyecto mounteado: $name ($d/)"
        link_project_skills "$d" "$name"
        count=$((count + 1))
    done < <(mounted_project_dirs)
    echo "for_each_mounted_project: $count proyecto(s) detectado(s)."
}
for_each_mounted_project

# Reglas Claude Code desde proyecto oba mounteado.
#
# COPIA, no symlink: el cargador de `.claude/rules/` recorre el directorio por
# su cuenta y NO resuelve las entradas que son symlink — las saltea sin error.
# Verificado con una regla de prueba idéntica en las dos formas (misma carpeta,
# mismo cwd, Claude Code 2.1.258): como archivo real entra en contexto, como
# symlink no, sea el target absoluto o relativo. `custom/AGENTS.md` sigue siendo
# symlink porque a ese lo abre el agente con un Read normal, que sí lo resuelve.
#
# El dir se regenera en cada postCreate (ver el `rm -rf $HOME/custom/.claude`
# del bloque de limpieza), así que la copia no se pudre entre rebuilds.
#
# Recorre toda la carpeta en vez de nombrar un archivo: `oba/review/` es la
# fuente única declarada de estas reglas, y una regla nueva no debería requerir
# un PR acá. README.md queda afuera a propósito — documenta la carpeta, no es
# una regla, y al no tener frontmatter `paths:` entraría en TODAS las sesiones.
OBA_REVIEW_DIR="$HOME/custom/oba/review"
CLAUDE_RULES_DIR="$HOME/custom/.claude/rules"
if [[ -d "$OBA_REVIEW_DIR" ]]; then
    mkdir -p "$CLAUDE_RULES_DIR"
    rules_copiadas=0
    for rule in "$OBA_REVIEW_DIR"/*.md; do
        [[ -f "$rule" ]] || continue
        [[ "$(basename "$rule")" == "README.md" ]] && continue
        cp "$rule" "$CLAUDE_RULES_DIR/"
        rules_copiadas=$((rules_copiadas + 1))
    done
    echo "Rules copiadas a $CLAUDE_RULES_DIR: $rules_copiadas desde $OBA_REVIEW_DIR"
else
    echo "oba no mounteado o review/ no existe — skip rules."
fi

# Allow-list base de Claude Code (operaciones read-only) — reduce prompts
# durante demos / análisis. Idempotente: solo escribe si no existe el archivo.
# Si el dev tiene un settings.json propio, lo respeta.
# A futuro esto se promueve al template managed de adhoc-way (item ROADMAP).
CLAUDE_SETTINGS="$HOME/.claude/settings.json"
if [ ! -f "$CLAUDE_SETTINGS" ]; then
    mkdir -p "$(dirname "$CLAUDE_SETTINGS")"
    cat > "$CLAUDE_SETTINGS" <<'JSON'
{
  "permissions": {
    "allow": [
      "Read",
      "Glob",
      "Grep",
      "Bash(ls:*)",
      "Bash(find:*)",
      "Bash(cat:*)",
      "Bash(head:*)",
      "Bash(tail:*)",
      "Bash(wc:*)",
      "Bash(grep:*)",
      "Bash(rg:*)",
      "Bash(tree:*)",
      "Bash(file:*)",
      "Bash(stat:*)",
      "Bash(pwd)",
      "Bash(git status:*)",
      "Bash(git log:*)",
      "Bash(git diff:*)",
      "Bash(git show:*)",
      "Bash(git branch:*)",
      "Bash(git remote:*)",
      "Bash(git ls-files:*)",
      "Bash(git blame:*)",
      "Bash(git rev-parse:*)",
      "Bash(git stash list:*)",
      "Bash(git describe:*)",
      "Bash(git worktree list:*)",
      "Bash(git reflog:*)",
      "Bash(git ls-tree:*)",
      "Bash(git cat-file:*)",
      "Bash(git for-each-ref:*)",
      "Bash(git -C *)",
      "mcp__tuqui-adhoc__odoo_search_read",
      "mcp__tuqui-adhoc__odoo_read_group",
      "mcp__tuqui-adhoc__odoo_models_list",
      "mcp__tuqui-adhoc__odoo_search_count",
      "mcp__tuqui-adhoc__odoo_fields_get",
      "mcp__tuqui-adhoc__odoo_fields_batch",
      "mcp__tuqui-adhoc__odoo_schema_discover",
      "mcp__tuqui-adhoc__odoo_skills_directory",
      "mcp__tuqui-adhoc__odoo_skill_detail",
      "mcp__tuqui-adhoc__tuqui_context",
      "mcp__tuqui-adhoc__tuqui_guide"
    ]
  }
}
JSON
    echo "Allow-list base de Claude Code instalada en $CLAUDE_SETTINGS"
else
    echo "Claude Code settings.json ya existe — respeto config propia ($CLAUDE_SETTINGS)"
fi

if [[ "${R2_ENABLE_DEVOPS:-0}" == "1" ]]; then
    # kubectl
    if ! command -v kubectl &>/dev/null; then
        echo "Instalando kubectl..."
        KUBECTL_VERSION=$(curl -Ls https://dl.k8s.io/release/stable.txt)
        curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" -o /tmp/kubectl \
            && chmod +x /tmp/kubectl && sudo mv /tmp/kubectl /usr/local/bin/kubectl \
            && echo "kubectl ${KUBECTL_VERSION} instalado." \
            || echo "FALLO: no se pudo instalar kubectl"
    else
        echo "kubectl ya presente ($(kubectl version --client -o json 2>/dev/null | grep gitVersion | head -1 || echo '?'))."
    fi

    # helm
    if ! command -v helm &>/dev/null; then
        echo "Instalando helm..."
        curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash \
            && echo "helm $(helm version --short 2>/dev/null) instalado." \
            || echo "FALLO: no se pudo instalar helm"
    else
        echo "helm ya presente ($(helm version --short 2>/dev/null))."
    fi

    # Docker CLI — DooD: el socket del host está montado en /var/run/docker.sock.
    # usermod no toma efecto en la sesión actual; chmod 666 cubre el acceso inmediato.
    if ! command -v docker &>/dev/null; then
        echo "Instalando Docker CLI..."
        sudo apt-get -qq update \
            && sudo apt-get -qq install -y --no-install-recommends docker.io \
            && echo "Docker CLI instalado." \
            || echo "FALLO: no se pudo instalar Docker CLI"
    else
        echo "docker ya presente ($(docker --version 2>/dev/null))."
    fi
    if [ -S /var/run/docker.sock ]; then
        DOCKER_SOCK_GID=$(stat -c '%g' /var/run/docker.sock)
        if ! getent group docker &>/dev/null; then
            sudo groupadd -g "$DOCKER_SOCK_GID" docker
        elif [[ "$(getent group docker | cut -d: -f3)" != "$DOCKER_SOCK_GID" ]]; then
            sudo groupmod -g "$DOCKER_SOCK_GID" docker 2>/dev/null || true
        fi
        sudo usermod -aG docker odoo
        sudo chmod 666 /var/run/docker.sock
    fi

    # gcloud
    if ! command -v gcloud &>/dev/null; then
        echo "Instalando gcloud CLI..."
        sudo apt-get -qq update \
            && sudo apt-get -qq install -y --no-install-recommends apt-transport-https ca-certificates gnupg \
            && curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg \
                | sudo gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg \
            && echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" \
                | sudo tee /etc/apt/sources.list.d/google-cloud-sdk.list \
            && sudo apt-get -qq update \
            && sudo apt-get -qq install -y --no-install-recommends google-cloud-cli google-cloud-cli-gke-gcloud-auth-plugin \
            && echo "gcloud $(gcloud version --format='value("Google Cloud SDK")') instalado." \
            || echo "FALLO: no se pudo instalar gcloud"
    else
        echo "gcloud ya presente ($(gcloud version --format='value("Google Cloud SDK")' 2>/dev/null))."
    fi

    # Config del host → copia writable en el path canónico. Va afuera del if:
    # gcloud viene bakeado en la imagen, así que el camino normal es el `else`.
    # El mount del host es read-only y gcloud necesita escribir para renovar la
    # sesión; el racional completo está en el script.
    /scripts/user/gcloud-sync.sh || true
fi

if [[ "${AD_DEV_MODE:-}" == "MASTER" ]]; then
    echo "Running in master mode"
    ~/.resources/entrypoint
fi

exit 0
