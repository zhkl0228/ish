#!/usr/bin/env python3
"""Poll from a trusted Mac. No GitHub runner, inbound connection or PR checkout."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import traceback

REPO = 'zhkl0228/ish'
WORK = Path(__file__).resolve().parent


def api(path, *args):
    return json.loads(subprocess.check_output(
        ['gh', 'api', f'repos/{REPO}/{path}', *args], timeout=45))


def trusted(run):
    return (run['path'] == '.github/workflows/ci.yml' and
            run['event'] in ('push', 'workflow_dispatch') and
            run['head_repository']['full_name'] == REPO and run['head_branch'] == 'master' and
            run['status'] == 'in_progress')


def request(run):
    if not trusted(run):
        return None
    jobs = api(f"actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs")['jobs']
    for job in jobs:
        if job['name'] == 'mac' and job['status'] == 'in_progress' and job['labels'] == ['ubuntu-24.04']:
            for step in job['steps']:
                if step['status'] == 'in_progress':
                    return {'Wait for backup Mac (normal)': 'false',
                            'Wait for backup Mac (replace)': 'true'}.get(step['name'])
    return None


def require_current(run, force):
    current = api(f"actions/runs/{run['id']}")
    if (current['run_attempt'] != run['run_attempt'] or
            current['head_sha'] != run['head_sha'] or request(current) != force or
            api('commits/master')['sha'] != run['head_sha']):
        raise RuntimeError(f"CI run {run['id']} is no longer waiting for this build on master")


def report(run, state, description):
    api(f"statuses/{run['head_sha']}", '-f', f'state={state}',
        '-f', f"context=ish/mac/{run['id']}/{run['run_attempt']}", '-f', f'description={description}',
        '-f', f"target_url={run['html_url']}/attempts/{run['run_attempt']}")


def build(run, force, work, log):
    sha = run['head_sha']
    src = work / 'src'
    env = dict(os.environ, GH_REPO=REPO, GITHUB_SHA=sha, RUNNER_TEMP=str(work),
               DEVELOPER_DIR='/Applications/Xcode.app/Contents/Developer', FORCE=force)

    def execute(*args, timeout=600, cwd=src):
        print('Running', *args, file=log, flush=True)
        subprocess.run(['gtimeout', '-k', '30', str(timeout), *args], check=True,
                       cwd=cwd, env=env, stdout=log, stderr=subprocess.STDOUT)

    execute('git', 'clone', '--single-branch', '--depth=1', '--branch', 'master',
            f'https://github.com/{REPO}.git', str(src), cwd=work)
    if subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=src, text=True).strip() != sha:
        raise RuntimeError('master changed during checkout')
    require_current(run, force)
    execute('git', 'submodule', 'update', '--init', '--depth=1')
    version = subprocess.check_output(['xcodebuild', '-version'], env=env, text=True)
    if version.splitlines()[0] != 'Xcode 27.2':
        raise RuntimeError(f'Expected Xcode 27.2, got {version}')
    try:
        for script in ('app/StikJIT/build.sh', 'app/idevice/build.sh', 'tools/ipa-install/build.sh',
                       'tools/ci/archive.sh'):
            execute(script, timeout=1200)
        env['GITHUB_OUTPUT'] = str(work / 'package')
        execute('python3', 'app/package-ipa.py', str(work / 'iSH-ARM64.xcarchive'), str(work / 'ipa'))
        package = dict(line.split('=', 1) for line in (work / 'package').read_text().splitlines())
        env.update(VERSION=package['version'], BUILD=package['build'])
        require_current(run, force)
        execute('tools/ci/release.sh')
    finally:
        # Run the same Darwin tests even if archiving failed.
        require_current(run, force)
        execute('gh', 'run', 'download', str(run['id']), '--repo', REPO,
                '--name', 'guest-programs', '--dir', str(work / 'guest-programs'))
        execute('tests/regress/ci-mac.sh', str(work / 'ci'), str(work / 'guest-programs'), timeout=5400)


def poll():
    runs = api('actions/workflows/ci.yml/runs?branch=master&status=in_progress')['workflow_runs']
    for run in runs:
        force = request(run)
        if force is None:
            continue
        log_path = WORK / f"run-{run['id']}-{run['run_attempt']}.log"
        if log_path.exists():
            continue
        if api('commits/master')['sha'] != run['head_sha']:
            continue
        with log_path.open('x') as log:
            try:
                report(run, 'pending', 'Backup Mac started')
                # Xcode keys DerivedData by project path. A new path per run
                # would leave another cache on the Mac after every archive.
                work = WORK / 'build'
                work.mkdir()
                try:
                    build(run, force, work, log)
                finally:
                    shutil.rmtree(work)
            except Exception:
                traceback.print_exc(file=log)
                report(run, 'failure', f'Backup Mac failed. See {log_path.name} on the build host')
                raise
            report(run, 'success', 'Archive and macOS regressions passed')
        break


if __name__ == '__main__':
    poll()
