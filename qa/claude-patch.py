"""Check Claude control-point substitutions, including module-qualified calls."""
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile

repo = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('patcher', repo / 'engine/patch-deep-link.py')
patcher = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = patcher
spec.loader.exec_module(patcher)

for expression in [b'K().autoUpdate.disabled', b't.Jat().autoUpdate.disabled', b'ns.t.Jat().autoUpdate.disabled']:
    original = b'const disabled=' + expression + b';'
    changed, count = patcher.CLAUDE_UPDATE.subn(patcher.CLAUDE_UPDATE_MARKER, original)
    assert count == 1
    assert changed == b'const disabled=' + patcher.CLAUDE_UPDATE_MARKER + b';'
    subprocess.run(['node', '--check'], input=changed, check=True)
assert not patcher.CLAUDE_UPDATE.search(b't?.Jat().autoUpdate.disabled')
assert not patcher.CLAUDE_UPDATE.search(b'getConfig().nested.Jat().autoUpdate.disabled')

def fixture_archive(path, updater, *, patched=False):
    bootstrap = b'const electron = require("electron");'
    auth = b'async function a(e,t){let n=t.logPrefix??"[Auth]",r=new URL(e);}'
    if patched:
        bootstrap = patcher.CLAUDE_BOOTSTRAP + bootstrap
        auth = patcher.CLAUDE_AUTH.sub(rb'\1' + patcher.CLAUDE_AUTH_MARKER + rb'\2', auth)
    files = {}
    data = b''
    for name, contents in {'index.pre.js': bootstrap, 'index.chunk.js': auth + updater}.items():
        entry = {
            'offset': str(len(data)),
            'size': len(contents),
            'integrity': {'algorithm': 'SHA256', 'blockSize': 1024},
        }
        patcher.refresh_member_integrity(entry, contents)
        files[name] = entry
        data += contents
    header, _ = patcher.encode_header({'files': {'.vite': {'files': {'build': {'files': files}}}}})
    path.write_bytes(header + data)


with tempfile.TemporaryDirectory(prefix='doppel-updater-guards-') as scratch:
    fixture = Path(scratch) / 'fixture.asar'
    critical = (
        b'function scheduled(){if(J().autoUpdate.disabled)return U.info("[updater] Skipping update check:'
        b' auto-updates disabled by enterprise policy"),"skipped";}'
        b'function manual(){if(J().autoUpdate.disabled){U.info("[updater] manual check skipped:'
        b' enterprise policy");return}}'
        b'function staged(){if(J().autoUpdate.disabled){m("auto-updates disabled by enterprise policy");return}}'
    )
    telemetry = b'report(J().autoUpdate.disabled);' * 22
    fixture_archive(fixture, critical + telemetry)
    digest = patcher.patch_claude(fixture)
    assert patcher.verify_claude(fixture) == digest
    assert patcher.patch_claude(fixture) == digest

    fixture_archive(fixture, (critical + telemetry).replace(
        b'if(J().autoUpdate.disabled)return', b'if(J()?.autoUpdate.disabled)return', 1
    ))
    original = fixture.read_bytes()
    try:
        patcher.patch_claude(fixture)
    except patcher.PatchError as error:
        assert 'missing guards for download check' in str(error), error
    else:
        raise AssertionError('A changed download guard must block patching even with other policy reads')
    assert fixture.read_bytes() == original, 'Compatibility failure must leave the archive intact'

    patched_without_manual_guard = patcher.CLAUDE_UPDATE.sub(
        patcher.CLAUDE_UPDATE_MARKER, critical + telemetry
    ).replace(b' enterprise policy");return}}', b' enterprise policy");}}', 1)
    fixture_archive(fixture, patched_without_manual_guard, patched=True)
    try:
        patcher.verify_claude(fixture)
    except patcher.PatchError as error:
        assert 'missing guards for manual check' in str(error), error
    else:
        raise AssertionError('Verification must catch a patched branch that no longer returns')


source = Path(os.environ.get('DOPPEL_PRIMARY_APP', '/Applications/Claude.app')) / 'Contents/Resources/app.asar'
archive = patcher.read_archive(source)
count = auth_count = 0
guards = set()
with tempfile.TemporaryDirectory(prefix='doppel-claude-syntax-') as scratch:
    for member in patcher.members(archive):
        if not member.path.startswith('.vite/build/index') or not member.path.endswith('.js'):
            continue
        data = patcher.read_member(archive, member)
        data, sites = patcher.CLAUDE_UPDATE.subn(patcher.CLAUDE_UPDATE_MARKER, data)
        count += sites
        if sites:
            guards.update(patcher.claude_updater_guards(data))
        data, auth_sites = patcher.CLAUDE_AUTH.subn(rb'\1' + patcher.CLAUDE_AUTH_MARKER + rb'\2', data)
        auth_count += auth_sites
        bootstrap = member.path == '.vite/build/index.pre.js'
        if bootstrap:
            data = patcher.CLAUDE_BOOTSTRAP + data
        if sites or auth_sites or bootstrap:
            target = Path(scratch) / Path(member.path).name
            target.write_bytes(data)
            # Syntax-check without executing vendor code or displaying source dumps.
            result = subprocess.run(['node', '--check', str(target)], capture_output=True)
            assert result.returncode == 0, f'Invalid patched JavaScript in {member.path}'
assert auth_count == 1, auth_count
patcher.require_claude_updater_guards(guards, count)
print('Claude patch QA passed: qualified calls, unsupported shapes and syntax of every changed vendor module')
