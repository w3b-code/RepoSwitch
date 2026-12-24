"""Independent filesystem oracle for each isolated, synthetic Files UI group."""
from pathlib import Path
import sys

PROBE = b"RepoSwitch Files diagnostic v1\n"
NAMES = (
    "RepoSwitchSaveTest",
    "RepoSwitchCancelTest",
    "RepoSwitchLocalTest",
    "RepoSwitchNativeOpenProbe",
    "RepoSwitchNativeSaveProbe",
)
# A separate fresh simulator is used for each group. All outputs not listed
# here must be absent, even outputs belonging to another group's scenarios.
GROUPS = {
    "ask": (
        {"external/AskExportTarget/RepoSwitchSaveTest.txt": b"hello"},
        {"12"},
    ),
    "diagnostics": (
        {
            "external/NativeOpenTarget/RepoSwitchNativeOpenProbe.txt": PROBE,
            "external/NativeSaveTarget/RepoSwitchNativeSaveProbe.txt": PROBE,
        },
        set(),
    ),
    "fixed": (
        {
            "external/ExternalFolderTest/RepoSwitchSaveTest.txt": b"hello",
            "own/Downloads/RepoSwitchLocalTest.txt": b"hello",
        },
        {"12", "14"},
    ),
}


def verify(group, app, helper):
    expected_files, expected_fetches = GROUPS[group]
    own = app / "Documents"
    shared = helper / "Documents"
    roots = {"own": own, "external": shared}
    expected = {}
    for location, payload in expected_files.items():
        domain, relative = location.split("/", 1)
        file = roots[domain] / relative
        assert file.is_file(), f"Missing required file: {location}"
        assert file.read_bytes() == payload, f"Wrong bytes: {location}"
        expected[file] = payload

    actual = {
        file
        for directory in roots.values()
        for stem in NAMES
        for file in directory.rglob(stem + "*.txt")
    }
    assert actual == set(expected), "Wrong destination, missing output, or unexpected duplicate"
    for stem in NAMES:
        assert not list((app / "tmp").rglob(stem + "*.txt")), "App-owned temporary file remains"
    assert not list((app / "tmp/RepoSwitch-PendingExports-v1").glob("*")), "Legacy staging remains"
    assert not list((app / "tmp/RepoSwitch-FilesProbe-v1").glob("*")), "Diagnostic staging remains"
    cache = app / "Library/Caches"
    actual_fetches = {
        file.name.removeprefix("RepoSwitch-FixtureFetch-")
        for file in cache.glob("RepoSwitch-FixtureFetch-*")
        if file.is_file()
    }
    assert actual_fetches == expected_fetches, "Unexpected or missing fixture byte transport"
    assert "13" not in actual_fetches, "Cancelled choice must not fetch file bytes"


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[1] not in GROUPS:
        sys.exit("Usage: FilesOracle.py ask|diagnostics|fixed APP_CONTAINER STORAGE_FIXTURE")
    group = sys.argv[1]
    verify(group, Path(sys.argv[2]), Path(sys.argv[3]))
    print("PASS:", {
        "ask": "one external file, no download on cancel, no app copy or staging",
        "diagnostics": "native Open and Save confirmed with exact external bytes, no duplicates or staging",
        "fixed": "external bookmark after relaunch and local fallback each saved once, no duplicate or staging",
    }[group])
