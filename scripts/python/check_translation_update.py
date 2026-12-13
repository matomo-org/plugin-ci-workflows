"""Checks that a pull request changes nothing but translations, and that every string it adds or
changes keeps the tags and placeholders of its English source and adds no link or entity it lacks, so
that it can be approved without a person reading it. Wording is not checked: nobody reviewing can read every
language.

Usage: check_translation_update.py <base commit> <head commit>
Run in a clone that has both commits. Reads what <head> changes since its merge base with <base>, and
compares each changed string with lang/en.json at <base>, which is the English the merge will ship.
Exits 0 when every change passes, 1 when one does not, with a GitHub error annotation for each
problem, and 2 when it cannot run.

The strings are untrusted, so none of their text is printed: a problem names its file and key, and
a key is only printed once it is known to be one of en.json's.
"""

import html
import json
import re
import subprocess
import sys
import unicodedata
from collections import Counter

LANG_FILE = re.compile(r"lang/[a-z]{2,3}(?:[-_][A-Za-z0-9]+)*\.json")
SOURCE_FILE = "lang/en.json"
# What can be printed of a file name or key: anything else stands in as a placeholder.
PRINTABLE = re.compile(r"[A-Za-z0-9_./-]{1,200}")
# A key at the start of a line, and the { that makes it a section, or nothing when the { is on the next line.
KEY_LINE = re.compile(r'\s*("(?:[^"\\]|\\.)*")\s*:\s*(\{|$)?')
# Translator::translate() runs vsprintf when it is given arguments, which throws on any other %.
# FORMAT is what vsprintf reads, flags, width and precision included; strings whose English takes
# no arguments are never formatted, so for those PERCENT keeps "100 % fait" from reading as "% f".
FORMAT = re.compile(r"%(?:%|(?:([1-9][0-9]*)\$)?((?:[-+ 0]|'.)*[0-9]*(?:\.[0-9]+)?[bcdeEfFgGhHosuxX]))")
# Whether the English takes arguments: without the space flag, so "50% of" is not "% o".
ARGUMENT = re.compile(r"%(?:%|(?:([1-9][0-9]*)\$)?((?:[-+0]|'.)*[0-9]*(?:\.[0-9]+)?[bcdeEfFgGhHosuxX]))")
PERCENT = re.compile(r"%(?:%|(?:([1-9][0-9]*)\$)?([A-Za-z]))")
TAG = re.compile(r"<[^<>]*>")
SELF_CLOSE = re.compile(r"\s*/>$")
# What an HTML parser reads as the start of markup; a < before anything else is text.
MARKUP_START = re.compile(r"<[A-Za-z/!?]")
# A quote followed by an attribute, which breaks out of an attribute the string is written into. Boolean
# attributes can come between them, and HTML reads a / between attributes as a space.
ATTRIBUTE_BREAK = re.compile(r"[\"'`][\s/]*(?:[A-Za-z_:][-A-Za-z0-9_:.]*[\s/]+)*[A-Za-z_:][-A-Za-z0-9_:.]*\s*=")
# An attribute that runs script, loads something or restyles the page, given a value. Looked for anywhere,
# not only after a quote, as junk such as '"; ' or '"x=y ' can come between them. An "=" followed by ">"
# gives no value, so a quoted menu name such as '"Online => Settings"' is not one.
# An apostrophe written onto a letter, as in Maltese "b'ID = %1$s", only counts as a quote above when what
# follows it is not text the English already has outside a quote.
ELISION = re.compile(r"(?<=[^\W\d_])'")
RISKY_ATTRIBUTE = re.compile(
    r"(?<![-\w:.])(?:on[a-z]+|style|href|src|srcset|action|formaction|xlink:href|background|poster)\s*=(?!\s*>)",
    re.IGNORECASE,
)
ENTITY = re.compile(r"&(?:#[0-9]+|#[xX][0-9A-Fa-f]+|[A-Za-z][A-Za-z0-9]*);?")
# A URL ends at the first character a URL cannot hold unencoded, such as a space or a CJK bracket.
URL_BODY = r"[A-Za-z0-9\-._~:/?#\[\]@!$&()*+,;=%]*"
# "data:" only as a data URL, which has a comma after its optional media type, so the word for "date" in
# Lithuanian, Italian or Portuguese, as in "data: %s" or "data: 1/5/2024,", is not one.
SCRIPT_SCHEME_PATTERN = r"(?:javascript|vbscript):|data:\s*(?:[a-z][a-z0-9!#$&^_.+-]*/[a-z0-9!#$&^_.+-]+\s*)?(?:;[^,]*)?,"
# A "www." with nothing after it is the word ending a sentence, as in Polish "żądania WWW.", not a host.
URL = re.compile(rf"(?:[A-Za-z][A-Za-z0-9+.-]*:)?//{URL_BODY}|www\.(?![\s.,;:!?)\]}}]|$){URL_BODY}|{SCRIPT_SCHEME_PATTERN}", re.IGNORECASE)
SCRIPT_SCHEME = re.compile(SCRIPT_SCHEME_PATTERN)
TEMPLATE = re.compile(r"\{\{|\{%|\$\{")
# A lone surrogate is valid JSON to Python, but PHP's json_decode rejects the whole file over it.
CONTROL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f\ud800-\udfff]")
# Characters that do not show, or that reorder the text around them, so what a reader sees is not what
# is there. The zero-width joiner and non-joiner are left out: Persian and Indic spelling needs them.
# So are the left-to-right, right-to-left and Arabic letter marks, which right-to-left text needs to
# place Latin words and punctuation. They reorder only the punctuation and spaces beside them, which
# MARK_BETWEEN_WORDS covers where that could show a domain.
DIRECTION_MARKS = "؜‎‏"
INVISIBLE = re.compile(r"[​‪-‮⁠-⁩﻿]")
# A domain name, on its own or in an email address, which reads as somewhere to go even without a link.
# A name of one or two characters is an abbreviation such as "f.eks." or "t.ex.", or a format such as
# "h.mm.ss", unless its top-level domain is one that short links use. Both are alternatives in the one
# pattern so that "evil.co.uk" backtracks to "evil.co" rather than being dropped as the short "co.uk".
SHORT_LINK_TLDS = "com net org info biz io co ly gd me tv cc ai app dev xyz gl to ws".split()
DOMAIN = re.compile(
    r"(?:[^\W_](?:[\w-]*[^\W_])?\.)*(?:[^\W_][\w-]+[^\W_]\.[^\W\d_]{2,24}|[^\W_][^\W_]?\.(?:%s))(?![\w-])"
    % "|".join(SHORT_LINK_TLDS)
)
# CJK and full-width full stops between letters or digits, which IDNA reads as a domain's dot. Between
# CJK, kana or hangul they end a sentence.
NOT_CJK = r"[^\W_⺀-鿿가-힯豈-﫿ｦ-ﾟ]"
FULL_STOP = re.compile(r"(?<=%s)[。．｡․﹒](?=%s)" % (NOT_CJK, NOT_CJK))
# Full-width Latin letters, digits and symbols, which IDNA reads as ASCII. "．" is left to FULL_STOP.
FULL_WIDTH_ASCII = {code: code - 0xFEE0 for code in range(0xFF01, 0xFF5F) if code != 0xFF0E}
# INVISIBLE, plus the soft hyphen, joiners and marks it allows, none of which shows inside a domain.
HIDDEN = re.compile(INVISIBLE.pattern[:-1] + "­‌‍" + DIRECTION_MARKS + "]")
# Hebrew and Arabic prefixes and Korean particles are written onto the word they belong to, as in
# "ב-sentry.io", "وsentry.io" or "sentry.io는", so a word of Hebrew or Arabic prefix letters before a name,
# or of Hangul syllables after one, is split off. Only those: other scripts, such as Malayalam's "ഠ",
# have letters that pass for Latin ones, as do the Hebrew vav and the Arabic alef, which are left out of
# the prefix letters. After a combining point, @ or - a word is part of a longer one, and a top-level
# domain is at least two letters, so "support@가sentry.io" and "evil.i가" stay as they are.
PREFIX = re.compile(
    r"(?<![\w.@\u0591-\u05c7\u0610-\u061a\u064b-\u065f\u0670\u06d6-\u06ed-])"
    r"([\u05d1\u05d4\u05db\u05dc\u05de\u05e9\u0628\u0641\u0643\u0644\u0648]+)"
    r"-?(?=[A-Za-z0-9_])"
)
SUFFIX = re.compile(r"(?<=[A-Za-z]{2})-?(?=[가-힣]+(?!\.?\w))")
# A direction mark between two words with no space around it: in a right-to-left paragraph
# "com‏.evil-site" shows as "evil-site.com", and "site.com‏-evil" as "evil-site.com", neither of which
# domains() reads. A plain space between them already keeps "evil-site .com" from reading as a name;
# a hair or thin space is too narrow to.
MARK_BETWEEN_WORDS = re.compile(r"(?<=\w)[^\w %s]*[%s][^\w ]*(?=\w)" % (DIRECTION_MARKS, DIRECTION_MARKS))


