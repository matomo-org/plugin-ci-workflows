#!/bin/bash
# shellcheck disable=SC2016 # The single-quoted fixtures are translation strings; their $ must stay literal.
# Tests check_translation_update.py: what a Weblate pull request may change and still be approved
# without a person, and that the strings themselves never reach the output.

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/python/check_translation_update.py"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
failures=0

fail() {
    echo "FAIL - $*" >&2
    failures=$((failures + 1))
}

# English source strings, with a link, line breaks, placeholders and an ampersand.
EN='{"Demo": {
  "Link": "See the %1$sFAQ%2$s or <a href=\"https://matomo.org/faq/\" rel=\"noreferrer\">help</a>.",
  "Lines": "First<br />Second",
  "Two": "%1$s of %2$s",
  "Plain": "Source & stack trace",
  "Url": "Use http://www.example.com as the home page",
  "Scheme": "Start with http:// or https:// please",
  "Quoted": "Click \"Save\"",
  "Percent": "%s visits",
  "Rate": "Rate %.1f, day %1$02d",
  "Share": "A value of 0.5 assigns 50% of the value",
  "Template": "Hello {{ name }}",
  "Mark": "Done‏",
  "Menu": "Go to \"Plugins => Add new\"",
  "NoArgs": "Done"
}}'

# Builds a repository whose base has $EN and lang/fr.json $1, and whose head changes lang/fr.json to
# $2, then runs the check. Further arguments are extra commands run in the repository before the
# head commit.
run_check() {
    local before="$1" after="$2"
    shift 2
    rm -rf "$WORK/repo"
    git init -q -b 6.x-dev "$WORK/repo"
    (
        cd "$WORK/repo"
        git config user.email test@example.com
        git config user.name Test
        mkdir lang
        printf '%s\n' "$EN" > lang/en.json
        printf '%s\n' "$before" > lang/fr.json
        git add . && git commit -qm base
        git switch -qc translationupdates
        printf '%s\n' "$after" > lang/fr.json
        for command in "$@"; do eval "$command"; done
        git add -A . && git commit -qm head --allow-empty
        status=0
        python3 -I "$SCRIPT" 6.x-dev translationupdates > "$WORK/out" 2>&1 || status=$?
        echo "$status" > "$WORK/status"
    )
}

expect() {
    local want="$1" label="$2" before="$3" after="$4"
    shift 4
    run_check "$before" "$after" "$@"
    local got
    got=$(cat "$WORK/status")
    if [[ "$got" != "$want" ]]; then
        fail "$label: exit $got, expected $want: $(tr '\n' ' ' < "$WORK/out")"
    else
        echo "ok - $label"
    fi
}

fr() {
    printf '{"Demo": {"%s": %s}}' "$1" "$(python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$2")"
}

BASE=$(fr NoArgs 'Fait')

