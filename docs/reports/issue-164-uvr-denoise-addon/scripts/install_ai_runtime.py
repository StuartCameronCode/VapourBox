"""Install the ai-runtime add-on's wheels for one platform into
<dest>/site-packages, the way the app's ManifestAddonInstaller does: each
file from the manifest's URL, checked by size and SHA-256, unpacked (a wheel
is a zip). Standard library only, so the deps bundle's Python can run it.

  install_ai_runtime.py <app/assets/addons/ai-runtime.json> <platform id> <dest>
"""
import hashlib
import json
import os
import sys
import urllib.request
import zipfile


def main():
    manifest, platform, dest = sys.argv[1:4]
    m = json.load(open(manifest))
    site = os.path.join(dest, "site-packages")
    os.makedirs(site, exist_ok=True)
    for f in m["files"]:
        if platform not in f["platforms"]:
            continue
        path = os.path.join(dest, f["name"])
        print("fetching", f["name"], flush=True)
        urllib.request.urlretrieve(f["url"], path)
        data = open(path, "rb").read()
        if len(data) != f["size"] or hashlib.sha256(data).hexdigest() != f["sha256"]:
            sys.exit(f"{f['name']}: size or SHA-256 differs from the manifest")
        with zipfile.ZipFile(path) as z:
            z.extractall(site)
        os.remove(path)
    print("ai-runtime", m["version"], "in", site)


if __name__ == "__main__":
    main()
