#!/bin/bash
# Checks the static site in site/ before GitHub Pages publishes it. Fails (exit 1), naming the file and line, when:
# - an .html or .css file has <script, @import, a javascript: URL, an inline event handler (on...=, also after / or
#   a quote), an external url(...), image-set(, <base, a meta refresh, an embedding tag (<object, <embed, <iframe,
#   <frame, <svg) or a src/srcset/poster/href to plain http:;
# - a src/srcset/poster (any srcset entry) or a <link href> points to an absolute URL (https:, //, any scheme in
#   srcset): images, styles and fonts are local, only plain <a href="https://..."> links may leave the site;
# - a relative src/srcset/poster/href/url(...) target does not exist under site/ (or leaves it), or a path starts
#   with /;
# - src/srcset/poster/href values are not in double quotes, or a <link> tag spans lines (the checks read one line);
# - site/index.html and site/ru/index.html do not have the same id="..." values in the same order;
# - a page lacks <html lang="en"> / <html lang="ru">, <meta name="viewport" or a visible <a href> to the other
#   language (a <link rel="alternate"> does not count).
# Usage: scripts/check-site.sh             check site/
#        scripts/check-site.sh --self-test  check the checker on temporary fixtures, one violation per rule
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2

failures=0

fail() {
    echo "FAIL $1: $2"
    failures=$((failures + 1))
}

# flag_lines FILE LABEL REGEX MESSAGE: one failure per line of FILE matching the case-insensitive extended REGEX.
flag_lines() {
    local file=$1 label=$2 regex=$3 message=$4 n
    while IFS=: read -r n _; do
        fail "$label:$n" "$message"
    done < <(grep -niE -- "$regex" "$file")
}

