#!/usr/bin/env python3
"""Build a static flat APT repository from a first-party GitHub Release catalog."""
import argparse
import bz2
from datetime import datetime, timezone
from email.utils import format_datetime
from fnmatch import fnmatchcase
import gzip
import hashlib
from html import escape
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile
from urllib.error import HTTPError
from urllib.parse import quote, urlsplit
from urllib.request import Request, urlopen

CHANNELS = {
    "rootful": "iphoneos-arm",
    "rootless": "iphoneos-arm64",
}
INDEXES = ("Packages", "Packages.gz", "Packages.bz2")
PACKAGE_RE = re.compile(r"[a-z0-9][a-z0-9.+-]+")
REPO_RE = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
ASSET_RE = re.compile(r"[A-Za-z0-9._+~-]+[.]deb")
IOS_RE = re.compile(r"\d+(?:[.]\d+){1,2}")


def parse_control(text):
    fields, key = {}, None
    for line in text.rstrip().splitlines():
        if line.startswith((" ", "\t")) and key:
            fields[key] += "\n" + line
            continue
        key, sep, value = line.partition(":")
        if not sep or not re.fullmatch(r"[A-Za-z0-9-]+", key):
            raise ValueError(f"Niepoprawne pole control: {line!r}")
        if key in fields:
            raise ValueError(f"Powtórzone pole control: {key}")
        fields[key] = value.lstrip()
    return fields


def version_order(left, right):
    if subprocess.run(["dpkg", "--compare-versions", left, "gt", right], check=False).returncode == 0:
        return 1
    if subprocess.run(["dpkg", "--compare-versions", left, "lt", right], check=False).returncode == 0:
        return -1
    return 0


def validate_entry(rule):
    channel = rule.get("channel")
    if channel not in CHANNELS:
        raise ValueError("Pole channel musi mieć wartość rootful lub rootless.")
    if rule.get("architecture") != CHANNELS[channel]:
        raise ValueError(f"Oczekiwana architektura dla {channel}: {CHANNELS[channel]}")
    if not isinstance(rule.get("asset"), str) or not rule["asset"].endswith(".deb"):
        raise ValueError("Podaj nazwę lub wzorzec z końcówką .deb w polu asset.")
    minimum = rule.get("min_ios", "")
    maximum = rule.get("max_ios")
    if not IOS_RE.fullmatch(minimum) or maximum is not None and not IOS_RE.fullmatch(maximum):
        raise ValueError("Wersje iOS muszą mieć format 15.0 lub 15.0.1.")
    if maximum and version_order(minimum, maximum) > 0:
        raise ValueError("Maksymalny iOS jest niższy od minimalnego.")
    if rule.get("cpu", "arm64" if channel == "rootless" else "armv7") not in {"armv7", "arm64", "arm64e", "universal", "unknown"}:
        raise ValueError("Nieznany wariant CPU.")


def asset_path_is_safe(name):
    if not ASSET_RE.fullmatch(name) or name[0] == ".":
        raise ValueError(f"Niedozwolona nazwa pakietu: {name!r}")


def payload_layout(path, channel):
    # Inspect the tar table only. Maintainer scripts and payload files are never run or extracted.
    process = subprocess.Popen(["dpkg-deb", "--fsys-tarfile", path], stdout=subprocess.PIPE)
    assert process.stdout is not None
    try:
        with tarfile.open(fileobj=process.stdout, mode="r|") as archive:
            for item in archive:
                entry = PurePosixPath(item.name)
                if entry.is_absolute() or ".." in entry.parts:
                    raise ValueError(f"Niedozwolona ścieżka w {path.name}: {item.name}")
                if not entry.parts or item.isdir() and entry.parts in (("var",), ("var", "jb")):
                    continue
                is_rootless = entry.parts[:2] == ("var", "jb")
                if is_rootless != (channel == "rootless"):
                    raise ValueError(f"Pakiet {path.name} nie pasuje do kanału {channel}: {item.name}")
        process.stdout.read()
    finally:
        process.stdout.close()
        if process.wait():
            raise ValueError(f"Nie można sprawdzić zawartości {path.name}.")


def checksums(path, types):
    hashes = {algorithm: hashlib.new(algorithm) for algorithm in types}
    with path.open("rb") as stream:
        while chunk := stream.read(1024 * 1024):
            for value in hashes.values():
                value.update(chunk)
    return {key: value.hexdigest() for key, value in hashes.items()}


