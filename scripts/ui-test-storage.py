#!/usr/bin/env python3
"""A pretend S3 bucket on 127.0.0.1 for the UI tests (scripts/ui-tests.sh).

It answers only the one-page listing that Save & Test sends, and never stores
anything. It checks the access key ID and nothing else (not the signature), so
it proves what the app shows for a refused key and an accepted one, not that
the app signs requests correctly. The unit suite checks signing.

    ui-test-storage.py CERT KEY HTTPS_PORT HTTP_PORT

HTTPS_PORT serves TLS with CERT, which the test simulator trusts.
HTTP_PORT serves the same answers without TLS, to show that the app refuses
a server that doesn't use HTTPS even when that server would accept it.
"""
import http.server
import ssl
import sys
import threading

GOOD_KEY = "UITESTGOODKEY"

LISTING = (b'<?xml version="1.0" encoding="UTF-8"?>'
           b'<ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
           b'<Name>ui-test-bucket</Name><KeyCount>0</KeyCount><MaxKeys>1000</MaxKeys>'
           b'<IsTruncated>false</IsTruncated></ListBucketResult>')
REFUSED = (b'<?xml version="1.0" encoding="UTF-8"?><Error><Code>InvalidAccessKeyId</Code>'
           b'<Message>The AWS Access Key Id you provided does not exist in our records.</Message>'
           b'</Error>')


class Handler(http.server.BaseHTTPRequestHandler):
    def answer(self, status, body):
        self.send_response(status)
        self.send_header("Content-Type", "application/xml")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        if f"Credential={GOOD_KEY}/" in auth:
            self.answer(200, LISTING)
        else:
            self.answer(403, REFUSED)

    def do_PUT(self):
        self.answer(403, REFUSED)

    do_POST = do_DELETE = do_HEAD = do_PUT

    def log_message(self, fmt, *args):
        sys.stderr.write("ui-test-storage: %s %s\n" % (self.address_string(), fmt % args))


def serve(port, context=None):
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    if context:
        server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()


def main():
    cert, key, https_port, http_port = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    serve(https_port, context)
    serve(http_port)
    print("ready", flush=True)
    threading.Event().wait()


if __name__ == "__main__":
    main()
