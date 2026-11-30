#!/usr/bin/env bash
# release.sh <name>-v<n> | <name>: one component's release step, run by .github/workflows/release-<name>.yml on that
# component's tag, in a checkout of this repo, with this repo's own token in GH_TOKEN. A bare <name> (a main push, or
# a run by hand with no tag) releases that component's newest tag, which catches up a tag whose push started no run. The component is the one folder
# <layer>/<name> with a src/ (component names are unique across the repo). Every step checks first, so a rerun is safe:
#   1. reads the component's src/ files and README.md.tmpl from the tagged commit, and checks each file against
#      src/SHA256SUMS;
#   2. makes the Release if it isn't there, and uploads every src/ file (--clobber) unless the Release already holds it;
#   3. downloads the uploaded files again and hashes them: that hash, and only that, goes in the paste;
#   4. if this is the component's newest tag (its own tags only), renders <layer>/<name>/README.md from the template
#      and commits it on top of main. A README that already says the same is left alone. It never force-pushes.
# The template's <tag> is the tag, and <sha256> the hash of the component's one file besides SHA256SUMS.
set -euo pipefail

say()  { printf '%s %s\n' "$1" "$2"; }
die()  { say '✖' "$*" >&2; exit 1; }

TAG="${1:-}"
# A bare component name (the workflow's catch-up on a main push) means that component's newest tag, so a tag whose
# own push started no run still gets its Release. With no tag yet there is nothing to release.
if [[ "$TAG" =~ ^[a-z][a-z0-9-]*$ && ! "$TAG" =~ -v[0-9]+$ ]]; then
  NAME="$TAG"; found=0
  for layer in infrastructure apps platform plugins; do [ -d "$layer/$NAME/src" ] && found=1; done
  [ "$found" -eq 1 ] || die "no component $NAME (<layer>/$NAME/src) in this checkout"
  newest="$(git tag -l "$NAME-v*" | grep -E "^$NAME-v[0-9]+\$" | sed "s/^$NAME-v//" | sort -n | tail -n 1 || true)"
  [ -n "$newest" ] || { say '✔' "$NAME: no $NAME-v<n> tag yet, nothing to release"; exit 0; }
  TAG="$NAME-v$newest"
  say '✔' "$NAME: its newest tag is $TAG"
fi
[[ "$TAG" =~ ^([a-z][a-z0-9-]*)-v[0-9]+$ ]] || { say '✖' "release.sh: the tag must be <component>-v<number> or a component name, not '$TAG'" >&2; exit 2; }
NAME="${BASH_REMATCH[1]}"
ref="refs/tags/$TAG"
git rev-parse -q --verify "$ref^{commit}" >/dev/null || die "no tag $TAG in this checkout"

dir=""
for layer in infrastructure apps platform plugins; do
  if git cat-file -e "$ref:$layer/$NAME/src" 2>/dev/null; then
    [ -z "$dir" ] || die "$TAG: more than one component is called $NAME"
    dir="$layer/$NAME"
  fi
done
[ -n "$dir" ] || die "$TAG: no component $NAME (<layer>/$NAME/src) at that tag"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/tag"
# MSYS_NO_PATHCONV: Git Bash on Windows (the kit's tests) would rewrite <ref>:<path> as a path list.
files=()
while IFS= read -r f; do files+=("$f"); done < <(MSYS_NO_PATHCONV=1 git ls-tree --name-only "$ref:$dir/src/")
for f in "${files[@]}"; do MSYS_NO_PATHCONV=1 git show "$ref:$dir/src/$f" > "$work/tag/$f"; done
MSYS_NO_PATHCONV=1 git show "$ref:$dir/README.md.tmpl" > "$work/README.md.tmpl" 2>/dev/null || die "$TAG has no $dir/README.md.tmpl"
[ -f "$work/tag/SHA256SUMS" ] || die "$TAG has no $dir/src/SHA256SUMS"

