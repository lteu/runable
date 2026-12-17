#!/usr/bin/env bash
# 最小自测：本地 mock LLM + 真实 pty，验证提问、管道、交互、着色与错误处理
set -uo pipefail
cd "$(dirname "$0")/.."
export NO_COLOR=1
export RUNABLE_CONFIG="$PWD/tests/.none.json"  # 不读真实配置
RUN=bin/runable
BASE=http://127.0.0.1:8731
COMMON="RUNABLE_BASE_URL=$BASE/v1 RUNABLE_API_KEY=k"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "  ✅ $1"; }
ng() { FAIL=$((FAIL + 1)); echo "  ❌ $1 — 实际：$(printf '%s' "$2" | head -c 200 | tr '\n' '|')"; }
check() { if printf '%s' "$2" | grep -qF -- "$3"; then ok "$1"; else ng "$1" "$2"; fi; }
check_absent() { if printf '%s' "$2" | grep -qF -- "$3"; then ng "$1" "$2"; else ok "$1"; fi; }

node -e '
const http = require("http");
http.createServer((q, s) => {
  // 只认 OpenAI 兼容端点，路径不对就直接 404 —— 这样 baseUrl 拼接写错时测试会立刻炸
  if (!q.url.endsWith("/chat/completions")) {
    s.writeHead(404, { "content-type": "application/json" });
    return s.end(JSON.stringify({ error: { message: "mock: bad path " + q.url } }));
  }
  if (!q.headers.authorization && !q.headers["x-api-key"]) {
    s.writeHead(401, { "content-type": "application/json" });
    return s.end(JSON.stringify({ error: { message: "mock: missing key" } }));
  }
  // 读完整请求体：最后一个 user 消息超过 150 字就多回 " long"，用来验证终端里那条
  // 超宽行是原样送达模型的（readline 重绘若算错行宽，这里最容易看出内容被截断/丢失）
  let raw = "";
  q.on("data", (d) => (raw += d));
  q.on("end", () => {
    let last = "";
    try {
      const msgs = JSON.parse(raw || "{}").messages || [];
      last = (msgs.filter((m) => m.role === "user").pop() || {}).content || "";
    } catch {}
    const parts = last.length >= 150 ? ["Hi", " there", "! long"] : ["Hi", " there", "!"];
    s.writeHead(200, { "content-type": "text/event-stream" });
    for (const t of parts) s.write(`data: ${JSON.stringify({ choices: [{ delta: { content: t } }] })}\n\n`);
    s.write("data: [DONE]\n\n");
    s.end();
  });
}).listen(8731, "127.0.0.1");
' &
MOCK=$!
trap 'kill $MOCK 2>/dev/null' EXIT
for _ in $(seq 1 20); do curl -s -o /dev/null "$BASE" && break; sleep 0.2; done

echo "== 单次提问与管道 =="
OUT=$(env $COMMON $RUN -p "hi" 2>&1)
check "单次提问拿到回复" "$OUT" "Hi there!"
check "单次提问不进入交互" "$(printf '%s' "$OUT" | grep -c '❯ ' || true)" "0"
# 非 TTY（重定向/管道）下 paint() 必须一个转义字节都不写，否则脚本消费的输出会被污染
check_absent "非 TTY 输出不含转义字节" "$OUT" $'\x1b['
OUT=$(printf 'hi\n' | env $COMMON $RUN 2>&1)
check "单行管道当作单次提问" "$OUT" "Hi there!"
OUT=$(env RUNABLE_BASE_URL=$BASE/v1/chat/completions RUNABLE_API_KEY=k $RUN -p "hi" 2>&1)
check "baseUrl 可直接给完整端点" "$OUT" "Hi there!"
CFG=tests/.cfg.json
printf '{"baseUrl":"%s/v1","apiKey":"k","model":"m","provider":"anthropic"}' "$BASE" > "$CFG"
OUT=$(env RUNABLE_CONFIG=$CFG $RUN -p "hi" 2>&1)
check "配置文件里遗留的 provider 键被忽略" "$OUT" "Hi there!"
rm -f "$CFG"
OUT=$(printf 'a\nb\n/exit\n' | env $COMMON $RUN 2>&1)
N=$(printf '%s' "$OUT" | grep -c "Hi there!")
if [ "$N" -ge 2 ]; then ok "多行管道逐行对话（${N} 轮）"; else ng "多行管道只回复 ${N} 轮" "$OUT"; fi
check "管道模式回显提问行" "$OUT" "❯ a"
check "助手回答不加 runable> 前缀" "$(printf '%s' "$OUT" | grep -c 'runable> ' || true)" "0"

