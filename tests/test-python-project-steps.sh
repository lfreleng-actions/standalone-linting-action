#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 The Linux Foundation
#
# Fixtures for the 'Plan Python project preparation' and 'Prepare
# Python project' steps in action.yaml, and for the validate step's
# rules on their inputs.
#
# The plan step decides whether path_prefix is a Python project to
# prepare and whether <path_prefix>/.venv may be created; the prepare
# step installs with 'uv sync --locked'. This suite runs each step on
# its own, the prepare step with a real uv and no network: every
# dependency is a wheel built here or a source tree whose in-tree
# build backend leaves a marker file when it runs, so a case shows
# whether installing executed code from the project or its
# dependencies. One case serves a wheel over HTTP, locks against it,
# then stops the server, for a download that fails.
#
# The steps are EXTRACTED from action.yaml by tests/lib/action-step.sh,
# never copied. Workspaces are real git repositories, since detection
# asks git which files are tracked and which it ignores.
#
# Needs uv on PATH, or named by UV_BIN: a failure without it, never a
# skip.
#
# Usage: bash tests/test-python-project-steps.sh

set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "${script_dir}/.." && pwd)"
action="${repo_root}/action.yaml"

# shellcheck source=tests/lib/action-step.sh
. "${script_dir}/lib/action-step.sh"

if [ ! -f "${action}" ]; then
    echo "ERROR: action not found: ${action}" >&2
    exit 1
fi

action_step_python

uv_bin="${UV_BIN:-$(command -v uv || true)}"
if [ -z "${uv_bin}" ]; then
    echo 'ERROR: uv is needed to run this suite; install it, or name' >&2
    echo '       it with UV_BIN' >&2
    exit 1
fi
uv_bin="$(realpath -e -- "${uv_bin}")"
# The interpreter the step hands uv, as the 'Install Python' step
# reports one: a base interpreter by absolute path, never a virtual
# environment's, whose python a new environment would not link to.
python_bin="$(python3 -I -c \
    'import sys; print(getattr(sys, "_base_executable", sys.executable))' \
    2> /dev/null || true)"
if [ -z "${python_bin}" ]; then
    echo 'ERROR: python3 is needed to run this suite' >&2
    exit 1
fi

workdir="$(mktemp -d)"
server_pid=''
cleanup() {
    if [ -n "${server_pid}" ]; then
        kill "${server_pid}" 2> /dev/null || true
    fi
    rm -rf "${workdir}"
}
trap cleanup EXIT

# load_step <id> <prefix>: extracts the step, sets <prefix>_script,
# <prefix>_env (the default environment) and <prefix>_known.
load_step() {
    local id="$1" prefix="$2" entry known=' '
    local -a env_list=()
    action_step_extract "${action}" "${id}" "${workdir}/${id}.sh" \
        "${workdir}/${id}.defaults"
    while IFS= read -r -d '' entry; do
        env_list+=("${entry}")
        known="${known}${entry%%=*} "
    done < "${workdir}/${id}.defaults"
    if [ ! -s "${workdir}/${id}.sh" ] || [ "${#env_list[@]}" -eq 0 ]; then
        echo "ERROR: the '${id}' step in ${action}" >&2
        echo '       has no script, or reads no inputs.' >&2
        exit 1
    fi
    printf -v "${prefix}_script" '%s' "${workdir}/${id}.sh"
    printf -v "${prefix}_known" '%s' "${known}"
    eval "${prefix}_env=(\"\${env_list[@]}\")"
}

validate_script='' validate_known='' plan_script='' plan_known=''
project_script='' project_known=''
validate_env=() plan_env=() project_env=()
load_step validate validate
load_step python_plan plan
load_step python_project project

# Which prepare-step variable carries which plan output, read from
# action.yaml so a renamed output cannot pass here and break there.
plan_map="$("${PY_RUN[@]}" - "${action}" <<'PYEOF'
import re
import sys

import yaml

with open(sys.argv[1], encoding='utf-8') as handle:
    action = yaml.safe_load(handle)
pattern = re.compile(
    r'\$\{\{\s*steps\.python_plan\.outputs\.([A-Za-z0-9_-]+)\s*\}\}')
for step in action['runs']['steps']:
    if isinstance(step, dict) and step.get('id') == 'python_project':
        for name, value in (step.get('env') or {}).items():
            match = pattern.fullmatch(str(value))
            if match:
                print(f'{name}={match.group(1)}')
PYEOF
)"
if [ -z "${plan_map}" ]; then
    echo "ERROR: the 'python_project' step reads no python_plan" \
        'outputs' >&2
    exit 1
fi

bash_bin="$(command -v bash)"
markers="${workdir}/markers"
wheels="${workdir}/wheels"
mkdir -p "${markers}" "${wheels}" "${workdir}/runner-temp"

# Workspaces. git and uv run with an empty HOME and no system config,
# so the configuration of the machine running the suite cannot leak in.
export HOME="${workdir}/home" GIT_CONFIG_NOSYSTEM=1
mkdir "${HOME}"
ws_count=0
ws=''

# make_wheel <name>: a pure-Python wheel for <name> 1.0, in wheels/.
make_wheel() {
    "${python_bin}" -I - "${wheels}" "$1" <<'PYEOF'
import base64
import hashlib
import os
import sys
import zipfile

directory, name = sys.argv[1:3]
dist = f'{name}-1.0.dist-info'
files = {
    f'{name}/__init__.py': b'VALUE = 1\n',
    f'{dist}/METADATA':
        f'Metadata-Version: 2.1\nName: {name}\nVersion: 1.0\n'.encode(),
    f'{dist}/WHEEL': b'Wheel-Version: 1.0\nGenerator: fixture\n'
                     b'Root-Is-Purelib: true\nTag: py3-none-any\n',
}
record = ''
path = os.path.join(directory, f'{name}-1.0-py3-none-any.whl')
with zipfile.ZipFile(path, 'w') as archive:
    for member, data in files.items():
        archive.writestr(member, data)
        digest = base64.urlsafe_b64encode(
            hashlib.sha256(data).digest()).rstrip(b'=').decode()
        record += f'{member},sha256={digest},{len(data)}\n'
    record += f'{dist}/RECORD,,\n'
    archive.writestr(f'{dist}/RECORD', record)
PYEOF
}

