#!/bin/bash

# Ensure persistent cache directories exist on host
BUNKER_CACHE="${BUNKER_CACHE:-$HOME/.bunker-cache}"
# Backward compatibility: link existing ~/.claude-cache if present and ~/.bunker-cache is missing
if [ ! -e "$BUNKER_CACHE" ] && [ -d "$HOME/.claude-cache" ]; then
    ln -s "$HOME/.claude-cache" "$BUNKER_CACHE" 2>/dev/null || true
fi

mkdir -p "$BUNKER_CACHE"/.claude-docker-state
mkdir -p "$BUNKER_CACHE"/.codex-docker-state
mkdir -p "$BUNKER_CACHE"/.antigravity-docker-state
# Antigravity CLI keeps its auth and config under ~/.gemini, not ~/.antigravity
mkdir -p "$BUNKER_CACHE"/.gemini-docker-state
mkdir -p "$BUNKER_CACHE"/.qwen-docker-state
mkdir -p "$BUNKER_CACHE"/.grok-docker-state
mkdir -p "$BUNKER_CACHE"/.npm-docker-cache
mkdir -p "$BUNKER_CACHE"/.gopath-docker-cache
mkdir -p "$BUNKER_CACHE"/.composer-docker-cache
mkdir -p "$BUNKER_CACHE"/.playwright-docker-cache

# Locate this script even when it is sourced from zsh (the macOS default shell),
# where BASH_SOURCE is unset. Without this SCRIPT_DIR silently becomes $PWD,
# .env is never found and every setting falls back to its default.
if [ -n "${BASH_SOURCE[0]}" ]; then
    _bunker_src="${BASH_SOURCE[0]}"
elif [ -n "$ZSH_VERSION" ]; then
    eval '_bunker_src="${(%):-%x}"'
else
    _bunker_src="$0"
fi
SCRIPT_DIR="$(cd "$(dirname "$_bunker_src")" && pwd)"
unset _bunker_src

