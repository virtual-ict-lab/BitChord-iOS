"""Run the app's Swift sign-in controller with isolated, in-memory services."""
from pathlib import Path
import os
import subprocess
import tempfile


here = Path(__file__).resolve().parent
sources = here.parents[1] / "AppleApp" / "Sources"
with tempfile.TemporaryDirectory(prefix="auth-recovery-") as directory:
    temp = Path(directory)
    files = [here / "recovery" / "Services.swift", here / "recovery" / "Recovery.swift"]
    for name in ("App/Keychain", "App/AuthStore", "App/AuthController",
                 "App/SharedSessionCredential", "UI/SignInCapture", "UI/SignInNavigation"):
        source = sources / (name + ".swift")
        body = source.read_text(encoding="utf-8")
        # Keep the production code paths and supply only the external interfaces.
        body = body.replace("import Security\n", "").replace("import BitChordShared\n", "")
        body = body.replace("UserDefaults.standard", "fixtureDefaults")
        target = temp / source.name
        target.write_text(body, encoding="utf-8")
        files.append(target)
    binary = temp / "verify"
    subprocess.run(["swiftc", "-swift-version", "5", *files, "-o", binary], cwd=temp, check=True)
    subprocess.run([binary], cwd=temp, check=True,
                   env=dict(os.environ, HOME=directory, CFFIXED_USER_HOME=directory, XDG_CONFIG_HOME=directory))