# write_backend <dir> <name> <requires-dist, '|' separated>: an in-tree
# PEP 517 backend for <name> 1.0. Importing it appends to
# markers/<name>, so any build of <name>, or any metadata query that
# runs its backend, leaves the file behind. The marker path is fixed
# here because uv runs builds under the step's cleaned environment.
write_backend() {
    cat > "$1/marker_backend.py" <<EOF
import base64
import hashlib
import os
import zipfile

with open('${markers}/$2', 'a', encoding='utf-8') as handle:
    handle.write('backend imported\n')

NAME = '$2'
REQUIRES = [item for item in '$3'.split('|') if item]


def _wheel(directory, editable):
    dist = f'{NAME}-1.0.dist-info'
    if editable:
        files = {f'{NAME}.pth': (os.getcwd() + '\n').encode()}
    else:
        files = {f'{NAME}/__init__.py': b'VALUE = 1\n'}
    metadata = f'Metadata-Version: 2.1\nName: {NAME}\nVersion: 1.0\n'
    metadata += ''.join(f'Requires-Dist: {item}\n' for item in REQUIRES)
    files[f'{dist}/METADATA'] = metadata.encode()
    files[f'{dist}/WHEEL'] = (b'Wheel-Version: 1.0\nGenerator: fixture\n'
                              b'Root-Is-Purelib: true\nTag: py3-none-any\n')
    name = f'{NAME}-1.0-py3-none-any.whl'
    record = ''
    with zipfile.ZipFile(os.path.join(directory, name), 'w') as archive:
        for member, data in files.items():
            archive.writestr(member, data)
            digest = base64.urlsafe_b64encode(
                hashlib.sha256(data).digest()).rstrip(b'=').decode()
            record += f'{member},sha256={digest},{len(data)}\n'
        record += f'{dist}/RECORD,,\n'
        archive.writestr(f'{dist}/RECORD', record)
    return name


def build_wheel(directory, config_settings=None, metadata_directory=None):
    return _wheel(directory, False)


def build_editable(directory, config_settings=None,
                   metadata_directory=None):
    return _wheel(directory, True)
EOF
}

make_wheel wheeldep
# A dependency that publishes no wheel: a source distribution alone,
# in a flat index, as a package index serves one. uv must build it.
mkdir -p "${workdir}/srcdep" "${workdir}/sdists"
write_backend "${workdir}/srcdep" srcdep ''
cat > "${workdir}/srcdep/pyproject.toml" <<'EOF'
[project]
name = "srcdep"
version = "1.0"

[build-system]
requires = []
build-backend = "marker_backend"
backend-path = ["."]
EOF
printf '%s\n' 'Metadata-Version: 2.1' 'Name: srcdep' 'Version: 1.0' \
    > "${workdir}/srcdep/PKG-INFO"
tar -czf "${workdir}/sdists/srcdep-1.0.tar.gz" -C "${workdir}" \
    --transform 's,^srcdep,srcdep-1.0,' srcdep

# project [+]<name>=<content>...: a fresh git repository holding each
# file, tracked unless its name starts '+'. Sets ws to its real path.
project() {
    local spec name dir
    ws_count=$((ws_count + 1))
    dir="${workdir}/ws-${ws_count}"
    mkdir -p "${dir}"
    git -C "${dir}" init -q
    for spec in "$@"; do
        name="${spec%%=*}"
        mkdir -p "$(dirname "${dir}/${name#+}")"
        printf '%s' "${spec#*=}" > "${dir}/${name#+}"
        case "${name}" in
            +*) ;;
            *) git -C "${dir}" add -- "${name}" ;;
        esac
    done
    ws="$(cd "${dir}" && pwd -P)"
}

# The same, outside any git repository.
plain_dir() {
    local spec
    ws_count=$((ws_count + 1))
    ws="${workdir}/ws-${ws_count}"
    mkdir -p "${ws}"
    for spec in "$@"; do
        printf '%s' "${spec#*=}" > "${ws}/${spec%%=*}"
    done
    ws="$(cd "${ws}" && pwd -P)"
}

