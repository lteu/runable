# runable

终端里的 LLM 对话工具。单文件、零运行时依赖，Node ≥ 22.6 直接跑 `.ts`。

```sh
runable                  # 交互式对话
runable "问题"            # 单次提问
echo "问题" | runable     # 管道；多行则逐行对话
runable init             # 生成 ~/.runable/config.json
```

走 OpenAI 兼容接口（`POST {baseUrl}/chat/completions`），`baseUrl` 写到 `/v1` 即可，给完整端点也行。

配置字段：`baseUrl` `apiKey` `model` `systemPrompt` `temperature` `maxTokens`。非空环境变量 `RUNABLE_BASE_URL`、`RUNABLE_API_KEY` 等优先，`RUNABLE_CONFIG` 指定配置文件路径。

对话内命令：`/help` `/clear` `/model <名称>` `/exit`。设 `NO_COLOR` 关闭着色。

开发：`npm run typecheck`，`npm test`
