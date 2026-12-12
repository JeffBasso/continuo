#!/usr/bin/env bash
# policy-tests.sh: every policy in src/policies, as the cluster gets it (rendered with its patches), against
#   1. upstream's own kyverno test cases for it (its .kyverno-test* folders in kyverno/policies at the pinned commit,
#      downloaded; POLICIES_DIR=<an unpacked copy> to use one);
#   2. this component's cases (tests/policies/kit/<policy>/<case>/): the gaps upstream's migration audit once listed;
#   3. tests/policies/kit/all/everything-wrong.yaml: a pod breaking every rule fails every policy in "default", and
#      in each of the five excluded namespaces no policy reports anything.
# It also checks that every rendered policy is audit only, fails open, scans in the background and leaves the five
# namespaces alone, and that every policy has upstream cases (a policy with no test fails the run).
# Needs kubectl, python3 and the kyverno CLI: KYVERNO=<path> to use one, else the pinned release is downloaded and its
# sha256 checked (tests/vendor.sh holds the pins). PYTHON=<python> if python3 isn't the name.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
py="${PYTHON:-python3}"
export PYTHONIOENCODING=utf-8
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
EXCLUDED="kube-system kube-public kube-node-lease flux-system kyverno"
pin() { sed -n "s/^$1=//p" "$here/tests/vendor.sh"; }
die() { echo "✖ $*" >&2; exit 1; }

kyverno="${KYVERNO:-}"
if [ -z "$kyverno" ]; then
  v="$(pin KYVERNO)"
  curl -fsSL --retry 3 -o "$tmp/cli.tgz" \
    "https://github.com/kyverno/kyverno/releases/download/$v/kyverno-cli_${v}_linux_x86_64.tar.gz"
  echo "$(pin CLI_SHA256)  $tmp/cli.tgz" | sha256sum -c - > /dev/null
  tar -xzf "$tmp/cli.tgz" -C "$tmp" kyverno
  kyverno="$tmp/kyverno"
fi
"$kyverno" version | sed -n 1p

# The rendered policies, one tree per library file: <tmp>/t/<file>/<file>.yaml, as upstream's cases expect.
kubectl kustomize "$here/src/policies" > "$tmp/rendered.yaml"
"$py" - "$tmp/rendered.yaml" "$here/src/policies/library" "$tmp/t" $EXCLUDED <<'EOF'
import os, re, sys
rendered, library, out, *excluded = sys.argv[1:]
def name_of(text):
    m = re.search(r"^metadata:\n(?:  .*\n)*?  name: (\S+)", text, re.M)
    return m.group(1)
files = {name_of(open(os.path.join(library, f), encoding="utf-8").read()): f[:-5]
         for f in sorted(os.listdir(library)) if f.endswith(".yaml")}
docs = [d for d in open(rendered, encoding="utf-8").read().split("\n---\n") if d.strip()]
bad = []
for d in docs:
    n = name_of(d)
    f = files.pop(n, None)
    if f is None:
        bad.append(f"{n}: rendered, but no library file names it"); continue
    for want, why in ((r"^  validationActions:\n  - Audit\n", "audit only"), (r"^  failurePolicy: Ignore$", "fails open"),
                      (r"^    background:\n      enabled: true$", "scans in the background")):
        if not re.search(want, d, re.M):
            bad.append(f"{n}: not {why}")
    sel = re.search(r"namespaceSelector:\n((?:      .*\n)+)", d)
    if not sel or not all(re.search(rf"^\s+- {x}$", sel.group(1), re.M) for x in excluded) or "NotIn" not in sel.group(1):
        bad.append(f"{n}: doesn't leave {' '.join(excluded)} alone")
    os.makedirs(os.path.join(out, f))
    open(os.path.join(out, f, f + ".yaml"), "w", encoding="utf-8").write(d.strip() + "\n")