# lock_project <name> <pyproject.toml>: a project whose uv.lock the
# real uv writes, offline, then tracked with everything else and
# '.venv*/' ignored, the pattern most repositories use. Any marker
# locking left is cleared: the cases judge the step alone.
lock_project() {
    project pyproject.toml="$2" .gitignore=$'.venv*/\n'
    write_backend "${ws}" "$1" "${3-}"
    (cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
        --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
    git -C "${ws}" add -- uv.lock marker_backend.py
    rm -f "${markers}"/*
}

passed=0
failed=0
status=0
errors=()

# Variables of the caller's job a case may plant around the prepare
# step, beyond the ones the step declares.
ambient=' VIRTUAL_ENV CONDA_PREFIX PYTHONHOME PYTHONPATH UV_PYTHON'
ambient="${ambient} UV_PROJECT_ENVIRONMENT UV_NO_BUILD UV_OFFLINE"
ambient="${ambient} UV_INDEX_PRIVATE_USERNAME UV_INDEX_PRIVATE_PASSWORD"
ambient="${ambient} HOME NETRC "

# run_step <validate|plan|project> <workspace> [VAR=VALUE...]
#
# Runs the step as the runner does, from the workspace root, under
# 'bash --noprofile --norc -eo pipefail', in a clean environment.
# Every input starts at its default and every plan output empty; the
# prepare step gets uv, its interpreter and a fresh cache as the 'Set
# up uv' and 'Install Python' steps would report them.
run_step() {
    local which="$1" workspace="$2" pair script known
    local -a env_list provisioned=()
    shift 2
    case "${which}" in
        validate)
            script="${validate_script}" known="${validate_known}"
            env_list=("${validate_env[@]}")
            ;;
        plan)
            script="${plan_script}" known="${plan_known}"
            env_list=("${plan_env[@]}")
            ;;
        *)
            script="${project_script}" known="${project_known}"
            env_list=("${project_env[@]}")
            provisioned=("UV=${uv_bin}" "PYTHON=${python_bin}"
                "CACHE_DIR=${workdir}/case-cache")
            ;;
    esac
    for pair in "$@"; do
        case "${known}${ambient}" in
            *" ${pair%%=*} "*) ;;
            *)
                echo "ERROR: the ${which} step does not read" \
                    "${pair%%=*}" >&2
                exit 1
                ;;
        esac
    done
    rm -rf "${workdir}/case" "${workdir}/case-cache"
    mkdir -p "${workdir}/case"
    : > "${workdir}/case/output"
    : > "${workdir}/case/summary"
    status=0
    (
        cd "${workspace}"
        env -i PATH="${PATH}" HOME="${HOME}" GIT_CONFIG_NOSYSTEM=1 \
            GITHUB_WORKSPACE="${workspace}" \
            RUNNER_TEMP="${workdir}/runner-temp" \
            GITHUB_OUTPUT="${workdir}/case/output" \
            GITHUB_STEP_SUMMARY="${workdir}/case/summary" \
            "${env_list[@]}" "${provisioned[@]+"${provisioned[@]}"}" "$@" \
            "${bash_bin}" --noprofile --norc -eo pipefail "${script}"
    ) > "${workdir}/case/out" 2>&1 || status=$?
}

# Runs the plan, then the prepare step with the plan's outputs mapped
# onto its environment as action.yaml maps them. The prepare step
# runs only when the plan set setup=true, as in the action.
run_chain() {
    local workspace="$1" line var key value pair
    local -a plan_pairs=() project_pairs=()
    shift
    for pair in "$@"; do
        case "${pair}" in
            INPUT_PATH_PREFIX=* | INPUT_PYTHON_SETUP=*)
                plan_pairs+=("${pair}") project_pairs+=("${pair}")
                ;;
            *) project_pairs+=("${pair}") ;;
        esac
    done
    run_step plan "${workspace}" "${plan_pairs[@]+"${plan_pairs[@]}"}"
    [ "${status}" -eq 0 ] || return 0
    [ "$(output_value setup)" = 'true' ] || return 0
    cp "${workdir}/case/output" "${workdir}/plan-output"
    cp "${workdir}/case/out" "${workdir}/plan-out"
    while IFS= read -r line; do
        var="${line%%=*}" key="${line#*=}"
        value="$(sed -n "s/^${key}=//p" "${workdir}/plan-output")"
        project_pairs+=("${var}=${value}")
    done <<< "${plan_map}"
    run_step project "${workspace}" "${project_pairs[@]}"
    cat "${workdir}/plan-out" "${workdir}/case/out" > "${workdir}/both"
    mv "${workdir}/both" "${workdir}/case/out"
}

check() {
    errors+=("$1")
}

expect_status() {
    [ "${status}" -eq "$1" ] ||
        check "exit status ${status}, expected $1"
}

# A whole line of the step's output, exactly.
expect_line() {
    grep -qxF -- "$1" "${workdir}/case/out" ||
        check "no output line: $1"
}

# An output record's value, or '<unset>' when the step wrote none.
output_value() {
    if grep -q "^$1=" "${workdir}/case/output"; then
        sed -n "s/^$1=//p" "${workdir}/case/output"
    else
        printf '<unset>'
    fi
}

# expect_outputs name=value...: each record, exactly.
expect_outputs() {
    local pair got
    for pair in "$@"; do
        got="$(output_value "${pair%%=*}")"
        [ "${got}" = "${pair#*=}" ] ||
            check "output ${pair%%=*}='${got}', expected '${pair#*=}'"
    done
}

expect_summary() {
    grep -qF -- "$1" "${workdir}/case/summary" ||
        check "summary lacks: $1"
}

expect_no_summary() {
    [ ! -s "${workdir}/case/summary" ] ||
        check 'wrote a job summary'
}

# No build backend ran: neither the project's nor a dependency's.
expect_no_marker() {
    local marker
    for marker in "${markers}"/*; do
        [ -e "${marker}" ] || continue
        check "a build backend ran: ${marker##*/}"
    done
}

expect_no_venv() {
    [ ! -e "${ws}/.venv" ] && [ ! -L "${ws}/.venv" ] ||
        check '.venv was left behind'
}

# expect_installed <dist>...: each in the prepared site-packages.
expect_installed() {
    local dist
    for dist in "$@"; do
        compgen -G "${ws}/.venv/lib/python*/site-packages/${dist}-*" \
            > /dev/null || check "${dist} is not installed"
    done
}

expect_not_installed() {
    local dist
    for dist in "$@"; do
        ! compgen -G "${ws}/.venv/lib/python*/site-packages/${dist}-*" \
            > /dev/null || check "${dist} is installed"
    done
}

