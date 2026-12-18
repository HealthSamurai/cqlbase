"""Spool the resources of paginated FHIR R4 searches as NDJSON, one file per type."""
import http.client
import ipaddress
import json
import os
import re
import secrets
import sys
import urllib.error
import urllib.parse
import urllib.request

from common import Arguments, SourceError, parse_json, positive, run

CREDENTIAL = "CQLBASE_FHIR_AUTHORIZATION"
TYPES = "Patient,Observation"
MAX_PAGE_BYTES = 64 * 1024 * 1024
TIMEOUT = 60
# JSON numbers travel between these marks so that 1.50 is not rewritten as 1.5.
MARK = secrets.token_hex(16)
MARKED = re.compile(f'"{MARK}([-+.0-9eE]+){MARK}"')


class Number(str):
    """The original digits between marks, distinct from a JSON string."""
    def __new__(cls, digits):
        return super().__new__(cls, MARK + digits + MARK)


class RefuseRedirects(urllib.request.HTTPRedirectHandler):
    def http_error_302(self, request, response, code, message, headers):
        raise SourceError(f"refusing HTTP {code} redirect. Use the final base URL")

    http_error_301 = http_error_303 = http_error_307 = http_error_308 = http_error_302


def split_url(url):
    """Return (origin, path, query) for an http(s) URL without user information."""
    if not re.fullmatch(r"[\x21-\x7e]+", url) or "\\" in url:
        raise SourceError("the URL contains unsupported characters")
    try:
        parts = urllib.parse.urlsplit(url)
        port = parts.port or {"http": 80, "https": 443}[parts.scheme]
    except (ValueError, KeyError):
        raise SourceError("expected an http or https URL") from None
    if not parts.hostname:
        raise SourceError("the URL has no host")
    if "@" in parts.netloc:
        raise SourceError("the URL contains user information. "
                          f"Pass credentials in {CREDENTIAL}")
    return (parts.scheme, parts.hostname, port), parts.path, parts.query


def is_loopback(host):
    try:
        return ipaddress.ip_address(host).is_loopback
    except ValueError:
        return host == "localhost"


class Server:
    def __init__(self, base, credential):
        self.origin, self.path, query = split_url(base)
        if query or "?" in base or "#" in base:
            raise SourceError("the base URL must not contain a query or fragment")
        self.path = self.path.rstrip("/")
        scheme, host, port = self.origin
        self.root = f"{scheme}://{f'[{host}]' if ':' in host else host}:{port}"
        self.headers = {"Accept": "application/fhir+json", "User-Agent": "cqlbase"}
        if credential is not None:
            if not re.fullmatch(r"[\x21-\x7e]+( [\x21-\x7e]+)*", credential):
                raise SourceError(f"{CREDENTIAL} must be one Authorization header value")
            if scheme != "https" and not is_loopback(host):
                raise SourceError("refusing to send credentials over plain HTTP. Use https")
            self.headers["Authorization"] = credential
        # Proxies from the environment would be another recipient of the credentials.
        self.opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({}), RefuseRedirects())

    def follow(self, current, link):
        """Resolve a page link. Reuse our own origin text so no other host can be reached."""
        try:
            origin, path, query = split_url(urllib.parse.urljoin(current, link))
        except (SourceError, ValueError):
            raise SourceError("the next link is not a usable http or https URL") from None
        if origin != self.origin:
            raise SourceError("refusing a next link to a different origin. "
                              "Check the base URL configured on the server")
        return f"{self.root}{path}{'?' + query if query else ''}"

    def get(self, url):
        request = urllib.request.Request(url, headers=self.headers)
        try:
            with self.opener.open(request, timeout=TIMEOUT) as response:
                if response.status != 200:
                    raise SourceError(f"HTTP {response.status}, expected 200")
                if response.headers.get("Content-Encoding", "identity") != "identity":
                    raise SourceError("unexpected compressed response")
                body = response.read(MAX_PAGE_BYTES + 1)
                if len(body) > MAX_PAGE_BYTES:
                    raise SourceError("the page exceeds 64 MiB. Use a smaller --page-size")
                # http.client clears response.length only after the declared body arrives.
                if response.length:
                    raise SourceError("incomplete HTTP response")
                return body
        except urllib.error.HTTPError as cause:
            hint = f". Check {CREDENTIAL}" if cause.code in (401, 403) else ""
            raise SourceError(f"HTTP {cause.code}{hint}") from None
        except http.client.HTTPException as cause:
            raise SourceError(f"invalid HTTP response ({type(cause).__name__})") from None
        except OSError as cause:
            reason = getattr(cause, "reason", cause)
            detail = getattr(reason, "strerror", None) or type(reason).__name__
            raise SourceError(f"request failed ({detail})") from None