# Passes.
expect 0 'a link kept with its placeholders' "$BASE" "$(fr Link 'Voir la %1$sFAQ%2$s ou <a href="https://matomo.org/faq/" rel="noreferrer">aide</a>.')"
expect 0 '<br> for <br />' "$BASE" "$(fr Lines 'Premier<br>Second')"
expect 0 'placeholders reordered' "$BASE" "$(fr Two '%2$s : %1$s')"
expect 0 '&amp; for &' "$BASE" "$(fr Plain 'Source &amp; trace')"
expect 0 'the same URL before a comma' "$BASE" "$(fr Url 'Utilisez http://www.example.com, comme accueil')"
expect 0 'bare schemes before punctuation' "$BASE" "$(fr Scheme 'Commencez par http:// ou https://, svp')"
expect 0 'a percentage in a string without arguments' "$BASE" "$(fr Share 'Une valeur de 0.5 attribue 50 % de la valeur')"
expect 0 'a bare scheme with a case ending' "$BASE" "$(fr Scheme 'Aloita http://-osoitteella tai https://-osoitteella')"
expect 1 'a host after a case ending is still a new URL' "$BASE" "$(fr Scheme 'Aloita http://-osoitteella tai https://evil.example')"
expect 0 'a URL in CJK brackets' "$BASE" "$(fr Url '使用（http://www.example.com）作为主页')"
expect 0 'abbreviations that look like domains' "$BASE" "$(fr NoArgs 'Ferdig, f.eks. t.ex. gj.sn. m.sh.')"
expect 0 'the English domain beside placeholders' "$BASE" "$(fr Link 'Voir %1$sFAQ%2$s ou <a href="https://matomo.org/faq/" rel="noreferrer">aide</a> sur %1$smatomo.org%2$s.')"
expect 0 'a right-to-left mark the English also has' "$BASE" "$(fr Mark $'Fait‏')"
expect 0 'a quoted menu name before "=>", translated' "$BASE" "$(fr Menu 'Vai a "Plugin => Aggiungi nuovo"')"
expect 1 'a second quoted name before "="' "$BASE" "$(fr Menu 'Vai a "Plugin => Aggiungi" onclick="x"')"
expect 0 'zero-width joiners, which Persian and Indic spelling need' "$BASE" "$(fr NoArgs $'می‌شود क्‍ष')"
expect 1 'an entity for < escaped twice' "$BASE" "$(fr NoArgs '&amp;lt;b&amp;gt;Fait')"
expect 0 'quotes around a word' "$BASE" "$(fr Quoted 'Cliquez sur « Enregistrer » ou "Enregistrer"')"
expect 0 'a % with no placeholders' "$BASE" "$(fr NoArgs '100 % fait')"
expect 0 'a < that starts no markup' "$BASE" "$(fr NoArgs 'moins de < 5')"
expect 0 'an unchanged string is not checked again' "$(fr Lines '<b>x</b>')" "$(printf '{"Demo": {"Lines": "<b>x</b>", "Two": "%%1$s de %%2$s"}}')"
expect 0 'an untouched section en.json has dropped' '{"Old": {"Gone": "x"}, "Demo": {"NoArgs": "Fait"}}' '{"Old": {"Gone": "x"}, "Demo": {"NoArgs": "Terminé"}}'
expect 0 'a new language file' "$BASE" "$(fr Two '%1$s von %2$s')" 'printf "%s\n" "$(fr Two "%1\$s von %2\$s")" > lang/de.json'