def release_time(release):
    stamp = release.get("published_at") or release.get("created_at")
    return int(datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()) if stamp else 0


class GitHub:
    def __init__(self):
        self.cache = {}
        self.token = os.environ.get("GH_TOKEN")

    def get(self, endpoint):
        request = Request(
            "https://api.github.com/" + endpoint,
            headers={
                "User-Agent": "private-project-cydia-builder",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": "2022-11-28",
            },
        )
        if self.token:
            request.add_header("Authorization", f"Bearer {self.token}")
        with urlopen(request, timeout=40) as response:
            return json.load(response)

    def releases(self, project):
        repo = project["repo"]
        key = (repo, tuple(project.get("tags", [])), project.get("allow_prerelease", False))
        if key in self.cache:
            return self.cache[key]
        try:
            if key[1]:
                result = [self.get(f"repos/{repo}/releases/tags/{quote(tag, safe='')}") for tag in key[1]]
            else:
                available = self.get(f"repos/{repo}/releases?per_page=50")
                result = [release for release in available if not release.get("draft")
                          and (key[2] or not release.get("prerelease"))]
        except HTTPError as exc:
            if exc.code == 404:
                raise ValueError(f"{repo}: brak wskazanego publicznego wydania GitHub.") from exc
            raise
        if not result or any(r.get("draft") or r.get("prerelease") and not key[2] for r in result):
            raise ValueError(f"{repo}: brak zatwierdzonego wydania.")
        if not key[1]:
            result.sort(key=lambda release: release.get("published_at") or "", reverse=True)
        self.cache[key] = result
        return result

    @staticmethod
    def download(repo, asset, target):
        source = asset["browser_download_url"]
        parts = urlsplit(source)
        if parts.scheme != "https" or parts.netloc != "github.com" or not parts.path.lower().startswith(f"/{repo.lower()}/releases/download/"):
            raise ValueError(f"Niedozwolony adres pliku wydania: {source}")
        with urlopen(Request(source, headers={"User-Agent": "private-project-cydia-builder"}), timeout=80) as response:
            final = urlsplit(response.geturl())
            if final.scheme != "https" or final.netloc not in {"github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"}:
                raise ValueError("Przekierowanie pliku wydania poza GitHub.")
            with target.open("wb") as stream:
                size = 0
                while chunk := response.read(1024 * 1024):
                    size += len(chunk)
                    if size > asset["size"]:
                        raise ValueError(f"Pobrano nadmiarowe dane dla {asset['name']}.")
                    stream.write(chunk)
        if size != asset["size"]:
            raise ValueError(f"Rozmiar niezgodny z wydaniem dla {asset['name']}.")


def prepare_package(rule, source, repo, path, output, base_url):
    channel = rule["channel"]
    fields = parse_control(subprocess.check_output(["dpkg-deb", "--field", path], text=True))
    for required in ("Package", "Architecture", "Version", "Description", "Maintainer"):
        if not fields.get(required):
            raise ValueError(f"{path.name}: brakuje {required}.")
    if not PACKAGE_RE.fullmatch(fields["Package"]):
        raise ValueError(f"Niedozwolony identyfikator pakietu {fields['Package']}.")
    subprocess.run(["dpkg", "--validate-version", fields["Version"]], check=True)
    if fields["Architecture"] != CHANNELS[channel]:
        raise ValueError(f"{path.name}: zadeklarowana architektura nie pasuje do kanału {channel}.")
    payload_layout(path, channel)
    sums = checksums(path, ("md5", "sha1", "sha256", "sha512"))
    declared = source.get("digest")
    if declared and declared != f"sha256:{sums['sha256']}":
        raise ValueError(f"{path.name}: niezgodna suma z GitHub Releases.")
    if "sha256" in rule and rule["sha256"] != sums["sha256"]:
        raise ValueError(f"{path.name}: niezgodna suma z catalog.json.")

    # Use a content-addressed basename so a released file can never collide with another package.
    filename = f"debs/{fields['Package']}-{sums['sha256'][:16]}.deb"
    dest = output / channel / filename
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(path, dest)
    fields["Filename"] = f"./{filename}"
    fields["Size"] = str(path.stat().st_size)
    for apt_key, alg in [("MD5sum", "md5"), ("SHA1", "sha1"), ("SHA256", "sha256"), ("SHA512", "sha512")]:
        fields[apt_key] = sums[alg]
    fields["X-Min-iOS"] = rule["min_ios"]
    if rule.get("max_ios"):
        fields["X-Max-iOS"] = rule["max_ios"]
    fields["X-Orbita-CPU"] = rule.get("cpu", "arm64" if channel == "rootless" else "unknown")
    fields["X-Orbita-Channel"] = channel
    if rule.get("icon"):
        icon = PurePosixPath(rule["icon"])
        if icon.is_absolute() or ".." in icon.parts or not icon.parts or icon.parts[0] != "assets":
            raise ValueError("Ikona musi znajdować się w katalogu assets.")
        target = output / icon
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(icon, target)
        fields["Icon"] = f"{base_url}/{quote(str(icon), safe='/')}"
    fields["Homepage"] = f"https://github.com/{repo}/releases"
    address = f"{base_url}/{channel}/depictions/{quote(fields['Package'])}"
    fields["Depiction"] = address + ".html"
    fields["SileoDepiction"] = address + ".json"
    return fields


