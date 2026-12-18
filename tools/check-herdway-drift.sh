#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 - "${1:-../Herdway}" <<'PY'
import json,sys
from pathlib import Path
root=Path('Sources/HerdwayShared')
manifest=json.loads((root/'provenance.json').read_text())
changed=[]
for name in manifest['files']:
    source=Path(sys.argv[1])/'Herdway/Core'/name
    if not source.exists() or (root/name).read_text().split('\n',1)[1] != source.read_text():
        changed.append(name)
print('Herdway drift: '+(', '.join(changed) if changed else 'none; '+manifest['commit']))
sys.exit(bool(changed))
PY
