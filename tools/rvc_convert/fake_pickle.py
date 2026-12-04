import pickle

class _Dummy:
    def __init__(self, *a, **k): pass
    def __setstate__(self, s): pass

class Unpickler(pickle.Unpickler):
    def find_class(self, m, n):
        if m.split(".")[0] == "fairseq":
            return _Dummy
        return super().find_class(m, n)

def load(f):
    with open(f, "rb") as fh:
        return Unpickler(fh).load()
