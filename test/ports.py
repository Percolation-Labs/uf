"""Loopback port selection for UF servers, which bind HTTP and adjacent gRPC."""
import errno
import socket


def free_pair():
    # Every UF server also binds the adjacent gRPC port.
    for _ in range(100):
        with socket.socket() as http, socket.socket() as grpc:
            http.bind(("127.0.0.1", 0))
            candidate = http.getsockname()[1]
            if candidate == 65535:
                continue
            try:
                grpc.bind(("127.0.0.1", candidate + 1))
            except OSError as error:
                if error.errno != errno.EADDRINUSE:
                    raise
                continue
            return candidate
    raise RuntimeError("no available HTTP/gRPC port pair")

