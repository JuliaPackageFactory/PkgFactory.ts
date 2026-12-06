#!/usr/bin/env bash
# The simple template of PkgFactory in bash, jq and gh.
#
# It produces the same files, plan and .pkgfactory.json as planPackage in
# src/core/plan.ts, and makes the same GitHub writes, in the same order, as
# Factory.execute in src/application/factory.ts.
#
#   simple.sh preview --spec package.json [--out plan.json] [--dir DIR]
#   simple.sh preview --plan plan.json [--dir DIR]
#   simple.sh create  --spec package.json --yes
#   simple.sh create  --plan plan.json --yes
#
# A plan from `pkgfactory preview` or from this script is regenerated and must
# match exactly before it is used. Templates come from ../templates/simple next
# to this script, --templates DIR, or the main branch on GitHub. Mustache is mo
# 3.1.0: $MO, mo on PATH, or a download checked against its SHA-256.
# Requires bash, jq and coreutils (curl without mo); create also needs gh
# (scopes repo, workflow) and ssh-keygen.
set -euo pipefail
umask 077

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }
die() { printf 'PkgFactory: %s\n' "$*" >&2; exit 1; }

command=${1-}; [[ $# -gt 0 ]] && shift
spec_file='' plan_file='' out='' dir='' templates='' yes=0
while [[ $# -gt 0 ]]; do
  case $1 in
    --spec) spec_file=${2?--spec needs a file}; shift 2 ;;
    --plan) plan_file=${2?--plan needs a file}; shift 2 ;;
    --out) out=${2?--out needs a file}; shift 2 ;;
    --dir) dir=${2?--dir needs a directory}; shift 2 ;;
    --templates) templates=${2?--templates needs a directory}; shift 2 ;;
    --yes) yes=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown option $1. Use --help." ;;
  esac
done
case $command in
  preview|create) ;;
  ''|-h|--help) usage; exit 0 ;;
  *) die 'Unknown command. Use --help.' ;;
esac
[[ -n $spec_file || -n $plan_file ]] || die '--plan or --spec is required'
[[ -z $spec_file || -z $plan_file ]] || die 'Use either --spec or --plan'
[[ $command == preview || $yes == 1 ]] || die 'Review the preview and supply --yes'
[[ $command == preview || -z $out ]] || die '--out is for preview'
need=(jq); [[ $command == preview ]] || need+=(gh ssh-keygen)
for tool in "${need[@]}"; do command -v "$tool" >/dev/null || die "$tool is required"; done

stage=''
finish() { # Runs once, on any exit. A set stage means GitHub writes have started.
  local status=$?
  rm -rf "$tmp"
  if [[ $status != 0 && -n $stage ]]; then
    printf 'PkgFactory: Setup of %s stopped at the "%s" step. The repository may exist on GitHub in an incomplete state: inspect https://github.com/%s, then delete it before creating the package again.\n' \
      "$repository" "$stage" "$repository" >&2
  fi
}
tmp=$(mktemp -d)
trap finish EXIT
trap 'exit 130' INT TERM
sha256() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -d' ' -f1; }
uuid4() {
  local h; h=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  printf '%s-%s-4%s-%x%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" $(( (0x${h:16:1} & 3) | 8 )) "${h:17:3}" "${h:20:12}"
}

# ---------------------------------------------------------------------------
# Input: the same JSON spec as `pkgfactory preview --spec` (src/core/spec.ts),
# with JavaScript's trim(). Zod counts string lengths in code points, as jq
# does; packageNameError uses JavaScript's UTF-16 length.
# ---------------------------------------------------------------------------
read -r -d '' validate <<'JQ' || true
def ws: "[\t\n\u000b\f\r \u00a0\u1680\u2000-\u200a\u2028\u2029\u202f\u205f\u3000\ufeff]+";
def trim_js: sub("\\A" + ws; "") | sub(ws + "\\z"; "");
def u16: length + ([explode[] | select(. > 65535)] | length);
def control: explode | any(. < 9 or . == 11 or . == 12 or (. >= 14 and . < 32) or . == 127);
def text($field; $max):
  if type != "string" then error("\($field): expected a string") else trim_js end
  | if length == 0 then error("\($field): must not be empty")
    elif length > $max then error("\($field): use at most \($max) characters")
    elif control then error("\($field): Control characters are not allowed")
    else . end;
