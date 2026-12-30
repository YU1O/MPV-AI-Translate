--[[
    * sub-translate-AI.lua
    *
    * AUTHORS: dyphire (original: sub-fastwhisper.lua)
    * License: MIT
    * link: https://github.com/dyphire/mpv-sub-fastwhisper
    *
    * The faster-whisper transcription part has been stripped. This script only
    * translates the current external subtitle (.srt/.vtt/.ass/.ssa) through an
    * OpenAI-compatible API and builds a bilingual .ass file.
    * Usage: script-message-to sub_translate_AI translate
]]

local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require "mp.options"

---- Script Options ----
local o = {
    ---- GPT API Options ----
    -- Compatible with other AI API with the same structure as the GPT API
    api_url = "https://api.openai.com/v1/chat/completions",
    api_key = "",
    api_mode = "gpt-4o",
    -- 采样温度。翻译不需要创造性：低温更稳、废话 token 更少。
    -- 重试时脚本会自动再降到 0.2。
    api_temperature = 0.3,
    -- Give up on a single request after this many seconds. Without it a stuck
    -- server would keep the translation hanging forever.
    api_timeout = 120,
    -- Rate per minute used by the API
    -- See the corresponding API documentation for instructions
    api_rate = 15,
    -- How many subtitle entries are packed into a single request.
    -- Bigger batches mean fewer round trips and less repeated prompt overhead,
    -- so they are usually faster overall. Lower it if the model starts dropping
    -- or merging lines (watch for "Mismatch" warnings in the console).
    -- Rejected batches are automatically re-queued at half the size, so a
    -- size the model cannot handle costs one failed request, not the file.
    batch_size = 30,
    -- When following playback, the handful of lines actually on screen are
    -- peeled off into a tiny request of this many lines, so the text you are
    -- waiting for comes back in a second or two instead of after a whole
    -- batch. 2 = 当前行 + 下一行：请求越小首显越快（单行生成 ~1s）。
    -- 0 disables the split.
    hot_lines = 2,
    -- How many requests may be in flight at the same time.
    -- Mind the product batch_size * max_parallel: the server has to keep every
    -- in-flight request in its context at once, and overflowing it makes the
    -- requests fail outright (LM Studio: "Context size has been exceeded").
    -- Measured safe point on a ~8k token context: 30 * 4 = 120 lines.
    max_parallel = 4,
    -- How many of the preceding lines are prepended to each request as
    -- context. This is what keeps names, honorifics and tone consistent across
    -- batch boundaries. 2~4 works well; 0 turns it off.
    context_lines = 3,
    -- Translation target language
    translate = "Chinese",
    -- Clean up what a translated line ends with: the model adds a full stop to
    -- nearly every line whether the prompt forbids it or not, and sometimes
    -- trails off into a comma, a colon or a semicolon. Those are stripped;
    -- "..." / "…" / "!" / "?" / "~" are kept, they carry meaning.
    strip_trailing_punctuation = true,
    -- Optional anchor words for the erotic register, in the translation
    -- target language (e.g. Chinese: 小穴). Empty keeps the generic
    -- word-selection rule only. The hint is injected ONLY as a positive
    -- preference for explicit sexual lines; medical or non-sexual lines are
    -- told to keep normal correct terminology, so legitimate anatomical
    -- words in documentaries or medical dramas are unaffected.
    explicit_vocab_hint = "",
    -- Follow the playback position: translate the part you are watching first,
    -- so subtitles show up where you are actually looking instead of strictly
    -- from the beginning of the file
    follow_playback = true,
    -- Seconds between two refreshes of the bilingual .ass while translating.
    -- Every refresh rewrites the file and makes mpv reload the subtitle
    -- track, so batches finishing close together share one refresh. Raising
    -- it only changes how often the file is rewritten, never its content.
    -- A batch that covers the position currently on screen always refreshes
    -- immediately, whatever this is set to.
    refresh_interval = 0.5,
    -- Specify the font to be used for the generated ass captions
    font_name = "sans-serif",
    -- Font size (in the 1920x1080 script coordinate space) of the translated
    -- line -- the one you actually read
    font_size = 70,
    -- Font size of the original line underneath it
    orig_font_size = 46,
    -- Colour of the original line, as plain RGB hex like in a CSS stylesheet
    -- (ASS itself stores colours as BGR, this option takes normal RGB and
    -- converts it). The default reproduces the look inherited from upstream,
    -- which is an amber tone rather than the blue it looks like at a glance.
    orig_color = "EBA862",
    -- Transparency of the original line, 0 = fully opaque, 255 = invisible
    orig_alpha = 0,
    -- Distance from the bottom edge, so a two line block is not glued to it
    margin_v = 40,
    -- Path to the ffmpeg executable used to extract embedded text subtitles.
    -- Leave empty to search the system PATH; set a full path to override.
    ffmpeg_path = "",
    -- Automatically start translating when a video with a supported subtitle
    -- (external .srt/.vtt/.ass/.ssa or embedded text subtitle) is opened.
    -- Off by default; toggling the menu item persists the new value back to
    -- script-opts/sub_translate_AI.conf.
    auto_translate = false,
    -- If the API preflight finds the local model service is not running,
    -- run auto_start_command (or fall back to `lms server start` when empty)
    -- and wait up to auto_start_timeout seconds for /models to become ready.
    -- Off by default; the model is still selected by api_mode.
    auto_start_service = false,
    -- Shell command used to start the local model service. Empty means try
    -- LM Studio's CLI (lms server start). Example custom command:
    --   ollama serve
    auto_start_command = "",
    -- Seconds to wait for the service's /models endpoint after starting it.
    auto_start_timeout = 30,
}

options.read_options(o)

-- Output files written next to the source subtitle:
--   xxx.译文.srt  pure translated subtitles, also reused as translation cache
--   xxx.双语.ass  bilingual ASS displayed in mpv
local TRANSLATED_SUFFIX = ".译文.srt"
local BILINGUAL_SUFFIX = ".双语.ass"
------------------------

-- Trim leading/trailing blanks. Spelled out once: it used to be inlined as
-- gsub pairs at half a dozen call sites.
local function trim(s)
    return (s:gsub("^%s*(.-)%s*$", "%1"))
end

-- Local OpenAI-compatible servers usually need no key. Treat empty and the
-- literal "nullkey" as "do not send an Authorization header".
local function effective_api_key()
    local key = trim(tostring(o.api_key or ""))
    if key == "" or key:lower() == "nullkey" then return nil end
    return key
end

-- Plain "RRGGBB" (+ alpha) to the "&HAABBGGRR" spelling ASS expects
local function rgb_to_ass(hex, alpha)
    hex = tostring(hex or ""):gsub("^#", ""):gsub("^&H", ""):gsub("&$", "")
    if not hex:match("^%x%x%x%x%x%x$") then hex = "62A8EB" end
    local r, g, b = hex:sub(1, 2), hex:sub(3, 4), hex:sub(5, 6)
    local a = math.max(0, math.min(255, math.floor(tonumber(alpha) or 0)))
    return string.format("&H%02X%s%s%s", a, b:upper(), g:upper(), r:upper())
end

local function clamp_int(value, default, low)
    return math.max(low, math.floor(tonumber(value) or default))
end

local font_size = clamp_int(o.font_size, 70, 10)
local orig_font_size = clamp_int(o.orig_font_size, 46, 8)
local margin_v = clamp_int(o.margin_v, 40, 0)
local hot_lines = clamp_int(o.hot_lines, 5, 0)
local orig_colour = rgb_to_ass(o.orig_color, o.orig_alpha)
-- Content of the last .ass written per file, used to skip no-op reloads
local last_ass_content = {}
-- Parsed original subtitles, keyed by file name. The source file never changes
-- during a translation, so it is parsed once instead of on every refresh.
local originals_cache = {}

local pending_queue = {}
local pump_scheduled = false
local in_progress_batches = 0
local progress_cache = {}
local translated_cache = {}
-- Content-level dedup: the same source line repeated elsewhere in the file
-- (choruses, catchphrases) reuses the first translation instead of costing
-- another request.
local content_cache = {}
-- Guards against a second trigger while a translation is still running (the
-- queue would be rebuilt and every line requested twice)
local translating = false
-- Subtitle file the caches above currently belong to. Cleared on unload; a
-- manual script-message translate <other subtitle> switches it and resets them.
local cached_file = nil
-- Temporary .srt files extracted from embedded subtitle tracks; removed on
-- unload so they do not pile up in %TEMP%.
local embedded_temp_files = {}
local temp_subtitle_counter = 0
-- Remember which embedded track was used for a video, so a retranslate after
-- the generated .双语.ass takes over the selected track can pick the same one.
local last_embedded_track_by_base = {}
-- Remember which source (external file or embedded track) was last used for a
-- given output base, so retranslate picks the original source instead of the
-- first same-named file in a fixed format order.
local last_source_by_base = {}
-- Timer scheduled by file-loaded for auto_translate.
local auto_translate_timer = nil
-- Exposed to mpv/dyn_menu so the "开/关 自动翻译（AI）" menu item can show
-- its checked state (input.conf reads this user-data property).
local AUTO_TRANSLATE_PROPERTY = "user-data/sub_translate_ai/auto_translate"
local function publish_auto_translate()
    mp.set_property_native(AUTO_TRANSLATE_PROPERTY, o.auto_translate == true)
end
publish_auto_translate()
-- Exposed to mpv/dyn_menu so the "开/关 自动启动本地模型服务（AI）" menu
-- item can show its checked state.
local AUTO_START_SERVICE_PROPERTY = "user-data/sub_translate_ai/auto_start_service"
local function publish_auto_start_service()
    mp.set_property_native(AUTO_START_SERVICE_PROPERTY, o.auto_start_service == true)
end
publish_auto_start_service()
-- Cancel handles of the requests currently in flight, aborted when a file is
-- unloaded so a late callback cannot touch a new file's state
local active_cancels = {}
-- Bumped on every unload. Callbacks and timers scheduled by a translation must
-- not touch the state of the run that comes after them: an aborted request
-- would otherwise revive the old run, keep translating the old file and add
-- its .ass to whatever is loaded next.
local run_epoch = 0
-- Set by translate_and_write while a run is active: re-sorts the pending
-- queue around the new playback position and pumps. Cleared on unload.
local seek_pump = nil
local function is_protocol(path)
    return type(path) == 'string' and (path:find('^%a[%w.+-]-://') ~= nil or path:find('^%a[%w.+-]-:%?') ~= nil)
end

-- Drop ASS override tags and HTML tags: they carry no meaning for a
-- translation and the model may start imitating them.
local function strip_tags(text)
    return (text or ""):gsub("{[^{}]-}", ""):gsub("<[^<>]->", "")
end

-- Lines that carry nothing to translate: music notes, ellipsis, bare numbers,
-- and the fullwidth/CJK punctuation & symbols a subtitle line can consist of.
-- Kept as whole strings, never inside a Lua character class: a multibyte
-- character in [] is matched byte by byte (see the note below).
local NOOP_MARKS = {
    "♪", "♫", "♬", "♩", "♭", "♮", "♯",
    "…", "‥", "—", "–", "•", "·",
    "。", "、", "，", "．", "；", "：", "？", "！", "～", "〜", "・",
    "“", "”", "‘", "’", "（", "）", "【", "】", "《", "》", "〈", "〉",
    "「", "」", "『", "』", "［", "］", "｛", "｝", "＿", "－", "＃", "＠", "＆", "＊",
    "→", "←", "↑", "↓", "★", "☆", "♥", "♡",
}
local function is_noop_text(text)
    local stripped = strip_tags(text):gsub("[%s%p]", ""):gsub("[%d]", "")
    for _, mark in ipairs(NOOP_MARKS) do
        stripped = stripped:gsub(mark, "")
    end
    return stripped == ""
end

-- Does the text contain CJK characters? Used to tell "already translated"
-- (identical output is fine) from "the model just echoed the input".
local function has_cjk(text)
    return text:find("[\228-\233][\128-\191]") ~= nil
end

-- The fullwidth bar is a plain 3-byte string, never a member of a Lua
-- character class: [|｜] would also match the 0xBD byte inside common Chinese
-- characters such as "你", slicing lines mid-UTF-8.
local FULLWIDTH_BAR = "｜"
local CN_COMMA = "、"

local function find_bar(text)
    local pos = text:find("|", 1, true)
    if pos then return pos, 1 end
    pos = text:find(FULLWIDTH_BAR, 1, true)
    if pos then return pos, #FULLWIDTH_BAR end
    return nil
end

-- Recognise "1 |", "1.", "1)", "[1]", "1:", "1、" and the fullwidth bar.
local function line_number(line)
    line = line:gsub(FULLWIDTH_BAR, "|")
    local num = line:match("^%s*%[%s*(%d+)%s*%]%s*|%s*")
        or line:match("^%s*(%d+)%s*|%s*")
    if num then return num end
    num = line:match("^%s*%[%s*(%d+)%s*%]%s*[%.%)%:]?%s*")
    if num then return num end
    return line:match("^%s*(%d+)%s*[%.%)%:]%s+")
        or line:match("^%s*(%d+)%s*%)%s*")
        or line:match("^%s*(%d+)%s*" .. CN_COMMA .. "%s*")
end

