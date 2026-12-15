"""scripts/remove_debian_packages.py: dpkg-style removal without dpkg."""

import importlib.util
from pathlib import Path
from types import ModuleType

import pytest

ROOT = Path(__file__).resolve().parents[2]


def _load() -> ModuleType:
    path = ROOT / "scripts" / "remove_debian_packages.py"
    spec = importlib.util.spec_from_file_location("remove_debian_packages", path)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


remove = _load()


def _install(root: Path, package: str, files: dict[str, str]) -> None:
    """Lay out a package the way dpkg leaves it, with a distroless status.d."""
    dirs: set[str] = set()
    for name, body in files.items():
        target = root / name.lstrip("/")
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(body)
        parent = Path(name).parent
        while str(parent) != "/":
            dirs.add(f"{parent}/")
            parent = parent.parent
    info = root / "var/lib/dpkg/info"
    info.mkdir(parents=True, exist_ok=True)
    (info / f"{package}.list").write_text("\n".join(["/", *sorted(dirs), *files]) + "\n")
    (info / f"{package}.md5sums").write_text("")
    status = root / "var/lib/dpkg/status.d"
    status.mkdir(parents=True, exist_ok=True)
    (status / package).write_text(f"Package: {package}\n")


def test_removes_files_records_and_empty_directories(tmp_path: Path) -> None:
    site = "/usr/lib/python3/dist-packages"
    _install(
        tmp_path,
        "python3-pip",
        {
            f"{site}/pip/__init__.py": "",
            f"{site}/pip/_vendor/bom.cdx.json": "{}",
            "/usr/bin/pip": "",
        },
    )
    _install(tmp_path, "python3-keep", {f"{site}/keep/__init__.py": ""})
    cache = tmp_path / site.lstrip("/") / "pip/__pycache__"
    cache.mkdir()
    (cache / "__init__.cpython-314.pyc").write_bytes(b"")
    (tmp_path / "usr/bin/pip3").symlink_to("pip")
    # The base's lists cut names at the first space: this file is listed as
    # "Lorem", and goes only because no other package lists its directory.
    text = tmp_path / site.lstrip("/") / "pip/_vendor/text"
    text.mkdir()
    (text / "Lorem ipsum.txt").write_text("")
    with (tmp_path / "var/lib/dpkg/info/python3-pip.list").open("a") as listing:
        listing.write(f"/usr/bin/pip3\n{site}/pip/_vendor/text\n{site}/pip/_vendor/text/Lorem\n")

    assert remove.main(["--root", str(tmp_path), "python3-pip"]) == 0

    assert not (tmp_path / site.lstrip("/") / "pip").exists()
    assert not (tmp_path / "usr/bin/pip").exists()
    assert not (tmp_path / "usr/bin/pip3").is_symlink()
    assert not list((tmp_path / "var/lib/dpkg/info").glob("python3-pip.*"))
    assert not (tmp_path / "var/lib/dpkg/status.d/python3-pip").exists()
    # Directories another package still uses stay, with its files.
    assert (tmp_path / site.lstrip("/") / "keep/__init__.py").is_file()
    assert (tmp_path / "var/lib/dpkg/status.d/python3-keep").is_file()


def test_unknown_package_fails(tmp_path: Path, capsys: pytest.CaptureFixture[str]) -> None:
    (tmp_path / "var/lib/dpkg/info").mkdir(parents=True)
    assert remove.main(["--root", str(tmp_path), "python3-missing"]) == 1
    assert "python3-missing" in capsys.readouterr().err
