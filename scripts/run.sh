#!/usr/bin/env bash
set -euo pipefail

trap 'rc=$?; printf "ERROR: scripts/run.sh failed at line %s (exit %s)\n" "$LINENO" "$rc" >&2' ERR

cd "$(dirname "$0")/.."

ONLY_REPO=${ONLY_REPO:-}
FORCE=${FORCE:-}

[ -d .git ] || { echo "ERROR: not a git checkout repo root" >&2; exit 1; }

RELEASE_TAG=xbps-repo
IMAGE=ghcr.io/void-linux/void-buildroot-glibc:latest
if [ -z "${GITHUB_REPOSITORY:-}" ] && [ -n "${CIRCLE_PROJECT_USERNAME:-}" ] && [ -n "${CIRCLE_PROJECT_REPONAME:-}" ]; then
    GITHUB_REPOSITORY="${CIRCLE_PROJECT_USERNAME}/${CIRCLE_PROJECT_REPONAME}"
fi
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY or CIRCLE_PROJECT_USERNAME/CIRCLE_PROJECT_REPONAME must be set}"
export GITHUB_REPOSITORY
RELEASE_URL="https://github.com/${GITHUB_REPOSITORY}/releases/download/${RELEASE_TAG}"
REPO_URL=https://repo-default.voidlinux.org/current

if [ -n "${CI:-}" ] && [ -z "${XBPS_PRIVKEY:-}" ]; then
    echo "ERROR: XBPS_PRIVKEY is not set; packages cannot be signed" >&2
    exit 1
fi
if [ -n "${CI:-}" ] && [ -z "${GH_TOKEN:-}" ]; then
    echo "ERROR: GH_TOKEN is not set; gh cannot reach the GitHub API" >&2
    exit 1
fi
if [ -n "${XBPS_PRIVKEY:-}" ]; then
    umask 077
    mkdir -p work/key
    python3 - <<'PYEOF' > work/signing_key
import base64, os, re, sys

v = os.environ["XBPS_PRIVKEY"].strip()
if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
    v = v[1:-1].strip()
v = v.replace("\\n", "\n").replace("\\r", "").replace("\r", "")
if "BEGIN" in v:
    m = re.search(r"-----BEGIN ([A-Z0-9 ]+?)-----(.*?)-----END \1-----", v, re.S)
    if not m:
        sys.exit("ERROR: XBPS_PRIVKEY has a PEM header but no matching footer")
    body = re.sub(r"\s+", "", m.group(2))
    if not body:
        sys.exit("ERROR: XBPS_PRIVKEY PEM body is empty")
    sys.stdout.write("-----BEGIN %s-----\n" % m.group(1))
    for i in range(0, len(body), 64):
        sys.stdout.write(body[i:i + 64] + "\n")
    sys.stdout.write("-----END %s-----\n" % m.group(1))
else:
    compact = re.sub(r"\s+", "", v)
    try:
        data = base64.b64decode(compact, validate=True)
    except Exception as exc:
        sys.exit("ERROR: XBPS_PRIVKEY is neither PEM nor valid base64 (%s)" % exc)
    if b"BEGIN" not in data:
        sys.exit("ERROR: XBPS_PRIVKEY decodes to data that is not a PEM key")
    sys.stdout.write(data.decode("ascii"))
PYEOF
    if ! openssl rsa -in work/signing_key -passin pass: -noout >/dev/null 2>work/openssl.err; then
        sed 's/^/  /' work/openssl.err >&2
        echo "ERROR: XBPS_PRIVKEY is not a usable unencrypted RSA private key (store PEM or base64 PEM)" >&2
        exit 1
    fi
    openssl rsa -in work/signing_key -pubout -out work/key/pubkey.pem 2>/dev/null
    fp=$(ssh-keygen -y -f work/signing_key | python3 -c 'import base64,hashlib,sys; b=base64.b64decode(sys.stdin.read().split()[1]); print(":".join("%02x"%x for x in hashlib.md5(b).digest()))')
    python3 - "$fp" <<'PYEOF'
import plistlib, sys
pem = open("work/key/pubkey.pem", "rb").read()
plistlib.dump({"public-key": pem}, open("work/key/%s.plist" % sys.argv[1], "wb"), fmt=plistlib.FMT_XML)
PYEOF
fi

