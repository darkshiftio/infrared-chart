#!/usr/bin/env bash
# =============================================================================
# Pull the operator's generated artefacts into the chart from one commit of
# infrared-operator, read from its committed tree, never its working tree:
#   config/crd/bases/*.yaml  -> charts/infrared/crds/
#   config/rbac/role.yaml    -> the rules between the markers in
#       charts/infrared/templates/operator/clusterrole.yaml
# The template keeps its own name and labels; only the rules are replaced. The
# commit is recorded in Chart.yaml as infrared.darkshift.io/operator-commit.
# Commit `make manifests` in infrared-operator first (its make verify fails
# while they are stale), then sync and review the diff.
#
#   hack/sync-operator.sh [--ref <commit>] [path-to-infrared-operator]
#       sync from <commit>, by default the clone's origin/main as it last
#       fetched it (never its HEAD, which may be any branch or an old main),
#       and record it
#   hack/sync-operator.sh --check [--ref <commit>] [path-to-infrared-operator]
#       write nothing; exit 1, naming each difference, unless a sync from
#       <commit>, by default the one Chart.yaml records, would change nothing
#
# A sync takes every CRD and every rule of the commit: the chart is never part
# one commit and part another. Both warn when the commit is not on the clone's
# origin/main: a pull request's commit, which a squash merge leaves off main,
# is one a clone may never hold again, and make verify skips what no clone
# holds. The clone is ../infrared-operator unless named or
# INFRARED_OPERATOR_DIR is set.
# =============================================================================
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
check=0 ref="" op=""
while (($#)); do
  case "$1" in
    --check) check=1 ;;
    --ref)
      (($# > 1)) || { echo "sync-operator: --ref needs a commit" >&2; exit 2; }
      ref="$2"; shift ;;
    --ref=*) ref="${1#--ref=}" ;;
    -*) echo "sync-operator: unknown option $1" >&2; exit 2 ;;
    *)
      [[ -z "$op" ]] || { echo "sync-operator: name one infrared-operator clone" >&2; exit 2; }
      op="$1" ;;
  esac
  shift
done
op="${op:-${INFRARED_OPERATOR_DIR:-$here/../infrared-operator}}"
git -C "$op" rev-parse --git-dir >/dev/null 2>&1 || { echo "sync-operator: no git clone of infrared-operator at $op" >&2; exit 1; }
op="$(cd "$op" && pwd)"
chart_yaml="$here/charts/infrared/Chart.yaml"
crd_dst="$here/charts/infrared/crds"
tpl="$here/charts/infrared/templates/operator/clusterrole.yaml"
begin='# BEGIN GENERATED RULES (hack/sync-operator.sh)'
end='# END GENERATED RULES'
key='infrared.darkshift.io/operator-commit'

# The commit Chart.yaml records, as written there (quotes dropped).
recorded="$(awk -v k="  $key:" 'index($0, k) == 1 { v = substr($0, length(k) + 1); gsub(/["[:space:]]/, "", v); print v; exit }' "$chart_yaml")"
# The remote-tracking ref by its full name, so a local branch or tag named origin/main cannot stand in for it.
main="$(git -C "$op" rev-parse --verify --quiet "refs/remotes/origin/main^{commit}" || true)"
if [[ -z "$ref" ]]; then
  if ((check)); then
    [[ -n "$recorded" ]] || { echo "sync-operator: Chart.yaml records no $key: run hack/sync-operator.sh --ref <commit>" >&2; exit 1; }
    ref="$recorded"
  else
    [[ -n "$main" ]] || { echo "sync-operator: $op has no origin/main: name the operator commit with --ref <commit>" >&2; exit 1; }
    ref="$main"
    echo "sync-operator: no --ref, so origin/main as $op last fetched it, ${main:0:12} (git -C $op fetch origin first for the newest)" >&2
  fi
fi
commit="$(git -C "$op" rev-parse --verify --quiet "$ref^{commit}")" ||
  { echo "sync-operator: $op holds no commit $ref (fetch it there: git -C $op fetch origin)" >&2; exit 1; }
short="${commit:0:12}"
if [[ -z "$main" ]]; then
  echo "sync-operator: warning: $op has no origin/main, so whether $short is on main was not checked" >&2
elif ! git -C "$op" merge-base --is-ancestor "$commit" "$main"; then
  echo "sync-operator: warning: infrared-operator $short is not on origin/main as $op last fetched it (${main:0:12}): fetch there, and if main still lacks it (a pull request's commit, which a squash merge leaves off main), sync from the commit main took" >&2
fi
if ! grep -qF "$begin" "$tpl" || ! grep -qF "$end" "$tpl"; then
  echo "sync-operator: markers missing in $tpl" >&2; exit 1
fi