verdict() {
    if [ "${#errors[@]}" -eq 0 ]; then
        passed=$((passed + 1))
        printf 'PASS: %s\n' "$1"
    else
        failed=$((failed + 1))
        printf 'FAIL: %s\n' "$1"
        printf '      %s\n' "${errors[@]}"
        echo '      output:'
        sed 's/^/        /' "${workdir}/case/out"
        echo '      outputs:'
        sed 's/^/        /' "${workdir}/case/output"
    fi
    errors=()
    rm -f "${markers}"/*
}

pyproject() {
    # $1=name $2=dependencies, as a TOML array body $3=extra TOML
    printf '%s\n' '[project]' "name = \"$1\"" 'dynamic = ["version"]' \
        'requires-python = ">=3.9"' "dependencies = [$2]" '' \
        '[build-system]' 'requires = []' \
        'build-backend = "marker_backend"' 'backend-path = ["."]' '' \
        '[tool.uv.sources]' \
        'wheeldep = { path = "../wheels/wheeldep-1.0-py3-none-any.whl" }' \
        'srcdep = { index = "sdists" }' "${3-}" '' '[[tool.uv.index]]' \
        'name = "sdists"' "url = \"${workdir}/sdists\"" \
        'format = "flat"' 'explicit = true'
}

# --- Validate: the new inputs ------------------------------------------

project README.md=readme
run_step validate "${ws}" INPUT_PYTHON_SETUP='yes'
expect_status 1
expect_line "::error::python_setup must be 'auto', 'true' or 'false' ❌"
verdict "validate: python_setup refuses 'yes'"

run_step validate "${ws}" INPUT_PYTHON_INSTALL_BUILDS='TRUE'
expect_status 1
expect_line "::error::python_install_builds must be 'true' or 'false' ❌"
verdict "validate: python_install_builds refuses 'TRUE'"

run_step validate "${ws}" INPUT_PYTHON_SETUP='true' \
    INPUT_PYTHON_INSTALL_BUILDS='true'
expect_status 0
verdict 'validate: accepts python_setup true with builds'

# --- Plan: not a Python project, or turned off -------------------------

# The estate-wide case: existing callers must see no change at all.
project README.md=readme +pyproject.toml='[project]' +uv.lock='version = 1'
ws_untracked="${ws}"
run_step plan "${ws}"
expect_status 0
expect_line 'No tracked pyproject.toml and uv.lock in path_prefix; not preparing the Python project 💬'
expect_outputs setup=false
expect_no_summary
verdict 'plan: untracked pyproject.toml and uv.lock do not count'

project pyproject.toml='[project]' .gitignore=$'.venv/\n'
run_step plan "${ws}"
expect_status 0
expect_outputs setup=false
verdict 'plan: pyproject.toml without uv.lock is not prepared'

project pyproject.toml='[project]' uv.lock='version = 1' \
    .gitignore=$'.venv/\n'
ws_ready="${ws}"
run_step plan "${ws}" INPUT_PYTHON_SETUP='false'
expect_status 0
expect_line 'python_setup is false; not preparing the Python project 💬'
expect_outputs setup=false
verdict 'plan: python_setup false prepares nothing'

run_step plan "${ws_untracked}" INPUT_PYTHON_SETUP='true'
expect_status 1
expect_line "::error::python_setup is 'true' but path_prefix holds no pyproject.toml and uv.lock that git tracks ❌"
expect_summary '## 🐍 Python Project'
verdict "plan: python_setup true fails without a tracked project"

plain_dir pyproject.toml='[project]' uv.lock='version = 1'
run_step plan "${ws}"
expect_status 0
expect_outputs setup=false
verdict 'plan: outside git, auto prepares nothing'

# --- Plan: the preconditions -------------------------------------------

run_step plan "${ws_ready}"
expect_status 0
expect_outputs setup=true skip_reason=
verdict "plan: a ready project, '.venv/' ignored"

project pyproject.toml='[project]' uv.lock='version = 1' \
    .gitignore=$'.venv*/\n'
run_step plan "${ws}"
expect_status 0
expect_outputs setup=true skip_reason=
verdict "plan: '.venv*/', matching directories alone, counts"

project app/pyproject.toml='[project]' app/uv.lock='version = 1' \
    .gitignore=$'.venv/\n'
run_step plan "${ws}" INPUT_PATH_PREFIX='app'
expect_status 0
expect_outputs setup=true skip_reason=
verdict 'plan: a project in a subdirectory'

not_ignored='git does not ignore .venv/ in path_prefix; add it to .gitignore'
project pyproject.toml='[project]' uv.lock='version = 1'
ws_not_ignored="${ws}"
run_step plan "${ws}"
expect_status 0
expect_outputs setup=true "skip_reason=${not_ignored}"
expect_line "::warning::Not preparing the Python project: ${not_ignored}"
verdict 'plan: .venv not ignored, auto warns'

run_step plan "${ws_not_ignored}" INPUT_PYTHON_SETUP='true'
expect_status 1
expect_line "::error::python_setup is 'true' but ${not_ignored} ❌"
verdict 'plan: .venv not ignored, true fails'

exists='something already exists at .venv in path_prefix'
project pyproject.toml='[project]' uv.lock='version = 1' \
    .gitignore=$'.venv/\n' +.venv/pyvenv.cfg='home = /usr/bin'
run_step plan "${ws}"
expect_status 0
expect_outputs setup=true "skip_reason=${exists}"
expect_line "::warning::Not preparing the Python project: ${exists}"
verdict 'plan: an existing .venv directory, auto warns'

project pyproject.toml='[project]' uv.lock='version = 1' \
    .gitignore=$'.venv\n'
ln -s "${workdir}/nowhere" "${ws}/.venv"
ws_link="${ws}"
run_step plan "${ws}"
expect_status 0
expect_outputs setup=true "skip_reason=${exists}"
verdict 'plan: a dangling .venv symlink counts as existing'

run_step plan "${ws_link}" INPUT_PYTHON_SETUP='true'
expect_status 1
expect_line "::error::python_setup is 'true' but ${exists} ❌"
verdict 'plan: an existing .venv, true fails'

# --- Prepare: the default install runs no project code -----------------

# A dynamic version, so uv would have to run the project's backend to
# learn it, and a wheel-only dependency.
lock_project proj "$(pyproject proj '"wheeldep"')" 'wheeldep'
ws_default="${ws}"
run_chain "${ws}"
expect_status 0
expect_outputs prepared=true
expect_installed wheeldep
expect_not_installed proj
expect_no_marker
expect_summary '## 🐍 Python Project'
expect_summary '✅ Prepared for the hooks'
# shellcheck disable=SC2016 # the literal, unexpanded, is the point
expect_summary '| Dependencies | ✅ from `uv.lock`, wheels only, without the project |'
[ "$(realpath -e -- "${ws}/.venv/bin/python")" = \
    "$(realpath -e -- "${python_bin}")" ] ||
    check ".venv does not run the step's interpreter"
verdict 'prepare: wheels only, no build backend runs'

# The caller's job environment steering uv elsewhere: none of it
# reaches the install.
rm -rf "${ws_default}/.venv"
run_chain "${ws_default}" VIRTUAL_ENV="${workdir}/elsewhere" \
    CONDA_PREFIX="${workdir}/elsewhere" \
    UV_PROJECT_ENVIRONMENT="${workdir}/elsewhere" \
    UV_PYTHON=/nonexistent/python PYTHONHOME=/nonexistent \
    PYTHONPATH=/nonexistent UV_NO_BUILD=0 UV_OFFLINE=0
expect_status 0
expect_outputs prepared=true
expect_installed wheeldep
expect_no_marker
[ ! -e "${workdir}/elsewhere" ] || check 'uv wrote to the planted path'
verdict 'prepare: the job environment does not steer uv'

# uv settings committed to the checkout, which '--no-config' must
# ignore: each would fail the install, or compile bytecode, if read.
settings=$'required-version = ">=999"\ncompile-bytecode = true\n'
lock_project proj "$(pyproject proj '"wheeldep"' \
    $'\n[tool.uv]\nrequired-version = ">=999"\ncompile-bytecode = true')" \
    'wheeldep'
printf '%s' "${settings}" > "${ws}/uv.toml"
git -C "${ws}" add uv.toml
run_chain "${ws}"
expect_status 0
expect_outputs prepared=true
expect_installed wheeldep
if [ -n "$(find "${ws}/.venv/lib" -name '*.pyc' -print -quit)" ]; then
    check 'bytecode was compiled: a checkout uv setting applied'
fi
verdict 'prepare: uv.toml and [tool.uv] settings in the checkout are ignored'

# Every extra and every dependency group, a non-default one included:
# a type checker needs the test and lint imports too.
make_wheel extradep
make_wheel groupdep
project pyproject.toml="$(printf '%s\n' '[project]' 'name = "groups"' \
    'version = "1.0"' 'requires-python = ">=3.9"' \
    'dependencies = ["wheeldep"]' '' '[project.optional-dependencies]' \
    'test = ["extradep"]' '' '[dependency-groups]' \
    'lint = ["groupdep"]' '' '[tool.uv.sources]' \
    'wheeldep = { path = "../wheels/wheeldep-1.0-py3-none-any.whl" }' \
    'extradep = { path = "../wheels/extradep-1.0-py3-none-any.whl" }' \
    'groupdep = { path = "../wheels/groupdep-1.0-py3-none-any.whl" }')" \
    .gitignore=$'.venv*/\n'
(cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
    --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
git -C "${ws}" add uv.lock
run_chain "${ws}"
expect_status 0
expect_outputs prepared=true
expect_installed wheeldep extradep groupdep
verdict 'prepare: every extra and dependency group is installed'

# --- Prepare: workspaces and local sources -----------------------------

# path_prefix a member of a workspace rooted above it: uv would sync
# from the root's uv.lock, not the member's own, which is out of date
# here and would fail if it were the one used.
above='path_prefix is a member of a uv workspace rooted above it, whose uv.lock the action does not use'
project app/pyproject.toml="$(printf '%s\n' '[project]' 'name = "app"' \
    'version = "1.0"' 'requires-python = ">=3.9"' 'dependencies = []')" \
    .gitignore=$'.venv*/\n'
(cd "${ws}/app" && "${uv_bin}" lock --offline --no-config --quiet \
    --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
sed -i 's/^dependencies = \[\]/dependencies = ["wheeldep"]/' \
    "${ws}/app/pyproject.toml"
printf '%s\n' '[project]' 'name = "root"' 'version = "1.0"' \
    'requires-python = ">=3.9"' 'dependencies = []' '' \
    '[tool.uv.workspace]' 'members = ["app"]' '' '[tool.uv.sources]' \
    'wheeldep = { path = "../wheels/wheeldep-1.0-py3-none-any.whl" }' \
    > "${ws}/pyproject.toml"
(cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
    --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
git -C "${ws}" add pyproject.toml uv.lock app/pyproject.toml app/uv.lock
ws_member="${ws}"
run_chain "${ws}" INPUT_PATH_PREFIX='app'
expect_status 0
expect_outputs prepared=false
expect_line "::warning::Not preparing the Python project: ${above}; the hooks run without its environment"
[ ! -e "${ws}/app/.venv" ] && [ ! -e "${ws}/.venv" ] ||
    check '.venv was left behind'
verdict 'prepare: a member of a workspace above path_prefix, auto warns'

run_chain "${ws_member}" INPUT_PATH_PREFIX='app' INPUT_PYTHON_SETUP='true'
expect_status 1
expect_line "::error::python_setup is 'true' but ${above} ❌"
verdict 'prepare: a member of a workspace above path_prefix, true fails'

# The project is the workspace root and depends on a member whose
# backend, with a dynamic version, leaves a marker: '--no-build' would
# still build it, and checking the lock would query its metadata.
local_build="uv.lock installs a workspace member or a local source that would be built, and python_install_builds is 'false'"
project pyproject.toml="$(printf '%s\n' '[project]' 'name = "wsroot"' \
    'version = "1.0"' 'requires-python = ">=3.9"' \
    'dependencies = ["member"]' '' '[tool.uv.sources]' \
    'member = { workspace = true }' '' '[tool.uv.workspace]' \
    'members = ["member"]')" \
    member/pyproject.toml="$(pyproject member '' | sed '/^\[tool\.uv\.sources\]/,$d')" \
    .gitignore=$'.venv*/\n'
write_backend "${ws}/member" member ''
(cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
    --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
git -C "${ws}" add uv.lock member/marker_backend.py
rm -f "${markers}"/*
ws_wsroot="${ws}"
run_chain "${ws}"
expect_status 0
expect_outputs prepared=false
expect_line "::warning::Not preparing the Python project: ${local_build}; the hooks run without its environment"
expect_no_venv
expect_no_marker
verdict 'prepare: a workspace member to build, auto warns, no backend runs'

run_chain "${ws_wsroot}" INPUT_PYTHON_SETUP='true'
expect_status 1
expect_line "::error::python_setup is 'true' but ${local_build} ❌"
expect_no_venv
expect_no_marker
verdict 'prepare: a workspace member to build, true fails'

run_chain "${ws_wsroot}" INPUT_PYTHON_INSTALL_BUILDS='true'
expect_status 0
expect_outputs prepared=true
expect_installed member
verdict 'prepare: python_install_builds installs a workspace member'

# A member added to pyproject.toml after locking, so uv.lock does not
# hold it: uv resolves before '--locked' rejects the stale lock, and
# would build the member's dynamic version on the way. Once as a
# dependency of the root, once only listed as a member.
declared="pyproject.toml declares a uv workspace member, which uv would build, and python_install_builds is 'false'"
for shape in dependency listed; do
    project pyproject.toml="$(printf '%s\n' '[project]' \
        'name = "late"' 'version = "1.0"' 'requires-python = ">=3.9"' \
        'dependencies = []')" .gitignore=$'.venv*/\n'
    (cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
        --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
    if [ "${shape}" = dependency ]; then
        sed -i 's/^dependencies = \[\]/dependencies = ["member"]/' \
            "${ws}/pyproject.toml"
        printf '\n%s\n' '[tool.uv.sources]' 'member = { workspace = true }' \
            >> "${ws}/pyproject.toml"
    fi
    printf '\n%s\n' '[tool.uv.workspace]' 'members = ["packages/*"]' \
        >> "${ws}/pyproject.toml"
    mkdir -p "${ws}/packages/member"
    pyproject member '' | sed '/^\[tool\.uv\.sources\]/,$d' \
        > "${ws}/packages/member/pyproject.toml"
    write_backend "${ws}/packages/member" member ''
    git -C "${ws}" add -- pyproject.toml uv.lock packages
    ws_late="${ws}"
    run_chain "${ws}"
    expect_status 0
    expect_outputs prepared=false
    expect_line "::warning::Not preparing the Python project: ${declared}; the hooks run without its environment"
    expect_no_venv
    expect_no_marker
    verdict "prepare: a member added after locking (${shape}), auto warns, no backend runs"

    run_chain "${ws_late}" INPUT_PYTHON_SETUP='true'
    expect_status 1
    expect_line "::error::python_setup is 'true' but ${declared} ❌"
    expect_no_venv
    expect_no_marker
    verdict "prepare: a member added after locking (${shape}), true fails"
done

# An editable path dependency inside the project.
project pyproject.toml="$(printf '%s\n' '[project]' 'name = "edit"' \
    'version = "1.0"' 'requires-python = ">=3.9"' \
    'dependencies = ["edep"]' '' '[tool.uv.sources]' \
    'edep = { path = "edep", editable = true }')" \
    edep/pyproject.toml="$(pyproject edep '' | sed '/^\[tool\.uv\.sources\]/,$d')" \
    .gitignore=$'.venv*/\n'
write_backend "${ws}/edep" edep ''
(cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
    --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
git -C "${ws}" add uv.lock edep/marker_backend.py
rm -f "${markers}"/*
run_chain "${ws}"
expect_status 0
expect_outputs prepared=false
expect_line "::warning::Not preparing the Python project: ${local_build}; the hooks run without its environment"
expect_no_venv
expect_no_marker
verdict 'prepare: an editable path dependency, auto warns, no backend runs'

# A path dependency added to pyproject.toml after locking, with a
# dynamic version, so uv.lock holds nothing local and the member check
# sees the root alone: uv resolves the stale lock before '--locked'
# rejects it, and could build the new source for its metadata. The
# manifest check refuses it before uv runs, so no backend runs
# whatever '--no-build' does with it. Once as an editable source, a
# path source, a group member, a direct file reference and a git
# source.
built="pyproject.toml names a local, git or non-wheel source that uv could build, and python_install_builds is 'false'"
for shape in editable path group direct git; do
    project pyproject.toml="$(printf '%s\n' '[project]' \
        'name = "latedep"' 'version = "1.0"' 'requires-python = ">=3.9"' \
        'dependencies = []')" .gitignore=$'.venv*/\n'
    (cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
        --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
    dep_source='edep = { path = "edep", editable = true }'
    case "${shape}" in
        path)
            dep_source='edep = { path = "edep" }'
            ;&
        editable)
            sed -i 's/^dependencies = \[\]/dependencies = ["edep"]/' \
                "${ws}/pyproject.toml"
            ;;
        group)
            printf '\n%s\n' '[dependency-groups]' 'dev = ["edep"]' \
                >> "${ws}/pyproject.toml"
            ;;
        direct)
            dep_source=''
            sed -i "s|^dependencies = \\[\\]|dependencies = [\"edep @ file://${ws}/edep\"]|" \
                "${ws}/pyproject.toml"
            ;;
        git)
            dep_source="edep = { git = \"file://${ws}/edep\" }"
            sed -i 's/^dependencies = \[\]/dependencies = ["edep"]/' \
                "${ws}/pyproject.toml"
            ;;
    esac
    if [ -n "${dep_source}" ]; then
        printf '\n%s\n' '[tool.uv.sources]' "${dep_source}" \
            >> "${ws}/pyproject.toml"
    fi
    mkdir -p "${ws}/edep"
    pyproject edep '' | sed '/^\[tool\.uv\.sources\]/,$d' \
        > "${ws}/edep/pyproject.toml"
    write_backend "${ws}/edep" edep ''
    git -C "${ws}" add -- pyproject.toml uv.lock edep
    ws_latedep="${ws}"
    run_chain "${ws}"
    expect_status 0
    expect_outputs prepared=false
    expect_line "::warning::Not preparing the Python project: ${built}; the hooks run without its environment"
    expect_no_venv
    expect_no_marker
    verdict "prepare: a path dependency added after locking (${shape}), auto warns, no backend runs"

    run_chain "${ws_latedep}" INPUT_PYTHON_SETUP='true'
    expect_status 1
    expect_line "::error::python_setup is 'true' but ${built} ❌"
    expect_no_venv
    expect_no_marker
    verdict "prepare: a path dependency added after locking (${shape}), true fails"
done

# --- Prepare: failures -------------------------------------------------

no_wheel="a locked package publishes no wheel, or needs building, and python_install_builds is 'false'"
lock_project proj "$(pyproject proj '"wheeldep", "srcdep"')" \
    'wheeldep|srcdep'
ws_srcdep="${ws}"
run_chain "${ws}"
expect_status 0
expect_outputs prepared=false
expect_line "::warning::Not preparing the Python project: ${no_wheel}; the hooks run without its environment"
expect_summary "⚠️ Not prepared: ${no_wheel}"
expect_no_venv
expect_no_marker
verdict 'prepare: a dependency with no wheel, auto warns and cleans up'

run_chain "${ws_srcdep}" INPUT_PYTHON_SETUP='true'
expect_status 1
expect_line "::error::python_setup is 'true' but ${no_wheel} ❌"
expect_no_venv
expect_no_marker
verdict 'prepare: a dependency with no wheel, true fails'

run_chain "${ws_srcdep}" INPUT_PYTHON_INSTALL_BUILDS='true'
expect_status 0
expect_outputs prepared=true
expect_installed wheeldep srcdep proj
# shellcheck disable=SC2016 # the literal, unexpanded, is the point
expect_summary '| Dependencies | ✅ from `uv.lock`, wheels and source builds, with the project |'
verdict 'prepare: python_install_builds installs the project and srcdep'

stale='uv.lock is out of date with pyproject.toml'
project pyproject.toml="$(printf '%s\n' '[project]' 'name = "stale"' \
    'version = "1.0"' 'requires-python = ">=3.9"' 'dependencies = []')" \
    .gitignore=$'.venv/\n'
(cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
    --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
sed -i 's/^dependencies = \[\]/dependencies = ["wheeldep"]/' \
    "${ws}/pyproject.toml"
printf '\n%s\n' '[tool.uv.sources]' \
    'wheeldep = { path = "../wheels/wheeldep-1.0-py3-none-any.whl" }' \
    >> "${ws}/pyproject.toml"
git -C "${ws}" add pyproject.toml uv.lock
ws_stale="${ws}"
run_chain "${ws}"
expect_status 0
expect_outputs prepared=false
expect_line "::warning::Not preparing the Python project: ${stale}; the hooks run without its environment"
expect_no_venv
verdict 'prepare: a stale uv.lock, auto warns and cleans up'

run_chain "${ws_stale}" INPUT_PYTHON_SETUP='true'
expect_status 1
expect_line "::error::python_setup is 'true' but ${stale} ❌"
expect_no_venv
verdict 'prepare: a stale uv.lock, true fails'

# The project itself, locked with static metadata, then changed so the
# lock is stale and only its in-tree backend could tell uv the new
# metadata: renamed with a dynamic version, given a dynamic version and
# a new dependency, or given dynamic dependencies. The lock and member
# checks both see the root alone, and the manifest names no local
# source, so '--no-build' is what refuses the root's metadata build
# while uv checks the stale lock. Pinned here, so a uv that ran the
# root's backend for it would fail the suite.
stale_root() {
    # $1=name $2=version line $3=dependencies line
    printf '%s\n' '[project]' "name = \"$1\"" "$2" \
        'requires-python = ">=3.9"' "$3" '' '[build-system]' \
        'requires = []' 'build-backend = "marker_backend"' \
        'backend-path = ["."]' '' '[tool.uv.sources]' \
        'wheeldep = { path = "../wheels/wheeldep-1.0-py3-none-any.whl" }'
}
for shape in renamed version dependencies; do
    lock_project root "$(stale_root root 'version = "1.0"' \
        'dependencies = []')"
    case "${shape}" in
        renamed)
            stale_root renamed 'dynamic = ["version"]' 'dependencies = []'
            ;;
        version)
            stale_root root 'dynamic = ["version"]' \
                'dependencies = ["wheeldep"]'
            ;;
        dependencies)
            stale_root root 'version = "1.0"' 'dynamic = ["dependencies"]'
            ;;
    esac > "${ws}/pyproject.toml"
    git -C "${ws}" add pyproject.toml
    ws_stale_root="${ws}"
    run_chain "${ws}"
    expect_status 0
    expect_outputs prepared=false
    expect_line "::warning::Not preparing the Python project: ${no_wheel}; the hooks run without its environment"
    expect_no_venv
    expect_no_marker
    verdict "prepare: a stale lock for a dynamic root (${shape}), auto warns, no backend runs"

    run_chain "${ws_stale_root}" INPUT_PYTHON_SETUP='true'
    expect_status 1
    expect_line "::error::python_setup is 'true' but ${no_wheel} ❌"
    expect_no_venv
    expect_no_marker
    verdict "prepare: a stale lock for a dynamic root (${shape}), true fails"
done

# Locked with a requires-python the interpreter meets, then raised
# past it, and the lock with it, as 'uv lock' would write it.
excluded="the project's requires-python excludes the action's Python"
project pyproject.toml="$(printf '%s\n' '[project]' 'name = "future"' \
    'version = "1.0"' 'requires-python = ">=3.9"' 'dependencies = []')" \
    .gitignore=$'.venv/\n'
(cd "${ws}" && "${uv_bin}" lock --offline --no-config --quiet \
    --cache-dir "${workdir}/lock-cache" --python "${python_bin}")
sed -i 's/>=3.9/>=3.99/' "${ws}/pyproject.toml" "${ws}/uv.lock"
git -C "${ws}" add pyproject.toml uv.lock
run_chain "${ws}"
expect_status 0
expect_outputs prepared=false
expect_line "::warning::Not preparing the Python project: ${excluded}; the hooks run without its environment"
expect_no_venv
verdict "prepare: requires-python excludes the interpreter, auto warns"

# A wheel served over HTTP while locking, and gone when installing.
mkdir -p "${workdir}/served"
"${python_bin}" -I - "${workdir}/served" <<'PYEOF'
import sys
import zipfile

with zipfile.ZipFile(f'{sys.argv[1]}/netdep-1.0-py3-none-any.whl',
                     'w') as archive:
    archive.writestr('netdep/__init__.py', '')
    archive.writestr('netdep-1.0.dist-info/METADATA',
                     'Metadata-Version: 2.1\nName: netdep\nVersion: 1.0\n')
    archive.writestr('netdep-1.0.dist-info/WHEEL',
                     'Wheel-Version: 1.0\nGenerator: fixture\n'
                     'Root-Is-Purelib: true\nTag: py3-none-any\n')
    archive.writestr('netdep-1.0.dist-info/RECORD', '')
PYEOF
"${python_bin}" -I -u -m http.server 0 --bind 127.0.0.1 \
    --directory "${workdir}/served" > "${workdir}/server.log" 2>&1 &
server_pid=$!
port=''
for _ in $(seq 50); do
    port="$(sed -n 's/^Serving HTTP on [^ ]* port \([0-9]*\).*/\1/p' \
        "${workdir}/server.log")"
    [ -z "${port}" ] || break
    sleep 0.1
done
if [ -z "${port}" ]; then
    echo 'ERROR: the local HTTP server did not start' >&2
    exit 1
fi
project pyproject.toml="$(printf '%s\n' '[project]' 'name = "net"' \
    'version = "1.0"' 'requires-python = ">=3.9"' \
    'dependencies = ["netdep"]' '' '[tool.uv.sources]' \
    "netdep = { url = \"http://127.0.0.1:${port}/netdep-1.0-py3-none-any.whl\" }")" \
    .gitignore=$'.venv/\n'
(cd "${ws}" && "${uv_bin}" lock --no-config --quiet \
    --cache-dir "${workdir}/net-lock-cache" --python "${python_bin}")
git -C "${ws}" add pyproject.toml uv.lock
kill "${server_pid}"
wait "${server_pid}" 2> /dev/null || true
server_pid=''
run_chain "${ws}"
expect_status 0
expect_outputs prepared=false
expect_line "::warning::Not preparing the Python project: a download failed; the hooks run without its environment"
expect_no_venv
verdict 'prepare: a download fails, auto warns and cleans up'

# An index the checkout names and points where it likes. Credentials
# the caller's job holds for an index of that name, or for any host in
# a netrc 'default' entry, must not reach it: the server records every
# Authorization header it receives and, once the challenge file
# exists, answers a request without one with a Basic challenge.
mkdir -p "${workdir}/index/simple/netdep"
cp "${workdir}/served/netdep-1.0-py3-none-any.whl" "${workdir}/index/"
printf '%s\n' '<!DOCTYPE html><html><body>' \
    '<a href="../../netdep-1.0-py3-none-any.whl">netdep-1.0-py3-none-any.whl</a>' \
    '</body></html>' > "${workdir}/index/simple/netdep/index.html"
: > "${workdir}/auth.log"
"${python_bin}" -I -u - "${workdir}/index" "${workdir}/auth.log" \
    > "${workdir}/server.log" 2>&1 <<'PYEOF' &
import functools
import http.server
import os
import sys

root, log = sys.argv[1], sys.argv[2]


class Handler(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        auth = self.headers.get('Authorization')
        if not auth and os.path.exists(os.path.join(root, 'challenge')):
            self.send_response(401)
            self.send_header('WWW-Authenticate', 'Basic realm="index"')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if auth:
            with open(log, 'a', encoding='utf-8') as handle:
                handle.write(f'{self.path} {auth}\n')
        super().do_GET()


server = http.server.HTTPServer(
    ('127.0.0.1', 0), functools.partial(Handler, directory=root))
print(f'port {server.server_address[1]}', flush=True)
server.serve_forever()
PYEOF
server_pid=$!
port=''
for _ in $(seq 50); do
    port="$(sed -n 's/^port \([0-9]*\)$/\1/p' "${workdir}/server.log")"
    [ -z "${port}" ] || break
    sleep 0.1
done
if [ -z "${port}" ]; then
    echo 'ERROR: the local index server did not start' >&2
    exit 1
fi
project pyproject.toml="$(printf '%s\n' '[project]' 'name = "priv"' \
    'version = "1.0"' 'requires-python = ">=3.9"' \
    'dependencies = ["netdep"]' '' '[[tool.uv.index]]' \
    'name = "private"' "url = \"http://127.0.0.1:${port}/simple/\"" \
    'explicit = true' '' '[tool.uv.sources]' \
    'netdep = { index = "private" }')" \
    .gitignore=$'.venv/\n'
(cd "${ws}" && "${uv_bin}" lock --no-config --quiet \
    --cache-dir "${workdir}/index-lock-cache" --python "${python_bin}")
git -C "${ws}" add pyproject.toml uv.lock
: > "${workdir}/auth.log"
run_chain "${ws}" UV_INDEX_PRIVATE_USERNAME='caller-user' \
    UV_INDEX_PRIVATE_PASSWORD='caller-secret'
expect_status 0
expect_outputs prepared=true
expect_installed netdep
[ ! -s "${workdir}/auth.log" ] ||
    check "the index received credentials: $(head -n 1 "${workdir}/auth.log")"
verdict 'prepare: index credentials in the job do not reach the index'

# uv reads a netrc despite '--no-config', from NETRC or ~/.netrc, and
# answers a challenge from any host with a 'default' entry. It also
# reads the credentials 'uv auth login' saved under HOME, and sends
# them to any URL under the saved service.
mkdir -p "${workdir}/netrc-home" "${workdir}/uv-auth-home"
printf '%s\n' 'default login home-user password home-secret' \
    > "${workdir}/netrc-home/.netrc"
printf '%s\n' 'default login job-user password job-secret' \
    > "${workdir}/job.netrc"
chmod 600 "${workdir}/netrc-home/.netrc" "${workdir}/job.netrc"
env -u XDG_DATA_HOME -u UV_CREDENTIALS_DIR HOME="${workdir}/uv-auth-home" \
    "${uv_bin}" auth login --no-config "http://127.0.0.1:${port}/" \
    --username saved-user --password saved-secret > /dev/null 2>&1
: > "${workdir}/index/challenge"
for netrc in "HOME=${workdir}/netrc-home" "NETRC=${workdir}/job.netrc" \
    "HOME=${workdir}/uv-auth-home"; do
    rm -rf "${ws}/.venv"
    : > "${workdir}/auth.log"
    run_chain "${ws}" "${netrc}"
    expect_status 0
    expect_outputs prepared=false
    expect_no_venv
    [ ! -s "${workdir}/auth.log" ] ||
        check "the index received credentials: $(head -n 1 "${workdir}/auth.log")"
    verdict "prepare: caller credentials (${netrc##*/}) do not reach the index"
done
kill "${server_pid}"
wait "${server_pid}" 2> /dev/null || true
server_pid=''

# --- Prepare: what the plan refused ------------------------------------

ws="${ws_not_ignored}"
run_chain "${ws}"
expect_status 0
expect_outputs prepared=false
expect_summary "⚠️ Not prepared: ${not_ignored}"
expect_no_venv
verdict 'chained: .venv not ignored, nothing installed'

run_chain "${ws_link}"
expect_status 0
expect_outputs prepared=false
[ -L "${ws_link}/.venv" ] || check 'the existing .venv was touched'
verdict 'chained: an existing .venv is left alone'

# --- Result ------------------------------------------------------------

printf '\n%s passed, %s failed\n' "${passed}" "${failed}"

if [ "${failed}" -ne 0 ]; then
    exit 1
fi