check_url() {
    local code attempt
    for attempt in 1 2 3 4 5 6; do
        code=$(curl -sL -r 0-0 -o /dev/null -w '%{http_code}' --retry 3 --retry-delay 2 "$1")
        if [ "$code" = 200 ] || [ "$code" = 206 ]; then
            return 0
        fi
        if [ "$attempt" -lt 6 ]; then
            sleep 10
        fi
    done
    echo "ERROR: $1 not served (http_code=$code)" >&2
    return 1
}

# Wait until the published repodata is byte-identical to the one just uploaded.
# A 200 alone is not proof: clobbered assets may still be served from a stale edge copy.
wait_repodata_fresh() {
    local local_file=$1 url=$2 want got attempt
    want=$(sha256sum "$local_file" | cut -d' ' -f1)
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        got=$(curl -fsSL "$url" 2>/dev/null | sha256sum | cut -d' ' -f1)
        if [ "$got" = "$want" ]; then
            return 0
        fi
        if [ "$attempt" -lt 10 ]; then
            sleep 12
        fi
    done
    echo "ERROR: $url stale after $attempt attempts (served ${got:0:12}, expected ${want:0:12})" >&2
    return 1
}

deb_version() {
    local f=$1 ctl tmpd ver
    tmpd=$(mktemp -d) || return 1
    ctl=$(ar t "$f" 2>/dev/null | sed -n '/^control\.tar/{p;q;}') || { rm -rf "$tmpd"; return 1; }
    case "$ctl" in
        control.tar.xz) ar p "$f" "$ctl" | tar -xJf - -C "$tmpd" || { rm -rf "$tmpd"; return 1; } ;;
        control.tar.gz) ar p "$f" "$ctl" | tar -zxf - -C "$tmpd" || { rm -rf "$tmpd"; return 1; } ;;
        control.tar.zst) ar p "$f" "$ctl" | tar --zstd -xf - -C "$tmpd" || { rm -rf "$tmpd"; return 1; } ;;
        control.tar.bz2) ar p "$f" "$ctl" | tar -xjf - -C "$tmpd" || { rm -rf "$tmpd"; return 1; } ;;
        control.tar) ar p "$f" "$ctl" | tar -xf - -C "$tmpd" || { rm -rf "$tmpd"; return 1; } ;;
        *) rm -rf "$tmpd"; return 1 ;;
    esac
    ver=$(sed -n 's/^Version:[ \t]*//p' "$tmpd/control" 2>/dev/null | head -n 1)
    rm -rf "$tmpd"
    [ -n "$ver" ] || return 1
    printf '%s\n' "$ver"
}

rollback_repodata() {
    local backup=$1
    if [ -s "$backup" ]; then
        echo "WARN: rolling back $RELEASE_TAG/x86_64-repodata after post-publish verification failure" >&2
        gh release upload "$RELEASE_TAG" "$backup" --clobber >&2 || \
            echo "ERROR: failed to roll back $RELEASE_TAG/x86_64-repodata" >&2
    fi
}

