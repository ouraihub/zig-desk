"""Drive the real Windows app offscreen against a synthetic provider, never user data."""
import contextlib
import ctypes
from ctypes import wintypes
import http.server
import json
import os
import pathlib
import sqlite3
import subprocess
import sys
import tempfile
import threading


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        request = (self.path, self.headers.get('Authorization'), self.headers.get('x-api-key'),
                   self.headers.get('anthropic-version'))
        self.server.requests.append(request)
        response = self.server.responses.get(request)
        if response is None:
            self.send_error(500)
            return
        code, body = response
        self.send_response(code)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


class Blob(ctypes.Structure):
    _fields_ = [('size', wintypes.DWORD), ('data', ctypes.c_void_p)]


def seal_fixture(key):
    raw = ctypes.create_string_buffer(key.encode())
    source = Blob(len(key), ctypes.addressof(raw))
    target = Blob()
    if not ctypes.windll.crypt32.CryptProtectData(
            ctypes.byref(source), None, None, None, None, 1, ctypes.byref(target)):
        raise ctypes.WinError()
    try:
        return ctypes.string_at(target.data, target.size)
    finally:
        ctypes.windll.kernel32.LocalFree(ctypes.c_void_p(target.data))


def exercise(exe, parent, server, name, protocol, keys, responses, terminal,
             expected_requests=None, suffix='', base_path='/fixture'):
    data = parent / name
    env = dict(os.environ, ZIG_DESK_DATA_DIR=str(data))
    server.responses = responses
    server.requests = []

    def run(script, image):
        proc = subprocess.run([exe, '--nanoui-snapshot=' + str(parent / image),
                               '--nanoui-script=' + script], env=env, capture_output=True,
                              timeout=15)
        if proc.returncode:
            raise RuntimeError(f"exit={proc.returncode} stdout={proc.stdout!r} stderr={proc.stderr!r}")

    run('', 'seed.png')
    with contextlib.closing(sqlite3.connect(data / 'providers.db')) as db, db:
        db.execute('UPDATE endpoints SET base_url=?,protocol=? WHERE id=?',
                   (f'http://localhost:{server.server_port}{base_path}', protocol, 'preset-qiniu-main'))
        db.execute("INSERT INTO models VALUES ('preset-qiniu-main','manual-fixture',0,1,'{}')")
        db.executemany("INSERT INTO endpoint_keys VALUES (?,?,?,NULL,'********',1,?)", [
            ('fixture-' + str(index), 'preset-qiniu-main', index, seal_fixture(key))
            for index, key in enumerate(keys)
        ])
    run('at:32,772;at:1155,159;live:1.5' + suffix + ';live:0.45', name + '.png')
    if expected_requests is None:
        expected_requests = list(responses)
    assert server.requests == expected_requests, (name, server.requests)
    raw = (data / 'logs' / 'app.log').read_bytes()
    assert b'/fixture' not in raw and all(k.encode() not in raw for k in keys), name
    events = [event for line in raw.splitlines() if (event := json.loads(line))['event'] == 'settings.models.check']
    assert len(events) == 2 and events[0]['status'] == 'started', (name, events)
    assert events[0]['trace_id'] == events[1]['trace_id'], name
    assert (events[1]['status'], events[1]['code']) == terminal, (name, events)
    with contextlib.closing(sqlite3.connect(data / 'providers.db')) as db:
        assert db.execute('SELECT model_id,manual FROM models').fetchall() == [('manual-fixture', 1)]
        assert db.execute('SELECT count(*) FROM endpoint_keys').fetchone() == (len(keys),)
    print(name + ': request, trace and unchanged directory verified')


def main(exe):
    page = b'{"data":[{"id":"one"},{"id":"one"}]}'
    with tempfile.TemporaryDirectory() as tmp, http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            parent = pathlib.Path(tmp)
            first = ('/fixture/models', 'Bearer synth-first-key', None, None)
            second = ('/fixture/models', 'Bearer synth-second-key', None, None)
            for code in (401, 403, 429):
                exercise(exe, parent, server, 'rotate-' + str(code), 'openai_chat',
                         ['synth-first-key', 'synth-second-key'], {first: (code, b''), second: (200, page)},
                         ('completed', None))
            exercise(exe, parent, server, 'no-rotation', 'openai_responses',
                     ['synth-first-key', 'synth-second-key'], {first: (500, b'')}, ('failed', 'http_status'))
            root = ('/v1/models', 'Bearer synth-first-key', None, None)
            exercise(exe, parent, server, 'root-responses', 'openai_responses',
                     ['synth-first-key'], {root: (200, page)}, ('completed', None), base_path='')
            anth = ('/fixture/v1/models', None, 'synth-anth-key', '2023-06-01')
            after = ('/fixture/v1/models?after_id=one%26two', *anth[1:])
            p = b'{"data":[{"id":"one"}],"has_more":true,"last_id":"one&two"}'
            exercise(exe, parent, server, 'pagination', 'anthropic_messages', ['synth-anth-key'],
                     {anth: (200, p), after: (200, b'{"data":[{"id":"two"}],"has_more":false}')},
                     ('completed', None))
            exercise(exe, parent, server, 'repeated-cursor', 'anthropic_messages', ['synth-anth-key'],
                     {anth: (200, p), after: (200, p)}, ('failed', 'response_invalid'))
            anonymous = ('/fixture/models', None, None, None)
            exercise(exe, parent, server, 'bad-response', 'openai_chat', [],
                     {anonymous: (200, b'{"data":[{"id":" invalid "}]}')}, ('failed', 'response_invalid'))
        finally:
            server.shutdown()


if __name__ == '__main__':
    main(str(pathlib.Path(sys.argv[1]).resolve()))
