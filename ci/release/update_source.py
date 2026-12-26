#!/usr/bin/env python3
"""Writes the AltStore-format source (FlareStore, ESign, Feather, SideStore) for NexCore.
Same layout as NexPlay's: the newest 15 versions, newest first.

usage: update_source.py <source.json> <version> <build> <tag> <ipa name> <ipa size> <date ISO>
"""
import json
import os
import sys

from release_notes import newest_entry

REPO = "Diam0ndNEX/NexAIHub"
RAW = "https://raw.githubusercontent.com/%s/source" % REPO


def short(text, limit=600):
    return text if len(text) <= limit else text[:limit - 1].rsplit(" ", 1)[0] + "…"


def main():
    path, version, build, tag, ipa, size, date = sys.argv[1:8]
    try:
        with open(path, encoding="utf-8") as f:
            old = json.load(f)["apps"][0]["versions"]
    except (OSError, ValueError, KeyError, IndexError):
        old = []
    entry = {
        "version": version,
        "buildVersion": build,
        "date": date,
        "localizedDescription": short(newest_entry()[1]) or "NexCore %s (%s)" % (version, build),
        "downloadURL": "https://github.com/%s/releases/download/%s/%s" % (REPO, tag, ipa),
        "size": int(size),
        "minOSVersion": "18.0",
    }
    versions = [entry] + [v for v in old if v.get("buildVersion") != build]
    # A late re-run of an older build must not become the "newest" one.
    versions.sort(key=lambda v: int(v["buildVersion"]), reverse=True)
    versions = versions[:15]
    top = versions[0]
    app = {
        "name": "NexCore",
        "bundleIdentifier": "com.diam0ndnex.nexaihub",
        "developerName": "Diam0ndNEX",
        "subtitle": "Remote control for the laptop's AI setup",
        "localizedDescription": "Services, stats, commands and chat for the AI setup on your "
                                "laptop, from iPhone and iPad.",
        "iconURL": RAW + "/icon.png",
        "tintColor": "#3B82F6",
        "category": "utilities",
        # Old AltStore readers look at these top-level fields.
        "version": top["version"],
        "versionDate": top["date"],
        "versionDescription": top["localizedDescription"],
        "downloadURL": top["downloadURL"],
        "size": top["size"],
        "versions": versions,
        "appPermissions": {"entitlements": [], "privacy": {}},
    }
    source = {
        "name": "NexCore",
        "identifier": "com.diam0ndnex.nexcore.source",
        "subtitle": "Builds of NexCore",
        # The raw branch file: a github.com link makes FlareStore show its own
        # "GitHub releases" view instead (learned with NexPlay).
        "sourceURL": RAW + "/source.json",
        "iconURL": RAW + "/icon.png",
        "website": "https://github.com/" + REPO,
        "tintColor": "#3B82F6",
        "apps": [app],
        "news": [],
    }
    with open(path, "w", encoding="utf-8") as f:
        json.dump(source, f, indent=2, ensure_ascii=False)
        f.write("\n")
    print("source: NexCore %s (%s)" % (version, build))


if __name__ == "__main__":
    main()
