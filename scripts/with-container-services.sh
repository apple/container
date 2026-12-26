#!/bin/bash
# Copyright © 2026 Apple Inc. and the container project authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#   https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

usage() {
    cat <<EOT
Usage: $(basename "$0") --install-root DIR [options] -- command [args...]

Stops any running container services, starts the services from an install root, runs a
command, and stops the services again. The command's exit status is the script's.

Options:
    --install-root DIR       Install root to start the services from. Required. The
                             container CLI is DIR/bin/container.
    --app-root DIR           Application data root. When not set, the default root is used.
    --log-root DIR           Log root. When not set, the macOS log facility is used.
    --clean                  Remove everything under the application root before starting.
    --clean-keep-kernels     Like --clean, but keep the kernels directory.
    --start-env NAME=VALUE   Set an environment variable for the start command only.
                             May be repeated.
    --timeout SECONDS        How long to wait for the services to start. Default: 60.
    --debug                  Run the container CLI with --debug.
    -h, --help               Show this help message.

The command runs with CONTAINER_APP_ROOT set when --app-root is given.
EOT
    exit "${1:-1}"
}

INSTALL_ROOT=""
APP_ROOT=""
LOG_ROOT=""
CLEAN=""
TIMEOUT=60
DEBUG=false
START_ENV=()

need_value() {
    if [[ $2 -lt 2 ]]; then
        echo "Option $1 requires an argument." >&2
        usage 1
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --install-root)
            need_value "$1" $#
            INSTALL_ROOT="$2"
            shift 2
            ;;
        --app-root)
            need_value "$1" $#
            APP_ROOT="$2"
            shift 2
            ;;
        --log-root)
            need_value "$1" $#
            LOG_ROOT="$2"
            shift 2
            ;;
        --clean)
            CLEAN="all"
            shift
            ;;
        --clean-keep-kernels)
            CLEAN="keep-kernels"
            shift
            ;;
        --start-env)
            need_value "$1" $#
            if [[ "$2" != *=* ]]; then
                echo "Option $1 expects NAME=VALUE, got: $2" >&2
                usage 1
            fi
            START_ENV+=("$2")
            shift 2
            ;;
        --timeout)
            need_value "$1" $#
            TIMEOUT="$2"
            shift 2
            ;;
        --debug)
            DEBUG=true
            shift
            ;;
        -h|--help)
            usage 0
            ;;
        --)
            shift
            break
            ;;
        *)
            echo "Invalid option: $1" >&2
            usage 1
            ;;
    esac
done

if [[ -z "$INSTALL_ROOT" ]]; then
    echo "--install-root is required." >&2
    usage 1
fi
if [[ $# -eq 0 ]]; then
    echo "A command to run is required after --." >&2
    usage 1
fi
if [[ -n "$CLEAN" && -z "$APP_ROOT" ]]; then
    echo "--clean and --clean-keep-kernels need --app-root." >&2
    usage 1
fi
case "$APP_ROOT" in
    "/"|"$HOME")
        if [[ -n "$CLEAN" ]]; then
            echo "Refusing to clean $APP_ROOT." >&2
            exit 1
        fi
        ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONTAINER="$INSTALL_ROOT/bin/container"
if [[ ! -x "$CONTAINER" ]]; then
    echo "No container CLI at $CONTAINER. Build and install it first." >&2
    exit 1
fi

STARTED=false

# Stops the services however the script ends, and keeps the exit status.
cleanup() {
    local status=$?
    trap - EXIT
    if $STARTED; then
        echo "Ensuring container services are stopped after the command..."
        "$SCRIPT_DIR/ensure-container-stopped.sh"
    fi
    exit $status
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

echo "Ensuring container services are stopped before the command..."
"$CONTAINER" system stop && sleep 3 && "$SCRIPT_DIR/ensure-container-stopped.sh" || exit $?

if [[ -n "$APP_ROOT" ]]; then
    mkdir -p "$APP_ROOT" || exit $?
    case "$CLEAN" in
        all)
            echo "Clearing application data under $APP_ROOT..."
            find "$APP_ROOT" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || exit $?
            ;;
        keep-kernels)
            echo "Clearing application data under $APP_ROOT (preserving kernels)..."
            find "$APP_ROOT" -mindepth 1 -maxdepth 1 ! -name kernels -exec rm -rf {} + || exit $?
            ;;
    esac
fi

CLI_ARGS=()
if $DEBUG; then
    CLI_ARGS+=(--debug)
fi
START_ARGS=(--timeout "$TIMEOUT" --enable-kernel-install --install-root "$INSTALL_ROOT")
if [[ -n "$APP_ROOT" ]]; then
    START_ARGS+=(--app-root "$APP_ROOT")
fi
if [[ -n "$LOG_ROOT" ]]; then
    START_ARGS+=(--log-root "$LOG_ROOT")
fi

echo "Starting container services from $INSTALL_ROOT..."
STARTED=true
env "${START_ENV[@]}" "$CONTAINER" "${CLI_ARGS[@]}" system start "${START_ARGS[@]}" || exit $?

if [[ -n "$APP_ROOT" ]]; then
    export CONTAINER_APP_ROOT="$APP_ROOT"
fi
"$@"
exit $?
