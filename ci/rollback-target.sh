#!/usr/bin/env bash
# rollback-target.sh - the version a rollback goes back to: the version the
# ArgoCD Image Updater itself would choose.
#
# Runs in the build pod's "tools" container (called by ci/gitops.sh rollback),
# and offline in scripts/validate.sh. Needs python3 with PyYAML.
#   bash ci/rollback-target.sh <imageupdater.yaml> <tags-file>...
#   bash ci/rollback-target.sh argocd/image-updater/app-dev.yaml tags-backend.txt tags-frontend.txt
#   -> prints e.g. 1.0.2
#
# <imageupdater.yaml>  the ImageUpdater object (argocd/image-updater/app-dev.yaml),
#                      already WITH the failed version in ignoreTags. Every rule
#                      is read from it, nothing is hard-coded:
#                        - the semver constraint of the images ("~1.0")
#                        - allowTags ("regexp:...")
#                        - ignoreTags (glob patterns, like the Image Updater)
# <tags-file>...       the tags on Docker Hub, one file per image (crane ls).
#                      A version counts only if EVERY image has it: backend
#                      and frontend always run the same version.
#
# Rule = the Image Updater's "semver" strategy: the HIGHEST version that is
# allowed by allowTags, inside the constraint and not ignored. Versions are
# compared NUMERICALLY per field (1.0.10 > 1.0.9), never as text.
# Why Jenkins needs this: Image Updater v1.5.1 does not roll back a crashing
# version by itself (see docs/build-log.md, Group 4). Jenkins writes this
# version into values-dev-images.yaml; because it is exactly what the Image
# Updater would choose, the Image Updater agrees and does not write again.
#
# Exit codes: 0 = version printed, 1 = no version is allowed (clear error),
#             2 = wrong input (file missing, unsupported constraint, ...).
set -euo pipefail

[[ $# -ge 2 ]] || { echo "usage: rollback-target.sh <imageupdater.yaml> <tags-file>..." >&2; exit 2; }

python3 - "$@" <<'PY'
import fnmatch, re, sys, yaml

def fail(code, msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(code)

iu_file, tag_files = sys.argv[1], sys.argv[2:]
try:
    iu = yaml.safe_load(open(iu_file))
    ref = iu["spec"]["applicationRefs"][0]
except (OSError, KeyError, IndexError, TypeError) as e:
    fail(2, f"cannot read the ImageUpdater from {iu_file}: {e}")
settings = ref.get("commonUpdateSettings") or {}

if settings.get("updateStrategy", "semver") != "semver":
    fail(2, f"updateStrategy is '{settings.get('updateStrategy')}' - only 'semver' is supported")

# The constraint: the part after ":" in imageName ("zeek14/galaxy-backend:~1.0").
# All images share one version, so they must share one constraint.
constraints = {img["imageName"].rsplit(":", 1)[1] for img in ref["images"] if ":" in img["imageName"]}
if len(constraints) != 1:
    fail(2, f"expected ONE semver constraint for all images, found {sorted(constraints) or 'none'}")
constraint = constraints.pop()
# Supported: "~X.Y" and "~X.Y.Z" (the form this project uses) =
# >= X.Y(.Z) and < X.(Y+1).0 - patch versions of one minor line.
m = re.fullmatch(r"~(\d+)\.(\d+)(?:\.(\d+))?", constraint)
if not m:
    fail(2, f"constraint '{constraint}' is not supported here (only ~X.Y or ~X.Y.Z)")
low = (int(m[1]), int(m[2]), int(m[3] or 0))
high = (int(m[1]), int(m[2]) + 1, 0)

allow = settings.get("allowTags")
if allow is None:
    allow_re = None
elif allow.startswith("regexp:"):
    allow_re = re.compile(allow[len("regexp:"):])
else:
    fail(2, f"allowTags '{allow}' is not supported here (only regexp:...)")

ignore = [str(t) for t in (settings.get("ignoreTags") or [])]

def candidates(path):
    """The tags in one file that the Image Updater would accept."""
    try:
        tags = {t.strip() for t in open(path) if t.strip()}
    except OSError as e:
        fail(2, f"cannot read tags file {path}: {e}")
    ok = set()
    for t in tags:
        if allow_re is not None and not allow_re.search(t):
            continue                              # not allowed by allowTags
        if not re.fullmatch(r"\d+\.\d+\.\d+", t):
            continue                              # not a strict X.Y.Z version
        v = tuple(int(x) for x in t.split("."))
        if not (low <= v < high):
            continue                              # outside the constraint
        if any(fnmatch.fnmatchcase(t, g) for g in ignore):
            continue                              # in ignoreTags
        ok.add(v)
    return ok

common = set.intersection(*(candidates(f) for f in tag_files))
if not common:
    fail(1, f"no version to roll back to: no tag in every image is inside {constraint}, "
            f"allowed by allowTags and not in ignoreTags {ignore}")
best = max(common)                                # tuple compare = numeric per field
print(".".join(map(str, best)))
print(f"rollback target {'.'.join(map(str, best))}: highest version inside {constraint}, "
      f"in all {len(tag_files)} image(s), not in ignoreTags {ignore}", file=sys.stderr)
PY
