"""Offline regression tests for the embedded Python installer."""
import io
from pathlib import Path
import shlex
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "install.sh"
CODE = SCRIPT.read_text(encoding="utf-8").split("<<'PY'\n")[1].rsplit("\nPY\n", 1)[0]


class InstallerTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.ns = {"__name__": "installer"}
        with patch.object(sys, "argv", ["test", str(self.root / "install.sh")]):
            exec(compile(CODE, str(SCRIPT), "exec"), self.ns)
        self.path = self.root / "server.properties"
        stdout = redirect_stdout(io.StringIO())
        stdout.__enter__()
        self.addCleanup(stdout.__exit__, None, None, None)

    def configure(self, generated, imported, answers):
        self.path.write_bytes(imported)
        with patch("builtins.input", side_effect=answers) as prompts:
            self.ns["configure"](self.path, self.ns["property_lines"](generated))
            self.assertEqual(prompts.call_count, len(answers))
        return self.path.read_bytes()

    def test_world_import(self):
        dest = self.root / "server"
        dest.mkdir()
        self.ns["import_files"](dest, None)
        self.assertFalse((dest / "world").exists())
        files = ["world/level.dat", "world/region/r.0.0.mca", "world/DIM-1/region/r.1.0.mca"]
        for name in files:
            source = self.root / name
            source.parent.mkdir(parents=True, exist_ok=True)
            source.write_bytes(b"\x00\xff")
        self.ns["import_files"](dest, None)
        for name in files:
            self.assertEqual((dest / name).read_bytes(), b"\x00\xff")
            (dest / name).write_bytes(b"changed")
            self.assertEqual((self.root / name).read_bytes(), b"\x00\xff")

    def test_version_gates_and_imports(self):
        generated = b"server-port=25565\nallow-flight=false\nonline-mode=true\n"
        imported = b"# unchanged\r\nenforce-secure-profile=true\r\nonline-mode=false"
        result = self.configure(generated, imported, ["y", "0", "65536", "25583", "bad", "y", ""])
        self.assertEqual(result, imported + b"\nserver-port=25583\nallow-flight=true\n")

    def test_additional_types(self):
        self.ns["PROPERTY_PROMPTS"] = {"motd": str, "max-players": (1, 1000),
                                       "difficulty": ["easy", "hard"]}
        data = b"motd=old\\\n  text\nmax-players=5\ndifficulty=easy\n"
        result = self.configure(data, data, ["y", "Hi\u4e2d", "0", "30", "test", "HARD"])
        self.assertEqual(result, b"motd=Hi\\u4E2D\nmax-players=30\ndifficulty=hard\n")

    def test_unchanged_bytes(self):
        self.ns["PROPERTY_PROMPTS"] = {"server-port": (1, 65535), "online-mode": bool}
        data = b"# hi\r\nmotd=\xe4\xb8\xad\\\r\nserver-port=40\r\n!online-mode=false\r\n"
        self.assertEqual(self.configure(data, data, ["y"]), data)

    def test_template_and_agent(self):
        (self.root / "start.sh").write_text(
            "LANG=zh_CN.UTF8 java -javaagent:authlib-injector-0.jar=https\\://example.org/api "
            "@user_jvm_args.txt {$SERVERJAR} nogui\n")
        agent = self.root / "authlib-injector-1.jar"
        agent.touch()
        with patch("shutil.which", return_value="/usr/bin/java"), patch("subprocess.run") as run:
            run.return_value.returncode = 0
            run.return_value.stderr = 'openjdk version "21.0.1"'
            run.return_value.stdout = ""
            env, words = self.ns["template"](21)
        self.assertEqual(self.ns["authlib"](words), agent)
        dest = self.root / "server"
        dest.mkdir()
        self.ns["write_start"](dest, env, words, ["@libraries/test/unix_args.txt"])
        command = shlex.split((dest / "start.sh").read_text().splitlines()[-1])
        self.assertIn("-javaagent:authlib-injector-1.jar=https://example.org/api", command)
        self.assertIn("@libraries/test/unix_args.txt", command)
        self.assertNotIn("-jar", command)

    def test_maven_fallback_is_sticky(self):
        urls = []

        def request(url, **kwargs):
            urls.append(url)
            if len(urls) == 1:
                raise RuntimeError("timeout")
            return b"ok"

        self.ns["fetch"] = request
        with patch.dict("os.environ", {}, clear=True):
            repo = self.ns["Maven"]("neoforge")
        repo.get("first")
        repo.get("second")
        self.assertEqual(urls, [repo.origin + "/first", self.ns["MAVEN_FALLBACK"] + "/first",
                                self.ns["MAVEN_FALLBACK"] + "/second"])

    def test_neoforge_version_boundaries(self):
        class Repo:
            def get(self, path):
                versions = ["21.1.2", "21.1.13", "21.1.18-beta", "21.10.20", "26.1.0.5", "26.1.1.2"]
                xml = "".join(f"<version>{v}</version>" for v in versions)
                return f"<metadata><versioning><versions>{xml}</versions></versioning></metadata>"

        self.assertIn("/21.1.13/", self.ns["neo_path"]("1.21.1", Repo()))
        self.assertIn("/26.1.0.5/", self.ns["neo_path"]("26.1", Repo()))


if __name__ == "__main__":
    unittest.main()
