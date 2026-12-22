"""Render two literal reads for one Claude operator launch. Never open the token."""
import configparser
import hashlib
import os
from pathlib import Path
import stat
import sys
import time

HOME = Path("/Users/mattdean")


def owned(path, directory=False):
    info = path.lstat()
    expected = stat.S_ISDIR if directory else stat.S_ISREG
    if (not expected(info.st_mode) or info.st_uid != os.getuid()
            or info.st_mode & 0o022 or path.resolve(strict=True) != path
            or (not directory and info.st_nlink != 1)):
        raise ValueError
    return info


def render():
    if Path.cwd() != HOME / "dev/me-current" or Path.home() != HOME:
        raise ValueError
    marker = HOME / ".mesh-lab-sso-once"
    info = owned(marker, directory=True)
    if stat.S_IMODE(info.st_mode) != 0o700 or not 0 <= time.time() - info.st_birthtime <= 120:
        raise ValueError
    marker.rmdir()  # Atomic claim, and only an empty marker can be consumed.

    aws = HOME / ".aws"
    for directory in (aws, aws / "sso", aws / "sso/cache"):
        owned(directory, directory=True)
    config = aws / "config"
    owned(config)
    parser = configparser.RawConfigParser()
    with open(config, encoding="utf-8", opener=lambda p, f: os.open(p, f | os.O_NOFOLLOW)) as source:
        parser.read_file(source)
    profile = parser["profile mesh-lab-sso"]
    # Match AWS CLI botocore SSOTokenLoader._generate_cache_key.
    session = profile.get("sso_session")
    if session is not None and not parser.has_section("sso-session " + session):
        raise ValueError
    key = session if session is not None else profile["sso_start_url"]
    if not key:
        raise ValueError
    cache = aws / "sso/cache" / (hashlib.sha1(key.encode()).hexdigest() + ".json")
    owned(cache)
    print(f'(allow file-read* (literal "{config}") (literal "{cache}"))')


if __name__ == "__main__":
    try:
        render()
    except (OSError, ValueError, KeyError, configparser.Error):
        sys.exit("safe: invalid or expired lab SSO opt-in, config or cache path")
