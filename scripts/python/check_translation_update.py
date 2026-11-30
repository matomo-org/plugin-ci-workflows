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
from collections import Counter

LANG_FILE = re.compile(r"lang/[a-z]{2,3}(?:[-_][A-Za-z0-9]+)*\.json")
SOURCE_FILE = "lang/en.json"
# What can be printed of a file name or key: anything else stands in as a placeholder.
PRINTABLE = re.compile(r"[A-Za-z0-9_./-]{1,200}")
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
RISKY_ATTRIBUTE = re.compile(
    r"(?<![-\w:.])(?:on[a-z]+|style|href|src|srcset|action|formaction|xlink:href|background|poster)\s*=(?!\s*>)",
    re.IGNORECASE,
)
ENTITY = re.compile(r"&(?:#[0-9]+|#[xX][0-9A-Fa-f]+|[A-Za-z][A-Za-z0-9]*);?")
# A URL ends at the first character a URL cannot hold unencoded, such as a space or a CJK bracket.
URL_BODY = r"[A-Za-z0-9\-._~:/?#\[\]@!$&()*+,;=%]*"
URL = re.compile(rf"(?:[A-Za-z][A-Za-z0-9+.-]*:)?//{URL_BODY}|www\.{URL_BODY}|(?:javascript|data|vbscript):", re.IGNORECASE)
SCRIPT_SCHEME = re.compile(r"(?:javascript|data|vbscript):")
TEMPLATE = re.compile(r"\{\{|\{%|\$\{")
# A lone surrogate is valid JSON to Python, but PHP's json_decode rejects the whole file over it.
CONTROL = re.compile(r"[\x00-\x08\x0b-\x1f\x7f-\x9f\ud800-\udfff]")
# Characters that do not show, or that reorder the text around them, so what a reader sees is not what
# is there. The zero-width joiner and non-joiner are left out: Persian and Indic spelling needs them.
INVISIBLE = re.compile(r"[؜​‎‏‪-‮⁠-⁩﻿]")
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
# INVISIBLE, plus the soft hyphen and the joiners it allows, none of which shows inside a domain.
HIDDEN = re.compile(INVISIBLE.pattern[:-1] + "­‌‍]")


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

    def error(self, path, message):
        self.problems += 1
        if path is None:
            print("::error::" + escape_data(message))
        else:
            print("::error file=%s::%s" % (escape_property(printable(path)), escape_data(message)))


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


def markup(text):
    # <br>, <br/> and <br /> are the same tag.
    tags = Counter(SELF_CLOSE.sub(">", " ".join(tag.split())) for tag in TAG.findall(text))
    return tags, bool(MARKUP_START.search(TAG.sub("", text)))


def occurrences(pattern, text):
    # Counted, so one in the English cannot cover more added in the translation.
    return Counter(" ".join(found.split()) for found in pattern.findall(text))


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


def urls(text):
    # Not folded as domains() is: "（" would become "(", which a URL can hold, and a host split by a
    # full-width full stop is caught as a domain.
    text = unescaped(text).lower()
    # No host starts with "-", so "file://-protokolla" is the bare scheme with a case ending.
    found = {re.sub(r"(//)-.*", r"\1", url).rstrip(".,;:!?)]}") for url in URL.findall(text)}
    # A URL parser drops tabs and line breaks, so "java\tscript:" is javascript:. Only script schemes are
    # looked for this way, as joining lines would also run a word into a URL on the next line.
    return found | set(SCRIPT_SCHEME.findall(re.sub(r"[\t\n\r]", "", text)))


def domains(text):
    # "%1$smatomo.org%2$s" is matomo.org between two placeholders.
    # As a reader sees it: without characters that do not show, such as "evil&#8203;.com"'s, and with
    # full-width letters and full stops as ASCII.
    text = HIDDEN.sub("", unescaped(text)).translate(FULL_WIDTH_ASCII)
    return set(DOMAIN.findall(PERCENT.sub(" ", FULL_STOP.sub(".", text)).lower()))


def problems(translation, source):
    """Yields why a translation cannot ship in place of its English source."""
    pattern = FORMAT if placeholders(source, ARGUMENT)[0] else PERCENT
    expected, _ = placeholders(source, pattern)
    found, stray = placeholders(translation, pattern)
    if found != expected:
        yield "uses different placeholders from the English"
    elif stray and expected:
        yield "has a % that is neither a placeholder nor written as %%"
    tags, loose = markup(translation)
    if tags != markup(source)[0]:
        yield "has different HTML tags or attributes from the English"
    if loose:
        yield "has a < that starts markup outside a tag the English has"
    # Counted rather than compared, as the name can be a translated word: '"Plugins => Add new"'.
    if len(ATTRIBUTE_BREAK.findall(translation)) > len(ATTRIBUTE_BREAK.findall(source)):
        yield "has a quote followed by an attribute, which the English does not"
    if occurrences(RISKY_ATTRIBUTE, translation.lower()) - occurrences(RISKY_ATTRIBUTE, source.lower()):
        yield "has an event handler or other risky attribute, which the English does not"
    if unsafe_entities(translation) - unsafe_entities(source):
        yield "has an HTML entity for a markup character that the English does not"
    if urls(translation) - urls(source):
        yield "has a link or URL scheme that the English does not"
    if occurrences(TEMPLATE, translation) - occurrences(TEMPLATE, source):
        yield "has template syntax that the English does not"
    if CONTROL.search(translation):
        yield "has a control character"
    if occurrences(INVISIBLE, translation) - occurrences(INVISIBLE, source):
        yield "has an invisible or text-reordering character that the English does not"
    if domains(translation) - domains(source):
        yield "has a domain name or email address that the English does not"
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


def check_file(name, merge_base, head, source, report):
    try:
        translations = load(git("show", "%s:%s" % (head, name)))
    except UnicodeDecodeError:
        report.error(name, "Not valid UTF-8.")
        return
    except ValueError as error:
        # json's and load()'s messages give a position or a reason, never the file's text.
        report.error(name, "Not valid translation JSON: %s." % error)
        return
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
            if key not in source[section]:
                report.error(name, "Adds or changes a key that %s at the base does not have." % SOURCE_FILE)
                continue
            for problem in problems(value, source[section][key]):
                report.error(name, "%s_%s %s." % (section, key, problem))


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
        files = changed_files(merge_base, head, report)
        if not files and not report.problems:
            report.error(None, "The pull request changes no translation file.")
        for name in files:
            check_file(name, merge_base, head, source, report)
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