def changes_of(text):
    # Keep what changed in the application and leave out the list of files and addresses.
    parts = [part.strip() for part in re.split(r"\n\s*\n", text or "") if part.strip()]
    wanted = [part for part in parts if part.startswith(("Nowości", "Co się zmieniło", "Zmiany"))]
    return "\n\n".join(wanted or parts[:1])


def write_depiction(output, channel, fields, description, history, base_url):
    """Pages that Cydia and Zebra (HTML) and Sileo (JSON) show with a package: description and changelog."""
    name = fields.get("Name") or fields["Package"]
    description = description or fields["Description"].replace("\n ", "\n")
    system = f'iOS od {fields["X-Min-iOS"]}' + (f' do {fields["X-Max-iOS"]}' if "X-Max-iOS" in fields else "")
    folder = output / channel / "depictions"
    folder.mkdir(parents=True, exist_ok=True)
    changes = "".join(f"<h3>{escape(title)}</h3><p>{escape(text)}</p>" for title, text in history)
    (folder / f'{fields["Package"]}.html').write_text(f"""<!doctype html>
<html lang="pl"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{escape(name)}</title><style>
:root{{color-scheme:light dark}}body{{font:16px/1.5 -apple-system,Helvetica,sans-serif;margin:0;padding:16px}}
h1{{font-size:22px}}h2{{font-size:18px;margin-top:24px}}h3{{font-size:16px;margin-bottom:4px}}p{{white-space:pre-line;margin-top:4px}}
</style></head><body><h1>{escape(name)}</h1><p>{escape(description)}</p><p>{escape(system)}</p>
{"<h2>Co się zmieniło</h2>" + changes if changes else ""}</body></html>""", encoding="utf-8")
    def markdown(text):
        return {"class": "DepictionMarkdownView", "markdown": text.replace("\n", "  \n")}
    news = []
    for title, text in history:
        news += [{"class": "DepictionSubheaderView", "title": title, "useBoldText": True}, markdown(text)]
    tabs = [{"class": "DepictionStackView", "tabname": "Opis", "views": [markdown(description), {"class": "DepictionSeparatorView"},
             {"class": "DepictionTableTextView", "title": "Wersja", "text": fields["Version"]}, {"class": "DepictionTableTextView", "title": "System", "text": system}]}]
    if news:
        tabs.append({"class": "DepictionStackView", "tabname": "Zmiany", "views": news})
    (folder / f'{fields["Package"]}.json').write_text(json.dumps(
        {"minVersion": "0.1", "class": "DepictionTabView", "tintColor": "#1454A7", "tabs": tabs}, ensure_ascii=False, indent=2), encoding="utf-8")