def name_error:
  if . == "" then "Enter a package name."
  elif endswith(".jl") then "Remove the .jl suffix; it is added automatically to the repository name."
  elif u16 > 100 then "Use at most 100 characters for the package name."
  elif (test("\\A[A-Z]") | not) then "Start the package name with an uppercase ASCII letter (A–Z)."
  elif test("[_-]") then "Use upper camel case without underscores or hyphens."
  elif (test("\\A[A-Za-z0-9]+\\z") | not) then "Use only ASCII letters and digits; spaces and symbols are not allowed."
  elif contains("Julia") or contains("julia") then "The package name must not contain “Julia” or “julia”."
  elif startswith("Ju") then "The package name must not start with “Ju”."
  elif (test("[a-z]") | not) then "Include at least one lowercase letter (a–z)."
  elif length < 5 then "Use at least 5 characters for the package name."
  elif endswith("jl") then "The package name must not end with “jl”."
  else "" end;
if type != "object" then error("spec: expected an object") else . end
| (keys - ["owner", "name", "authors", "description", "template", "visibility"]) as $extra
| if $extra != [] then error("spec: unknown keys \($extra | join(", "))") else . end
| {
    owner: (.owner | text("owner"; 39) | if test("\\A[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?\\z") then . else error("owner: Invalid GitHub owner") end),
    name: (.name | if type != "string" then error("name: expected a string") else trim_js end
      | if length > 100 then error("name: Use at most 100 characters for the package name, including any .jl suffix.") else . end
      | sub("\\.jl\\z"; "") | name_error as $e | if $e == "" then . else error("name: \($e)") end),
    authors: (.authors | if type != "array" or length < 1 or length > 20 then error("authors: give 1 to 20 authors") else map(text("authors"; 200)) end),
    description: ((if has("description") then .description else "" end) as $d
      | if ($d | type) != "string" then error("description: expected a string") elif ($d | length) > 2000 then error("description: use at most 2000 characters") else $d end),
    template: ((if has("template") then .template else "simple" end) as $t
      | if $t == "simple" then $t else error("template: this script makes only the simple template") end),
    visibility: ((if has("visibility") then .visibility else "public" end) as $v
      | if $v == "public" or $v == "private" then $v else error("visibility: public or private") end)
  }
JQ

if [[ -n $plan_file ]]; then
  jq -e 'type == "object"' "$plan_file" >/dev/null || die "$plan_file is not a plan"
  jq '.spec' "$plan_file" > "$tmp/input.json"
  id=$(jq -r '.id' "$plan_file"); uuid=$(jq -r '.uuid' "$plan_file"); created=$(jq -r '.createdAt' "$plan_file")
else
  cp "$spec_file" "$tmp/input.json"
  id=$(uuid4); uuid=$(uuid4); created=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
fi
uuid_re='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
[[ $id =~ $uuid_re && $uuid =~ $uuid_re ]] || die 'Plan id and uuid must be UUIDs'
[[ $created =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z$ ]] || die 'Plan createdAt must be an ISO date'
jq -c "$validate" "$tmp/input.json" > "$tmp/spec.json" 2>"$tmp/error" \
  || die "$(sed 's/^jq: error (at [^)]*): //' "$tmp/error")"
owner=$(jq -r .owner "$tmp/spec.json"); name=$(jq -r .name "$tmp/spec.json")
repository="$owner/$name.jl"