class Failure(Exception):
    pass


def git(*args):
    result = subprocess.run(["git", *args], capture_output=True)
    if result.returncode != 0:
        raise Failure("git %s failed with exit status %d." % (args[0], result.returncode))
    return result.stdout


def printable(name):
    return name if PRINTABLE.fullmatch(name) else "(a name that is not printed)"


def escape_data(text):
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def escape_property(text):
    return escape_data(text).replace(":", "%3A").replace(",", "%2C")


class Report:
    def __init__(self):
        self.problems = 0

    def error(self, path, message, line=None):
        self.problems += 1
        if path is None:
            print("::error::" + escape_data(message))
        else:
            where = escape_property(printable(path)) + ("" if line is None else ",line=%d" % line)
            print("::error file=%s::%s" % (where, escape_data(message)))


def reject_duplicates(pairs):
    keys = [key for key, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("a key appears twice")
    return dict(pairs)


def load(blob, strict=True):
    """Returns the file's {section: {key: string}} or raises ValueError."""
    data = json.loads(blob.decode("utf-8"), object_pairs_hook=reject_duplicates if strict else None)
    if not isinstance(data, dict):
        raise ValueError("it is not a JSON object")
    for section in data.values():
        if not isinstance(section, dict) or not all(isinstance(value, str) for value in section.values()):
            raise ValueError("it is not an object of sections that map keys to strings")
    return data


def key_lines(blob):
    """Returns {(section, key): line} for the keys that start a line, as each does in Weblate's files, so
    that a problem can be annotated on its line."""
    lines = {}
    section = None
    # Split on \n alone: splitlines() also splits on U+2028, which a JSON string can hold.
    for number, text in enumerate(blob.decode("utf-8").split("\n"), 1):
        # A JSON string cannot span lines, so a line that starts with one starts with a key.
        match = KEY_LINE.match(text)
        if match and match.group(2) is not None:
            section = json.loads(match.group(1))
        elif match:
            lines[(section, json.loads(match.group(1)))] = number
    return lines


def placeholders(text, pattern):
    """Returns the arguments the string reads, as (position, conversion), and whether a % is left over."""
    found = set()
    position = 0

    def take(match):
        nonlocal position
        if match.group(0) != "%%":
            if match.group(1):
                index = int(match.group(1))
            else:
                position += 1
                index = position
            found.add((index, match.group(2)))
        return ""

    rest = pattern.sub(take, text)
    return found, "%" in rest


# Elements whose content is code or is not parsed as markup, so a tag the translation already has cannot vouch
# for what is put inside it.
RAW_TEXT = re.compile(
    r"</?(?:script|style|iframe|noembed|noframes|noscript|object|plaintext|template|textarea|title|xmp)\b", re.I
)
# Six or more digits with only non-letters between them, so "0800 • 555 • 0199" is one number: contact details
# that need no domain, such as a phone number or an IP address of six or more digits.
NUMBER = re.compile(r"\d(?:[\W_]*\d){5,}")
DIGITS = re.compile(r"\d+")
# A translation this much longer than its English is pasted text rather than a translation.
LENGTH_RATIO = 4
# The length allowed however short the English, so a one-word string can still be translated in a phrase.
MIN_LENGTH_LIMIT = 200


def markup(text):
    # <br>, <br/> and <br /> are the same tag.
    tags = Counter(SELF_CLOSE.sub(">", " ".join(tag.split())) for tag in TAG.findall(text))
    return tags, bool(MARKUP_START.search(TAG.sub("", text)))


def occurrences(pattern, text):
    # Counted, so one in the English cannot cover more added in the translation.
    return Counter(" ".join(found.split()) for found in pattern.findall(text))


def digit_runs(text, pattern=NUMBER):
    """What pattern finds, as lists of ASCII digit groups, so "٢٠٣" in an Arabic translation is the English's 203.

    A placeholder is not a number, so "%1$s" gives no 1, and it ends a run as a word would; "%%" shows as a % and does
    not. Only plain placeholders count: "%08005550199s" is a width to vsprintf, but text where nothing formats it.
    Superscript, circled and full-width digits are folded to digits once placeholders are out of the way.
    """
    text = PERCENT.sub(lambda found: "%" if found.group() == "%%" else " x ", HIDDEN.sub("", unescaped(text)))
    text = unicodedata.normalize("NFKC", text)
    return [
        ["".join(str(unicodedata.digit(c)) for c in group) for group in DIGITS.findall(found)]
        for found in pattern.findall(text)
    ]


def new_numbers(translation, *allowed):
    """The numbers of six or more digits in the translation that none of the allowed texts has.

    A number counts as had when its digits run together match one there, as "10,00,000" for "1,000,000", or when each
    of its groups, leading zeros aside, is a number there as often, as "05.01.2024" for "1/5/2024" or "2019-2024" for
    "2019 to 2024".
    """
    joined = {"".join(run) for text in allowed for run in digit_runs(text)}
    groups = [Counter(group.lstrip("0") or "0" for run in digit_runs(text, DIGITS) for group in run) for text in allowed]
    return [
        run for run in digit_runs(translation)
        if "".join(run) not in joined
        and all(Counter(group.lstrip("0") or "0" for group in run) - counted for counted in groups)
    ]


def referenced(text):
    """The characters numeric entities name, at each level unescaped() decodes.

    html.unescape drops a reference to most control characters, where a browser keeps the character. It and browsers
    both read 128 to 159 as Windows-1252, so "&#150;" is a dash.
    """
    found = []
    for _ in range(3):
        for entity in ENTITY.findall(text):
            if entity[1:2] == "#":
                number = entity.strip("&#;")
                code = int(number[1:], 16) if number[:1] in "xX" else int(number)
                found.append(html.unescape(entity) or chr(code))
        text = html.unescape(text)
    return "".join(found)


def unsafe_entities(text):
    # &amp; and &gt; are common and harmless, but "&amp;lt;" is a < to anything that decodes twice.
    found = Counter()
    for _ in range(3):
        found += Counter(entity for entity in ENTITY.findall(text) if set(html.unescape(entity)) & set("<\"'`"))
        text = html.unescape(text)
    return found


def unescaped(text):
    """The text with its entities decoded, so an entity cannot hide a full stop, @ or colon."""
    for _ in range(3):
        text = html.unescape(text)
    return text


def attribute_breaks(translation, source):
    # Each unquoted occurrence in the English excuses one elided match, so repeating it is still caught.
    unquoted = ATTRIBUTE_BREAK.sub(" ", source.lower())
    used = {}
    count = 0
    for match in ATTRIBUTE_BREAK.finditer(translation):
        if ELISION.match(translation, match.start()):
            tail = re.escape(match.group()[1:].lstrip(" \t\n\r\f\v/").lower())
            if used.get(tail, 0) < len(re.findall(r"(?<![-\w:.])" + tail, unquoted)):
                used[tail] = used.get(tail, 0) + 1
                continue
        count += 1
    return count


def urls(text):
    # Not folded as domains() is: "（" would become "(", which a URL can hold, and a host split by a
    # full-width full stop is caught as a domain.
    # Without the characters that do not show, which would otherwise end a URL where a reader sees none.
    text = HIDDEN.sub("", unescaped(text)).lower()
    # No host starts with "-", so "file://-protokolla" is the bare scheme with a case ending.
    found = {re.sub(r"(//)-.*", r"\1", url).rstrip(".,;:!?)]}") for url in URL.findall(text)}
    # A URL parser drops tabs and line breaks, so "java\tscript:" is javascript:. Only script schemes are
    # looked for this way, as joining lines would also run a word into a URL on the next line.
    return found | set(SCRIPT_SCHEME.findall(re.sub(r"[\t\n\r]", "", text)))


def domains(text):
    # "%1$smatomo.org%2$s" is matomo.org between two placeholders.
    # As a reader sees it: without characters that do not show, such as "evil&#8203;.com"'s, and with
    # full-width letters and full stops as ASCII.
    text = FULL_STOP.sub(".", HIDDEN.sub("", unescaped(text)).translate(FULL_WIDTH_ASCII))
    text = SUFFIX.sub(" ", PREFIX.sub(r"\1 ", PERCENT.sub(" ", text)))
    return set(DOMAIN.findall(text.lower()))


def marks_between_words(text):
    return Counter(MARK_BETWEEN_WORDS.findall(unescaped(text).translate(FULL_WIDTH_ASCII)))


def problems(translation, source, previous=None):
    """Yields why a translation cannot ship in place of its English source.

    previous is the translation the merge base already ships for the same key, if any, when the English is the same
    as it was then. A domain, URL, number or tag that matches it, such as a localised example domain, is not
    reported again. Placeholders, which can break the page, and checks that find only a marker, such as an override
    character, "{{" or "javascript:", stay against the English, as a kept marker would let anything be put after it.
    """
    if previous is not None and not previous.strip():
        previous = None
    known = previous or ""

    pattern = FORMAT if placeholders(source, ARGUMENT)[0] else PERCENT
    expected, _ = placeholders(source, pattern)
    found, stray = placeholders(translation, pattern)
    if found != expected:
        yield "uses different placeholders from the English"
    elif stray and expected:
        yield "has a % that is neither a placeholder nor written as %%"
    tags, loose = markup(translation)
    known_tags = previous is not None and tags == markup(previous)[0] and not any(RAW_TEXT.match(tag) for tag in tags)
    if tags != markup(source)[0] and not known_tags:
        yield "has different HTML tags or attributes from the English"
    if loose:
        yield "has a < that starts markup outside a tag the English has"
    # Counted rather than compared, as the name can be a translated word: '"Plugins => Add new"'.
    if attribute_breaks(translation, source) > len(ATTRIBUTE_BREAK.findall(source)):
        yield "has a quote followed by an attribute, which the English does not"
    if occurrences(RISKY_ATTRIBUTE, translation.lower()) - occurrences(RISKY_ATTRIBUTE, source.lower()):
        yield "has an event handler or other risky attribute, which the English does not"
    if unsafe_entities(translation) - unsafe_entities(source):
        yield "has an HTML entity for a markup character that the English does not"
    if urls(translation) - (urls(source) | {url for url in urls(known) if not SCRIPT_SCHEME.match(url)}):
        yield "has a link or URL scheme that the English does not"
    if occurrences(TEMPLATE, translation) - occurrences(TEMPLATE, source):
        yield "has template syntax that the English does not"
    if CONTROL.search(unescaped(translation) + referenced(translation)):
        yield "has a control character"
    if occurrences(INVISIBLE, unescaped(translation)) - occurrences(INVISIBLE, unescaped(source)):
        yield "has an invisible or text-reordering character that the English does not"
    if marks_between_words(translation) - marks_between_words(source):
        yield "has a direction mark between two words with no space beside it, which the English does not"
    if domains(translation) - (domains(source) | domains(known)):
        yield "has a domain name or email address that the English does not"
    if new_numbers(translation, source, known):
        yield "has a number of six or more digits that the English does not"
    if len(translation) > max(MIN_LENGTH_LIMIT, LENGTH_RATIO * len(source), len(known)):
        yield "is more than %d times as long as the English" % LENGTH_RATIO
    if source.strip() and not translation.strip():
        yield "is empty, so it shows as blank instead of the English"


def changed_files(base, head, report):
    """Returns the translation files <head> adds or modifies, after reporting anything else it changes."""
    raw = git("diff", "--raw", "--no-renames", "--no-abbrev", "-z", base, head).split(b"\0")
    files = []
    # Each change is ":<old mode> <new mode> <old sha> <new sha> <status>", then its path.
    for meta, path in zip(raw[0::2], raw[1::2]):
        fields = meta.decode("ascii", "replace").lstrip(":").split(" ")
        name = path.decode("utf-8", "replace")
        if len(fields) != 5:
            raise Failure("Could not read git diff --raw.")
        new_mode, status = fields[1], fields[4]
        if name == SOURCE_FILE:
            report.error(name, "The English source strings are changed, which needs a person to review.")
        elif not LANG_FILE.fullmatch(name):
            report.error(name, "Only translation files under lang/ can be approved without a person.")
        elif status not in ("A", "M") or new_mode != "100644":
            report.error(name, "A translation file is deleted or is not a plain file.")
        else:
            files.append(name)
    return files


def check_file(name, merge_base, head, source, source_then, report):
    blob = git("show", "%s:%s" % (head, name))
    try:
        translations = load(blob)
    except UnicodeDecodeError:
        report.error(name, "Not valid UTF-8.")
        return
    except ValueError as error:
        # json's and load()'s messages give a position or a reason, never the file's text.
        report.error(name, "Not valid translation JSON: %s." % error)
        return
    lines = key_lines(blob)
    try:
        before = load(git("show", "%s:%s" % (merge_base, name)))
    except (Failure, UnicodeDecodeError, ValueError):
        before = {}
    for section, strings in translations.items():
        changed = {key: value for key, value in strings.items() if before.get(section, {}).get(key) != value}
        if changed and section not in source:
            report.error(name, "Adds or changes a section that %s at the base does not have." % SOURCE_FILE)
            continue
        for key, value in changed.items():
            line = lines.get((section, key))
            if key not in source[section]:
                report.error(name, "Adds or changes a key that %s at the base does not have." % SOURCE_FILE, line)
                continue
            english = source[section][key]
            # A translation written for different English cannot vouch for what this English needs.
            same_english = source_then.get(section, {}).get(key) == english
            previous = before.get(section, {}).get(key) if same_english else None
            for problem in problems(value, english, previous):
                report.error(name, "%s_%s %s." % (section, key, problem), line)


def main():
    if len(sys.argv) != 3:
        print("Usage: check_translation_update.py <base commit> <head commit>", file=sys.stderr)
        return 2
    base, head = sys.argv[1], sys.argv[2]
    report = Report()
    try:
        merge_base = git("merge-base", base, head).decode().strip()
        # Trusted, and tag-manager's has carried a duplicate key, which PHP reads as the last one too.
        source = load(git("show", "%s:%s" % (base, SOURCE_FILE)), strict=False)
        try:
            source_then = load(git("show", "%s:%s" % (merge_base, SOURCE_FILE)), strict=False)
        except (Failure, UnicodeDecodeError, ValueError):
            source_then = {}
        files = changed_files(merge_base, head, report)
        if not files and not report.problems:
            report.error(None, "The pull request changes no translation file.")
        for name in files:
            check_file(name, merge_base, head, source, source_then, report)
    except (Failure, UnicodeDecodeError, ValueError) as error:
        print("::error::" + escape_data("Could not check the translations: %s" % error))
        return 2
    if report.problems:
        print("%d problem(s) found, so the translations need a person to review them." % report.problems)
        return 1
    print("Checked %d translation file(s): every changed string matches its English source." % len(files))
    return 0


if __name__ == "__main__":
    sys.exit(main())
