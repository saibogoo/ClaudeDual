#!/usr/bin/env python3
"""
Claude Dual Proxy Server

A lightweight HTTP proxy that forwards requests to upstream API providers,
handling model name mapping and authentication scheme conversion.

Usage:
    python3 proxy_server.py <config_file>

Config file format (JSON):
    {
        "port": 18790,
        "target_url": "https://api.example.com/v1",
        "api_key": "sk-...",
        "auth_scheme": "bearer",
        "model_name": "upstream-model-name",
        "model_names": ["sonnet-alias", "opus-alias"],
        "model_mappings": {
            "sonnet-alias": "provider-sonnet-model",
            "opus-alias": "provider-opus-model"
        },
        "one_million_models": ["sonnet-alias"]
    }
"""

import sys
import json
import http.client
import urllib.parse
import http.server
import os
from typing import Optional


def load_config(config_path: str) -> dict:
    """Load configuration from JSON file."""
    with open(config_path, 'r') as f:
        config = json.load(f)
    api_key_env = config.get('api_key_env')
    if api_key_env:
        config['api_key'] = os.environ.get(api_key_env, '')
    return config


def adapt_qwen_responses_request(data: dict) -> None:
    """Apply the gateway's reasoning and history compatibility rules."""
    reasoning = data.get('reasoning')
    if isinstance(reasoning, dict) and reasoning.get('effort') == 'ultra':
        reasoning['effort'] = 'xhigh'

    history = data.get('input')
    if not isinstance(history, list):
        return
    compatible_history = []
    for item in history:
        # Codex can store assistant history as an agent_message or a role-based message.
        if isinstance(item, dict) and (item.get('type') == 'agent_message' or item.get('role') == 'assistant'):
            content = item.get('content')
            if isinstance(content, list):
                compatible_content = [
                    block for block in content
                    if not isinstance(block, dict) or block.get('type') != 'encrypted_content'
                ]
                if len(compatible_content) != len(content):
                    if not compatible_content:
                        continue
                    item = {**item, 'content': compatible_content}
        compatible_history.append(item)
    data['input'] = compatible_history


def adapt_messages_reasoning_effort(data: dict) -> None:
    """Translate an explicit Claude effort for gateways that use reasoning_effort."""
    output_config = data.get('output_config')
    if not isinstance(output_config, dict):
        return
    effort = output_config.get('effort')
    if effort not in ('none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max'):
        return

    data.setdefault('reasoning_effort', effort)
    del output_config['effort']
    if not output_config:
        del data['output_config']


