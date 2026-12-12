# -I excludes the user site and current working directory. The application
# itself remains importable only from the extracted release directory.
from pathlib import Path
import ctypes
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
ctypes.windll.user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))

from controller.windows.app import main

raise SystemExit(main())