# Fails.
expect 1 'an added tag' "$BASE" "$(fr Lines 'Premier<br />Second<img src=x onerror=alert(1)>')"
expect 1 'a changed href' "$BASE" "$(fr Link 'Voir la %1$sFAQ%2$s ou <a href="https://evil.example/" rel="noreferrer">aide</a>.')"
expect 1 'an attribute added to a kept tag' "$BASE" "$(fr Link 'Voir la %1$sFAQ%2$s ou <a href="https://matomo.org/faq/" rel="noreferrer" onclick="x()">aide</a>.')"
expect 1 'an unterminated tag' "$BASE" "$(fr NoArgs 'Fait <img src=x onerror=alert(1)//')"
expect 1 'a dropped placeholder' "$BASE" "$(fr Two '%1$s')"
expect 1 'an extra placeholder' "$BASE" "$(fr Two '%1$s de %2$s %3$s')"
expect 0 'placeholders with width and precision kept' "$BASE" "$(fr Rate 'Taux %.1f, jour %1$02d')"
expect 1 'a placeholder with precision dropped' "$BASE" "$(fr Rate 'Taux, jour %1$02d')"
expect 1 'a placeholder with width changed' "$BASE" "$(fr Rate 'Taux %.1f, jour %1$d')"
expect 1 'a "% d" that vsprintf would read as a placeholder' "$BASE" "$(fr Percent '%s visites, 100 % des visites')"
expect 1 'a bare % beside placeholders' "$BASE" "$(fr Percent '%s visites (100 %)')"
expect 1 'a quote that opens an attribute' "$BASE" "$(fr NoArgs 'Fait" onmouseover="alert(1)')"
expect 1 'an attribute after a quote and a boolean attribute' "$BASE" "$(fr NoArgs 'Fait" autofocus onfocus=alert(1)')"
expect 1 'an attribute after a quote and a slash' "$BASE" "$(fr NoArgs 'Fait"/onfocus=alert(1)')"
expect 1 'an attribute after a quote, beside the href the English has' "$BASE" "$(fr Link 'Voir la %1$sFAQ%2$s ou <a href="https://matomo.org/faq/" rel="noreferrer">aide</a>." onclick="x()')"
expect 1 'template syntax beyond what the English has' "$BASE" "$(fr Template 'Bonjour {{ name }} {{ constructor }}')"
expect 1 'an entity for <' "$BASE" "$(fr NoArgs '&lt;script&gt;alert(1)&lt;/script&gt;')"
expect 1 'a numeric entity for a quote' "$BASE" "$(fr NoArgs 'Fait&#34; onmouseover=&#34;x')"
expect 1 'a new URL' "$BASE" "$(fr NoArgs 'Voir https://evil.example')"
expect 1 'a javascript: scheme' "$BASE" "$(fr NoArgs 'javascript:alert(1)')"
expect 1 'template syntax' "$BASE" "$(fr NoArgs '{{ constructor }}')"
expect 1 'a control character' "$BASE" "$(fr NoArgs $'Fait\x1b[31m')"
expect 1 'a C1 control character' "$BASE" "$(fr NoArgs $'Fait\u009b31m')"
expect 1 'a right-to-left override' "$BASE" "$(fr NoArgs $'Fait ‮moc.live')"
expect 1 'a zero-width space' "$BASE" "$(fr NoArgs $'Fa​it')"
expect 1 'a bare domain' "$BASE" "$(fr NoArgs 'Fait, voir evil-site.com')"
expect 1 'an email address' "$BASE" "$(fr NoArgs 'Fait, écrivez à support@evil.example')"
expect 1 'a domain with a non-Latin letter' "$BASE" "$(fr NoArgs 'Fait, voir matоmo.org')"
expect 1 'an empty string where the English has text' "$BASE" "$(fr NoArgs '  ')"
expect 1 'a lone surrogate, which PHP cannot decode' "$BASE" '{"Demo": {"NoArgs": "Fait\ud800"}}'
expect 1 'a key en.json does not have' "$BASE" "$(fr Unknown 'x')"
expect 1 'a section en.json does not have' "$BASE" '{"Other": {"NoArgs": "x"}}'
expect 1 'a duplicate key' "$BASE" '{"Demo": {"NoArgs": "a", "NoArgs": "b"}}'
expect 1 'invalid JSON' "$BASE" '{"Demo": {"NoArgs": "a",}}'
expect 1 'a non-string value' "$BASE" '{"Demo": {"NoArgs": ["a"]}}'
expect 1 'a change to en.json' "$BASE" "$BASE" 'printf "{}\n" > lang/en.json'
expect 1 'a file outside lang/' "$BASE" "$BASE" 'echo x > plugin.php'
expect 1 'a nested lang file' "$BASE" "$BASE" 'mkdir lang/x && echo {} > lang/x/fr.json'
expect 1 'a deleted translation' "$BASE" "$BASE" 'printf "%s\n" "$BASE" > lang/de.json && git add lang/de.json && git commit -qm de && git rm -q lang/fr.json'
expect 1 'a symlinked translation' "$BASE" "$BASE" 'ln -s ../plugin.json lang/de.json'
expect 1 'no translation change' "$BASE" "$BASE"
expect 0 'template syntax the English has' "$BASE" "$(fr Template 'Bonjour {{ name }}')"

