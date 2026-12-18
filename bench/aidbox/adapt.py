"""Install separate SQLQuery copies for the known ValueSet error on edge:69a68d4aef."""
import argparse
import hashlib
import json
from pathlib import Path
from urllib.parse import quote

from seed import call

HERE = Path(__file__).resolve().parent
BASE = "https://cqlbase.example.org/Library"
UPSTREAM = "https://health-samurai.io/fhir/Library"
CONCEPT = "https://health-samurai.io/fhir/ViewDefinition/concept"


def libraries(example):
    copied = {}
    for line in (HERE.parent / "cms130-sql/sources.sha256").read_text().splitlines():
        digest, name = line.split()
        if not name.startswith("sqlquery/"):
            continue
        data = (example / name).read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f"Unverified SQLQuery {name}")
        lib = json.loads(data)
        copied[lib["url"]] = lib
    if len(copied) != 7:
        raise ValueError("Expected three CMS130 libraries and four shared exclusions")
    for url, lib in copied.items():
        name = lib["id"]
        if url != f"{UPSTREAM}/{name}" or "vd_concept" in json.dumps(lib["content"]):
            raise ValueError(f"Unexpected dependency in {name}")
        lib["id"] = "cqlbase-" + name.replace("_", "-")
        lib["url"] = f"{BASE}/{name}"
        deps = []
        for dep in lib["relatedArtifact"]:
            ref = dep["resource"]
            if ref == CONCEPT and dep["label"] == "vd_concept":
                continue
            if ref in copied:
                dep["resource"] = ref.replace(UPSTREAM, BASE)
            deps.append(dep)
        lib["relatedArtifact"] = deps
    return sorted(copied.values(), key=lambda lib: "cms130" in lib["id"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("example", type=Path)
    parser.add_argument("--install", action="store_true", help="create copies on the isolated loopback instance")
    args = parser.parse_args()
    libs = libraries(args.example)
    if not args.install:
        print("Verified", len(libs), "libraries, no changes")
        return
    if call("metadata")["software"]["version"] != "edge:69a68d4aef":
        raise ValueError("Try the upstream example first on other releases")
    for lib in libs:
        if call("Library?url=" + quote(lib["url"], safe="")).get("total") != 0:
            raise ValueError(f"Library present or unknown total for {lib['id']}")
    for lib in libs:
        result = call("Library/" + lib["id"], lib, create_only=True)
        if result.get("url") != lib["url"]:
            raise ValueError(f"Unexpected canonical for {lib['id']}")
        print(result["id"])


if __name__ == "__main__":
    main()
