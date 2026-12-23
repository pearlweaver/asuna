"""Model and asset paths for asuna-rvc, plus the first-run downloads.

Layout under ~/.local/share/asuna/rvc (each piece is overridable by env):

    models/YuukiAsuna.pth                              ASUNA_RVC_MODEL
    models/added_IVF281_Flat_nprobe_1_YuukiAsuna_v2.index  ASUNA_RVC_INDEX
    assets/hubert_base/{config.json,preprocessor_config.json,pytorch_model.bin}
    assets/rmvpe/rmvpe.pt                              ASUNA_RVC_ASSETS

The user's voice model and its FAISS index are unzipped from YuukiAsuna.zip by
the Nix activation. The HuBERT and rmvpe weights are DOWNLOADS, not build
products - the same pattern as the whisper model: fetched once with curl,
reused afterwards, and a clear error (not a silent crash loop) when the
machine is offline and a file is missing.
"""
import os
import subprocess
import sys
from pathlib import Path

HUGGINGFACE_BASE = "https://huggingface.co/lj1995/VoiceConversionWebUI/resolve/main"

DEFAULT_MODEL_NAME = "YuukiAsuna.pth"
DEFAULT_INDEX_NAME = "added_IVF281_Flat_nprobe_1_YuukiAsuna_v2.index"

# Local path under the assets dir -> path in the Hugging Face repository.
REQUIRED_ASSETS = {
    "hubert_base/config.json": "hubert_base/config.json",
    "hubert_base/preprocessor_config.json": "hubert_base/preprocessor_config.json",
    "hubert_base/pytorch_model.bin": "hubert_base/pytorch_model.bin",
    "rmvpe/rmvpe.pt": "rmvpe.pt",
}


def rvc_root() -> Path:
    return Path(
        os.environ.get("ASUNA_RVC_ROOT", str(Path.home() / ".local/share/asuna/rvc"))
    )


def model_path() -> Path:
    return Path(
        os.environ.get("ASUNA_RVC_MODEL") or rvc_root() / "models" / DEFAULT_MODEL_NAME
    )


def index_path() -> Path:
    return Path(
        os.environ.get("ASUNA_RVC_INDEX") or rvc_root() / "models" / DEFAULT_INDEX_NAME
    )


def assets_dir() -> Path:
    return Path(os.environ.get("ASUNA_RVC_ASSETS") or rvc_root() / "assets")


def _download(url: str, destination: Path) -> None:
    """Fetch one file with curl; a failed download leaves no partial file."""
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_suffix(destination.suffix + ".part")
    try:
        result = subprocess.run(
            [
                "curl", "-L", "--fail", "--retry", "3", "--connect-timeout", "20",
                "-o", str(partial), url,
            ],
            capture_output=True,
            text=True,
        )
    except OSError as e:
        # curl missing (FileNotFoundError) or not executable: same clear
        # message as a failed download, and `from None` so the OSError is not
        # chained into the traceback.
        partial.unlink(missing_ok=True)
        raise RuntimeError(
            "asuna-rvc: could not download %s\n"
            "  curl: %s\n"
            "  Connect once to the internet, or put the file at %s by hand."
            % (url, e, destination)
        ) from None
    if result.returncode != 0:
        partial.unlink(missing_ok=True)
        raise RuntimeError(
            "asuna-rvc: could not download %s\n"
            "  curl: %s\n"
            "  Connect once to the internet, or put the file at %s by hand."
            % (url, (result.stderr or "").strip() or "exit %d" % result.returncode,
               destination)
        )
    partial.replace(destination)


def ensure_assets(asset_dir=None, downloader=None) -> Path:
    """Download the missing HuBERT/rmvpe files (idempotent) and return the dir."""
    root = Path(asset_dir) if asset_dir else assets_dir()
    download = downloader or _download
    missing = [local for local in REQUIRED_ASSETS if not (root / local).is_file()]
    if missing:
        print(
            "asuna-rvc: fetching %d missing asset(s) into %s"
            % (len(missing), root),
            file=sys.stderr,
            flush=True,
        )
    for local in missing:
        download(HUGGINGFACE_BASE + "/" + REQUIRED_ASSETS[local], root / local)
    return root
