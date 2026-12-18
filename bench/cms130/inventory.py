"""List what each CMS130 definition needs from an engine: ELM nodes, functions, retrieves, fields and terminology."""
import argparse
import base64
import json
import sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
MAIN = "CMS130FHIRColorectalCancerScrn"
GROUPS = ["Initial Population", "Denominator", "Denominator Exclusions", "Numerator"]
# Metadata that never affects evaluation. Type specifiers inside it must not count as reachable nodes.
METADATA = {"annotation", "localId", "locator", "resultTypeName", "resultTypeSpecifier", "signature"}


def type_name(specifier):
    """Render a type specifier, so that FunctionRef signatures can be matched with FunctionDef operands."""
    kind = specifier["type"]
    if kind == "NamedTypeSpecifier":
        return specifier["name"].replace("{http://hl7.org/fhir}", "FHIR.").replace("{urn:hl7-org:elm-types:r1}", "")
    if kind == "ListTypeSpecifier":
        return f'List<{type_name(specifier["elementType"])}>'
    if kind == "IntervalTypeSpecifier":
        return f'Interval<{type_name(specifier["pointType"])}>'
    if kind == "ChoiceTypeSpecifier":
        return f'Choice<{", ".join(sorted(type_name(c) for c in specifier["choice"]))}>'
    raise ValueError(f"Unknown type specifier {kind}")


class Inventory:
    def __init__(self, libraries):
        self.libraries = libraries
        self.definitions, self.functions = {}, {}
        for name, library in libraries.items():
            for definition in library["statements"]["def"]:
                if definition.get("type") == "FunctionDef":
                    operands = tuple(type_name(o["operandTypeSpecifier"]) for o in definition.get("operand", []))
                    self.functions[name, definition["name"], operands] = definition
                else:
                    self.definitions[name, definition["name"]] = definition

    def resolve_library(self, name, alias):
        if not alias:
            return name
        include = next(d for d in self.libraries[name]["includes"]["def"] if d["localIdentifier"] == alias)
        target = self.libraries[include["path"]]
        if target["identifier"]["version"] != include["version"]:
            raise ValueError(f"{name} needs {include['path']} {include['version']}")
        return include["path"]

    def declared(self, name, section, reference):
        library = self.resolve_library(name, reference.get("libraryName"))
        declaration = next(d for d in self.libraries[library][section]["def"] if d["name"] == reference["name"])
        return declaration.get("id"), declaration, library

    def reach(self, library, name):
        """Walk everything reachable from one definition. Each definition and function counts once."""
        found = {k: set() for k in ("definitions", "functions", "valuesets", "codes", "fields")}
        nodes, retrieves, seen, current = Counter(), Counter(), set(), {}

        def enter(key, body, where, scopes):
            if key not in seen:
                seen.add(key)
                walk(body, where, scopes)

        def source_type(value):
            """The type a Property is read from. Nodes that the translator inserted carry no result type."""
            if "resultTypeSpecifier" in value:
                return type_name(value["resultTypeSpecifier"])
            if "resultTypeName" in value:
                return type_name(dict(type="NamedTypeSpecifier", name=value["resultTypeName"]))
            if value["type"] == "ExpressionRef" and value["name"] == "Patient":
                return "FHIR.Patient"
            if value["type"] == "Property":
                return field(value)
            return f'({value["type"]})'

        def field(value):
            source = value.get("source")
            owner = source_type(source) if source else current.get(value.get("scope"), "(scope)")
            return f'{owner}.{value["path"]}'

        def walk(value, where, scopes):
            if isinstance(value, list):
                for child in value:
                    walk(child, where, scopes)
                return
            if not isinstance(value, dict):
                return
            kind = value.get("type")
            if isinstance(kind, str) and not kind.endswith("TypeSpecifier") and kind != "FunctionDef":
                nodes[kind] += 1
            if kind == "ExpressionRef":
                target = self.resolve_library(where, value.get("libraryName"))
                found["definitions"].add(f'{target}.{value["name"]}')
                enter((target, value["name"]), self.definitions[target, value["name"]]["expression"], target, {})
            elif kind == "FunctionRef":
                target = self.resolve_library(where, value.get("libraryName"))
                signature = tuple(type_name(s) for s in value.get("signature", []))
                # Choice operands can accept a narrower argument. Then the name and arity must be unique.
                matches = [k for k in self.functions if k == (target, value["name"], signature)] or [
                    k for k in self.functions if k[:2] == (target, value["name"]) and len(k[2]) == len(value["operand"])]
                if len(matches) != 1:
                    raise ValueError(f"{where}: {len(matches)} matches for {target}.{value['name']}{signature}")
                function = self.functions[matches[0]]
                found["functions"].add(f'{target}.{value["name"]}({", ".join(matches[0][2])})')
                operands = {o["name"]: type_name(o["operandTypeSpecifier"]) for o in function.get("operand", [])}
                enter(matches[0], function["expression"], target, operands)
            elif kind == "Retrieve":
                codes = value.get("codes", {})
                reference = codes
                while reference.get("type") in ("ToList", "ToConcept", "ToCode", "List"):
                    reference = reference.get("operand") or reference["element"][0]
                label = "none"
                if reference.get("type") == "ValueSetRef":
                    label = "ValueSet"
                elif reference:
                    label = "direct code"
                retrieves[f'{type_name(dict(type="NamedTypeSpecifier", name=value["dataType"]))} '
                          f'{value["templateId"].rsplit("/", 1)[1]} by {value.get("codeProperty")} '
                          f'{value.get("codeComparator")} {label}'] += 1
            elif kind == "ValueSetRef":
                found["valuesets"].add(self.declared(where, "valueSets", value)[0])
            elif kind == "CodeRef":
                identifier, declaration, library = self.declared(where, "codes", value)
                system = self.declared(library, "codeSystems", declaration["codeSystem"])[0]
                found["codes"].add(f"{system}|{identifier}")
            elif kind == "Property":
                current.clear()
                current.update(scopes)
                found["fields"].add(field(value))
            if kind == "Query":
                scopes = dict(scopes)
                for part in value.get("source", []) + value.get("relationship", []):
                    element = source_type(part["expression"])
                    scopes[part["alias"]] = element[5:-1] if element.startswith("List<") else element
            for name, child in value.items():
                if name not in METADATA and name != "type":
                    walk(child, where, scopes)

        enter((library, name), self.definitions[library, name]["expression"], library, {})
        return dict({k: sorted(v) for k, v in found.items()}, retrieves=dict(sorted(retrieves.items())),
                    nodes=dict(nodes.most_common()))


