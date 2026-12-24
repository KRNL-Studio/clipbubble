import atexit
import os
import shutil
import tempfile

# Every test gets throwaway data: point the store at a temp folder before anything imports it.
HOME = tempfile.mkdtemp(prefix="clipbubble-pytests-")
atexit.register(shutil.rmtree, HOME, ignore_errors=True)
os.environ["CLIPBUBBLE_HOME"] = HOME
os.environ["CLIPBUBBLE_DOWNLOADS"] = os.path.join(HOME, "Downloads")
os.environ["CLIPBUBBLE_DEVICE_NAME"] = "Linux test"
# Pairing and subcommands must also use an isolated ~/.ssh and config directory.
os.environ["HOME"] = HOME