# ---------------------------------------------------------------------------
# Template context, as in planPackage. DESCR escapes CommonMark punctuation;
# DOC_DESCR is entity-encoded text in a fixed @raw html block (markdown.ts).
# ---------------------------------------------------------------------------
jq --arg uuid "$uuid" --arg created "$created" '
  def markdown: gsub("\r\n?"; "\n") | gsub("(?<c>[!-/:-@\\[-`{-~])"; "\\\(.c)");
  def documenter: if . == "" then "" else
    gsub("\r\n?"; "\n") | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")
    | gsub("`"; "&#96;") | gsub("~"; "&#126;") | gsub("\n"; "<br>")
    | "```@raw html\n<p class=\"pkgfactory-description\">" + . + "</p>\n```" end;
  (.authors | join(", ")) as $licensor
  | {PKG: .name, REPO: "\(.name).jl", OWNER: .owner, DESCR: (.description | markdown),
     DOC_DESCR: (.description | documenter), UUID: $uuid, AUTHORS: (.authors | tojson),
     LICENSOR: $licensor, YEAR: $created[0:4],
     # Julia string literal: JSON escapes, and \$ against interpolation.
     LICENSOR_JL: ($licensor | tojson | .[1:-1] | gsub("\\$"; "\\$"))}' "$tmp/spec.json" > "$tmp/context.json"
field() { jq -j --arg key "$1" '.[$key]' "$tmp/context.json"; printf x; }  # x keeps trailing newlines
context=()  # NAME=value for mo. LICENSOR depends on the file.
for key in PKG REPO OWNER DESCR DOC_DESCR UUID AUTHORS YEAR; do
  value=$(field "$key"); context+=("$key=${value%x}")
done
licensor=$(field LICENSOR); licensor=${licensor%x}
licensor_jl=$(field LICENSOR_JL); licensor_jl=${licensor_jl%x}

# ---------------------------------------------------------------------------
# Rendering with mo (https://github.com/tests-always-included/mo), a Mustache
# implementation in bash. It runs with only PATH and the template context, so
# exported variables or functions of the caller cannot reach a template.
# ---------------------------------------------------------------------------
mo_version=3.1.0
mo_sha256=2ced83493e63194f5ffc84fa82817c6c664b635e46de06d66d56bcacc019cda5
mo=${MO-}
if [[ -z $mo ]] && command -v mo >/dev/null && [[ $(mo --help | tail -n 1) == "MO_VERSION=$mo_version" ]]; then
  mo=$(command -v mo)
elif [[ -z $mo ]]; then
  command -v curl >/dev/null || die "Install mo $mo_version, set MO, or install curl to download it"
  curl -fsSL -o "$tmp/mo" "https://raw.githubusercontent.com/tests-always-included/mo/$mo_version/mo"
  [[ $(sha256 < "$tmp/mo") == "$mo_sha256" ]] || die "The downloaded mo $mo_version does not match its SHA-256"
  mo=$tmp/mo
fi

if [[ -z $templates ]]; then
  templates=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../templates/simple
  if [[ ! -d $templates ]]; then
    command -v gh >/dev/null || die 'Give --templates DIR, or install gh to download the templates'
    mkdir "$tmp/source"
    gh api repos/JuliaPackageFactory/PkgFactory.ts/tarball/main | tar -xzf - -C "$tmp/source"
    templates=$(printf '%s\n' "$tmp"/source/*/templates/simple)
  fi
fi
# planPackage sorts template paths with localeCompare('en'); the digest depends on it.
paths=(.editorconfig .gitattributes .github/workflows/CI.yml .github/workflows/TagBot.yml .gitignore
  docs/make.jl docs/Project.toml docs/src/api.md docs/src/assets/custom.css docs/src/examples.md
  docs/src/index.md LICENSE Project.toml README.md src/PKG.jl test/Project.toml test/runtests.jl)
[[ "$(cd "$templates" && find . -type f | sed 's|^\./||' | LC_ALL=C sort)" == "$(printf '%s\n' "${paths[@]}" | LC_ALL=C sort)" ]] \
  || die "The files in $templates differ from the simple template this script knows"

files=$tmp/files
for path in "${paths[@]}"; do
  target=${path/#src\/PKG.jl/src/$name.jl}
  mkdir -p "$files/$(dirname "$target")"
  # As planPackage: workflows other than CI.yml are copied as they are, and
  # .jl files get the authors as the inside of a Julia string literal.
  if [[ $path == *.yml && $path != */CI.yml ]]; then
    cp "$templates/$path" "$files/$target"
  else
    if [[ $target == *.jl ]]; then value=$licensor_jl; else value=$licensor; fi
    env -i PATH="$PATH" "${context[@]}" LICENSOR="$value" bash "$mo" --fail-not-set -- "$templates/$path" > "$files/$target" \
      || die "mo could not render $path"
  fi
  # --rawfile, not -R: jq 1.7 breaks UTF-8 characters across 4 KiB in -R input.
  jq -n --arg path "$target" --rawfile value "$files/$target" '{key: $path, value: $value}'
