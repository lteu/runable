#!/usr/bin/env node
// runable：终端里的 LLM 对话工具，走 OpenAI 兼容接口（POST {baseUrl}/chat/completions）

import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { createInterface } from "node:readline";

type Msg = { role: "system" | "user" | "assistant"; content: string };

const VERSION = "0.1.0";
const CONFIG_PATH = process.env.RUNABLE_CONFIG || join(homedir(), ".runable", "config.json");
const HISTORY_LIMIT = 20; // 每次只带最近 N 条消息
const DEFAULTS = {
  baseUrl: "https://api.openai.com/v1",
  apiKey: "",
  model: "gpt-4o-mini",
  systemPrompt: "你是简洁、准确的中文助手。",
  temperature: 0.7,
  maxTokens: 2048,
};
type Config = typeof DEFAULTS;

// 只在 TTY 且未设 NO_COLOR 时上色，重定向/管道输出保持纯文本
const paint = (code: string, text: string) =>
  process.stdout.isTTY && !process.env.NO_COLOR ? `\x1b[${code}m${text}\x1b[0m` : text;
const PROMPT = `${paint("1;36", "❯")} `;

const USAGE = `runable ${VERSION}

  runable                交互式对话
  runable "问题"         单次提问
  echo "问题" | runable  管道提问，多行则逐行对话
  runable init           生成 ${CONFIG_PATH}

配置字段 baseUrl apiKey model systemPrompt temperature maxTokens，
对应环境变量 RUNABLE_BASE_URL、RUNABLE_API_KEY 等优先，RUNABLE_CONFIG 指定配置文件。

对话内：/help  /clear  /model <名称>  /exit`;

/** 默认值 ← 配置文件 ← 非空环境变量 */
function loadConfig(): Config {
  let file: Partial<Config> = {};
  if (existsSync(CONFIG_PATH)) {
    try {
      file = JSON.parse(readFileSync(CONFIG_PATH, "utf8"));
    } catch (error) {
      throw new Error(`配置解析失败：${CONFIG_PATH}（${(error as Error).message}）`);
    }
  }
  const c = { ...DEFAULTS, ...file };
  const env = process.env;
  return {
    baseUrl: env.RUNABLE_BASE_URL || c.baseUrl,
    apiKey: env.RUNABLE_API_KEY || c.apiKey,
    model: env.RUNABLE_MODEL || c.model,
    systemPrompt: env.RUNABLE_SYSTEM_PROMPT || c.systemPrompt,
    temperature: Number(env.RUNABLE_TEMPERATURE || c.temperature),
    maxTokens: Number(env.RUNABLE_MAX_TOKENS || c.maxTokens),
  };
}

/** 流式请求，增量直接写到 stdout，返回完整回答 */
async function ask(config: Config, messages: Msg[]): Promise<string> {
  const base = config.baseUrl.replace(/\/+$/, "");
  const url = base.endsWith("/chat/completions") ? base : `${base}/chat/completions`;
  const headers: Record<string, string> = { "content-type": "application/json" };
  if (config.apiKey) headers.authorization = `Bearer ${config.apiKey}`;
  const response = await fetch(url, {
    method: "POST",
    headers,
    body: JSON.stringify({
      model: config.model,
      messages,
      stream: true,
      max_tokens: config.maxTokens,
      temperature: config.temperature,
    }),
  });
  if (!response.ok) {
    const hint =
      response.status === 401 && !config.apiKey ? `（未配置 apiKey，可填入 ${CONFIG_PATH} 或设 RUNABLE_API_KEY）` : "";
    throw new Error(`HTTP ${response.status}：${(await response.text()).slice(0, 200)}${hint}`);
  }

  // SSE（Server-Sent Events）：服务端在同一连接里逐条推送 `data: ...` 行，条与条之间空一行。
  // 网络分块不按行切，所以只处理完整的行，最后半行留在 buffer 里等下一块拼上
  let text = "";
  let buffer = "";
  const decoder = new TextDecoder();
  for await (const chunk of response.body as unknown as AsyncIterable<Uint8Array>) {
    const lines = (buffer + decoder.decode(chunk, { stream: true })).split("\n");
    buffer = lines.pop() ?? "";
    for (const line of lines) {
      const data = line.startsWith("data:") ? line.slice(5).trim() : ""; // "data:" 共 5 个字符，去掉前缀
      if (data === "[DONE]") return text; // 结束标记由服务端发出（OpenAI 约定），=== 为严格相等
      if (!data) continue; // 空行和非 data 行跳过，否则 JSON.parse("") 会抛错
      const payload = JSON.parse(data);
      if (payload.error?.message) throw new Error(`接口错误：${payload.error.message}`);
      // choices 是候选回答列表（只要一个，取 [0]），delta 是这一块新增的文本；
      // 首块只带 role、末块可能为空，?. 让缺字段时得到 undefined 而不是报错
      const delta = payload.choices?.[0]?.delta?.content;
      if (delta) {
        text += delta;
        process.stdout.write(delta); // 立刻打到终端且不换行，形成逐字输出；text 累积完整回答存入 history
      }
    }
  }
  return text;
}

