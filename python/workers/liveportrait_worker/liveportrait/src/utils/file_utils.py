import os
import os.path as osp


def suffix(filename):
    """Return a filename's extension without its leading dot."""
    position = filename.rfind(".")
    return filename[position + 1:] if position != -1 else ""


def mkdir(directory, log=False):
    if not osp.exists(directory):
        os.makedirs(directory, exist_ok=True)
        if log:
            print(f"Make dir: {directory}")
    return directory
