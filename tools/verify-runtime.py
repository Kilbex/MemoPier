#!/usr/bin/env python3
"""Verify bundled runtime inputs and relocated tokenizer use. No model calls."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

from runtime_bundle import resource_directory
from source_hash import source_hash

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = ROOT/'.build/release/MemoPier_MemoPierKit.bundle'
BINARY = ROOT/'.build/release/memopier'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, default=None, help='Optional path to write verification receipt JSON')
    args = parser.parse_args()
    resources = resource_directory(BUNDLE)
    verified = {}
    for folder in ['TokenizerResources', 'RuleResources', 'SelfTestResources', 'ThirdPartyNotices']:
        for source in (ROOT/'Sources'/folder).rglob('*'):
            if source.is_file() and source.suffix != '.pyc' and '__pycache__' not in source.parts and source.name != '.DS_Store':
                target = resources/folder/source.relative_to(ROOT/'Sources'/folder)
                assert target.read_bytes() == source.read_bytes(), target
                verified[str(target.relative_to(resources))] = hashlib.sha256(target.read_bytes()).hexdigest()
    actual_files = {str(p.relative_to(resources)) for p in resources.rglob('*') if p.is_file()}
    assert actual_files == set(verified) | {'build-info.json'}, actual_files - set(verified)
    metadata = json.loads((resources/'build-info.json').read_text())
    actual_hash = source_hash(ROOT)
    assert metadata['sourceHash'] == actual_hash, 'Rebuild: stale source receipt'
    schema = json.loads(subprocess.check_output([str(BINARY), 'memory', 'schema']))
    # Optional development-only JSON Schema validation. No runtime dependency.
    try:
        import jsonschema
    except ImportError:
        jsonschema = None
        print('Note: jsonschema is not installed; skipping Draft 2020-12 schema validation.')
    if jsonschema is not None:
        jsonschema.Draft202012Validator.check_schema(schema['response_schema'])
        for operation in schema['operations']:
            jsonschema.Draft202012Validator.check_schema(operation['parameters'])
    else:
        assert isinstance(schema.get('response_schema'), dict) and isinstance(schema.get('operations'), list)
    host_results = 0
    host_file = ROOT/'qualification/receipts/project-memory-hosts.json'
    if host_file.exists():
        for scenario in json.loads(host_file.read_text())['scenarios']:
            for role in ['sender', 'receiver']:
                for result in scenario[role]['tool_results']:
                    if 'structuredContent' in result:
                        # Receipts recorded before the text-only agent surface (2026-11-02).
                        if jsonschema is not None:
                            jsonschema.validate(result['structuredContent'], schema['response_schema'])
                        assert json.loads(result['content'][0]['text']) == result['structuredContent']
                    else:
                        assert [c['type'] for c in result['content']] == ['text'], result
                    host_results += 1
    with tempfile.TemporaryDirectory(prefix='bundled-runtime-') as temp:
        scratch = Path(temp)
        shutil.copy2(BINARY, scratch/'memopier')
        shutil.copytree(BUNDLE, scratch/BUNDLE.name)
        text = scratch/'input.txt'; text.write_text('缓存复用与发布验证 😀')
        fence = '(version 1)(allow default)(deny file-read* (subpath '+json.dumps(str(BUNDLE.resolve()))+'))'
        result = json.loads(subprocess.check_output(['/usr/bin/sandbox-exec', '-p', fence, str(scratch/'memopier'), 'tokens', '--input', str(text)]))
        assert result['counts'] == [9, 7], result
    receipt = dict(binary_sha256=hashlib.sha256(BINARY.read_bytes()).hexdigest(), source_hash=actual_hash,
                   resources=verified, schema_operations=len(schema['operations']),
                   schema_validated=jsonschema is not None, validated_host_results=host_results,
                   isolated_bundle_token_result=result, original_bundle_read_denied=True, unexpected_resource_files=[])
    if args.out is not None:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(json.dumps(receipt, indent=2)+'\n')
    print(f'Verified {len(verified)} resource files, {len(schema["operations"])} schemas, {host_results} host results; relocated runtime passed.')


if __name__ == '__main__':
    main()
