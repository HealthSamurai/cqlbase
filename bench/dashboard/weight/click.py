"""Embedded ClickHouse control for the million-patient weight demo."""
from pathlib import Path
import json
import sys
import time

# Same date, quantity and coding must be on the same row.
MATCH = """
    FROM observations
    WHERE system_uri = 'http://loinc.org' AND code = '29463-7'
      AND toYear(instant) = 2025
      AND unit_system = 'http://unitsofmeasure.org'
      AND unit_code = 'kg' AND amount >= 90.0
"""
IDS = "SELECT DISTINCT patient_id " + MATCH
DISTRIBUTION = """
    SELECT count(), sum(n), countIf(n = 1), countIf(n = 2),
           countIf(n = 3), countIf(n = 4), countIf(n >= 5)
    FROM (SELECT patient_id, count() AS n """ + MATCH + " GROUP BY patient_id)"

SCHEMA = """
        CREATE TABLE observations (
          patient_id String, system_uri LowCardinality(String), code LowCardinality(String),
          instant DateTime64(3, 'UTC'), unit_system LowCardinality(String),
          unit_code LowCardinality(String), amount Float64
        ) ENGINE = MergeTree ORDER BY (system_uri, code, toYear(instant), patient_id, instant)
    """

def load(db, source):
    db.query(SCHEMA)
    db.query(f"""
        INSERT INTO observations SELECT patient_id, system_uri, code,
          fromUnixTimestamp64Milli(at_ms, 'UTC'), unit_system, unit_code, amount
        FROM file('{source}', Parquet)
    """)
    db.query('OPTIMIZE TABLE observations FINAL')
    rows = db.query('SELECT count(), uniqExact(patient_id) FROM observations', 'TSV').bytes()
    if rows.strip() != b'8910746\t1000000':
        raise ValueError(rows)

def measure(db, rounds):
    settings = db.query("""
        SELECT version(), getSetting('max_threads'), getSetting('use_query_cache'),
               getSetting('use_query_condition_cache'), getSetting('optimize_aggregation_in_order')
    """, "TSV").bytes().split()
    if settings[1:] != [b'1', b'false', b'false', b'true']:
        raise ValueError(settings)
    print(settings[0].decode(), file=sys.stderr)
    for _ in range(rounds):
        start = time.perf_counter_ns()
        raw = db.query(IDS, 'TSV').bytes()
        fetched = time.perf_counter_ns()
        ids = raw.decode('ascii').splitlines()
        stop = time.perf_counter_ns()
        print(json.dumps([stop - start, ids, fetched - start]))
        start = time.perf_counter_ns()
        data = db.query(DISTRIBUTION, 'TSV').bytes()
        patients, events, *bins = map(int, data.split())
        result = [patients, events, [1_000_000 - patients, *bins]]
        stop = time.perf_counter_ns()
        print(json.dumps([stop - start, result]))

if __name__ == '__main__':
    from chdb import session

    db = session.Session(str(Path(sys.argv[1]).resolve()))
    try:
        db.query('SET max_threads=1, use_query_cache=0, use_query_condition_cache=0, optimize_aggregation_in_order=1')
        if sys.argv[2] == 'load':
            load(db, Path(sys.argv[3]).resolve())
        else:
            measure(db, int(sys.argv[2]))
    finally:
        db.close()
