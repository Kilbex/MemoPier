#!/usr/bin/env python3
"""Synthetic context matrix and interleaved work-note latency; no host/model calls."""
import argparse
import hashlib
import itertools
import json
import math
import statistics
import subprocess
import time
from pathlib import Path
from test_work_notes import CLI, MCP, WorkNoteCLITests
import test_work_notes as fixture_api


def measure(out, samples, binary=None):
    global CLI
    if binary is not None:
        CLI = Path(binary).resolve()
        fixture_api.CLI = CLI
    rows = []
    for includes, notes, language in itertools.product([False, True], repeat=3):
        fixture = WorkNoteCLITests()
        fixture.setUp()
        try:
            if includes:
                for name in ['alpha', 'beta']:
                    child = fixture.repo / name
                    child.mkdir()
                    subprocess.run(['git', 'init', '-q', str(child)], check=True)
                    member = fixture.run_project('register', '--path', str(child))['id']
                    fixture.run_project('enable', '--project', member)
                    fixture.run_project('include', '--project', fixture.project, '--member', member)
            if language:
                client = MCP(CLI, fixture.project, fixture.repo, fixture.env)
                try:
                    for i in range(6):
                        response = client.tool('remember', dict(summary=f'The synthetic exporter uses atomic file replacement for fixture number {i}.', kind='procedure', evidence='Verified in the committed synthetic qualification fixture.'))
                        assert not response['isError'], response
                finally:
                    client.close()
            if notes:
                fixture.run_project('worknotes', '--project', fixture.project, '--on')
                for i in range(20):
                    fixture.put(fixture.note(session=f'session-{i}'))

            def initialize():
                start = time.perf_counter()
                client = MCP(CLI, fixture.project, fixture.repo, fixture.env)
                client.call('tools/list')
                elapsed = (time.perf_counter() - start) * 1000
                return client, elapsed

            client, cold_ms = initialize()
            try:
                definitions = client.call('tools/list')['tools']
                instructions = client.initialized.get('instructions', '')
                query = next(t for t in definitions if t['name'] == 'recall')['inputSchema']['properties']['query']['description']
                warm = []
                if notes:
                    for _ in range(samples + 1):
                        start = time.perf_counter()
                        result = client.tool('pickup')
                        warm.append((time.perf_counter() - start) * 1000)
                        assert not result['isError'] and 'UNIQUE_WORKNOTE_QUOTE' in result['content'][0]['text']
            finally:
                client.close()
            def tokens(value):
                file = fixture.base / 'tokens.txt'
                file.write_text(value if isinstance(value, str) else json.dumps(value, ensure_ascii=False, separators=(',', ':')))
                return json.loads(subprocess.check_output([str(CLI), 'tokens', '--input', str(file)], env=fixture.env))['maximum']
            starts = []
            control = []
            for i in range(samples):
                # AB/BA ordering avoids making a warm-cache improvement look
                # like the incremental cost of notes. All switches are fixtures.
                order = [True, False] if i % 2 == 0 else [False, True]
                for switched in order if notes else [True]:
                    if notes:
                        fixture.run_project('worknotes', '--project', fixture.project, '--on' if switched else '--off')
                    client, elapsed = initialize()
                    client.close()
                    (starts if switched else control).append(elapsed)
            row = dict(includes=includes, work_notes=notes, language_sample=language, tools=len(definitions),
                tool_definition_tokens=tokens(definitions), instructions_tokens=tokens(instructions),
                instructions_utf16=len(instructions.encode('utf-16-le')) // 2,
                recall_query_tokens=tokens(query), startup_median_ms=round(statistics.median(starts), 3), samples=samples)
            row['first_initialize_ms'] = round(cold_ms, 3)
            if notes:
                row.update(control_notes_off_median_ms=round(statistics.median(control), 3),
                    work_notes_startup_delta_ms=round(statistics.median(starts) - statistics.median(control), 3),
                    pickup_warm_p95_ms=round(sorted(warm[1:])[math.ceil(0.95 * samples) - 1], 3), stored_notes=20)
            rows.append(row)
        finally:
            fixture.doCleanups()
    result = dict(binary_sha256=hashlib.sha256(CLI.read_bytes()).hexdigest(), fixture='Disposable managed projects; spawn + initialize + tools/list; no approved startup memories; 20 synthetic notes when enabled.',
        tokenizer='Maximum of bundled cl100k/o200k, compact complete definitions; not billing.', matrix=rows)
    for row in rows:
        base = next(r for r in rows if r['includes'] == row['includes'] and not r['work_notes'] and r['language_sample'] == row['language_sample'])
        row['pickup_definition_added_tokens'] = row['tool_definition_tokens'] - base['tool_definition_tokens'] if row['work_notes'] else 0
        plain_language = next(r for r in rows if r['includes'] == row['includes'] and r['work_notes'] == row['work_notes'] and not r['language_sample'])
        row['language_definition_added_tokens'] = row['tool_definition_tokens'] - plain_language['tool_definition_tokens'] if row['language_sample'] else 0
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(result, indent=2) + '\n')
    print(json.dumps(result, indent=2))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--samples', type=int, default=21)
    args = parser.parse_args()
    if not 5 <= args.samples <= 101:
        parser.error('--samples must be between 5 and 101')
    measure(args.out, args.samples)
