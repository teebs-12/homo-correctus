#!/usr/bin/env python3
"""Write index.xml, the ReaPack repository index, from the header of HomoCorrectus.lua.

Run it after committing and pushing the release (the index points at the files of that commit):
    python3 -I tools/make_index.py
then commit and push index.xml. Users add https://github.com/teebs-12/homo-correctus/raw/main/index.xml in
ReaPack > Import repositories. Versions already in index.xml are kept; the header's @version is added or replaced.

ReaPack installs the script to Scripts/<INDEX_NAME>/<CATEGORY>/ and [effect] files to Effects/<INDEX_NAME>/<CATEGORY>/.
"""
import datetime
import glob
import hashlib
import os
import re
import subprocess
import sys
import urllib.parse
import xml.etree.ElementTree as ET

REPO_URL = "https://github.com/teebs-12/homo-correctus"
INDEX_NAME = "teebs-12 Homo Correctus"
CATEGORY = "Audio"
MAIN = "HomoCorrectus.lua"

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def git(*args, binary=False):
    out = subprocess.run(["git", "-C", root, *args], check=True, capture_output=True).stdout
    return out if binary else out.decode().strip()


def read_header(path):
    """@tags of the leading comment block: {tag: [lines]}."""
    tags, cur = {}, None
    with open(path, encoding="utf-8") as f:
        for line in f:
            if not line.startswith("--"):
                break
            m = re.match(r"^-- @(\w+)\s*(.*)$", line.rstrip("\n"))
            if m:
                cur = m.group(1)
                tags[cur] = [m.group(2)] if m.group(2) else []
            elif cur and line.startswith("--   "):
                tags[cur].append(line[5:].rstrip("\n"))
    return tags


def rtf(text):
    out = []
    for ch in text:
        if ch in "\\{}":
            out.append("\\" + ch)
        elif ch == "\n":
            out.append("\\par\n")
        elif ord(ch) > 127:
            out.append("\\u%d?" % (ord(ch) if ord(ch) < 32768 else ord(ch) - 65536))
        else:
            out.append(ch)
    return "{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0 \\fswiss Helvetica;}}\\f0\\fs20\n" + "".join(out) + "\n}"


def main():
    tags = read_header(os.path.join(root, MAIN))
    version = tags["version"][0]
    desc = tags["description"][0]
    author = tags.get("author", [""])[0]
    about = " ".join(tags.get("about", [])).replace("  ", " ")
    changelog = ""
    for line in tags.get("changelog", []):  # wrapped lines join; lines starting with "-" or "*" start a new one
        sep = "\n" if changelog and line.lstrip()[:1] in "-*" else " "
        changelog = (changelog + sep + line.strip()) if changelog else line.strip()

    commit = git("rev-parse", "HEAD")
    if git("status", "--porcelain"):
        sys.exit("Commit (and push) everything first: the index points at the files of the current commit.")
    if git("branch", "-r", "--contains", commit) == "":
        sys.exit("Push the current commit first: ReaPack downloads the files from GitHub.")

    # (repo path, install path, type override, main)
    files = [(MAIN, MAIN, None, "main")]
    for line in tags.get("provides", []):
        m = re.match(r"^\s*(?:\[(\w+)\]\s*)?(.+?)\s*$", line)
        opt, pattern = m.group(1), m.group(2)
        matches = sorted(glob.glob(os.path.join(root, pattern)))
        if not matches:
            sys.exit("@provides matches no file: " + pattern)
        for p in matches:
            rel = os.path.relpath(p, root).replace(os.sep, "/")
            if opt == "effect":
                files.append((rel, os.path.basename(rel), "effect", None))
            else:
                files.append((rel, rel, None, "main" if opt == "main" else None))

    tracked = set(git("ls-files").splitlines())
    ver = ET.Element("version", name=version, author=author,
                     time=datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
    for rel, target, typ, sect in files:
        if rel not in tracked:
            sys.exit("Not committed: " + rel)
        data = git("show", commit + ":" + rel, binary=True)
        src = ET.SubElement(ver, "source", file=target, hash="1220" + hashlib.sha256(data).hexdigest())
        if typ:
            src.set("type", typ)
        if sect:
            src.set("main", sect)
        src.text = REPO_URL + "/raw/" + commit + "/" + urllib.parse.quote(rel)
    if changelog:
        ET.SubElement(ver, "changelog").text = changelog

    path = os.path.join(root, "index.xml")
    if os.path.exists(path):
        index = ET.parse(path).getroot()
    else:
        index = ET.Element("index", version="1", name=INDEX_NAME)
    index.set("commit", commit)
    cat = index.find("category[@name='%s']" % CATEGORY)
    if cat is None:
        cat = ET.SubElement(index, "category", name=CATEGORY)
    pkg = cat.find("reapack[@name='%s']" % MAIN)
    if pkg is None:
        pkg = ET.SubElement(cat, "reapack", name=MAIN, type="script")
    pkg.set("desc", desc)
    meta = pkg.find("metadata")
    if meta is not None:
        pkg.remove(meta)
    meta = ET.Element("metadata")
    ET.SubElement(meta, "description").text = rtf(about)
    ET.SubElement(meta, "link", rel="website").text = REPO_URL
    pkg.insert(0, meta)
    for old in pkg.findall("version"):
        if old.get("name") == version:
            pkg.remove(old)
    pkg.append(ver)
    imeta = index.find("metadata")
    if imeta is None:
        imeta = ET.SubElement(index, "metadata")
        ET.SubElement(imeta, "link", rel="website").text = REPO_URL

    ET.indent(index, space="  ")
    ET.ElementTree(index).write(path, encoding="utf-8", xml_declaration=True)
    print("index.xml: %s %s, %d files, commit %s" % (MAIN, version, len(files), commit[:7]))


if __name__ == "__main__":
    main()
