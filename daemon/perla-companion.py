#!/usr/bin/env python3
"""Perla launcher: expose the installed package and start the daemon."""
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.expanduser("~/.local/lib/perla"))
os.environ.setdefault("PERLA_TEXTIFY_PATH", os.path.join(_HERE, "perla-textify.py"))

from perla_companion.daemon import main  # Task 18: perla_companion.main

if __name__ == "__main__":
    main()