def require(condition, message):
    if not condition:
        raise SourceError(f"malformed search Bundle: {message}")


def read_bundle(body, resource_type):
    """Return (resources, total, next link, number of informational outcomes)."""
    bundle = parse_json(body, Number)
    require(isinstance(bundle, dict) and bundle.get("resourceType") == "Bundle",
            "the response is not a Bundle")
    require(bundle.get("type") == "searchset", "type is not searchset")
    entries, links = bundle.get("entry", []), bundle.get("link", [])
    require(isinstance(entries, list), "entry is not an array")
    require(isinstance(links, list), "link is not an array")
    total = bundle.get("total")
    if total is not None:
        digits = total[len(MARK):-len(MARK)] if isinstance(total, Number) else ""
        require(re.fullmatch("[0-9]{1,18}", digits), "total is not a non-negative integer")
        total = int(digits)
    resources, outcomes = [], 0
    for entry in entries:
        require(isinstance(entry, dict) and isinstance(entry.get("resource"), dict),
                "an entry has no resource")
        resource, search = entry["resource"], entry.get("search", {})
        require(isinstance(search, dict), "entry.search is not an object")
        mode = search.get("mode", "match")
        if resource.get("resourceType") == "OperationOutcome" and mode == "outcome":
            issues = resource.get("issue")
            require(isinstance(issues, list) and issues
                    and all(isinstance(issue, dict) for issue in issues),
                    "an OperationOutcome has no issues")
            if any(issue.get("severity") not in ("warning", "information") for issue in issues):
                raise SourceError("the server reported an error in the search results")
            outcomes += 1
            continue
        require(mode == "match" and resource.get("resourceType") == resource_type,
                f"an entry is not a matching {resource_type}")
        resources.append(resource)
    pages = []
    for link in links:
        require(isinstance(link, dict) and type(link.get("relation")) is str
                and type(link.get("url")) is str, "a link has no relation or url")
        if link["relation"] == "next":
            pages.append(link["url"])
    require(len(pages) <= 1, "more than one next link")
    return resources, total, pages[0] if pages else None, outcomes


def search(server, resource_type, page_size, output):
    query = urllib.parse.urlencode(
        {"_count": page_size, "_sort": "_id", "_total": "accurate"})
    url = f"{server.root}{server.path}/{resource_type}?{query}"
    visited, total, count, outcomes = set(), None, 0, 0
    while url:
        page = len(visited) + 1
        try:
            if url in visited:
                raise SourceError("the next links form a loop")
            visited.add(url)
            resources, stated, link, notes = read_bundle(server.get(url), resource_type)
            outcomes += notes
            if None not in (total, stated) and total != stated:
                raise SourceError("the total changed between pages. "
                                  "Retry while the server is not being updated")
            total = stated if total is None else total
            for resource in resources:
                output.write(MARKED.sub(r"\1", json.dumps(resource, separators=(",", ":"))))
                output.write("\n")
            count += len(resources)
            url = server.follow(url, link) if link is not None else None
        except SourceError as cause:
            raise SourceError(f"{resource_type} search, page {page}: {cause}") from None
    if total is not None and total != count:
        raise SourceError(f"{resource_type} search: received {count} resources, "
                          f"but the server stated a total of {total}")
    print(f"{resource_type}: {count} resources in {len(visited)} pages", file=sys.stderr)
    if total is None:
        print(f"{resource_type}: the server gave no total, so completeness is unchecked",
              file=sys.stderr)
    if outcomes:
        print(f"{resource_type}: skipped {outcomes} informational outcomes", file=sys.stderr)


def main():
    parser = Arguments(prog="cqlbase import-fhir DB", description=__doc__)
    parser.add_argument("output", help="directory for the spooled NDJSON")
    parser.add_argument("base", metavar="BASE_URL")
    parser.add_argument("--page-size", type=positive, default=100)
    parser.add_argument("--types", default=TYPES)
    arguments = parser.parse_args()
    types = arguments.types.split(",")
    if len(set(types)) != len(types) or \
            not all(re.fullmatch("[A-Z][A-Za-z]{0,63}", name) for name in types):
        parser.error("types")
    server = Server(arguments.base, os.environ.pop(CREDENTIAL, None))
    os.mkdir(arguments.output, 0o700)
    for name in types:
        path = os.path.join(arguments.output, f"{name}.ndjson")
        with open(path, "x", encoding="ascii") as output:
            search(server, name, arguments.page_size, output)


run(main)
