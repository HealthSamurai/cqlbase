"""Prepare files to embed in the executable. Run after npm ci in web/."""
import hashlib
from pathlib import Path
import shutil


modules = Path("node_modules")
public = Path("public")
public.mkdir(exist_ok=True)
assets = ("console.css", "console.js", "tokens.css", "mark.svg", "live.css", "live.js", "navigation.css")
for path in assets:
    shutil.copyfile(path, public / path)
shutil.copyfile(modules / "htmx.org/dist/htmx.min.js", public / "htmx.min.js")
libraries = ["htmx.org", "lucide-static"]
for name in ["inter", "jetbrains-mono"]:
    package = "@fontsource-variable/" + name
    libraries.append(package)
    shutil.copyfile(modules / package / f"files/{name}-latin-wght-normal.woff2",
                    public / f"{name}.woff2")
with (public / "licenses.txt").open("w") as out:
    out.write(Path("../LOINC_short_license.txt").read_text() + "\n")
    out.write("Aidbox UI design tokens\n" + Path("tokens.LICENSE").read_text() + "\n")
    for lib in libraries:
        out.write(lib + "\n" + (modules / lib / "LICENSE").read_text() + "\n")

icons = """database book-open panel-left square-terminal users file-code-2 search
copy rotate-ccw play chevron-up chevron-down chevron-right chevron-left chevrons-left
chevrons-right timer clock-3 circle-help circle-check circle-minus code-xml hash
stethoscope droplet chart-no-axes-column-increasing clipboard-list test-tube-diagonal
flask-conical table-2 braces x circle-alert filter arrow-up-right check info menu
list-filter user-round activity layers-3 file-text arrow-left plus trash-2 save
arrow-right arrow-right-left pencil-line git-commit-horizontal""".split()
with (public / "icons.svg").open("w") as out:
    out.write('<svg xmlns="http://www.w3.org/2000/svg">\n')
    for icon in icons:
        svg = (modules / f"lucide-static/icons/{icon}.svg").read_text()
        body = svg.split("<svg", 1)[1].split(">", 1)[1].split("</svg>", 1)[0]
        out.write(f'<symbol id="{icon}" viewBox="0 0 24 24">{body}</symbol>\n')
    out.write("</svg>\n")

version = hashlib.sha256(b"".join((public / path).read_bytes() for path in (*assets, "icons.svg", "htmx.min.js", "inter.woff2", "jetbrains-mono.woff2"))).hexdigest()[:16]
(public / "version.txt").write_text(version)