# Resolve comma-separated PROJECTS_DIRS from .env or fallback to $HOME/projects
resolve_project_dirs() {
    local env_override="$PROJECTS_DIRS"
    if [ -f "$SCRIPT_DIR/.env" ]; then
        set -a
        source "$SCRIPT_DIR/.env"
        set +a
    fi
    if [ -n "$env_override" ]; then
        PROJECTS_DIRS="$env_override"
    fi

    local raw_dirs="${PROJECTS_DIRS:-$HOME/projects}"
    # Split on commas without touching IFS: zsh does not word-split unquoted
    # variables, and a bare IFS= assignment would leak into the sourcing shell.
    DIRS_ARRAY=()
    local raw_dir
    while IFS= read -r raw_dir; do
        DIRS_ARRAY+=("$raw_dir")
    done <<< "$(printf '%s' "$raw_dirs" | tr ',' '\n')"

    PROJECT_MOUNTS=()
    PROJECT_MAPPINGS=()
    local used_mounts=()

    for raw_dir in "${DIRS_ARRAY[@]}"; do
        # Trim whitespace and expand ~ to $HOME
        local dir="$(echo "$raw_dir" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        dir="${dir/#\~/$HOME}"

        if [ -n "$dir" ]; then
            mkdir -p "$dir"
            local abs_host="$(cd "$dir" 2>/dev/null && pwd || echo "$dir")"
            local bname="$(basename "$abs_host")"
            local c_mount="/$bname"

            # Avoid container mount point collisions
            local idx=1
            while [[ " ${used_mounts[*]} " =~ " ${c_mount} " ]]; do
                c_mount="/${bname}-${idx}"
                idx=$((idx + 1))
            done

            used_mounts+=("$c_mount")
            PROJECT_MOUNTS+=("-v" "$abs_host:$c_mount")
            PROJECT_MAPPINGS+=("$abs_host|$c_mount")
        fi
    done
}

# Resolve target directory inside the container based on user input or $PWD
resolve_target_dir() {
    local input_path="$1"
    resolve_project_dirs

    # ${arr[@]:0:1} is the first element in both bash and zsh; ${arr[0]} is
    # empty in zsh, whose arrays start at 1.
    local default_container_mount="/projects"
    if [ ${#PROJECT_MAPPINGS[@]} -gt 0 ]; then
        local first_mapping="${PROJECT_MAPPINGS[@]:0:1}"
        default_container_mount="${first_mapping##*|}"
    fi

    # 1. If user provided a specific folder name or path
    if [ -n "$input_path" ]; then
        # Check if input_path is a path on the host system
        if [ -d "$input_path" ]; then
            local abs_input="$(cd "$input_path" 2>/dev/null && pwd)"
            for mapping in "${PROJECT_MAPPINGS[@]}"; do
                local h_dir="${mapping%%|*}"
                local c_dir="${mapping##*|}"
                if [[ "$abs_input" == "$h_dir"* ]]; then
                    local rel="${abs_input#$h_dir}"
                    echo "${c_dir}${rel}"
                    return 0
                fi
            done
        fi

        # Check if input_path is a subfolder inside any of the mapped host project directories
        for mapping in "${PROJECT_MAPPINGS[@]}"; do
            local h_dir="${mapping%%|*}"
            local c_dir="${mapping##*|}"
            if [ -d "$h_dir/$input_path" ]; then
                echo "$c_dir/$input_path"
                return 0
            fi
        done

        # Fallback to default mount point + subpath
        echo "$default_container_mount/$input_path"
        return 0
    fi

    # 2. If no argument provided, check if current working directory ($PWD) is inside a mapped directory
    for mapping in "${PROJECT_MAPPINGS[@]}"; do
        local h_dir="${mapping%%|*}"
        local c_dir="${mapping##*|}"
        if [[ "$PWD" == "$h_dir"* ]]; then
            local rel="${PWD#$h_dir}"
            echo "${c_dir}${rel}"
            return 0
        fi
    done

    # 3. Fallback to the first project mount
    echo "$default_container_mount"
}

resolve_gitlab_config() {
    if [ -f "$SCRIPT_DIR/.env" ]; then
        set -a
        source "$SCRIPT_DIR/.env"
        set +a
    fi

    GITLAB_URL="${GITLAB_URL:-https://gitlab.com}"
    
    GITLAB_HOST=$(echo "$GITLAB_URL" | sed -e 's|^[^:]*://||' -e 's|/.*$||' -e 's|:.*$||')
}

# Resolve container resource limits (overridable via .env or environment)
resolve_resource_limits() {
    # Hard ceiling on RAM. The container is OOM-killed past this.
    BUNKER_MEMORY="${BUNKER_MEMORY:-8g}"

    # RAM + swap combined. Keeps a small swap cushion so a transient spike
    # degrades instead of killing a running agent mid-session.
    BUNKER_MEMORY_SWAP="${BUNKER_MEMORY_SWAP:-10g}"

    # CPU quota. This throttles, it does not kill: a runaway build loop keeps
    # running, just never past this many cores.
    BUNKER_CPUS="${BUNKER_CPUS:-4}"

    # Process ceiling. Far above anything a real toolchain needs (node, npm,
    # playwright, parallel agent sessions), low enough that a fork bomb dies
    # before it eats the host PID space.
    BUNKER_PIDS="${BUNKER_PIDS:-4096}"

    # /dev/shm. Docker defaults to 64m, which is not enough for Chromium.
    BUNKER_SHM="${BUNKER_SHM:-1g}"
}

# Make sure the Docker daemon is actually up.
# After a macOS restart Docker Desktop does not come back on its own unless
# "Start Docker Desktop when you sign in" is enabled, and the stale
# ~/.docker/run/docker.sock left behind makes every docker call fail with
# "Cannot connect to the Docker daemon" instead of something readable.
ensure-docker() {
    docker info >/dev/null 2>&1 && return 0

    if [ "$(uname -s)" != "Darwin" ] || [ ! -d /Applications/Docker.app ]; then
        echo "Docker daemon is not running. Start it and retry." >&2
        return 1
    fi

    echo "Docker daemon is down, starting Docker Desktop..."
    open -a Docker || { echo "Failed to launch Docker Desktop." >&2; return 1; }

    local waited=0
    local timeout="${BUNKER_DOCKER_TIMEOUT:-120}"
    while [ "$waited" -lt "$timeout" ]; do
        if docker info >/dev/null 2>&1; then
            echo "Docker daemon is up (${waited}s)."
            return 0
        fi
        sleep 2
        waited=$((waited + 2))
    done

    echo "Docker daemon did not come up within ${timeout}s." >&2
    return 1
}

# Build docker image
build-bunker() {
    ensure-docker || return 1
    docker build --no-cache -t agent-bunker -t claude-env "$SCRIPT_DIR" || return 1

    # The container is no longer --rm, so a stale one would keep running the old
    # image forever. Drop it here; start-bunker recreates it from the new image.
    if docker ps -a --format '{{.Names}}' | grep -q "^agent-bunker$"; then
        echo "Removing the container built from the previous image..."
        docker rm -f agent-bunker >/dev/null 2>&1 || true
    fi
}

# Remove the container so the next start recreates it from scratch.
# Needed after changing .env, PROJECTS_DIRS or resource limits: a reused
# container keeps the environment and mounts it was created with.
recreate-bunker() {
    ensure-docker || return 1
    docker rm -f agent-bunker >/dev/null 2>&1 || true
    start-bunker
}

# Desired host:container bind mounts, sorted, one per line. Used to detect that
# an existing container was created with a different set of project mounts.
desired_mount_signature() {
    {
        local mapping
        for mapping in "${PROJECT_MAPPINGS[@]}"; do
            echo "${mapping%%|*}:${mapping##*|}"
        done
        echo "$BUNKER_CACHE/.claude-docker-state:/home/devuser/.claude"
        echo "$BUNKER_CACHE/.codex-docker-state:/home/devuser/.codex"
        echo "$BUNKER_CACHE/.antigravity-docker-state:/home/devuser/.antigravity"
        echo "$BUNKER_CACHE/.gemini-docker-state:/home/devuser/.gemini"
        echo "$BUNKER_CACHE/.qwen-docker-state:/home/devuser/.qwen"
        echo "$BUNKER_CACHE/.grok-docker-state:/home/devuser/.grok"
        echo "$BUNKER_CACHE/.npm-docker-cache:/home/devuser/.npm"
        echo "$BUNKER_CACHE/.gopath-docker-cache:/home/devuser/go"
        echo "$BUNKER_CACHE/.composer-docker-cache:/home/devuser/.cache/composer"
        echo "$BUNKER_CACHE/.playwright-docker-cache:/home/devuser/.cache/ms-playwright"
    } | sort
}

# Environment passed into the container, as docker run -e arguments.
# Built as an array so optional keys stay separate words in both bash and zsh
# (zsh does not word-split an unquoted ${VAR:+-e VAR=...} expansion).
build_container_env() {
    CONTAINER_ENV=(
        -e DB_HOST=host.docker.internal
        -e DB_PORT=5432
        -e OPENAI_API_KEY="$OPENAI_API_KEY"
        -e GEMINI_API_KEY="$GEMINI_API_KEY"
    )
    # Declared once outside the loop: zsh prints an existing local (val='...')
    # when it is redeclared without a value.
    local key val
    for key in ANTHROPIC_API_KEY BAILIAN_CODING_PLAN_API_KEY XAI_API_KEY GROK_DEPLOYMENT_KEY GIT_USER_NAME GIT_USER_EMAIL; do
        eval "val=\"\${$key}\""
        [ -n "$val" ] && CONTAINER_ENV+=(-e "$key=$val")
    done
    CONTAINER_ENV+=(
        -e GITLAB_URL="$GITLAB_URL"
        -e GITLAB_HOST="$GITLAB_HOST"
        -e GITLAB_TOKEN="$GITLAB_TOKEN"
        -e GITLAB_USER="$GITLAB_USER"
        -e ALLOW_LOCAL_DB_ACCESS="${ALLOW_LOCAL_DB_ACCESS:-true}"
    )
}

# Checksum of the container environment, stored as a label on the container so
# an edited .env is noticed and the container recreated instead of restarted.
container_env_signature() {
    printf '%s\n' "${CONTAINER_ENV[@]}" | cksum | cut -d' ' -f1
}

# Start bunker workspace container
start-bunker() {
    ensure-docker || return 1

    resolve_project_dirs
    resolve_gitlab_config
    resolve_resource_limits
    build_container_env

    local wanted_env
    wanted_env="$(container_env_signature)"

    # Check if container is already running. A running container is never
    # recreated here: that would kill agent sessions open in other terminals.
    # Warn instead when .env or PROJECTS_DIRS no longer match what it was
    # created with: a project added to PROJECTS_DIRS is not mounted until then.
    if docker ps --format '{{.Names}}' | grep -q "^agent-bunker$"; then
        local running_env running_mounts
        running_env="$(docker inspect -f '{{index .Config.Labels "bunker.env-signature"}}' agent-bunker 2>/dev/null)"
        running_mounts="$(docker inspect -f '{{range .Mounts}}{{.Source}}:{{.Destination}}{{"\n"}}{{end}}' agent-bunker 2>/dev/null | sort)"
        if [ "$running_mounts" != "$(desired_mount_signature)" ]; then
            echo "WARNING: the running agent-bunker container was created with other project" >&2
            echo "         mounts than PROJECTS_DIRS in .env, new directories are not mounted." >&2
            echo "         Close agent sessions and run: recreate-bunker   (or ./start.sh recreate)" >&2
        elif [ "$running_env" != "$wanted_env" ]; then
            echo "WARNING: the running agent-bunker container does not match .env" >&2
            echo "         (created before .env was changed). Close agent sessions and run:" >&2
            echo "         recreate-bunker   (or ./start.sh recreate)" >&2
        fi
        return 0
    fi

    # Fallback image check
    local image_name="agent-bunker"
    if ! docker image inspect "$image_name" >/dev/null 2>&1 && docker image inspect "claude-env" >/dev/null 2>&1; then
        image_name="claude-env"
    fi

    # Restart an existing stopped container rather than creating a new one.
    # The container is not --rm anymore, so its writable layer survives a host
    # reboot along with anything a CLI wrote outside the mounted state dirs.
    # Recreate it only when the image, the project mounts or the environment
    # changed under it.
    if docker ps -a --format '{{.Names}}' | grep -q "^agent-bunker$"; then
        local container_image wanted_image container_mounts wanted_mounts container_env
        container_image="$(docker inspect -f '{{.Image}}' agent-bunker 2>/dev/null)"
        wanted_image="$(docker image inspect -f '{{.Id}}' "$image_name" 2>/dev/null)"
        container_mounts="$(docker inspect -f '{{range .Mounts}}{{.Source}}:{{.Destination}}{{"\n"}}{{end}}' agent-bunker 2>/dev/null | sort)"
        wanted_mounts="$(desired_mount_signature)"
        container_env="$(docker inspect -f '{{index .Config.Labels "bunker.env-signature"}}' agent-bunker 2>/dev/null)"

        if [ -n "$container_image" ] && [ "$container_image" = "$wanted_image" ] \
           && [ "$container_mounts" = "$wanted_mounts" ] \
           && [ "$container_env" = "$wanted_env" ]; then
            echo "Restarting the existing agent-bunker container..."
            docker start agent-bunker >/dev/null && return 0
            echo "Existing container failed to start, recreating it..."
        else
            echo "Container is stale (image, mounts or .env changed), recreating it..."
        fi

        docker rm -f agent-bunker >/dev/null 2>&1 || true
    fi

    echo "Starting agent-bunker container with mapped project directories:"
    for mapping in "${PROJECT_MAPPINGS[@]}"; do
        echo "  - Host: ${mapping%%|*} -> Container: ${mapping##*|}"
    done

    docker run -d \
        --name agent-bunker \
        --memory="$BUNKER_MEMORY" \
        --memory-swap="$BUNKER_MEMORY_SWAP" \
        --cpus="$BUNKER_CPUS" \
        --pids-limit="$BUNKER_PIDS" \
        --shm-size="$BUNKER_SHM" \
        --cap-add=NET_ADMIN \
        --add-host=host.docker.internal:host-gateway \
        --label bunker.env-signature="$wanted_env" \
        "${CONTAINER_ENV[@]}" \
        -p 13000:3000 \
        -p 15173:5173 \
        -p 18000:8000 \
        -p 18080:8080 \
        -p 18025:8025 \
        -p 11025:1025 \
        -p 1455:1455 \
        "${PROJECT_MOUNTS[@]}" \
        -v "$BUNKER_CACHE"/.claude-docker-state:/home/devuser/.claude \
        -v "$BUNKER_CACHE"/.codex-docker-state:/home/devuser/.codex \
        -v "$BUNKER_CACHE"/.antigravity-docker-state:/home/devuser/.antigravity \
        -v "$BUNKER_CACHE"/.gemini-docker-state:/home/devuser/.gemini \
        -v "$BUNKER_CACHE"/.qwen-docker-state:/home/devuser/.qwen \
        -v "$BUNKER_CACHE"/.grok-docker-state:/home/devuser/.grok \
        -v "$BUNKER_CACHE"/.npm-docker-cache:/home/devuser/.npm \
        -v "$BUNKER_CACHE"/.gopath-docker-cache:/home/devuser/go \
        -v "$BUNKER_CACHE"/.composer-docker-cache:/home/devuser/.cache/composer \
        -v "$BUNKER_CACHE"/.playwright-docker-cache:/home/devuser/.cache/ms-playwright \
        "$image_name" tail -f /dev/null
}

# Stop bunker workspace container. The container itself is kept so the next
# start reuses it; use recreate-bunker to throw it away.
stop-bunker() {
    echo "Stopping agent-bunker container..."
    docker stop agent-bunker 2>/dev/null || docker stop claude-workspace 2>/dev/null || true
}

# Fail early with a readable message when the target directory is not mounted
# in the container, instead of the cryptic OCI "chdir ... no such file" error.
ensure_target_dir() {
    docker exec agent-bunker test -d "$1" && return 0
    echo "ERROR: $1 does not exist inside agent-bunker." >&2
    echo "       Add its host directory to PROJECTS_DIRS in .env and run: recreate-bunker" >&2
    return 1
}

# Open bash shell inside container in target project directory
bunker-shell() {
    local target_dir
    target_dir="$(resolve_target_dir "$1")"
    start-bunker || return 1
    ensure_target_dir "$target_dir" || return 1
    echo "Opening bash shell inside AgentBunker in: $target_dir"
    docker exec -it -w "$target_dir" agent-bunker /bin/bash
}

# True when $1 names a project directory: a host path or a subfolder of a
# mapped project root. Anything else (a prompt, a /skill call) is not a target.
_bunker_is_target() {
    [ -n "$1" ] || return 1
    [[ "$1" == -* ]] && return 1
    [ -d "$1" ] && return 0
    resolve_project_dirs
    local mapping
    for mapping in "${PROJECT_MAPPINGS[@]}"; do
        [ -d "${mapping%%|*}/$1" ] && return 0
    done
    return 1
}

# Launch Claude autonomous agent inside container in target directory.
# The first argument is the target only when it is an existing directory, so
# `bunker "/some-skill https://..."` starts Claude with that prompt in $PWD.
bunker() {
    local target_input=""
    local agent_args=()

    if [ $# -gt 0 ] && _bunker_is_target "$1"; then
        target_input="$1"
        shift
    fi

    agent_args=("$@")

    local target_dir
    target_dir="$(resolve_target_dir "$target_input")"

    start-bunker || return 1
    ensure_target_dir "$target_dir" || return 1
    echo "Launching Claude Code inside AgentBunker in: $target_dir"
    docker exec -it -w "$target_dir" agent-bunker claude --dangerously-skip-permissions "${agent_args[@]}"
}

# Background Claude jobs in the current project: run, status, answer, cancel.
# The jobs live in the container and outlive this terminal; see README.
bunker-batch() {
    # Docker Desktop prints "What's next" hints after docker exec; they only add noise here.
    local DOCKER_CLI_HINTS=false
    export DOCKER_CLI_HINTS
    local target_dir mapping inside=""
    resolve_project_dirs
    for mapping in "${PROJECT_MAPPINGS[@]}"; do
        [[ "$PWD" == "${mapping%%|*}"* ]] && inside=1
    done
    if [ -z "$inside" ]; then
        echo "ERROR: run bunker-batch from a project inside PROJECTS_DIRS: jobs write their results there." >&2
        return 1
    fi
    target_dir="$(resolve_target_dir "")"

    start-bunker || return 1
    ensure_target_dir "$target_dir" || return 1
    # Always ship the current script, so a change does not need an image rebuild.
    docker cp "$SCRIPT_DIR/bunker-batch" agent-bunker:/usr/local/bin/bunker-batch >/dev/null || return 1

    local tty_flags=(-i)
    [ -t 0 ] && [ -t 1 ] && tty_flags=(-it)

    if [ "$1" = "answer" ] && [ $# -eq 1 ]; then
        # All open questions in one file, edited on the host, then sent.
        docker exec "${tty_flags[@]}" -e BUNKER_BATCH_EDITOR_FLOW=1 -w "$target_dir" agent-bunker \
            bunker-batch answer || return $?
        if [ -f "$PWD/bunker-answers.md" ]; then
            sh -c "${EDITOR:-vi} \"\$1\"" sh "$PWD/bunker-answers.md" || return $?
            docker exec "${tty_flags[@]}" -w "$target_dir" agent-bunker bunker-batch answer --send || return $?
        fi
    else
        docker exec "${tty_flags[@]}" -w "$target_dir" agent-bunker bunker-batch "$@" || return $?
    fi
    _bunker_batch_keep_awake
}

# On macOS keep the Mac awake while any background job is queued or running:
# a sleeping Mac pauses Docker and the jobs with it.
_bunker_batch_keep_awake() {
    command -v caffeinate >/dev/null 2>&1 || return 0
    docker exec agent-bunker bunker-batch _active >/dev/null 2>&1 || return 0
    local pidfile="$BUNKER_CACHE/bunker-batch-awake.pid"
    if [ -f "$pidfile" ] && kill -0 "$(cat "$pidfile")" 2>/dev/null; then
        return 0
    fi
    (
        nohup caffeinate -i sh -c \
            'while docker exec agent-bunker bunker-batch _active >/dev/null 2>&1; do sleep 60; done' \
            >/dev/null 2>&1 &
        echo $! > "$pidfile"
    )
}

# Launch OpenAI Codex CLI inside container
bunker-codex() {
    local target_input=""
    local agent_args=()

    if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
        target_input="$1"
        shift
    fi

    agent_args=("$@")

    local target_dir
    target_dir="$(resolve_target_dir "$target_input")"

    start-bunker || return 1
    ensure_target_dir "$target_dir" || return 1
    echo "Launching Codex CLI inside AgentBunker in: $target_dir"
    docker exec -it -w "$target_dir" agent-bunker codex "${agent_args[@]}"
}

# Launch Antigravity CLI (Gemini) inside container
bunker-agy() {
    local target_input=""
    local agent_args=()

    if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
        target_input="$1"
        shift
    fi

    agent_args=("$@")

    local target_dir
    target_dir="$(resolve_target_dir "$target_input")"

    start-bunker || return 1
    ensure_target_dir "$target_dir" || return 1
    echo "Launching Antigravity CLI inside AgentBunker in: $target_dir"
    docker exec -it -w "$target_dir" agent-bunker agy "${agent_args[@]}"
}

# Launch Qwen Code inside container
bunker-qwen() {

    local target_input=""
    local agent_args=()

    if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
        target_input="$1"
        shift
    fi

    agent_args=("$@")

    local target_dir
    target_dir="$(resolve_target_dir "$target_input")"

    start-bunker || return 1
    ensure_target_dir "$target_dir" || return 1

    echo "Launching Qwen Code inside AgentBunker in: $target_dir"

    docker exec -it \
        -w "$target_dir" \
        agent-bunker \
        qwen "${agent_args[@]}"
}

# Launch Grok CLI (x.ai) inside container
bunker-x() {
    local target_input=""
    local agent_args=()

    if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
        target_input="$1"
        shift
    fi

    agent_args=("$@")

    local target_dir
    target_dir="$(resolve_target_dir "$target_input")"

    start-bunker || return 1
    ensure_target_dir "$target_dir" || return 1

    echo "Launching Grok CLI inside AgentBunker in: $target_dir"

    docker exec -it \
        -w "$target_dir" \
        agent-bunker \
        grok --always-approve "${agent_args[@]}"
}

# Backward compatibility aliases
start-claude-env() { start-bunker "$@"; }
stop-claude-env() { stop-bunker "$@"; }
build-claude-env() { build-bunker "$@"; }

# If script is executed directly (not sourced), execute start-bunker by default
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "$1" in
        build)
            build-bunker
            ;;
        stop)
            stop-bunker
            ;;
        recreate)
            recreate-bunker
            ;;
        shell)
            shift
            bunker-shell "$@"
            ;;
        codex)
            shift
            bunker-codex "$@"
            ;;
        agy|antigravity|gemini)
            shift
            bunker-agy "$@"
            ;;
        qwen)
            shift
            bunker-qwen "$@"
            ;;
        x|grok)
            shift
            bunker-x "$@"
            ;;
        batch)
            shift
            bunker-batch "$@"
            ;;
        bunker|claude|run)
            shift
            bunker "$@"
            ;;
        *)
            start-bunker
            ;;
    esac
fi