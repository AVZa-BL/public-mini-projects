#!/usr/bin/env python3
"""Checks a project folder of this repository: dead links, secret-like files and text, and (with --private-repo) links to a private repository.

    check_public_copy.py PUBLIC_ROOT [--folder meeting-transcriber] [--private-repo OWNER/NAME]... [--links error|warn]

PUBLIC_ROOT is a folder shaped like the public repository: it holds the folder (default meeting-transcriber/) and, for links such
as ../README.md, the repository's own files. It reports

  dead-link        a relative link in a Markdown or HTML file whose target is not in the published copy (a file the exclude list
                   leaves out, a folder outside meeting-transcriber/, a typo). Fragments and queries are ignored, case matters.
                   Code inside an HTML file's <script> elements holds no links, and ./support.js in a design canvas page
                   (*.dc.html) is served by the canvas runtime, so neither is checked.
  broken-symlink   a symbolic link whose target is missing or outside the copy (git stores only the link; the public repository
                   would hold a link to nothing).
  private-link     a URL of the private development repository (github.com/OWNER/NAME in its https, ssh, raw, API and codeload
                   forms, also JSON-escaped or percent-encoded) in any text file: visitors cannot open it.
  secret-file      a file whose name says it holds a credential or a key (.env, .env.example, *.pem, *.key, *.p12, id_ed25519,
                   keystore.properties, Local.xcconfig, ...),
                   whatever it holds, and a symbolic link with such a name (what it points to is published under it). The check goes
                   by the name alone and fails closed: a template or a certificate that is meant to be public is listed in
                   .github/public-sync-exclude.txt, or renamed, on purpose.
  secret-content   text that looks like a credential: a private key (a PEM block also on one line, with \\n escapes, behind comment
                   marks, tags or a log prefix, re-wrapped, or base64-encoded, wrapped over lines or not; an OpenSSH key body
                   without its header lines), or a
                   GitHub, Anthropic, OpenAI, AWS (access key id), Slack, Google, Hugging Face or Stripe token. A value of a token's
                   shape whose last 16 characters have fewer than 6 different ones (xxxx..., 0000...) is a placeholder, no token.
                   Not detected: a key that was hex- or percent-encoded; the bare body of a PKCS#1/PKCS#8 key without its BEGIN line
                   (it looks like a certificate); kinds of credential that the application does not use (AWS secret keys, Slack
                   webhooks, npm or PyPI tokens, JWTs, a password in a URL). The checker is a safety net for accidents, not a defence
                   against someone who hides a key on purpose. A key marker named in prose and followed, on the same line, by a path,
                   a URL or an identifier with capitals and digits can look like a key line: the sync then stops, and the message says
                   what to reword.

Findings print as  path:line: kind: message  and NEVER include the matched text; control characters in a name or a message are shown
as \\xNN. Exit status: 0 when there is nothing to fix, 1 when there is, 2 for a usage error. Secrets are always errors; --links warn
turns the three link kinds into warnings (the sync uses it, so that a documentation link never stops the code from being
published; the pull request check keeps them as errors). In GitHub Actions (GITHUB_ACTIONS=true) findings are workflow annotations.
Text files in UTF-8, UTF-16 and UTF-32 (with a byte-order mark) are read; other binary files and files over 2 MB are not read as text.
"""
import argparse
import codecs
import fnmatch
import os
import re
import sys
import urllib.parse

MAX_CONTENT_BYTES = 2 * 1024 * 1024
LINK_KINDS = ("dead-link", "private-link", "broken-symlink")

# File names (lower case) that hold credentials. *.pub and the like are public and not listed. The phone apps' local signing files
# are named exactly: keystore.properties and signing.properties (Android: the keystore's passwords and alias) and Local.xcconfig
# (iPhone: the Apple team ID); their committed templates (Local.xcconfig.example) are not secret files.
SECRET_FILE_GLOBS = (
    ".env", ".env.*", "*.pem", "*.key", "*.p12", "*.pfx", "*.p8", "*.ppk", "*.jks", "*.keystore", "*.kdbx", "*.mobileprovision",
    "*.keychain", "*.keychain-db", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".netrc", ".pypirc", ".npmrc", ".git-credentials",
    "credentials", "credentials.json", "service-account*.json", "secrets.json", "secrets.yml", "secrets.yaml", "secrets.toml",
    "keystore.properties", "signing.properties", "local.xcconfig",
)

