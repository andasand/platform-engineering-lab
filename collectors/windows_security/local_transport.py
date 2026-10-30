"""Loopback HTTP adapter; managed Phase 3B delivery wraps it with SSM ownership checks.

No remote/public URL, proxy or redirect is accepted. Use SsmSender for AWS delivery.
"""

import http.client
import json
import socket
import threading
import time
from urllib.error import HTTPError, URLError
from urllib.request import HTTPHandler, HTTPRedirectHandler, ProxyHandler, Request, build_opener

from .collector import BeforeDelivery, PermanentRejection, UncertainDelivery


class NoRedirects(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class DeadlineHTTPHandler(HTTPHandler):
    """Abort this request's owned socket even if headers/body keep trickling in."""

    def __init__(self, remaining):
        super().__init__()
        self.remaining = remaining
        self.connections = []

    def http_open(self, request):
        owner = self

        class Connection(http.client.HTTPConnection):
            timer = None
            watched_socket = None

            def connect(self):
                self.timeout = owner.remaining()
                super().connect()
                self.watched_socket = self.sock
                self.timer = threading.Timer(owner.remaining(), self.abort)
                self.timer.daemon = True
                self.timer.start()

            def abort(self):
                if self.watched_socket is not None:
                    try:
                        self.watched_socket.shutdown(socket.SHUT_RDWR)
                    except OSError:
                        pass

        def factory(host, **options):
            options['timeout'] = self.remaining()
            connection = Connection(host, **options)
            self.connections.append(connection)
            return connection

        return self.do_open(factory, request)

    def close(self):
        for connection in self.connections:
            if connection.timer is not None:
                connection.timer.cancel()
            connection.abort()
            connection.close()


class LocalHttpSender:
    def __init__(self, port, timeout=5):
        if type(port) is not int or not 1 <= port <= 65535 or timeout <= 0:
            raise ValueError('Invalid loopback port or timeout')
        self.base = f'http://127.0.0.1:{port}'
        self.timeout = timeout
        self.opener = build_opener(ProxyHandler({}), NoRedirects())

    def request(self, path, payload=None):
        body = None if payload is None else json.dumps(payload).encode()
        req = Request(self.base + path, data=body, headers={'Content-Type': 'application/json'})
        deadline_handler = None
        try:
            # Phase 3E supplies a shrinking deadline after tunnel ownership checks.
            provider = getattr(self, 'timeout_provider', None)
            timeout = min(self.timeout, provider()) if provider is not None else self.timeout
            opener = self.opener
            if provider is not None:
                end = time.monotonic() + timeout

                def remaining():
                    value = min(end - time.monotonic(), provider())
                    if value <= 0:
                        raise TimeoutError()
                    return value

                deadline_handler = DeadlineHTTPHandler(remaining)
                opener = build_opener(ProxyHandler({}), NoRedirects(), deadline_handler)
            with opener.open(req, timeout=timeout) as response:
                return json.loads(response.read(65536))
        except HTTPError as exc:
            # No request or response bodies are included in diagnostic exceptions.
            exc.close()
            if 400 <= exc.code < 500 and exc.code not in (408, 429):
                raise PermanentRejection(f'HTTP {exc.code}') from None
            if 300 <= exc.code < 400:
                raise PermanentRejection('Redirect refused') from None
            raise UncertainDelivery(f'HTTP {exc.code}') from None
        except URLError as exc:
            if isinstance(exc.reason, ConnectionRefusedError):
                raise BeforeDelivery() from None
            raise UncertainDelivery() from None
        except (ValueError, TimeoutError, ConnectionError, OSError, http.client.HTTPException):
            raise UncertainDelivery() from None
        finally:
            if deadline_handler is not None:
                deadline_handler.close()

    def idempotency_ready(self):
        response = self.request('/ready')
        return response.get('status') == 'ready' and response.get('capabilities', {}).get('source_event_id') == 'v1'

    def __call__(self, payload):
        return self.request('/events', payload)
