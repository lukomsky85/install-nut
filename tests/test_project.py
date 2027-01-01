import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "src"
TEMPLATES = ["dashboard.html", "ups.html"]
DIRECTIVE = re.compile(
    r"@(?:(?:VAR|IFSUPP|DATE|UPSSTATSPATH|UPSIMAGEPATH) [^@\n]*|HOSTLINK|HOSTDESC|HOST|STATUS|RUNTIME|"
    r"UPSTEMP|DEGREES|VERSION|FOREACHUPS|ENDFOR|ELSE|ENDIF|TEMPC|REFRESH)@")


class Project(unittest.TestCase):
    def test_build_is_current(self):
        subprocess.run([sys.executable, ROOT / "build.py", "--check"], check=True)

    def test_shell_syntax(self):
        subprocess.run(["bash", "-n", ROOT / "install-nut.sh"], check=True)

    def test_python_syntax(self):
        for path in SRC.glob("*.py"):
            compile(path.read_text(encoding="utf-8"), path.name, "exec")

    def test_no_stray_at_sign(self):
        # upsstats.cgi вырезает всё после лишнего символа "@"
        for name in TEMPLATES:
            rest = DIRECTIVE.sub("", (SRC / name).read_text(encoding="utf-8"))
            bad = [line.strip()[:80] for line in rest.splitlines() if "@" in line]
            self.assertEqual(bad, [], name)

    @unittest.skipUnless(shutil.which("node"), "нет node")
    def test_javascript_syntax(self):
        for name in TEMPLATES:
            html = (SRC / name).read_text(encoding="utf-8")
            for script in re.findall(r"<script>(.*?)</script>", html, re.S):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8") as handle:
                    handle.write(DIRECTIVE.sub("0", script))
                    handle.flush()
                    subprocess.run(["node", "--check", handle.name], check=True)

    def test_input_validation(self):
        module = {"__name__": "helper"}
        exec((SRC / "nut-web-maintenance.py").read_text(encoding="utf-8"), module)
        with self.assertRaises(ValueError):
            module["check_field"]('x"\nMONITOR evil', r'[^"\\#\x00-\x1f]{1,60}', "название")
        self.assertTrue(module["is_remote"]("ups@10.0.0.2"))
        self.assertFalse(module["is_remote"]("ups@localhost"))


if __name__ == "__main__":
    unittest.main()