SECRET_FILE_MESSAGE = "the file name says it holds a credential or a key: remove the file, or list it in .github/public-sync-exclude.txt"

# A private key: the BEGIN marker, then (after separators of any kind and header lines such as "Proc-Type: 4,ENCRYPTED") the key text,
# which is a row of long base64 words, whatever stands between them: a line end, a space, a "\n" escape, "//", "<br>", '" +'. The key
# is told from prose by its words: lines of 8 or more characters, one after the other (a few shorter words, such as a log prefix,
# may come before the first, on the same line), 40 or more characters in all with a digit, a capital and a lower-case letter among
# them, before the next line of five hyphens. A document that only mentions the marker, as this
# repository's documentation does, has prose after it: short words, and no row of them that has a digit and a capital.
KEY_MARKER = re.compile(r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----")
KEY_PREFIX = re.compile(r"(?:[^A-Za-z0-9+/=]|[A-Za-z][A-Za-z0-9-]{0,40}:[^\n\\]{0,200}(?:\n|\\n)){0,400}")
BASE64_WORD = re.compile(r"[A-Za-z0-9+/=]+")
KEY_WINDOW = 20000   # characters after the marker that are looked at: a key is found by its first lines
KEY_DECORATION = 4   # a word this long or shorter ("//", "br", "span", the "n" of an escaped newline) is no key text and does not end it
KEY_LINE = 8         # a word at least this long is a line of key text; a shorter one (5 to 7 characters) ends the key once it has started
KEY_LEADING = 6      # ... and before it has started, this many such words may come first: "INFO [worker1] " in front of the first line
KEY_CHARS = 40       # key text needed in all
# The text of an OpenSSH private key starts with the base64 of "openssh-key-v1": found even where its header lines are missing.
OPENSSH_KEY_BODY = re.compile(r"b3BlbnNzaC1rZXktdjE")
# The same text base64-encoded, as in a Kubernetes secret or a CI variable: "-----BEGIN " and, within 40 characters, "PRIVATE". Base64
# spells a text in three ways, by where it starts (its offset in the encoded bytes, modulo 3), so each of the two has three spellings:
# a key at the start of the file is one of them, a key behind a comment or inside a JSON service-account file another. A certificate
# (BEGIN CERTIFICATE) has no "PRIVATE" there.
BASE64_KEY_BLOCK = re.compile(r"(?:LS0tLS1CRUdJTi|LS0tQkVHSU4g|LS0tLUJFR0lO)[A-Za-z0-9+/]{0,40}?(?:UklWQVRF|UFJJVkFURS|SVZBVEUg)")

# A value whose last 16 characters have fewer than 6 different ones (xxxx..., 0000..., AAAA...) is a placeholder, not a credential: a random
# one has 14 or more. The README documents ANTHROPIC_API_KEY, and the next edit may well be a placeholder as long as a key.
PLACEHOLDER_TAIL = 16
PLACEHOLDER_VARIETY = 6

BASE64_KEY_LABEL = "a base64-encoded private key"

# Text patterns, in priority order: one finding per line, naming the first pattern that matched.
CONTENT_PATTERNS = (
    ("a GitHub token (fine-grained)", re.compile(r"\bgithub_pat_[A-Za-z0-9_]{50,}")),
    ("a GitHub token", re.compile(r"\bgh[pousr]_[A-Za-z0-9]{36,}")),
    ("an Anthropic API key", re.compile(r"\bsk-ant-[A-Za-z0-9_-]{32,}")),
    ("an OpenAI-style API key", re.compile(r"\bsk-(?:proj-)?[A-Za-z0-9_-]{40,}")),
    ("an AWS access key id", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("a Slack token", re.compile(r"\bxox[abprs]-[A-Za-z0-9-]{10,}")),
    ("a Google API key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}")),
    ("a Hugging Face token", re.compile(r"\bhf_[A-Za-z0-9]{34,}")),
    ("a Stripe live key", re.compile(r"\b[rs]k_live_[A-Za-z0-9]{20,}")),
    (BASE64_KEY_LABEL, BASE64_KEY_BLOCK),
)

# Link syntax. Every pattern is bounded and starts at a fixed marker, so the time is linear in the size of the text (a pattern that
# starts at every "[" and scans to the end of the line is quadratic).
INLINE_DESTINATION = re.compile(r"(?<!\\)\]\(\s*(<[^<>\n]{0,2000}>|(?:[^()\s\\]|\\.|\([^()\s]{0,200}\)){0,2000})")
REFERENCE_DEFINITION = re.compile(r"^(?:[ \t]*>)*[ \t]{0,3}\[(?!\^)[^\]\n]{1,200}\]:[ \t]*(<[^>\n]{0,2000}>|\S{1,2000})", re.M)
AUTOLINK = re.compile(r"<([A-Za-z][A-Za-z0-9+.-]{0,40}:[^<>\s]{1,2000})>")
HTML_ATTRIBUTE = re.compile(r"""\b(?:href|src|poster|data|cite|action)\s*=\s*(?:"([^"\n]{0,2000})"|'([^'\n]{0,2000})'|([^\s"'=<>`]{1,2000}))""", re.I)
HTML_SRCSET = re.compile(r"""\bsrcset\s*=\s*(?:"([^"]{0,4000})"|'([^']{0,4000})')""", re.I)
FENCE = re.compile(r"^(?:[ \t]*>)*[ \t]*(`{3,}|~{3,})")
LIST_ITEM = re.compile(r"^[ \t]*(?:[-*+]|\d{1,9}[.)])[ \t]+")
INLINE_CODE = re.compile(r"(?<!`)(`{1,16})(?!`).+?(?<!`)\1(?!`)")   # a run of backticks opens a span that the next run of the same length closes
SCHEME = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f]")
BYTE_ORDER_MARKS = ((codecs.BOM_UTF32_LE, "utf-32"), (codecs.BOM_UTF32_BE, "utf-32"), (codecs.BOM_UTF16_LE, "utf-16"),
                    (codecs.BOM_UTF16_BE, "utf-16"), (codecs.BOM_UTF8, "utf-8-sig"))


