#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 Copilot <223556219+Copilot@users.noreply.github.com>
#
# Every bash run script in action.yaml must parse without diagnostics.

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

workdir="$(mktemp -d)"
trap 'rm -rf "${workdir}"' EXIT

status=0
"${PY_RUN[@]}" - "${action}" > "${workdir}/out" 2>&1 <<'PYEOF' || status=$?
import subprocess
import sys

import yaml

with open(sys.argv[1], encoding='utf-8') as handle:
    action = yaml.safe_load(handle)
steps = (action.get('runs') or {}).get('steps') or []
checked = 0
failed = 0

for index, step in enumerate(steps, start=1):
    if not isinstance(step, dict) or not isinstance(step.get('run'), str):
        continue
    if step.get('shell', 'bash') != 'bash':
        continue

    checked += 1
    name = step.get('name') or step.get('id') or f'step {index}'
    result = subprocess.run(
        ['bash', '-n'],
        input=step['run'],
        text=True,
        capture_output=True,
        check=False,
    )
    if result.returncode or result.stderr:
        failed += 1
        print(f'FAIL: {name}')
        if result.stderr:
            for line in result.stderr.rstrip().splitlines():
                print(f'      {line}')
        if result.returncode:
            print(f'      bash -n exited {result.returncode}')
    else:
        print(f'PASS: {name}')

if checked == 0:
    print('FAIL: no bash run scripts found')
    failed += 1
print(f'\n{checked} scripts checked; {failed} failed')
sys.exit(1 if failed else 0)
PYEOF
cat "${workdir}/out"
exit "${status}"