def write_apt(output, channel, rows, timestamp):
    directory = output / channel
    directory.mkdir(parents=True, exist_ok=True)
    indexes = sorted(rows, key=lambda x: (x["Package"], x["Version"], x["Architecture"]))
    raw = "".join("".join(f"{key}: {value}\n" for key, value in row.items()) + "\n" for row in indexes).encode()
    (directory / "Packages").write_bytes(raw)
    (directory / "Packages.gz").write_bytes(gzip.compress(raw, 9, mtime=0))
    (directory / "Packages.bz2").write_bytes(bz2.compress(raw, 9))
    date = format_datetime(datetime.fromtimestamp(timestamp, timezone.utc), usegmt=True)
    fields = {
        "Origin": "Orbita", "Label": f"Orbita Cydia ({channel})",
        "Suite": "stable", "Codename": "stable", "Version": "1.0", "Date": date,
        "Architectures": CHANNELS[channel], "Components": "main",
        "Description": f"Pakiety Orbita dla środowiska {channel}.",
    }
    text = "".join(f"{key}: {value}\n" for key, value in fields.items())
    sums = {name: checksums(directory / name, ("md5", "sha1", "sha256", "sha512")) for name in INDEXES}
    for field, algo in [("MD5Sum", "md5"), ("SHA1", "sha1"), ("SHA256", "sha256"), ("SHA512", "sha512")]:
        text += field + ":\n" + "".join(f" {sums[name][algo]} {(directory / name).stat().st_size:16d} {name}\n" for name in INDEXES)
    (directory / "Release").write_text(text, encoding="utf-8")
    (directory / "CydiaIcon.png").write_bytes(Path("assets/CydiaIcon.png").read_bytes())


def site(output, base_url, rows):
    title = "Orbita · repozytorium DEB"
    channels = {
        "rootful": "Cydia lub klient APT na urządzeniu rootful",
        "rootless": "Sileo lub Zebra w środowisku rootless",
    }
    sections = []
    for channel, description in channels.items():
        url = f"{base_url}/{channel}/"
        entries = []
        for fields in rows[channel]:
            model = f'{fields["Version"]} · {fields["X-Orbita-CPU"]} · iOS od {fields["X-Min-iOS"]}'
            if "X-Max-iOS" in fields:
                model += " do " + fields["X-Max-iOS"]
            name = escape(fields.get("Name") or fields["Package"])
            desc = escape(fields["Description"].splitlines()[0])
            download = escape(url + fields["Filename"].removeprefix("./"))
            entries.append(f'<li><a href="{download}">{name}</a><span>{escape(model)}</span><p>{desc}</p></li>')
        content = "".join(entries) if entries else "<li>Brak opublikowanych pakietów.</li>"
        section = f'<section><h2>{channel}</h2><p>{description}</p><a class="source" href="{escape(url)}">{escape(url)}</a><ul>{content}</ul></section>'
        sections.append(section)
        (output / channel / "index.html").write_text(html_page(title, section), encoding="utf-8")
    (output / "index.html").write_text(html_page(title, "".join(sections)), encoding="utf-8")


def html_page(title, sections):
    return f"""<!doctype html>
<html lang="pl"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>{title}</title><style>
:root{{color-scheme:light dark}}body{{font:16px/1.6 system-ui,sans-serif;max-width:760px;margin:auto;padding:3rem 1rem}}
section{{margin:2rem 0;padding:1.5rem;border:1px solid #87909a;border-radius:12px}}
h1,h2,p{{margin:.4em 0}}ul{{list-style:none;padding:0}}li{{margin:1rem 0}}li span{{display:block;font-size:.9em}}
.source{{overflow-wrap:anywhere;font-family:monospace;font-size:1.03em}}
</style></head><body><main><h1>{title}</h1>
<p>Skopiuj adres kanału odpowiedniego dla swojego środowiska do listy źródeł menedżera pakietów.</p>
{sections}</main></body></html>"""


IPA_RE = re.compile(r"(?P<stem>[A-Za-z0-9_-]+)-(?P<version>\d+(?:[.]\d+){1,2})(?:-[A-Za-z0-9_-]+)?[.]ipa")
BUNDLE_RE = re.compile(r"[A-Za-z0-9-]+(?:[.][A-Za-z0-9-]+)+")


def copy_asset_file(path, output, base_url):
    icon = PurePosixPath(path)
    if icon.is_absolute() or ".." in icon.parts or not icon.parts or icon.parts[0] != "assets":
        raise ValueError("Ikona musi leżeć w katalogu assets/.")
    target = output / icon
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(icon, target)
    return f"{base_url}/{quote(str(icon), safe='/')}"