def key_text_after(text, start):
    """Whether the text from `start`, right behind a BEGIN ... PRIVATE KEY marker, is key text and not prose."""
    end = start + KEY_WINDOW
    position = KEY_PREFIX.match(text, start, end).end()
    stop = text.find("-----", position, end)   # key text has no five hyphens: the next armor line (an END line, another block) ends it
    if stop != -1:
        end = stop
    words, leading, leading_at = [], 0, None
    for found in BASE64_WORD.finditer(text, position, end):
        word = found.group()
        core = len(word.strip("/+="))
        if core <= KEY_DECORATION:
            continue
        if core < KEY_LINE:
            leading += 1
            if words or leading > KEY_LEADING:
                break
            if leading_at is None:
                leading_at = found.start()
            continue
        if not words and leading_at is not None and "\n" in text[leading_at:found.start()]:
            break   # ordinary words on one line, a long word on a later one: prose, and then something else (a path, a public key)
        words.append(word)
    joined = "".join(words)
    return (len(joined) >= KEY_CHARS and any(c.isdigit() for c in joined)
            and any(c.isupper() for c in joined) and any(c.islower() for c in joined))


class Finding(object):
    __slots__ = ("kind", "path", "line", "message")

    def __init__(self, kind, path, line, message):
        self.kind, self.path, self.line, self.message = kind, path, line, message

    def __repr__(self):
        return "Finding(%r, %r, %r, %r)" % (self.kind, self.path, self.line, self.message)


def credential_in(pattern, line):
    """Whether the line has a match of the pattern that is not a placeholder."""
    return any(len(set(match.group()[-PLACEHOLDER_TAIL:])) >= PLACEHOLDER_VARIETY for match in pattern.finditer(line))


def credential_message(what):
    return "looks like %s: remove it, and replace the credential if it was real" % what


WHITE_SPACE_OUT = {ord(c): None for c in " \t\n\r\f\v"}
NOT_WHITE_SPACE = re.compile(r"[^ \t\n\r\f\v]+")


def wrapped_key_lines(text):
    """The line of every encoded private key marker in the text read without its white space: the tools that encode wrap their output
    (GNU base64 and Python's encodebytes at 76 characters), a YAML block indents it, and the marker can stand across the break."""
    squeezed = text.translate(WHITE_SPACE_OUT)
    wanted = iter([match.start() for match in BASE64_KEY_BLOCK.finditer(squeezed)])
    target = next(wanted, None)
    lines = []
    kept, line_at, line_no = 0, 0, 1
    for run in NOT_WHITE_SPACE.finditer(text):
        if target is None:
            break
        length = run.end() - run.start()
        while target is not None and target < kept + length:
            original = run.start() + target - kept
            line_no += text.count("\n", line_at, original)
            line_at = original
            lines.append(line_no)
            target = next(wanted, None)
        kept += length
    return lines


