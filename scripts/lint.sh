#!/usr/bin/env bash
# Run shellcheck over every shell script and check that the generated files
# (dkms.conf, depmod.conf, udev rule) match config.env.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname -- "${BASH_SOURCE[0]}")/lib.sh"

require_non_root

SHELLCHECK=$(command -v shellcheck || true)
if [[ -z $SHELLCHECK && -x $HOME/.local/share/venvs/shellcheck/bin/shellcheck ]]; then
    SHELLCHECK=$HOME/.local/share/venvs/shellcheck/bin/shellcheck
fi
[[ -n $SHELLCHECK ]] || die "shellcheck not found. Install it as your user:
  pip install --user shellcheck-py
or, if pip is not available:
  python3 -m venv ~/.local/share/venvs/shellcheck && ~/.local/share/venvs/shellcheck/bin/pip install shellcheck-py"

cd "$PROJECT_ROOT"
mapfile -t scripts < <(git ls-files --cached --others --exclude-standard -- '*.sh' config.env)
[[ ${#scripts[@]} -gt 0 ]] || die "no scripts found"

info "shellcheck ($("$SHELLCHECK" --version | sed -n 's/^version: //p')) on: ${scripts[*]}"
"$SHELLCHECK" -x -P SCRIPTDIR -s bash "${scripts[@]}"

mapfile -t pyfiles < <(git ls-files --cached --others --exclude-standard -- '*.py')
if [[ ${#pyfiles[@]} -gt 0 ]]; then
    RUFF=$(command -v ruff || true)
    if [[ -z $RUFF && -x $HOME/.local/share/venvs/shellcheck/bin/ruff ]]; then
        RUFF=$HOME/.local/share/venvs/shellcheck/bin/ruff
    fi
    [[ -n $RUFF ]] || die "ruff not found (pip install --user ruff, or into the shellcheck venv)"
    info "ruff on: ${pyfiles[*]}"
    "$RUFF" check --select E,F,W,B --line-length 120 "${pyfiles[@]}"
fi

if [[ -f $DKMS_CONF ]]; then
    info "checking generated files against config.env"
    check_rendered
fi
info "lint OK"
