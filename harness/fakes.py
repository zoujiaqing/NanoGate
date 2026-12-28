#!/usr/bin/env python3
"""NetonAPI 故障注入假上游。MODE 环境变量选行为；单端口。
MODE: ok | slowok | err500 | err403 | err429 | bigstream | midabort | embok | azure | tools | rerank | bedrock | vertex | audio | mail | turnstile
"""
import json, os, time, threading, hashlib, hmac, base64, struct, zlib, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = os.environ.get("MODE", "ok")
PORT = int(os.environ.get("PORT", "9990"))

# 在途请求计数：断连后网关应立即拆掉上游连接，本计数随之归零。
# 若网关泄漏 producer 协程（仍在读上游），bigstream handler 不会退出，计数停在 >0——据此断言无残留。
_inflight = 0
_last_mail = None
_wan_polls = {}
# turnstile：用过的凭证（模拟一次性）与最后一次核验请求
_used_tokens = set()
_last_verify = None
_lock = threading.Lock()


def _enter():
    global _inflight
    with _lock:
        _inflight += 1


def _exit():
    global _inflight
    with _lock:
        _inflight -= 1


class Server(ThreadingHTTPServer):
    # 默认监听队列只有 5：网关刚启动时没有可复用的连接，S1 的 20 个并发会同时新建连接，
    # 队列满了 macOS 直接 RST，网关回 503 —— 那是假上游扛不住，不是网关的问题。真实上游的队列远大于此。
    request_queue_size = 128
    daemon_threads = True


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def check_kling(self):
        token = self.headers["Authorization"].removeprefix("Bearer ")
        head, body, sig = token.split(".")
        assert json.loads(base64.urlsafe_b64decode(head + "=="))["alg"] == "HS256"
        claims = json.loads(base64.urlsafe_b64decode(body + "=="))
        assert claims["iss"] == "fixture" and claims["nbf"] <= time.time() < claims["exp"]
        assert claims["exp"] - claims["nbf"] == 1805
        expected = hmac.digest(b"fixture-secret", (head + "." + body).encode(), "sha256")
        assert hmac.compare_digest(expected, base64.urlsafe_b64decode(sig + "=="))

    def check_jimeng(self):
        sha = hashlib.sha256(self._raw_body).hexdigest()
        assert self.headers["X-Content-Sha256"] == sha
        date = self.headers["X-Date"]
        fields = "content-type;host;x-content-sha256;x-date"
        lines = "".join(f"{k}:{self.headers[k]}\n" for k in fields.split(";"))
        canonical = "\n".join(["POST", "/", self.path.split("?")[1], lines, fields, sha])
        scope = date[:8] + "/cn-north-1/cv/request"
        sign = "\n".join(["HMAC-SHA256", date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
        key = b"fixture-secret"
        for part in scope.split("/"):
            key = hmac.digest(key, part.encode(), "sha256")
        sig = hmac.digest(key, sign.encode(), "sha256").hex()
        assert self.headers["Authorization"] == f"HMAC-SHA256 Credential=fixture/{scope}, SignedHeaders={fields}, Signature={sig}"

    def do_GET(self):
        if self.path in ("/v1/videos/image2video/native-image", "/v1/videos/text2video/native-text"):
            self.check_kling()
            self._json(200, {"data":{"task_id":self.path.split("/")[-1],"task_status":"succeed",
                                   "task_result":{"videos":[{"url":"https://example.test/k"}]}}}); return
        if self.path in ("/ent/v2/tasks/multi-upload/creations", "/ent/v2/tasks/start-end2video/creations", "/ent/v2/tasks/reference2video/creations"):
            self._json(200, {"state":"success","creations":[{"url":"https://example.test/multi"}]}); return
        if self.path.startswith("/api/v1/tasks/wanfixture-"):
            assert self.headers.get("Authorization") == "Bearer k"
            remote = self.path.split("/")[-1]
            state = {"wanfixture-fail": "FAILED", "wanfixture-cancel": "CANCELED"}.get(remote,"SUCCEEDED")
            if remote == "wanfixture-worker":
                with _lock:
                    attempt = _wan_polls.get(remote, 0) + 1
                    _wan_polls[remote] = attempt
                if attempt == 1:
                    state = "RUNNING"
                elif attempt == 2:
                    remote = "wrong-task"
            self._json(200,{"output":{"task_id":remote,"task_status":state,
                                      "results":[{"url":"https://example.test/wan.png"},{"code":"Filtered"}]}}); return
        if self.path == "/api/v1/tasks/ali":
            self._json(200,{"output":{"task_id":"ali","task_status":"SUCCEEDED","video_url":"https://example.test/a"}}); return
        if self.path == "/ent/v2/tasks/vidu/creations":
            self._json(200,{"state":"success","creations":[{"url":"https://example.test/v"}]}); return
        if self.path == "/v1/query/video_generation?task_id=hailuo":
            self._json(200,{"task_id":"hailuo","status":"Success","file_id":"file1"}); return
        if self.path == "/v1/files/retrieve?file_id=file1":
            self._json(200,{"file":{"download_url":"https://example.test/h"}}); return
        if self.path == "/v1beta/operations/gemini":
            self._json(200,{"name":"operations/gemini","done":True,"response":{"generateVideoResponse":{"generatedVideos":[{"video":{"uri":"https://example.test/g"}}]}}}); return
        if self.path == "/v1/videos/image2video/kling":
            self._json(200,{"data":{"task_id":"kling","task_status":"succeed","task_result":{"videos":[{"url":"https://example.test/k"}]}}}); return
        if self.path == "/v1/videos/missing":
            self._json(200,{"id":"missing","status":"completed"}); return
        if self.path in ("/v1/videos/text2video/spec-job", "/v1/videos/text2video/spec-bad", "/v1/videos/text2video/spec-empty"):
            job = self.path.split("/")[-1]
            clip = {"duration":"10" if job == "spec-bad" else "5.04"}
            if job != "spec-empty":
                clip["url"] = "https://example.test/k"
            self._json(200,{"data":{"task_id":job,"task_status":"succeed","task_result":{"videos":[clip]}}}); return
        if self.path.startswith("/v1/videos/"):
            if self.path.endswith("/content"):
                data = b"video-bytes"
                self.send_response(200); self.send_header("Content-Type","video/mp4")
                self.send_header("Content-Length",str(len(data))); self.end_headers()
                self.wfile.write(data); return
            rid = self.path.rsplit("/",1)[1]
            status = "failed" if rid == "bad" else "completed"
            self._json(200, {"id":rid, "status":status, "seconds":"4"}); return
        if self.path.startswith("/api/v3/contents/generations/tasks/vtoken"):
            rid = self.path.split("/")[-1]
            self._json(200,{"id":rid,"status":"failed" if rid=="vtoken-fail" else "succeeded",
                            "usage":{"completion_tokens":137,"total_tokens":137},
                            "content":{"video_url":"https://example.test/seed"}}); return
        if self.path == "/api/v3/contents/generations/tasks/ark1":
            self._json(200, {"id":"ark1","status":"succeeded","duration":4,"content":{"video_url":"https://example.test/clip"}}); return
        # GET /inflight → 当前在途请求数（供 harness 轮询断连后归零）
        if MODE == "newapi_pricing" and self.path == "/api/pricing":
            # 假 new-api 的价目接口：返回 PRICING_JSON 指向的文件内容，场景改文件即可模拟上游改价、下架、报错
            with open(os.environ["PRICING_JSON"]) as f:
                body = f.read().encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers(); self.wfile.write(body); return
        if self.path == "/last-mail":
            self._json(200, _last_mail or {}); return
        if self.path == "/last-verify":
            self._json(200, _last_verify or {}); return
        if self.path == "/litellm.json":
            # LiteLLM 价目表形状：每 token 美元价；sample_spec 是它文件里的说明条目，必须被跳过
            self._json(200, {
                "sample_spec": {"input_cost_per_token": 0, "output_cost_per_token": 0},
                "cal-a": {"input_cost_per_token": 3e-06, "output_cost_per_token": 1.5e-05, "cache_read_input_token_cost": 3e-07, "max_output_tokens": 8192, "mode": "chat"},
                "cal-b": {"input_cost_per_token": 1e-06, "output_cost_per_token": 2e-06, "mode": "chat"},
                "cal-new": {"input_cost_per_token": 5e-07, "output_cost_per_token": 1e-06, "mode": "chat"},
            }); return
        if self.path == "/basellm.json":
            # basellm/llm-metadata（new-api 官方倍率预设）形状：计费表达式；cal-odd 用了认不出的写法
            self._json(200, {"success": True, "message": "", "data": {
                "billing_mode": {"cal-a": "tiered_expr", "cal-b": "tiered_expr", "cal-new": "tiered_expr", "cal-odd": "tiered_expr"},
                "billing_expr": {
                    "cal-a": 'tier("standard", p * 3 + cr * 0.3 + c * 15)',
                    "cal-b": 'tier("standard", p * 1 + c * 2)',
                    "cal-new": 'tier("standard", p * 0.5 + c * 1)',
                    "cal-odd": 'tier("standard", max(p, 1) * 2)',
                }}}); return
        if self.path == "/models-dev.json":
            # models.dev 形状：同名模型 zz-reseller 报 9 美元、anthropic 报 3 美元 → 应取厂商自营的 3
            self._json(200, {
                "zz-reseller": {"models": {"cal-a": {"cost": {"input": 9, "output": 45}}}},
                "anthropic": {"models": {"cal-a": {"cost": {"input": 3, "output": 15, "cache_read": 0.3}}}},
            }); return
        if self.path == "/openrouter.json":
            # OpenRouter /api/v1/models 形状：id 带厂商前缀，价格是每 token 美元价的字符串
            self._json(200, {"data": [
                {"id": "acme/cal-a", "pricing": {"prompt": "0.000004", "completion": "0.00002", "input_cache_read": "0.0000004"}},
                {"id": "acme/cal-b", "pricing": {"prompt": "0.000001", "completion": "0.000002"}},
            ]}); return
        if self.path == "/prices.json":
            # 价源同步用的价目表（对象形状）
            self._json(200, {"sync-a": {"input": 1.5, "output": 6, "maxOutput": 4096}, "sync-b": {"inputPrice": "0.2", "outputPrice": "0.8"}})
            return
        if self.path == "/v1/models":
            # 上游模型清单（渠道「拉取模型」用）；顺带把鉴权头回显，harness 据此断言走的是渠道的 Key
            self._json(200, {"object": "list", "data": [{"id": "m-list-b"}, {"id": "m-list-a"}], "auth": self.headers.get("Authorization")})
            return
        if self.path == "/inflight":
            with _lock:
                n = _inflight
            self._json(200, {"inflight": n})
        else:
            self._json(404, {"error": "not found"})

    def _turnstile(self):
        """Turnstile siteverify：secret 必须是 ts-secret；凭证 ok:<action> 通过且只能用一次，其余失败。"""
        global _last_verify
        body = json.loads(self._raw_body or b"{}")
        _last_verify = body
        token = body.get("response", "")
        if body.get("secret") != "ts-secret":
            self._json(200, {"success": False, "error-codes": ["invalid-input-secret"]}); return
        with _lock:
            reused = token in _used_tokens
            _used_tokens.add(token)
        if reused:
            self._json(200, {"success": False, "error-codes": ["timeout-or-duplicate"]}); return
        if token.startswith("ok:"):
            self._json(200, {"success": True, "action": token[3:], "hostname": "localhost", "error-codes": []}); return
        self._json(200, {"success": False, "error-codes": ["invalid-input-response"]})

    def do_POST(self):
        _enter()
        try:
            self._raw_body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            if self.path == "/api/v1/services/aigc/video-generation/video-synthesis":
                assert self.headers["X-DashScope-Async"] == "enable"
                assert json.loads(self._raw_body)["parameters"]["size"] == "1280*720"
                self._json(200,{"output":{"task_id":"ali"}}); return
            if self.path in ("/ent/v2/start-end2video", "/ent/v2/reference2video"):
                images = json.loads(self._raw_body)["images"]
                if json.loads(self._raw_body).get("prompt") == "multi-upload":
                    assert self.path.endswith("/start-end2video")
                    assert images == ["data:image/png;base64,YWJj", "data:image/jpeg;base64,ZGVm"]
                    self._json(200, {"task_id":"multi-upload"}); return
                assert images == (["a","b"] if "start-end" in self.path else ["a","b","c"])
                self._json(200, {"task_id":self.path.split("/")[-1]}); return
            if self.path.startswith("/?Action=CVSync2Async"):
                self.check_jimeng()
                obj = json.loads(self._raw_body)
                assert obj["req_key"] == "m-img"
                if self.path == "/?Action=CVSync2AsyncSubmitTask&Version=2022-08-31":
                    assert obj["frames"] == 241 and obj["image_urls"] == ["a","b","c"]
                    self._json(200, {"code":10000,"data":{"task_id":"native-jm"}}); return
                assert self.path == "/?Action=CVSync2AsyncGetResult&Version=2022-08-31"
                assert obj["task_id"] == "native-jm"
                self._json(200, {"code":10000,"data":{"status":"done","video_url":"https://example.test/j"}}); return
            if self.path == "/v1/videos/text2video" and json.loads(self._raw_body).get("prompt") in ("spec","spec-bad","spec-empty"):
                obj=json.loads(self._raw_body)
                assert (obj["model_name"],obj["mode"],obj["duration"],obj["sound"]) == ("kling-v3","pro","5","on")
                self._json(200,{"code":0,"data":{"task_id":"spec-job" if obj["prompt"] == "spec" else obj["prompt"]}}); return
            if self.path in ("/v1/videos/text2video", "/v1/videos/image2video") and json.loads(self._raw_body).get("prompt") == "native":
                self.check_kling()
                obj = json.loads(self._raw_body)
                assert obj["model_name"] == "m-img" and obj["duration"] == "5"
                if "image2video" in self.path:
                    assert obj["image"] == "a" and obj["image_tail"] == "b"
                self._json(200, {"code":0,"data":{"task_id":"native-" + self.path.split("/")[-1].split("2")[0]}}); return
            if self.path == "/ent/v2/text2video":
                assert self.headers["Authorization"] == "Token k"
                self._json(200,{"task_id":"vidu"}); return
            if self.path == "/v1/video_generation":
                self._json(200,{"task_id":"hailuo"}); return
            if self.path == "/v1beta/models/m-img:predictLongRunning":
                assert self.headers["x-goog-api-key"] == "k"
                self._json(200,{"name":"operations/gemini"}); return
            if self.path == "/v1/videos/image2video":
                assert json.loads(self._raw_body)["image"] == "YWJj"
                self._json(200,{"data":{"task_id":"kling"}}); return
            if self.path.startswith("/jimeng/?Action=CVSync2AsyncSubmitTask"):
                assert json.loads(self._raw_body)["frames"] == 121
                self._json(200,{"data":{"task_id":"jimeng"}}); return
            if self.path.startswith("/jimeng/?Action=CVSync2AsyncGetResult"):
                assert json.loads(self._raw_body)["task_id"] == "jimeng"
                self._json(200,{"code":10000,"data":{"status":"done","video_url":"https://example.test/j"}}); return
            if self.path.startswith("/publishers/google/models/m-img:"):
                op = "projects/p/locations/us/publishers/google/models/m-img/operations/vertex"
                if self.path.endswith(":predictLongRunning"):
                    self._json(200,{"name":op}); return
                assert json.loads(self._raw_body)["operationName"] == op
                self._json(200,{"name":op,"done":True,"response":{"videos":[{"bytesBase64Encoded":"YWJj"}]}}); return
            if self.path == "/v1/images/edits":
                assert b'name="image"' in self._raw_body
                self._json(200, {"data":[{"b64_json":"YWJj"},{"url":"https://example.test/image"}]}); return
            if self.path == "/v1/videos":
                rid = "form" if "multipart" in self.headers.get("Content-Type","") else json.loads(self._raw_body)["prompt"]
                self._json(202, {"id":rid,"status":"queued"}); return
            if self.path == "/v1/videos/ok/remix":
                assert json.loads(self._raw_body) == {"prompt":"remix"}
                self._json(200, {"id":"child","status":"queued"}); return
            if self.path == "/v1/videos/stop/cancel":
                self._json(200, {"id":"stop","status":"cancelled"}); return
            if self.path == "/api/v3/contents/generations/tasks":
                prompt=json.loads(self._raw_body)["content"][0]["text"]
                if prompt in ("vtoken","vtoken-fail"):
                    self._json(200,{"id":prompt}); return
                assert prompt == "ark"
                self._json(200, {"id":"ark1"}); return
            if MODE == "mail":
                # 自定义 HTTP 邮件厂商：记下最后一封（含鉴权头），/last-mail 给 harness 读验证码
                global _last_mail
                _last_mail = {"auth": self.headers.get("Authorization"), "path": self.path, "body": json.loads(self._raw_body or b"{}")}
                self._json(200, {"id": "mail_1"}); return
            if MODE == "audio":
                self._audio(); return
            if MODE == "turnstile":
                self._turnstile(); return
            body = json.loads(self._raw_body or b"{}")
            stream = bool(body.get("stream"))
            if MODE == "err500":
                self._json(500, {"error": "upstream down"}); return
            if MODE == "err400":
                # 请求本身的问题（参数不对）：网关应原样（或按入站协议改写后）回给用户，不换渠道
                self._json(400, {"error": "bad parameter"}); return
            if MODE == "err404model":
                # new-api 类中转站：这把 Key 的分组里没有这个模型
                self._json(404, {"error": {"code": "model_not_found", "message": "No available channel for this model on the current token (request id: X1)", "type": "new_api_error"}}); return
            if MODE == "err403":
                self._json(403, {"error": "forbidden"}); return
            if MODE == "err429":
                self._json(429, {"error": "rate limited"}); return
            if MODE == "bigstream":
                self._bigstream(); return
            if MODE == "midabort":
                self._midabort(); return
            if MODE == "review":
                reply = {"id": "r1", "object": "chat.completion", "model": body["model"],
                         "choices": [{"index": 0, "message": {"role": "assistant", "content": "hi"}, "finish_reason": "stop"}]}
                if body["model"] == "m-cache":
                    reply["usage"] = {"prompt_tokens": 1000, "completion_tokens": 0, "prompt_tokens_details": {"cached_tokens": 1000}}
                if body["model"] == "m-zero":
                    reply["usage"] = {"prompt_tokens": 0, "completion_tokens": 0}
                self._json(200, reply); return
            if MODE == "slowok":
                # 慢响应：拖长首响应时间，制造「请求在途」窗口（供在途改价等场景）
                time.sleep(float(os.environ.get("SLOW_DELAY", "2")))
                self._json(200, {
                    "id": "r1", "object": "chat.completion", "model": body.get("model", "?"),
                    "choices": [{"index": 0, "message": {"role": "assistant", "content": "hi"}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 1000, "completion_tokens": 500, "total_tokens": 1500},
                }); return
            if MODE == "bedrock":
                self._bedrock(body); return
            if MODE == "vertex":
                self._vertex(body); return
            if MODE == "tools":
                if os.environ.get("FAKE_DUMP"):
                    with open(os.environ["FAKE_DUMP"], "a") as fh: fh.write(json.dumps({"headers": dict(self.headers), "body": body}) + "\n")
                # 工具调用 + reasoning_content：第一轮回 tool_calls；请求里已带 tool 结果则回文本
                has_result = any(m.get("role") == "tool" for m in body.get("messages", []))
                if not stream:
                    if has_result:
                        msg = {"role": "assistant", "content": "done: " + str([m.get("content") for m in body["messages"] if m.get("role") == "tool"]), "reasoning_content": "checked"}
                        fin = "stop"
                    else:
                        msg = {"role": "assistant", "content": None, "reasoning_content": "need tool",
                               "tool_calls": [{"id": "call_1", "type": "function", "function": {"name": "read_file", "arguments": "{\"path\":\"a.txt\"}"}}]}
                        fin = "tool_calls"
                    self._json(200, {"id": "r1", "object": "chat.completion", "model": body.get("model", "?"),
                                     "choices": [{"index": 0, "message": msg, "finish_reason": fin}],
                                     "usage": {"prompt_tokens": 100, "completion_tokens": 20, "total_tokens": 120, "prompt_tokens_details": {"cached_tokens": 40}}}); return
                self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
                def w(d):
                    self.wfile.write(f"data: {json.dumps(d)}\n\n".encode()); self.wfile.flush()
                if has_result:
                    w({"choices": [{"index": 0, "delta": {"role": "assistant", "reasoning_content": "checked"}, "finish_reason": None}]})
                    w({"choices": [{"index": 0, "delta": {"content": "done"}, "finish_reason": "stop"}]})
                    w({"choices": [], "usage": {"prompt_tokens": 120, "completion_tokens": 5}})
                    self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush(); return
                w({"choices": [{"index": 0, "delta": {"role": "assistant", "reasoning_content": "need "}, "finish_reason": None}]})
                w({"choices": [{"index": 0, "delta": {"reasoning_content": "tool"}, "finish_reason": None}]})
                w({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": "call_1", "type": "function", "function": {"name": "read_file", "arguments": "{\"path\":"}}]}, "finish_reason": None}]})
                w({"choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "function": {"arguments": "\"a.txt\"}"}}]}, "finish_reason": "tool_calls"}]})
                w({"choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": 20, "prompt_tokens_details": {"cached_tokens": 40}}})
                self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush(); return
            if MODE == "azure":
                # Azure OpenAI 形状校验：api-key 头 + /openai/deployments/<dep>/chat/completions?api-version=…
                # 不满足就 400 并把实际收到的东西回给 harness，断言失败时能直接看到差在哪。
                dep = os.environ.get("AZURE_DEPLOYMENT", "dep-1")
                want = f"/openai/deployments/{dep}/chat/completions?api-version=2024-06-01"
                if self.headers.get("api-key") != os.environ.get("AZURE_KEY", "sk-azure") or self.headers.get("Authorization") or self.path != want:
                    self._json(400, {"error": {"message": f"bad azure request path={self.path} api-key={self.headers.get('api-key')} auth={self.headers.get('Authorization')}"}}); return
                self._json(200, {
                    "id": "r1", "object": "chat.completion", "model": body.get("model", "?"),
                    "choices": [{"index": 0, "message": {"role": "assistant", "content": "hi"}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
                }); return
            if MODE == "embok":
                # embeddings 响应：usage 只有 prompt_tokens（没有 completion）——计费不得凭空补出输出 tokens
                self._json(200, {
                    "object": "list",
                    "data": [{"object": "embedding", "index": 0, "embedding": [0.01, -0.02, 0.03]}],
                    "model": body.get("model", "?"),
                    "usage": {"prompt_tokens": 7, "total_tokens": 7},
                }); return
            if self.path == "/v1/chat/completions" and body.get("model") == "cmp12":
                assert len(body["prompt_cache_key"]) == 64 and body["prompt_cache_retention"] == "24h" and "neton" not in body
                self._json(200, {"choices":[{"message":{"role":"assistant","content":"cached-ok"}}],
                    "usage":{"prompt_tokens":100,"prompt_tokens_details":{"cached_tokens":40},"completion_tokens":20}}); return
            if self.path == "/v1/responses/compact":
                assert "max_tokens" not in body and "max_output_tokens" not in body
                self._json(200, {"id":"cmp","output":[{"type":"compaction","encrypted_content":"opaque"}],
                    "usage":{"input_tokens":100,"input_tokens_details":{"cached_tokens":40},
                             "output_tokens":20,"output_tokens_details":{"reasoning_tokens":12}}}); return
            if self.path == "/v1/moderations":
                decision = {"flagged": True,"categories":{"hate":True},"category_scores":{"hate":0.8}}
                self._json(200, {"id":"mod","model":body["model"],"results":[] if body["input"]=="bad" else [decision]}); return
            if self.path == "/compatible-mode/v1/chat/completions":
                assert body.get("enable_thinking") is True and body.get("thinking_budget")==2048
                assert "neton" not in body and "reasoning_effort" not in body
                self._json(200, {"choices":[{"message":{"role":"assistant","content":"thinking-ok"}}],
                    "usage":{"prompt_tokens":10,"completion_tokens":5}}); return
            if self.path == "/api/chat":
                assert body["options"]["num_predict"] == 1000
                result = {"done":True,"message":{"role":"assistant","content":"ollama-ok"},"eval_count":5,"prompt_eval_count":10}
                if stream:
                    self.send_response(200); self.send_header("Content-Type","application/x-ndjson"); self.end_headers()
                    self.wfile.write((json.dumps(result)+"\n").encode()); self.wfile.flush(); self.close_connection=True
                else:
                    self._json(200,result)
                return
            if self.path in ("/api/v1/services/aigc/text2image/image-synthesis",
                              "/api/v1/services/aigc/image2image/image-synthesis",
                              "/api/v1/services/aigc/image-generation/generation"):
                assert self.headers.get("X-DashScope-Async") == "enable"
                assert self.headers.get("Authorization") == "Bearer k"
                src,params = body["input"],body["parameters"]
                if "/image2image/" in self.path:
                    assert src["function"] == "description_edit_with_mask"
                    assert src["base_image_url"] == "data:image/png;base64,YWJj"
                    assert src["mask_image_url"] == "data:image/png;base64,ZGVm"
                    assert params["strength"] == 0.5
                    prompt = "mask"
                elif "/image-generation/" in self.path:
                    assert params["enable_interleave"] is False and params["thinking_mode"] is False
                    assert src["messages"][0]["content"][0]["image"] == "data:image/png;base64,YWJj"
                    prompt = "modern"
                else:
                    assert body["model"] == "wan2.5-t2i-preview"
                    prompt = src["prompt"]
                    if prompt == "partial":
                        assert params["size"] == "1280*720" and params["n"] == 2 and src["negative_prompt"] == "noise"
                self._json(200,{"output":{"task_id":"wanfixture-"+prompt,"task_status":"PENDING"}}); return
            if self.path == "/api/v1/services/aigc/multimodal-generation/generation":
                parts = body["input"]["messages"][0]["content"]
                if parts[-1]["text"] == "edit":
                    assert parts[0]["image"] == "data:image/png;base64,YWJj"
                self._json(200, {"output":{"results":[{"url":"https://cdn.example/test.png"}]}}); return
            if self.path == "/v1/rerank":
                # Jina / Cohere 形状：results + usage.total_tokens（没有 prompt/completion 之分）
                docs = body.get("documents", [])
                self._json(200, {"model": body.get("model", "?"), "results": [{"index": i, "relevance_score": 0.9 - i * 0.1} for i in range(len(docs))],
                                 "usage": {"total_tokens": 77}}); return
            if self.path == "/v1/images/generations" and body.get("prompt") == "metered-image":
                assert "max_tokens" not in body
                self._json(200,{"data":[{"b64_json":"YWJj"}],"usage":{"input_tokens":10,"output_tokens":20}}); return
            if self.path == "/v1/images/generations":
                # DALL·E 形状：没有 usage，网关只能按次计价
                self._json(200, {"created": 1, "data": [{"url": "http://127.0.0.1/x.png", "revised_prompt": body.get("prompt", "")}]}); return
            if self.path == "/v1/responses":
                # Responses API：不认 stream_options（真上游会 400，这里也照样 400 好让网关的注入露馅）
                if "stream_options" in body:
                    self._json(400, {"error": {"message": "Unknown parameter: 'stream_options'"}}); return
                self._responses(body.get("model", "?"), stream); return
            # ok
            if stream:
                self._okstream(body.get("model", "?"))
            else:
                # 请求体里的 x_fake_prompt_tokens 覆盖输入 token 数（网关原样透传未知字段）：分档计价场景用它跨过门槛
                pt = int(body.get("x_fake_prompt_tokens", 1000))
                self._json(200, {
                    "id": "r1", "object": "chat.completion", "model": body.get("model", "?"),
                    "choices": [{"index": 0, "message": {"role": "assistant", "content": "hi"}, "finish_reason": "stop"}],
                    "usage": {"prompt_tokens": pt, "completion_tokens": 500, "total_tokens": pt + 500},
                })
        finally:
            _exit()

    def _json(self, code, obj):
        data = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _responses(self, model, stream):
        usage = {"input_tokens": 1000, "output_tokens": 500, "total_tokens": 1500}
        if not stream:
            self._json(200, {"id": "resp_1", "object": "response", "model": model, "status": "completed",
                             "output": [{"type": "message", "role": "assistant", "content": [{"type": "output_text", "text": "hi"}]}],
                             "usage": usage}); return
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        def ev(name, obj):
            self.wfile.write(f"event: {name}\ndata: {json.dumps(obj)}\n\n".encode()); self.wfile.flush()
        ev("response.created", {"type": "response.created", "response": {"id": "resp_1", "model": model, "status": "in_progress"}})
        for i in range(3):
            ev("response.output_text.delta", {"type": "response.output_text.delta", "delta": f"t{i} "}); time.sleep(0.1)
        ev("response.completed", {"type": "response.completed", "response": {"id": "resp_1", "model": model, "status": "completed", "usage": usage}})

    # ── 音频：speech 回二进制；transcriptions/translations 解析 multipart，回显 model 与文件大小 ──
    def _audio(self):
        raw = self._raw_body
        if self.path == "/v1/audio/speech":
            body = json.loads(raw or b"{}")
            data = b"ID3AUDIO" + bytes(range(256)) * 4 + body.get("input", "").encode()
            self.send_response(200); self.send_header("Content-Type", "audio/mpeg"); self.send_header("Content-Length", str(len(data))); self.end_headers()
            self.wfile.write(data); return
        if self.path in ("/v1/audio/transcriptions", "/v1/audio/translations"):
            import email, email.policy
            ct = self.headers.get("Content-Type", "")
            msg = email.message_from_bytes(b"Content-Type: " + ct.encode() + b"\r\nMIME-Version: 1.0\r\n\r\n" + raw, policy=email.policy.HTTP)
            fields, file_size, file_name = {}, 0, None
            for part in msg.iter_parts():
                name = part.get_param("name", header="content-disposition")
                fn = part.get_filename()
                payload = part.get_payload(decode=True) or b""
                if fn: file_size, file_name = len(payload), fn
                else: fields[name] = payload.decode()
            if not file_name: self._json(400, {"error": {"message": "file part missing"}}); return
            if fields.get("response_format") == "text":
                data = f"transcript of {file_name}".encode()
                self.send_response(200); self.send_header("Content-Type", "text/plain; charset=utf-8"); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data); return
            self._json(200, {"text": f"transcript of {file_name} ({file_size} bytes)", "model": fields.get("model"), "language": fields.get("language")}); return
        self._json(404, {"error": {"message": "unknown audio path " + self.path}})

    # ── Bedrock：校验 SigV4（用已知的 AK/SK 重算签名）+ 路径；非流式回 Anthropic JSON，流式回 event-stream 二进制帧 ──
    def _sigv4_expected(self, raw_body):
        ak, sk = "AKIAFAKE", "fakesecret"
        auth = self.headers.get("Authorization", "")
        if not auth.startswith("AWS4-HMAC-SHA256 "): return "missing sigv4: " + auth[:40]
        parts = dict(kv.strip().split("=", 1) for kv in auth[len("AWS4-HMAC-SHA256 "):].split(","))
        cred = parts["Credential"]; signed_headers = parts["SignedHeaders"]
        _, date, region, service, _ = cred.split("/")
        amz_date = self.headers.get("X-Amz-Date", "")
        canon_headers = "".join(f"{h}:{' '.join(self.headers.get(h, '').split())}\n" for h in signed_headers.split(";"))
        path = self.path.split("?")[0]
        canon_uri = "/".join(seg.replace("%", "%25").replace(":", "%3A") for seg in path.split("/"))
        payload_hash = hashlib.sha256(raw_body).hexdigest()
        canonical = "\n".join(["POST", canon_uri, "", canon_headers, signed_headers, payload_hash])
        scope = f"{date}/{region}/{service}/aws4_request"
        sts = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
        k = ("AWS4" + sk).encode()
        for v in (date, region, service, "aws4_request"): k = hmac.new(k, v.encode(), hashlib.sha256).digest()
        sig = hmac.new(k, sts.encode(), hashlib.sha256).hexdigest()
        if parts["Signature"] != sig: return f"bad signature (expected {sig[:12]}…, got {parts['Signature'][:12]}…; canonical={canonical!r})"
        if not cred.startswith(ak + "/"): return "bad access key"
        return None

    def _bedrock(self, body):
        raw = self._raw_body
        err = self._sigv4_expected(raw)
        if err: self._json(403, {"message": err}); return
        if body.get("anthropic_version") != "bedrock-2023-05-31" or "model" in body or "stream" in body:
            self._json(400, {"message": f"bad body keys: {sorted(body.keys())}"}); return
        dep = os.environ.get("BEDROCK_MODEL", "anthropic.claude-3-5-sonnet-20241022-v2:0")
        want_base = "/model/" + dep.replace(":", "%3A") + "/"
        if not self.path.startswith(want_base): self._json(404, {"message": f"bad path {self.path}, want {want_base}..."}); return
        if self.path.endswith("/invoke"):
            self._json(200, {"id": "msg_b", "type": "message", "role": "assistant", "model": "claude-3-5-sonnet", "content": [{"type": "text", "text": "from bedrock"}],
                             "stop_reason": "end_turn", "usage": {"input_tokens": 11, "output_tokens": 4}}); return
        # invoke-with-response-stream：AWS event-stream 帧
        self.send_response(200); self.send_header("Content-Type", "application/vnd.amazon.eventstream"); self.end_headers()
        def frame(headers, payload):
            hb = b""
            for k, v in headers.items():
                kb, vb = k.encode(), v.encode(); hb += bytes([len(kb)]) + kb + b"\x07" + struct.pack(">H", len(vb)) + vb
            total = 12 + len(hb) + len(payload) + 4
            prelude = struct.pack(">II", total, len(hb))
            msg = prelude + struct.pack(">I", zlib.crc32(prelude)) + hb + payload
            return msg + struct.pack(">I", zlib.crc32(msg))
        def chunk(ev):
            return frame({":message-type": "event", ":event-type": "chunk", ":content-type": "application/json"},
                         json.dumps({"bytes": base64.b64encode(json.dumps(ev).encode()).decode()}).encode())
        events = [
            {"type": "message_start", "message": {"id": "msg_b", "type": "message", "role": "assistant", "model": "claude-3-5-sonnet", "content": [], "usage": {"input_tokens": 11, "output_tokens": 0}}},
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "from "}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "bedrock"}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn", "stop_sequence": None}, "usage": {"output_tokens": 4}},
            {"type": "message_stop", "amazon-bedrock-invocationMetrics": {"inputTokenCount": 11, "outputTokenCount": 4}},
        ]
        data = b"".join(chunk(e) for e in events)
        # 故意按奇怪边界切着发，逼解码器处理跨包帧
        for i in range(0, len(data), 37):
            self.wfile.write(data[i:i + 37]); self.wfile.flush(); time.sleep(0.01)

    # ── Vertex：Bearer + 路径形状；anthropic 发布者回 Anthropic JSON，google 发布者回 Gemini JSON ──
    def _vertex(self, body):
        if self.headers.get("Authorization") != "Bearer vtx-token": self._json(401, {"error": {"message": "bad bearer " + self.headers.get("Authorization", "")}}); return
        want = "/v1/projects/proj-x/locations/us-east5/publishers/"
        if not self.path.startswith(want): self._json(404, {"error": {"message": f"bad path {self.path}"}}); return
        rest = self.path[len(want):]
        if rest.startswith("anthropic/models/"):
            if body.get("anthropic_version") != "vertex-2023-10-16" or "model" in body: self._json(400, {"error": {"message": f"bad body keys {sorted(body.keys())}"}}); return
            if rest.endswith(":rawPredict"):
                self._json(200, {"id": "msg_v", "type": "message", "role": "assistant", "model": "claude", "content": [{"type": "text", "text": "from vertex"}], "stop_reason": "end_turn", "usage": {"input_tokens": 5, "output_tokens": 2}}); return
            self._json(400, {"error": {"message": "stream not faked"}}); return
        if rest.startswith("google/models/") and rest.endswith(":generateContent"):
            self._json(200, {"candidates": [{"content": {"parts": [{"text": "from vertex gemini"}], "role": "model"}, "finishReason": "STOP", "index": 0}],
                             "usageMetadata": {"promptTokenCount": 6, "candidatesTokenCount": 3, "totalTokenCount": 9}}); return
        self._json(404, {"error": {"message": f"unknown publisher path {rest}"}})

    def _okstream(self, model):
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        for i in range(3):
            c = {"model": model, "choices": [{"delta": {"content": f"t{i} "}}]}
            self.wfile.write(f"data: {json.dumps(c)}\n\n".encode()); self.wfile.flush(); time.sleep(0.15)
        tail = {"choices": [], "usage": {"prompt_tokens": 1000, "completion_tokens": 500}}
        self.wfile.write(f"data: {json.dumps(tail)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n"); self.wfile.flush()

    def _midabort(self):
        # 上游中途断流：发 2 个 SSE 块后强行关闭连接（不发 usage/[DONE]），模拟上游 midstream abort
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        for i in range(2):
            self.wfile.write(f"data: {json.dumps({'choices':[{'delta':{'content':f't{i} '}}]})}\n\n".encode())
            self.wfile.flush(); time.sleep(0.1)
        self.close_connection = True
        try:
            self.connection.close()
        except Exception:
            pass

    def _bigstream(self):
        # 大块填满 socket 缓冲，客户端断连后下一次 write 立即失败（触发断连检测）
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        pad = "x" * 200000
        for i in range(30):
            try:
                self.wfile.write(f"data: {json.dumps({'choices':[{'delta':{'content':pad}}]})}\n\n".encode())
                self.wfile.flush()
            except Exception:
                return
            time.sleep(0.3)


if __name__ == "__main__":
    Server(("127.0.0.1", PORT), H).serve_forever()