def private_url_pattern(repo):
    """github.com/OWNER/NAME in its https and ssh spellings (git@github.com:OWNER/NAME), also on the raw, API and codeload hosts, with
    the slashes plain, JSON-escaped (\\/) or percent-encoded. Not followed by more of a name: NAME-extra and NAME.github.io are other
    repositories, NAME.git and a full stop at the end of a sentence are this one."""
    owner, name = repo.split("/", 1)
    slash = r"(?:/|\\/|%2[Ff])"
    hosts = (r"(?:github\.com(?:" + slash + r"|:)|raw\.githubusercontent\.com" + slash + r"|api\.github\.com" + slash + "repos" + slash
             + r"|codeload\.github\.com" + slash + ")")
    return re.compile(hosts + re.escape(owner) + slash + re.escape(name)
                      + r"(?![A-Za-z0-9_-])(?!\.(?!git(?![A-Za-z0-9_-]))[A-Za-z0-9])", re.I)


def plain(text):
    """Text for the output: control characters (a newline in a file name, an escape sequence in a link) are shown as \\xNN, so that
    nothing in a repository can add a line, a workflow command or a terminal escape to what this prints."""
    return CONTROL.sub(lambda match: "\\x%02x" % ord(match.group()), text)


def shown(target):
    """A link target as it may appear in a message: not when it looks like a credential (nothing matched may reach a log)."""
    if "PRIVATE KEY" in target or re.fullmatch(r"[A-Za-z0-9+_=-]{32,}", target) or any(p.search(target) for _, p in CONTENT_PATTERNS):
        return "(text that looks like a credential)"
    return target


def read_text(path):
    """The file's text, or None for a binary, unreadable or very large file. UTF-16 and UTF-32 (with a byte-order mark) are read."""
    try:
        if os.path.getsize(path) > MAX_CONTENT_BYTES:
            return None
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError:
        return None
    for mark, encoding in BYTE_ORDER_MARKS:
        if data.startswith(mark):
            return data.decode(encoding, "replace")
    if b"\0" in data[:8192]:
        return None
    return data.decode("utf-8", "replace")


def blank(text):
    """The same text with every character but the line breaks replaced by a space: what was there is gone, the line numbers are not."""
    return re.sub(r"[^\n]", " ", text)


def blank_comments(text):
    """The text with every HTML comment blanked (see blank). Linear: a comment that is never closed is left as it is, and so is
    everything after it (no later opener can have a closer either)."""
    parts, position = [], 0
    while True:
        start = text.find("<!--", position)
        if start == -1:
            break
        end = text.find("-->", start + 4)
        if end == -1:
            break
        parts.append(text[position:start])
        parts.append(blank(text[start:end + 3]))
        position = end + 3
    parts.append(text[position:])
    return "".join(parts)


SCRIPT_OPEN = re.compile(r"<script\b[^>]{0,2000}>", re.I)
SCRIPT_CLOSE = re.compile(r"</script\s*>", re.I)

# A Claude design canvas page (*.dc.html) loads ./support.js, which the canvas runtime serves next to it: no file of the repository.
CANVAS_RUNTIME_FILES = {"support.js", "./support.js"}


def blank_script_bodies(text):
    """The text with the body of every <script> element blanked (see blank), so that code such as `const data = x` is not read as an
    HTML attribute. The opening tag itself, with its src, stays. Linear: a script that is never closed is blanked to the end."""
    parts, position = [], 0
    while True:
        opened = SCRIPT_OPEN.search(text, position)
        if not opened:
            break
        closed = SCRIPT_CLOSE.search(text, opened.end())
        end = closed.start() if closed else len(text)
        parts.append(text[position:opened.end()])
        parts.append(blank(text[opened.end():end]))
        position = end
    parts.append(text[position:])
    return "".join(parts)


