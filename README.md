# MPV-AI-Translate

mpv 播放时的外挂/内嵌文本字幕 AI 翻译脚本。基于 [dyphire/mpv-sub-fastwhisper](https://github.com/dyphire/mpv-sub-fastwhisper) 改造，原版 MIT；已剥离 faster-whisper 语音识别部分，只保留字幕翻译：通过 OpenAI 兼容接口把字幕翻译为目标语言，并生成纯译文 SRT 和双语 ASS 字幕。

## 功能

- 支持外部 `.srt`、`.vtt`、`.ass`、`.ssa` 字幕
- 支持提取内嵌文本字幕后翻译（需要 `ffmpeg`，图形字幕如 PGS/DVD/DVB 等暂不支持 OCR）
- 输出 `xxx.译文.srt`（纯译文，同时作为翻译缓存）和 `xxx.双语.ass`（mpv 中显示的双语字幕）
- 兼容任意 OpenAI 风格接口：LM Studio、Ollama、llama.cpp、vLLM 等
- 翻译前检查 `/models`，服务未启动、地址错误、模型不可用等情况会给出明确提示
- 可选自动启动本地模型服务，支持 LM Studio 默认命令，也支持自定义启动命令
- 打开视频后自动翻译、自动启动服务均可在菜单中开关，并写回配置文件持久化
- 跟随播放进度优先翻译当前/即将播放的字幕行，支持分小批优先上屏、并发请求、失败自动降批重试
- 复用已有译文缓存；支持忽略缓存重新翻译
- 支持可选字幕预过滤规则（`scripts/sub_translate_AI-filter.txt`），支持 `contains=` / `exact=` / `word=` / `regex=`，过滤后无内容行不再请求翻译
- 输出双语 ASS 时自动清理译文行尾多余标点，并可自定义字体、字号、原文颜色和透明度等样式
- 同一时间戳的多条字幕（如 ASS 同时间双人对白）分别翻译，不会互相覆盖

## 安装

1. 把 `sub-translate-AI.lua` 放到 mpv 配置目录下的 `scripts/`
2. 可选：把 `sub_translate_AI-filter.txt` 一起放到 `scripts/`，用于字幕预过滤；不放则不启用过滤规则
3. 把 `sub_translate_AI.conf` 放到同级的 `script-opts/`，文件名必须与脚本名对应（`sub_translate_AI`）
4. 确保系统 `PATH` 中有 `curl`（请求 API 使用）；翻译内嵌文本字幕还需要 `ffmpeg`，否则可在配置的 `ffmpeg_path` 中填写完整路径

## 用法

加载字幕或视频后：

- `ALT+f`：翻译当前字幕（菜单项“翻译当前字幕（AI）”）
- 菜单项“重新翻译当前字幕（AI）”：忽略已有 `.译文.srt` 缓存，从头重新翻译
- 菜单项“开/关 自动翻译（AI）”：切换打开视频时是否自动翻译，默认关闭，切换后保存到配置
- 菜单项“开/关 自动启动本地模型服务（AI）”：切换翻译前是否自动启动本地模型服务，默认关闭，切换后保存到配置

也可以直接发送脚本消息：

```text
script-message-to sub_translate_AI translate [可选字幕路径]
script-message-to sub_translate_AI retranslate [可选字幕路径]
script-message-to sub_translate_AI toggle-auto-translate
script-message-to sub_translate_AI toggle-auto-start-service
```

### 菜单配置（可选）

如果使用支持 `#menu:` 的菜单扩展（如 `dyn_menu` / `uosc`），可以在 `input.conf` 的“字幕”菜单里加入：

```conf
#                ignore                                                                                                 #menu: 字幕 > ---
ALT+f            script-message-to sub_translate_AI translate                                                           #menu: 字幕 > 翻译当前字幕（AI）
#                script-message-to sub_translate_AI retranslate                                                       #menu: 字幕 > 重新翻译当前字幕（AI）
#                script-message-to sub_translate_AI toggle-auto-translate                                              #menu: 字幕 > 开/关 自动翻译（AI）  #@state=(get('user-data/sub_translate_ai/auto_translate') and 'checked')
#                script-message-to sub_translate_AI toggle-auto-start-service                                          #menu: 字幕 > 开/关 自动启动本地模型服务（AI）  #@state=(get('user-data/sub_translate_ai/auto_start_service') and 'checked')
#                ignore                                                                                                 #menu: 字幕 > ---
```

## 输出文件

- `xxx.译文.srt`：纯译文 SRT，同时用作下次翻译的缓存；翻译完成后会按源字幕顺序重建
- `xxx.双语.ass`：mpv 显示的双语 ASS（译文使用 `Default` 样式，原文使用 `Original` 样式）

如果已有 `.译文.srt`，再次执行 `translate` 会复用已翻译的行，只请求缺失的行；需要全部重翻时使用 `retranslate` 或删除对应的 `.译文.srt`。

## 配置说明

完整配置项见 `sub_translate_AI.conf`，每项都有注释。常用项：

### API

- `api_url`：OpenAI 兼容的 `/chat/completions` 地址
- `api_key`：API key；本地服务留空或填 `nullkey` 时不发送 `Authorization` 头，不要把真实密钥提交到公开仓库
- `api_mode`：模型 ID
- `api_temperature`：采样温度，重试时自动降到 `0.2`
- `api_timeout`：单次请求超时秒数
- `api_rate`：每分钟请求速率，用于限制并发/调度

### 翻译与样式

- `translate`：目标语言，默认 `Chinese`
- `batch_size`、`max_parallel`：每批字幕行数与并发请求数
- `context_lines`：每批请求附带前文上下文行数，`0` 关闭
- `hot_lines`：正在观看的字幕拆成小批优先请求，`0` 关闭
- `follow_playback`：优先翻译当前播放位置附近的内容
- `refresh_interval`：翻译过程中刷新双语 ASS 的间隔（秒，限制在 0.1~5）
- `strip_trailing_punctuation`：清理译文行尾多余标点（保留 `...`、`…`、`！`、`？`、`~` 等语气）
- `font_name`、`font_size`、`orig_font_size`、`orig_color`、`orig_alpha`、`margin_v`：双语 ASS 样式
- `explicit_vocab_hint`：可选的特定语境词汇偏好提示，可按需要留空或修改

### 字幕预过滤

可选文件 `sub_translate_AI-filter.txt` 放在 `scripts/`（与脚本同目录）；文件不存在时不启用，每次开始翻译（含重新翻译）都会重新读取。规则区分大小写：

- `contains=xxx`：删除行内所有 `xxx` 片段
- `exact=xxx`：整行完全等于 `xxx` 时跳过
- `word=xxx`：删除独立的 ASCII 单词 `xxx`，中文/全角符号相邻也会按边界处理
- `regex=xxx`：按 Lua patterns 删除匹配片段（注意不是 PCRE）
- 以 `#` 开头的行是注释

### 内嵌字幕提取

- `ffmpeg_path`：留空时自动在系统 `PATH` 查找 `ffmpeg`；也可以填写自定义完整路径

### 自动翻译与自动启动本地服务

- `auto_translate`：打开视频后自动开始翻译，默认 `no`
- `auto_start_service`：API 预检发现本地服务未启动时自动启动，默认 `no`
- `auto_start_command`：自定义启动命令；留空时回退到 LM Studio 的 `lms server start -p <端口>`（先查 `PATH`，再查 `%USERPROFILE%\.lmstudio\bin\lms.exe`）
- `auto_start_timeout`：等待服务就绪的超时秒数，默认 `30`（限制在 5~300）

自动启动仅对 `localhost`、`127.0.0.1`、`::1` 生效，使用的模型仍由 `api_mode` 决定。

### 本地服务示例

LM Studio（默认）：

```conf
api_url=http://localhost:1234/v1/chat/completions
api_key=nullkey
api_mode=hy-mt3-7b
```

Ollama：

```conf
api_url=http://localhost:11434/v1/chat/completions
api_key=nullkey
api_mode=你的模型名
auto_start_service=yes
auto_start_command=ollama serve
```

llama.cpp：

```conf
api_url=http://localhost:8080/v1/chat/completions
api_key=nullkey
auto_start_service=yes
auto_start_command="C:\Tools\llama.cpp\llama-server.exe" -m "D:\models\model.gguf" --port 8080
```

Windows 下 `auto_start_command` 直接填写可执行文件路径和参数，带空格的路径用双引号包裹；复杂命令可以写成 `.cmd` / `.bat` 后填写脚本路径。自定义命令中的端口需要与 `api_url` 一致。

## 已知限制

- 不包含语音识别（已移除 faster-whisper），只翻译文本字幕
- 不支持图形字幕 OCR（PGS、DVD、DVB、xsub、vobsub、dvb_teletext 等）
- 仅支持 `.srt`、`.vtt`、`.ass`、`.ssa` 字幕
- API 预检要求服务提供 OpenAI 兼容的 `/models` 接口
- 自动启动本地模型服务仅适用于本机地址

## 上游同步基线

- 上游仓库：[dyphire/mpv-sub-fastwhisper](https://github.com/dyphire/mpv-sub-fastwhisper)
- 上游脚本没有单独的版本 tag（仓库唯一 Release 是 faster-whisper 可执行文件），以下用提交号记录基线
- 当前已跟踪到上游最新提交：`a627d1ace85be53fdcfd5451b101881a3ce4a3dd`（2026-05-30，`feat: add compute type option for fastwhisper command`）
- 本地脚本基于该版本改造：移除了 faster-whisper 语音识别部分，只保留并扩展字幕翻译功能

下次跟踪上游更新时，从这里继续比较：

`https://github.com/dyphire/mpv-sub-fastwhisper/compare/a627d1ace85be53fdcfd5451b101881a3ce4a3dd...master`

或本地查看脚本提交：

```bash
git log a627d1ace85be53fdcfd5451b101881a3ce4a3dd..HEAD -- sub-fastwhisper.lua
```

## 许可

MIT，原作者 dyphire，详见 [LICENSE](LICENSE)。