-- Remove the "<number><separator>" prefix line_number() recognised. Every
-- recognised spelling is covered: "[1] ", "[1]. ", "1. ", "1) ", "1)text",
-- "1: ", "1、", "1 | " and the fullwidth bar variants.
local function strip_number_prefix(s, num)
    local text = s
    local bracket = text:gsub("^%s*%[%s*" .. num .. "%s*%]", "", 1)
    if bracket ~= text then
        text = bracket
    else
        text = text:gsub("^%s*" .. num, "", 1)
    end
    text = text:gsub("^%s*[%.%)%:]%s*", "", 1)
    text = text:gsub("^%s+", "", 1)
    if text:sub(1, #CN_COMMA) == CN_COMMA then
        return trim(text:sub(#CN_COMMA + 1))
    end
    local bar, bar_len = find_bar(text)
    if bar == 1 then
        return trim(text:sub(1 + bar_len))
    end
    return trim(text)
end

-- Strip a preamble a small model may prepend despite the prompt:
-- "以下是翻译：", "Here is the translation:", etc. Runs after the "N | "
-- prefix is removed, so "1 | 以下是翻译：早上好" comes out as "早上好".
local OUTPUT_PREAMBLE_PREFIXES = {
    "here is the translation:", "here's the translation:",
    "here is the translated text:", "here is the translated subtitle:",
    "here is your translation:", "translation:",
    "翻译：", "翻译:", "译文：", "译文:",
    "以下是翻译：", "以下是翻译:", "以下是译文：", "以下是译文:",
}
local function strip_output_preamble(text)
    local t = trim(text or "")
    local changed = true
    while changed do
        changed = false
        local lower = t:lower()
        for _, prefix in ipairs(OUTPUT_PREAMBLE_PREFIXES) do
            if #t >= #prefix and lower:sub(1, #prefix) == prefix then
                t = trim(t:sub(#prefix + 1))
                changed = true
                break
            end
        end
    end
    return t
end

local function sanitize_output_line(line)
    local s = trim(line or "")
    s = s:gsub("^[-*>#%s]+", ""):gsub("^[\"'`]+", "")
    local num = line_number(s)
    if not num then return nil, nil end

    local text = strip_number_prefix(s, num)
    -- "1 | 1 | text" -- some models repeat the number; strip it once more
    if line_number(text) == num then
        text = strip_number_prefix(text, num)
    end

    text = strip_output_preamble(text)
    if text == "" then return nil, nil end
    return num, text
end

-- Whole-string patterns only: a multibyte character inside a Lua character
-- class [] is treated as its raw bytes, which silently cuts UTF-8 text in
-- half ("。，" matching the 0x80 byte inside "”").
local CLOSING_MARKS = { '%"', "%'", '”', '’', '」', '』',
                        '）', '】', '》', '%)', '%]' }
-- Nothing of these can end a spoken line: a subtitle is cut off by the next
-- cut, so a line that trails off into one of them just looks broken. Both the
-- Chinese and the ASCII spelling are listed.
local TRIM_MARKS    = { '。', '．', '｡', '%.',                  -- .
                        '，', ',', '、',                        -- ,
                        '；', '%;', '：', ':',                  -- ; :
                        '·', '・' }                             -- middot
-- Trailing blanks: the ASCII ones, the CJK full width space and the
-- non-breaking space. Lua's %s only knows the ASCII ones.
local SPACE_MARKS   = { '[ \t]', '　', '\194\160' }
-- ... / ! / ? say something: an unfinished sentence, a shout, a question. A
-- trailing "~" / "～" is a drawn out vowel. Never removed.
local KEPT_MARKS    = { '%.%.%.', '%.%.', '…', '%!', '%?', '！', '？',
                        '~', '～' }

local function ends_with_any(s, marks)
    for _, m in ipairs(marks) do
        if s:find(m .. "[ \t]*$") then return true end
    end
    return false
end

-- Right trim that also knows the CJK full width space and the nbsp
local function rstrip(s)
    local changed = true
    while changed do
        changed = false
        for _, m in ipairs(SPACE_MARKS) do
            local stripped = s:match("^(.-)" .. m .. "$")
            if stripped and stripped ~= "" then
                s, changed = stripped, true
            end
        end
    end
    return s
end

-- Peel the trailing closing marks off so the punctuation hiding behind them
-- can be examined ("他说：“走吧。”" -> "他说：“走吧。", "”"). More than one can
-- stack up ("。”）"), so it keeps peeling until there is none left.
local function split_closing(s)
    local body, closing = s, ""
    local changed = true
    while changed do
        changed = false
        body = rstrip(body)
        for _, m in ipairs(CLOSING_MARKS) do
            local stripped = body:match("^(.-)" .. m .. "$")
            if stripped and stripped ~= "" then
                closing = m:gsub("^%%", "") .. closing
                body, changed = stripped, true
                break
            end
        end
    end
    return body, (closing ~= "" and closing or nil)
end

-- Clean up the punctuation a line ends with. The model ignores the "no full
-- stop" instruction in the prompt (measured on hy-mt2-7b) and ends nearly
-- every line with "。", and it is not unusual for it to trail off into a
-- comma, a colon or a semicolon either -- usually a sign that it merged two
-- source lines. Those are dropped from the end; "..." / "…" / "!" / "?" / "~"
-- are kept, they are part of how the line is spoken.
local function trim_trailing_punctuation(text)
    if not text or o.strip_trailing_punctuation == false then return text end
    local s = rstrip(text)
    if s == "" then return s end

    local body, closing = split_closing(s)

    local changed = true
    while changed do
        changed = false
        body = rstrip(body)
        if body == "" or ends_with_any(body, KEPT_MARKS) then break end
        for _, m in ipairs(TRIM_MARKS) do
            -- Only ASCII blanks here: a multibyte char inside [] would be
            -- split into raw bytes; the CJK space is handled by rstrip().
            local stripped = body:match("^(.-)" .. m .. "[ \t]*$")
            -- Keep a lone "。": blanking the line would lose the subtitle
            if stripped and stripped ~= "" then
                body, changed = stripped, true
                break
            end
        end
    end
    if closing then return body .. closing:gsub("^%%", "") end
    return body
end

local function file_exists(path)
    if path then
        local meta = utils.file_info(path)
        return meta and meta.is_file
    end
    return false
end

-- Optional subtitle prefilter, read from scripts/sub_translate_AI-filter.txt.
-- Rules use the same text format as the PotPlayer AI Translator plugin:
--   contains=xxx   删除行内所有 xxx
--   exact=xxx      整行等于 xxx 时跳过翻译
--   word=xxx       仅删除独立的 ASCII 单词 xxx
--   regex=xxx      按 Lua 模式删除匹配片段（注意是 Lua patterns，不是 PCRE）
-- Lines starting with # and blank lines are ignored. 规则区分大小写。The file
-- is reloaded for every new translation run (including retranslate).
local SUBTITLE_FILTER_FILE = "~~/scripts/sub_translate_AI-filter.txt"
local subtitle_filters = { contains = {}, exact = {}, word = {}, regex = {} }

local function is_word_boundary(ch)
    if ch == "" then return true end
    -- CJK 字符/全角符号也是词边界，否则 "BGM" 夹在【BGM】或中文中间时 word= 规则不生效
    if ch:byte() >= 128 then return true end
    return (" \t\r\n.,!?;:()[]{}<>/\\\"'`~@#$%^&*+=|-"):find(ch, 1, true) ~= nil
end

local function remove_plain_all(text, rule)
    local first = text:find(rule, 1, true)
    if not first then return text, false end
    local parts, pos = {}, 1
    while true do
        local s, e = text:find(rule, pos, true)
        if not s then
            parts[#parts + 1] = text:sub(pos)
            break
        end
        parts[#parts + 1] = text:sub(pos, s - 1)
        pos = e + 1
    end
    return table.concat(parts), true
end

local function remove_whole_word(text, rule)
    local changed = false
    local start = 1
    while start <= #text do
        local s, e = text:find(rule, start, true)
        if not s then break end
        local before = s > 1 and text:sub(s - 1, s - 1) or ""
        local after = e < #text and text:sub(e + 1, e + 1) or ""
        if is_word_boundary(before) and is_word_boundary(after) then
            text = text:sub(1, s - 1) .. text:sub(e + 1)
            start = s
            changed = true
        else
            start = s + 1
        end
    end
    return text, changed
end

local function load_subtitle_filters()
    subtitle_filters = { contains = {}, exact = {}, word = {}, regex = {} }
    local path = mp.command_native({ "expand-path", SUBTITLE_FILTER_FILE })
    if type(path) ~= "string" or path == "" then return end
    local file = io.open(path, "rb")
    if not file then
        msg.debug("No subtitle filter file at " .. path)
        return
    end
    local data = file:read("*a") or ""
    file:close()
    if #data > 262144 then
        msg.warn("Subtitle filter file exceeds 256 KiB; ignoring: " .. path)
        return
    end
    if data:sub(1, 3) == "\239\187\191" then data = data:sub(4) end
    data = data:gsub("\r\n", "\n"):gsub("\r", "\n")
    local counts = { contains = 0, exact = 0, word = 0, regex = 0 }
    for line in data:gmatch("[^\n]+") do
        if line:sub(1, 1) ~= "#" then
            for _, kind in ipairs({ "contains", "exact", "word", "regex" }) do
                local prefix = kind .. "="
                if line:sub(1, #prefix) == prefix then
                    local value = line:sub(#prefix + 1)
                    if value ~= "" then
                        table.insert(subtitle_filters[kind], value)
                        counts[kind] = counts[kind] + 1
                    end
                    break
                end
            end
        end
    end
    local total = counts.contains + counts.exact + counts.word + counts.regex
    if total > 0 then
        msg.info(string.format("Loaded subtitle filter rules: contains=%d exact=%d word=%d regex=%d",
            counts.contains, counts.exact, counts.word, counts.regex))
    end
end

-- Apply the optional filters to plain subtitle text. Returns "" when the whole
-- line should be skipped; otherwise returns the cleaned text to send to the API.
local function apply_subtitle_filters(text)
    if not text or text == "" then return text end
    local trimmed = trim(text)
    for _, rule in ipairs(subtitle_filters.exact) do
        if rule ~= "" and trimmed == rule then return "" end
    end
    local changed = false
    for _, rule in ipairs(subtitle_filters.word) do
        if rule ~= "" then
            local updated, hit = remove_whole_word(text, rule)
            if hit then text, changed = updated, true end
        end
    end
    for _, rule in ipairs(subtitle_filters.contains) do
        if rule ~= "" then
            local updated, hit = remove_plain_all(text, rule)
            if hit then text, changed = updated, true end
        end
    end
    for _, rule in ipairs(subtitle_filters.regex) do
        if rule ~= "" then
            local ok, res, count = pcall(string.gsub, text, rule, "")
            if ok and count and count > 0 and res ~= text then
                text, changed = res, true
            elseif not ok then
                msg.warn("Invalid subtitle filter regex (Lua pattern): " .. rule)
            end
        end
    end
    if changed then return trim(text) end
    return text
end

-- Supported external subtitle formats. Matching is case-insensitive.
local SUPPORTED_SUBTITLE_EXTS = {
    srt = true,
    vtt = true,
    ass = true,
    ssa = true,
}

local function subtitle_ext(path)
    if type(path) ~= "string" then return nil end
    local ext = path:match("%.([%a]+)$")
    if not ext then return nil end
    ext = ext:lower()
    if SUPPORTED_SUBTITLE_EXTS[ext] then return ext end
    return nil
end

-- Replace the last filename extension with another suffix. Accepts subtitle
-- paths and video paths (mkv/mp4/...) because embedded subtitles write their
-- output next to the video file.
local function path_with_suffix(path, suffix)
    if type(path) ~= "string" then return nil end
    local base = path:match("^(.*)%.[%w]+$")
    if not base or base == "" then return nil end
    return base .. suffix
end

-- True for the two files this script writes next to the source/video.
local function is_generated_output(path)
    if type(path) ~= "string" then return false end
    local lower = path:lower()
    return lower:match("%.译文%.srt$") ~= nil or lower:match("%.双语%.ass$") ~= nil
end

local function output_base_of_generated(path)
    if type(path) ~= "string" then return nil end
    local lower = path:lower()
    if lower:match("%.双语%.ass$") then
        return path:sub(1, #path - #BILINGUAL_SUFFIX)
    elseif lower:match("%.译文%.srt$") then
        return path:sub(1, #path - #TRANSLATED_SUFFIX)
    end
    return nil
end

-- Punctuation / quote / blank normalisation for the "already translated?"
-- comparison below. File scope, not nested inside is_text_identical: that one
-- runs once per translated line on every .ass refresh, and a closure created
-- per call is pure garbage churn.
local function normalize_text(text)
    text = text:gsub("，", ",")
              :gsub("。", ".")
              :gsub("！", "!")
              :gsub("？", "?")
              :gsub("；", ";")
              :gsub("：", ":")
              :gsub("“", "\"")
              :gsub("”", "\"")
              :gsub("‘", "'")
              :gsub("’", "'")
              :gsub("（", "(")
              :gsub("）", ")")
              :gsub("【", "[")
              :gsub("】", "]")
              :gsub("《", "<")
              :gsub("》", ">")
              :gsub("、", "/")
              :gsub("～", "~")

    text = text:gsub("[%p%s]", "")
    text = text:lower()
    return text
end

local function is_text_identical(text1, text2)
    -- Two cheap rejections before the seventeen gsubs below, which run once per
    -- subtitle on every .ass refresh. The normalisation only touches
    -- punctuation, blanks and case, so a CJK character on one side and none on
    -- the other can never come out equal -- and that is the ordinary "English in
    -- Chinese out" case, normalised for nothing.
    if text1 == text2 then return true end
    if has_cjk(text1) ~= has_cjk(text2) then return false end

    return normalize_text(text1) == normalize_text(text2)
end

local function format_time(time_str)
    if type(time_str) ~= "string" then return time_str end
    local h, m, s, frac = nil, nil, nil, nil
    -- SRT/VTT use "," or ".", ASS uses "." with centiseconds. Accept ":" as
    -- well for the malformed files seen in the wild, and normalise any
    -- fractional digit count to milliseconds instead of assuming 3 digits.
    if time_str:match("^%d+:%d+:%d+[%.,:]%d+$") then
        h, m, s, frac = time_str:match("(%d+):(%d+):(%d+)[%.,:](%d+)")
    elseif time_str:match("^%d+:%d+[%.,:]%d+$") then
        h = 0
        m, s, frac = time_str:match("(%d+):(%d+)[%.,:](%d+)")
    else
        return time_str
    end

    h, m, s = tonumber(h), tonumber(m), tonumber(s)
    local ms = tonumber(frac) or 0
    local n = #frac
    if n == 1 then
        ms = ms * 100
    elseif n == 2 then
        ms = ms * 10
    elseif n > 3 then
        ms = math.floor(ms / (10 ^ (n - 3)))
    end
    return string.format("%02d:%02d:%02d,%03d", h, m, s, ms)
end

-- Build one subtitle entry in the shape the rest of the script expects:
-- a canonical SRT timestamp key plus ASS centisecond start/end times.
local function make_subtitle_entry(index, start_raw, end_raw, text)
    local start_canon = format_time(start_raw)
    local end_canon = format_time(end_raw)
    return {
        index = index,
        timestamp = start_canon .. " --> " .. end_canon,
        start_time = start_canon:gsub(",", "."):sub(1, -2),
        end_time = end_canon:gsub(",", "."):sub(1, -2),
        text = text,
    }
end

-- A whole "start --> end" line: one or two digit hours, seconds optional,
-- "," / "." / ":" before the milliseconds, blanks around the arrow optional.
-- Shared by the parser and normalize_timestamp; it used to be spelled
-- out three times, and the copies did not accept the same lines (one copy
-- demanded a blank on each side of the arrow, the others did not).
local TIMESTAMP_LINE = "^%s*(%d+:%d+:?%d*[%.,:]%d+)%s*%-%-%>%s*(%d+:%d+:?%d*[%.,:]%d+)%s*$"

local function timestamp_to_seconds(timestamp)
    local h, m, s, ms = timestamp:match("(%d+):(%d+):(%d+)[,%.:](%d+)")
    if not (h and m and s and ms) then return 0 end
    return tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(s) + tonumber(ms) / 1000
end

-- Bring any "start --> end" string to one canonical form, so that timestamps
-- coming from the original file, from the model output and from the cached
-- .译文.srt all end up using the same key.
local function normalize_timestamp(timestamp)
    if type(timestamp) ~= "string" then return timestamp end
    local start_time, end_time = timestamp:match(TIMESTAMP_LINE)
    if start_time and end_time then
        return format_time(start_time) .. " --> " .. format_time(end_time)
    end
    return timestamp
end

-- Give every subtitle entry a unique cache key. The timestamp alone is not
-- enough: ASS files can contain two Dialogue lines with the exact same
-- start/end times, and both need separate translations. Append the occurrence
-- number of that timestamp inside the file (1, 2, ...).
local function build_entry_keys(subtitles)
    local keys = {}
    local counts = {}
    for i, sub in ipairs(subtitles or {}) do
        local base = sub.timestamp and normalize_timestamp(sub.timestamp) or nil
        if base then
            local occ = (counts[base] or 0) + 1
            counts[base] = occ
            keys[i] = base .. "#" .. occ
        end
    end
    return keys
end

-- Normalise a path for comparison (separators and case).
local function norm_path(p)
    if not p then return nil end
    return p:gsub("\\", "/"):lower()
end

local function check_sub(sub_file)
    local tracks = mp.get_property_native("track-list") or {}
    local wanted = norm_path(sub_file)
    local _, sub_title = utils.split_path(sub_file)
    for _, track in ipairs(tracks) do
        if track["type"] == "sub" then
            local external_filename = track["external-filename"]
            if external_filename then
                -- Compare the full path first: another directory can hold a
                -- sub with the same basename, and that is a different track.
                if wanted and norm_path(external_filename) == wanted then
                    return true, track["id"]
                end
            else
                -- Embedded track: no file path to compare, fall back to title.
                if track["title"] == sub_title then
                    return true, track["id"]
                end
            end
        end
    end
    return false, nil
end

-- Track id of the bilingual .ass currently loaded, per file.
local ass_track_id = {}

-- Put a freshly written .ass on screen without dropping the subtitle for a
-- frame. sub-reload tears the track down and builds it again, and the gap in
-- between is exactly what shows up as the subtitle blinking once per refresh.
-- Adding a second track from the same file and removing the old one afterwards
-- reverses the order: mpv has already parsed and selected the new track before
-- the old one goes away, so something is on screen the whole time.
-- (Measured: sub-add returns with the new track already in track-list and
-- selected; sub-remove of the previous id leaves the sid where it is.)

-- Which file a track id belongs to. Comparing file names instead of ids
-- matters when the same file is loaded twice: check_sub() only ever returns
-- the first match, which is not necessarily the one on screen.
local function file_of_track(id)
    if not id then return nil end
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track["type"] == "sub" and track["id"] == id then
            return track["external-filename"]
        end
    end
    return nil
end

local function append_sub(sub_file, source_file, source_track_id)
    local prev_sid = mp.get_property("sid")
    local old_id = ass_track_id[sub_file]
    local prev_file = norm_path(file_of_track(tonumber(prev_sid)))

    -- The .双语.ass may already be loaded from an earlier session (mpv's
    -- sub-auto), so there is no ass_track_id entry yet. Find that existing
    -- track by path so the refreshed copy can replace it instead of leaving a
    -- duplicate behind.
    if not old_id then
        local wanted = norm_path(sub_file)
        for _, track in ipairs(mp.get_property_native("track-list") or {}) do
            if track.type == "sub" and track["external-filename"]
                and norm_path(track["external-filename"]) == wanted then
                old_id = track.id
                break
            end
        end
    end

    mp.commandv("sub-add", sub_file)
    local new_id = mp.get_property_number("sid")
    if not new_id then return end

    -- Keep the new track selected when: nothing was selected before, the
    -- bilingual .ass was already on screen (a refresh), the track on screen
    -- was the very subtitle being translated (external or embedded), or it
    -- was the generated .ass itself. Any other track the user picked is
    -- left alone: a plain sub-add would steal the selection from it.
    local keep_new = not prev_sid or prev_sid == "no"
        or tonumber(prev_sid) == new_id
        or tonumber(prev_sid) == old_id
        or (prev_file and prev_file == norm_path(source_file))
        or (prev_file and prev_file == norm_path(sub_file))
        or (source_track_id and tonumber(prev_sid) == source_track_id)
    if not keep_new then
        mp.set_property("sid", prev_sid)
    end

    if not old_id then
        ass_track_id[sub_file] = new_id
        msg.debug(string.format("ass track added: id=%s (kept=%s)",
            tostring(new_id), tostring(keep_new)))
        return
    end
    if new_id == old_id then
        -- The add did not produce a second track: keep what is on screen
        return
    end

    mp.commandv("sub-remove", old_id)
    ass_track_id[sub_file] = new_id
    msg.debug(string.format("ass track swapped: %s -> %s (kept=%s)",
        tostring(old_id), tostring(new_id), tostring(keep_new)))
end

-- Add a track only if it is not loaded yet, without touching the selection.
-- Used for the plain translated .srt: it is written to while translating, and
-- reloading it would keep stealing the selection from the bilingual .ass.
local function add_sub_once(sub_file)
    local sub = check_sub(sub_file)
    if not sub then
        mp.commandv('sub-add', sub_file, 'auto')
    end
end

-- Replace a file in one step. mpv reads the .ass while it is being rewritten;
-- a half written file makes the subtitle track come up empty until the next
-- refresh, which looks like the subtitle blinking out for a moment.
local function write_file_atomic(path, content)
    local tmp = path .. ".tmp"
    local file = io.open(tmp, "w")
    if not file then return false end
    file:write(content)
    file:close()
    os.remove(path)
    if os.rename(tmp, path) then return true end
    -- Rename refused (file still open elsewhere): fall back to an in-place
    -- write rather than losing the update.
    file = io.open(path, "w")
    if not file then
        os.remove(tmp)
        return false
    end
    file:write(content)
    file:close()
    os.remove(tmp)
    return true
end

-- Parse an .srt file into entries: the raw timestamp line (the translation
-- cache key) plus start/end times in the .ass spelling, and the text. One
-- parser serves the source file, the cached .译文.srt and the bilingual
-- .ass generation -- the two parsers that used to share this work disagreed
-- on entries without a trailing blank line, and every fix had to be made
-- twice. Entries without a timestamp are kept but carry nil times; callers
-- that need times must check for them.
local function parse_srt(file_path)
    local file = io.open(file_path, "r")
    if not file then
        msg.error("Unable to open file: " .. file_path)
        return nil
    end

    local subtitles = {}
    local index, timestamp, start_time, end_time, text
    -- One place for "this entry is finished": the blank line after an entry,
    -- the next index line and the end of the file all mean the same thing.
    -- Only the blank line used to be handled, so a file whose last entry has
    -- no trailing blank line lost it.
    local function flush()
        if text then
            table.insert(subtitles, {
                index = index, timestamp = timestamp,
                start_time = start_time, end_time = end_time,
                text = text,
            })
        end
        index, timestamp, start_time, end_time, text = nil, nil, nil, nil, nil
    end

    local first_line = true
    for line in file:lines() do
        line = line:gsub("[\r\n]+", "")
        -- A UTF-8 BOM sits in front of the first index line; left in place it
        -- turns "1" into "\239\187\1911", which matches neither a number nor
        -- an empty line, so the BOM and index end up glued to the first
        -- subtitle text.
        if first_line then
            first_line = false
            line = line:gsub("^\239\187\191", "")
        end
        local ts_start, ts_end = line:match(TIMESTAMP_LINE)
        -- A numeric line is an index only before the timestamp of an entry:
        -- once inside an entry a number is subtitle text ("42") and treating
        -- it as an index would drop that entry.
        if line:match("^%d+$") and not timestamp and not text then
            flush()
            index = tonumber(line)
        elseif ts_start then
            timestamp = line
            -- Normalise to "HH:MM:SS.cc". Check and extraction are the same
            -- pattern now, so a line that passes the check can no longer come
            -- out with a nil field and crash the gsub right after it.
            start_time = format_time(ts_start):gsub(",", "."):sub(1, -2)
            end_time = format_time(ts_end):gsub(",", "."):sub(1, -2)
        elseif line ~= "" then
            text = (text and text .. "\n" or "") .. line
        else
            flush()
        end
    end
    flush()
    file:close()
    return subtitles
end

-- WebVTT cue timing: [HH:]MM:SS.mmm --> [HH:]MM:SS.mmm [settings...].
-- Returns raw timestamps suitable for format_time(), or nil when the line
-- is not a cue timing line (a subtitle payload may itself contain "-->") .
local function vtt_timing(line)
    local long = "(%d+:%d+:%d+[%.,]%d+)"
    local short = "(%d+:%d+[%.,]%d+)"
    local s, e = line:match("^%s*" .. long .. "%s*%-%-%>%s*" .. long)
    if s then return s, e end
    s, e = line:match("^%s*" .. long .. "%s*%-%-%>%s*" .. short)
    if s then return s, e end
    s, e = line:match("^%s*" .. short .. "%s*%-%-%>%s*" .. long)
    if s then return s, e end
    return line:match("^%s*" .. short .. "%s*%-%-%>%s*" .. short)
end

local function decode_vtt_entities(text)
    return (text:gsub("&nbsp;", " ")
                :gsub("&lrm;", ""):gsub("&rlm;", "")
                :gsub("&quot;", '"'):gsub("&apos;", "'")
                :gsub("&lt;", "<"):gsub("&gt;", ">")
                :gsub("&amp;", "&"))
end

-- Parse WebVTT into the same entry shape as parse_srt(): headers, NOTE,
-- STYLE and REGION blocks are skipped; cue identifiers and settings are
-- ignored; HTML/WebVTT tags and common entities are cleaned from the payload.
local function parse_vtt(file_path)
    local file = io.open(file_path, "r")
    if not file then
        msg.error("Unable to open file: " .. file_path)
        return nil
    end
    local subtitles = {}
    local current = nil
    local skip_block = false

    local function flush()
        if current then
            local text = table.concat(current.lines, "\n")
            text = strip_tags(text)
            text = decode_vtt_entities(text)
            text = trim(text)
            if text ~= "" then
                subtitles[#subtitles + 1] = make_subtitle_entry(
                    #subtitles + 1, current.start, current.finish, text)
            end
        end
        current = nil
    end

    local first_line = true
    for line in file:lines() do
        line = line:gsub("[\r\n]+$", "")
        if first_line then
            first_line = false
            line = line:gsub("^\239\187\191", "")
        end
        local trimmed = trim(line)
        if trimmed == "" then
            flush()
            skip_block = false
        elseif trimmed:match("^WEBVTT") then
            flush()
            skip_block = true
        elseif trimmed == "STYLE" or trimmed == "REGION"
            or trimmed == "NOTE" or trimmed:match("^NOTE%s") then
            flush()
            skip_block = true
        elseif not skip_block and trimmed:find("-->", 1, true) then
            local start_raw, end_raw = vtt_timing(trimmed)
            if start_raw and end_raw then
                flush()
                current = { start = start_raw, finish = end_raw, lines = {} }
            elseif current then
                table.insert(current.lines, line)
            end
        elseif current then
            table.insert(current.lines, line)
        end
    end
    flush()
    file:close()
    return subtitles
end

-- Standard ASS/SSA event columns. SSA uses "Marked" instead of "Layer", but
-- the Start/End/Text positions are the same; a Format: line overrides this.
local DEFAULT_ASS_EVENT_FIELDS = {
    "layer", "start", "end", "style", "name",
    "marginl", "marginr", "marginv", "effect", "text",
}

local function split_ass_fields(rest, count)
    local values = {}
    local tail = rest
    for i = 1, count - 1 do
        local value, next_tail = tail:match("^([^,]*),(.*)$")
        if not value then return nil end
        values[i] = value
        tail = next_tail
    end
    values[count] = tail
    return values
end

-- Parse ASS/SSA [Events] Dialogue lines. Styling and positioning are dropped;
-- the text is cleaned of override blocks and \N/\n/\h escapes so it can go
-- through the same translation and bilingual ASS pipeline as SRT/VTT.
local function parse_ass(file_path)
    local file = io.open(file_path, "r")
    if not file then
        msg.error("Unable to open file: " .. file_path)
        return nil
    end
    local subtitles = {}
    local section = ""
    local event_fields = DEFAULT_ASS_EVENT_FIELDS
    local event_index = {}

    local function reset_event_fields(names)
        event_fields = names
        event_index = {}
        for i, name in ipairs(event_fields) do
            event_index[name] = i
        end
    end
    reset_event_fields(DEFAULT_ASS_EVENT_FIELDS)

    local function clean_ass_text(text)
        text = strip_tags(text or "")
        text = text:gsub("\\[Nn]", "\n"):gsub("\\h", " ")
        return trim(text)
    end

    local first_line = true
    for line in file:lines() do
        line = line:gsub("[\r\n]+$", "")
        if first_line then
            first_line = false
            line = line:gsub("^\239\187\191", "")
        end
        local trimmed = trim(line)
        if trimmed:match("^%[.-%]%s*$") then
            section = trimmed:lower()
            if section == "[events]" then
                reset_event_fields(DEFAULT_ASS_EVENT_FIELDS)
            end
        elseif section == "[events]" then
            local lower = trimmed:lower()
            if lower:match("^format%s*:") then
                local fmt_rest = trimmed:match("^.-:(.*)$")
                local names = {}
                for item in ((fmt_rest or "") .. ","):gmatch("([^,]*),") do
                    local name = trim(item):lower()
                    if name ~= "" then names[#names + 1] = name end
                end
                if #names >= 2 then reset_event_fields(names) end
            elseif lower:match("^dialogue%s*:") then
                local dialogue_rest = trimmed:match("^.-:(.*)$")
                local start_idx = event_index.start
                local end_idx = event_index["end"]
                local text_idx = event_index.text
                if dialogue_rest and start_idx and end_idx and text_idx then
                    local values = split_ass_fields(dialogue_rest, #event_fields)
                    local start_raw = values and trim(values[start_idx])
                    local end_raw = values and trim(values[end_idx])
                    local text = values and clean_ass_text(values[text_idx])
                    if start_raw and end_raw
                        and start_raw:match("^%d+:%d+:%d+[%.,:]%d+$")
                        and end_raw:match("^%d+:%d+:%d+[%.,:]%d+$")
                        and text and text ~= "" then
                        subtitles[#subtitles + 1] = make_subtitle_entry(
                            #subtitles + 1, start_raw, end_raw, text)
                    end
                end
            end
        end
    end
    file:close()
    return subtitles
end

local function parse_subtitle(file_path)
    local ext = subtitle_ext(file_path)
    if ext == "srt" then
        return parse_srt(file_path)
    elseif ext == "vtt" then
        return parse_vtt(file_path)
    elseif ext == "ass" or ext == "ssa" then
        return parse_ass(file_path)
    end
    msg.error("Unsupported subtitle format: " .. tostring(file_path))
    return nil
end

-- Generating ASS subtitles files
-- subtitles_file is what gets parsed (external subtitle or extracted temp
-- .srt); base_file is what output names are derived from (same as source for
-- external subtitles, the video path for embedded subtitles).
local function generate_ass(subtitles_file, base_file, source_track_id)
    base_file = base_file or subtitles_file
    local translated_file = path_with_suffix(base_file, TRANSLATED_SUFFIX)
    local merge_file = path_with_suffix(base_file, BILINGUAL_SUFFIX)
    -- Refuse to write anything when the source path is not a supported
    -- subtitle: using it as the output path would overwrite the source file.
    if not translated_file or not merge_file then return end

    if not file_exists(subtitles_file) then return end
    -- The source file never changes during a translation, so parse it once and
    -- keep it: this function runs again on every refresh.
    local originals = originals_cache[subtitles_file]
    if not originals then
        originals = parse_subtitle(subtitles_file)
        originals_cache[subtitles_file] = originals
    end
    if not originals or #originals == 0 then return end
    local original_keys = build_entry_keys(originals)

    -- Look translations up by the same occurrence-aware key the translation
    -- pipeline uses, so simultaneous lines with identical timestamps keep
    -- their own translations instead of overwriting each other.
    local trans_map = {}
    if next(translated_cache) ~= nil then
        for key, text in pairs(translated_cache) do
            if text ~= "" then
                trans_map[key] = text
            end
        end
    elseif file_exists(translated_file) then
        local translated = parse_srt(translated_file)
        if translated then
            local seen = {}
            for _, t in ipairs(translated) do
                local base = t.timestamp and normalize_timestamp(t.timestamp) or nil
                if base and t.text and t.text ~= "" then
                    local occ = (seen[base] or 0) + 1
                    seen[base] = occ
                    local key
                    local idx = tonumber(t.index)
                    if idx and originals[idx] and original_keys[idx]
                        and normalize_timestamp(originals[idx].timestamp) == base then
                        key = original_keys[idx]
                    else
                        key = base .. "#" .. occ
                    end
                    trans_map[key] = trim_trailing_punctuation(t.text)
                end
            end
        end
    end

    local function to_ass_text(s)
        return (s or ""):gsub("\r", ""):gsub("\n", "\\N")
    end
    local function style_line(name, size, colour)
        return string.format("Style: %s,%s,%d,%s,&HF0000000,&H00000000,&H32000000,0,0,0,0,100,100,0,0.00,1,2,1,2,5,5,%d,-1\n",
            name, o.font_name, size, colour, margin_v)
    end

    local out = {}
    out[#out + 1] = "[Script Info]\n"
    out[#out + 1] = "Title: Bilingual Subtitles\n"
    out[#out + 1] = "ScriptType: v4.00+\n"
    out[#out + 1] = "WrapStyle: 0\n"
    out[#out + 1] = "ScaledBorderAndShadow: yes\n"
    out[#out + 1] = "PlayResX: 1920\n"
    out[#out + 1] = "PlayResY: 1080\n"
    out[#out + 1] = "\n"
    out[#out + 1] = "[V4+ Styles]\n"
    out[#out + 1] = "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n"
    out[#out + 1] = style_line("Default", font_size, "&H00FFFFFF")
    -- A named style for the original line: cheaper to render and far easier to
    -- tune than repeating an inline override on all several hundred lines.
    out[#out + 1] = style_line("Original", orig_font_size, orig_colour)
    out[#out + 1] = "\n"
    out[#out + 1] = "[Events]\n"
    out[#out + 1] = "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"

    for i, sub in ipairs(originals) do
        -- Entries without a timestamp cannot be looked up or written
        if sub.start_time and sub.end_time then
            local original_text = to_ass_text(trim(strip_tags(sub.text)))

            if original_text ~= "" then
                local key = original_keys[i]
                local translate_text = key and trans_map[key]
                translate_text = translate_text and to_ass_text(trim(translate_text)) or ""

                if translate_text == "" or is_text_identical(translate_text, original_text) then
                    -- Not translated yet (or already in the target language): show the original
                    out[#out + 1] = string.format("Dialogue: 0,%s,%s,Default,,0,0,0,,%s\n",
                        sub.start_time, sub.end_time, translate_text ~= "" and translate_text or original_text)
                else
                    out[#out + 1] = string.format("Dialogue: 0,%s,%s,Default,,0,0,0,,%s\\N{\\rOriginal}%s\n",
                        sub.start_time, sub.end_time, translate_text, original_text)
                end
            end
        end
    end

    local content = table.concat(out)
    -- Rewriting an identical file would make mpv reload the subtitle track for
    -- nothing, which shows up as the subtitle blinking once per refresh.
    -- Comparing the two strings is what Lua does natively (a length check plus a
    -- memcmp); hashing the content byte by byte in a Lua loop over a several
    -- hundred kilobyte file costs far more than the comparison it avoids.
    if last_ass_content[merge_file] == content then return end

    if not write_file_atomic(merge_file, content) then
        msg.error("Unable to write file: " .. tostring(merge_file))
        return
    end
    last_ass_content[merge_file] = content
    -- Pass the subtitle being translated so the refresh can tell "the user is
    -- watching the source" (switch to the bilingual result) from "the user
    -- picked some other track" (leave it alone).
    append_sub(merge_file, subtitles_file, source_track_id)
end

-- Rebuild .译文.srt in source order once a run is done. Incremental appends
-- happen in batch-completion order (parallel batches finish out of order), and
-- cached lines make the running index disagree with the original numbering.
local function rewrite_translated_srt(path, subtitles, entry_keys)
    local out = {}
    local written = 0
    for i, sub in ipairs(subtitles) do
        local key = entry_keys[i]
        local text = key and translated_cache[key] or nil
        local ts = sub.timestamp and normalize_timestamp(sub.timestamp) or nil
        if key and ts and text and text ~= "" then
            written = written + 1
            -- Keep the source index: when duplicate timestamps exist, a
            -- partial file can still be matched back to the right occurrence
            -- instead of shifting every later duplicate by one.
            out[#out + 1] = tostring(i)
            out[#out + 1] = ts
            out[#out + 1] = text
            out[#out + 1] = ""
        end
    end
    if written == 0 then
        os.remove(path)
        return true
    end
    local content = table.concat(out, "\n") .. "\n"
    if not write_file_atomic(path, content) then
        msg.error("Unable to write file: " .. tostring(path))
        return false
    end
    return true
end

-- Sanity check on what the model sent back, before any of it is written to the
-- subtitle file. A small local model will happily drop lines, echo the input or
-- go off on a tangent; catching that here is much better than writing garbage.
-- It is pure (its own arguments plus has_cjk), so it sits at file scope and can
-- be exercised without a running mpv.
local function validate_batch(results, sources)
    if #results < #sources then
        return false, "missing lines"
    end
    -- A model that has fallen into a loop repeats the same line over and over
    -- and gives up varying the rest of the batch, so a repeat only reads as a
    -- loop once it takes up a third of the batch. An absolute count used to
    -- condemn any batch carrying four identical short lines ("Yes.", a name),
    -- which a film reaches easily -- and a condemned batch is retried and, once
    -- the retry passes are used up, reported as permanently untranslated.
    local repeat_cap = math.max(4, math.ceil(#sources / 3))
    -- Tiny "hot" batches (2~3 lines) can never reach repeat_cap, so a model
    -- that collapses all of them into the same line would slip through: check
    -- that separately. Only triggers when the source lines differ.
    local small_batch = #sources > 1 and #sources <= 3
    local first_out, all_same = nil, true
    local seen, echoed = {}, 0
    for i = 1, #sources do
        local t = results[i]
        if not t or t == "" then
            return false, "empty translation"
        end
        if #t > (#sources[i] * 6) + 60 then
            return false, "runaway output"
        end
        seen[t] = (seen[t] or 0) + 1
        if seen[t] >= repeat_cap then
            return false, "repeated output"
        end
        if small_batch then
            if i == 1 then
                first_out = t
            elseif t ~= first_out then
                all_same = false
            end
        end
        if t == sources[i] and not has_cjk(sources[i]) then
            echoed = echoed + 1
        end
    end
    if small_batch and all_same then
        local same_source = true
        for i = 2, #sources do
            if sources[i] ~= sources[1] then
                same_source = false
                break
            end
        end
        if not same_source then
            return false, "repeated output"
        end
    end
    if echoed == #sources and #sources > 1 then
        return false, "echoed the input"
    end
    return true
end

-------------Translation function----------------
-- Call the GPT API
local function call_gpt_api(subtitles, callback, temperature)
    msg.info("AI subtitle translation in progress")
    -- Keep the instructions strict: the less the model chats around the actual
    -- translation, the fewer tokens it has to generate, and the faster each
    -- request comes back.
    -- The lines are sent as "<number> | <text>" instead of carrying the full
    -- "HH:MM:SS,mmm --> HH:MM:SS,mmm" timestamp: the timestamp costs about 30
    -- extra tokens per line, once in the prompt and once again in the output.
    -- Dropping it roughly halves the token count (measured: 2.4~3x faster).
    -- Comprehensive prompt, merged from the best rules of all translation
    -- frontends in play (mpv batch protocol + PotPlayer ChatGPT/AI plugins):
    -- spoken-first phrasing, subtitle length, tone and term consistency, no
    -- softening, trailing-punctuation ban, no romanization. Numbered-line
    -- protocol unchanged -- it is what keeps mapping model output back to
    -- entries reliable.
    local prompt = string.format("You are a professional subtitle translator. " ..
    "Translate each line into natural, spoken %s -- the way native speakers actually talk, not a literal rendering. " ..
    "Rules: " ..
    "1. Calibrate intensity to the source: explicit or sexual source lines must be translated with " ..
    "direct, plainly sexual %s vocabulary -- never euphemized, never replaced with vague, clinical " ..
    "or textbook terms, and no cruder than the source. To pick each word, ask which form of the word " ..
    "appears in %s adult-video subtitles: use that one, never the form used in news reports or " ..
    "medical textbooks. If the source is mild or polite, keep the translation equally mild. " ..
    "2. Subtitle style: short enough to read in one glance. " ..
    "3. Preserve the speaker's tone, register, emotion and sentence-final particles; " ..
    "keep honorifics and forms of address consistent. " ..
    "4. Keep character names, place names and recurring terms consistent throughout. " ..
    "5. Never romanize; write %s script directly. " ..
    -- The example must use a concrete number. With the literal placeholder
    -- ("N | text") a small model -- most visibly on a 2~3 line batch, which is
    -- exactly what the hot split produces -- echoes the letter N as-is
    -- ("N | 谢谢您"), every number lookup then fails, the batch falls back to
    -- positional alignment and gets rejected the moment it returns one line
    -- short. Measured: 2 and 3 line batches 0/5 correct with "N", 5/5 with "1".
    "Format: input lines look like \"1 | text\" (a context section may precede them, marked as do-not-translate). " ..
    "Output exactly one line per input line, in order, keeping each \"1 | \" prefix unchanged; " ..
    "translate only the text after it. Never merge, split, renumber or add lines. " ..
    "No explanations, no notes, no blank lines.", o.translate, o.translate, o.translate, o.translate)

    -- The generic register rule stands on its own; the optional hint adds a
    -- scoped positive anchor for explicit lines only, never a global ban.
    if trim(o.explicit_vocab_hint) ~= "" then
        prompt = prompt ..
            " When a source line is itself explicit, prefer wording consistent with the register " ..
            "of this reference list: " ..
            trim(o.explicit_vocab_hint) ..
            ". Natural, fluent variation is welcome -- the list sets the register, it does not " ..
            "restrict word choice. Avoid clinical or textbook terms. Medical, documentary or " ..
            "otherwise non-sexual lines always use normal correct terminology."
    end

    local request_body = {
        messages = {
            {
                role = "system",
                content = prompt
            },
            {
                role = "user",
                content = subtitles
            }
        },
        model = o.api_mode,
        temperature = temperature or o.api_temperature
    }

    local request_json = utils.format_json(request_body)

    local command = {
        "curl", "-s", "-X", "POST", o.api_url,
        "-H", "Content-Type: application/json",
    }
    local api_key = effective_api_key()
    if api_key then
        table.insert(command, "-H")
        table.insert(command, "Authorization: Bearer " .. api_key)
    end
    table.insert(command, "-d")
    table.insert(command, request_json)

    if o.api_timeout and o.api_timeout > 0 then
        table.insert(command, "--max-time")
        table.insert(command, tostring(o.api_timeout))
    end

    local abort_signal
    abort_signal = mp.command_native_async({
        name = "subprocess",
        args = command,
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, result, error)
        -- mpv reports a failed or aborted subprocess as success == false with
        -- result == nil. Indexing result here used to throw inside the
        -- callback, which meant callback(nil) never ran: the batch stayed
        -- marked as "in translation" forever, in_progress_batches never came
        -- back down and the run hung below 100% with translating still true.
        if not success or not result or result.status ~= 0 then
            local detail = (result and result.stderr) or error or ""
            if detail == "" and result and result.stdout and result.stdout ~= "" then
                detail = tostring(result.stdout):gsub("%s+", " ")
            end
            msg.info("API request failed: " .. (detail ~= "" and detail or "Unknown error"))
            callback(nil)
            return
        end

        local response = utils.parse_json(result.stdout)
        local content = nil
        if type(response) == "table" and type(response.choices) == "table"
            and #response.choices > 0 then
            local choice = response.choices[1]
            local message = type(choice) == "table" and choice.message or nil
            if type(message) == "table" and type(message.content) == "string" then
                content = message.content
            end
        end
        if content then
            callback(content)
        else
            local detail
            if type(response) == "table" and type(response.error) == "table" then
                detail = response.error.message or response.error.type
            elseif type(response) == "table" and type(response.choices) == "table"
                and #response.choices > 0 then
                detail = "choices[1].message.content 缺失或不是字符串"
            end
            if not detail or detail == "" then
                detail = tostring(result.stdout or ""):gsub("%s+", " ")
                if #detail > 300 then detail = detail:sub(1, 300) .. "..." end
            end
            msg.info("API response unusable: " .. tostring(detail ~= "" and detail or "empty response"))
            callback(nil)
        end
    end)

    return function()
        if abort_signal then mp.abort_async_command(abort_signal) end
    end
end

-- Translate subtitles and write to file
local function translate_and_write(subtitles, subtitles_file, base_file, source_track_id)
    base_file = base_file or subtitles_file
    local batch_size = math.max(1, math.floor(tonumber(o.batch_size) or 20))
    -- Mutable: lowered automatically when the server starts rejecting requests
    local parallel_cap = math.max(1, math.floor(tonumber(o.max_parallel) or 4))
    -- Clamped like the other numbers from the options: api_rate = 0 would make
    -- delay_between_calls infinite and mp.add_timeout() would be handed "inf".
    local max_calls_per_minute = math.max(1, math.floor(tonumber(o.api_rate) or 15))
    local delay_between_calls = 60 / max_calls_per_minute
    local translated_file = path_with_suffix(base_file, TRANSLATED_SUFFIX)
    if not translated_file then return end
    local retry_pass = 0
    local failed_batches = 0
    -- Rejection attempts per lone-line batch: halving stops at len==1, so a
    -- single line that keeps getting rejected needs its own retry budget.
    local single_retries = {}
    local finished = false
    -- Hot-batch bookkeeping: start indexes already peeled into a tiny
    -- on-screen request (see pump), reset when the queue is rebuilt.
    local hot_split = {}
    -- Requests currently in flight, keyed by batch start index:
    -- {cancel = abort fn, s = range start (s), e = range end (s)}.
    -- Lets a seek give up a slot that is working on content far away.
    local in_flight = {}
    -- Mutable: retries run cooler, which cuts down on the wild rewordings
    local cur_temperature = o.api_temperature
    local last_pct = 0
    -- Running count of entries in translated_cache (including ones reused
    -- from an earlier run), so progress does not walk the whole cache after
    -- every batch.
    local done_count = 0
    for _ in pairs(translated_cache) do done_count = done_count + 1 end
    local pump  -- declared here so the async callbacks below can call it
    -- The run this closure belongs to; see run_epoch
    local my_epoch = run_epoch

    -- Drop a batch that failed or did not pass the sanity check: put its
    -- range back into the queue as two halves, so the next attempt runs at
    -- half the size. A model that drops or merges lines at 30 lines per
    -- request usually copes fine with 15 -- and without the split every
    -- full-size retry is a whole batch generation wasted before the lines
    -- get another chance. After two failures in a row back off globally as
    -- well: less parallelism and a lower temperature.
    local function reject_batch(keys, start_index, len)
        for _, k in ipairs(keys) do
            progress_cache[k] = nil
        end
        failed_batches = failed_batches + 1
        if failed_batches >= 2 then
            batch_size = math.max(1, math.floor(batch_size / 2))
            parallel_cap = math.max(1, math.floor(parallel_cap / 2))
            cur_temperature = math.min(cur_temperature, 0.2)
            failed_batches = 0
            msg.info(string.format("Backing off to batch_size=%d, max_parallel=%d, temperature=%.2f",
                batch_size, parallel_cap, cur_temperature))
        end
        if start_index and len and len > 1 then
            local half = math.max(1, math.floor(len / 2))
            table.insert(pending_queue, {i = start_index, n = half})
            table.insert(pending_queue, {i = start_index + half, n = len - half})
        elseif start_index and len and len == 1 then
            -- A lone line used to vanish from this run when rejected. Retry it
            -- a bounded number of times; after that give up gracefully -- the
            -- .ass falls back to the original text for untranslated lines.
            single_retries[start_index] = (single_retries[start_index] or 0) + 1
            if single_retries[start_index] <= 2 then
                table.insert(pending_queue, {i = start_index, n = 1})
            else
                msg.warn(string.format("Line %d still rejected as a single line, leaving it untranslated", start_index))
            end
        end
        in_progress_batches = in_progress_batches - 1
        -- A server that fails instantly (model still loading, bad request)
        -- would otherwise be hammered again within the same tick: give it a
        -- beat to recover.
        mp.add_timeout(1, pump)
    end

    -- Regenerating the whole .ass file after every single batch is wasted work
    -- when batches come back quickly; coalesce the refreshes into one. The
    -- timer waits only the time still left until the next refresh boundary
    -- instead of always a full interval, so a batch landing right after a
    -- flush does not pay the whole interval again.
    local refresh_interval = tonumber(o.refresh_interval) or 0.5
    refresh_interval = math.max(0.1, math.min(5, refresh_interval))
    local ass_dirty = false
    local flush_timer
    local last_flush = 0
    local function flush_ass()
        flush_timer = nil
        -- This timer can outlive the file it was started for: writing that
        -- .ass now would re-add its track (append_sub) to whatever file has
        -- been loaded since.
        if my_epoch ~= run_epoch then return end
        last_flush = mp.get_time()
        if ass_dirty then
            ass_dirty = false
            generate_ass(subtitles_file, base_file, source_track_id)
        end
    end
    -- immediate: the batch that just came back covers the position currently
    -- on screen, so the user is waiting on this exact text -- skip the
    -- coalescing wait and rewrite the .ass right away.
    local function request_ass(immediate)
        ass_dirty = true
        if immediate then
            if flush_timer then flush_timer:kill() end
            flush_timer = nil
            flush_ass()
            return
        end
        if flush_timer then return end
        local remaining = refresh_interval - (mp.get_time() - last_flush)
        flush_timer = mp.add_timeout(math.max(0.05, remaining), flush_ass)
    end

    -- Parsed once per run: the timestamps never change, but sort_queue() asks
    -- for the time range of every pending batch on every pump, and the batch
    -- builder and the missing-lines scan ask for the key of every entry on
    -- every pass -- all of that used to re-parse the timestamp strings.
    local entry_keys = build_entry_keys(subtitles)
    local entry_times = {}
    for i, s in ipairs(subtitles) do
        local ts = s.timestamp
        local st = ts and ts:match("^(%d+:%d+:%d+[,%.]%d+)")
        local en = ts and ts:match("%-%->%s*(%d+:%d+:%d+[,%.]%d+)")
        entry_times[i] = {
            start = st and timestamp_to_seconds(st) or 0,
            finish = en and timestamp_to_seconds(en) or 0,
        }
    end

    -- Time range covered by a batch. Queue items carry their own length
    -- ({i = start, n = lines}) so rejected batches can be re-queued as
    -- smaller pieces without the global batch_size interfering.
    local function batch_range(start_index, len)
        local last = math.min(start_index + (len or batch_size) - 1, #subtitles)
        return entry_times[start_index].start, entry_times[last].finish
    end

    -- Sort the pending batches by distance to the current playback position:
    -- the part being watched (and what comes next) first, then the rest.
    local function sort_queue()
        if not o.follow_playback then
            table.sort(pending_queue, function(a, b) return a.i < b.i end)
            return
        end
        local pos = mp.get_property_number("time-pos") or 0
        local range = {}
        for _, item in ipairs(pending_queue) do
            local s, e = batch_range(item.i, item.n)
            range[item] = { start = s, finish = e }
        end
        table.sort(pending_queue, function(a, b)
            local ra, rb = range[a], range[b]
            -- "upcoming" = the batch has not ended yet, i.e. it covers the
            -- current position or comes later
            local fa = ra.finish >= pos
            local fb = rb.finish >= pos
            if fa ~= fb then return fa end  -- upcoming first
            if fa then return ra.start < rb.start end  -- upcoming: nearest first
            return ra.start > rb.start                 -- already passed: nearest first
        end)
    end

    -- Dynamically calculate parallelism
    local function calculate_parallel_calls()
        local available_time = 60
        local required_time_per_call = delay_between_calls
        local max_parallel_calls = math.floor(available_time / required_time_per_call)
        return math.max(1, math.min(max_parallel_calls, parallel_cap))
    end

    -- Process each batch of translations in parallel. len comes from the
    -- queue item; a smaller piece keeps the lines on screen from waiting for
    -- a full batch, and half-size retries rescue dropped-line batches.
    local function process_batch(batch_start_index, len)
        -- Calculate the end index for the current batch
        local end_index = math.min(batch_start_index + (len or batch_size) - 1, #subtitles)
        local batch = {}

        -- Send "N | text" lines instead of "timestamp | text": the number is
        -- far cheaper to produce than a timestamp, and it still lets us map
        -- every translated line back to the entry it belongs to.
        local batch_keys = {}
        local batch_sources = {}
        local batch_positions = {}
        for i = batch_start_index, end_index do
            local subtitle = subtitles[i]
            local key = entry_keys[i]
            -- Only process untranslated subtitles. An entry without a
            -- timestamp (malformed srt) has no key to cache it under, so it is
            -- skipped instead of indexing the cache with nil.
            if key and not translated_cache[key] and not progress_cache[key] then
                -- A subtitle entry may span several lines; flatten it so that
                -- one entry stays one line, otherwise the numbering breaks.
                local one_line = strip_tags(subtitle.text):gsub("[\r\n]+", " ")
                local raw_one_line = one_line
                local filtered_line = apply_subtitle_filters(one_line)
                -- Nothing translatable in there ("...", "♪", or removed by
                -- the filter rules): keep the original and save the tokens
                if filtered_line == "" or is_noop_text(filtered_line) then
                    translated_cache[key] = raw_one_line
                    done_count = done_count + 1
                elseif content_cache[filtered_line] then
                    -- Repeated line: reuse the earlier translation, no request
                    translated_cache[key] = content_cache[filtered_line]
                    done_count = done_count + 1
                else
                    one_line = filtered_line
                    table.insert(batch, #batch_keys + 1 .. " | " .. one_line)
                    table.insert(batch_keys, key)
                    table.insert(batch_sources, one_line)
                    table.insert(batch_positions, i)
                    progress_cache[key] = true  -- Mark as in translation
                end
            end
        end

        -- Skip the batch if no new subtitles need translation
        if #batch == 0 then
            msg.debug("No new subtitles to translate for batch: " .. batch_start_index .. " to " .. end_index)
            return
        end

        -- Prepend the tail of what comes before the batch. Without it the
        -- model has no idea who is speaking and names / pronouns / honorifics
        -- drift from one batch to the next.
        local context = {}
        local ctx_count = math.max(0, math.floor(tonumber(o.context_lines) or 0))
        for i = math.max(1, batch_start_index - ctx_count), batch_start_index - 1 do
            local prev = strip_tags(subtitles[i].text or ""):gsub("[\r\n]+", " ")
            local filtered_prev = apply_subtitle_filters(prev)
            if filtered_prev ~= "" and not is_noop_text(filtered_prev) then
                prev = filtered_prev
                -- 已翻过的前文带上实际译法（src => dst），译名、称谓和语气
                -- 跨批次才对得上；没翻过就只有原文。复用 content_cache 的键
                -- 生成规则，保证命中。
                local dst = content_cache[prev]
                if dst then
                    table.insert(context, "- " .. prev .. " => " .. dst)
                else
                    table.insert(context, "- " .. prev)
                end
            end
        end

        -- Combine the batch into a single string
        local batch_text
        -- Nearest-point reminder: small models weight the user message more
        -- than the tail of a long system prompt, so the register-anchor rule
        -- for explicit vocabulary is repeated right next to the lines themselves.
        local vocab_reminder = ""
        if trim(o.explicit_vocab_hint) ~= "" then
            vocab_reminder = "\n(When a line above is explicit, prefer wording consistent with the reference list's register in the system prompt.)"
        end
        if #context > 0 then
            batch_text = "[Previous lines (src => translation when available), for context only - do not translate, do not output]\n"
                .. table.concat(context, "\n")
                .. "\n\n[Translate these " .. #batch .. " lines]"
                .. vocab_reminder .. "\n"
                .. table.concat(batch, "\n")
        else
            batch_text = "[Translate these " .. #batch .. " lines]"
                .. vocab_reminder .. "\n"
                .. table.concat(batch, "\n")
        end

        -- Call GPT API for asynchronous translation. cancel is declared before
        -- the call on purpose: a local declared *by* the assignment (local
        -- cancel = call_gpt_api(...)) is not in scope inside the callback, Lua
        -- reads it as a global there, and the cleanup below never matched.
        local cancel
        cancel = call_gpt_api(batch_text, function(translated_text)
            for i = #active_cancels, 1, -1 do
                if active_cancels[i] == cancel then
                    table.remove(active_cancels, i)
                end
            end
            in_flight[batch_start_index] = nil

            -- The file was unloaded while this request was in flight. Without
            -- this the callback would rebuild the queue of the old run and
            -- restart it against a file nobody is watching any more.
            if my_epoch ~= run_epoch then return end

            -- Handle API call failure: do NOT fall back to the original text,
            -- that would silently mark the whole batch as "translated" and it
            -- would never be retried (a context overflow on the server looks
            -- exactly like this). Release the lines and back off instead.
            if not translated_text then
                msg.warn("Translation request failed, this batch will be retried")
                reject_batch(batch_keys, batch_start_index, end_index - batch_start_index + 1)
                return
            end

            -- Models often wrap the answer in a markdown code block or prepend
            -- a sentence like "Here is the translation"; drop both.
            translated_text = translated_text:gsub("\r", "")
            translated_text = translated_text:gsub("^```[^\n]*\n?", ""):gsub("\n?```%s*$", ""):gsub("```", "")

            -- Split the translated text into lines, dropping empty ones
            local translated_lines = {}
            for line in translated_text:gmatch("[^\n]+") do
                local text = trim(line)
                if text ~= "" then
                    table.insert(translated_lines, text)
                end
            end

            -- A preamble shifts every line by one; strip leading lines that do
            -- not carry a number before mapping.
            while #translated_lines > #batch_keys and not line_number(translated_lines[1]) do
                table.remove(translated_lines, 1)
            end

            -- Map "N | translation" back onto the entry it belongs to
            local by_number = {}
            for _, line in ipairs(translated_lines) do
                local num, text = sanitize_output_line(line)
                if num and text and not by_number[num] then
                    by_number[num] = text
                end
            end

            local results = {}
            for k = 1, #batch_keys do
                results[k] = by_number[tostring(k)]
                if not results[k] and translated_lines[k] then
                    -- Numbering lost: fall back to the line position
                    local _, text = sanitize_output_line(translated_lines[k])
                    results[k] = text
                end
            end

            local accepted, reason = validate_batch(results, batch_sources)
            if not accepted then
                msg.warn("Batch rejected (" .. reason .. "), will retry with a smaller batch")
                reject_batch(batch_keys, batch_start_index, end_index - batch_start_index + 1)
                return
            end

            -- After the sanity check: the model ends almost every line with a
            -- full stop (and sometimes a comma or colon) even though the
            -- prompt forbids it.
            for k = 1, #batch_keys do
                results[k] = trim_trailing_punctuation(results[k])
            end

            -- Open the file for appending the translated subtitles
            local file = io.open(translated_file, "a")
            if not file then
                msg.error("Unable to open file: " .. translated_file)
                reject_batch(batch_keys, batch_start_index, end_index - batch_start_index + 1)
                return
            end

            -- Write the translated subtitles to the file. The temporary appends are
            -- rebuilt into a sorted .译文.srt when the whole run finishes; here
            -- we keep each entry's real source position and timestamp instead of
            -- batch-local numbering so the partial file is still a valid cache.
            local latest_content = {}
            for k = 1, #batch_keys do
                latest_content[batch_keys[k]] = results[k]
                -- Cache the translated result
                translated_cache[batch_keys[k]] = results[k]
                -- Feed the content-level dedup cache
                content_cache[batch_sources[k]] = results[k]
                -- Remove from the in-progress cache
                progress_cache[batch_keys[k]] = nil
                -- Write to file
                local pos = batch_positions[k]
                local ts = normalize_timestamp(subtitles[pos].timestamp)
                file:write(pos .. "\n")
                file:write(ts .. "\n")
                file:write(results[k] .. "\n\n")
            end
            file:close()
            done_count = done_count + #batch_keys

            -- Lines the model dropped would stay marked as "in translation"
            -- forever and never be picked up again -- release them so the
            -- retry pass can have another go at them.
            for _, k in ipairs(batch_keys) do
                if not latest_content[k] then
                    progress_cache[k] = nil
                end
            end

            msg.info(string.format("Translated %d/%d lines (batch %d-%d)",
                done_count, #subtitles, batch_start_index, end_index))

            local pct = math.floor(done_count * 100 / #subtitles)
            if pct >= 100 or pct >= last_pct + 10 then
                last_pct = pct - (pct % 10)
                mp.osd_message(string.format("AI 字幕翻译 %d%%", last_pct), 2)
            end
            -- Refresh the bilingual .ass. The plain translated .srt is left
            -- alone until the translation is done: reloading it would pull the
            -- selected track away from the .ass and drop the original line.
            -- When the batch covers what is on screen right now (±1s) the user
            -- is waiting on exactly this text: refresh without waiting.
            local immediate = false
            local pos = mp.get_property_number("time-pos")
            if pos then
                local s = entry_times[batch_start_index].start
                local e = entry_times[end_index].finish
                immediate = pos >= s - 1 and pos <= e + 1
            end
            request_ass(immediate)

            -- Update in-progress batch count
            in_progress_batches = in_progress_batches - 1

            -- Keep going with the next batch (re-sorted by the playback position)
            pump()
        end, cur_temperature)

        -- Registered for the on_unload abort; the callback removes itself again.
        -- This insert was missing at some point, which silently turned the
        -- unload abort into a loop over an empty table.
        table.insert(active_cancels, cancel)
        in_flight[batch_start_index] = {
            cancel = cancel,
            s = entry_times[batch_start_index].start,
            e = entry_times[end_index].finish,
        }

        -- Increase in-progress batch count
        in_progress_batches = in_progress_batches + 1
    end

    -- Pull batches off the queue while there are free slots
    pump = function()
        -- A timer from before the unload firing now: the queue it was meant to
        -- work on is gone and rebuilding it would restart the old translation.
        if my_epoch ~= run_epoch then return end
        pump_scheduled = false
        -- Sorted once per pump: the loop below is synchronous, so the playback
        -- position cannot move between its iterations -- re-sorting after every
        -- launched batch re-evaluated the whole queue for nothing.
        if #pending_queue > 0 then sort_queue() end

        -- Hot-priority: while a request covering the current position is in
        -- flight, hold all other slots. A 7B model is GPU-bound -- the hot
        -- batch competing with three full-size batches is what made the first
        -- display wait 8+s; alone it comes back in ~1-2s. The cost is a slot
        -- for the duration of the hot window (a couple of seconds per trigger
        -- or seek), the total run time barely moves.
        local hot_in_flight = false
        if o.follow_playback and hot_lines > 0 then
            local pos = mp.get_property_number("time-pos")
            if pos then
                for _, flight in pairs(in_flight) do
                    if pos >= flight.s - 1 and pos <= flight.e + 1 then
                        hot_in_flight = true
                        break
                    end
                end
            end
        end
        local max_parallel_calls = hot_in_flight and 1 or calculate_parallel_calls()

        -- Peel a small "hot" batch off the front item when it covers the
        -- current position: the handful of lines actually on screen come back
        -- in a second or two instead of after a whole batch, and the rest of
        -- the batch follows right behind as a normal request. Only split when
        -- a slot is free and the piece launches right away: splitting while
        -- everything waits would let every timer-driven pump shave two more
        -- lines off the front and fragment the whole queue into micro-batches.
        if o.follow_playback and hot_lines > 0 and #pending_queue > 0
            and in_progress_batches < max_parallel_calls then
            local front = pending_queue[1]
            if not hot_split[front.i] and front.n > hot_lines then
                local pos = mp.get_property_number("time-pos")
                local s, e = batch_range(front.i, front.n)
                if pos and pos >= s - 1 and pos <= e + 1 then
                    hot_split[front.i] = true
                    table.insert(pending_queue, 2, {i = front.i + hot_lines, n = front.n - hot_lines})
                    pending_queue[1] = {i = front.i, n = hot_lines}
                    msg.debug(string.format("hot batch split off: %d-%d (front of queue)",
                        front.i, front.i + hot_lines - 1))
                    -- Launch the hot batch alone this tick. Firing it together
                    -- with the full-size batches lets the server (continuous
                    -- batching) fold them into one generation, so the two lines
                    -- on screen wait for the 28-line prefill behind them:
                    -- measured 1.6s alone-with-the-rest vs 0.6s on its own.
                    -- The rest goes out on the next pump, total time unchanged.
                    max_parallel_calls = 1
                end
            end
        end

        while in_progress_batches < max_parallel_calls and #pending_queue > 0 do
            local item = table.remove(pending_queue, 1)
            process_batch(item.i, item.n)
        end

        if #pending_queue == 0 and in_progress_batches == 0 then
            -- Anything the model dropped gets one more chance (bigger batches
            -- make dropped lines more likely). Give up after two extra passes
            -- so a broken backend cannot loop forever.
            local missing = 0
            for i = 1, #subtitles do
                local key = entry_keys[i]
                if not key or not translated_cache[key] then
                    missing = missing + 1
                end
            end

            if missing > 0 and retry_pass < 2 then
                retry_pass = retry_pass + 1
                msg.info(string.format("Retrying %d untranslated lines (pass %d)", missing, retry_pass))
                pending_queue = {}
                for i = 1, #subtitles, batch_size do
                    table.insert(pending_queue, {i = i, n = math.min(batch_size, #subtitles - i + 1)})
                end
                hot_split = {}
                mp.add_timeout(0.2, pump)
                return
            end

            -- Timers scheduled by earlier waves may fire pump again after
            -- everything is done; do not rebuild the ass file once per timer.
            if finished then return end
            finished = true
            ass_dirty = false

            msg.info("Subtitle translation completed!")
            -- Rebuild the cache file in source order, then add it without
            -- "auto" so it does not take over the selection from the
            -- bilingual .ass.
            rewrite_translated_srt(translated_file, subtitles, entry_keys)
            if file_exists(translated_file) then
                add_sub_once(translated_file)
            end
            generate_ass(subtitles_file, base_file, source_track_id)

            seek_pump = nil
            translating = false
            if missing > 0 then
                mp.osd_message(string.format("字幕翻译完成，但有 %d 条未能翻译（请检查 AI 服务）", missing), 6)
            else
                mp.osd_message("AI 字幕翻译完成", 4)
            end
            return
        end

        -- All slots busy or waiting for a slot: retry later
        if #pending_queue > 0 and not pump_scheduled then
            pump_scheduled = true
            mp.add_timeout(delay_between_calls, pump)
        end
    end

    -- A seek re-prioritises the queue right away instead of waiting for the
    -- next batch callback to trigger a pump: the batches covering the new
    -- position move to the front and launch as soon as a slot is free.
    seek_pump = function()
        if my_epoch ~= run_epoch or not o.follow_playback then return end
        if #pending_queue == 0 then return end
        sort_queue()

        -- All slots busy: abort the in-flight request that is farthest from
        -- the new position so the lines on screen after the seek do not wait
        -- for a whole batch of the old position to finish. The aborted lines
        -- re-enter the queue via reject_batch, nothing is lost. Only clearly
        -- distant batches (more than half a minute away) are given up.
        local max_parallel_calls = calculate_parallel_calls()
        if hot_lines > 0 and in_progress_batches >= max_parallel_calls then
            local pos = mp.get_property_number("time-pos")
            if pos then
                local victim, dist
                for _, flight in pairs(in_flight) do
                    local d
                    if pos < flight.s then d = flight.s - pos
                    elseif pos > flight.e then d = pos - flight.e
                    else d = 0 end
                    if d > 30 and (not dist or d > dist) then
                        victim, dist = flight, d
                    end
                end
                if victim then
                    msg.debug("seek: aborting a far in-flight batch to free a slot")
                    victim.cancel()
                    return  -- the reject path pumps again once the slot is back
                end
            end
        end

        pump()
    end

    -- Build the queue of batch items ({i = start, n = lines})
    pending_queue = {}
    hot_split = {}
    for i = 1, #subtitles, batch_size do
        table.insert(pending_queue, {i = i, n = math.min(batch_size, #subtitles - i + 1)})
    end

    pump()
end

-- Return the local path of the video currently being played, or nil for
-- network/stream sources.
local function current_local_video_path()
    local path = mp.get_property("path")
    if not path or is_protocol(path) then return nil end
    local dir, filename = utils.split_path(path)
    if dir == "" then
        local cwd = mp.get_property("working-directory")
        if cwd and cwd ~= "" then
            return utils.join_path(cwd, filename)
        end
    end
    return utils.join_path(dir, filename)
end

local function is_bitmap_subtitle_codec(codec)
    local c = tostring(codec or ""):lower()
    return c:find("pgs", 1, true) ~= nil
        or c:find("dvd_subtitle", 1, true) ~= nil
        or c:find("dvb_subtitle", 1, true) ~= nil
        or c:find("xsub", 1, true) ~= nil
        or c:find("vobsub", 1, true) ~= nil
        or c:find("dvb_teletext", 1, true) ~= nil
end

local function path_without_extension(path)
    if type(path) ~= "string" then return nil end
    return path:match("^(.*)%.[%w]+$") or path
end

-- Remember the external subtitle path used for an output base (path without
-- its last extension), so retranslate does not have to guess by format order.
local function remember_external_source(source_path)
    local base = path_without_extension(source_path)
    if base then
        last_source_by_base[norm_path(base)] = { kind = "external", path = source_path }
    end
end

-- Find an original external subtitle sitting next to a generated output
-- (xxx.双语.ass / xxx.译文.srt) when one of those output tracks is currently
-- selected.
local function find_source_for_base(base)
    if type(base) ~= "string" then return nil end
    for _, ext in ipairs({"srt", "vtt", "ass", "ssa"}) do
        local candidate = base .. "." .. ext
        if file_exists(candidate) then return candidate end
    end
    return nil
end

local function find_subtitle_track_by_id(id)
    if id == nil then return nil end
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track.type == "sub" and track.id == id then return track end
    end
    return nil
end

-- Resolve an embedded text subtitle track for a local video, preferring the
-- remembered/current track id when given.
local function resolve_embedded_source(video_path, preferred_id, show_errors)
    if not video_path then return nil end
    local base_key = norm_path(path_without_extension(video_path))
    local preferred = preferred_id or last_embedded_track_by_base[base_key]
    local candidate = nil
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track.type == "sub" and not track.external and track["ff-index"] then
            if is_bitmap_subtitle_codec(track.codec) then
                if preferred and track.id == preferred then
                    if show_errors then
                        mp.osd_message("当前内嵌字幕是图形字幕，暂不支持翻译", 5)
                        msg.error("Embedded subtitle is bitmap: " .. tostring(track.codec))
                    end
                    return nil
                end
            elseif preferred and track.id == preferred then
                candidate = track
                break
            elseif not candidate then
                candidate = track
            end
        end
    end
    if not candidate then
        if show_errors then
            mp.osd_message("当前视频没有可提取的内嵌文本字幕", 5)
            msg.error("No embedded text subtitle track found")
        end
        return nil
    end
    last_embedded_track_by_base[base_key] = candidate.id
    last_source_by_base[base_key] = { kind = "embedded", track_id = candidate.id }
    return {
        embedded = true,
        track = candidate,
        track_id = candidate.id,
        keep_track_id = candidate.id,
        base = video_path,
    }
end

-- Decide what subtitle to translate. Supported external subtitles win when
-- selected; generated outputs are mapped back to their original source;
-- embedded text tracks are extracted to a temporary .srt by ffmpeg.
local function resolve_current_source(show_errors, allow_fallback)
    local cur = mp.get_property_native("current-tracks/sub")
    local track = cur and (find_subtitle_track_by_id(cur.id) or cur) or nil

    if track then
        local fname = track["external-filename"]
        if track.external and fname then
            if is_generated_output(fname) then
                local base = output_base_of_generated(fname)
                local base_key = base and norm_path(base)
                local remembered = base_key and last_source_by_base[base_key]
                if remembered then
                    if remembered.kind == "external" then
                        local path = remembered.path
                        if file_exists(path) and not is_generated_output(path)
                            and subtitle_ext(path) then
                            return { path = path, base = path,
                                     track_id = track.id, keep_track_id = track.id }
                        end
                    elseif remembered.kind == "embedded" then
                        local video = current_local_video_path()
                        if video and base
                            and norm_path(path_without_extension(video)) == base_key then
                            local source = resolve_embedded_source(video, remembered.track_id, show_errors)
                            if source then
                                source.keep_track_id = track.id
                                return source
                            end
                        end
                    end
                end
                local original = base and find_source_for_base(base)
                if original then
                    remember_external_source(original)
                    return { path = original, base = original,
                             track_id = track.id, keep_track_id = track.id }
                end
                local video = current_local_video_path()
                if video and base and norm_path(path_without_extension(video)) == norm_path(base) then
                    local source = resolve_embedded_source(video, nil, show_errors)
                    if source then
                        source.keep_track_id = track.id
                        return source
                    end
                    return nil
                end
                if show_errors then
                    mp.osd_message("当前显示的是已生成的译文，找不到对应原字幕", 5)
                    msg.error("Generated subtitle selected but no original source found: " .. tostring(fname))
                end
                return nil
            end
            if not is_protocol(fname) and subtitle_ext(fname) then
                remember_external_source(fname)
                return { path = fname, base = fname,
                         track_id = track.id, keep_track_id = track.id }
            end
            if show_errors then
                mp.osd_message("只支持 .srt、.vtt、.ass、.ssa 字幕", 5)
                msg.error("Unsupported external subtitle format: " .. tostring(fname))
            end
            return nil
        end

        if not track.external then
            if is_bitmap_subtitle_codec(track.codec) then
                if show_errors then
                    mp.osd_message("当前内嵌字幕是图形字幕，暂不支持翻译", 5)
                    msg.error("Embedded subtitle is bitmap: " .. tostring(track.codec))
                end
                return nil
            end
            local video = current_local_video_path()
            if not video then
                if show_errors then
                    mp.osd_message("当前视频不是本地文件，无法提取内嵌字幕", 5)
                    msg.error("Cannot extract embedded subtitle from non-local source")
                end
                return nil
            end
            local base_key = norm_path(path_without_extension(video))
            last_embedded_track_by_base[base_key] = track.id
            last_source_by_base[base_key] = { kind = "embedded", track_id = track.id }
            return {
                embedded = true,
                track = track,
                track_id = track.id,
                keep_track_id = track.id,
                base = video,
            }
        end
    end

    if allow_fallback then
        -- No subtitle track selected: for auto-translate find the first
        -- supported external subtitle, then the first embedded text track.
        for _, t in ipairs(mp.get_property_native("track-list") or {}) do
            if t.type == "sub" and t.external then
                local fname = t["external-filename"]
                if fname and not is_protocol(fname) and subtitle_ext(fname)
                    and not is_generated_output(fname) then
                    remember_external_source(fname)
                    return { path = fname, base = fname,
                             track_id = t.id, keep_track_id = t.id }
                end
            end
        end
        local video = current_local_video_path()
        if video then
            local source = resolve_embedded_source(video, nil, show_errors)
            if source then return source end
        end
    end

    if show_errors then
        mp.osd_message("当前没有可翻译的字幕", 5)
        msg.error("No supported subtitle is currently selected")
    end
    return nil
end

-- Preflight the OpenAI-compatible API before starting a translation: catch
-- LM Studio being off, a wrong URL/port, or api_mode not being loaded, with
-- one clear error instead of queueing batches that all fail and retry.
local function api_models_url()
    local api_url = tostring(o.api_url or "")
    local base = api_url:match("^(.*)/chat/completions/?$")
    if base then return base .. "/models" end
    return nil
end

local function check_api_ready(callback)
    local models_url = api_models_url()
    if not models_url then
        callback(false, "api_url 无法推导出 /models 地址", "config")
        return
    end
    local timeout = tonumber(o.api_timeout) or 10
    if timeout <= 0 then timeout = 10 end
    timeout = math.min(timeout, 10)
    local args = {
        "curl", "-sS", "--max-time", tostring(timeout),
    }
    local api_key = effective_api_key()
    if api_key then
        table.insert(args, "-H")
        table.insert(args, "Authorization: Bearer " .. api_key)
    end
    table.insert(args, "-w")
    table.insert(args, "\n__HTTP_STATUS__%{http_code}")
    table.insert(args, models_url)
    local epoch_before = run_epoch
    local cancel
    cancel = mp.command_native_async({
        name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, result, error)
        if cancel then
            for i = #active_cancels, 1, -1 do
                if active_cancels[i] == cancel then
                    table.remove(active_cancels, i)
                end
            end
        end
        if epoch_before ~= run_epoch then return end
        if not success or not result or result.status ~= 0 then
            local status = result and result.status
            local detail
            local reason = "curl"
            if status == 7 then
                detail = "无法连接 API 服务（请确认本地 AI 服务已启动）"
                reason = "connect"
            elseif status == 28 then
                detail = "API 预检请求超时"
                reason = "timeout"
            elseif status == 6 then
                detail = "无法解析 API 地址"
                reason = "resolve"
            else
                detail = tostring((result and result.stderr) or error or "")
                detail = detail:gsub("%s+", " ")
                if #detail > 160 then detail = detail:sub(1, 160) .. "..." end
                if detail == "" then detail = "curl 请求失败" end
            end
            callback(false, detail, reason)
            return
        end
        local stdout = tostring(result.stdout or "")
        local body, code = stdout:match("^(.*)\n__HTTP_STATUS__(%d%d%d)%s*$")
        if not code then
            callback(false, "API 预检响应格式异常", "response")
            return
        end
        code = tonumber(code) or 0
        if code < 200 or code >= 300 then
            local detail = tostring(body or ""):gsub("%s+", " ")
            if #detail > 160 then detail = detail:sub(1, 160) .. "..." end
            if code == 401 or code == 403 then
                callback(false, "API key 被拒绝 (HTTP " .. code .. ")", "http")
            else
                callback(false, "AI 服务返回 HTTP " .. code .. (detail ~= "" and (": " .. detail) or ""), "http")
            end
            return
        end
        local response = utils.parse_json(body or "")
        if type(response) ~= "table" or type(response.data) ~= "table" then
            callback(false, "AI 服务返回的模型列表格式无法识别", "response")
            return
        end
        local available, found = {}, false
        for _, item in ipairs(response.data) do
            if type(item) == "table" and item.id ~= nil then
                local id = tostring(item.id)
                available[#available + 1] = id
                if id == tostring(o.api_mode) then found = true end
            end
        end
        if #available == 0 then
            callback(false, "AI 服务没有已加载的模型", "model")
            return
        end
        if not found then
            local list = table.concat(available, ", ")
            if #list > 140 then list = list:sub(1, 140) .. "..." end
            callback(false, "模型 " .. tostring(o.api_mode) .. " 不可用（当前可用: " .. list .. "）", "model")
            return
        end
        callback(true)
    end)
    table.insert(active_cancels, cancel)
end

local function make_temp_subtitle_path()
    local temp_dir = os.getenv("TEMP") or os.getenv("TMP") or "."
    temp_subtitle_counter = temp_subtitle_counter + 1
    local pid = tostring(mp.get_property("pid") or "0")
    local name = string.format("mpv-sub-translate-%s-%d-%d.srt",
        pid, os.time(), temp_subtitle_counter)
    return utils.join_path(temp_dir, name)
end

local function remove_temp_subtitle_file(path)
    if not path then return end
    for i = #embedded_temp_files, 1, -1 do
        if embedded_temp_files[i] == path then
            table.remove(embedded_temp_files, i)
            os.remove(path)
            return
        end
    end
end

-- Locate an executable on the system PATH. Windows PATH entries use ';' as
-- separator and usually omit the .exe suffix.
local function find_executable_on_path(name)
    local env_path = os.getenv("PATH") or os.getenv("Path") or os.getenv("path")
    if not env_path or env_path == "" then return nil end
    local is_windows = package.config:sub(1, 1) == "\\"
    local sep = is_windows and ";" or ":"
    local names = {name}
    if is_windows and not name:lower():match("%.exe$") then
        names = {name .. ".exe", name}
    end
    for dir in env_path:gmatch("[^" .. sep .. "]+") do
        dir = dir:gsub('^"', ''):gsub('"$', '')
        dir = trim(dir)
        if dir ~= "" then
            local last = dir:sub(-1)
            local prefix = dir
            if last ~= "\\" and last ~= "/" then
                prefix = dir .. (is_windows and "\\" or "/")
            end
            for _, exe in ipairs(names) do
                local candidate = prefix .. exe
                if file_exists(candidate) then return candidate end
            end
        end
    end
    return nil
end

-- Empty ffmpeg_path (default) means detect ffmpeg from PATH; a non-empty
-- value is a custom executable path/name override.
local function resolve_ffmpeg()
    local configured = trim(tostring(o.ffmpeg_path or ""))
    local is_windows = package.config:sub(1, 1) == "\\"
    if configured ~= "" then
        if file_exists(configured) then return configured end
        if is_windows and not configured:lower():match("%.exe$")
            and file_exists(configured .. ".exe") then
            return configured .. ".exe"
        end
        if not configured:find("[/\\]") then
            local found = find_executable_on_path(configured)
            if found then return found end
            return nil, "PATH 环境变量中找不到 " .. configured
                .. "，请在 sub_translate_AI.conf 的 ffmpeg_path 填写完整路径"
        end
        return nil, "配置的 ffmpeg_path 不存在: " .. configured
    end
    local found = find_executable_on_path("ffmpeg")
    if found then return found end
    return nil, "PATH 环境变量中找不到 ffmpeg，请安装并加入 PATH，"
        .. "或在 sub_translate_AI.conf 的 ffmpeg_path 填写完整路径"
end

-- True when api_url points at the local machine (where `lms server start`
-- can actually help).
local function api_is_local()
    local url = tostring(o.api_url or "")
    local host = url:match("^%a[%w+.-]*://%[([^%]]+)%]")
        or url:match("^%a[%w+.-]*://([^/:]+)")
    if not host then return false end
    host = host:lower()
    return host == "localhost" or host == "127.0.0.1" or host == "::1"
end

local function api_explicit_port()
    local url = tostring(o.api_url or "")
    local port = url:match("^%a[%w+.-]*://%[[^%]]+%]:(%d+)")
        or url:match("^%a[%w+.-]*://[^/:]+:(%d+)")
    return port and tonumber(port) or nil
end

-- Locate the LM Studio CLI: PATH first, then the default per-user install
-- location (%USERPROFILE%\.lmstudio\bin\lms.exe on Windows).
local function resolve_lms_cli()
    local found = find_executable_on_path("lms")
    if found then return found end
    local home = os.getenv("USERPROFILE") or os.getenv("HOME")
    if home and home ~= "" then
        local is_windows = package.config:sub(1, 1) == "\\"
        local sep = is_windows and "\\" or "/"
        local name = is_windows and "lms.exe" or "lms"
        local candidate = home .. sep .. ".lmstudio" .. sep .. "bin" .. sep .. name
        if file_exists(candidate) then return candidate end
    end
    return nil, "auto_start_command 为空，且找不到 lms 命令；请确认已安装 LM Studio 并把 lms 加入 PATH，"
        .. "或在 sub_translate_AI.conf 的 auto_start_command 填写本地模型服务的启动命令"
end

-- Split a Windows command line into argv for direct CreateProcess. mpv quotes
-- subprocess args with CRT rules, which cmd.exe /c does not understand when
-- the command itself contains quoted paths. Run the executable directly
-- instead (or via `call` for .cmd/.bat wrappers).
local function split_windows_command(cmd)
    local args = {}
    local cur = {}
    local in_quotes = false
    for i = 1, #cmd do
        local c = cmd:sub(i, i)
        if c == '"' then
            in_quotes = not in_quotes
        elseif (c == " " or c == "\t") and not in_quotes then
            if #cur > 0 then
                args[#args + 1] = table.concat(cur)
                cur = {}
            end
        else
            cur[#cur + 1] = c
        end
    end
    if #cur > 0 then args[#args + 1] = table.concat(cur) end
    return args
end

-- Start a local OpenAI-compatible model service and poll /models until the
-- configured api_mode is available. auto_start_command can be any shell
-- command; when it is empty, fall back to LM Studio's `lms server start`.
-- Polling starts as soon as the command launches, so long-running commands
-- such as `ollama serve` or `llama-server` do not block the wait.
local function start_local_service_and_wait(callback)
    local timeout = tonumber(o.auto_start_timeout) or 30
    timeout = math.max(5, math.min(300, math.floor(timeout)))
    local command = trim(tostring(o.auto_start_command or ""))
    local is_windows = package.config:sub(1, 1) == "\\"
    local args, label, capture
    if command ~= "" then
        if is_windows then
            local parsed = split_windows_command(command)
            if #parsed == 0 then
                callback(false, "auto_start_command 为空或无法解析")
                return
            end
            local exe_lower = parsed[1]:lower()
            if exe_lower:match("%.cmd$") or exe_lower:match("%.bat$") then
                args = { "cmd.exe", "/d", "/s", "/c", "call" }
                for _, v in ipairs(parsed) do args[#args + 1] = v end
            else
                args = parsed
            end
        else
            args = { "sh", "-c", command }
        end
        label = "本地模型服务"
        capture = false
        msg.info("Starting local model service with auto_start_command: " .. command)
        mp.osd_message("正在启动本地模型服务...", timeout)
    else
        local lms, lms_err = resolve_lms_cli()
        if not lms then
            callback(false, lms_err)
            return
        end
        args = { lms, "server", "start" }
        local port = api_explicit_port()
        if port then
            args[#args + 1] = "-p"
            args[#args + 1] = tostring(port)
        end
        label = "LM Studio"
        capture = true
        msg.info("Starting LM Studio server: " .. lms .. " (auto_start_command is empty)")
        mp.osd_message("正在启动 LM Studio...", timeout)
    end

    local epoch_before = run_epoch
    local finished = false
    local cancel
    local timeout_timer
    local poll_timer

    local function cleanup_cancel()
        if not cancel then return end
        for i = #active_cancels, 1, -1 do
            if active_cancels[i] == cancel then
                table.remove(active_cancels, i)
            end
        end
        cancel = nil
    end

    local function finish(ok, detail)
        if finished then return end
        finished = true
        if timeout_timer then
            timeout_timer:kill()
            timeout_timer = nil
        end
        if poll_timer then
            poll_timer:kill()
            poll_timer = nil
        end
        if ok then
            -- A long-running server command may still be running. Leave it
            -- alive and stop tracking it so unloading a video does not kill it.
            cleanup_cancel()
        else
            local active_cancel = cancel
            cleanup_cancel()
            if type(active_cancel) == "function" then
                active_cancel()
            elseif active_cancel then
                mp.abort_async_command(active_cancel)
            end
        end
        if epoch_before ~= run_epoch then return end
        callback(ok, detail)
    end

    cancel = mp.command_native_async({
        name = "subprocess",
        args = args,
        capture_stdout = capture,
        capture_stderr = capture,
        playback_only = false,
    }, function(success, result, error)
        cleanup_cancel()
        if finished then return end
        if epoch_before ~= run_epoch then
            finish(false, label .. " 启动已取消")
            return
        end
        local status = result and result.status
        if not success or not result or status ~= 0 then
            local detail = ""
            if capture and result then
                detail = tostring(result.stderr or "")
                if detail == "" then detail = tostring(result.stdout or "") end
            end
            if detail == "" then detail = tostring(error or "") end
            detail = detail:gsub("%s+", " ")
            if #detail > 200 then detail = detail:sub(1, 200) .. "..." end
            local text
            if status == -3 then
                text = label .. " 启动命令无法执行（请检查路径和参数）"
            elseif status and status ~= 0 then
                text = label .. " 启动命令失败（退出码 " .. tostring(status) .. "）"
            else
                text = label .. " 启动命令失败"
            end
            if detail ~= "" then text = text .. ": " .. detail end
            finish(false, text)
            return
        end
        msg.info(label .. " start command completed; waiting for API to be ready")
    end)
    table.insert(active_cancels, cancel)

    local deadline = mp.get_time() + timeout
    local function poll()
        if finished or epoch_before ~= run_epoch then return end
        check_api_ready(function(ok, detail, reason)
            if finished or epoch_before ~= run_epoch then return end
            if ok then
                finish(true)
                return
            end
            if (reason == "connect" or reason == "timeout") and mp.get_time() < deadline then
                poll_timer = mp.add_timeout(0.5, function()
                    poll_timer = nil
                    poll()
                end)
                return
            end
            finish(false, detail)
        end)
    end

    poll_timer = mp.add_timeout(0.2, function()
        poll_timer = nil
        poll()
    end)

    timeout_timer = mp.add_timeout(timeout, function()
        timeout_timer = nil
        finish(false, "等待本地模型服务就绪超时（" .. tostring(timeout)
            .. " 秒），请检查 auto_start_command、api_url 和模型是否可用")
    end)
end

local function extract_embedded_subtitle(source, callback)
    local track = source.track
    if not track or not track["ff-index"] then
        callback(nil, "内嵌字幕轨道缺少 ff-index")
        return
    end
    local ffmpeg, ffmpeg_err = resolve_ffmpeg()
    if not ffmpeg then
        callback(nil, ffmpeg_err)
        return
    end
    msg.debug("Using ffmpeg: " .. ffmpeg)
    local out_path = make_temp_subtitle_path()
    local args = {
        ffmpeg, "-y", "-nostdin", "-hide_banner", "-loglevel", "error",
        "-i", source.base,
        "-map", "0:" .. tostring(track["ff-index"]),
        "-c:s", "srt", "-f", "srt", out_path,
    }
    local epoch_before = run_epoch
    local cancel
    cancel = mp.command_native_async({
        name = "subprocess",
        args = args,
        capture_stdout = true,
        capture_stderr = true,
    }, function(success, result, error)
        if cancel then
            for i = #active_cancels, 1, -1 do
                if active_cancels[i] == cancel then
                    table.remove(active_cancels, i)
                end
            end
        end
        if epoch_before ~= run_epoch then
            os.remove(out_path)
            return
        end
        if not success or not result or result.status ~= 0 or not file_exists(out_path) then
            local detail = tostring((result and result.stderr) or error or "")
            detail = detail:gsub("%s+", " ")
            if #detail > 200 then detail = detail:sub(1, 200) .. "..." end
            os.remove(out_path)
            callback(nil, detail ~= "" and detail or "ffmpeg 提取失败")
            return
        end
        embedded_temp_files[#embedded_temp_files + 1] = out_path
        callback(out_path, nil)
    end)
    table.insert(active_cancels, cancel)
end

-- Parse a source subtitle (already extracted for embedded tracks), reuse or
-- rebuild the cache, run the API preflight when new lines need translating,
-- then start the batch pipeline.
local function begin_translation(source_path, base_path, keep_track_id, force)
    local translated_file = path_with_suffix(base_path, TRANSLATED_SUFFIX)
    if not translated_file then
        remove_temp_subtitle_file(source_path)
        translating = false
        mp.osd_message("无法确定字幕输出路径", 5)
        msg.error("Cannot derive output path from: " .. tostring(base_path))
        return
    end

    local subtitles = parse_subtitle(source_path)
    if not subtitles or #subtitles == 0 then
        remove_temp_subtitle_file(source_path)
        translating = false
        mp.osd_message("字幕文件为空或解析失败", 5)
        msg.error("Failed to parse subtitle file: " .. tostring(source_path))
        return
    end

    load_subtitle_filters()

    -- The timestamp-keyed caches belong to one subtitle/video base. A manual
    -- translate of another path without unloading the current file would
    -- otherwise answer lines from the previous file's cache.
    if force or cached_file ~= base_path then
        translated_cache = {}
        progress_cache = {}
        content_cache = {}
        cached_file = base_path
    end

    -- Reuse whatever a previous run already translated, so triggering the
    -- translation again only pays for the missing lines. force skips this and
    -- removes the old cache once the API preflight has passed.
    if not force and file_exists(translated_file) then
        local source_keys = build_entry_keys(subtitles)
        local source_by_key = {}
        for i, entry in ipairs(subtitles) do
            local key = source_keys[i]
            if key and entry.text then
                source_by_key[key] = strip_tags(entry.text):gsub("[\r\n]+", " ")
            end
        end
        local already = parse_srt(translated_file)
        local seen = {}
        local reused = 0
        for _, entry in ipairs(already or {}) do
            local base = entry.timestamp and normalize_timestamp(entry.timestamp) or nil
            if base and entry.text and entry.text ~= "" then
                local occ = (seen[base] or 0) + 1
                seen[base] = occ
                local key
                local idx = tonumber(entry.index)
                if idx and subtitles[idx] and source_keys[idx]
                    and normalize_timestamp(subtitles[idx].timestamp) == base then
                    key = source_keys[idx]
                else
                    key = base .. "#" .. occ
                end
                if not translated_cache[key] then
                    -- Older cache files still carry the trailing full stop
                    local text = trim_trailing_punctuation(entry.text)
                    local source = source_by_key[key]
                    local filtered_source = source and apply_subtitle_filters(source) or nil
                    -- Filtered-out/no-op lines should display the original only,
                    -- even if an older cache file still has a translation.
                    if not (filtered_source and (filtered_source == ""
                        or is_noop_text(filtered_source))) then
                        translated_cache[key] = text
                        if filtered_source and filtered_source ~= "" then
                            -- 后续翻译/上下文按过滤后的文本查 content_cache
                            content_cache[filtered_source] = text
                        end
                        reused = reused + 1
                    end
                end
            end
        end
        if reused > 0 then
            msg.info("Reusing " .. reused .. " already translated lines")
        end
    end

    local needs_api = false
    local entry_keys = build_entry_keys(subtitles)
    for i, entry in ipairs(subtitles) do
        local key = entry_keys[i]
        if key and not translated_cache[key] then
            local source_text = strip_tags(entry.text or ""):gsub("[\r\n]+", " ")
            local filtered = apply_subtitle_filters(source_text)
            if filtered ~= "" and not is_noop_text(filtered) then
                needs_api = true
                break
            end
        end
    end

    local function start()
        if force then
            os.remove(translated_file)
        end
        mp.osd_message("AI 字幕翻译中", 5)
        msg.info("AI subtitle translation started: " .. tostring(base_path))
        translate_and_write(subtitles, source_path, base_path, keep_track_id)
    end

    if not needs_api then
        start()
        return
    end

    local epoch_before = run_epoch
    mp.osd_message("正在检查 AI 服务...", 2)

    local function fail_preflight(detail)
        translating = false
        remove_temp_subtitle_file(source_path)
        mp.osd_message("AI 服务预检失败: " .. detail, 6)
        msg.error("AI service preflight failed: " .. detail)
    end

    check_api_ready(function(ok, detail, reason)
        if epoch_before ~= run_epoch or not translating then return end
        if ok then
            start()
            return
        end
        if o.auto_start_service and reason == "connect" and api_is_local() then
            msg.info("API preflight failed (" .. tostring(detail) .. "); auto-starting local model service")
            start_local_service_and_wait(function(started_ok, start_detail)
                if epoch_before ~= run_epoch or not translating then return end
                if not started_ok then
                    fail_preflight(start_detail or "启动本地模型服务失败")
                    return
                end
                start()
            end)
            return
        end
        fail_preflight(detail)
    end)
end

-- Kick off extraction (for embedded subtitles) and then the common
-- translation setup.
local function translate_source(source, force)
    if translating then
        mp.osd_message("字幕翻译正在进行中", 3)
        return
    end
    translating = true
    local epoch_before = run_epoch
    local keep_track_id = source.keep_track_id or source.track_id
    if source.embedded then
        mp.osd_message("正在提取内嵌字幕...", 5)
        msg.info("Extracting embedded subtitle track " .. tostring(source.track_id)
            .. " from " .. tostring(source.base))
        extract_embedded_subtitle(source, function(extracted_path, detail)
            if epoch_before ~= run_epoch or not translating then return end
            if not extracted_path then
                translating = false
                mp.osd_message("内嵌字幕提取失败: " .. tostring(detail), 6)
                msg.error("Embedded subtitle extraction failed: " .. tostring(detail))
                return
            end
            begin_translation(extracted_path, source.base, keep_track_id, force)
        end)
    else
        begin_translation(source.path, source.base, keep_track_id, force)
    end
end

-- Translate the current subtitle file (or an explicitly supplied path).
-- force=true is used by retranslate: ignore the existing .译文.srt
-- cache and translate from scratch.
local function translate_srt_file(subtitles_file, force)
    if translating then
        mp.osd_message("字幕翻译正在进行中", 3)
        return
    end

    local source
    if subtitles_file then
        if not subtitle_ext(subtitles_file) then
            mp.osd_message("只支持 .srt、.vtt、.ass、.ssa 字幕", 5)
            msg.error("Unsupported subtitle format: " .. tostring(subtitles_file))
            return
        end
        source = { path = subtitles_file, base = subtitles_file, track_id = nil }
    else
        source = resolve_current_source(true, false)
        if not source then return end
    end
    translate_source(source, force)
end
--------------------------------------------------

mp.add_hook("on_unload", 50, function()
    -- First, before the aborts below: a callback fired synchronously by
    -- abort_async_command must already find itself outdated, or it would
    -- resurrect the run that is being torn down.
    run_epoch = run_epoch + 1
    -- Kill the requests still in flight: their callbacks would otherwise run
    -- against the state of whatever file gets loaded next.
    -- Snapshot and clear before aborting: a callback that runs synchronously
    -- removes its own entry from active_cancels, and iterating the live table
    -- while it shrinks would skip the next cancel.
    local cancels = active_cancels
    active_cancels = {}
    for _, cancel in ipairs(cancels) do
        if type(cancel) == "function" then
            cancel()
        elseif cancel then
            mp.abort_async_command(cancel)
        end
    end
    if auto_translate_timer then
        auto_translate_timer:kill()
        auto_translate_timer = nil
    end
    translating = false
    pending_queue = {}
    pump_scheduled = false
    in_progress_batches = 0
    progress_cache = {}
    translated_cache = {}
    content_cache = {}
    last_ass_content = {}
    originals_cache = {}
    ass_track_id = {}
    cached_file = nil
    seek_pump = nil
    last_embedded_track_by_base = {}
    last_source_by_base = {}
    for _, path in ipairs(embedded_temp_files) do
        os.remove(path)
    end
    embedded_temp_files = {}
    collectgarbage()
end)

-- Trigger with: script-message translate [optional path to a supported subtitle]
mp.register_script_message("translate", translate_srt_file)

-- Re-translate from scratch (menu item): ignores and rebuilds the .译文.srt cache.
mp.register_script_message("retranslate", function(subtitles_file)
    translate_srt_file(subtitles_file, true)
end)

-- Persist a boolean script option to script-opts/sub_translate_AI.conf so a
-- menu toggle survives an mpv restart. Only that option's line is replaced;
-- comments and other options stay as they are.
local function save_boolean_option(key, enabled)
    local path = mp.command_native({"expand-path", "~~/script-opts/sub_translate_AI.conf"})
    if type(path) ~= "string" or path == "" then
        msg.error("Cannot resolve sub_translate_AI.conf path; " .. key .. " not saved")
        return false
    end
    local file = io.open(path, "rb")
    local content = nil
    if file then
        content = file:read("*a")
        file:close()
    end
    content = content or ""
    local newline = content:find("\r\n", 1, true) and "\r\n" or "\n"
    local value = enabled and "yes" or "no"
    local body = content:gsub("\r\n", "\n")
    local lines = {}
    local replaced = false
    if body ~= "" then
        if body:sub(-1) ~= "\n" then body = body .. "\n" end
        for line in body:gmatch("(.-)\n") do
            if not line:match("^%s*#") and line:match("^%s*" .. key .. "%s*=") then
                line = key .. "=" .. value
                replaced = true
            end
            lines[#lines + 1] = line
        end
    end
    if not replaced then
        lines[#lines + 1] = key .. "=" .. value
    end
    local new_content = table.concat(lines, newline) .. newline

    local tmp = path .. ".tmp"
    local out = io.open(tmp, "wb")
    if not out then
        msg.error("Cannot write " .. tmp)
        return false
    end
    out:write(new_content)
    out:close()
    os.remove(path)
    if not os.rename(tmp, path) then
        -- Rename refused (file open elsewhere): fall back to in-place write.
        out = io.open(path, "wb")
        if not out then
            os.remove(tmp)
            msg.error("Cannot write " .. path)
            return false
        end
        out:write(new_content)
        out:close()
        os.remove(tmp)
    end
    return true
end

-- Toggle auto-translate at runtime (menu item "开/关 自动翻译（AI）").
mp.register_script_message("toggle-auto-translate", function()
    o.auto_translate = not o.auto_translate
    if not o.auto_translate and auto_translate_timer then
        auto_translate_timer:kill()
        auto_translate_timer = nil
    end
    publish_auto_translate()
    local saved = save_boolean_option("auto_translate", o.auto_translate)
    local state = o.auto_translate and "开" or "关"
    if saved then
        mp.osd_message("自动翻译: " .. state .. "（已保存）", 2)
    else
        mp.osd_message("自动翻译: " .. state .. "（保存失败）", 3)
    end
    msg.info("auto_translate: " .. (o.auto_translate and "on" or "off")
        .. (saved and " (saved)" or " (save failed)"))
end)

-- Toggle auto-start local model service at runtime (menu item
-- "开/关 自动启动本地模型服务（AI）").
mp.register_script_message("toggle-auto-start-service", function()
    o.auto_start_service = not o.auto_start_service
    publish_auto_start_service()
    local saved = save_boolean_option("auto_start_service", o.auto_start_service)
    local state = o.auto_start_service and "开" or "关"
    if saved then
        mp.osd_message("自动启动本地模型服务: " .. state .. "（已保存）", 2)
    else
        mp.osd_message("自动启动本地模型服务: " .. state .. "（保存失败）", 3)
    end
    msg.info("auto_start_service: " .. (o.auto_start_service and "on" or "off")
        .. (saved and " (saved)" or " (save failed)"))
end)

-- Auto-translate after a video is opened. The short delay lets mpv finish
-- auto-loading external subtitles and selecting the subtitle track.
mp.register_event("file-loaded", function()
    if not o.auto_translate then return end
    if auto_translate_timer then
        auto_translate_timer:kill()
        auto_translate_timer = nil
    end
    local epoch_before = run_epoch
    auto_translate_timer = mp.add_timeout(1.0, function()
        auto_translate_timer = nil
        if epoch_before ~= run_epoch or translating then return end
        if not o.auto_translate then return end
        local cur = mp.get_property_native("current-tracks/sub")
        if cur then
            local track = find_subtitle_track_by_id(cur.id) or cur
            local fname = track["external-filename"]
            if track.external and fname and is_generated_output(fname) then
                msg.debug("auto_translate skipped: generated subtitle is already selected")
                return
            end
        end
        local source = resolve_current_source(false, true)
        if not source then
            msg.debug("auto_translate skipped: no supported subtitle found")
            return
        end
        translate_source(source, false)
    end)
end)

-- Re-prioritise the translation queue after a seek. The short delay lets the
-- new position settle, so sort_queue() reads the time-pos the user jumped to
-- rather than the one before the seek.
mp.register_event("seek", function()
    if not seek_pump then return end
    mp.add_timeout(0.1, function()
        if seek_pump then seek_pump() end
    end)
end)