def prose(text):
    """Markdown with what GitHub does not render as links blanked out, keeping every line where it was: fenced code (also in block
    quotes and lists), indented code blocks (not inside a list), code spans, and HTML comments."""
    lines = text.split("\n")
    out = []
    fence = None
    in_list = False
    in_code_block = False
    previous_blank = True
    for line in lines:
        marker = FENCE.match(line)
        if fence is not None:
            if marker and marker.group(1)[0] == fence[0] and len(marker.group(1)) >= len(fence):
                fence = None
            out.append("")
            continue
        if marker:
            fence = marker.group(1)
            out.append("")
            continue
        if not line.strip():
            out.append("")
            previous_blank = True
            continue
        indented = line.startswith(("    ", "\t"))
        if LIST_ITEM.match(line):
            in_list = True
            in_code_block = False
        elif not line.startswith((" ", "\t")):
            in_list = False
            in_code_block = False
        if indented and not in_list and (previous_blank or in_code_block):
            in_code_block = True
            out.append("")
            previous_blank = False
            continue
        previous_blank = False
        out.append(INLINE_CODE.sub(lambda match: blank(match.group()), line))
    return blank_comments("\n".join(out))


def extract_links(text, is_markdown):
    """(line number, target) of every link in Markdown or HTML text."""
    if is_markdown:
        cleaned = prose(text)
        found = [(m.start(1), m.group(1)) for pattern in (INLINE_DESTINATION, REFERENCE_DEFINITION, AUTOLINK) for m in pattern.finditer(cleaned)]
    else:
        cleaned = blank_script_bodies(blank_comments(text))
        found = []
    for m in HTML_ATTRIBUTE.finditer(cleaned):
        found.append((m.start(), m.group(1) or m.group(2) or m.group(3)))
    for m in HTML_SRCSET.finditer(cleaned):
        for candidate in (m.group(1) or m.group(2)).split(","):
            parts = candidate.split()
            if parts:
                found.append((m.start(), parts[0]))
    links = []
    line_at, line_no = 0, 1
    for offset, target in sorted(found, key=lambda item: item[0]):   # the lines are counted on from the last link: linear, not once per link from the top
        target = target.strip()
        if target.startswith("<") and target.endswith(">"):
            target = target[1:-1].strip()
        if target:
            line_no += cleaned.count("\n", line_at, offset)
            line_at = offset
            links.append((line_no, target))
    return sorted(links)


def inside(root, path):
    return path == root or path.startswith(root + os.sep)


def exists_exactly(root, path, cache=None):
    """Whether path (below root) exists with exactly this spelling (case matters on GitHub, whatever the local file system does) and,
    where a part of it is a symbolic link, that the link leads to something inside the copy."""
    relative = os.path.relpath(path, root)
    current = root
    for part in relative.split(os.sep):
        if part in ("", "."):
            continue
        try:
            names = cache.get(current) if cache is not None else None
            if names is None:
                names = frozenset(os.listdir(current))
                if cache is not None:
                    cache[current] = names
            if part not in names:
                return False
        except OSError:
            return False
        current = os.path.join(current, part)
        if os.path.islink(current):
            target = os.path.realpath(current)
            if not os.path.exists(target) or not inside(root, target):
                return False
    return True


def link_resolves(root, file_path, target, cache=None):
    clean = urllib.parse.unquote(re.split(r"[#?]", target, maxsplit=1)[0])
    if not clean:
        return True
    if clean.startswith("/"):
        resolved = os.path.normpath(os.path.join(root, clean.lstrip("/")))
    else:
        resolved = os.path.normpath(os.path.join(os.path.dirname(file_path), clean))
    if not inside(root, resolved):
        return False
    return exists_exactly(root, resolved, cache)


def is_secret_file_name(name):
    lower = name.lower()
    return any(fnmatch.fnmatchcase(lower, pattern) for pattern in SECRET_FILE_GLOBS)


