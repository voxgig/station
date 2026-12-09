# A body the SDK reads as it goes may be read with any of a file object's
# methods, and each has its own sign that the body has ended.


def whole(size):
    return size is None or (isinstance(size, int) and 0 > size)


class Readable:
    """A subclass makes each read in _take(name, arg, ended), where ended
    says whether what came back reached the end."""

    def read(self, size=-1):
        to_end = whole(size)
        return self._take('read', size, lambda got: to_end or _ended(got, size))

    def read1(self, size=-1):
        return self._take('read1', size, lambda got: _ended(got, size))

    def readline(self, size=-1):
        return self._take('readline', size, lambda got: _ended(got, size))

    def readlines(self, hint=-1):
        to_end = hint is None or (isinstance(hint, int) and 0 >= hint)
        return self._take('readlines', hint, lambda got: to_end or not got)

    def readinto(self, buffer):
        return self._take('readinto', buffer,
                          lambda got: _ended_into(got, buffer))

    def readinto1(self, buffer):
        return self._take('readinto1', buffer,
                          lambda got: _ended_into(got, buffer))

    def __iter__(self):
        return self

    def __next__(self):
        line = self.readline()
        if not line:
            raise StopIteration
        return line

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


def _ended(got, size):
    return not got and 0 != size


def _ended_into(got, buffer):
    return 0 == got and 0 < memoryview(buffer).nbytes
