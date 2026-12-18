"""Check clinical membership on the two published fixtures, then time ID listing."""
import argparse
import csv
import hashlib
from pathlib import Path

import fhir4ds

from check_membership import check_case, check_runtime, patient_ids
from limits import invoke


def main(args):
    ids = patient_ids(args.dataset)
    if args.suite == "negation":
        originals = set((args.dataset / "original.ids").read_text().splitlines())
        cases = {"NoCalcium": set(ids) - originals, "NoAbsent": set(ids)}
    else:
        if set(ids) != set("ABCDEFGHIJKL"):
            raise ValueError("Expected the 12-patient clinical fixture from tests/clinical/check.cjs")
        cases = {"MissingTest": set("BCGH"), "HighResult": set("ADEK")}

    source = Path("tests/clinical/Clinical.cql").read_text()
    engine = args.benchmark / "cqlbase/study.db"
    db = args.benchmark / "fhir4ds/study.db"
    if not engine.is_file() or not db.is_file():
        raise FileNotFoundError("Import both databases before checking answers")
    args.out.mkdir()
    with fhir4ds.create_connection(database=str(db), threads=2) as conn:
        check_runtime(conn)
        for name, matches in cases.items():
            library = args.out / f"{name}.cql"
            library.write_text(source + f"\ndefine InInitialPopulation: {name}\n")
            check_case(conn, engine, library, name, ids, matches)

    with (args.out / "samples.csv").open("x") as f:
        writer = None
        for name, matches in cases.items():
            digest = hashlib.sha256("".join(key + "\n" for key in sorted(matches)).encode())
            oracle = dict(patients=len(matches), ids_sha256=digest.hexdigest())
            for system in ("fhir4ds", "cqlbase"):
                row = invoke(args, system, 512, name, args.out / f"{name}.cql", oracle)
                if writer is None:
                    writer = csv.DictWriter(f, fieldnames=row, lineterminator="\n")
                    writer.writeheader()
                writer.writerow(row)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("suite", choices=["negation", "clinical"])
    parser.add_argument("dataset", type=Path)
    parser.add_argument("benchmark", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--build", required=True)
    main(parser.parse_args())