/** 对话循环。piped 非空时逐行消费管道输入，否则从终端读 */
async function chat(config: Config, piped: string[] = []): Promise<void> {
  const system: Msg = { role: "system", content: config.systemPrompt };
  const history: Msg[] = [];
  // 管道输入已读完，不需要 readline；否则用 readline 读键盘：显示提示符、处理退格和方向键，按回车交出一行
  const rl = piped.length ? null : createInterface({ input: process.stdin, output: process.stdout, prompt: PROMPT });
  if (rl) {
    console.log(paint("2", `runable ${VERSION} · ${config.model}`)); // 开场一行，暗色显示版本和模型名
    rl.prompt();
  }

  // 逐行处理输入：?? 在左边为 null 时取右边，即没有 rl 就用管道列表。交互模式下 for await 停在这里等回车。
  // 以 / 开头的是本地命令，不发给模型，其余当作提问
  for await (const raw of rl ?? piped) {
    const input = raw.trim();
    if (input && !rl) console.log(PROMPT + input); // 管道输入没有回显，补上
    if (input === "/exit") break;
    else if (input === "/help") console.log("/help  /clear  /model <名称>  /exit\n");
    else if (input === "/clear") {
      history.length = 0;
      console.log("已清空上下文\n");
    } else if (input.startsWith("/model ")) {
      config.model = input.slice(7).trim();
      console.log(`已切换模型：${config.model}\n`);
    } else if (input.startsWith("/")) console.log(`未知命令 ${input}，输入 /help 查看\n`);
    else if (input) {
      history.push({ role: "user", content: input });
      try {
        // ... 把数组展开：[system, ...最近 N 条] 是 system 加最近的对话，不是嵌套数组
        history.push({ role: "assistant", content: await ask(config, [system, ...history.slice(-HISTORY_LIMIT)]) });
        process.stdout.write("\n\n"); // 两个换行符：结束回答这一行，再空一行
      } catch (error) {
        history.pop(); // 失败的提问不进上下文
        console.log(`${paint("31", "×")} ${(error as Error).message}\n`);
      }
    }
    rl?.prompt();
  }
  rl?.close();
}

// async 函数返回 Promise（稍后才有的结果），<void> 表示完成时没有返回值
async function main(): Promise<void> {
  const args = process.argv.slice(2); // argv 前两项是 node 和脚本路径，之后才是用户参数
  if (args.includes("-h") || args.includes("--help")) return console.log(USAGE);
  if (args[0] === "init") {
    if (existsSync(CONFIG_PATH)) throw new Error(`配置已存在，未覆盖：${CONFIG_PATH}`);
    mkdirSync(dirname(CONFIG_PATH), { recursive: true });
    writeFileSync(CONFIG_PATH, `${JSON.stringify(DEFAULTS, null, 2)}\n`);
    return console.log(`已生成 ${CONFIG_PATH}，填入 apiKey 即可使用`);
  }

  const config = loadConfig();
  // 第一个不以 - 开头的参数就是问题，结果是 [] 或 [问题]，和下面管道读出的行列表同一形状
  let lines = args.filter((arg) => !arg.startsWith("-")).slice(0, 1);
  // 没给问题且 stdin 不是终端，说明输入来自管道或文件：整个读完，按行拆开，去掉空行
  if (!lines.length && !process.stdin.isTTY) {
    let input = "";
    for await (const chunk of process.stdin) input += chunk;
    lines = input.split("\n").map((line) => line.trim()).filter(Boolean);
    if (!lines.length) throw new Error("标准输入为空");
  }
  if (lines.length !== 1) return chat(config, lines); // 0 行进交互，多行逐行对话，恰好 1 行走下面的单次提问

  // 单次提问：只发 system 和这一个问题，打印回答后退出，不保留历史
  const answer = await ask(config, [
    { role: "system", content: config.systemPrompt },
    { role: "user", content: lines[0] },
  ]);
  if (!answer.endsWith("\n")) process.stdout.write("\n");
}

// 程序入口。main 里抛出的错误统一在这里处理：打一行到 stderr，退出码设为 1 供脚本判断失败
main().catch((error: unknown) => {
  process.stderr.write(`× ${(error as Error).message}\n`);
  process.exitCode = 1;
});
