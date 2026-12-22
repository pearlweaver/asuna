#!/usr/bin/env python3
"""Asuna launcher: expose the installed package and start the daemon."""
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.expanduser("~/.local/lib/asuna"))
os.environ.setdefault("ASUNA_TEXTIFY_PATH", os.path.join(_HERE, "asuna-textify.py"))

from asuna_companion.main import main

if __name__ == "__main__":
    main()