bad += [f"library/{f}.yaml: not rendered" for f in files.values()]
for b in bad:
    print("✖", b, file=sys.stderr)
sys.exit(1 if bad else 0)
EOF
n="$(ls "$tmp/t" | wc -l | tr -d ' ')"
echo "✔ $n policies rendered: audit only, fail open, background on, the five namespaces left alone"

# Upstream's cases and ours beside each policy. Every policy needs upstream's; no case may name a missing policy.
up="${POLICIES_DIR:-}"
if [ -z "$up" ]; then
  curl -fsSL --retry 3 -o "$tmp/policies.tgz" "https://codeload.github.com/kyverno/policies/tar.gz/$(pin POLICIES)"
  mkdir -p "$tmp/up" && tar -xzf "$tmp/policies.tgz" -C "$tmp/up" --strip-components=1
  up="$tmp/up"
fi
dirs="$(sed -n '/^POLICY_DIRS="/,/^"/p' "$here/tests/vendor.sh" | grep -v '"')"
for d in "$tmp"/t/*/; do
  p="$(basename "$d")"
  src="$(printf '%s\n' "$dirs" | grep -E "/$p\$" || true)"
  [ -n "$src" ] || die "$p: not in tests/vendor.sh's POLICY_DIRS"
  found=0
  for c in "$up/$src"/.kyverno-test*/; do
    [ -f "$c/kyverno-test.yaml" ] || continue
    cp -R "$c" "$d/"; found=1
  done
  [ "$found" = 1 ] || die "$p: kyverno/policies has no test cases for it in $src"
  if [ -d "$here/tests/policies/kit/$p" ]; then
    for c in "$here/tests/policies/kit/$p"/*/; do cp -R "$c" "$d/kit-$(basename "$c")"; done
  fi
done
for c in "$here"/tests/policies/kit/*/; do
  p="$(basename "$c")"
  [ "$p" = all ] || [ -d "$tmp/t/$p" ] || die "tests/policies/*/$p: no such policy in src/policies"
done

echo "→ kyverno test: upstream's cases and the kit's"
"$kyverno" test "$tmp/t" > "$tmp/test.log" 2>&1 || { cat "$tmp/test.log"; die "kyverno test failed"; }
grep -E 'Test Summary' "$tmp/test.log" | tail -n 1

echo "→ everything-wrong: every policy fails it in default, none reports it in an excluded namespace"
for ns in default $EXCLUDED; do
  sed "s/'@NS@'/$ns/" "$here/tests/policies/kit/all/everything-wrong.yaml" > "$tmp/pod-$ns.yaml"
done
"$kyverno" apply "$tmp"/t/*/*.yaml --resource "$tmp"/pod-*.yaml --policy-report --output-format json \
  > "$tmp/report.json" 2> "$tmp/apply.log" || true
"$py" - "$tmp/report.json" "$tmp/t" $EXCLUDED <<'EOF'
import json, os, re, sys
report, tree, *excluded = sys.argv[1:]
names = set()
for f in os.listdir(tree):
    text = open(os.path.join(tree, f, f + ".yaml"), encoding="utf-8").read()
    names.add(re.search(r"^metadata:\n(?:  .*\n)*?  name: (\S+)", text, re.M).group(1))
results = json.load(open(report, encoding="utf-8")).get("results", [])
failed, leaked = set(), []
for r in results:
    for res in r.get("resources", []):
        if res.get("namespace") == "default" and r["result"] == "fail":
            failed.add(r["policy"])
        if res.get("namespace") in excluded:
            leaked.append(f"{r['policy']} reported {r['result']} in {res['namespace']}")
bad = [f"{p}: didn't fail everything-wrong in default" for p in sorted(names - failed)] + leaked
for b in bad:
    print("✖", b, file=sys.stderr)
if not bad:
    print(f"✔ all {len(names)} policies fail it in default; nothing reported in {', '.join(excluded)}")
sys.exit(1 if bad else 0)
EOF