# Everything the sync writes is made in a scratch directory first, from the
# commit's own files: a file `make manifests` wrote and nobody committed is not
# the chart's.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
git -C "$op" archive --format=tar "$commit" -- config/crd/bases config/rbac/role.yaml | tar -x -C "$work"
crd_src="$work/config/crd/bases"
role_src="$work/config/rbac/role.yaml"
shopt -s nullglob
crds=("$crd_src"/*.yaml)
((${#crds[@]})) || { echo "sync-operator: no CRD files in config/crd/bases at $short" >&2; exit 1; }
[[ -f "$role_src" ]] || { echo "sync-operator: no config/rbac/role.yaml at $short" >&2; exit 1; }

# Rules: everything after the top-level `rules:` key of the generated role
# (controller-gen writes the list at column 0, so it drops in unindented).
rules="$work/rules"
awk 'f && /^[^ #-]/ {exit} f {print} /^rules:/ {f=1}' "$role_src" > "$rules"
[[ -s "$rules" ]] || { echo "sync-operator: no rules found in config/rbac/role.yaml at $short" >&2; exit 1; }
awk -v b="$begin" -v e="$end" -v r="$rules" '
  $0 == b { print; while ((getline l < r) > 0) print l; skip=1; next }
  $0 == e { skip=0 }
  !skip { print }
' "$tpl" > "$work/clusterrole.yaml"

# Chart.yaml: the annotation's line rewritten in place, or added first under
# annotations: when there is none; every other line is kept as it is.
line="  $key: \"$commit\""
if awk -v k="  $key:" 'index($0, k) == 1 { f = 1 } END { exit !f }' "$chart_yaml"; then
  awk -v k="  $key:" -v l="$line" 'index($0, k) == 1 { print l; next } { print }' "$chart_yaml" > "$work/Chart.yaml"
else
  awk -v l="$line" '{ print } /^annotations:$/ { print l }' "$chart_yaml" > "$work/Chart.yaml"
fi
grep -qxF "$line" "$work/Chart.yaml" || { echo "sync-operator: Chart.yaml has no annotations: to record the commit under" >&2; exit 1; }

if ((check)); then
  differ=0
  # A difference's first lines, - the chart's, + the commit's.
  excerpt() { { diff -u "$1" "$2" || true; } | head -n 24; }
  for f in "${crds[@]}"; do
    n="${f##*/}"
    if [[ ! -f "$crd_dst/$n" ]]; then
      echo "sync-operator --check: charts/infrared/crds/$n is missing; infrared-operator $short has config/crd/bases/$n"
      differ=1
    elif ! cmp -s "$crd_dst/$n" "$f"; then
      echo "sync-operator --check: charts/infrared/crds/$n differs from config/crd/bases/$n at infrared-operator $short:"
      excerpt "$crd_dst/$n" "$f"
      differ=1
    fi
  done
  for f in "$crd_dst"/*.yaml; do
    n="${f##*/}"
    if [[ ! -f "$crd_src/$n" ]]; then
      echo "sync-operator --check: charts/infrared/crds/$n is not in config/crd/bases at infrared-operator $short"
      differ=1
    fi
  done
  if ! cmp -s "$tpl" "$work/clusterrole.yaml"; then
    echo "sync-operator --check: the generated rules in charts/infrared/templates/operator/clusterrole.yaml differ from config/rbac/role.yaml at infrared-operator $short:"
    excerpt "$tpl" "$work/clusterrole.yaml"
    differ=1
  fi
  if ! cmp -s "$chart_yaml" "$work/Chart.yaml"; then
    echo "sync-operator --check: charts/infrared/Chart.yaml records $key ${recorded:-(none)}, not $commit"
    differ=1
  fi
  if ((differ)); then
    echo "sync-operator --check: the chart is not infrared-operator $short's: run hack/sync-operator.sh --ref <the operator commit the chart ships>, then review and commit the diff" >&2
    exit 1
  fi
  echo "sync-operator --check: crds/ (${#crds[@]} CRDs) and the generated rules are infrared-operator $short's, as Chart.yaml records"
  exit 0
fi

# CRDs: mirror exactly (removed CRDs disappear from the chart too).
mkdir -p "$crd_dst"
find "$crd_dst" -maxdepth 1 -name '*.yaml' -delete
cp "${crds[@]}" "$crd_dst/"
cp "$work/clusterrole.yaml" "$tpl"
cp "$work/Chart.yaml" "$chart_yaml"

echo "synced ${#crds[@]} CRDs and $(grep -c '^- apiGroups' "$rules") rules from $op @ $short ($(git -C "$op" log -1 --format='%cs, %s' "$commit")), recorded in Chart.yaml, at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
# GIT_OPTIONAL_LOCKS=0: status reads the clone without refreshing its index, which other sessions may share.
dirty="$(GIT_OPTIONAL_LOCKS=0 git -C "$op" status --porcelain -- config 2>/dev/null | head -1 || true)"
if [[ -n "$dirty" ]]; then
  echo "sync-operator: $op has uncommitted changes in config/, which were not synced: commit them there, then sync that commit" >&2
fi
