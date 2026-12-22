#!/usr/bin/env python3
"""Host-side HTTP(S) server for the NSURLSession guest tests.

usage: urlsession-test-server.py PORT [CERTFILE KEYFILE [TLSVERSION]]
Binds 127.0.0.1 only. With a certificate and key it serves HTTPS, with TLSVERSION
(1.2 or 1.3) that version only.

/auth asks for user "user", password "secret": scheme=basic (the default) or
digest (RFC 7616, qop=auth, algorithm=MD5 or SHA-256), realm=NAME, sent as UTF-8 or with
charset=latin-1 as that; with to=URL
it redirects there once authorized.
"""
import base64
import hashlib
import json
import re
import ssl
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.command, self.path))

    def reply(self, status, body=b"", content_type="text/plain; charset=utf-8", headers=()):
        self.send_response(status)
        if content_type is not None:
            self.send_header("Content-Type", content_type)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def authorized(self, scheme, realm, algorithm):
        given = self.headers.get("Authorization", "")
        if scheme == "basic":
            return given == "Basic " + base64.b64encode(b"user:secret").decode()
        if not given.startswith("Digest "):
            return False
        fields = {k: v.strip('"') for k, v in re.findall(r'(\w+)=("[^"]*"|[^, ]+)', given[7:])}
        digest = {"MD5": hashlib.md5, "SHA-256": hashlib.sha256}[algorithm]

        def h(text):
            return digest(text.encode()).hexdigest()

        if fields.get("nonce") != "abc123" or fields.get("uri") != self.path or fields.get("username") != "user":
            return False
        return fields.get("response") == h(":".join((
            h("user:%s:secret" % realm), "abc123", fields.get("nc", ""), fields.get("cnonce", ""), "auth",
            h(self.command + ":" + self.path))))

    def read_chunked(self):
        body = b""
        while True:
            line = self.rfile.readline()
            if not line.endswith(b"\r\n"):
                return None
            size = int(line.split(b";")[0], 16)
            chunk = self.rfile.read(size + 2)
            if len(chunk) != size + 2:
                return None
            if size == 0:
                return body
            body += chunk[:-2]

    def handle_any(self):
        # The response body comes later, with a length or up to the close. It
        # says whether any request body arrived, a last chunk included.
        if self.path in ("/reject-close", "/reject-until-close"):
            self.send_response(413)
            if self.path == "/reject-close":
                self.send_header("Content-Length", "8")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.flush()
            self.connection.settimeout(1)
            try:
                received = self.rfile.read1(4096)
            except TimeoutError:
                received = b""
            self.wfile.write(b"complete" if received else b"rejected")
            self.close_connection = True
            return
        if self.path == "/reject":  # answers without reading the body
            self.reply(413, b"rejected")
            self.wfile.flush()
            time.sleep(8)
            self.close_connection = True
            return
        url = urlsplit(self.path)
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            body = self.read_chunked()
            if body is None:  # the client gave up on the request
                self.close_connection = True
                return
        else:
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length) if length else b""
            if len(body) != length:
                self.close_connection = True
                return

        if url.path == "/text":
            self.reply(200, b"hello from host\n")
        elif url.path == "/peer":
            self.reply(200, str(self.client_address[1]).encode())
        elif url.path == "/echo":
            echo = {
                "method": self.command,
                "body": body.decode("latin-1"),
                "headers": {k.lower(): v for k, v in self.headers.items()},
            }
            self.reply(200, json.dumps(echo).encode(), "application/json")
        elif url.path == "/auth":
            scheme = query.get("scheme", "basic")
            realm = query.get("realm", "test")
            algorithm = query.get("algorithm", "MD5")
            if self.authorized(scheme, realm, algorithm) and "to" in query:
                self.reply(302, headers=[("Location", query["to"])])
            elif self.authorized(scheme, realm, algorithm):
                self.reply(200, b"authenticated " + body)
            else:
                # send_header writes Latin-1.
                realm = realm.encode(query.get("charset", "utf-8")).decode("latin-1")
                challenge = 'Basic realm="%s"' % realm
                if scheme == "digest":
                    challenge = 'Digest realm="%s", nonce="abc123", qop="auth", algorithm=%s' % (realm, algorithm)
                self.reply(401, b"denied", headers=[("WWW-Authenticate", challenge)])
        elif url.path == "/redirect":
            status = int(query.get("status", "302"))
            self.reply(status, b"redirect body", headers=[("Location", query["to"])])
        elif url.path == "/loop":
            self.reply(302, headers=[("Location", "/loop")])
        elif url.path == "/slow":
            time.sleep(float(query.get("seconds", "5")))
            self.reply(200, b"slow")
        elif url.path == "/status":
            self.reply(int(query["code"]), b"status body")
        elif url.path == "/empty":
            self.send_response(204)
            self.end_headers()
        elif url.path == "/chunked":
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            for chunk in (b"one ", b"two ", b"three"):
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
                time.sleep(0.05)
            self.wfile.write(b"0\r\n\r\n")
        elif url.path == "/duplicate-headers":
            self.reply(200, b"dup", headers=[("X-Dup", "a"), ("X-Dup", "b")])
        else:
            self.reply(404, b"not found")

    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = do_PATCH = handle_any


def main():
    server = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler)
    if len(sys.argv) >= 4:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(sys.argv[2], sys.argv[3])
        if len(sys.argv) == 5:
            version = {"1.2": ssl.TLSVersion.TLSv1_2, "1.3": ssl.TLSVersion.TLSv1_3}[sys.argv[4]]
            context.minimum_version = context.maximum_version = version
        server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
