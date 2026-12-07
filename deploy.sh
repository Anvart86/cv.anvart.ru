#!/usr/bin/env bash
# deploy.sh — обёртка для привычного `bash deploy.sh` из корня репозитория.
# Настоящий скрипт выкатки — tools/deploy.sh (см. его заголовок и --help).

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

exec bash "$SCRIPT_DIR/tools/deploy.sh" "$@"