def scan(root, folder, private_repos):
    """All findings in root/folder, sorted by file and line. root is where relative links such as ../README.md end up."""
    root = os.path.realpath(root)
    base = os.path.join(root, folder)
    private = [(repo, private_url_pattern(repo)) for repo in private_repos]
    findings = []
    seen = set()
    listings = {}   # directory -> its names, read once for all the links of the scan

    def add(kind, path, line, message):
        key = (kind, path, line, message)
        if key not in seen:
            seen.add(key)
            findings.append(Finding(kind, path, line, message))

    for folder_path, dirs, names in os.walk(base):
        dirs[:] = sorted(d for d in dirs if d != ".git")
        for name in sorted(names + [d for d in dirs if os.path.islink(os.path.join(folder_path, d))]):
            path = os.path.join(folder_path, name)
            rel = os.path.relpath(path, root).replace(os.sep, "/")
            if os.path.islink(path):
                target = os.path.realpath(path)
                if not os.path.exists(target) or not inside(root, target):
                    add("broken-symlink", rel, None, "a symbolic link whose target is missing or outside the published copy")
                if is_secret_file_name(name):   # what it points to is published under this name
                    add("secret-file", rel, None, SECRET_FILE_MESSAGE)
                continue
            text = read_text(path)
            if is_secret_file_name(name):
                add("secret-file", rel, None, SECRET_FILE_MESSAGE)
            if text is None:
                continue
            line_at, line_no, key_found = 0, 1, False
            for marker in KEY_MARKER.finditer(text):
                line_no += text.count("\n", line_at, marker.start())
                line_at = marker.start()
                if key_text_after(text, marker.end()):
                    key_found = True
                    add("secret-content", rel, line_no, "looks like a private key: remove it, and replace the key if it was real")
            for wrapped_line in wrapped_key_lines(text):
                add("secret-content", rel, wrapped_line, credential_message(BASE64_KEY_LABEL))
            body = None if key_found else OPENSSH_KEY_BODY.search(text)
            if body:
                add("secret-content", rel, text.count("\n", 0, body.start()) + 1,
                    "looks like the text of an OpenSSH private key: remove it, and replace the key if it was real")
            for number, line in enumerate(text.split("\n"), 1):   # line feeds only, as GitHub counts (not splitlines: it also splits at \x0c, \x0b ...)
                for what, pattern in CONTENT_PATTERNS:
                    if credential_in(pattern, line):
                        add("secret-content", rel, number, credential_message(what))
                        break
                for repo, pattern in private:
                    if pattern.search(line):
                        add("private-link", rel, number, "URL of the private repository %s, which visitors cannot open" % repo)
            lower = name.lower()
            if lower.endswith((".md", ".markdown", ".html", ".htm")):
                for number, target in extract_links(text, not lower.endswith((".html", ".htm"))):
                    if SCHEME.match(target) or target.startswith("//") or target.startswith("#"):
                        continue
                    if lower.endswith(".dc.html") and target in CANVAS_RUNTIME_FILES:
                        continue
                    if not link_resolves(root, path, target, listings):
                        add("dead-link", rel, number, "the link to '%s' does not lead to a file or folder of the published copy" % shown(target))
    return sorted(findings, key=lambda f: (f.path, f.line or 0, f.kind))


def escape_data(text):
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def escape_property(text):
    return escape_data(text).replace(":", "%3A").replace(",", "%2C")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("root", help="a folder shaped like the public repository")
    parser.add_argument("--folder", default="meeting-transcriber", help="the published folder inside it (default: %(default)s)")
    parser.add_argument("--private-repo", action="append", metavar="OWNER/NAME",
                        help="a private repository whose URLs must not appear (repeatable; none by default)")
    parser.add_argument("--links", choices=("error", "warn"), default="error", help="whether dead and private links fail the check")
    args = parser.parse_args(argv)
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(errors="backslashreplace")  # a file name that is not valid text must not crash the report

    private_repos = args.private_repo or []
    for repo in private_repos:
        if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", repo):
            print("not an OWNER/NAME repository: %s" % repo, file=sys.stderr)
            return 2
    if not os.path.isdir(args.root):
        print("not a folder: %s" % args.root, file=sys.stderr)
        return 2
    if not os.path.isdir(os.path.join(args.root, args.folder)):
        print("%s has no %s/ inside" % (args.root, args.folder), file=sys.stderr)
        return 2

    findings = scan(args.root, args.folder, private_repos)
    actions = os.environ.get("GITHUB_ACTIONS") == "true"
    errors = 0
    warnings = 0
    for finding in findings:
        level = "warning" if (finding.kind in LINK_KINDS and args.links == "warn") else "error"
        errors += level == "error"
        warnings += level == "warning"
        path, message = plain(finding.path), plain(finding.message)
        if actions:
            line = "" if finding.line is None else ",line=%d" % finding.line
            print("::%s file=%s%s::%s" % (level, escape_property(path), line, escape_data("%s: %s" % (finding.kind, message))))
        else:
            where = path if finding.line is None else "%s:%d" % (path, finding.line)
            print("%s: %s: %s%s" % (where, finding.kind, message, "" if level == "error" else " (warning)"))
    if not findings:
        print("%s/: no findings (dead links, links to the private repository, secret-like files and text)" % args.folder)
    else:
        print("%d finding(s): %d error(s), %d warning(s)" % (len(findings), errors, warnings))
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