def write_altstore(config, github, output, base_url, local_roots):
    """Źródło AltStore (czytają je też KSign, Feather, SideStore i ESign): altstore.json."""
    spec = config.get("altstore")
    if not spec:
        return 0
    apps, news = [], []
    for app in spec.get("apps", []):
        repo = app.get("repo", "")
        if not REPO_RE.fullmatch(repo):
            raise ValueError("Aplikacja AltStore musi wskazywać repozytorium GitHub właściciel/nazwa.")
        if not BUNDLE_RE.fullmatch(app.get("bundleIdentifier", "")):
            raise ValueError(f"{repo}: niepoprawny bundleIdentifier.")
        if repo in local_roots:
            releases = [{"published_at": None, "assets": [
                {"name": p.name, "size": p.stat().st_size, "browser_download_url": f"https://github.com/{repo}/releases/download/local/{p.name}"}
                for p in sorted(local_roots[repo].glob("*.ipa"))]}]
        else:
            releases = github.releases({"repo": repo, "allow_prerelease": True})
        versions = []
        for release in releases:
            for asset in release["assets"]:
                m = IPA_RE.fullmatch(asset["name"])
                if not m or not fnmatchcase(asset["name"], app["asset"]):
                    continue
                url = asset["browser_download_url"]
                parts = urlsplit(url)
                if parts.scheme != "https" or parts.netloc != "github.com" or not parts.path.lower().startswith(f"/{repo.lower()}/releases/download/"):
                    raise ValueError(f"Niedozwolony adres pliku wydania: {url}")
                stamp = release.get("published_at")
                date = stamp[:10] if stamp else datetime.now(timezone.utc).strftime("%Y-%m-%d")
                entry_version = {
                    "version": m["version"],
                    "buildVersion": m["version"].replace(".", ""),
                    "date": date,
                    "localizedDescription": release.get("body") or f"Wersja {m['version']}",
                    "downloadURL": url,
                    "size": asset["size"],
                    "minOSVersion": app.get("minOSVersion", "14.0"),
                }
                # AltStore porównuje buildVersion z CFBundleVersion; pomiń, gdy projekt numeruje kompilacje osobno.
                if not app.get("build_version", True):
                    del entry_version["buildVersion"]
                versions.append(entry_version)
        versions.sort(key=lambda v: [int(x) for x in v["version"].split(".")], reverse=True)
        versions = versions[: app.get("keep_releases", 3)]
        if not versions:
            # Nie psuj źródła Cydii, gdy aplikacja nie ma jeszcze wydania z plikiem IPA.
            print(f"Uwaga: {repo}: brak pliku zgodnego z {app['asset']} – pomijam w altstore.json.")
            continue
        entry = {
            "name": app["name"],
            "bundleIdentifier": app["bundleIdentifier"],
            "developerName": app.get("developerName", ""),
            "subtitle": app.get("subtitle", ""),
            "localizedDescription": app.get("localizedDescription", ""),
            "tintColor": app.get("tintColor", "3B82F6"),
            "category": app.get("category", "utilities"),
            "versions": versions,
            # starsze klienty (AltStore 1.x, ESign) czytają te pola:
            "version": versions[0]["version"],
            "versionDate": versions[0]["date"],
            "versionDescription": versions[0]["localizedDescription"],
            "downloadURL": versions[0]["downloadURL"],
            "size": versions[0]["size"],
            "appPermissions": {"entitlements": [], "privacy": {}},
            "screenshots": [],
        }
        if app.get("icon"):
            entry["iconURL"] = copy_asset_file(app["icon"], output, base_url)
        apps.append(entry)
        news.append({"title": f'{app["name"]} {versions[0]["version"]}', "identifier": f'{app["bundleIdentifier"]}-{versions[0]["version"]}',
                     "caption": changes_of(versions[0]["localizedDescription"])[:400], "date": versions[0]["date"], "tintColor": entry["tintColor"],
                     "notify": False, "url": f"https://github.com/{repo}/releases", "appID": app["bundleIdentifier"]})
    source = {
        "name": spec.get("name", "Źródło aplikacji"),
        "identifier": spec.get("identifier", "pl.juliankaluga.source"),
        "subtitle": spec.get("subtitle", ""),
        "description": spec.get("description", ""),
        "website": spec.get("website", base_url + "/"),
        "tintColor": spec.get("tintColor", "3B82F6"),
        "apps": apps,
        "news": sorted(news, key=lambda item: item["date"], reverse=True),
    }
    if spec.get("icon"):
        source["iconURL"] = copy_asset_file(spec["icon"], output, base_url)
    (output / "altstore.json").write_text(json.dumps(source, ensure_ascii=False, indent=2), encoding="utf-8")
    return len(apps)


