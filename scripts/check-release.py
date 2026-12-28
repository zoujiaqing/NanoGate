"""Check build inputs in an assembled NewGate workspace without requiring Docker."""
import hashlib
import re
from pathlib import Path

root = Path(__file__).resolve().parents[1]
lock = dict(line.split() for line in (root / "deploy/dependencies.lock").read_text().splitlines())
geo = root.parent / "Neton/geolite4k"
for required in ("build.gradle.kts", "settings.gradle.kts", "src/commonMain", "src/nativeTest/resources/GeoLite2-City-Test.mmdb"):
    if not (geo / required).exists():
        raise SystemExit(f"GeoLite4K composite build missing {required}")
for product in ("backend", "frontend", "client"):
    repo = root / ("netonapi-" + product)
    workflow = next((repo / ".github/workflows").glob("*-ci.yml")).read_text()
    sources = set()
    for line in (repo / "Dockerfile").read_text().replace("\\\n", " ").splitlines():
        if not line.startswith("COPY ") or line.startswith("COPY --from="):
            continue
        for src in line.split()[1:-1]:
            if not (root.parent / src).exists():
                raise SystemExit(f"{product} image missing COPY source {src}")
            if src.startswith("Neton/"):
                sources.add(src.split("/")[1])
    # A matching checkout in the compile job cannot supply the separate harness runner.
    jobs = re.split(r"^  [\w-]+:\s*$", workflow.split("\njobs:\n", 1)[1], flags=re.M)[1:]
    if not jobs:
        raise SystemExit(f"{product} CI has no build jobs")
    for job in jobs:
        for name in sources:
            refs = re.findall(r"repository: [^/\s]+/" + re.escape(name) + r"\s+ref: (\S+)", job)
            if refs != [lock[name]]:
                raise SystemExit(f"{product} CI job {job.strip().splitlines()[0]} needs {name} at {lock[name]}")
    print(f"{product}: image inputs and CI revisions verified")
# Include uncommitted source in the manifest so a release candidate is identifiable before tagging.
with (root.parent / "source-sha256.txt").open("w") as out:
    for path in sorted(root.rglob("*")):
        if path.is_file() and not path.is_symlink():
            out.write(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.relative_to(root)}\n")
