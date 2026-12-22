#!/usr/bin/env python3
"""Check the live banner used by the README. No credentials or writes."""
import argparse
import json
import os
from pathlib import Path
import re
import time
from urllib.error import URLError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen
from xml.etree import ElementTree as ET

STABLE = re.compile(r"v(?:0|[1-9]\d{0,3})\.(?:0|[1-9]\d{0,3})\.(?:0|[1-9]\d{0,3})")
LATEST = "https://api.github.com/repos/t0nyz0/Backlit/releases/latest"
HOST = "t0nyz.com"
PATH = "/counter/backlit/hero.svg"
MAX_SVG = 9 * 1024 * 1024
SVG = "{http://www.w3.org/2000/svg}"


def readme_banner():
    readme = (Path(__file__).resolve().parents[1] / "README.md").read_text(encoding="utf-8")
    urls = re.findall(r'<img\s+src="([^"]+)"', readme)
    matches = []
    for url in urls:
        parts = urlsplit(url)
        if parts.scheme == "https" and parts.netloc == HOST and parts.path == PATH:
            if not parts.fragment and re.fullmatch(r"v=\d+", parts.query):
                matches.append(url)
    if len(matches) != 1:
        raise ValueError("README must embed exactly one trusted Backlit banner.")
    return matches[0]


def fetch(url, media_type, limit):
    request = Request(url, headers={"Accept": media_type, "User-Agent": "Backlit-release-banner-check"})
    with urlopen(request, timeout=20) as response:
        if response.geturl() != url or response.headers.get_content_type() != media_type:
            raise ValueError("Unexpected public endpoint response.")
        body = response.read(limit + 1)
    if len(body) > limit:
        raise ValueError("Public endpoint response exceeds the size limit.")
    return body


def stable_tag():
    release = json.loads(fetch(LATEST, "application/json", 1_000_000))
    tag = release.get("tag_name")
    if release.get("prerelease") is not False or release.get("draft") is not False or not isinstance(tag, str) or not STABLE.fullmatch(tag):
        raise ValueError("GitHub does not report a supported stable release.")
    return tag


def observed_version(body):
    if b"<!DOCTYPE" in body.upper() or b"<!ENTITY" in body.upper():
        raise ValueError("Unexpected SVG declarations.")
    root = ET.fromstring(body)
    if root.tag != SVG + "svg":
        raise ValueError("Public banner is not an SVG.")
    labels = [item.text for item in root.iter(SVG + "text")]
    expected = ["source", "tests", "local build", "macOS", "Swift", "license"]
    if any(labels.count(label) != 1 for label in expected):
        raise ValueError("The banner is missing one of the six original pills.")
    index = labels.index("source") + 1
    if labels[index-1::2] != expected:
        raise ValueError("The original pill order has changed.")
    actual = labels[index] if index < len(labels) else None
    if not isinstance(actual, str) or not STABLE.fullmatch("v" + actual):
        raise ValueError("The stable release badge is unavailable.")
    return actual


def verify(expected, wait_seconds, interval=90):
    url = readme_banner()
    deadline = time.monotonic() + wait_seconds
    attempt = 0
    while True:
        attempt += 1
        try:
            expected = expected or stable_tag()
            actual = observed_version(fetch(url, "image/svg+xml", MAX_SVG))
            if actual != expected[1:]:
                # If a second stable release shipped while this job was waiting,
                # verify the newer release against GitHub instead of failing a
                # superseded job that no longer checks the current banner.
                current = stable_tag()
                if (actual != current[1:] or
                        tuple(map(int, current[1:].split("."))) <= tuple(map(int, expected[1:].split(".")))):
                    raise ValueError(f"Expected {expected}, but the banner shows v{actual}.")
                print(f"{expected} was superseded by {current}; the public banner shows v{actual}.")
            else:
                print(f"Verified public README banner: {expected}.")
            return
        except (ValueError, URLError, TimeoutError, ET.ParseError) as error:
            reason = str(error)
            if len(reason) > 300:
                reason = type(error).__name__
            print(f"Attempt {attempt}: {reason}", flush=True)
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise SystemExit("Public release banner did not match before the cache deadline.")
        time.sleep(min(interval, remaining))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--wait-seconds", type=int, default=4200)
    args = cli.parse_args()
    expected = os.environ.get("RELEASE_TAG") or None
    if expected and not STABLE.fullmatch(expected):
        cli.error("RELEASE_TAG must be a stable vMAJOR.MINOR.PATCH tag.")
    if not 0 <= args.wait_seconds <= 4200:
        cli.error("--wait-seconds must be between 0 and 4200.")
    verify(expected, args.wait_seconds)
