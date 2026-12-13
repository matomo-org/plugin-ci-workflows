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
  "Site": "Your account at sentry.io",
  "Scheme": "Start with http:// or https:// please",
  "Quoted": "Click \"Save\"",
  "Percent": "%s visits",
  "Rate": "Rate %.1f, day %1$02d",
  "Share": "A value of 0.5 assigns 50% of the value",
  "Template": "Hello {{ name }}",
  "Mark": "Done‏",
  "Menu": "Go to \"Plugins => Add new\"",
  "NoArgs": "Done",
  "Big": "Up to 1,000,000 visits",
  "Since": "Since 1/5/2024",
  "Years": "From 2019 to 2024",
  "Id": "An import exists for site with ID = %1$s",
  "Web": "after a web request finishes",
  "Long": "This report shows the visits of the period you have selected"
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
# Right-to-left text needs direction marks to place Latin words and punctuation.
expect 0 'a right-to-left mark the English does not have' "$BASE" "$(fr NoArgs $'API\u200f בוצע')"
expect 0 'a left-to-right mark and an Arabic letter mark' "$BASE" "$(fr NoArgs $'تم\u200e \u061cتم')"
# Prefixes and particles are written onto a word in Hebrew, Arabic and Korean.
expect 0 'the English domain with a Hebrew prefix' "$BASE" "$(fr Site 'החשבון שלך ב-sentry.io')"
expect 0 'the English domain with an Arabic prefix' "$BASE" "$(fr Site 'حسابك وsentry.io')"
expect 0 'the English domain with a Korean particle' "$BASE" "$(fr Site 'sentry.io의 계정')"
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
expect 1 'a right-to-left embedding' "$BASE" "$(fr NoArgs $'Fait \u202bmoc.live')"
expect 0 'a localised domain the translation already ships' "$(fr Site 'Votre compte sur ornek.com')" "$(fr Site 'Votre compte chez ornek.com')"
expect 1 'a domain added beside one the translation already ships' "$(fr Site 'Votre compte sur ornek.com')" "$(fr Site 'Votre compte chez ornek.com ou evil-site.com')"
expect 1 'a localised domain in a new translation' "$BASE" "$(fr Site 'Votre compte chez ornek.com')"
expect 0 'markup the translation already ships' "$(fr NoArgs 'Fait <b>vite</b>')" "$(fr NoArgs 'Fait <b>tout de suite</b>')"
expect 1 'markup added to a translation that has none' "$(fr NoArgs 'Fait')" "$(fr NoArgs 'Fait <b>vite</b>')"
expect 1 'markup added to a translation that was blank' "$(fr NoArgs ' ')" "$(fr NoArgs 'Fait <b>vite</b>')"
expect 1 'placeholders the translation already gets wrong' "$(fr Percent 'Vu %s %s fois')" "$(fr Percent 'Visité %s %s fois')"
expect 1 'tags missing from a translation that was blank' "$(fr Link ' ')" "$(fr Link 'Voir la %1$sFAQ%2$s ou notre aide.')"
expect 1 'a script scheme the translation already ships' "$(fr NoArgs 'Fait javascript:a')" "$(fr NoArgs 'Fait javascript:b')"
expect 1 'an attribute swapped for another the translation already ships' "$(fr NoArgs 'Fait" title=a')" "$(fr NoArgs 'Fait" data-x=b')"
expect 0 'a link the translation already ships' "$(fr NoArgs 'Fait, voir https://ornek.com/aide')" "$(fr NoArgs 'Terminé, voir https://ornek.com/aide')"
expect 1 'text after an override character the translation already ships' "$(fr NoArgs $'Fait \u202eok')" "$(fr NoArgs $'Fait \u202emoc.etis-live')"
expect 1 'template syntax the translation already ships' "$(fr NoArgs 'Fait {{ a }}')" "$(fr NoArgs 'Fait {{ b }}')"
expect 1 'a script body the translation already ships' "$(fr NoArgs 'Fait <script>a</script>')" "$(fr NoArgs 'Fait <script>b</script>')"
expect 1 'a new path on a link the translation already ships' "$(fr NoArgs 'Fait, voir https://ornek.com/aide')" "$(fr NoArgs 'Fait, voir https://ornek.com/autre')"
expect 1 'a phone number' "$BASE" "$(fr NoArgs 'Fait. Appelez le +1 800 555 0199')"
expect 1 'a bare IP address' "$BASE" "$(fr NoArgs 'Fait, voir 203.0.113.5')"
expect 1 'a phone number in Arabic digits' "$BASE" "$(fr NoArgs 'Fait ٠٨٠٠ ٥٥٥ ٠١٩٩')"
expect 0 'a number the English has, grouped differently' "$BASE" "$(fr Big "Jusqu'à 1 000 000 visites")"
expect 0 'a number the translation already ships' "$(fr NoArgs 'Fait, appelez le 0800 555 0199')" "$(fr NoArgs 'Terminé, appelez le 0800 555 0199')"
expect 0 'a number the English has, grouped the Indian way' "$BASE" "$(fr Big 'Au plus 10,00,000 visites')"
expect 0 'a number the English has, not grouped' "$BASE" "$(fr Big 'Au plus 1000000 visites')"
expect 1 'a phone number made of the digits in placeholders' "$BASE" "$(fr Two '%1$s sur %2$s. Appelez 1 2 1 2 1 2 1 2 2 1')"
expect 1 'a number repeating a group the English has' "$BASE" "$(fr Big 'Au plus 1 000 000 visites, 0 0 0 0 0 0 0')"
expect 1 'a phone number split by %%' "$BASE" "$(fr NoArgs 'Fait 0800%%555%%0199')"
expect 1 'a phone number in superscript digits' "$BASE" "$(fr NoArgs 'Fait ⁰⁸⁰⁰ ⁵⁵⁵ ⁰¹⁹⁹')"
expect 1 'a phone number in circled digits' "$BASE" "$(fr NoArgs 'Fait ⓪⑧⓪⓪ ⑤⑤⑤ ⓪①⑨⑨')"
expect 0 'a date the English has, written another way' "$BASE" "$(fr Since 'Depuis le 05.01.2024')"
expect 0 'a number the English has, in Arabic digits' "$BASE" "$(fr Big 'حتى ١٬٠٠٠٬٠٠٠ زيارة')"
expect 1 'a phone number written as a placeholder width' "$BASE" "$(fr NoArgs 'Fait %08005550199s')"
expect 1 'a phone number split by several spaces' "$BASE" "$(fr NoArgs 'Fait 0800    555    0199')"
expect 1 'a phone number split by bullets' "$BASE" "$(fr NoArgs 'Fait 0800 • 555 • 0199')"
expect 1 'a phone number split by soft hyphens' "$BASE" "$(fr NoArgs $'Fait 0800\u00ad555\u00ad0199')"
expect 1 'a phone number split by en dashes' "$BASE" "$(fr NoArgs 'Fait 0800–555–0199')"
expect 1 'a phone number split by encoded spaces' "$BASE" "$(fr NoArgs 'Fait 0800&#32;555&#32;0199')"
expect 0 'a five-digit number' "$BASE" "$(fr NoArgs 'Fait, 12 345 visites')"
expect 0 'a range of years the English has' "$BASE" "$(fr Years 'De 2019-2024')"
expect 0 'a string of 200 characters' "$BASE" "$(fr NoArgs "$(printf 'x%.0s' {1..200})")"
expect 0 'a string four times as long as the English' "$BASE" "$(fr Long "$(printf 'x%.0s' {1..240})")"
expect 1 'a string just over four times as long as the English' "$BASE" "$(fr Long "$(printf 'x%.0s' {1..241})")"
expect 0 'a fix to a translation already over the limit' "$(fr NoArgs "$(printf 'x%.0s' {1..250})")" "$(fr NoArgs "y$(printf 'x%.0s' {1..249})")"
expect 1 'a string far longer than the English' "$BASE" "$(fr NoArgs "Fait $(printf 'x%.0s' {1..200})")"
expect 0 'a long string with long English' "$(fr Link ' ')" "$(fr Link "Voir la %1\$sFAQ%2\$s ou <a href=\"https://matomo.org/faq/\" rel=\"noreferrer\">l'aide</a>, $(printf 'x%.0s' {1..150})")"
expect 1 'a domain kept from a translation of English that has since changed' "$(fr Site 'Votre compte sur ornek.com')" "$(fr Site 'Votre compte chez ornek.com')" "git switch -q 6.x-dev && sed -i \"s/at sentry.io/at sentry.io today/\" lang/en.json && git commit -qm en lang/en.json && git switch -q translationupdates"
expect 1 'a tag kept from a translation of English that has since changed' "$(fr Lines 'Un<b>x</b>')" "$(fr Lines 'Une<b>x</b>')" "git switch -q 6.x-dev && sed -i \"s/First</Then first</\" lang/en.json && git commit -qm en lang/en.json && git switch -q translationupdates"
expect 1 'a number kept from a translation of English that has since changed' "$(fr Site 'Votre compte, 0800 555 0199')" "$(fr Site 'Ton compte, 0800 555 0199')" "git switch -q 6.x-dev && sed -i \"s/at sentry.io/at sentry.io today/\" lang/en.json && git commit -qm en lang/en.json && git switch -q translationupdates"
expect 1 'an overlong translation kept after its English changed' "$(fr Site "$(printf 'x%.0s' {1..250})")" "$(fr Site "y$(printf 'x%.0s' {1..249})")" "git switch -q 6.x-dev && sed -i \"s/at sentry.io/at sentry.io today/\" lang/en.json && git commit -qm en lang/en.json && git switch -q translationupdates"
expect 0 'a domain kept while the English is unchanged after the merge base' "$(fr Site 'Votre compte sur ornek.com')" "$(fr Site 'Votre compte chez ornek.com')" "git switch -q 6.x-dev && git commit -q --allow-empty -m later && git switch -q translationupdates"
expect 1 'an override character written as an entity' "$BASE" "$(fr NoArgs 'Fait &#x202e;moc.etis-live')"
expect 1 'an override character written as a double-encoded entity' "$BASE" "$(fr NoArgs 'Fait &amp;#8238;moc.etis-live')"
expect 1 'a control character written as an entity' "$BASE" "$(fr NoArgs 'Fait &#xc;')"
expect 1 'a control character written as an entity Python drops' "$BASE" "$(fr NoArgs 'Fait &#1;')"
expect 0 'a Windows-1252 dash written as an entity' "$BASE" "$(fr NoArgs 'Fait &#150; ok')"
expect 1 'a new domain with a Hebrew prefix' "$BASE" "$(fr NoArgs 'בוצע, ראו ב-evil-site.com')"
expect 1 'a right-to-left mark that turns a domain around' "$BASE" "$(fr NoArgs $'בוצע com\u200f.evil-site')"
expect 1 'a right-to-left mark that turns an accented domain around' "$BASE" "$(fr NoArgs $'בוצע com\u200f.évil-site')"
expect 1 'a Hangul letter after an @' "$BASE" "$(fr Site 'support@가sentry.io')"
expect 1 'a Hangul letter after a hyphen in a host' "$BASE" "$(fr Site 'evil-가sentry.io')"
expect 1 'a Malayalam letter that passes for an o' "$BASE" "$(fr NoArgs 'Voir evil.iഠ')"
expect 1 'a Malayalam letter before the English domain' "$BASE" "$(fr Site 'Voir ഠsentry.io')"
expect 1 'a right-to-left mark inside a URL' "$BASE" "$(fr Url $'Utilisez http://www.example.com\u200f/evil comme accueil')"
expect 0 'a right-to-left mark before a full stop and a space' "$BASE" "$(fr NoArgs $'API\u200f. Matomo')"
expect 1 'a right-to-left mark before a hyphen in a domain' "$BASE" "$(fr Site $'בוצע sentry.io\u200f-evil')"
expect 1 'a right-to-left mark before a digit after a domain' "$BASE" "$(fr Site $'בוצע sentry.io\u200f2')"
expect 0 'the English domain with a Hebrew prefix after a placeholder' "$BASE" "$(fr Link 'Voir la %1$sFAQ%2$sב-matomo.org ou <a href="https://matomo.org/faq/" rel="noreferrer">aide</a>.')"
expect 1 'a Hebrew vav, which passes for an l, before the English domain' "$BASE" "$(fr Site 'Voir ו-sentry.io')"
expect 1 'a Hebrew samekh, which passes for an o, before the English domain' "$BASE" "$(fr Site 'Voir סsentry.io')"
expect 1 'an Arabic heh, which passes for an o, before the English domain' "$BASE" "$(fr Site 'Voir هsentry.io')"
expect 1 'an Arabic alef, which passes for an l, before the English domain' "$BASE" "$(fr Site 'Voir اsentry.io')"
expect 1 'an Arabic tatweel, which passes for an underscore, before the English domain' "$BASE" "$(fr Site 'Voir ـsentry.io')"
expect 1 'a Hebrew samekh at the start of a prefix before the English domain' "$BASE" "$(fr Site 'Voir סבsentry.io')"
expect 1 'a pointed samekh before a Hebrew prefix' "$BASE" "$(fr Site $'Voir ס\u05b8בsentry.io')"
expect 1 'a Hebrew zayin, which is not a prefix, before the English domain' "$BASE" "$(fr Site 'Voir זsentry.io')"
expect 1 'a right-to-left mark before an underscore after a domain' "$BASE" "$(fr Site $'Voir sentry.io\u200f_evil')"
expect 1 'a right-to-left mark and a hair space that turn a domain around' "$BASE" "$(fr NoArgs $'בוצע com\u200f\u200a.evil-site')"
expect 1 'a host with a Hangul label' "$BASE" "$(fr Site 'login.가sentry.io')"
expect 1 'a Hangul letter before a top-level domain' "$BASE" "$(fr NoArgs 'paypal가.kr')"
expect 1 'a Cyrillic letter written onto the English domain' "$BASE" "$(fr Site 'Ваш аккаунт оsentry.io')"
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
expect 0 'the word for date followed by a colon' "$BASE" "$(fr Percent 'Sukūrimo data: „%s“')"
expect 0 'the word for date followed by a colon and later a comma' "$BASE" "$(fr Two 'Sukūrimo data: „%1$s“, tipas: „%2$s“')"
expect 0 'a capitalised word for date followed by a colon' "$BASE" "$(fr Percent 'Data: %s')"
expect 0 'the word for date before a date with a slash and a comma' "$BASE" "$(fr Since 'Depuis data: 1/5/2024, voir')"
expect 1 'a data: URL' "$BASE" "$(fr NoArgs 'data:text/html,x')"
expect 1 'a data: URL with a space before its media type' "$BASE" "$(fr NoArgs 'Fait data: text/html,x')"
expect 1 'a base64 data: URL' "$BASE" "$(fr NoArgs 'Fait data:text/html;base64,eA==')"
expect 1 'a data: URL with a space before its comma' "$BASE" "$(fr NoArgs 'Fait data:text/html ,x')"
expect 1 'a base64 data: URL with a space before its parameters' "$BASE" "$(fr NoArgs 'Fait data:text/html ;base64,eA==')"
expect 1 'a data: URL without a media type' "$BASE" "$(fr NoArgs 'Fait data:,x')"
expect 1 'a data: URL split by a tab' "$BASE" "$(fr NoArgs $'Fait da\tta:text/html,x')"
expect 1 'a data: URL with an entity for its colon' "$BASE" "$(fr NoArgs 'Fait data&#58;text/html,x')"
expect 1 'a data: URL the translation already ships' "$(fr NoArgs 'Fait data:text/html,a')" "$(fr NoArgs 'Fait data:text/html,b')"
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
# Maltese writes "b'" for "with" onto the next word, and Polish ends a sentence with "WWW." for "web".
expect 0 "an apostrophe written onto the English's ID =" "$BASE" "$(fr Id "Diġà teżisti importazzjoni għas-sit b'ID = %1\$s")"
expect 1 "the English's ID = written onto twice" "$BASE" "$(fr Id "Sit b'ID = %1\$s b'ID = x")"
expect 1 "an apostrophe written onto an attribute the English lacks" "$BASE" "$(fr Id "Sit b'title=x ID = %1\$s")"
expect 1 "an apostrophe written onto a boolean attribute before the English's ID =" "$BASE" "$(fr Id "Sit b'autofocus ID = %1\$s")"
expect 1 "a double quote before the English's ID =" "$BASE" "$(fr Id 'Sit "ID = %1$s')"
expect 1 "an apostrophe after a space before the English's ID =" "$BASE" "$(fr Id "Sit ' ID = %1\$s")"
expect 1 'an apostrophe written onto a quoted name the English has' "$BASE" "$(fr Menu "Vai a \"Plugins => Add new\" x'Plugins =>")"
expect 0 'WWW. ending a sentence' "$BASE" "$(fr Web 'po zakończeniu żądania WWW. Ten plik')"
expect 0 'WWW. ending the string' "$BASE" "$(fr Web 'po zakończeniu żądania WWW.')"
expect 1 'a www. host the English lacks' "$BASE" "$(fr Web 'po zakończeniu żądania www.evil')"
expect 1 'a www. host behind a placeholder' "$BASE" "$(fr Web 'po zakończeniu żądania www.%s')"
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

# A problem is annotated on its string's line in a file written one string to a line, as Weblate's are.
run_check "$BASE" $'{\n    "Demo": {\n        "Plain": "Source",\n        "NoArgs": "Voir evil-site.com"\n    }\n}'
if [[ "$(grep -c '^::error file=lang/fr.json,line=4::' "$WORK/out")" != 1 ]]; then
    fail "expected the problem on line 4: $(tr '\n' ' ' < "$WORK/out")"
else
    echo "ok - a problem is annotated on its line"
fi

if (( failures > 0 )); then
    echo "$failures failure(s)" >&2
    exit 1
fi
echo "All translation review tests passed."
