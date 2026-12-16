#!/usr/bin/env python3
"""Tests for check_public_copy.py.   python3 .github/scripts/test_check_public_copy.py

Secret-looking strings are built from pieces at run time, so that this file holds no literal token (GitHub's push protection and
other scanners would flag one, and that would be a false alarm).
"""
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import check_public_copy as checker  # noqa: E402

PRIVATE = "example-owner/private-dev"


SCRIPT = os.path.join(HERE, "check_public_copy.py")


def run_checker(*args, env=None, timeout=None, text=True):
    """The checker as a command, with the runner's GITHUB_ACTIONS and GITHUB_REPOSITORY removed: they change what it prints and
    checks, and the tests must read the same output on a laptop and on an Actions runner."""
    base = {k: v for k, v in os.environ.items() if k not in ("GITHUB_REPOSITORY", "GITHUB_ACTIONS")}
    base.update(env or {})
    return subprocess.run([sys.executable, SCRIPT, *args], capture_output=True, text=text, env=base, timeout=timeout)


def make_tree(files):
    """A public-repository-shaped tree in a temporary folder: files maps 'path/under/root' to text (or bytes)."""
    root = tempfile.mkdtemp(prefix="pubcopy-")
    for rel, content in files.items():
        path = os.path.join(root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        mode = "wb" if isinstance(content, bytes) else "w"
        with open(path, mode) as handle:
            handle.write(content)
    return root


def scan(files, **options):
    root = make_tree(files)
    return checker.scan(root, "meeting-transcriber", [PRIVATE], **options)


def kinds(findings):
    return sorted(f.kind for f in findings)


def token(prefix, body):
    return prefix + body


class Links(unittest.TestCase):
    def test_a_clean_tree_has_no_findings(self):
        self.assertEqual(scan({"README.md": "# root\n", "meeting-transcriber/README.md": "See [the overview](OVERVIEW.md).\n",
                               "meeting-transcriber/OVERVIEW.md": "text\n"}), [])

    def test_a_dead_relative_link_is_reported_with_its_line(self):
        found = scan({"meeting-transcriber/README.md": "line one\nSee [gone](MISSING.md) here.\n"})
        self.assertEqual(kinds(found), ["dead-link"])
        self.assertEqual((found[0].path, found[0].line), ("meeting-transcriber/README.md", 2))

    def test_links_with_fragments_queries_and_url_escapes_resolve(self):
        files = {"meeting-transcriber/README.md": "[a](OVERVIEW.md#section) [b](OVERVIEW.md?plain=1) [c](my%20file.md)\n",
                 "meeting-transcriber/OVERVIEW.md": "x\n", "meeting-transcriber/my file.md": "x\n"}
        self.assertEqual(scan(files), [])

    def test_a_link_to_a_folder_resolves(self):
        self.assertEqual(scan({"meeting-transcriber/README.md": "[app](app/) [app2](app)\n", "meeting-transcriber/app/x.txt": "x"}), [])

    def test_case_matters_like_on_github(self):
        found = scan({"meeting-transcriber/README.md": "[x](overview.md)\n", "meeting-transcriber/OVERVIEW.md": "x\n"})
        self.assertEqual(kinds(found), ["dead-link"])

    def test_images_reference_definitions_and_html_are_checked(self):
        files = {"meeting-transcriber/README.md": '![pic](pics/a.png)\n[ref]: nowhere.md\n<a href="gone.html">x</a> <img src=\'gone.png\'>\n'}
        self.assertEqual(kinds(scan(files)), ["dead-link"] * 4)

    def test_html_files_are_checked_too(self):
        self.assertEqual(kinds(scan({"meeting-transcriber/page.html": '<a href="nope.html">x</a>'})), ["dead-link"])

    def test_code_in_an_html_script_is_not_a_link_but_the_script_src_is(self):
        page = '<script src="gone.js"></script>\n<script>\nconst DATA = /*x*/{"a": 1};\nvar data=other;\n</script>\n<a href="gone.html">x</a>'
        found = scan({"meeting-transcriber/page.html": page})
        self.assertEqual([(f.kind, f.line) for f in found], [("dead-link", 1), ("dead-link", 6)])

    def test_a_script_that_is_never_closed_hides_no_later_tag_before_it(self):
        found = scan({"meeting-transcriber/page.html": '<a href="gone.html">x</a>\n<script>\nconst data = x;\n'})
        self.assertEqual([f.line for f in found], [1])

    def test_a_design_canvas_page_may_load_the_runtime_support_file(self):
        page = '<script src="./support.js"></script><a href="Other.dc.html">x</a>'
        self.assertEqual(scan({"meeting-transcriber/Main.dc.html": page, "meeting-transcriber/Other.dc.html": "x"}), [])
        self.assertEqual(kinds(scan({"meeting-transcriber/page.html": '<script src="./support.js"></script>'})), ["dead-link"])

    def test_links_in_code_are_not_links(self):
        text = "`[x](nowhere.md)`\n\n```\n[y](nowhere2.md)\n```\n\n~~~\n[z](nowhere3.md)\n~~~\nreal [w](nowhere4.md)\n"
        found = scan({"meeting-transcriber/README.md": text})
        self.assertEqual([f.line for f in found], [10])

    def test_anchors_mail_and_ordinary_web_links_are_not_checked(self):
        text = "[a](#top) [b](mailto:x@example.com) [c](https://example.com/page) [d](//example.com/x)\n"
        self.assertEqual(scan({"meeting-transcriber/README.md": text}), [])

    def test_a_link_to_the_root_readme_needs_it_to_exist(self):
        text = "[home](../README.md)\n"
        self.assertEqual(scan({"README.md": "x", "meeting-transcriber/README.md": text}), [])
        self.assertEqual(kinds(scan({"meeting-transcriber/README.md": text})), ["dead-link"])

    def test_a_link_out_of_the_repository_is_dead(self):
        self.assertEqual(kinds(scan({"meeting-transcriber/README.md": "[x](../../outside.md)\n"})), ["dead-link"])

    def test_a_link_to_a_folder_that_is_not_published_is_dead(self):
        self.assertEqual(kinds(scan({"meeting-transcriber/README.md": "[launcher](../launcher/README.md)\n"})), ["dead-link"])

    def test_root_relative_links(self):
        files = {"meeting-transcriber/README.md": "[ok](/meeting-transcriber/OVERVIEW.md) [bad](/missing.md)\n", "meeting-transcriber/OVERVIEW.md": "x"}
        self.assertEqual(kinds(scan(files)), ["dead-link"])


class PrivateRepository(unittest.TestCase):
    def test_links_to_the_private_repository_are_reported(self):
        text = ("[a](https://github.com/example-owner/private-dev/actions/workflows/x.yml)\n"
                "[b](https://raw.githubusercontent.com/EXAMPLE-owner/PRIVATE-DEV/main/x)\n"
                "<https://github.com/example-owner/private-dev>\n"
                '<a href="https://github.com/example-owner/private-dev/issues">x</a>\n')
        self.assertEqual(kinds(scan({"meeting-transcriber/README.md": text})), ["private-link"] * 4)

    def test_other_repositories_of_the_same_owner_are_fine(self):
        text = ("[a](https://github.com/AVZa-BL/public-mini-projects/tree/main/meeting-transcriber)\n"
                "[b](https://github.com/example-owner/private-dev-extra)\n[c](https://github.com/Other/private-dev)\n")
        self.assertEqual(scan({"meeting-transcriber/README.md": text}), [])

    def test_a_private_url_in_a_source_file_is_reported(self):
        found = scan({"meeting-transcriber/app/Engine.swift": 'static let projectURL = "https://github.com/example-owner/private-dev/tree/main/x"\n'})
        self.assertEqual(kinds(found), ["private-link"])
        self.assertEqual(found[0].line, 1)

    def test_the_name_without_a_url_is_not_a_link(self):
        self.assertEqual(scan({"meeting-transcriber/README.md": "Built from the example-owner/private-dev repository.\n"}), [])

    def test_no_private_repository_given_means_no_such_check(self):
        root = make_tree({"meeting-transcriber/README.md": "[a](https://github.com/example-owner/private-dev/x)\n"})
        self.assertEqual(checker.scan(root, "meeting-transcriber", []), [])


class SecretFiles(unittest.TestCase):
    def test_files_that_hold_secrets_by_their_name(self):
        names = [".env", ".env.local", "deploy/server.pem", "a/b/signing.p12", "key.key", "id_ed25519", "id_rsa", "x.keystore", ".netrc",
                 "credentials.json", "service-account-prod.json", "app.mobileprovision", "SIGNING.P12"]
        for name in names:
            with self.subTest(name=name):
                found = scan({"meeting-transcriber/" + name: "x"})
                self.assertEqual(kinds(found), ["secret-file"], name)

    def test_ordinary_files_are_not_flagged(self):
        names = ["README.md", "id_ed25519.pub", "environment.md", "env.py", "keyboard.txt", "monkey.py", "requirements.txt", "tools/win_probe.py"]
        for name in names:
            with self.subTest(name=name):
                self.assertEqual(scan({"meeting-transcriber/" + name: "x"}), [], name)

    def test_the_phone_apps_signing_files_are_secret_files_by_their_name(self):
        """Android's keystore passwords (keystore.properties, signing.properties) and the iPhone's team ID (Local.xcconfig), at any
        depth and in any case; whatever they hold, as for the other names."""
        for name in ("android/keystore.properties", "android/app/signing.properties", "ios/Local.xcconfig", "LOCAL.XCCONFIG",
                     "Keystore.Properties"):
            with self.subTest(name=name):
                self.assertEqual(kinds(scan({"meeting-transcriber/" + name: "storePassword=\n"})), ["secret-file"], name)

    def test_the_phone_apps_templates_and_build_settings_are_not_secret_files(self):
        for name in ("ios/Local.xcconfig.example", "ios/project.yml", "android/gradle.properties", "android/settings.gradle.kts",
                     "android/keystore.properties.md", "android/app/build.gradle.kts", "shared/speed_contract.json"):
            with self.subTest(name=name):
                self.assertEqual(scan({"meeting-transcriber/" + name: "x\n"}), [], name)


class SecretContent(unittest.TestCase):
    def test_tokens_are_found(self):
        samples = {
            "a GitHub token": token("gh" + "p_", "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8"),
            "a GitHub token (fine-grained)": token("github" + "_pat_", "A1b2C3d4E5f6G7h8I9j0K1_l2M3n4O5p6Q7r8S9t0U1v2W3x4Y5z6"),
            "an Anthropic API key": token("sk-" + "ant-", "api03-" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6"),
            "an OpenAI-style API key": token("sk" + "-", "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8S9t0U1v2"),
            "an AWS access key id": token("AK" + "IA", "ABCDEFGHIJKLMNOP"),
            "a Slack token": token("xo" + "xb-", "1234567890-abcdefghij"),
            "a Google API key": token("AI" + "za", "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r"),
            "a Hugging Face token": token("h" + "f_", "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7"),
        }
        for what, value in samples.items():
            with self.subTest(what=what):
                found = scan({"meeting-transcriber/notes.md": "first line\nexport X=%s\n" % value})
                self.assertEqual(kinds(found), ["secret-content"], what)
                self.assertEqual(found[0].line, 2)
                self.assertIn(what, found[0].message)

    def test_a_private_key_block_is_found_but_a_mention_of_its_header_is_not(self):
        header = "-----BEGIN " + "OPENSSH PRIVATE KEY-----"
        body = "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n"
        found = scan({"meeting-transcriber/leak.txt": "text\n%s\n%s-----END OPENSSH PRIVATE KEY-----\n" % (header, body)})
        self.assertEqual(kinds(found), ["secret-content"])
        self.assertEqual(found[0].line, 2)
        self.assertEqual(scan({"meeting-transcriber/doc.md": "The secret starts with %s and ends with the END line.\n" % header}), [])
        pem = "-----BEGIN " + "RSA PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,ABCDEF\n\n" + body
        self.assertEqual(kinds(scan({"meeting-transcriber/old.pem.txt": pem})), ["secret-content"])

    def test_private_keys_in_other_shapes_are_found(self):
        header = "-----BEGIN " + "PRIVATE KEY-----"
        footer = "-----END " + "PRIVATE KEY-----"
        body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7"
        shapes = {
            "escaped newlines in a JSON string": '{"private_key": "%s\\n%s\\n%s\\n"}\n' % (header, body, footer),
            "one line, separated by spaces": "KEY=%s %s %s\n" % (header, body, footer),
            "lines behind comment marks": "# %s\n# %s\n# %s\n" % (header, body, footer),
            "a quoted value with escaped newlines": 'KEY="%s\\n%s"\n' % (header, body),
            "an indented YAML block": "key: |\n  %s\n  %s\n  %s\n" % (header, body, footer),
            "Windows line ends": "%s\r\n%s\r\n%s\r\n" % (header, body, footer),
            "an encrypted block with header lines and escaped newlines":
                '"%s\\nProc-Type: 4,ENCRYPTED\\nDEK-Info: AES-128-CBC,ABCDEF0123\\n\\n%s"\n' % (header, body),
        }
        for what, text in shapes.items():
            with self.subTest(what=what):
                found = scan({"meeting-transcriber/notes.txt": text})
                self.assertEqual(kinds(found), ["secret-content"], what)

    def test_a_base64_encoded_key_file_is_found(self):
        import base64
        for kind in ("PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "OPENSSH PRIVATE KEY", "ENCRYPTED PRIVATE KEY"):
            with self.subTest(kind=kind):
                pem = "-----BEGIN %s-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\n-----END %s-----\n" % (kind, kind)
                encoded = base64.b64encode(pem.encode()).decode()
                found = scan({"meeting-transcriber/secret.yaml": "data:\n  key: %s\n" % encoded})
                self.assertEqual(kinds(found), ["secret-content"], kind)
        certificate = base64.b64encode(b"-----BEGIN CERTIFICATE-----\nMIIC...\n-----END CERTIFICATE-----\n").decode()
        self.assertEqual(scan({"meeting-transcriber/cert.yaml": "ca: %s\n" % certificate}), [], "a public certificate is not a secret")

    def test_placeholders_and_prose_are_not_flagged(self):
        text = ("export ANTHROPIC_API_KEY=sk-ant-...\nuse a token like ghp_xxxx or hf_xxxx\nthe sk-learn package, the AKIA prefix\n"
                "api_key = os.environ['KEY']\n" + "x" * 200 + "\n")
        self.assertEqual(scan({"meeting-transcriber/README.md": text}), [])

    def test_binary_files_are_not_read_as_text(self):
        value = token("gh" + "p_", "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8")
        self.assertEqual(scan({"meeting-transcriber/blob.bin": b"\x00\x01\x02" + value.encode() + b"\x00"}), [])

    def test_the_value_is_never_printed(self):
        value = token("gh" + "p_", "Zz9Yy8Xx7Ww6Vv5Uu4Tt3Ss2Rr1Qq0Pp9Oo8Nn")
        root = make_tree({"meeting-transcriber/notes.md": "key: %s\n" % value, "meeting-transcriber/.env": "SECRET=hunter2hunter2\n"})
        done = run_checker(root, "--private-repo", PRIVATE)
        self.assertEqual(done.returncode, 1)
        self.assertNotIn(value, done.stdout + done.stderr)
        self.assertNotIn("hunter2hunter2", done.stdout + done.stderr)
        self.assertIn("notes.md:1", done.stdout)
        self.assertIn(".env", done.stdout)


class Output(unittest.TestCase):
    """What a file name or a link target can do to the output: nothing, in both modes."""

    def evil_tree(self):
        name = "evil\n::error::injected \x1b[31mred.md"
        return make_tree({"meeting-transcriber/" + name: "[x](gone\x1b[2Jfile.md)\n"})

    def test_control_characters_do_not_reach_the_plain_output(self):
        done = run_checker(self.evil_tree(), "--private-repo", PRIVATE)
        self.assertEqual(done.returncode, 1)
        self.assertNotIn("\x1b", done.stdout)
        self.assertFalse([line for line in done.stdout.splitlines() if line.startswith("::")], done.stdout)
        self.assertEqual(len(done.stdout.splitlines()), 2, done.stdout)  # one finding and the summary

    def test_control_characters_do_not_reach_the_annotations(self):
        done = run_checker(self.evil_tree(), "--private-repo", PRIVATE, env={"GITHUB_ACTIONS": "true"})
        self.assertNotIn("\x1b", done.stdout)
        commands = [line for line in done.stdout.splitlines() if line.startswith("::")]
        self.assertEqual(len(commands), 1, done.stdout)  # the one annotation, and nothing injected beside it
        self.assertTrue(commands[0].startswith("::error file="), commands[0])

    def test_a_name_that_is_not_valid_text_does_not_crash_the_check(self):
        root = make_tree({"README.md": "x"})
        os.makedirs(os.path.join(root, "meeting-transcriber"))
        with open(os.path.join(root.encode(), b"meeting-transcriber", b"bad-\xff-name.md"), "w") as handle:
            handle.write("[x](gone.md)\n")
        done = run_checker(root, "--private-repo", PRIVATE, env={"PYTHONIOENCODING": "ascii"})
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("dead-link", done.stdout)


class ReviewFindings(unittest.TestCase):
    """Cases an independent review found: links the checker could not see, text it wrongly called a link, names it wrongly called secret,
    private URLs in other spellings, files in other encodings, symbolic links, and input that made it slow."""

    def only(self, files, kind):
        found = scan(files)
        self.assertEqual(kinds(found), [kind], found)
        return found

    def clean(self, files):
        found = scan(files)
        self.assertEqual(found, [], found)

    # --- links it could not see
    def test_the_target_of_a_link_around_an_image_is_checked(self):
        files = {"meeting-transcriber/README.md": "[![shot](small.png)](full.png)\n", "meeting-transcriber/small.png": b"x"}
        found = self.only(files, "dead-link")
        self.assertIn("full.png", found[0].message)

    def test_brackets_in_the_link_text_and_text_wrapped_over_lines(self):
        self.only({"meeting-transcriber/README.md": "[the [beta] docs](gone.md)\n"}, "dead-link")
        found = self.only({"meeting-transcriber/README.md": "[a long text that\ncontinues here](gone.md)\n"}, "dead-link")
        self.assertEqual(found[0].line, 2)

    def test_unquoted_attributes_and_srcset(self):
        self.only({"meeting-transcriber/README.md": "<img src=gone.png>\n"}, "dead-link")
        found = scan({"meeting-transcriber/README.md": '<img srcset="a.png 1x, b.png 2x" src="a.png">\n', "meeting-transcriber/a.png": b"x"})
        self.assertEqual(kinds(found), ["dead-link"])  # b.png

    def test_parentheses_inside_a_destination(self):
        self.clean({"meeting-transcriber/README.md": "[x](foo_(bar).md)\n", "meeting-transcriber/foo_(bar).md": "x"})
        self.only({"meeting-transcriber/README.md": "[x](gone_(bar).md)\n"}, "dead-link")

    # --- text it wrongly called a link
    def test_footnotes_comments_and_escaped_brackets_are_not_links(self):
        text = ("Text[^1].\n\n[^1]: See the manual for details.\n\n<!-- TODO: link [x](gone.md) -->\n"
                "<!--\n multi-line [y](gone2.md)\n-->\n\\[z\\](gone3.md)\n")
        self.clean({"meeting-transcriber/README.md": text})

    def test_code_in_block_quotes_nested_lists_and_indented_blocks_is_not_a_link(self):
        text = ("> ```\n> [x](gone.md)\n> ```\n\n- item\n\n    ```\n    [y](gone2.md)\n    ```\n\n"
                "Paragraph.\n\n    [z](gone3.md)\n    [w](gone4.md)\n\nAfter.\n")
        self.clean({"meeting-transcriber/README.md": text})

    def test_a_list_continuation_is_still_checked(self):
        found = self.only({"meeting-transcriber/README.md": "- item\n\n    continues with [x](gone.md)\n"}, "dead-link")
        self.assertEqual(found[0].line, 3)

    # --- the policy: the name decides, and the check fails closed
    def test_templates_and_certificates_are_secret_files_by_their_name(self):
        """A reviewer found it a false alarm that .env.example or a public certificate stops the sync; a second reader refuted that: the check
        is the last one before a public repository, an unnecessary stop is loud and has a one-line remedy (list the file in
        .github/public-sync-exclude.txt, or rename it), and a leak is neither. So the name decides, and this test pins it."""
        cert = "-----BEGIN " + "CERTIFICATE-----\nMIIC\n-----END CERTIFICATE-----\n"
        for name in (".env", ".env.example", ".env.sample", ".env.template", ".env.local", "cacert.pem", "server.key", "x.pem"):
            with self.subTest(name=name):
                self.only({"meeting-transcriber/" + name: "ANTHROPIC_API_KEY=\n" if name.startswith(".env") else cert}, "secret-file")
        real = scan({"meeting-transcriber/server.pem": "-----BEGIN " + "PRIVATE KEY-----\n" + "MIIEvQIBADANBgkqhkiG9w0BAQEFAASC" * 3 + "\n"})
        self.assertEqual(kinds(real), ["secret-content", "secret-file"], "a real key in a .pem file is found by its name and by its text")

    # --- private URLs in other spellings
    def test_other_spellings_of_the_private_repository(self):
        for text in ("git clone git@github.com:example-owner/private-dev.git", "git clone ssh://git@github.com/example-owner/private-dev.git",
                     '{"url":"https:\\/\\/github.com\\/example-owner\\/private-dev\\/releases"}', "?u=https%3A%2F%2Fgithub.com%2Fexample-owner%2Fprivate-dev",
                     "https://user:secret@github.com/example-owner/private-dev"):
            with self.subTest(text=text):
                self.only({"meeting-transcriber/notes.json": text + "\n"}, "private-link")
        self.clean({"meeting-transcriber/notes.md": "git clone git@github.com:AVZa-BL/public-mini-projects.git\n"})

    # --- other encodings
    def test_utf16_and_utf32_files_are_scanned(self):
        url = "see https://github.com/example-owner/private-dev/issues/1\n"
        key = "GH_TOKEN=" + token("gh" + "p_", "Zz9Yy8Xx7Ww6Vv5Uu4Tt3Ss2Rr1Qq0Pp9Oo8Nn") + "\n"
        for encoding in ("utf-16", "utf-32"):
            with self.subTest(encoding=encoding):
                found = scan({"meeting-transcriber/log.txt": url.encode(encoding), "meeting-transcriber/env.txt": key.encode(encoding)})
                self.assertEqual(kinds(found), ["private-link", "secret-content"], found)

    # --- symbolic links
    def test_symbolic_links_to_nothing_are_reported_and_do_not_make_links_look_alive(self):
        root = make_tree({"README.md": "x", "meeting-transcriber/README.md": "[guide](guide.md) [ok](real.md)\n", "meeting-transcriber/real.md": "x"})
        os.symlink("../CLAUDE.md", os.path.join(root, "meeting-transcriber", "guide.md"))          # to a file that is not published
        os.symlink("/etc/hostname", os.path.join(root, "meeting-transcriber", "outside.md"))       # to a file outside the copy
        os.symlink("real.md", os.path.join(root, "meeting-transcriber", "inside.md"))              # fine
        found = checker.scan(root, "meeting-transcriber", [PRIVATE])
        self.assertEqual(sorted((f.kind, f.path) for f in found),
                         [("broken-symlink", "meeting-transcriber/guide.md"), ("broken-symlink", "meeting-transcriber/outside.md"),
                          ("dead-link", "meeting-transcriber/README.md")])

    # --- time
    def test_adversarial_lines_are_fast(self):
        """Each of these took minutes with the first regular expressions (the cost grew with the square of the line). The checker runs as a
        command with a limit here, so that a slow one fails the test instead of hanging it."""
        for name, text in (("brackets", "[" * 60000), ("link starts", "[x](" * 30000), ("angle starts", "<a:" * 30000), ("angle link starts", "[x](<" * 20000),
                           ("closing parts", "](" * 60000), ("backticks", "`" * 200000), ("key headers", "-----BEGIN PRIVATE KEY-----" * 20000)):
            with self.subTest(name=name):
                root = make_tree({"meeting-transcriber/big.md": text + "\n"})
                try:
                    run_checker(root, "--private-repo", PRIVATE, timeout=15)
                except subprocess.TimeoutExpired:
                    self.fail("%s: more than 15 seconds" % name)


class DetectionRules(unittest.TestCase):
    """One row for every alternative of every rule, so that narrowing or deleting one of them is noticed."""

    def found(self, name, text):
        return scan({"meeting-transcriber/" + name: text})

    def test_every_token_prefix(self):
        body = "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8"
        samples = {
            "a GitHub token (gho)": "gh" + "o_" + body, "a GitHub token (ghu)": "gh" + "u_" + body,
            "a GitHub token (ghs)": "gh" + "s_" + body, "a GitHub token (ghr)": "gh" + "r_" + body,
            "an AWS access key id (ASIA)": "AS" + "IA" + "ABCDEFGHIJKLMNOP",
            "a Slack token (xoxa)": "xo" + "xa-" + "1234567890-abcdefghij", "a Slack token (xoxp)": "xo" + "xp-" + "1234567890-abcdefghij",
            "a Slack token (xoxr)": "xo" + "xr-" + "1234567890-abcdefghij", "a Slack token (xoxs)": "xo" + "xs-" + "1234567890-abcdefghij",
            "a Stripe live key": "sk_" + "live_" + "A1b2C3d4E5f6G7h8I9j0K1", "a Stripe live key (restricted)": "rk_" + "live_" + "A1b2C3d4E5f6G7h8I9j0K1",
            "an OpenAI-style API key": "sk-" + "proj-" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8S9t0",
        }
        for what, value in samples.items():
            with self.subTest(what=what):
                found = self.found("notes.txt", "x = %s\n" % value)
                self.assertEqual(kinds(found), ["secret-content"], what)
                self.assertIn(what.split(" (")[0], found[0].message)

    def test_every_key_block_header(self):
        body = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7"
        for kind in ("PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "DSA PRIVATE KEY", "ENCRYPTED PRIVATE KEY", "OPENSSH PRIVATE KEY", "PGP PRIVATE KEY BLOCK"):
            with self.subTest(kind=kind):
                text = "-----BEGIN %s-----\n%s\n-----END %s-----\n" % (kind, body, kind)
                self.assertEqual(kinds(self.found("key.txt", text)), ["secret-content"], kind)
        self.assertEqual(self.found("cert.txt", "-----BEGIN " + "CERTIFICATE-----\n" + body + "\n"), [], "a certificate is public")
        self.assertEqual(self.found("pub.txt", "-----BEGIN " + "PUBLIC KEY-----\n" + body + "\n"), [], "a public key is public")

    def test_every_form_of_the_private_url(self):
        flagged = ["https://api.github.com/repos/example-owner/private-dev/issues", "https://raw.githubusercontent.com/example-owner/private-dev/main/x.md",
                   "https://codeload.github.com/example-owner/private-dev/zip/main", "see https://github.com/example-owner/private-dev.", "https://github.com/example-owner/private-dev.git",
                   "https://github.com/example-owner/private-dev/", "https://github.com/EXAMPLE-owner/PRIVATE-DEV", "(https://github.com/example-owner/private-dev)"]
        for text in flagged:
            with self.subTest(text=text):
                self.assertEqual(kinds(self.found("notes.txt", text + "\n")), ["private-link"], text)
        for text in ("https://github.com/example-owner/private-dev.github.io", "https://github.com/example-owner/private-dev_old", "https://github.com/example-owner/private-dev-extra/x",
                     "https://example.com/example-owner/private-dev"):
            with self.subTest(text=text):
                self.assertEqual(self.found("notes.txt", text + "\n"), [], text)

    def test_every_secret_file_name(self):
        for name in (".env.production", "a.p8", "a.pfx", "a.ppk", "a.jks", "a.keystore", "a.kdbx", "a.mobileprovision", "a.keychain", "a.keychain-db", "id_dsa", "id_ecdsa",
                     ".pypirc", ".npmrc", ".git-credentials", "credentials", "secrets.json", "secrets.yml", "secrets.yaml", "secrets.toml", "sub/dir/.env",
                     "keystore.properties", "signing.properties", "Local.xcconfig"):
            with self.subTest(name=name):
                self.assertEqual(kinds(self.found(name, "x\n")), ["secret-file"], name)

    def test_a_link_target_is_hidden_for_each_of_the_three_reasons(self):
        value = token("gh" + "p_", "Zz9Yy8Xx7Ww6Vv5Uu4Tt3Ss2Rr1Qq0Pp9Oo8Nn")
        targets = {
            "a known token shape only": "docs/%s.md" % value,
            "the words PRIVATE KEY only": "<-----BEGIN RSA %s----->" % ("PRIVATE " + "KEY"),
            "a long opaque word only": "Zq9Xw8Vv7Uu6Tt5Ss4Rr3Qq2Pp1Oo0Nn9Mm8Ll7K",
        }
        for why, target in targets.items():
            with self.subTest(why=why):
                root = make_tree({"meeting-transcriber/README.md": "[x](%s)\n" % target})
                done = run_checker(root, "--private-repo", PRIVATE)
                self.assertIn("dead-link", done.stdout, why)
                self.assertIn("(text that looks like a credential)", done.stdout, why)
                self.assertNotIn(target.strip("<>"), done.stdout + done.stderr, why)

    def test_a_target_that_is_not_a_credential_is_shown(self):
        root = make_tree({"meeting-transcriber/README.md": "[x](docs/gone-file.md)\n"})
        self.assertIn("'docs/gone-file.md'", run_checker(root, "--private-repo", PRIVATE).stdout)

    def test_case_matters_whatever_the_file_system_does(self):
        from unittest import mock
        root = os.path.realpath(make_tree({"meeting-transcriber/OVERVIEW.md": "x", "meeting-transcriber/README.md": "x"}))
        readme = os.path.join(root, "meeting-transcriber", "README.md")
        with mock.patch("os.path.exists", return_value=True):  # what a case-insensitive file system would answer
            self.assertFalse(checker.link_resolves(root, readme, "overview.md"))
            self.assertTrue(checker.link_resolves(root, readme, "OVERVIEW.md"))


def fake_key(kind):
    """(BEGIN line, key text lines, END line) of a private key that does not exist: random bytes behind the real start of the format."""
    import base64
    import random
    rnd = random.Random("fake key " + kind)
    if kind == "openssh":
        text = "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW" + base64.b64encode(rnd.randbytes(280)).decode().rstrip("=") + "=="
        width, name = 70, "OPENSSH PRIVATE KEY"
    else:
        text = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7" + base64.b64encode(rnd.randbytes(1100)).decode().rstrip("=")
        width, name = 64, "PRIVATE KEY"
    return "-----BEGIN " + name + "-----", [text[i:i + width] for i in range(0, len(text), width)], "-----END " + name + "-----"


def key_shapes(begin, lines, end):
    """The ways in which a key gets into a repository, as {name: file text}."""
    import base64
    import json
    text = "\n".join([begin] + lines + [end]) + "\n"
    flat = "".join(lines)
    return {
        "as a file": text,
        "Windows line ends": text.replace("\n", "\r\n"),
        "indented by four spaces": "".join("    " + line + "\n" for line in [begin] + lines + [end]),
        "indented by a tab": "".join("\t" + line + "\n" for line in [begin] + lines + [end]),
        "one line, joined by spaces": " ".join([begin] + lines + [end]) + "\n",
        "one line, with escaped newlines": "\\n".join([begin] + lines + [end]) + "\\n\n",
        "a JSON string": json.dumps({"private_key": text}) + "\n",
        "a quoted environment variable": 'SYNC_KEY="%s"\n' % "\\n".join([begin] + lines + [end]),
        "a YAML string": 'key: "%s"\n' % "\\n".join([begin] + lines + [end]),
        "behind '> '": "".join("> " + line + "\n" for line in [begin] + lines + [end]),
        "behind '# '": "".join("# " + line + "\n" for line in [begin] + lines + [end]),
        "behind '// '": "".join("// " + line + "\n" for line in [begin] + lines + [end]),
        "behind '* ' in a block comment": "/*\n" + "".join(" * " + line + "\n" for line in [begin] + lines + [end]) + " */\n",
        "in a <pre> with <br> tags": "<pre>" + "<br>\n".join([begin] + lines + [end]) + "</pre>\n",
        "in <p> tags with &nbsp;": "".join("<p>&nbsp;" + line + "</p>\n" for line in [begin] + lines + [end]),
        "re-wrapped at 10 characters, each line in <span> tags":
            begin + "\n" + "".join("<span>" + flat[i:i + 10] + "</span>\n" for i in range(0, len(flat), 10)) + end + "\n",
        "behind a log prefix on every line": "".join("2026-11-27T12:00:00.123Z INFO [worker1] " + line + "\n" for line in [begin] + lines + [end]),
        "behind two words in brackets on every line": "".join("[ERROR] [worker1] " + line + "\n" for line in [begin] + lines + [end]),
        "in a Swift string concatenation": "let key = " + " +\n    ".join('"%s\\n"' % line for line in [begin] + lines + [end]) + "\n",
        "in a multi-line string literal": 'let key = """\n' + text + '"""\n',
        "in a Markdown fence": "```\n" + text + "```\n",
        "the whole file in base64": "data:\n  key: %s\n" % base64.b64encode(text.encode()).decode(),
        "the whole file in base64, wrapped": base64.encodebytes(text.encode()).decode(),
        "re-wrapped at 30 characters": begin + "\n" + "\n".join(flat[i:i + 30] for i in range(0, len(flat), 30)) + "\n" + end + "\n",
        "re-wrapped at 10 characters": begin + "\n" + "\n".join(flat[i:i + 10] for i in range(0, len(flat), 10)) + "\n" + end + "\n",
        "a short first line": begin + "\n" + flat[:12] + "\n" + "\n".join(flat[i:i + 64] for i in range(12, len(flat), 64)) + "\n" + end + "\n",
        "a blank line after the marker": begin + "\n\n" + "\n".join(lines) + "\n" + end + "\n",
        "key text on the marker's line": begin + flat + "\n" + end + "\n",
        "without the END line": begin + "\n" + "\n".join(lines) + "\n",
        "only the first lines of the key": "\n".join([begin] + lines[:2]) + "\n",
    }


class KeyShapes(unittest.TestCase):
    """One key, written the ways a key ends up in a repository (a reviewer's list, found in the first version of the check one by one),
    and the texts that mention a key without being one."""

    def test_every_shape_of_every_kind_of_key_is_found(self):
        for kind in ("openssh", "pkcs8"):
            begin, lines, end = fake_key(kind)
            for name, text in key_shapes(begin, lines, end).items():
                with self.subTest(kind=kind, shape=name):
                    for suffix in (".txt", ".json", ".swift", ".md"):
                        found = scan({"meeting-transcriber/notes" + suffix: text})
                        self.assertEqual(kinds(found), ["secret-content"], "%s %s %s: %s" % (kind, name, suffix, found))

    def test_a_key_in_utf16_is_found(self):
        begin, lines, end = fake_key("pkcs8")
        text = "\n".join([begin] + lines + [end]) + "\n"
        for encoding in ("utf-16", "utf-32"):
            self.assertEqual(kinds(scan({"meeting-transcriber/key.txt": text.encode(encoding)})), ["secret-content"], encoding)

    def test_the_text_of_an_openssh_key_is_found_without_its_header_lines(self):
        _, lines, _ = fake_key("openssh")
        found = scan({"meeting-transcriber/notes.txt": "first\n" + "\n".join(lines) + "\n"})
        self.assertEqual(kinds(found), ["secret-content"])
        self.assertEqual(found[0].line, 2)
        self.assertEqual(kinds(scan({"meeting-transcriber/notes.txt": " ".join(lines)})), ["secret-content"])
        begin, lines, end = fake_key("openssh")
        both = scan({"meeting-transcriber/notes.txt": "\n".join([begin] + lines + [end]) + "\n"})
        self.assertEqual(len(both), 1, "a whole key is one finding, not two: %s" % both)

    def test_the_key_text_must_begin_within_the_window_behind_the_marker(self):
        """A key is found by its first lines: what comes more than KEY_WINDOW (20,000) characters after a marker is another text. The
        bound is also what keeps the work per marker small."""
        marker = "-----BEGIN " + "PRIVATE KEY-----"
        key = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7"
        self.assertEqual(kinds(mt_scan({"near.txt": marker + " " + "a " * 5000 + key + "\n"})), ["secret-content"])
        self.assertEqual(mt_scan({"far.txt": marker + " " + "a " * 15000 + key + "\n"}), [])

    def test_a_pgp_block_with_its_armor_headers_is_found(self):
        begin, lines, end = "-----BEGIN " + "PGP PRIVATE KEY BLOCK-----", fake_key("pkcs8")[1], "-----END " + "PGP PRIVATE KEY BLOCK-----"
        text = "\n".join([begin, "Version: GnuPG v2", "Comment: Some Comment Here", ""] + lines + [end]) + "\n"
        self.assertEqual(kinds(scan({"meeting-transcriber/key.asc": text})), ["secret-content"])
        # a header with more words than may stand before the key text is skipped as a header line, as a whole
        long_comment = "Comment: Alice Example (signing key for release engineering) <alice@example.com>"
        text = "\n".join([begin, "Version: GnuPG v2", long_comment, ""] + lines + [end]) + "\n"
        self.assertEqual(kinds(scan({"meeting-transcriber/key.asc": text})), ["secret-content"])

    def test_two_keys_in_one_file_are_two_findings_each_with_its_own_line(self):
        begin, lines, end = fake_key("pkcs8")
        one = "\n".join([begin] + lines + [end]) + "\n"
        found = scan({"meeting-transcriber/keys.txt": "first\n" + one + "between\n" + one})
        self.assertEqual([(f.kind, f.line) for f in found], [("secret-content", 2), ("secret-content", 2 + len(lines) + 2 + 1)])

    def test_the_finding_names_the_line_of_the_marker_and_never_the_key(self):
        begin, lines, end = fake_key("pkcs8")
        root = make_tree({"meeting-transcriber/notes.txt": "one\ntwo\n" + "\n".join([begin] + lines + [end]) + "\n"})
        done = run_checker(root, "--private-repo", PRIVATE)
        self.assertEqual(done.returncode, 1)
        self.assertIn("notes.txt:3: secret-content", done.stdout)
        for piece in lines[1:4]:
            self.assertNotIn(piece[8:40], done.stdout + done.stderr)

    def test_texts_that_only_mention_a_key_are_not_findings(self):
        marker = "-----BEGIN " + "PRIVATE KEY-----"
        end = "-----END " + "PRIVATE KEY-----"
        mentions = {
            "a sentence": "The secret starts with %s and ends with the END line.\n" % marker,
            "the marker on a line of its own, then a paragraph": "%s\nThe first line of the key text follows, and the last one is the END line.\n" % marker,
            "a placeholder with dots": "%s\n...\n%s\n" % (marker, end),
            "a placeholder with a word": "%s\n<your key here>\n%s\n" % (marker, end),
            "long words of prose, no digit or capital": "%s\nauthentication internationalization documentation configuration infrastructure\n" % marker,
            "short words with digits and capitals": "%s Use RSA 2048 with SHA256 for TLS1.3 and Ed25519 keys, not DSA.\n" % marker,
            "the key text cut off after 16 characters": "%s\nMIIEvQIBADANBgkq...\n%s\n" % (marker, end),
            "all one letter": "%s\n%s\n%s\n" % (marker, "A" * 200, end),
            "a certificate": "-----BEGIN " + "CERTIFICATE-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n-----END CERTIFICATE-----\n",
            "a public key": "-----BEGIN " + "PUBLIC KEY-----\nMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAxyz1234abcd\n-----END PUBLIC KEY-----\n",
            "a public key line of ssh": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKX1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8S9t0U1 me@example.com\n",
        }
        for what, text in mentions.items():
            with self.subTest(what=what):
                self.assertEqual(scan({"meeting-transcriber/doc.md": text}), [], what)

    def test_the_thresholds_of_the_rule(self):
        marker = "-----BEGIN " + "PRIVATE KEY-----"
        mixed = "Aa1Bb2Cc3Dd4Ee5Ff6Gg7Hh8Ii9Jj0Kk1Ll2Mm3Nn4Oo5Pp6Qq7Rr8Ss9"   # digits, capitals and lower case in any 40 of them

        def key_with(first, *more, between="\n"):
            return marker + "\n" + between.join((first,) + more) + "\n"

        cases = [
            ("39 characters are not a key", key_with(mixed[:39]), False),
            ("40 characters are", key_with(mixed[:40]), True),
            ("a second line of 7 characters ends the key", key_with(mixed[:33], mixed[:7], mixed[:20]), False),
            ("six words of 5 characters before the first line are skipped", key_with("abcde fghij klmno pqrst uvwxy zabcd " + mixed[:40]), True),
            ("seven such words are prose", key_with("abcde fghij klmno pqrst uvwxy zabcd efghi " + mixed[:40]), False),
            ("a first line of 6 characters is no key text on its own", key_with(mixed[:6], "abcde"), False),
            ("a second line of 8 characters continues it", key_with(mixed[:32], mixed[:8]), True),
            ("a word of 4 characters between the lines is decoration", key_with(mixed[:30], "span", mixed[:20], between=" "), True),
            ("a word of 5 characters between the lines ends the key", key_with(mixed[:30], "spans", mixed[:20], between=" "), False),
            ("no digit", key_with("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"), False),
            ("no capital", key_with("abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklm"), False),
            ("no lower case", key_with("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789ABCDEFGHIJKLM"), False),
            ("a header line before the key text", marker + "\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,0123456789ABCDEF0123456789ABCDEF\n\n" + mixed + "\n", True),
            ("a header line that is not one is prose", marker + "\nNote that the key text comes next, and that it is long.\n" + "Abc1" + "\n", False),
        ]
        for what, text, expected in cases:
            with self.subTest(what=what):
                found = scan({"meeting-transcriber/k.txt": text})
                self.assertEqual(kinds(found), ["secret-content"] if expected else [], what)

    def test_many_markers_cost_no_more_than_one(self):
        """Hostile files of 2 MB: the check runs as a command with a limit, so that a slow one fails the test instead of hanging it."""
        marker = "-----BEGIN " + "PRIVATE KEY-----"
        mixed = "Aa1Bb2Cc3Dd4Ee5Ff6Gg7Hh8Ii9Jj0Kk1Ll2Mm3Nn4Oo5Pp6Qq7Rr8Ss9"
        cases = {
            "markers only": marker * 75000,
            "markers, each with prose words after it": (marker + " abcdefghij" * 50) * 3500,
            "markers, each with a key line": (marker + "\n" + mixed + "\n") * 18000,
            "one marker, a long key": marker + "\n" + (mixed + "\n") * 36000,
            "one marker, endless long words": marker + "\n" + "abcdefghij " * 190000,
            "one marker, separators only": marker + "\n" * 2000000,
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                root = make_tree({"meeting-transcriber/big.txt": text})
                try:
                    run_checker(root, "--private-repo", PRIVATE, timeout=20)
                except subprocess.TimeoutExpired:
                    self.fail("%s: more than 20 seconds" % name)


def mt_tree(files, links=()):
    """make_tree for files under meeting-transcriber/, plus symbolic links ((name, target), ...) in that folder."""
    root = make_tree({"meeting-transcriber/" + rel: content for rel, content in files.items()})
    os.makedirs(os.path.join(root, "meeting-transcriber"), exist_ok=True)
    for rel, target in links:
        os.symlink(target, os.path.join(root, "meeting-transcriber", rel))
    return root


def mt_scan(files, links=()):
    return checker.scan(mt_tree(files, links), "meeting-transcriber", [PRIVATE])


def pem_text(label, first_line, more=()):
    return "-----BEGIN %s-----\n%s\n%s-----END %s-----\n" % (label, first_line, "".join(line + "\n" for line in more), label)


FAKE_TOKEN = token("gh" + "p_", "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8")
# a key line with '+' and '/' early, as a traditional RSA or EC key has it (made up, not a key)
EARLY = "MIIEowIBAAKCAQEAyp+w3Kd9/Xe7TgQ2Lm+Nf5Vb8Zs1Hq4Rj6Uc0Wy+Ia/Pt2Ox3Ek"


class WhatTheNameAndTheModeDecide(unittest.TestCase):
    """Behaviour a reviewer found untested: one-word edits of these lines left every test green."""

    def test_binary_and_large_files_with_a_secret_name_are_flagged(self):
        binary = b"\x30\x82\x09\xc1\x02\x01\x03\x30\x82\x00\x00\x06\x09" + bytes(range(256)) * 4     # NUL bytes early, as in a real keystore
        for name in ("signing/release.p12", "app.keystore", "x.jks", "vault.kdbx", "dev.mobileprovision", "login.keychain-db"):
            with self.subTest(name=name):
                self.assertEqual(kinds(mt_scan({name: binary})), ["secret-file"], name)
        self.assertEqual(kinds(mt_scan({".env": b"A=1\n" * (700 * 1024)})), ["secret-file"], "a .env over the size limit")

    def test_secret_content_stays_an_error_under_links_warn(self):
        root = mt_tree({"notes.md": "GH_TOKEN=%s\n" % FAKE_TOKEN})
        for env in (None, {"GITHUB_ACTIONS": "true"}):
            done = run_checker(root, "--private-repo", PRIVATE, "--links", "warn", env=env, text=False)
            self.assertEqual(done.returncode, 1, done.stdout)
            if env:
                self.assertIn(b"::error file=", done.stdout)

    def test_all_three_link_kinds_are_warnings_under_links_warn(self):
        root = mt_tree({"README.md": "see https://github.com/example-owner/private-dev/issues/1 and [x](gone.md)\n"}, links=[("dangling", "/nonexistent/target")])
        done = run_checker(root, "--private-repo", PRIVATE, "--links", "warn", text=False)
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertEqual(done.stdout.count(b"(warning)"), 3, done.stdout)

    def test_a_symbolic_link_with_a_secret_name_is_a_finding_and_one_without_is_not(self):
        found = mt_scan({"config/dev-settings.txt": "password: unrecognisable\n", "real.txt": "x\n"}, links=[(".env", "config/dev-settings.txt"), ("alias.txt", "real.txt")])
        self.assertEqual([(f.kind, f.path) for f in found], [("secret-file", "meeting-transcriber/.env")])


class TheKeyRuleOnRealisticKeys(unittest.TestCase):
    def test_a_key_whose_first_40_characters_hold_plus_and_slash_is_found(self):
        for label in ("RSA PRIVATE KEY", "EC PRIVATE KEY"):
            with self.subTest(label=label):
                self.assertEqual(kinds(mt_scan({"k.txt": pem_text(label, EARLY)})), ["secret-content"], label)

    def test_a_key_line_broken_only_by_plus_or_only_by_slash_is_found(self):
        # a short piece between two '+' (or two '/') in the first 40 characters: a word class without that character ends the key text there
        for what, line in (("plus", "MIIEowIBAAKCAQEAyp+w3Kd9+Xe7TgQ2Lm5Nf5Vb8Zs1Hq4Rj6Uc0Wy8Ia2Pt2Ox3Ek"), ("slash", "MIIEowIBAAKCAQEAyp/w3Kd9/Xe7TgQ2Lm5Nf5Vb8Zs1Hq4Rj6Uc0Wy8Ia2Pt2Ox3Ek")):
            with self.subTest(what=what):
                self.assertEqual(kinds(mt_scan({"k.txt": pem_text("RSA PRIVATE KEY", line)})), ["secret-content"], what)

    def test_a_label_with_a_digit_is_found(self):
        self.assertEqual(kinds(mt_scan({"k.txt": pem_text("ED25519 PRIVATE KEY", EARLY)})), ["secret-content"])

    def test_a_key_far_into_a_file_is_found_on_the_right_line(self):
        found = mt_scan({"notes/session.log": "line of log output, nothing to see here\n" * 750 + pem_text("PRIVATE KEY", EARLY)})
        self.assertEqual([(f.kind, f.line) for f in found], [("secret-content", 751)])

    def test_a_mention_of_the_marker_does_not_hide_a_key_after_it(self):
        prose = ("The first line of the key text follows the BEGIN line, and the last line before the END line is shorter than the others, "
                 "which is how a reader sees where it ends. Treat everything between those two lines as a password.\n")
        text = "# Keys\n\nA key starts with -----BEGIN " + "PRIVATE KEY-----.\n\n" + prose + "\nExample from a test machine:\n\n" + pem_text("PRIVATE KEY", EARLY)
        found = mt_scan({"docs/KEYS.md": text})
        self.assertEqual([(f.kind, f.line) for f in found], [("secret-content", 9)])


class TokenRows(unittest.TestCase):
    def test_alphabets_with_dash_and_underscore(self):
        import random
        rnd = random.Random(7)
        alnum = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
        files = {}
        for i in range(60):
            files["oai/p%02d.txt" % i] = "K=sk-proj-" + "-_".join(["".join(rnd.choice(alnum) for _ in range(20))] * 3) + "\n"
            files["goog/g%02d.txt" % i] = "K=AIza" + "".join(rnd.choice(alnum) for _ in range(10)) + "-_" + "".join(rnd.choice(alnum) for _ in range(23)) + "\n"
        self.assertEqual(len(mt_scan(files)), 120, "every OpenAI-project-shaped and Google-shaped key has - or _ inside")

    def test_hyphenated_slugs_that_contain_sk_are_not_keys(self):
        text = ("[risk](https://example.com/guides/risk-management-for-small-and-medium-sized-enterprises) and "
                "[tasks](#task-assignment-and-follow-up-actions-from-the-meeting-notes)\n")
        self.assertEqual(mt_scan({"README.md": text}), [])

    def test_placeholders_that_are_not_keys(self):
        text = ("export GITHUB_TOKEN=ghp_exampletoken1234\nexport HF_TOKEN=hf_xxxxxxxxxxxx\nexport ANTHROPIC_API_KEY=sk-ant-your-key-here-1234\n"
                "export OPENAI_API_KEY=sk-your-openai-key-goes-here\n"
                "export FINE=github_pat_exampleexample\nexport SLACK=xoxb-abc\nexport GOOGLE=AIzaSyExampleKeyHere1234\nexport STRIPE=sk_live_xxxxxxxx\n"
                "export HF_OTHER=hf_exampletoken1234\n")
        self.assertEqual(mt_scan({"README.md": text}), [])

    def test_a_placeholder_of_the_full_length_but_no_variety_is_not_a_token(self):
        """The README documents ANTHROPIC_API_KEY; the next edit may well be a placeholder as long as a key: xxxx... A value whose last 16
        characters have fewer than 6 different ones is no credential (a random one has 14 or more); a real-looking value still is."""
        placeholders = ["sk-" + "ant-api03-" + "x" * 40, "gh" + "p_" + "0" * 36, "AK" + "IA" + "X" * 16, "xo" + "xb-" + "x" * 24, "sk_" + "live_" + "x" * 24,
                        "hf" + "_" + "X" * 34, "AI" + "za" + "x" * 35, "github" + "_pat_" + "x" * 60, "sk-" + "A" * 48, "sk-" + "ant-" + "abab" * 12]
        for value in placeholders:
            with self.subTest(value=value[:12]):
                self.assertEqual(mt_scan({"README.md": "export KEY=%s\n" % value}), [], value)
        real = "export KEY=" + "gh" + "p_" + "0" * 36 + " and " + FAKE_TOKEN + "\n"
        self.assertEqual(kinds(mt_scan({"README.md": real})), ["secret-content"], "a placeholder on the line does not hide a real token")
        head = "export KEY=" + "gh" + "p_" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4"
        self.assertEqual(mt_scan({"README.md": head + "abcdeabcdeabcdea\n"}), [], "five different characters in the last sixteen")
        self.assertEqual(kinds(mt_scan({"README.md": head + "abcdefabcdefabcd\n"})), ["secret-content"], "six are enough: a random value has 14 or more")


class Reading(unittest.TestCase):
    def test_a_file_of_100_kb_and_one_of_1_5_mb_are_scanned_and_one_over_2_mb_is_not(self):
        line = "speaker one: hello everyone, welcome to the meeting\n"
        for size, expected in ((100 * 1024, 1), (int(1.5 * 1024 * 1024), 1), (2 * 1024 * 1024 + 1, 0)):
            with self.subTest(size=size):
                body = (line * (size // len(line) + 1))[: size - 80]
                text = body + "\nGH_TOKEN=%s\n" % FAKE_TOKEN
                text = text[:size] if len(text) > size else text + "x" * (size - len(text))
                self.assertEqual(len(text.encode()), size)
                self.assertEqual(len(mt_scan({"export/t.txt": text})), expected)

    def test_a_text_file_with_a_nul_after_the_first_8192_bytes_is_text_and_one_with_it_before_is_not(self):
        text = ("GH_TOKEN=%s\n" % FAKE_TOKEN).encode() + b"line of log output\n" * 600
        self.assertEqual(kinds(mt_scan({"worker.log": text + b"\0" * 16})), ["secret-content"])
        self.assertEqual(mt_scan({"worker.bin": text[:100] + b"\0" + text[100:]}), [])

    def test_a_token_far_into_one_long_line_is_found(self):
        text = '{"segments": [' + ",".join('{"t": %d, "text": "hello"}' % i for i in range(5000)) + '], "note": "%s"}\n' % FAKE_TOKEN
        self.assertGreater(text.index(FAKE_TOKEN), 100000)
        self.assertEqual(kinds(mt_scan({"export/t.json": text})), ["secret-content"])

    def test_text_that_is_not_utf8_does_not_crash_and_is_scanned(self):
        latin1 = ("Gr\xfc\xdfe, caf\xe9\nGH_TOKEN=%s\n" % FAKE_TOKEN).encode("latin-1")
        done = run_checker(mt_tree({"fixtures/protokoll.txt": latin1}), "--private-repo", PRIVATE)
        self.assertEqual(done.returncode, 1)
        self.assertNotIn("Traceback", done.stderr)
        self.assertIn("secret-content", done.stdout)

    def test_a_truncated_utf16_file_does_not_crash_and_is_scanned(self):
        data = b"\xff\xfe" + ("GH_TOKEN=%s\n" % FAKE_TOKEN).encode("utf-16-le") + b"\x41"
        done = run_checker(mt_tree({"agent.log": data}), "--private-repo", PRIVATE)
        self.assertNotIn("Traceback", done.stderr)
        self.assertIn("secret-content", done.stdout)

    def test_big_endian_files_with_a_byte_order_mark_are_scanned(self):
        text = "see https://github.com/example-owner/private-dev/issues/1\nGH_TOKEN=%s\n" % FAKE_TOKEN
        files = {"log16be.txt": b"\xfe\xff" + text.encode("utf-16-be"), "log32be.txt": b"\x00\x00\xfe\xff" + text.encode("utf-32-be")}
        self.assertEqual(sorted((f.path.split("/")[-1], f.kind) for f in mt_scan(files)),
                         [("log16be.txt", "private-link"), ("log16be.txt", "secret-content"), ("log32be.txt", "private-link"), ("log32be.txt", "secret-content")])

    def test_line_numbers_count_line_feeds_only(self):
        """A form feed or a vertical tab is not a line break on GitHub; str.splitlines() thinks it is."""
        text = "a\n\x0cb\n\x0bc\nGH_TOKEN=%s\n" % FAKE_TOKEN
        self.assertEqual([(f.kind, f.line) for f in mt_scan({"notes.txt": text})], [("secret-content", 4)])


class Walk(unittest.TestCase):
    def test_hidden_folders_are_scanned(self):
        found = mt_scan({".ssh/id_rsa": pem_text("RSA PRIVATE KEY", EARLY), ".aws/credentials": "[default]\naws_access_key_id = AK" + "IAABCDEFGHIJKLMNOP\n"})
        self.assertEqual(sorted((f.path, f.kind) for f in found),
                         [("meeting-transcriber/.aws/credentials", "secret-content"), ("meeting-transcriber/.aws/credentials", "secret-file"),
                          ("meeting-transcriber/.ssh/id_rsa", "secret-content"), ("meeting-transcriber/.ssh/id_rsa", "secret-file")])

    def test_a_link_to_a_folder_outside_is_one_finding_and_not_followed(self):
        outside = tempfile.mkdtemp(prefix="outside-")
        for i in range(30):
            with open(os.path.join(outside, "f%d.txt" % i), "w") as handle:
                handle.write("GH_TOKEN=%s\n" % FAKE_TOKEN)
        found = mt_scan({"README.md": "x\n"}, links=[("models", outside)])
        self.assertEqual([(f.kind, f.path) for f in found], [("broken-symlink", "meeting-transcriber/models")])

    def test_a_link_to_a_sibling_whose_name_starts_like_the_root_is_outside(self):
        base = tempfile.mkdtemp(prefix="pf-")
        root = os.path.join(base, "public")
        os.makedirs(os.path.join(root, "meeting-transcriber"))
        os.makedirs(os.path.join(base, "public-private-keys"))
        with open(os.path.join(base, "public-private-keys", "x.txt"), "w") as handle:
            handle.write("x\n")
        os.symlink("../../public-private-keys/x.txt", os.path.join(root, "meeting-transcriber", "x.txt"))
        self.assertEqual(kinds(checker.scan(root, "meeting-transcriber", [PRIVATE])), ["broken-symlink"])

    def test_links_inside_the_copy_are_neither_followed_nor_double_reported(self):
        found = mt_scan({"real.txt": "GH_TOKEN=%s\n" % FAKE_TOKEN}, links=[("alias.txt", "real.txt")])
        self.assertEqual([(f.kind, f.path) for f in found], [("secret-content", "meeting-transcriber/real.txt")])


class OutputAndOptions(unittest.TestCase):
    def test_no_control_character_reaches_the_plain_output(self):
        root = mt_tree({"a\u009b[31mred.md": "[x](gone.md)\n", "b\rfake.md": "[x](gone.md)\n", "c\x07bell.md": "[x](gone.md)\n"})
        out = run_checker(root, "--private-repo", PRIVATE, text=False).stdout
        for raw in ("\u009b".encode(), b"\r", b"\x07", b"\x1b"):
            self.assertNotIn(raw, out)
        self.assertIn(b"a\\x9b[31mred.md", out)       # shown as \xNN, not deleted

    def test_annotation_level_follows_the_warning(self):
        root = mt_tree({"README.md": "[x](gone.md)\n"})
        out = run_checker(root, "--private-repo", PRIVATE, "--links", "warn", env={"GITHUB_ACTIONS": "true"}, text=False).stdout
        self.assertTrue(out.startswith(b"::warning file=meeting-transcriber/README.md,line=1::"), out)
        self.assertIn(b" (warning)", run_checker(root, "--private-repo", PRIVATE, "--links", "warn", text=False).stdout)

    def test_annotation_properties_are_escaped(self):
        root = mt_tree({"notes, Q3.md": "[x](gone.md)\n", "plan: v2.md": "[x](gone.md)\n", "100%0A done.md": "[x](gone.md)\n"})
        out = run_checker(root, "--private-repo", PRIVATE, env={"GITHUB_ACTIONS": "true"}, text=False).stdout
        for escaped in (b"notes%2C Q3.md", b"plan%3A v2.md", b"100%250A done.md"):
            self.assertIn(escaped, out)

    def test_a_malformed_private_repo_is_a_usage_error(self):
        root = mt_tree({"README.md": "x\n"})
        for bad in ("AVZa-BL", "a/b/c", "", "a b/c"):
            done = run_checker(root, "--private-repo", bad)
            self.assertEqual(done.returncode, 2, (bad, done.stdout, done.stderr))
            self.assertNotIn("Traceback", done.stderr)

    def test_every_repeated_private_repo_is_used(self):
        root = mt_tree({"a.md": "https://github.com/Other/repo-two/x\n"})
        done = run_checker(root, "--private-repo", PRIVATE, "--private-repo", "Other/repo-two")
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("private-link", done.stdout)

    def test_the_openssh_text_finding_does_not_repeat_any_of_it(self):
        text = "first\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW" + "QyNTUxOQAAACD" + "x7Kq3Hn" + "\n"
        out = run_checker(mt_tree({"notes.txt": text}), "--private-repo", PRIVATE, text=False).stdout
        self.assertIn(b"OpenSSH", out)
        self.assertNotIn(b"b3BlbnNz", out)
        self.assertNotIn(b"QyNTUxOQ", out)


class FalseAlarms(unittest.TestCase):
    """Documents a second reader of the key rule built from real documentation: they mention a key and are no key."""

    def test_the_key_elided_and_a_certificate_after_it_is_not_a_key(self):
        marker, end = "-----BEGIN " + "PRIVATE KEY-----", "-----END " + "PRIVATE KEY-----"
        text = ("# The combined PEM file\n\nThe signing tool wants one file with the key first and the certificate after it:\n\n```\n" + marker + "\n...\n" + end
                + "\n-----BEGIN " + "CERTIFICATE-----\nMIIDdzCCAl+gAwIBAgIEAgAAuTANBgkqhkiG9w0BAQUFADBaMQswCQYDVQQGEwJJ\n"
                "RTESMBAGA1UEChMJQmFsdGltb3JlMRMwEQYDVQQLEwpDeWJlclRydXN0MSIwIAYD\n-----END CERTIFICATE-----\n```\n")
        self.assertEqual(mt_scan({"docs/combined-pem.md": text}), [])

    def test_the_public_half_shown_after_a_mention_of_the_private_one_is_not_a_key(self):
        text = ("# Checking the deploy key\n\nThe private key file starts with the line `-----BEGIN " + "OPENSSH PRIVATE KEY-----`.\nThe public half is the `.pub` file:\n\n"
                "    $ cat ~/.ssh/id_ed25519.pub\n    ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKX1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8S9t0U1 me@example.com\n")
        self.assertEqual(mt_scan({"docs/ssh-tutorial.md": text}), [])

    def test_a_path_on_the_next_line_is_not_a_key(self):
        text = ("# Keys\n\nNever commit a file that holds -----BEGIN " + "PRIVATE KEY-----, for example\n"
                "~/Library/Application Support/MeetingTranscriber/Keys2/AuthKey_ABC123DEFG.p8\n")
        self.assertEqual(mt_scan({"docs/keys.md": text}), [])

    def test_the_key_text_ends_at_the_next_armor_line_and_a_prefix_on_the_key_line_is_fine(self):
        begin, end = "-----BEGIN " + "PRIVATE KEY-----", "-----END " + "PRIVATE KEY-----"
        self.assertEqual(mt_scan({"a.txt": begin + "\n" + end + "\n" + "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n"}), [], "behind the END line it is another text")
        self.assertEqual(mt_scan({"c.txt": begin + " ... " + end + " MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n"}), [], "also on the line of the END line")
        self.assertEqual(kinds(mt_scan({"b.txt": begin + "\nINFO [worker1] MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n" + end + "\n"})), ["secret-content"])


class Speed(unittest.TestCase):
    """Inputs that took minutes with the first expressions and loops (a reviewer measured each one). The checker runs as a command with a
    limit, so that a slow one fails the test instead of hanging it; every limit is several times what a slow runner needs for the fix."""

    def within(self, name, files, limit):
        root = mt_tree(files)
        try:
            done = run_checker(root, "--private-repo", PRIVATE, timeout=limit)
        except subprocess.TimeoutExpired:
            self.fail("%s: more than %d seconds" % (name, limit))
        return done

    def test_many_links_in_one_file(self):
        self.within("500,000 link starts in 2 MB (80 s before)", {"CHANGELOG.md": "[x](" * 500000 + "\n"}, 25)

    def test_many_pages_in_one_folder(self):
        pages = {"docs/p%d.md" % i: "[next](p%d.md)\n" % ((i + 1) % 8000) for i in range(8000)}
        done = self.within("8,000 pages that link to each other (19 s before)", pages, 8)
        self.assertEqual(done.returncode, 0, done.stdout)

    def test_comment_openers_without_a_closer(self):
        self.within("500,000 unclosed comments in 2 MB (hours before)", {"page.md": "<!--" * 500000 + "\n", "page.html": "<!--" * 500000 + "\n"}, 10)

    def test_a_long_run_of_backticks(self):
        self.within("16,000 backticks in a line (60 s before)", {"notes.md": "x" + "`" * 16000 + "\n"}, 10)

    def test_a_comment_and_a_code_span_still_hide_their_links(self):
        text = "<!-- [a](gone-a.md) -->\n`[b](gone-b.md)` and ``[c](gone-c.md)`` and [d](gone-d.md)\n"
        found = mt_scan({"README.md": text})
        self.assertEqual([(f.kind, f.line) for f in found], [("dead-link", 2)], "only the link outside code and comments")


class Base64AndBoundaries(unittest.TestCase):
    """A second reviewer's findings: a base64 text spells '-----BEGIN ' three ways, by where it starts; and boundaries that no test held."""

    @staticmethod
    def pem_of(label="PRIVATE KEY"):
        return "-----BEGIN " + label + "-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n-----END " + label + "-----\n"

    def test_a_base64_encoded_key_is_found_whatever_precedes_it(self):
        import base64
        import json
        preambles = {"nothing": "", "1 byte": "x", "2 bytes": "xy", "3 bytes": "xyz", "a label": "key: ", "a comment": "# deploy key\n",
                     "bag attributes": "Bag Attributes\n    localKeyID: 01 00 00 00\n    friendlyName: deploy\nKey Attributes: <No Attributes>\n"}
        for what, preamble in preambles.items():
            for label in ("PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY", "OPENSSH PRIVATE KEY", "ENCRYPTED PRIVATE KEY"):
                with self.subTest(preamble=what, label=label):
                    encoded = base64.b64encode((preamble + self.pem_of(label)).encode()).decode()
                    self.assertEqual(kinds(mt_scan({"secret.yaml": "data:\n  key: %s\n" % encoded})), ["secret-content"], (what, label))
        for padding in range(12):    # every alignment, whatever the length of what comes before
            encoded = base64.b64encode(("x" * padding + self.pem_of()).encode()).decode()
            self.assertEqual(kinds(mt_scan({"k.txt": encoded + "\n"})), ["secret-content"], padding)
        account = json.dumps({"type": "service_account", "project_id": "demo", "private_key": self.pem_of()})
        self.assertEqual(kinds(mt_scan({"creds.txt": base64.b64encode(account.encode()).decode() + "\n"})), ["secret-content"], "a service-account file")
        bundle = "-----BEGIN " + "CERTIFICATE-----\nMIIC\n-----END CERTIFICATE-----\n" + self.pem_of()
        self.assertEqual(kinds(mt_scan({"bundle.txt": base64.b64encode(bundle.encode()).decode() + "\n"})), ["secret-content"], "certificate and key")

    def test_a_base64_encoded_certificate_is_not_a_key_at_any_alignment(self):
        import base64
        certificate = "-----BEGIN " + "CERTIFICATE-----\nMIIC\n-----END CERTIFICATE-----\n"
        for padding in range(6):
            encoded = base64.b64encode(("x" * padding + certificate).encode()).decode()
            self.assertEqual(mt_scan({"ca.txt": encoded + "\n"}), [], padding)

    def test_an_aws_key_id_must_end_where_the_word_ends(self):
        self.assertEqual(mt_scan({"Region.swift": 'let c = "ASIAPACIFICREGIONSETTINGSX"\n'}), [])
        self.assertEqual(kinds(mt_scan({"Region.swift": 'let c = "ASIA' + 'ABCDEFGHIJKLMNOP"\n'})), ["secret-content"])

    def test_a_link_target_of_32_characters_that_looks_like_a_token_is_hidden(self):
        root = mt_tree({"README.md": "[k](0123456789abcdef0123456789abcdef)\n"})
        out = run_checker(root, "--private-repo", PRIVATE).stdout
        self.assertIn("(text that looks like a credential)", out)
        self.assertNotIn("0123456789abcdef0123456789abcdef", out)

    def test_a_link_target_that_is_a_base64_encoded_key_is_not_printed(self):
        import base64
        pem = "-----BEGIN " + "PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n-----END PRIVATE KEY-----\n"
        target = base64.b64encode(("???" + pem).encode()).decode()      # a slash early on: the plain rule for opaque words does not apply
        self.assertIn("/", target)
        out = run_checker(mt_tree({"README.md": "[k](%s)\n" % target}), "--private-repo", PRIVATE).stdout
        self.assertIn("dead-link", out)
        self.assertIn("(text that looks like a credential)", out)
        self.assertNotIn(target[:40], out)

    def test_a_link_to_a_file_in_the_root_of_the_repository_is_fine(self):
        root = make_tree({"LICENSE": "x\n", "meeting-transcriber/README.md": "x\n"})
        os.symlink("../LICENSE", os.path.join(root, "meeting-transcriber", "LICENSE"))
        self.assertEqual(checker.scan(root, "meeting-transcriber", [PRIVATE]), [])

    def test_one_line_with_many_findings_is_one_finding(self):
        marker = "-----BEGIN " + "PRIVATE KEY-----"
        line = (marker + " MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7 ") * 400 + "\n"
        self.assertEqual([(f.kind, f.line) for f in mt_scan({"notes.txt": line})], [("secret-content", 1)])

    def test_findings_come_in_the_order_of_file_and_line(self):
        marker = "-----BEGIN " + "PRIVATE KEY-----"
        key = marker + "\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n"
        found = mt_scan({"b.md": "[x](gone.md)\n\n" + key, "a.md": "text\n[y](gone.md)\n"})
        self.assertEqual([(f.path.split("/")[-1], f.line, f.kind) for f in found], [("a.md", 2, "dead-link"), ("b.md", 1, "dead-link"), ("b.md", 3, "secret-content")])

    def test_a_file_of_exactly_the_size_limit_is_read(self):
        size = 2 * 1024 * 1024
        tail = "\nGH_TOKEN=%s\n" % FAKE_TOKEN
        text = "x" * (size - len(tail)) + tail
        self.assertEqual(len(text), size)
        self.assertEqual(kinds(mt_scan({"export/t.txt": text})), ["secret-content"])

    def test_a_utf8_byte_order_mark_does_not_hide_the_first_line(self):
        found = mt_scan({"README.md": b"\xef\xbb\xbf[ref]: gone.md\n"})
        self.assertEqual([(f.kind, f.line) for f in found], [("dead-link", 1)])

    def test_the_summary_counts_errors_and_warnings_apart(self):
        warn = mt_tree({"README.md": "[x](gone.md)\n"})
        self.assertIn("1 finding(s): 0 error(s), 1 warning(s)", run_checker(warn, "--private-repo", PRIVATE, "--links", "warn").stdout)
        both = mt_tree({"README.md": "[x](gone.md)\n", "notes.txt": "GH_TOKEN=%s\n" % FAKE_TOKEN})
        self.assertIn("2 finding(s): 1 error(s), 1 warning(s)", run_checker(both, "--private-repo", PRIVATE, "--links", "warn").stdout)

    def test_the_flag_wins_over_the_environment_for_the_private_repository(self):
        root = mt_tree({"README.md": "https://github.com/example-owner/private-dev/issues/1\n"})
        done = run_checker(root, "--private-repo", PRIVATE, env={"GITHUB_REPOSITORY": "Other/other"})
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("private-link", done.stdout)

    def test_an_annotation_of_a_finding_without_a_line_has_no_line_property(self):
        root = mt_tree({".env": "x\n"})
        out = run_checker(root, "--private-repo", PRIVATE, env={"GITHUB_ACTIONS": "true"}, text=False).stdout
        self.assertTrue(out.startswith(b"::error file=meeting-transcriber/.env::"), out)
        self.assertNotIn(b"line=", out.splitlines()[0])


class WrappedBase64(unittest.TestCase):
    """A review of the pull request (Codex, reproduced here) found that the encoded marker is looked for line by line, and the tools that
    encode wrap their output: GNU base64 and Python's encodebytes at 76 characters, so the marker can stand across the break."""

    @staticmethod
    def encoded(preamble, label="PRIVATE KEY"):
        import base64
        pem = "-----BEGIN " + label + "-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7\n-----END " + label + "-----\n"
        return base64.b64encode((preamble + pem).encode()).decode()

    @staticmethod
    def wrap(text, width, indent="", end="\n"):
        return end.join(indent + text[i:i + width] for i in range(0, len(text), width)) + end

    def test_the_marker_is_found_whatever_the_width_and_wherever_the_break_falls(self):
        import re
        for width in (76, 64, 60, 40, 20):
            for preamble in range(0, 80):
                encoded = self.encoded("x" * preamble)
                with self.subTest(width=width, preamble=preamble):
                    found = mt_scan({"export.txt": self.wrap(encoded, width)})
                    start = re.search("LS0tLS1CRUdJTi|LS0tQkVHSU4g|LS0tLUJFR0lO", encoded).start()
                    self.assertEqual([(f.kind, f.line) for f in found], [("secret-content", start // width + 1)])

    def test_indentation_and_other_line_ends_do_not_hide_it(self):
        for preamble in range(0, 60, 3):          # whatever the offset, so that the break falls inside the marker for some of them
            encoded = self.encoded("x" * preamble)
            cases = {
                "CRLF": self.wrap(encoded, 76, end="\r\n"),
                "indented by spaces (a YAML block)": "data: |\n" + self.wrap(encoded, 76, indent="  "),
                "indented by tabs": self.wrap(encoded, 70, indent="\t\t"),
                "a label on the first line": "key: " + self.wrap(encoded, 60, indent="     ").lstrip(),
                "blank lines between": self.wrap(encoded, 50, end="\n\n"),
                "form feeds and vertical tabs": self.wrap(encoded, 44, end="\x0c\x0b\n"),
            }
            for what, text in cases.items():
                with self.subTest(what=what, preamble=preamble):
                    self.assertEqual(kinds(mt_scan({"export.txt": text})), ["secret-content"], what)

    def test_two_wrapped_keys_are_two_findings_each_with_its_own_line(self):
        a, b = self.encoded("a" * 5), self.encoded("b" * 41)
        first, second = self.wrap(a, 76), self.wrap(b, 76)
        text = "first\n" + first + "between\n\n" + second
        first_block_at = 2                                           # line 1 is "first"
        second_block_at = first_block_at + first.count("\n") + 2     # then the block, "between" and an empty line
        expected = [first_block_at + self.start_of_marker(a) // 76, second_block_at + self.start_of_marker(b) // 76]
        self.assertEqual([f.line for f in mt_scan({"export.txt": text})], expected)

    @staticmethod
    def start_of_marker(encoded):
        import re
        return re.search("LS0tLS1CRUdJTi|LS0tQkVHSU4g|LS0tLUJFR0lO", encoded).start()

    def test_a_wrapped_certificate_and_ordinary_text_are_no_key(self):
        import base64
        certificate = base64.b64encode(("x" * 31 + "-----BEGIN " + "CERTIFICATE-----\nMIIC\n-----END CERTIFICATE-----\n").encode()).decode()
        self.assertEqual(mt_scan({"ca.txt": self.wrap(certificate, 76)}), [])
        prose = "the quick brown fox jumps over the lazy dog and then rests in the shade of an old oak tree\n" * 200
        self.assertEqual(mt_scan({"notes.txt": prose}), [])

    def test_a_big_wrapped_file_and_a_file_of_tiny_words_are_fast(self):
        import base64
        import os as _os
        big = self.wrap(base64.b64encode(_os.urandom(1500000)).decode(), 76)               # 2 MB, no marker
        words = "a " * 1000000 + "\n"                                                         # a million runs of white space
        many = (self.wrap(self.encoded("x" * 7), 76) * 2000)                                # many encoded keys
        markers = "LS0tLS1CRUdJTiBQUklWQVRF\n" * 80000                                       # 80,000 findings: each needs its line number
        for name, text, limit in (("2 MB of wrapped base64", big, 20), ("a million words", words, 20), ("2,000 encoded keys", many, 20),
                                  ("80,000 encoded markers (32 s when every line is counted from the top)", markers, 12)):
            with self.subTest(name=name):
                root = mt_tree({"export.txt": text})
                try:
                    run_checker(root, "--private-repo", PRIVATE, timeout=limit)
                except subprocess.TimeoutExpired:
                    self.fail("%s: more than %d seconds" % (name, limit))


class NeverPrintsASecret(unittest.TestCase):
    def test_a_link_whose_target_is_a_credential_is_reported_without_it(self):
        value = token("gh" + "p_", "Zz9Yy8Xx7Ww6Vv5Uu4Tt3Ss2Rr1Qq0Pp9Oo8Nn")
        pem_like = "-----BEGIN " + "RSA PRIVATE KEY-----"
        root = make_tree({"meeting-transcriber/README.md": "see [x](%s) and [y](%s)\n" % (value, pem_like)})
        done = run_checker(root, "--private-repo", PRIVATE)
        self.assertIn("dead-link", done.stdout)       # the link is still reported ...
        self.assertIn("secret-content", done.stdout)  # ... and so is the credential on that line ...
        self.assertNotIn(value, done.stdout + done.stderr)  # ... but its text is nowhere in the output
        self.assertNotIn(pem_like, done.stdout + done.stderr)


class CommandLine(unittest.TestCase):
    def run_cli(self, root, *args, env=None):
        return run_checker(root, *args, env=env)

    def test_clean_tree_exits_zero_and_says_so(self):
        root = make_tree({"README.md": "x", "meeting-transcriber/README.md": "[x](../README.md)\n"})
        done = self.run_cli(root, "--private-repo", PRIVATE)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("no findings", done.stdout)

    def test_links_are_errors_by_default_and_warnings_on_request(self):
        root = make_tree({"meeting-transcriber/README.md": "[x](gone.md)\n"})
        errors = self.run_cli(root, "--private-repo", PRIVATE)
        self.assertEqual(errors.returncode, 1)
        self.assertIn("dead-link", errors.stdout)
        warned = self.run_cli(root, "--private-repo", PRIVATE, "--links", "warn")
        self.assertEqual(warned.returncode, 0)
        self.assertIn("dead-link", warned.stdout)

    def test_secrets_stay_errors_even_when_links_only_warn(self):
        root = make_tree({"meeting-transcriber/.env": "x"})
        self.assertEqual(self.run_cli(root, "--private-repo", PRIVATE, "--links", "warn").returncode, 1)

    def test_the_repository_itself_is_never_taken_as_private(self):
        # In this public repository its own URLs are fine: only --private-repo names a private one, never GITHUB_REPOSITORY.
        root = make_tree({"meeting-transcriber/README.md": "[a](https://github.com/example-owner/private-dev/x)\n"})
        self.assertEqual(self.run_cli(root).returncode, 0)
        self.assertEqual(self.run_cli(root, env={"GITHUB_REPOSITORY": PRIVATE}).returncode, 0)
        done = self.run_cli(root, "--private-repo", PRIVATE)
        self.assertEqual(done.returncode, 1)
        self.assertIn("private-link", done.stdout)

    def test_github_annotations_only_inside_actions(self):
        root = make_tree({"meeting-transcriber/README.md": "x\n[x](gone.md)\n"})
        plain = self.run_cli(root, "--private-repo", PRIVATE)
        self.assertNotIn("::error", plain.stdout)
        annotated = self.run_cli(root, "--private-repo", PRIVATE, env={"GITHUB_ACTIONS": "true"})
        self.assertIn("::error file=meeting-transcriber/README.md,line=2::", annotated.stdout)

    def test_usage_errors_exit_two(self):
        self.assertEqual(self.run_cli("/no/such/folder").returncode, 2)
        self.assertEqual(self.run_cli(make_tree({"README.md": "x"})).returncode, 2)  # no meeting-transcriber/ inside
        self.assertEqual(run_checker().returncode, 2)


if __name__ == "__main__":
    unittest.main(verbosity=1)
