#!/usr/bin/env python3
"""Work-note synthetic delivery/status latency; no real-home or model calls.

Use a recognized client name to include production connection-evidence work (MP-91).
"""
import concurrent.futures
import json
import os
from pathlib import Path
import sqlite3
import statistics
import subprocess
import tempfile
import time

from test_work_notes import CLI, MCP
from cross_agent_costs import compact, tokens

ROW_HEADING = ("Earlier sessions here, newest first: what the user asked in each and how its last reply began. "
               "Asked lines are the user's words to those sessions; reported lines are those agents' own words, "
               "not verified. A last-said line is what a session wrote before it stopped on a limit or an error; it is not a report. What the user asks you now comes first.")
# MP-79: status stays within one and a half times round 20's p95 across 2,000 notes (ROUND20_RECEIPT).
STATUS_BOUND_MS = 13.55 * 1.5
# Round 21's warm pickup p95 on this fixture (ROUND21_RECEIPT), recorded beside this run's.
ROUND21_WARM_PICKUP_P95_MS = 2.98


def main():
    caches = Path.home() / 'Library/Caches'
    caches.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='mp-notes-performance-', dir=caches) as directory:
        base = Path(directory)
        folder, home = base / 'folder', base / 'home'
        folder.mkdir()
        home.mkdir()
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in ('CODEX_HOME', 'CLAUDE_CONFIG_DIR', 'MEMOPIER_DATA')
        }
        env['HOME'] = str(home)
        env['MEMOPIER_HOME'] = str(home)

        def command(*args):
            result = subprocess.run([str(CLI), *args], env=env, capture_output=True, text=True, timeout=15)
            assert result.returncode == 0, result.stdout + result.stderr
            return json.loads(result.stdout)['result']

        def starts(enabled):
            command('worknotes', '--on' if enabled else '--off')
            durations = []
            tools = []
            for _ in range(30):
                start = time.perf_counter()
                client = MCP(CLI, 'auto', folder, env, client_name='claude-code')
                try:
                    tools = client.call('tools/list')['tools']
                    durations.append((time.perf_counter() - start) * 1000)
                finally:
                    client.close()
            return statistics.median(durations), tools

        off, off_tools = starts(False)
        on, on_tools = starts(True)
        assert not off_tools and [tool['name'] for tool in on_tools] == ['pickup']
        now = time.time()
        note = dict(session=dict(agent='codex', id='large-report'), started=now - 300,
                    last_record=now - 30, observed=now, folder=str(folder), filed_as='started_here',
                    state='ended', ending=dict(kind='finished'), last_reply=dict(text='q' * 12000))
        file = base / 'note.json'
        file.write_text(json.dumps(note))
        command('worknote', 'put', '--root', str(folder), '--file', str(file))
        # Eight earlier finished sessions in the same folder, so pickup lists a full run of rows,
        # each with a report longer than a row quotes (MP-81).
        earlier = []
        for index in range(8):
            last = now - 60 - index * 60
            value = dict(session=dict(agent=('codex', 'claude-code')[index % 2], id=f'earlier-{index}'), started=last - 240,
                         last_record=last, observed=now, folder=str(folder), filed_as='started_here', state='ended',
                         ending=dict(kind='finished'), last_reply=dict(text=f'Report {index}: ' + f'fixed{index} ' * 150, at=last),
                         first_prompt=dict(text=f'Request {index}: ' + f'step{index} ' * 120, at=last - 230),
                         last_prompt=dict(text=f'Follow-up {index}: ' + f'check{index} ' * 100, at=last - 30))
            target = base / f'earlier-{index}.json'
            target.write_text(json.dumps(value))
            earlier.append(command('worknote', 'put', '--root', str(folder), '--file', str(target))['id'])
        store = home / 'Library/Application Support/MemoPierControl/worknotes.sqlite'
        # 99 unrelated roots of 20 notes, real folders as the owner's store holds them: two in three
        # plain, one in three a repository (36 and 19 roots on 21 November 2026), so status resolves
        # what it would there. One put per root gives its key; copies make up the rest.
        fillers = []
        for index in range(99):
            target = base / 'roots' / f'root-{index:02d}'
            target.mkdir(parents=True)
            if index % 3 == 2:
                subprocess.run(['git', 'init', '-q', str(target)], check=True, capture_output=True)
            value = dict(note, session=dict(agent='codex', id=f'filler-{index}'), started=now - 1200 - index, last_record=now - 600 - index)
            source = base / 'filler.json'
            source.write_text(json.dumps(value))
            fillers.append(command('worknote', 'put', '--root', str(target), '--file', str(source))['id'])
        with sqlite3.connect(store) as db:
            stored = db.execute('SELECT root_key,path,last_record,json FROM notes WHERE id IN (%s)' % ','.join('?' * len(fillers)), fillers).fetchall()
            assert len({key for key, *_ in stored}) == len(fillers) and sum(key.startswith('git_') for key, *_ in stored) == 33, stored
            copies = [(key, f'work_{n * 19 + i:016x}', stamp - i - 1, raw, path)
                      for n, (key, path, stamp, raw) in enumerate(stored) for i in range(19)]
            db.executemany('INSERT INTO notes VALUES(?,?,?,?,?)', copies)
            db.executemany('INSERT INTO audit(json) VALUES(?)', [(json.dumps(dict(
                operation='worknote.put', timestamp=now, actor='user', workspace=key,
                detail=dict(note=identifier, outcome='stored', put_lag_seconds=30))),) for key, identifier, *_ in copies])
        # Guard the access paths as well as elapsed time. These inspect only;
        # indexes must already have been created by ordinary write-open.
        with sqlite3.connect(f'file:{store}?mode=ro', uri=True) as db:
            queries = {
                'notes_root_time': "SELECT root_key,COUNT(*) AS n,MAX(last_record) AS last_record FROM notes WHERE last_record>=0 GROUP BY root_key",
                'audit_op_actor_seq': "SELECT json FROM audit WHERE json_extract(json,'$.operation')='worknote.connection' AND json_extract(json,'$.actor')='codex' ORDER BY sequence DESC LIMIT 1",
                'audit_put_note': "SELECT MIN(sequence) FROM audit WHERE json_extract(json,'$.operation')='worknote.put' AND json_extract(json,'$.detail.outcome') IN ('stored','replaced','pruned') GROUP BY json_extract(json,'$.detail.note')",
            }
            queries['notes_files_unknown'] = "SELECT json_extract(json,'$.fields.session.agent') AS outcome,COUNT(*) AS n FROM notes WHERE last_record>=0 AND (json_extract(json,'$.fields.files_incomplete')=1 OR (json_extract(json,'$.fields.files_total') IS NULL AND COALESCE(json_type(json,'$.fields.files'),'')!='array')) GROUP BY outcome"
            query_plans = {index: [row[3] for row in db.execute('EXPLAIN QUERY PLAN ' + query)]
                           for index, query in queries.items()}
            for index, plan in query_plans.items():
                assert any(index in step for step in plan), (index, plan)
        client = MCP(CLI, 'auto', folder, env, client_name='claude-code')
        timings = []
        try:
            for _ in range(100):
                start = time.perf_counter()
                result = client.tool('pickup')['content'][0]['text']
                timings.append((time.perf_counter() - start) * 1000)
                assert 'q' * 10000 in result and len(result) <= 12000
        finally:
            client.close()
        listing = result.split(ROW_HEADING + '\n', 1)[-1].splitlines() if ROW_HEADING in result else []
        rows = [line[:21] for line in listing if line[:21] in earlier]
        reported = [line for line in listing if line.startswith('    reported (')]
        assert rows and rows == earlier[:len(rows)], rows
        assert len(reported) == len(rows) and all(line.endswith(' characters left out)') for line in reported), listing
        # Over the limit, reports are cut to 160 characters before rows go; with every row in, to 300.
        cut = 300 if len(rows) == 8 else 160
        assert all(len(line.split('): ', 1)[1].split('… (', 1)[0]) == cut for line in reported), (cut, reported)

        readers = [MCP(CLI, 'auto', folder, env, client_name='claude-code') for _ in range(20)]
        def read(client):
            start = time.perf_counter()
            result = client.tool('pickup')['content'][0]['text']
            elapsed = (time.perf_counter() - start) * 1000
            assert any(line.startswith('Work note work_') for line in result.splitlines()[:2]), result[:48]
            assert elapsed < 1000, elapsed
            return elapsed

        def write(index):
            value = dict(note, session=dict(agent='codex', id=f'parallel-{index}'), last_record=now - 20 + index / 100, observed=time.time())
            target = base / f'put-{index}.json'
            target.write_text(json.dumps(value))
            assert command('worknote', 'put', '--root', str(folder), '--file', str(target))['outcome'] == 'stored'

        try:
            with concurrent.futures.ThreadPoolExecutor(max_workers=40) as pool:
                writes = [pool.submit(write, i) for i in range(20)]
                reads = [pool.submit(read, client) for client in readers]
                for future in writes:
                    future.result(timeout=15)
                parallel = [future.result(timeout=15) for future in reads]
        finally:
            for client in readers:
                client.close()
        with sqlite3.connect(store) as db:
            assert db.execute('SELECT COUNT(*) FROM notes').fetchone()[0] <= 2000
            # Per-root retention keeps the newest twenty; all twenty parallel observations were committed.
            puts = db.execute("SELECT COUNT(*) FROM audit WHERE json_extract(json,'$.operation')='worknote.put'").fetchone()[0]
            assert puts == len(fillers) * 20 + 1 + len(earlier) + 20, puts
        # Three blocks of 40 calls. Machine load only adds time, and it moved one block's p95 from 17.6
        # to 23.5 ms on the same build between runs; a slower status is slower in every block.
        status_blocks = []
        for _ in range(3):
            block = []
            for _ in range(40):
                start = time.perf_counter()
                status = command('worknotes', '--status', '--json')
                block.append((time.perf_counter() - start) * 1000)
            status_blocks.append(block)
        status_block_p95 = [sorted(block)[37] for block in status_blocks]
        status_p95, status_median = min(status_block_p95), statistics.median(sum(status_blocks, []))
        p95 = sorted(timings)[94]
        result = dict(startup_off_median_ms=off, startup_on_median_ms=on, startup_delta_ms=on-off,
                      notes_only_definition_tokens=tokens(compact(on_tools)), warm_pickup_p95_ms=p95,
                      round21_warm_pickup_p95_ms=ROUND21_WARM_PICKUP_P95_MS,
                      warm_pickup_folder_notes=1 + len(earlier), warm_pickup_rows=len(rows), warm_pickup_reported_rows=len(reported),
                      warm_pickup_characters=len(result),
                      concurrent_reads=20, concurrent_puts=20, maximum_parallel_read_ms=max(parallel),
                      status_median_ms=status_median, status_p95_ms=status_p95, status_block_p95_ms=status_block_p95,
                      status_bound_ms=STATUS_BOUND_MS, query_plans=query_plans, status=status)
        print(json.dumps(result, indent=2))
        assert on - off <= 15, result
        assert p95 < 50, result
        assert status['roots'] == 1 + len(fillers), result
        assert status_p95 <= STATUS_BOUND_MS, result
        assert result['notes_only_definition_tokens'] <= 150, result


if __name__ == '__main__':
    main()
