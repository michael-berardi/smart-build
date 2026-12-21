"""Build backend that installs nothing: it names the installer that replaced the Python package."""


def build_wheel(*_args, **_kwargs):
    raise SystemExit(
        "Smart Build 1.0 is a native program, no longer a Python package. Your current version still works. To move, run:\n"
        "  curl -fsSL https://github.com/michael-berardi/smart-build/releases/latest/download/install.sh | sh\n"
        "then remove the old copy with `uv tool uninstall smart-build` or `pipx uninstall smart-build`."
    )


build_sdist = build_editable = prepare_metadata_for_build_wheel = build_wheel
