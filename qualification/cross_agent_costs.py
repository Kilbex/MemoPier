#!/usr/bin/env python3
"""Per-session and per-call costs of the agent profile, optionally against an older binary.

Measures, on a fresh managed project holding three short memories: tool-definition
tokens as a host receives them (output schemas excluded), MCP `instructions` tokens,
the complete `recall` tool result for three memories, MCP start + initialize time and
recall latency. Tokens are the larger of the bundled cl100k/o200k counts, not billing.

  python3 qualification/cross_agent_costs.py [--before /path/to/older/memopier]

An older binary that predates the text surface is driven with its JSON `remember`
arguments. No network or model calls.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT/'.build/release/memopier'
SUMMARIES = ['Run swift test from the package root before tagging a release.',
             'Never commit the build/ directory; CI rebuilds it.',
             'Release builds use the blue cache directory on the CI runner.']


def tokens(text):
    with tempfile.NamedTemporaryFile('w', delete=False) as f:
        f.write(text)
    try:
        return json.loads(subprocess.check_output([str(BIN), 'tokens', '--input', f.name]))['maximum']
    finally:
        os.unlink(f.name)


def compact(value):
    return json.dumps(value, separators=(',', ':'), ensure_ascii=False)


def measure(binary):
    root = Path(tempfile.mkdtemp(prefix='mp-costs-', dir='/tmp'))
    try:
        home, project_root = root/'home', root/'project'
        home.mkdir()
        project_root.mkdir()
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in ('CODEX_HOME', 'CLAUDE_CONFIG_DIR', 'MEMOPIER_DATA')
        }
        env['HOME'] = str(home)
        env['MEMOPIER_HOME'] = str(home)
        subprocess.run(['git', 'init', '-q', str(project_root)], env=env, check=True)
        project = json.loads(subprocess.check_output(
            [binary, 'project', 'register', '--path', str(project_root)], env=env))['result']['id']
        subprocess.check_output([binary, 'project', 'enable', '--project', project], env=env)

        def session(actor):
            p = subprocess.Popen([binary, 'memory', 'mcp', '--project', project, '--workspace',
                                  str(project_root), '--actor', actor, '--profile', 'agent'],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, env=env)
            sequence = [0]

            def rpc(method, params=None):
                sequence[0] += 1
                message = {'jsonrpc': '2.0', 'id': sequence[0], 'method': method}
                if params is not None:
                    message['params'] = params
                start = time.perf_counter()
                p.stdin.write(json.dumps(message) + '\n')
                p.stdin.flush()
                return json.loads(p.stdout.readline()), (time.perf_counter() - start) * 1000
            start = time.perf_counter()
            initialized, _ = rpc('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {},
                                                'clientInfo': {'name': 'costs', 'version': '1'}})
            elapsed = (time.perf_counter() - start) * 1000
            p.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
            p.stdin.flush()
            return p, rpc, initialized, elapsed

        p, rpc, _, _ = session('claude-code')
        definitions = rpc('tools/list')[0]['result']['tools']
        remember = next(t for t in definitions if t['name'] == 'remember')
        # The JSON surface (before 2026-11-02) took a `sources` array and explicit publication.
        text_surface = 'sources' not in remember['inputSchema']['properties']
        for i, summary in enumerate(SUMMARIES):
            if text_surface:
                arguments = {'summary': summary, 'kind': 'procedure', 'evidence': f'Observed in fixture {i}'}
            else:
                arguments = {'summary': summary, 'kind': 'procedure', 'applicability': {'scope': 'project'},
                             'sources': [{'content': f'Observed in fixture {i}'}], 'publish': True,
                             'reason': 'fixture', 'request_id': f'seed-{i}'}
            result = rpc('tools/call', {'name': 'remember', 'arguments': arguments})[0]['result']
            assert not result['isError'], result
        p.stdin.close()
        p.wait()
        p, rpc, initialized, init_ms = session('codex')
        latencies = []
        for _ in range(11):
            response, elapsed = rpc('tools/call', {'name': 'recall', 'arguments': {'query': 'release build'}})
            latencies.append(elapsed)
        p.stdin.close()
        p.wait()
        result = response['result']
        returned = (len(result['structuredContent']['result']['items']) if 'structuredContent' in result
                    else result['content'][0]['text'].count('\n- '))
        return dict(
            text_surface=text_surface,
            tool_definition_tokens=tokens(compact([{k: v for k, v in t.items() if k != 'outputSchema'}
                                                   for t in definitions])),
            instructions_tokens=tokens(initialized['result'].get('instructions', '')),
            recall_result_tokens=tokens(compact(result)), recall_results_returned=returned,
            mcp_start_initialize_ms=round(init_ms, 1), recall_first_ms=round(latencies[0], 1),
            recall_warm_median_ms=round(statistics.median(latencies[1:]), 1), warm_samples=10)
    finally:
        shutil.rmtree(root)


def main():
    global BIN
    parser = argparse.ArgumentParser()
    parser.add_argument('--binary', type=Path, default=BIN, help='current helper to measure')
    parser.add_argument('--before', help='older memopier binary to compare against')
    parser.add_argument('--matrix', action='store_true', help='stage-three plain/includes/work-notes/language combinations and latency')
    parser.add_argument('--samples', type=int, default=21, help='interleaved samples per matrix combination (5–101)')
    parser.add_argument('--out', type=Path, default=ROOT/'qualification/receipts/cross-agent-costs.json')
    args = parser.parse_args()
    BIN = args.binary.resolve()
    args.out.parent.mkdir(parents=True, exist_ok=True)
    if args.matrix:
        if not 5 <= args.samples <= 101:
            parser.error('--samples must be between 5 and 101')
        from stage3_costs import measure as measure_matrix
        measure_matrix(args.out, args.samples, binary=BIN)
        return
    receipt = {'fixture': f'{len(SUMMARIES)} short memories, query "release build"',
               'tokenizer': 'max of bundled cl100k/o200k counts; not vendor billing',
               'after': measure(str(BIN))}
    if args.before:
        receipt['before'] = measure(args.before)
    args.out.write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps(receipt, indent=2))


if __name__ == '__main__':
    main()
