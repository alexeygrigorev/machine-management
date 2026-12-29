"""One bounded slow JSON upload and a second tiny request on the canary only."""

from concurrent.futures import ThreadPoolExecutor
import http.client
from threading import Event
import time

from forwarding import HOST, PATH, probe

started = Event()
release = Event()


def upload():
    conn = http.client.HTTPSConnection(HOST, timeout=10)
    try:
        conn.putrequest("POST", PATH)
        conn.putheader("Content-Type", "application/json")
        conn.putheader("User-Agent", "DTC-canary-admission/1")
        conn.putheader("Content-Length", "4096")
        conn.endheaders()
        conn.send(b"{" + b" " * 2047)
        started.set()
        if not release.wait(6):
            raise TimeoutError("second probe delayed")
        conn.send(b" " * 2047 + b"}")
        response = conn.getresponse()
        response.read()
        assert response.status == 204 and response.headers["X-Canary-Import"] == "accepted"
    finally:
        conn.close()


def main():
    conn = http.client.HTTPSConnection(HOST, timeout=3)
    headers = {"Content-Type": "application/json"}
    try:
        with ThreadPoolExecutor(max_workers=1) as pool:
            request = pool.submit(upload)
            try:
                assert started.wait(5)
                time.sleep(1.5)  # Outside the one-second rate window.
                h = probe(conn, PATH, 429, headers, b"{}")
                assert "X-Canary-Import" not in h
                probe(conn, "/", 200)
            finally:
                release.set()
            request.result()
        time.sleep(1.5)
        probe(conn, PATH, 204, headers, b"{}")
        print("PASS concurrent import rejected, ordinary GET healthy, first and subsequent imports accepted")
    finally:
        conn.close()


if __name__ == "__main__":
    main()
