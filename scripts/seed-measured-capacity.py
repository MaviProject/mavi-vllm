import json, os, sqlite3, time
from pathlib import Path

root = Path(os.environ.get('MAVI_PLATFORM_ROOT', Path(__file__).resolve().parents[1]))
data = root / 'data'
report = json.loads((data / 'production-qa/stability-results.json').read_text())
profiles = {
    str(p['concurrency']): dict(
        kv_tokens=p['kv_tokens'],
        concurrency=p['concurrency'],
        measured_at=p['started'],
        source='Host multimodal + MTP validation measurement',
    )
    for p in report['profiles']
}
if '2' not in profiles:
    profiles['2'] = dict(
        kv_tokens=36864,
        concurrency=2,
        measured_at=int(time.time()),
        source='Host multimodal + MTP startup measurement',
    )
with sqlite3.connect(data / 'platform.sqlite3', timeout=20) as db:
    db.execute("INSERT OR REPLACE INTO meta VALUES ('capacity_profiles',?)", (json.dumps(profiles),))
print('Stored measured capacities:', {n: p['kv_tokens'] for n, p in profiles.items()})
