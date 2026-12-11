"""Verify the Japanese strings and background audio mode actually shipped in the IPA."""
import json
import plistlib
import sys
from pathlib import Path
from zipfile import ZipFile

catalog = Path(__file__).resolve().parents[1] / "AppleApp/Resources/Localization/Localizable.xcstrings"
strings = json.loads(catalog.read_text(encoding="utf-8"))["strings"]
app = "Payload/BitChord.app/"
with ZipFile(sys.argv[1]) as ipa:
    info = plistlib.loads(ipa.read(app + "Info.plist"))
    assert not info.get("BitChordFriendsServiceURL"), "IPA contains a default Friends server URL"
    assert "audio" in info["UIBackgroundModes"]
    shipped = plistlib.loads(ipa.read(app + "ja.lproj/Localizable.strings"))
    failures = []
    for key, entry in strings.items():
        if not key or entry.get("shouldTranslate") is False:
            continue
        unit = entry.get("localizations", {}).get("ja", {}).get("stringUnit", {})
        if not unit.get("value") or shipped.get(key) != unit["value"]:
            failures.append(key)
    assert not failures, f"{len(failures)} missing or mismatched Japanese strings: {failures[:15]}"
    widget = plistlib.loads(ipa.read(app + "PlugIns/BitChordWidget.appex/ja.lproj/Localizable.strings"))
    assert widget["Playing"] == "再生中" and widget["Next track"] == "次の曲"
print(f"Verified {len(shipped)} packaged Japanese strings, widget labels and iOS background audio mode")