class ProxyHandler(http.server.BaseHTTPRequestHandler):
    """HTTP request handler that forwards requests to upstream API."""

    config: dict = {}
    timeout = 120  # Bound idle client reads and stalled writes per connection.

    def log_message(self, format: str, *args) -> None:
        """Suppress default logging."""
        pass

    def _send_json(self, status: int, data: dict) -> None:
        """Send a JSON response."""
        body = json.dumps(data).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _handle_models(self) -> None:
        """Return local model metadata for Claude Desktop gateway checks."""
        configured = self.config.get("model_names")
        models = [m for m in configured if isinstance(m, str) and m] if isinstance(configured, list) else []
        if not models:
            # The app runs a temporary script copy, so it passes the bundled defaults.
            models = self.config.get("default_model_names")
            if not models:
                try:
                    path = os.path.join(os.path.dirname(__file__), "claude_aliases.json")
                    with open(path, encoding="utf-8") as catalog:
                        models = [entry["current"] for entry in json.load(catalog)]
                except (OSError, ValueError, KeyError, TypeError):
                    models = []
            if not models:
                models = [self.config["model_name"]]
        one_million_models = self.config.get("one_million_models", [])
        self._send_json(200, {
            "object": "list",
            "data": [
                {
                    "type": "model",
                    "id": model,
                    "object": "model",
                    "display_name": model,
                    "owned_by": "claude-dual",
                    "created": 1767225600,
                    "created_at": "2026-01-01T00:00:00Z",
                    "context_window": 1000000 if model in one_million_models else 200000,
                }
                for model in models
            ],
            "has_more": False,
            "first_id": models[0],
            "last_id": models[-1],
        })

    def _is_models_request(self) -> bool:
        """Return whether the request targets the local models endpoint."""
        path = urllib.parse.urlparse(self.path).path.rstrip('/')
        return path == '/v1/models'

    def _read_qwen_stream_start(self, response: http.client.HTTPResponse) -> Optional[bytes]:
        """Convert a gateway error sent as the first SSE frame into an HTTP error."""
        prefix = bytearray()
        limit = 64 * 1024
        while len(prefix) < limit:
            line = response.readline(limit - len(prefix))
            prefix.extend(line)
            if not line or line in (b'\n', b'\r\n'):
                break

        lines = prefix.splitlines()
        if not any(line.startswith(b'event:') and line[6:].strip() == b'error' for line in lines):
            return bytes(prefix)
        status = 502
        for line in lines:
            if line.startswith(b':HTTP_STATUS/'):
                value = line[len(b':HTTP_STATUS/'):].strip()
                if len(value) == 3 and value.isdigit() and 400 <= int(value) < 600:
                    status = int(value)
        try:
            error = json.loads(b'\n'.join(line[5:].lstrip() for line in lines if line.startswith(b'data:')))
        except ValueError:
            return bytes(prefix)
        if isinstance(error, dict) and 'type' not in error and isinstance(error.get('message'), str):
            self._send_json(status, {'error': error})
            return None
        return bytes(prefix)

    def _forward(self, method: str) -> None:
        """Forward request to upstream API."""
        # Read request body
        content_length = int(self.headers.get('Content-Length', 0))
        body = self.rfile.read(content_length) if content_length else b''

        target = urllib.parse.urlparse(self.config['target_url'])
        request_path = urllib.parse.urlparse(self.path).path.rstrip('/')
        is_messages = method == 'POST' and request_path == '/v1/messages'
        is_qwen_responses = (method == 'POST'
                             and target.hostname == 'qweneval.aliyuncs.com'
                             and request_path == '/v1/responses')
        is_sensenova_messages = is_messages and target.hostname == 'token.sensenova.cn'

        # Map the model name and adapt parameters for the selected upstream.
        if body:
            try:
                data = json.loads(body)
                if isinstance(data, dict) and 'model' in data:
                    incoming_model = data['model']
                    model_mappings = self.config.get('model_mappings', {})
                    data['model'] = model_mappings.get(
                        incoming_model,
                        self.config['model_name'],
                    )
                    if is_qwen_responses:
                        adapt_qwen_responses_request(data)
                    if is_sensenova_messages:
                        thinking = data.get('thinking')
                        if isinstance(thinking, dict) and thinking.get('type') in ('adaptive', 'between_tools'):
                            thinking['type'] = 'enabled'
                    if is_messages:
                        upstream_model = data['model']
                        if incoming_model in model_mappings:
                            override = self.config.get('reasoning_effort_overrides', {}).get(incoming_model)
                        else:
                            override = self.config.get('fallback_reasoning_effort')
                        enabled = override if isinstance(override, bool) else (
                            isinstance(upstream_model, str)
                            and upstream_model.rsplit('/', 1)[-1].startswith('sensenova-')
                        )
                        if enabled:
                            adapt_messages_reasoning_effort(data)
                    body = json.dumps(data).encode()
            except Exception:
                pass

        host = target.netloc
        base_path = target.path.rstrip('/') or ''

        # Handle /v1 prefix
        if base_path.endswith('/v1') and self.path.startswith('/v1/'):
            path = base_path[:-3] + self.path
        else:
            path = base_path + self.path

        # Create connection
        is_https = target.scheme == 'https'
        if is_https:
            conn = http.client.HTTPSConnection(host, timeout=120)
        else:
            conn = http.client.HTTPConnection(host, timeout=120)

        # Build headers
        headers = {}
        for k, v in self.headers.items():
            kl = k.lower()
            if kl not in ('host', 'content-length', 'transfer-encoding',
                          'connection', 'authorization', 'x-api-key',
                          'anthropic-api-key'):
                headers[k] = v

        # Add authentication
        auth_scheme = self.config.get('auth_scheme', 'bearer')
        api_key = self.config.get('api_key', '')
        if api_key:
            if auth_scheme == 'x-api-key':
                headers['x-api-key'] = api_key
            elif auth_scheme == 'anthropic-api-key':
                headers['anthropic-api-key'] = api_key
            else:
                headers['Authorization'] = 'Bearer ' + api_key

        headers['Content-Length'] = str(len(body))
        headers['Host'] = host

        response_started = False
        try:
            # Forward request
            conn.request(method, path, body=body, headers=headers)
            resp = conn.getresponse()

            content_type = resp.getheader('Content-Type', '')
            is_event_stream = 'text/event-stream' in content_type.lower()
            prefix = b''
            if is_qwen_responses and resp.status == 200 and is_event_stream:
                prefix = self._read_qwen_stream_start(resp)
                if prefix is None:
                    return

            # Send response
            response_started = True
            self.send_response(resp.status)
            for k, v in resp.getheaders():
                kl = k.lower()
                if kl not in ('transfer-encoding', 'connection', 'content-length'):
                    self.send_header(k, v)
            self.end_headers()

            # Stream SSE line-by-line to avoid buffering token output.
            if is_event_stream:
                if prefix:
                    self.wfile.write(prefix)
                    self.wfile.flush()
                while True:
                    line = resp.readline()
                    if not line:
                        break
                    self.wfile.write(line)
                    self.wfile.flush()
            else:
                while True:
                    chunk = resp.read(4096)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()

        except Exception as e:
            # Once streaming starts, a second HTTP response would corrupt the SSE body.
            if not response_started:
                try:
                    self.send_error(502, str(e))
                except OSError:
                    pass  # The client already disconnected.
        finally:
            conn.close()

    def do_POST(self) -> None:
        if self._is_models_request():
            self._handle_models()
            return
        self._forward('POST')

    def do_GET(self) -> None:
        if self._is_models_request():
            self._handle_models()
            return
        self._forward('GET')

    def do_OPTIONS(self) -> None:
        if self._is_models_request():
            self._handle_models()
            return
        self._forward('OPTIONS')


class ProxyServer(http.server.ThreadingHTTPServer):
    # Long-lived SSE responses must not serialize other chats or gateway checks.
    request_queue_size = 64


def main():
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <config_file>", file=sys.stderr)
        sys.exit(1)

    config = load_config(sys.argv[1])
    ProxyHandler.config = config

    port = config['port']
    with ProxyServer(("127.0.0.1", port), ProxyHandler) as httpd:
        httpd.serve_forever()


if __name__ == '__main__':
    main()
