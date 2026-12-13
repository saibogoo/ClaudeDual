import http.client
import http.server
import importlib.util
import json
import os
import pathlib
import tempfile
import threading
import unittest
from contextlib import ExitStack, closing
from unittest.mock import patch


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "claude_dual_proxy", ROOT / "Resources" / "proxy_server.py"
)
PROXY = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(PROXY)


class RecordingUpstream(http.server.BaseHTTPRequestHandler):
    request_path = None
    request_headers = None
    request_body = None

    def log_message(self, _format, *_args):
        pass

    def do_POST(self):
        content_length = int(self.headers.get("Content-Length", "0"))
        type(self).request_path = self.path
        type(self).request_headers = dict(self.headers)
        type(self).request_body = json.loads(self.rfile.read(content_length))
        body = b'{"id":"response-test","object":"response","status":"completed"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class ProxyServerTests(unittest.TestCase):
    def setUp(self):
        self.upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RecordingUpstream)
        self.upstream_thread = threading.Thread(target=self.upstream.serve_forever, args=(0.02,), daemon=True)
        self.upstream_thread.start()

        upstream_port = self.upstream.server_address[1]
        PROXY.ProxyHandler.config = {
            "target_url": f"http://127.0.0.1:{upstream_port}/v1",
            "api_key": "upstream-secret",
            "auth_scheme": "bearer",
            "model_name": "mapped-codex-model",
            "model_names": ["claude-mapped-a", "claude-mapped-b"],
            "model_mappings": {
                "claude-mapped-a": "upstream-model-a",
                "claude-mapped-b": "upstream-model-b",
            },
            "one_million_models": ["claude-mapped-a"],
        }
        self.proxy = PROXY.ProxyServer(("127.0.0.1", 0), PROXY.ProxyHandler)
        self.proxy_thread = threading.Thread(target=self.proxy.serve_forever, args=(0.02,), daemon=True)
        self.proxy_thread.start()

    def tearDown(self):
        self.proxy.shutdown()
        self.proxy.server_close()
        self.upstream.shutdown()
        self.upstream.server_close()

    def test_five_open_streams_do_not_block_models_or_another_chat(self):
        release = threading.Event()

        def stream(handler):
            handler.rfile.read(int(handler.headers["Content-Length"]))
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.end_headers()
            handler.wfile.write(b"data: start\n\n")
            if release.wait(10):
                handler.wfile.write(b"data: end\n\n")

        with patch.object(RecordingUpstream, "do_POST", stream), ExitStack() as stack:
            def connect():
                conn = http.client.HTTPConnection(*self.proxy.server_address, timeout=2)
                return stack.enter_context(closing(conn))

            def start_chat():
                conn = connect()
                conn.request("POST", "/v1/messages", '{"model":"claude-mapped-a","stream":true}')
                response = stack.enter_context(closing(conn.getresponse()))
                self.assertEqual(response.status, 200)
                self.assertEqual(response.readline(), b"data: start\n")
                return response

            try:
                chats = [start_chat() for _ in range(5)]
                probe = connect()
                probe.request("GET", "/v1/models")
                with probe.getresponse() as response:
                    self.assertEqual(response.status, 200)
                    self.assertTrue(json.load(response)["data"])
                chats.append(start_chat())
            finally:
                release.set()
            for chat in chats:
                self.assertEqual(chat.read(), b"\ndata: end\n\n")

    def test_interrupted_stream_does_not_append_a_second_http_response(self):
        def interrupted(handler):
            handler.rfile.read(int(handler.headers["Content-Length"]))
            handler.send_response(200)
            handler.send_header("Content-Type", "text/event-stream")
            handler.send_header("Transfer-Encoding", "chunked")
            handler.end_headers()
            # Close before the terminating zero-length chunk.
            handler.wfile.write(b"d\r\ndata: start\n\n\r\n")

        with patch.object(RecordingUpstream, "do_POST", interrupted):
            with closing(http.client.HTTPConnection(*self.proxy.server_address, timeout=2)) as conn:
                conn.request("POST", "/v1/messages", "{}")
                with conn.getresponse() as response:
                    self.assertEqual(response.status, 200)
                    self.assertEqual(response.read(), b"data: start\n\n")

    def test_forwards_responses_api_with_model_mapping_and_upstream_auth(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.proxy.server_address[1])
        connection.request(
            "POST",
            "/v1/responses",
            body=json.dumps({"model": "claude-mapped-a", "input": "hello"}),
            headers={"Authorization": "Bearer local-token", "Content-Type": "application/json"},
        )
        response = connection.getresponse()
        payload = json.loads(response.read())
        connection.close()

        self.assertEqual(response.status, 200)
        self.assertEqual(payload["status"], "completed")
        self.assertEqual(RecordingUpstream.request_path, "/v1/responses")
        self.assertEqual(RecordingUpstream.request_body["model"], "upstream-model-a")
        self.assertEqual(
            RecordingUpstream.request_headers["Authorization"], "Bearer upstream-secret"
        )

    def test_catalog_defaults_and_temporary_script_override(self):
        config = PROXY.ProxyHandler.config
        config["model_names"] = []
        catalog = json.loads((ROOT / "Resources" / "claude_aliases.json").read_text())
        for expected in ([row["current"] for row in catalog], ["passed-by-app"]):
            if expected == ["passed-by-app"]:
                config["default_model_names"] = expected
            connection = http.client.HTTPConnection("127.0.0.1", self.proxy.server_address[1])
            connection.request("GET", "/v1/models")
            payload = json.loads(connection.getresponse().read())
            connection.close()
            self.assertEqual([row["id"] for row in payload["data"]], expected)

    def test_models_endpoint_returns_configured_mapping_names(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.proxy.server_address[1])
        connection.request("GET", "/v1/models")
        response = connection.getresponse()
        payload = json.loads(response.read())
        connection.close()

        self.assertEqual(response.status, 200)
        self.assertEqual([model["id"] for model in payload["data"]], ["claude-mapped-a", "claude-mapped-b"])
        self.assertEqual(payload["first_id"], "claude-mapped-a")
        self.assertEqual(payload["last_id"], "claude-mapped-b")
        self.assertEqual(payload["data"][0]["context_window"], 1000000)
        self.assertEqual(payload["data"][1]["context_window"], 200000)

    def test_ultra_effort_is_adapted_only_for_qwen_responses(self):
        cases = [
            ("qweneval.aliyuncs.com", "/v1/responses", "ultra", "xhigh"),
            ("qweneval.aliyuncs.com", "/v1/responses", "high", "high"),
            ("qweneval.aliyuncs.com", "/v1/messages", "ultra", "ultra"),
            ("other.example", "/v1/responses", "ultra", "ultra"),
        ]
        for host, path, effort, expected in cases:
            with self.subTest(host=host, path=path, effort=effort):
                PROXY.ProxyHandler.config["target_url"] = f"https://{host}/v1"
                upstream = http.client.HTTPConnection("127.0.0.1", self.upstream.server_address[1])
                connection = http.client.HTTPConnection("127.0.0.1", self.proxy.server_address[1])
                try:
                    with patch.object(http.client, "HTTPSConnection", return_value=upstream) as connect:
                        connection.request("POST", path, body=json.dumps({
                            "model": "claude-mapped-a",
                            "reasoning": {"effort": effort, "summary": "auto"},
                        }))
                        response = connection.getresponse()
                        response.read()
                    self.assertEqual(response.status, 200)
                    connect.assert_called_once_with(host, timeout=120)
                    self.assertEqual(RecordingUpstream.request_body["model"], "upstream-model-a")
                    self.assertEqual(RecordingUpstream.request_body["reasoning"], {
                        "effort": expected, "summary": "auto",
                    })
                finally:
                    connection.close()

    def test_sensenova_thinking_on_messages(self):
        host = "token.sensenova.cn"
        path = "/v1/messages?beta=true"
        cases = [
            (host, path, {"type": "adaptive"}, {"type": "enabled"}),
            (host, path, {"type": "between_tools"}, {"type": "enabled"}),
            (host, path, {"type": "disabled"}, {"type": "disabled"}),
            (host, path, {"type": "enabled", "budget_tokens": 2048},
                         {"type": "enabled", "budget_tokens": 2048}),
            (host, path, None, None),
            (host, "/v1/responses", {"type": "adaptive"}, {"type": "adaptive"}),
            ("other.example", path, {"type": "adaptive"}, {"type": "adaptive"}),
        ]
        for target, route, thinking, expected in cases:
            with self.subTest(target=target, route=route, thinking=thinking):
                PROXY.ProxyHandler.config["target_url"] = f"https://{target}"
                body = {"model": "claude-mapped-a", "max_tokens": 4096}
                if thinking is not None:
                    body["thinking"] = thinking
                local = http.client.HTTPConnection(*self.proxy.server_address)
                upstream = http.client.HTTPConnection(*self.upstream.server_address)
                try:
                    with patch.object(http.client, "HTTPSConnection", return_value=upstream):
                        local.request("POST", route, json.dumps(body))
                        response = local.getresponse()
                        response.read()
                    self.assertEqual(response.status, 200)
                    body["model"] = "upstream-model-a"
                    if expected is not None:
                        body["thinking"] = expected
                    self.assertEqual(RecordingUpstream.request_body, body)
                finally:
                    local.close()

    def test_defaults_to_mapping_explicit_effort_for_sensenova_models(self):
        model = "sensenova-6.9-flash"
        messages = "/v1/messages"
        formatted = {"format": {"type": "json_schema", "schema": {"type": "object"}}}
        cases = [
            (model, messages, {"output_config": {"effort": level}}, {"reasoning_effort": level})
            for level in ("none", "minimal", "low", "medium", "high", "xhigh", "max")
        ] + [
            (model, messages, {}, {}),
            (model, messages, {"output_config": formatted}, {"output_config": formatted}),
            (model, messages, {"output_config": {**formatted, "effort": "low"}},
             {"output_config": formatted, "reasoning_effort": "low"}),
            (model, messages, {"output_config": {"effort": "low"}, "reasoning_effort": "max"},
             {"reasoning_effort": "max"}),
            (model, messages, {"output_config": {"effort": "unknown"}},
             {"output_config": {"effort": "unknown"}}),
            ("sensenova/" + model, messages, {"output_config": {"effort": "high"}},
             {"reasoning_effort": "high"}),
            ("glm-5.3", messages, {"output_config": {"effort": "low"}},
             {"output_config": {"effort": "low"}}),
            (model, "/v1/responses", {"output_config": {"effort": "low"}},
             {"output_config": {"effort": "low"}}),
        ]
        for target_model, route, fields, expected in cases:
            with self.subTest(model=target_model, route=route, fields=fields):
                PROXY.ProxyHandler.config["model_mappings"]["claude-mapped-a"] = target_model
                with closing(http.client.HTTPConnection(*self.proxy.server_address)) as local:
                    local.request("POST", route, json.dumps({"model": "claude-mapped-a", **fields}))
                    response = local.getresponse()
                    response.read()
                    self.assertEqual(response.status, 200)
                self.assertEqual(RecordingUpstream.request_body, {"model": target_model, **expected})

    def test_reasoning_effort_compatibility_can_be_overridden_per_route(self):
        alias = "claude-mapped-a"
        config = PROXY.ProxyHandler.config
        config["model_mappings"].update({
            alias: "other-model",
            "claude-mapped-b": "sensenova-6.9-flash",
        })
        config["reasoning_effort_overrides"] = {alias: True, "claude-mapped-b": False}
        config["fallback_reasoning_effort"] = True
        original = {"output_config": {"effort": "low"}}
        mapped = {"reasoning_effort": "low"}
        cases = [
            (alias, original, mapped),
            (alias, {}, {}),
            ("claude-mapped-b", original, original),
            ("unlisted-model", original, mapped),
        ]
        for requested, fields, expected in cases:
            with self.subTest(model=requested, fields=fields):
                with closing(http.client.HTTPConnection(*self.proxy.server_address)) as local:
                    local.request("POST", "/v1/messages", json.dumps({"model": requested, **fields}))
                    response = local.getresponse()
                    response.read()
                    self.assertEqual(response.status, 200)
                target = config["model_mappings"].get(requested, config["model_name"])
                self.assertEqual(RecordingUpstream.request_body, {"model": target, **expected})

    def test_unknown_model_uses_fallback_mapping(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.proxy.server_address[1])
        connection.request(
            "POST",
            "/v1/responses",
            body=json.dumps({"model": "unlisted-model", "input": "hello"}),
            headers={"Content-Type": "application/json"},
        )
        response = connection.getresponse()
        response.read()
        connection.close()

        self.assertEqual(response.status, 200)
        self.assertEqual(RecordingUpstream.request_body["model"], "mapped-codex-model")

    def test_qwen_history_omits_encrypted_assistant_blocks(self):
        encrypted = {"type": "encrypted_content", "encrypted_content": "opaque"}
        visible = {"type": "input_text", "text": "Previous result"}
        assistant = {"type": "message", "role": "assistant", "content": [encrypted]}
        agent_message = {"type": "agent_message", "content": [visible, encrypted]}
        reasoning = {"type": "reasoning", "summary": [], "encrypted_content": "opaque"}
        call = {"type": "function_call_output", "call_id": "call_1", "output": "ok"}
        history = [assistant, agent_message, reasoning, call]
        cases = [
            ("qweneval.aliyuncs.com", "/v1/responses", [{**agent_message, "content": [visible]}, reasoning, call]),
            ("qweneval.aliyuncs.com", "/v1/messages", history),
            ("qweneval.aliyuncs.com", "/v1/responses/compact", history),
            ("other.example", "/v1/responses", history),
        ]
        for host, path, expected in cases:
            with self.subTest(host=host, path=path):
                PROXY.ProxyHandler.config["target_url"] = f"https://{host}/v1"
                upstream = http.client.HTTPConnection("127.0.0.1", self.upstream.server_address[1])
                connection = http.client.HTTPConnection("127.0.0.1", self.proxy.server_address[1])
                try:
                    with patch.object(http.client, "HTTPSConnection", return_value=upstream):
                        connection.request("POST", path, body=json.dumps({
                            "model": "claude-mapped-a", "input": history,
                        }))
                        response = connection.getresponse()
                        response.read()
                    self.assertEqual(response.status, 200)
                    self.assertEqual(RecordingUpstream.request_body["input"], expected)
                finally:
                    connection.close()

    def test_qwen_stream_start_preserves_completion_and_surfaces_gateway_error(self):
        error = {"code": "InvalidParameter", "message": "Invalid input", "request_id": "test-id"}
        error_frame = b"id:1\nevent:error\n:HTTP_STATUS/400\ndata:" + json.dumps(error).encode() + b"\n\n"
        normal_stream = (
            b'event: response.created\ndata: {"type":"response.created"}\n\n'
            b'event: response.completed\ndata: {"type":"response.completed"}\n\n'
        )
        cases = [
            ("qweneval.aliyuncs.com", "/v1/responses", error_frame, 400, {"error": error}),
            ("qweneval.aliyuncs.com", "/v1/responses", normal_stream, 200, normal_stream),
            ("qweneval.aliyuncs.com", "/v1/messages", error_frame, 200, error_frame),
            ("other.example", "/v1/responses", error_frame, 200, error_frame),
        ]
        for host, path, stream, status, expected in cases:
            with self.subTest(host=host, path=path, status=status):
                PROXY.ProxyHandler.config["target_url"] = f"https://{host}/v1"

                def serve_stream(handler):
                    handler.rfile.read(int(handler.headers["Content-Length"]))
                    handler.send_response(200)
                    handler.send_header("Content-Type", "text/event-stream")
                    handler.end_headers()
                    handler.wfile.write(stream)

                upstream = http.client.HTTPConnection("127.0.0.1", self.upstream.server_address[1])
                connection = http.client.HTTPConnection("127.0.0.1", self.proxy.server_address[1])
                try:
                    with patch.object(RecordingUpstream, "do_POST", serve_stream), patch.object(
                        http.client, "HTTPSConnection", return_value=upstream
                    ):
                        connection.request("POST", path, body=b'{"model":"claude-mapped-a"}')
                        response = connection.getresponse()
                        body = response.read()
                    self.assertEqual(response.status, status)
                    self.assertEqual(json.loads(body) if status == 400 else body, expected)
                finally:
                    connection.close()


class ProxyConfigurationTests(unittest.TestCase):
    def test_load_config_reads_key_from_inherited_environment(self):
        with tempfile.NamedTemporaryFile(mode="w", suffix=".json") as config_file:
            json.dump({"api_key_env": "CLAUDE_DUAL_TEST_KEY"}, config_file)
            config_file.flush()
            old_value = os.environ.get("CLAUDE_DUAL_TEST_KEY")
            os.environ["CLAUDE_DUAL_TEST_KEY"] = "environment-secret"
            try:
                config = PROXY.load_config(config_file.name)
            finally:
                if old_value is None:
                    os.environ.pop("CLAUDE_DUAL_TEST_KEY", None)
                else:
                    os.environ["CLAUDE_DUAL_TEST_KEY"] = old_value

        self.assertEqual(config["api_key"], "environment-secret")


if __name__ == "__main__":
    unittest.main()
