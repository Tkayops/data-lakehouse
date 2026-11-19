#!/bin/sh
# Vulnerability scan of every image the stack uses (Trivy). Each image is saved to a file and scanned from there,
# so the scanner never gets access to Docker itself. Writes docs/image-scan.md: HIGH and CRITICAL findings per
# image, how many have a fixed version available, and the CRITICAL ones in full.
#   scripts/scan-images.sh            all images in the compose files (build them first)
#   scripts/scan-images.sh IMAGE...   rescan only these; the report is rebuilt from every image's latest result
# Results are kept per image in .scan-cache/ (git-ignored), so a partial rescan still gives a complete report.
set -eu
cd "$(dirname "$0")/.."
export DOCKER_CONTEXT="${DOCKER_CONTEXT:-default}"
TRIVY=aquasec/trivy:0.76.1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cache=.scan-cache
mkdir -p "$cache"
PROFILES="--profile core --profile pipeline --profile orchestration --profile monitoring --profile ml --profile identity --profile bi --profile exchange --profile tools --profile ml-jobs --profile replica --profile audit-search --profile vault --profile nifi"
if [ "$#" -gt 0 ]; then images="$*"; else
  images=$( { docker compose $PROFILES config --images; HDW_KEYCLOAK_PUBLIC_URL=https://x HDW_ALERT_SMTP=x HDW_ALERT_EMAIL_FROM=x HDW_ALERT_EMAIL_TO=x docker compose -f docker-compose.yml -f compose.realdata.yml $PROFILES config --images 2>/dev/null || true; } | sort -u)
fi
docker volume create hdw-trivy-cache >/dev/null
docker run --rm -v hdw-trivy-cache:/root/.cache "$TRIVY" image --download-db-only --quiet
for img in $images; do
  name=$(echo "$img" | tr '/:' '__')
  if ! docker image inspect "$img" >/dev/null 2>&1; then echo "skip $img (not built or pulled)"; continue; fi
  docker save "$img" -o "$work/$name.tar"
  docker run --rm -v hdw-trivy-cache:/root/.cache -v "$work:/scan" "$TRIVY" image --quiet --skip-db-update \
    --scanners vuln --severity HIGH,CRITICAL --format json --input "/scan/$name.tar" > "$work/$name.json" || true
  rm -f "$work/$name.tar"
  echo "scanned $img"
  mv "$work/$name.json" "$cache/$name.result.json"
  echo "$img" > "$cache/$name.image"
done
# The report covers every image the compose files use now, from each one's latest scan.
all=$( { docker compose $PROFILES config --images; HDW_KEYCLOAK_PUBLIC_URL=https://x HDW_ALERT_SMTP=x HDW_ALERT_EMAIL_FROM=x HDW_ALERT_EMAIL_TO=x docker compose -f docker-compose.yml -f compose.realdata.yml $PROFILES config --images 2>/dev/null || true; } | sort -u)
for img in $all; do
  name=$(echo "$img" | tr '/:' '__')
  [ -f "$cache/$name.result.json" ] && cp "$cache/$name.result.json" "$cache/$name.image" "$work/" || echo "not scanned yet: $img"
done
python3 - "$work" > docs/image-scan.md <<'PY'
import glob, json, os, sys, datetime
work = sys.argv[1]
rows, crit = [], []
for f in sorted(glob.glob(f"{work}/*.result.json")):
    img = open(f.replace(".result.json", ".image")).read().strip()
    try:
        doc = json.load(open(f))
    except ValueError:
        rows.append((img, None)); continue
    counts = {"CRITICAL": [0, 0], "HIGH": [0, 0]}
    for r in doc.get("Results") or []:
        for v in r.get("Vulnerabilities") or []:
            sev = v["Severity"]
            if sev in counts:
                counts[sev][0] += 1
                counts[sev][1] += bool(v.get("FixedVersion"))
                if sev == "CRITICAL":
                    crit.append((img, v["VulnerabilityID"], v.get("PkgName"), v.get("InstalledVersion"), v.get("FixedVersion") or "no fix yet", r.get("Target", "")))
    rows.append((img, counts))
print(f"# Image vulnerability scan\n\nTrivy 0.76.1, {datetime.date.today():%d %B %Y}, HIGH and CRITICAL only (`scripts/scan-images.sh`). "
      "\"Fixable\" means a fixed version of the package exists.\n")
print("| Image | Critical (fixable) | High (fixable) |\n|---|---|---|")
for img, c in rows:
    print(f"| `{img}` | " + ("scan failed | |" if c is None else f"{c['CRITICAL'][0]} ({c['CRITICAL'][1]}) | {c['HIGH'][0]} ({c['HIGH'][1]}) |"))
tc = sum(c["CRITICAL"][0] for _, c in rows if c); th = sum(c["HIGH"][0] for _, c in rows if c)
fc = sum(c["CRITICAL"][1] for _, c in rows if c); fh = sum(c["HIGH"][1] for _, c in rows if c)
print(f"\n**Total:** {tc} critical ({fc} fixable), {th} high ({fh} fixable), in {len(rows)} images.\n")
if crit:
    print("## Critical findings\n\n| Image | ID | Package | Installed | Fixed in | Where |\n|---|---|---|---|---|---|")
    for c in sorted(set(crit)):
        print("| `" + c[0] + "` | " + " | ".join(str(x) for x in c[1:5]) + f" | {os.path.basename(str(c[5]))[:60]} |")
PY
echo "wrote docs/image-scan.md"