# check_target ROOT FILE LABEL LINE VALUE: VALUE is a src/href/url() from FILE; a relative one must name a file
# under ROOT. URLs with a scheme, //host URLs and same-page #fragments are not files and are skipped here.
check_target() {
    local root=$1 file=$2 label=$3 line=$4 value=$5 path target dir real_root
    if [[ -z "$value" ]]; then
        fail "$label:$line" "empty link target"
        return
    fi
    if [[ "$value" == "#"* || "$value" == "//"* || "$value" =~ ^[A-Za-z][A-Za-z0-9+.-]*: ]]; then
        return
    fi
    path=${value%%#*}
    path=${path%%\?*}
    if [[ "$path" == /* ]]; then
        fail "$label:$line" "\"$value\" starts at the domain root; use a path relative to the page"
        return
    fi
    target="$(dirname "$file")/$path"
    if [[ -d "$target" ]]; then
        target="${target%/}/index.html"
    fi
    real_root=$(cd "$root" && pwd -P)
    dir=$(cd "$(dirname "$target")" 2>/dev/null && pwd -P) || dir=""
    if [[ ! -f "$target" || -z "$dir" || ( "$dir" != "$real_root" && "$dir" != "$real_root"/* ) ]]; then
        fail "$label:$line" "\"$value\" does not exist under site/"
    fi
}

# check_file ROOT FILE: the text rules and the relative targets of one .html or .css file.
check_file() {
    local root=$1 file=$2 label n match value candidate
    label="site/${file#"$root"/}"
    flag_lines "$file" "$label" '<script' "<script> is not allowed: the site has no JavaScript"
    flag_lines "$file" "$label" 'javascript:' "javascript: URLs are not allowed"
    flag_lines "$file" "$label" '@import' "@import is not allowed"
    flag_lines "$file" "$label" 'image-set\(' "image-set() is not allowed: use url() with a local file"
    flag_lines "$file" "$label" '<base([[:space:]>/]|$)' "<base> is not allowed: it redirects every relative link"
    flag_lines "$file" "$label" 'http-equiv[[:space:]]*=[[:space:]]*["'"'"']?[[:space:]]*refresh' \
        "meta refresh is not allowed"
    flag_lines "$file" "$label" '<(object|embed|iframe|frame|svg)([[:space:]>/]|$)' \
        "embedded objects, frames and inline SVG are not allowed"
    flag_lines "$file" "$label" 'url\([[:space:]]*["'"'"']?[[:space:]]*(https?:|//)' \
        "url() must point to a local file"
    flag_lines "$file" "$label" '(^|[[:space:]/"'"'"'])on[a-z]+[[:space:]]*=' "inline event handlers are not allowed"
    flag_lines "$file" "$label" '(src|srcset|poster|href)[[:space:]]*=[[:space:]]*["'"'"']?[[:space:]]*http:' \
        "plain http: is not allowed"
    flag_lines "$file" "$label" '(^|[^a-z-])(src|srcset|poster)[[:space:]]*=[[:space:]]*["'"'"']?[[:space:]]*(https:|//)' \
        "external resource: images, styles and fonts must be local"
    flag_lines "$file" "$label" '<link[^>]*[[:space:]]href[[:space:]]*=[[:space:]]*["'"'"']?[[:space:]]*(https:|//)' \
        "external stylesheet or icon: <link href> must be local"
    flag_lines "$file" "$label" '(^|[^a-z-])(src|srcset|poster|href)[[:space:]]*=[[:space:]]*([^"[:space:]]|$)' \
        "src, srcset, poster and href values must be in double quotes"
    while IFS=: read -r n _; do
        fail "$label:$n" "<link> must open and close on one line"
    done < <(grep -niE '<link' "$file" | grep -viE '<link[^>]*>')

    while IFS=: read -r n match; do
        value=${match#*\"}
        value=${value%\"}
        if [[ "$match" =~ ^[^=]*[Ss][Rr][Cc][Ss][Ee][Tt] ]]; then
            # srcset="a.png 1x, b.png 2x": every candidate is an image the page loads, so each must be local.
            while IFS= read -r candidate; do
                candidate=${candidate#"${candidate%%[![:space:]]*}"}
                candidate=${candidate%%[[:space:]]*}
                if [[ "$candidate" == "//"* || "$candidate" =~ ^[A-Za-z][A-Za-z0-9+.-]*: ]]; then
                    fail "$label:$n" "external resource: images, styles and fonts must be local (srcset \"$candidate\")"
                    continue
                fi
                check_target "$root" "$file" "$label" "$n" "$candidate"
            done < <(printf '%s\n' "$value" | tr ',' '\n')
        else
            check_target "$root" "$file" "$label" "$n" "$value"
        fi
    done < <(grep -noiE '(^|[^a-z-])(src|srcset|poster|href)[[:space:]]*=[[:space:]]*"[^"]*"' "$file")

    while IFS=: read -r n match; do
        value=${match#url(}
        value=${value#"${value%%[![:space:]]*}"}
        value=${value#[\"\']}
        check_target "$root" "$file" "$label" "$n" "$value"
    done < <(grep -noiE 'url\([[:space:]]*["'"'"']?[^)"'"'"'[:space:]]*' "$file")
}

# check_page FILE LABEL LANG OTHER_LINK_REGEX: language, viewport and the link to the other language.
check_page() {
    local file=$1 label=$2 lang=$3 other=$4
    grep -qF "<html lang=\"$lang\">" "$file" || fail "$label" "no <html lang=\"$lang\">"
    grep -qF '<meta name="viewport"' "$file" || fail "$label" "no <meta name=\"viewport\">"
    grep -qE "<a[[:space:]][^>]*href=\"$other\"" "$file" || fail "$label" "no link to the other language"
}

# check_ids EN RU: both pages carry the same id values in the same order.
check_ids() {
    local en=$1 ru=$2 n match i
    local en_ids=() ru_ids=() ru_lines=()
    while IFS=: read -r n match; do
        en_ids+=("${match#*id=}")
    done < <(grep -noE '[[:space:]]id="[^"]*"' "$en")
    while IFS=: read -r n match; do
        ru_ids+=("${match#*id=}")
        ru_lines+=("$n")
    done < <(grep -noE '[[:space:]]id="[^"]*"' "$ru")
    for ((i = 0; i < ${#en_ids[@]} || i < ${#ru_ids[@]}; i++)); do
        if [[ "${en_ids[i]-}" != "${ru_ids[i]-}" ]]; then
            fail "site/ru/index.html:${ru_lines[i]-end}" \
                "id number $((i + 1)) is ${ru_ids[i]-missing}, site/index.html has ${en_ids[i]-none}"
            return
        fi
    done
}

# check_site ROOT: all rules on the site at ROOT. Returns 0 when clean.
check_site() {
    local root=$1 file count=0
    failures=0
    if [[ ! -d "$root" ]]; then
        fail "site/" "not found"
        return 1
    fi
    while IFS= read -r file; do
        count=$((count + 1))
        check_file "$root" "$file"
    done < <(find "$root" -type f \( -name '*.html' -o -name '*.css' \) | sort)
    if [[ -f "$root/index.html" ]]; then
        check_page "$root/index.html" "site/index.html" en 'ru/(index\.html)?'
    else
        fail "site/index.html" "not found"
    fi
    if [[ -f "$root/ru/index.html" ]]; then
        check_page "$root/ru/index.html" "site/ru/index.html" ru '\.\./(index\.html)?'
    else
        fail "site/ru/index.html" "not found"
    fi
    if [[ -f "$root/index.html" && -f "$root/ru/index.html" ]]; then
        check_ids "$root/index.html" "$root/ru/index.html"
    fi
    if ((failures > 0)); then
        echo "check-site: $failures problem(s)"
        return 1
    fi
    echo "check-site: OK ($count files)"
}

# --- self-test -------------------------------------------------------------------------------------------------

write_fixture() {
    local root=$1
    mkdir -p "$root/ru" "$root/images"
    : >"$root/images/shot.png"
    : >"$root/images/shot-dark.png"
    cat >"$root/style.css" <<'EOF'
body { font-family: -apple-system, sans-serif; }
.hero { background: url("images/shot.png"); }
EOF
    cat >"$root/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="stylesheet" href="style.css">
</head>
<body>
<header id="hero"><a href="ru/">Русский</a> <a href="#finds">Finds</a></header>
<picture><source srcset="images/shot-dark.png" media="(prefers-color-scheme: dark)"><img src="images/shot.png" alt=""></picture>
<section id="finds"><a href="https://github.com/Arshev/dustpan">GitHub</a></section>
</body>
</html>
EOF
    cat >"$root/ru/index.html" <<'EOF'
<!doctype html>
<html lang="ru">
<head>
<meta name="viewport" content="width=device-width, initial-scale=1">
<link rel="stylesheet" href="../style.css">
</head>
<body>
<header id="hero"><a href="../">English</a></header>
<picture><source srcset="../images/shot-dark.png" media="(prefers-color-scheme: dark)"><img src="../images/shot.png" alt=""></picture>
<section id="finds"><a href="https://github.com/Arshev/dustpan">GitHub</a></section>
</body>
</html>
EOF
}

self_test() {
    local tmp root out status cases=0 bad=0
    tmp=$(mktemp -d)
    # shellcheck disable=SC2064 # expand now: tmp is local
    trap "rm -rf '$tmp'" EXIT
    root="$tmp/site"

    # run_case NAME FILE OLD NEW EXPECT: replace the first OLD with NEW in the clean fixture's FILE, then the check
    # must fail and its output must contain EXPECT (file, line and rule).
    run_case() {
        local name=$1 file=$2 old=$3 new=$4 expect=$5
        cases=$((cases + 1))
        rm -rf "$root"
        write_fixture "$root"
        cp "$root/$file" "$tmp/before"
        OLD=$old NEW=$new perl -0pi -e 's/\Q$ENV{OLD}\E/$ENV{NEW}/' "$root/$file"
        if cmp -s "$root/$file" "$tmp/before"; then
            echo "self-test FAIL [$name]: the mutation did not apply"
            bad=$((bad + 1))
            return
        fi
        out=$(check_site "$root")
        status=$?
        if [[ $status -eq 0 ]]; then
            echo "self-test FAIL [$name]: the check passed"
            bad=$((bad + 1))
        elif [[ "$out" != *"$expect"* ]]; then
            echo "self-test FAIL [$name]: expected \"$expect\" in:"
            echo "$out"
            bad=$((bad + 1))
        else
            echo "self-test ok   [$name]"
        fi
    }

    write_fixture "$root"
    cases=$((cases + 1))
    if out=$(check_site "$root"); then
        echo "self-test ok   [clean pair passes]"
    else
        echo "self-test FAIL [clean pair passes]:"
        echo "$out"
        bad=$((bad + 1))
    fi

    run_case "script tag" index.html '<body>' '<body><script>x()</script>' \
        'site/index.html:7: <script>'
    run_case "javascript: URL" index.html 'href="#finds"' 'href="javascript:alert(1)"' \
        'site/index.html:8: javascript:'
    run_case "@import in css" style.css 'body {' '@import "x.css"; body {' 'site/style.css:1: @import'
    run_case "url(http in css" style.css 'url("images/shot.png")' 'url(http://example.com/a.png)' \
        'site/style.css:2: url() must point to a local file'
    run_case "url(https in css" style.css 'url("images/shot.png")' 'url("https://example.com/a.png")' \
        'site/style.css:2: url() must point to a local file'
    run_case "inline handler" ru/index.html '<header id="hero">' '<header id="hero" onclick="x()">' \
        'site/ru/index.html:8: inline event handlers'
    run_case "href to http:" index.html 'href="https://github.com' 'href="http://github.com' \
        'site/index.html:10: plain http:'
    run_case "src to http:" index.html 'src="images/shot.png"' 'src="http://example.com/a.png"' \
        'site/index.html:9: plain http:'
    run_case "img src to https:" index.html 'src="images/shot.png"' 'src="https://example.com/a.png"' \
        'site/index.html:9: external resource'
    run_case "srcset to https:" ru/index.html 'srcset="../images/shot-dark.png"' \
        'srcset="https://example.com/a.png"' 'site/ru/index.html:9: external resource'
    run_case "external later srcset entry" ru/index.html 'srcset="../images/shot-dark.png"' \
        'srcset="../images/shot-dark.png 1x, https://cdn.example.com/a.png 2x"' \
        'site/ru/index.html:9: external resource: images, styles and fonts must be local (srcset "https://cdn.example.com/a.png")'
    run_case "protocol-relative later srcset entry" index.html 'srcset="images/shot-dark.png"' \
        'srcset="images/shot-dark.png 1x, //cdn.example.com/a.png 2x"' \
        'site/index.html:9: external resource: images, styles and fonts must be local (srcset "//cdn.example.com/a.png")'
    run_case "poster to https:" index.html '<section id="finds">' \
        '<video poster="https://example.com/p.png"></video><section id="finds">' 'site/index.html:10: external resource'
    run_case "missing poster image" index.html '<section id="finds">' \
        '<video poster="images/nope.png"></video><section id="finds">' 'site/index.html:10: "images/nope.png" does not exist'
    run_case "base href" index.html '<head>' '<head><base href="https://example.com/">' \
        'site/index.html:3: <base> is not allowed'
    run_case "meta refresh" index.html '<head>' '<head><meta http-equiv="refresh" content="0; url=https://example.com/">' \
        'site/index.html:3: meta refresh is not allowed'
    run_case "handler after slash" index.html '<img src="images/shot.png"' '<img/onerror="x()" src="images/shot.png"' \
        'site/index.html:9: inline event handlers'
    run_case "handler after quote" index.html 'alt="">' 'alt=""onerror="x()">' 'site/index.html:9: inline event handlers'
    run_case "object tag" index.html '<section id="finds">' \
        '<object data="https://example.com/x.pdf"></object><section id="finds">' 'site/index.html:10: embedded objects'
    run_case "iframe tag" ru/index.html '<section id="finds">' \
        '<iframe title="x"></iframe><section id="finds">' 'site/ru/index.html:10: embedded objects'
    run_case "svg image href" index.html '<section id="finds">' \
        '<svg><image href="https://example.com/a.png"/></svg><section id="finds">' 'site/index.html:10: embedded objects'
    run_case "image-set in css" style.css 'background: url("images/shot.png")' \
        'background: image-set("https://example.com/a.png" 1x)' 'site/style.css:2: image-set() is not allowed'
    run_case "protocol-relative src" index.html 'src="images/shot.png"' 'src="//cdn.example.com/a.png"' \
        'site/index.html:9: external resource'
    run_case "link href to https:" index.html 'href="style.css"' 'href="https://fonts.example.com/f.css"' \
        'site/index.html:5: external stylesheet'
    run_case "unquoted src" index.html 'src="images/shot.png"' 'src=images/shot.png' \
        'site/index.html:9: src, srcset, poster and href values must be in double quotes'
    run_case "link split over lines" index.html '<link rel="stylesheet" href="style.css">' \
        $'<link rel="stylesheet"\nhref="style.css">' 'site/index.html:5: <link> must open and close'
    run_case "missing image" index.html 'src="images/shot.png"' 'src="images/nope.png"' \
        'site/index.html:9: "images/nope.png" does not exist'
    run_case "missing srcset image" ru/index.html 'srcset="../images/shot-dark.png"' \
        'srcset="../images/nope.png 1x, ../images/shot.png 2x"' 'site/ru/index.html:9: "../images/nope.png" does not exist'
    run_case "missing stylesheet" ru/index.html 'href="../style.css"' 'href="../nope.css"' \
        'site/ru/index.html:5: "../nope.css" does not exist'
    run_case "missing css url()" style.css 'url("images/shot.png")' 'url("images/nope.png")' \
        'site/style.css:2: "images/nope.png" does not exist'
    run_case "target outside site/" ru/index.html 'href="../style.css"' 'href="../../before"' \
        'site/ru/index.html:5: "../../before" does not exist under site/'
    run_case "root-absolute path" index.html 'href="style.css"' 'href="/style.css"' \
        'site/index.html:5: "/style.css" starts at the domain root'
    run_case "ids in another order" ru/index.html '<header id="hero">' '<header id="finds-x">' \
        'site/ru/index.html:8: id number 1'
    run_case "id missing in ru" ru/index.html '<section id="finds">' '<section>' \
        'site/ru/index.html:end: id number 2 is missing'
    run_case "no lang=en" index.html '<html lang="en">' '<html>' 'site/index.html: no <html lang="en">'
    run_case "no lang=ru" ru/index.html '<html lang="ru">' '<html lang="en">' \
        'site/ru/index.html: no <html lang="ru">'
    run_case "no viewport (en)" index.html '<meta name="viewport"' '<meta name="x"' \
        'site/index.html: no <meta name="viewport">'
    run_case "no viewport (ru)" ru/index.html '<meta name="viewport"' '<meta name="x"' \
        'site/ru/index.html: no <meta name="viewport">'
    run_case "no link to ru" index.html 'href="ru/"' 'href="#hero"' 'site/index.html: no link to the other language'
    run_case "only <link rel=alternate> to ru" index.html '<a href="ru/">Русский</a>' \
        '<link rel="alternate" hreflang="ru" href="ru/">' 'site/index.html: no link to the other language'
    run_case "no link to en" ru/index.html 'href="../"' 'href="#hero"' \
        'site/ru/index.html: no link to the other language'

    cases=$((cases + 1))
    if out=$(check_site "$tmp/absent"); then
        echo "self-test FAIL [no site/]: the check passed"
        bad=$((bad + 1))
    elif [[ "$out" != *"site/: not found"* ]]; then
        echo "self-test FAIL [no site/]: $out"
        bad=$((bad + 1))
    else
        echo "self-test ok   [no site/]"
    fi

    if ((bad > 0)); then
        echo "check-site self-test: $bad of $cases cases failed"
        return 1
    fi
    echo "check-site self-test: all $cases cases pass"
}

case "${1-}" in
    --self-test) self_test ;;
    "") check_site site ;;
    *)
        echo "usage: scripts/check-site.sh [--self-test]" >&2
        exit 2
        ;;
esac