done | jq -s from_entries > "$tmp/files.json"

# digest = sha256(JSON.stringify({spec, uuid, files})). jq writes U+007F as
# \u007f where JavaScript writes the character itself, so turn that escape back.
digest=$(jq -nj --slurpfile spec "$tmp/spec.json" --slurpfile files "$tmp/files.json" --arg uuid "$uuid" \
  '{spec: $spec[0], uuid: $uuid, files: $files[0]} | tojson
   | gsub("(?<p>(?<!\\\\)(?:\\\\\\\\)*)\\\\u007f"; "\(.p // "")\u007f")' | sha256)
marker=.pkgfactory.json
jq -n --arg id "$id" --arg digest "$digest" --arg uuid "$uuid" --arg project "$(sha256 < "$files/Project.toml")" \
  '{version: 1, planId: $id, digest: $digest, uuid: $uuid, state: "files_committed", projectSha256: $project}' > "$files/$marker"
jq -n --arg id "$id" --arg created "$created" --arg uuid "$uuid" --arg repository "$repository" --arg digest "$digest" \
  --slurpfile spec "$tmp/spec.json" --slurpfile files "$tmp/files.json" --rawfile marker "$files/$marker" \
  '{version: 1, id: $id, createdAt: $created, spec: $spec[0], uuid: $uuid, repository: $repository,
    files: ($files[0] + {".pkgfactory.json": $marker}), digest: $digest}' > "$tmp/plan.json"

if [[ -n $plan_file ]]; then
  jq -en --slurpfile given "$plan_file" --slurpfile ours "$tmp/plan.json" '($given[0] | tojson) == ($ours[0] | tojson)' >/dev/null \
    || die 'Plan is invalid or was modified. Create a new preview.'
fi
if [[ -n $dir ]]; then
  [[ ! -e $dir ]] || die "$dir already exists"
  mkdir -p "$(dirname "$dir")"; cp -R "$files" "$dir"
fi

if [[ $command == preview ]]; then
  if [[ -n $out ]]; then
    [[ ! -e $out ]] || die "$out already exists"
    cp "$tmp/plan.json" "$out"; printf 'Saved %s to %s\n' "$id" "$out" >&2
  else
    cat "$tmp/plan.json"
  fi
  exit 0
fi

# ---------------------------------------------------------------------------
# Creation, as Factory.execute: each write runs once, in order, with no
# journal. A failure names the step and leaves the repository for inspection.
# ---------------------------------------------------------------------------
api() { gh api -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' "$@"; }
lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
root=repos/$repository

login=$(api user --jq .login)
if [[ $(lower "$login") != "$(lower "$owner")" ]]; then
  [[ $(api "user/memberships/orgs/$owner" --jq '"\(.state) \(.role)"' 2>/dev/null) == 'active admin' ]] \
    || die 'Choose your own account or an organization where you are an owner and have granted PkgFactory access.'
  create_path=orgs/$owner/repos
else
  create_path=user/repos
fi
if error=$(api "$root" --silent 2>&1); then
  die "$repository already exists. Choose a different package name. If an earlier setup left it incomplete, delete it on GitHub before creating the package again."
elif [[ $error != *'(HTTP 404)'* ]]; then
  die "Could not check GitHub. Retry before continuing. $error"
fi

stage=repository
message=$'Using PkgFactory\n\nhttps://github.com/JuliaPackageFactory/PkgFactory.ts'
default_branch=$(jq '{name: "\(.name).jl", description, private: (.visibility == "private"), auto_init: false}' "$tmp/spec.json" \
  | api -X POST "$create_path" --input - --jq .default_branch)

# The Contents API initializes the empty repository. No workflows exist yet.
stage=initialize
initial=$(jq -n --arg message "$message" --rawfile readme "$files/README.md" \
  '{message: $message, branch: "main", content: ($readme | @base64)}' \
  | api -X PUT "$root/contents/README.md" --input - --jq .commit.sha)
stage=tree
tree=$(jq --rawfile marker "$files/$marker" '{tree: (. + {".pkgfactory.json": $marker} | to_entries
  | map({path: .key, mode: "100644", type: "blob", content: .value}))}' "$tmp/files.json" \
  | api -X POST "$root/git/trees" --input - --jq .sha)