echo "== 错误处理 =="
OUT=$(env RUNABLE_API_KEY= RUNABLE_BASE_URL=$BASE/v1 $RUN -p hi 2>&1)
C=$?
if [ "$C" -ne 0 ]; then ok "上游 401 时非零退出"; else ng "上游 401 却返回 0" "$OUT"; fi
check "错误信息透出上游内容" "$OUT" "HTTP 401"
check "没配 key 时错误里给出填写位置" "$OUT" "RUNABLE_API_KEY"
# 不带 key 的请求一律照发，不在本地按主机名预判：127.1 也是本地等价写法，但它不等于
# 字面量 localhost/127.0.0.1。这里要求请求真的打到 mock（拿到上游 401），
# 而不是被本地那句「缺少 apiKey」拦下 —— 后者正是删掉预检查的原因。
OUT=$(env RUNABLE_API_KEY= RUNABLE_BASE_URL=http://127.1:8731/v1 $RUN -p hi 2>&1)
check "keyless 请求不被本地预拦（打到上游）" "$OUT" "HTTP 401"
check_absent "错误来自上游而非本地预判" "$OUT" "缺少 apiKey"
check "help 可用" "$($RUN --help 2>&1)" "runable"

echo "== 真实 pty 交互（无色 / 彩色各一轮）=="
# paint() 只有 stdout 是 TTY 时才上色，彩色路径只能用真 pty 测；之前两个断言集都在
# NO_COLOR=1 下跑，等于彩色分支没被测过，这里补上。窗口强制 80×24，好让彩色那轮真正
# 走到「输入超宽、readline 整行重绘」这条最容易暴露提示符宽度算错的路径。
for NC in 1 0; do
  OUT=$(python3 - "$RUN" "$BASE" "$NC" 2>&1 <<'PY'
import fcntl, os, pty, select, struct, sys, termios, time
run, base, colored = sys.argv[1], sys.argv[2], sys.argv[3] == "0"

def drain(fd, wait):
    out, end = b"", time.time() + wait
    while time.time() < end:
        ready, _, _ = select.select([fd], [], [], 0.1)
        if not ready:
            continue
        try:
            chunk = os.read(fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        out += chunk
        end = time.time() + wait
    return out

pid, fd = pty.fork()
if pid == 0:
    # 父 shell 已 export NO_COLOR=1，彩色那轮必须显式清掉，否则测的还是无色路径
    os.environ.pop("NO_COLOR", None)
    if not colored:
        os.environ["NO_COLOR"] = "1"
    os.environ.update(RUNABLE_BASE_URL=base + "/v1", RUNABLE_API_KEY="k")
    os.execvp(run, [run])
    os._exit(127)

# 从 master 侧设窗口尺寸：Node 的 tty 每次取 columns 都会 ioctl，所以子进程会看到 80 列
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))

LONG = "x" * 150  # 远超 80 列，逼 readline 重绘多行
out = drain(fd, 0.8)
for line in ["第一句", "/model m2", "第二句", LONG, "/exit"]:
    os.write(fd, (line + "\n").encode())
    out += drain(fd, 1.8)
out += drain(fd, 1.0)
os.waitpid(pid, 0)
text = out.decode("utf-8", "replace").replace("\r", "")

# 提示符在整个会话里被重绘多次，这里最少要看到两处（前两轮提问各一次）。
# 三轮提问 = 第一句、第二句、超宽行（/model 与 /exit 是本地命令，回答送到模型）
checks = [("交互模式出现提示符 ❯", "❯" in text),
          ("多轮提问行都以 ❯ 开头", text.count("❯") >= 2),
          ("三轮提问都拿到回复", text.count("Hi there!") >= 3),
          ("超宽行原样送达模型", "Hi there! long" in text),
          ("/model 切换生效", "已切换模型：m2" in text)]
if colored:
    checks.append(("彩色提示符带 SGR 码", "\x1b[1;36m❯\x1b[0m" in text))
    checks.append(("开场 banner 调了暗色", "\x1b[2m" in text))
else:
    # 只针对 paint() 用的两个 SGR 码断言，不笼统禁掉所有转义：readline 重绘时会写光标类
    # 转义（transcript 里的 \x1b[1G\x1b[0J 就是它自己的），那是正常行为
    checks.append(("NO_COLOR 下 paint() 不上色", "\x1b[1;36m" not in text and "\x1b[2m" not in text))
for name, passed in checks:
    print(("  ✅ " if passed else "  ❌ ") + name)
if not all(p for _, p in checks):
    print(text)
sys.exit(0 if all(p for _, p in checks) else 1)
PY
)
  printf '%s\n' "$OUT"
  PASS=$((PASS + $(printf '%s' "$OUT" | grep -c '✅' || true)))
  FAIL=$((FAIL + $(printf '%s' "$OUT" | grep -c '❌' || true)))
done

printf '\n结果：%d 通过，%d 失败\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