def populate(config, base_url, output, local_roots):
    rows = {channel: [] for channel in CHANNELS}
    picked = {}
    described = set()
    github = GitHub()
    timestamp = 0
    with tempfile.TemporaryDirectory() as temp_dir:
        for project in config["repositories"]:
            repo = project.get("repo", "")
            if not REPO_RE.fullmatch(repo):
                raise ValueError("Każdy projekt musi wskazywać repozytorium GitHub właściciel/nazwa.")
            if repo in local_roots:
                local = local_roots[repo]
                assets = [{"name": p.name, "local": p} for p in sorted(local.glob("*.deb"))]
                releases = [{"assets": assets}]
            else:
                releases = github.releases(project)
            for rule in project["packages"]:
                validate_entry(rule)
                found = False
                history = [(release.get("name") or release["tag_name"], changes_of(release["body"])) for release in releases if release.get("body")][:6]
                retained = rule.get("keep_releases", 3)
                if not isinstance(retained, int) or not 1 <= retained <= 50:
                    raise ValueError("Pole keep_releases musi być liczbą z zakresu 1–50.")
                for release in releases:
                    matching = [asset for asset in release["assets"]
                                if fnmatchcase(asset["name"], rule["asset"])]
                    if not matching:
                        continue
                    if not retained and not project.get("tags"):
                        break
                    retained -= 1
                    for asset in matching:
                        found = True
                        name = asset["name"]
                        asset_path_is_safe(name)
                        target = Path(temp_dir) / name
                        if asset.get("local"):
                            shutil.copyfile(asset["local"], target)
                        else:
                            github.download(repo, asset, target)
                        record = prepare_package(rule, asset, repo, target, output, base_url)
                        channel = rule["channel"]
                        identity = (channel, record["Package"], record["Architecture"], record["Version"])
                        if identity in picked and picked[identity] != record["SHA256"]:
                            raise ValueError(f"Ten sam pakiet i wersja mają różne sumy kontrolne: {identity}")
                        if identity not in picked:
                            picked[identity] = record["SHA256"]
                            rows[channel].append(record)
                        # Releases come newest first, so the first package of a name describes it.
                        if (channel, record["Package"]) not in described:
                            described.add((channel, record["Package"]))
                            write_depiction(output, channel, record, rule.get("description"), history, base_url)
                        timestamp = max(timestamp, release_time(release))
                if not found:
                    raise ValueError(f"{repo}: w wydaniu brakuje zasobu zgodnego z {rule['asset']}.")
    timestamp = int(os.environ.get("SOURCE_DATE_EPOCH", timestamp))
    for channel in CHANNELS:
        write_apt(output, channel, rows[channel], timestamp)
    (output / ".nojekyll").touch()
    site(output, base_url, rows)
    ipa_count = write_altstore(config, github, output, base_url, local_roots)
    if ipa_count:
        index = output / "index.html"
        section = (f'<section><h2>Aplikacje (AltStore, KSign, Feather, SideStore)</h2><p>Dodaj to źródło w aplikacji:</p>'
                   f'<a class="source" href="{escape(base_url)}/altstore.json">{escape(base_url)}/altstore.json</a></section>')
        index.write_text(index.read_text(encoding="utf-8").replace("</main>", section + "</main>", 1), encoding="utf-8")
    print(", ".join(f"{channel}: {len(rows[channel])}" for channel in CHANNELS) + f", altstore: {ipa_count}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--catalog", type=Path, default=Path("catalog.json"))
    parser.add_argument("--out", type=Path, default=Path("_site"))
    parser.add_argument("--base-url", required=True)
    parser.add_argument("--local", action="append", default=[], metavar="OWNER/REPO=DIR",
                        help="Odczytaj pakiety z lokalnego katalogu do testów offline.")
    args = parser.parse_args()
    base_url = args.base_url.rstrip("/")
    parts = urlsplit(base_url)
    if parts.scheme != "https" or not parts.netloc or parts.username or parts.query or parts.fragment:
        parser.error("--base-url musi być adresem HTTPS strony bez parametrów.")
    local_roots = {name: Path(directory) for name, directory in (entry.split("=", 1) for entry in args.local)}
    args.out.parent.mkdir(parents=True, exist_ok=True)
    # Construct and validate the full site before replacing the output.
    with tempfile.TemporaryDirectory(dir=args.out.parent) as temp_dir:
        output = Path(temp_dir) / "site"
        output.mkdir()
        populate(json.loads(args.catalog.read_text()), base_url, output, local_roots)
        if args.out.exists():
            shutil.rmtree(args.out)
        output.rename(args.out)


if __name__ == "__main__":
    main()