# Push CI starts only with the completion commit, once the key and secret exist.
stage=commit
commit=$(jq -n --arg message "$message"$'\n\nPrepare package files before configuring automation.\n\n[skip ci]' \
  --arg tree "$tree" --arg parent "$initial" '{message: $message, tree: $tree, parents: [$parent]}' \
  | api -X POST "$root/git/commits" --input - --jq .sha)
stage=files
api -X PATCH "$root/git/refs/heads/main" -f sha="$commit" -F force=false --silent
if [[ $default_branch != main ]]; then
  stage=settings; api -X PATCH "$root" -f default_branch=main --silent
fi
stage=topics
api -X PUT "$root/topics" -f 'names[]=julia' -f 'names[]=juliapackagefactory' --silent

stage=gh-pages
api -X POST "$root/git/refs" -f ref=refs/heads/gh-pages -f sha="$commit" --silent
# The private key never leaves $tmp (mode 700, removed on exit) except sealed
# for GitHub. DOCUMENTER_KEY is the Base64 of the OpenSSH private key file.
stage=deploy-key
ssh-keygen -q -t ed25519 -N '' -C PkgFactory -f "$tmp/key"
api -X POST "$root/keys" -f title="PkgFactory:$id" -f key="$(cat "$tmp/key.pub")" -F read_only=false --silent
stage=documenter-secret
base64 < "$tmp/key" | tr -d '\n' | gh secret set DOCUMENTER_KEY --repo "$repository"  # gh seals it (sealed box)
rm -f "$tmp/key" "$tmp/key.pub"
# GitHub may enable Pages by itself once gh-pages exists and then answers 409.
# Accept that only if the site already publishes gh-pages at /.
stage=pages
if ! pages_url=$(api -X POST "$root/pages" -f 'source[branch]=gh-pages' -f 'source[path]=/' --jq '.html_url // ""' 2>"$tmp/error"); then
  grep -q '(HTTP 409)' "$tmp/error" || { cat "$tmp/error" >&2; exit 1; }
  pages_url=$(api "$root/pages" --jq 'if .source.branch == "gh-pages" and .source.path == "/" then .html_url // "" else error("Pages publishes another source") end')
fi

# The completion commit marks the repository as configured and starts push CI once.
stage=complete
marker_sha=$(api "$root/contents/$marker?ref=main" --jq .sha)
jq '.state = "complete"' "$files/$marker" > "$tmp/complete.json"
jq -n --arg sha "$marker_sha" --rawfile content "$tmp/complete.json" \
  '{message: "Complete PkgFactory setup\n\nGenerated using https://github.com/JuliaPackageFactory/PkgFactory.ts",
    branch: "main", sha: $sha, content: ($content | @base64)}' \
  | api -X PUT "$root/contents/$marker" --input - --silent
stage=''

jq -n --arg id "$id" --arg repository "$repository" --arg pages "$pages_url" \
  '{planId: $id, repository: $repository, url: "https://github.com/\($repository)", state: "complete"}
   + (if $pages == "" then {} else {pagesUrl: $pages} end)'