sha() { sha256sum "$1" | cut -c1-64; }
main_file=""; mains=0
for f in "${files[@]}"; do
  [ "$f" != SHA256SUMS ] || continue
  want="$(sha "$work/tag/$f")"
  listed="$(grep -E "^[0-9a-fA-F]{64} [ *]$f\$" "$work/tag/SHA256SUMS" | cut -c1-64 | tr 'A-F' 'a-f' || true)"
  [ "$listed" = "$want" ] || die "$f at $TAG hashes $want, but its SHA256SUMS says '${listed:-nothing}'; nothing uploaded"
  say '✔' "$f at $TAG matches its SHA256SUMS ($want)"
  main_file="$f"; mains=$((mains+1))
done
[ "$mains" -gt 0 ] || die "$TAG: $dir/src holds nothing but SHA256SUMS"

# 2. The Release and its files.
if gh release view "$TAG" >/dev/null 2>&1; then
  say '✔' "Release $TAG: already made"
else
  gh release create "$TAG" --verify-tag --title "$TAG" \
    --notes "The $NAME component's files and their SHA256SUMS. The paste for this release, with the file's hash, is in $dir/README.md." >/dev/null
  say '✔' "Release $TAG: made"
fi
for f in "${files[@]}"; do
  rm -rf "$work/have"
  if gh release download "$TAG" -p "$f" -D "$work/have" --clobber >/dev/null 2>&1 && cmp -s "$work/have/$f" "$work/tag/$f"; then
    say '✔' "$f on $TAG: already uploaded"
  else
    gh release upload "$TAG" "$work/tag/$f" --clobber >/dev/null
    say '✔' "$f on $TAG: uploaded"
  fi
done

# 3. Hash what GitHub now serves.
for f in "${files[@]}"; do
  rm -rf "$work/got"
  gh release download "$TAG" -p "$f" -D "$work/got" --clobber >/dev/null 2>&1 || die "couldn't download $f back from $TAG"
  got="$(sha "$work/got/$f")"
  [ "$got" = "$(sha "$work/tag/$f")" ] || die "the Release's $f hashes $got, not $(sha "$work/tag/$f"); $dir/README.md left as it is"
  [ "$f" != "$main_file" ] || HASH="$(printf '%s' "$got" | tr 'a-f' 'A-F')"   # as Get-FileHash prints it
done

# 4. The README, from this component's newest tag only.
git fetch -q --tags origin "+refs/heads/main:refs/remotes/origin/main"
newest="$(git tag -l "$NAME-v*" | grep -E "^$NAME-v[0-9]+\$" | sed "s/^$NAME-v//" | sort -n | tail -n 1)"
if [ "$NAME-v$newest" != "$TAG" ]; then
  say '✔' "$dir/README.md: left to the newest tag, $NAME-v$newest"
  exit 0
fi
tmpl="$(cat "$work/README.md.tmpl")"
case "$tmpl" in *'<sha256>'*) [ "$mains" -eq 1 ] || die "$dir/README.md.tmpl has <sha256>, but src/ holds $mains files besides SHA256SUMS" ;; esac
text="${tmpl//<tag>/$TAG}"
text="${text//<sha256>/$HASH}"
printf '%s\n' "$text" > "$work/README.md"

for attempt in 1 2 3; do
  [ "$attempt" -eq 1 ] || git fetch -q origin "+refs/heads/main:refs/remotes/origin/main"
  git checkout -q -B release-work refs/remotes/origin/main
  if [ -f "$dir/README.md" ] && cmp -s "$dir/README.md" "$work/README.md"; then
    say '✔' "$dir/README.md: already shows $TAG"
    exit 0
  fi
  cp "$work/README.md" "$dir/README.md"
  git add -- "$dir/README.md"
  git -c user.name='github-actions[bot]' -c user.email='41898282+github-actions[bot]@users.noreply.github.com' \
    commit -q -m "$NAME README: the paste for $TAG"
  if git push -q origin HEAD:refs/heads/main; then
    say '✔' "$dir/README.md: the paste for $TAG, hash $HASH"
    exit 0
  fi
  say '!' "$dir/README.md: main moved while this ran; trying again"
done
die "$dir/README.md: couldn't push to main after 3 tries"