# Entities, tabs and full-width full stops do not hide a link or domain.
expect 1 'a domain with an entity for its full stop' "$BASE" "$(fr NoArgs 'Fait, voir evil&#46;example')"
expect 1 'an email address written in entities' "$BASE" "$(fr NoArgs 'Fait, écrivez à support&#64;evil&#46;example')"
expect 1 'a javascript: scheme split by a tab' "$BASE" "$(fr NoArgs $'java\tscript:alert(1)')"
expect 1 'a javascript: scheme split by a tab entity' "$BASE" "$(fr NoArgs 'java&#9;script:alert(1)')"
expect 1 'a domain with a full-width full stop' "$BASE" "$(fr NoArgs 'Fait, voir evil．com')"
expect 1 'a domain with an ideographic full stop' "$BASE" "$(fr NoArgs '完成，见 evil。example')"
expect 0 'ideographic full stops between sentences' "$BASE" "$(fr NoArgs '完成。请注意。')"
expect 0 'a line break before the URL the English has' "$BASE" "$(fr Url $'Utilisez\nhttp://www.example.com comme accueil')"
# Short names are abbreviations or formats, unless the top-level domain is one short links use.
expect 1 'a one-letter domain' "$BASE" "$(fr NoArgs 'Fait, voir x.com')"
expect 1 'a short link at the end of a sentence' "$BASE" "$(fr NoArgs 'Fait, voir t.co.')"
expect 1 'a two-letter short link' "$BASE" "$(fr NoArgs 'Fait, voir is.gd/abc')"
expect 1 'a domain under co.uk' "$BASE" "$(fr NoArgs 'Fait, voir evil.co.uk')"
expect 1 'a Cyrillic domain with an ideographic full stop' "$BASE" "$(fr NoArgs 'Fait, voir пример。рф')"
expect 1 'a full-width domain' "$BASE" "$(fr NoArgs 'Fait, voir ｅｖｉｌ．ｃｏｍ')"
expect 1 'a domain split by a zero-width space entity' "$BASE" "$(fr NoArgs 'Fait, voir evil&#8203;.com')"
expect 1 'a domain split by a soft hyphen entity' "$BASE" "$(fr NoArgs 'Fait, voir evil&shy;.com')"
expect 0 'the English URL before a full-width bracket' "$BASE" "$(fr Url '使用 http://www.example.com（主页）')"
expect 1 'a full-width short link' "$BASE" "$(fr NoArgs 'Fait, voir ｔ．ｃｏ')"
# Latin words either side of "。" cannot be told apart from a domain, so the string goes to a person.
expect 1 "an ideographic full stop between the English's URL and a Latin word" "$BASE" "$(fr Url '使用 http://www.example.com。Matomo 主页')"
expect 0 "an ideographic full stop after the English's URL" "$BASE" "$(fr Url '使用 http://www.example.com。主页')"
expect 0 'ideographic full stops between kana and hangul' "$BASE" "$(fr NoArgs '完了。次へ 완료。다음')"
expect 0 'a time format' "$BASE" "$(fr NoArgs 'Fait à h.mm.ss')"

# A quote may stand before a translated name, but not before an event handler the English lacks.
expect 1 'an event handler in place of a quoted name' "$BASE" "$(fr Menu 'Vai a " onmouseover=alert(1) x')"
expect 1 'an event handler after a junk attribute' "$BASE" "$(fr NoArgs 'Vai a "; onmouseover=alert(1) x')"
expect 1 'an event handler after a junk word, in place of a quoted name' "$BASE" "$(fr Menu 'Vai a "-x onmouseover=alert(1) x')"
expect 1 'an event handler after an attribute with a value' "$BASE" "$(fr Menu 'Vai a "Plugin=x onclick=alert(1)"')"
expect 1 'a domain with a one dot leader' "$BASE" "$(fr NoArgs 'Fait, voir evil․com')"
expect 1 'a domain with a small full stop' "$BASE" "$(fr NoArgs 'Fait, voir evil﹒com')"
expect 1 'a style attribute in place of a quoted name' "$BASE" "$(fr Menu 'Vai a "style=x"')"
expect 0 'a quoted menu name that starts with "on"' "$BASE" "$(fr Menu 'Vai a "Online => Aggiungi nuovo"')"

# A base the check cannot read is an error, not a pass or a rejection.
expect 2 'no lang/en.json at the base' "$BASE" "$(fr NoArgs 'Terminé')" 'git switch -q 6.x-dev && git rm -q lang/en.json && git commit -qm drop && git switch -q translationupdates'

# Nothing from a string or an unknown key reaches the output, where it could forge a workflow command.
run_check "$BASE" '{"Demo": {"NoArgs": "x\n::error::forged <b>", "Bad\n::warning::key": "y"}}'
if grep -q 'forged\|::warning' "$WORK/out"; then
    fail "untrusted text reached the output: $(tr '\n' ' ' < "$WORK/out")"
else
    echo "ok - untrusted text stays out of the output"
fi
if [[ "$(grep -c '^::error file=lang/fr.json::' "$WORK/out")" != 2 ]]; then
    fail "expected one annotation per problem: $(tr '\n' ' ' < "$WORK/out")"
else
    echo "ok - each problem is annotated on its file"
fi

if (( failures > 0 )); then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "All translation review tests passed."