verify_dry_run() {
    local repo_arg=$1 pkg=$2 extra_mount=${3:-}
    local -a mounts=()
    if [ -f work/signing_key ]; then
        mounts+=(-v "$PWD/work/key:/key:ro")
    fi
    if [ -n "$extra_mount" ]; then
        mounts+=(-v "$extra_mount")
    fi
    docker run --rm "${mounts[@]}" "$IMAGE" sh -c '
        set -eu
        if [ -d /key ]; then cp /key/*.plist /var/db/xbps/keys/; fi
        xbps-install --repository="$1" -R "$2" -S
        xbps-install --repository="$1" -R "$2" --dry-run "$3"
    ' _ "$repo_arg" "$REPO_URL" "$pkg"
}

# Select the newest matching package stanza from an APT Packages index file.
# Prints "<filename>\t<version>\t<sha256>" for the highest Debian version whose
# Filename basename matches glob.
apt_latest_entry() {
    local index_file=$1 glob=$2
    python3 - "$index_file" "$glob" <<'PYEOF'
import fnmatch, os, re, sys

index_path, pattern = sys.argv[1], sys.argv[2]

def split_epoch(ver):
    if ":" in ver:
        ep, rest = ver.split(":", 1)
        if ep.isdigit():
            return int(ep), rest
    return 0, ver

def split_rev(ver):
    if "-" in ver:
        return ver.rsplit("-", 1)
    return ver, "0"

def cmp_part(a, b):
    def order(ch):
        if ch == "~":
            return -1
        if ch == "":
            return 0
        if ch.isalpha():
            return ord(ch)
        return ord(ch) + 256

    i = j = 0
    na, nb = len(a), len(b)
    while i < na or j < nb:
        while (i < na and not a[i].isdigit()) or (j < nb and not b[j].isdigit()):
            ca = a[i] if i < na else ""
            cb = b[j] if j < nb else ""
            oa, ob = order(ca), order(cb)
            if oa != ob:
                return -1 if oa < ob else 1
            if i < na:
                i += 1
            if j < nb:
                j += 1
        si = i
        while i < na and a[i].isdigit():
            i += 1
        sj = j
        while j < nb and b[j].isdigit():
            j += 1
        va = int(a[si:i]) if i > si else 0
        vb = int(b[sj:j]) if j > sj else 0
        if va != vb:
            return -1 if va < vb else 1
    return 0

def cmp_deb_ver(v1, v2):
    e1, r1 = split_epoch(v1)
    e2, r2 = split_epoch(v2)
    if e1 != e2:
        return -1 if e1 < e2 else 1
    u1, d1 = split_rev(r1)
    u2, d2 = split_rev(r2)
    c = cmp_part(u1, u2)
    if c != 0:
        return c
    return cmp_part(d1, d2)

text = open(index_path, "r", encoding="utf-8", errors="replace").read()
text = text.replace("\r\n", "\n").replace("\r", "\n")

best = None
for block in re.split(r"\n\s*\n", text):
    fields = {}
    last_key = None
    for line in block.split("\n"):
        if not line:
            continue
        if line[0] in (" ", "\t"):
            continue
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        last_key = k.strip().lower()
        fields[last_key] = v.strip()
    fn = fields.get("filename", "")
    ver = fields.get("version", "")
    sha = fields.get("sha256", "")
    if not fn or not ver:
        continue
    if fn.startswith("/") or ".." in fn.split("/"):
        continue
    if not fnmatch.fnmatchcase(os.path.basename(fn), pattern):
        continue
    if sha and not re.fullmatch(r"[0-9a-fA-F]{64}", sha):
        sys.exit(f"ERROR: invalid SHA256 value '{sha}' for {fn}")
    if best is None or cmp_deb_ver(ver, best[1]) > 0:
        best = (fn, ver, sha.lower())

if best is None:
    sys.exit(1)

print("\t".join(best))
PYEOF
}

convert_one() {
    local repo=$1 glob=$2
    shift 2
    local tag dir statefile tmpdeb html dbf pkn pkv pkgver expected attempt release_assets aid aname
    local apt_base apt_index_tmp apt_plain_tmp apt_entry apt_filename apt_version apt_sha256
    local -a deb_files

    case "$repo" in
        https://*.deb|http://*.deb)
            statefile="state/${repo//\//_}.txt"
            tmpdeb=$(mktemp) || return 1
            curl --retry 3 -fsSL -o "$tmpdeb" "$repo" || { rm -f "$tmpdeb"; return 1; }
            tag=$(deb_version "$tmpdeb") || { rm -f "$tmpdeb"; echo "::error::cannot read Version from control data in $repo" >&2; return 1; }
            if [ "$FORCE" != true ] && [ -f "$statefile" ] && [ "$(cat "$statefile")" = "$tag" ]; then
                rm -f "$tmpdeb"
                echo "skip $repo@$tag"
                return 0
            fi
            ;;
        https://*/Packages|http://*/Packages|https://*/Packages.gz|http://*/Packages.gz|https://*/Packages.xz|http://*/Packages.xz)
            statefile="state/${repo//\//_}.txt"
            apt_base=${repo%%/dists/*}
            if [ "$apt_base" = "$repo" ] || [ -z "$apt_base" ]; then
                echo "::error::cannot derive APT repository base URL from '$repo' (expected .../dists/.../Packages*)" >&2
                return 1
            fi
            apt_index_tmp=$(mktemp) || return 1
            apt_plain_tmp=$(mktemp) || { rm -f "$apt_index_tmp"; return 1; }
            if ! curl --retry 3 -fsSL -o "$apt_index_tmp" "$repo"; then
                rm -f "$apt_index_tmp" "$apt_plain_tmp"
                return 1
            fi
            case "$repo" in
                *.gz) gzip -dc "$apt_index_tmp" > "$apt_plain_tmp" || { rm -f "$apt_index_tmp" "$apt_plain_tmp"; return 1; } ;;
                *.xz) xz -dc "$apt_index_tmp" > "$apt_plain_tmp" || { rm -f "$apt_index_tmp" "$apt_plain_tmp"; return 1; } ;;
                *) mv "$apt_index_tmp" "$apt_plain_tmp" || { rm -f "$apt_index_tmp" "$apt_plain_tmp"; return 1; } ;;
            esac
            rm -f "$apt_index_tmp"
            if ! apt_entry=$(apt_latest_entry "$apt_plain_tmp" "$glob"); then
                rm -f "$apt_plain_tmp"
                echo "::error::glob '$glob' matched nothing in $repo" >&2
                return 1
            fi
            rm -f "$apt_plain_tmp"
            IFS=$'\t' read -r apt_filename apt_version apt_sha256 <<< "$apt_entry"
            tag=${apt_filename##*/}
            ;;
        https://*|http://*)
            statefile="state/${repo//\//_}.txt"
            html=$(curl --retry 3 -fsSL "$repo") || return 1
            tag=$(printf '%s\n' "$html" | grep -o 'href="[^"]*"' | sed 's/^href="//;s/"$//;s|.*/||' \
                | while IFS= read -r n; do case "$n" in $glob) printf '%s\n' "$n";; esac; done \
                | sort -V | tail -n1)
            if [ -z "$tag" ]; then
                echo "::error::glob '$glob' matched nothing in $repo"
                return 1
            fi
            ;;
        *)
            statefile="state/$repo.txt"
            tag=$(gh api "repos/$repo/releases/latest" --jq .tag_name) || return 1
            ;;
    esac

    if [ "$FORCE" != true ] && [ -f "$statefile" ] && [ "$(cat "$statefile")" = "$tag" ]; then
        echo "skip $repo@$tag"
        return 0
    fi

    dir="work/${repo//\//__}"
    case "$repo" in
        https://*|http://*) dir="work/${repo//[\/:]/_}";;
    esac
    rm -rf "$dir" || return 1
    mkdir -p "$dir/debs" || return 1

    case "$repo" in
        https://*.deb|http://*.deb)
            mv "$tmpdeb" "$dir/debs/${repo##*/}" || return 1
            deb_files=("$dir/debs/${repo##*/}")
            ;;
        https://*/Packages|http://*/Packages|https://*/Packages.gz|http://*/Packages.gz|https://*/Packages.xz|http://*/Packages.xz)
            curl --retry 3 -fsSL -o "$dir/debs/$tag" "${apt_base}/${apt_filename}" || return 1
            if [ -n "$apt_sha256" ]; then
                printf '%s  %s\n' "$apt_sha256" "$dir/debs/$tag" | sha256sum -c - || return 1
            fi
            deb_files=("$dir/debs/$tag")
            ;;
        https://*|http://*)
            curl --retry 3 -fsSL -o "$dir/debs/$tag" "$repo$tag" || return 1
            deb_files=("$dir/debs/$tag")
            ;;
        *)
            if ! gh release download -R "$repo" "$tag" -p "$glob" -D "$dir/debs"; then
                echo "::error::failed to download '$glob' in $repo@$tag; assets: $(gh api "repos/$repo/releases/tags/$tag" --jq '.assets[].name' 2>/dev/null | tr '\n' ' ')" >&2
                return 1
            fi
            shopt -s nullglob
            deb_files=("$dir"/debs/*.deb)
            shopt -u nullglob
            if [ ${#deb_files[@]} -eq 0 ]; then
                echo "::error::glob '$glob' matched nothing in $repo@$tag; assets: $(gh api "repos/$repo/releases/tags/$tag" --jq '.assets[].name' 2>/dev/null | tr '\n' ' ')"
                return 1
            fi
            ;;
    esac

    mkdir -p "$dir/pkgroot/binpkgs" "$dir/backup" || return 1
    if [ -s work/repodata.last ]; then
        cp work/repodata.last "$dir/pkgroot/binpkgs/x86_64-repodata" || return 1
        cp work/repodata.last "$dir/backup/x86_64-repodata" || return 1
    elif curl --retry 3 -fsSL -o "$dir/pkgroot/binpkgs/x86_64-repodata" "$RELEASE_URL/x86_64-repodata"; then
        cp "$dir/pkgroot/binpkgs/x86_64-repodata" "$dir/backup/x86_64-repodata" || return 1
    else
        rm -f "$dir/pkgroot/binpkgs/x86_64-repodata"
    fi

    # Conversion runs without the signing key so unverified .deb inputs and xdeb never see XBPS_PRIVKEY.
    docker run --rm \
        -v "$PWD/$dir/debs:/in:ro" \
        -v "$PWD/$dir/pkgroot:/pkgroot" \
        -v "$PWD/scripts:/ci:ro" \
        "$IMAGE" /ci/convert.sh /in /pkgroot "$@" || return 1

    if [ ! -s "$dir/pkgroot/manifest" ]; then
        echo "ERROR: conversion manifest missing for $repo" >&2
        return 1
    fi

    if [ -f work/signing_key ]; then
        docker run --rm \
            -v "$PWD/$dir/pkgroot/binpkgs:/binpkgs" \
            -v "$PWD/work/signing_key:/signing_key:ro" \
            "$IMAGE" sh -c '
                set -eu
                xbps-rindex --sign --privkey /signing_key --signedby "bagaskara815 <bagaskara815@gmail.com>" /binpkgs
                xbps-rindex --sign-pkg --privkey /signing_key /binpkgs/*.xbps
            ' || return 1
    fi

    # Verify repodata, signatures, and dependency resolution locally before touching the live release.
    while IFS=$'\t' read -r dbf pkn pkv; do
        case "$pkn" in
            ""|[!A-Za-z0-9]*|*[!A-Za-z0-9+._-]*)
                echo "ERROR: invalid package name '$pkn' in manifest for $repo" >&2
                return 1
                ;;
        esac
        pkgver=$(docker run --rm -v "$PWD/$dir/pkgroot:/pkgroot:ro" "$IMAGE" \
            xbps-query --repository=/pkgroot/binpkgs -p pkgver "$pkn") || return 1
        if [ "$pkgver" != "$pkv" ]; then
            echo "ERROR: repodata has $pkgver for $pkn, expected $pkv" >&2
            return 1
        fi
        expected="${pkv}.x86_64.xbps"
        [ -f "$dir/pkgroot/binpkgs/$expected" ] || { echo "ERROR: produced $dbf != $expected" >&2; return 1; }
        if [ -f work/signing_key ] && [ ! -f "$dir/pkgroot/binpkgs/${expected}.sig2" ]; then
            echo "ERROR: signature ${expected}.sig2 missing for $dbf" >&2
            return 1
        fi
        verify_dry_run /pkgroot/binpkgs "$pkn" "$PWD/$dir/pkgroot:/pkgroot:ro" || return 1
    done < "$dir/pkgroot/manifest"

    gh release view "$RELEASE_TAG" >/dev/null 2>&1 || \
        gh release create "$RELEASE_TAG" --title "xbps repository" \
            --notes "Auto-converted .xbps packages, RSA-signed. Install: xbps-install -S -R ${RELEASE_URL} <pkg> (answer Y to import the signing key)" || return 1
    gh release edit "$RELEASE_TAG" --draft=false || return 1
    if ! gh release upload "$RELEASE_TAG" "$dir"/pkgroot/binpkgs/*.xbps "$dir"/pkgroot/binpkgs/*.xbps.sig2 "$dir/pkgroot/binpkgs/x86_64-repodata" --clobber; then
        rollback_repodata "$dir/backup/x86_64-repodata"
        return 1
    fi

    if ! wait_repodata_fresh "$dir/pkgroot/binpkgs/x86_64-repodata" "$RELEASE_URL/x86_64-repodata"; then
        rollback_repodata "$dir/backup/x86_64-repodata"
        return 1
    fi

    while IFS=$'\t' read -r dbf pkn pkv; do
        expected="${pkv}.x86_64.xbps"
        if ! check_url "$RELEASE_URL/$expected"; then
            echo "ERROR: $expected not served" >&2
            rollback_repodata "$dir/backup/x86_64-repodata"
            return 1
        fi
        if ! check_url "$RELEASE_URL/${expected}.sig2"; then
            echo "ERROR: ${expected}.sig2 not served" >&2
            rollback_repodata "$dir/backup/x86_64-repodata"
            return 1
        fi
        attempt=0
        until verify_dry_run "$RELEASE_URL" "$pkn"; do
            attempt=$((attempt + 1))
            if [ "$attempt" -ge 6 ]; then
                echo "ERROR: dry-run verification failed for $pkn after $attempt attempts" >&2
                rollback_repodata "$dir/backup/x86_64-repodata"
                return 1
            fi
            sleep 30
        done
    done < "$dir/pkgroot/manifest"

    release_assets=$(gh api "repos/$GITHUB_REPOSITORY/releases/tags/$RELEASE_TAG" --jq '.assets[] | "\(.id)\t\(.name)"') || {
        echo "::warning::failed to list assets for obsolete cleanup" >&2
        release_assets=""
    }
    while IFS=$'\t' read -r dbf pkn pkv; do
        expected="${pkv}.x86_64.xbps"
        while IFS=$'\t' read -r aid aname; do
            [ -n "$aid" ] || continue
            [[ "${aname#"$pkn"-}" != "$aname" && "${aname#"$pkn"-}" =~ ^[^-]+_[0-9]+\.x86_64\.xbps(\.sig2)?$ ]] || continue
            case "$aname" in
                "$expected"|"${expected}.sig2") continue ;;
            esac
            echo "deleting obsolete asset $aname"
            gh api --method DELETE "repos/$GITHUB_REPOSITORY/releases/assets/$aid" >/dev/null || \
                echo "::warning::failed to delete obsolete asset $aname" >&2
        done <<< "$release_assets"
    done < "$dir/pkgroot/manifest"

    cp "$dir/pkgroot/binpkgs/x86_64-repodata" work/repodata.last || return 1

    mkdir -p "$(dirname "$statefile")" || return 1
    printf '%s\n' "$tag" > "$statefile" || return 1
    converted_here=true
    return 0
}

failures=0
any_converted=false
matched_any=false
while IFS='|' read -r repo glob extra || [ -n "$repo" ]; do
    case "$repo" in ''|'#'*) continue;; esac
    if [ -n "$ONLY_REPO" ] && [ "$repo" != "$ONLY_REPO" ]; then continue; fi
    matched_any=true
    if [ -z "$glob" ]; then
        echo "::error::watchlist entry '$repo' missing glob field"
        failures=$((failures + 1))
        continue
    fi
    converted_here=false
    if convert_one "$repo" "$glob" $extra; then
        if [ "$converted_here" = true ]; then any_converted=true; fi
    else
        echo "::error::conversion failed: $repo"
        failures=$((failures + 1))
    fi
done < watchlist.txt

if [ "$matched_any" = false ]; then
    if [ -n "$ONLY_REPO" ]; then
        echo "::error::ONLY_REPO '$ONLY_REPO' not found in watchlist"
    else
        echo "::error::watchlist has no usable entries"
    fi
    exit 1
fi

if [ -d state ]; then
    git add -A state
    if ! git diff --cached --quiet; then
        git config user.name  "bagaskara815"
        git config user.email "bagaskara815@gmail.com"
        git commit -m "state: record converted release tags"
        if [ -n "${CI:-}" ]; then git push origin "HEAD:${CIRCLE_BRANCH:-master}"; fi
    fi
fi

if [ "$any_converted" = true ]; then
    mkdir -p work
    touch work/converted
fi
[ "$failures" -eq 0 ] || exit 1