def stripped(value):
    """Drop metadata and empty properties, so that only executable content remains."""
    if isinstance(value, dict):
        return {k: stripped(v) for k, v in value.items() if k not in METADATA and v not in ([], None)}
    return [stripped(v) for v in value] if isinstance(value, list) else value


def published(source):
    """Yield (library, CQL, ELM) from the Library resources published in the pinned revision."""
    for path in sorted((source / "cqframework/input/resources/library").glob("*.json")):
        library = json.loads(path.read_text())
        content = {c["contentType"]: base64.b64decode(c["data"]) for c in library["content"]}
        yield path.stem, content["text/cql"].decode(), json.loads(content["application/elm+json"])["library"]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--work", type=Path, default=HERE / "work")
    parser.add_argument("--update", action="store_true", help="rewrite inventory.json instead of checking it")
    args = parser.parse_args()
    libraries = {path.stem: json.loads(path.read_text())["library"] for path in sorted((args.work / "elm").glob("*.json"))}
    versions, same_cql, same_elm = {}, {}, {}
    copy = args.work / "elm-published"
    copy.mkdir(exist_ok=True)
    for name, cql, elm in published(args.work / "source"):
        # reference.cjs --elm can evaluate this copy, which translator 3.27.0 produced.
        (copy / f"{name}.json").write_text(json.dumps(dict(library=elm)))
        file = (args.work / f"source/cqframework/input/cql/{name}.cql").read_text()
        same_cql[name] = cql.split() == file.split()
        ours, theirs = stripped(libraries[name]["statements"]), stripped(elm["statements"])
        same_elm[name] = ours == theirs
        versions[name] = libraries[name]["identifier"]["version"]
    inventory = Inventory(libraries)
    result = dict(
        translator=libraries[MAIN]["annotation"][0]["translatorVersion"],
        libraries=versions,
        publishedCqlMatches=same_cql, publishedElmMatches=same_elm,
        definitions={name: inventory.reach(MAIN, name) for name in GROUPS})
    text = json.dumps(result, indent=2) + "\n"
    recorded = HERE / "inventory.json"
    if args.update:
        recorded.write_text(text)
    elif recorded.read_text() != text:
        (args.work / "inventory.json").write_text(text)
        sys.exit(f"Result differs from inventory.json. Compare it with {args.work}/inventory.json")
    for name, needs in result["definitions"].items():
        print(f'{name}: {len(needs["nodes"])} node types, {len(needs["functions"])} functions, '
              f'{sum(needs["retrieves"].values())} retrieves, {len(needs["valuesets"])} ValueSets, '
              f'{len(needs["codes"])} direct codes')


if __name__ == "__main__":
    main()
