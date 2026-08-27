--=============================================================================
-- autosub.lua  --  subtitle search & download for mpv
--
-- Providers (all free):
--   1. OpenSubtitles.com REST API v1  -- movies + TV, ~50 languages, exact
--      release matching via OSDb movie hash. Needs a free API key.
--   2. SubDL                          -- independent pool, 300 downloads/day.
--      Optional free API key.
--   3. Gestdown (Addic7ed proxy)      -- TV episodes, English & major EU
--      languages. No key, no account, no setup.
--
-- Lookups go through an IMDb id wherever possible rather than through text
-- search, because the providers' fuzzy title search is not trustworthy: asking
-- OpenSubtitles for "The.Fantastic.Four.First.Steps.2025...mkv" returns 2269
-- results and none of them are the film.
--
-- No Python / subliminal required. Only `curl`, which ships with Windows 10+,
-- macOS and every mainstream Linux distro.
--
-- Keys (default):
--   b        search + load primary language   (default: English)
--   n        search + load secondary language (default: Bengali)
--   Shift+b  load the NEXT primary-language candidate   (bad sync? cycle)
--   Shift+n  load the NEXT secondary-language candidate
--
-- Settings live in  script-opts/autosub.conf
--=============================================================================

local mp      = require 'mp'
local msg     = require 'mp.msg'
local utils   = require 'mp.utils'
local options = require 'mp.options'

--=============================================================================
-- Options
--=============================================================================
local o = {
    -- ISO-639-1 codes. Used verbatim for OpenSubtitles, mapped to English
    -- names for Gestdown (see lang_names below).
    primary_language   = 'en',
    secondary_language = 'bn',

    -- OpenSubtitles.com. Create a free key at:
    --   https://www.opensubtitles.com/en/consumers  -> "New consumer"
    -- Leave blank to run on Gestdown only (TV episodes only).
    os_api_key  = '',
    -- SubDL is a second, independent free source (https://subdl.com -> sign up
    -- -> API key). Worth adding: 300 downloads/day vs OpenSubtitles' 20, and a
    -- different subtitle pool, so a bad OpenSubtitles entry is not the only
    -- option. Leave blank to skip SubDL entirely.
    subdl_api_key = '',
    -- Optional. Anonymous = 5 downloads/day, logged-in free account = 20/day.
    os_username = '',
    os_password = '',

    -- Search automatically when a file loads with no subtitle track at all.
    auto = false,

    -- Save the .srt next to the video as "<video>.<lang>.srt" so mpv's
    -- sub-auto=fuzzy picks it up instantly on every future playback.
    save_next_to_video = true,

    -- Prefer subtitles whose release tags match the filename (WEB-DL, group...)
    prefer_matching_release = true,
    -- Skip hearing-impaired subtitles when a normal one is available.
    avoid_hearing_impaired = true,

    curl    = 'curl',
    timeout = 20,
    debug   = false,
}
options.read_options(o, 'autosub')

local USER_AGENT = 'mpv-autosub v2.0'
local OS_BASE    = 'https://api.opensubtitles.com/api/v1'
local GD_BASE    = 'https://api.gestdown.info'
local SUBDL_API  = 'https://api.subdl.com/api/v1/subtitles'
local SUBDL_DL   = 'https://dl.subdl.com'

-- Gestdown addresses languages by English name.
local lang_names = {
    en = 'English',   bn = 'Bengali',    fr = 'French',     es = 'Spanish',
    de = 'German',    it = 'Italian',    pt = 'Portuguese', nl = 'Dutch',
    ru = 'Russian',   ar = 'Arabic',     hi = 'Hindi',      ja = 'Japanese',
    ko = 'Korean',    zh = 'Chinese',    tr = 'Turkish',    pl = 'Polish',
    sv = 'Swedish',   da = 'Danish',     fi = 'Finnish',    no = 'Norwegian',
    he = 'Hebrew',    el = 'Greek',      cs = 'Czech',      hu = 'Hungarian',
    ro = 'Romanian',  id = 'Indonesian', th = 'Thai',       vi = 'Vietnamese',
    fa = 'Farsi',     ur = 'Urdu',       ta = 'Tamil',      te = 'Telugu',
}

--=============================================================================
-- Small helpers
--=============================================================================
local function log(text, dur)
    msg.info(text)
    mp.osd_message('[autosub] ' .. text, dur or 3)
end

local function dbg(text)
    if o.debug then msg.info('DEBUG: ' .. text) end
end

local function trim(s)
    return (s:gsub('^%s*(.-)%s*$', '%1'))
end

-- Tokens that mark where release/quality info starts in a filename. Everything
-- from the first one onwards is noise rather than part of the title.
local RELEASE_MARKERS = {}
for w in ([[
2160p 1080p 720p 576p 480p 4k uhd hdr hdr10 dv sdr
web webrip webdl bluray brrip bdrip dvdrip dvdscr hdtv pdtv hdrip cam ts
remux proper repack extended unrated uncut remastered imax internal limited multi dual
x264 x265 h264 h265 hevc avc xvid divx aac ac3 eac3 dts ddp dd5 dd2 atmos truehd flac opus
10bit 8bit hi10p amzn nf hulu atvp dsnp hmax mubi
]]):gmatch('%S+') do RELEASE_MARKERS[w] = true end

local function strip_release_tags(s)
    local pos = 1
    while true do
        local a, b, word = s:find('([%w]+)', pos)
        if not a then break end
        if RELEASE_MARKERS[word:lower()] and a > 1 then return s:sub(1, a - 1) end
        pos = b + 1
    end
    return s
end

-- The LAST plausible year in the name. "Blade.Runner.2049.2017.1080p" has to
-- yield 2017 (the release year), not 2049 (part of the title).
local function find_year(s)
    local year, at, pos = nil, nil, 1
    while true do
        local a, b, y = s:find('[^%w](%d%d%d%d)', pos)
        if not a then break end
        local n = tonumber(y)
        if n >= 1900 and n <= 2099 then year, at = n, a end
        pos = b
    end
    return year, at
end

local function token_set(s)
    local set, n = {}, 0
    for w in tostring(s or ''):gsub('&%a+;', ' '):lower():gmatch('[%w]+') do
        if not set[w] then set[w] = true; n = n + 1 end
    end
    return set, n
end

-- Two-way token coverage. One-way containment is not enough: "Oppenheimer" is
-- a substring of "To End All War: Oppenheimer & the Atom", which is a
-- completely different film.
local function titles_match(a, b, threshold)
    local sa, na = token_set(a)
    local sb, nb = token_set(b)
    if na == 0 or nb == 0 then return false end
    local inter = 0
    for w in pairs(sa) do if sb[w] then inter = inter + 1 end end
    return (inter / na) >= threshold and (inter / nb) >= threshold
end

local function json_quote(s)
    local map = { ['"'] = '\\"', ['\\'] = '\\\\',
                  ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
    return '"' .. (tostring(s):gsub('[%c"\\]', function(c)
        return map[c] or string.format('\\u%04x', string.byte(c))
    end)) .. '"'
end

local function urlencode(s)
    return (tostring(s):gsub('[^%w%-%._~]', function(c)
        return string.format('%%%02X', string.byte(c))
    end))
end

local function file_exists(path)
    local f = io.open(path, 'rb')
    if f then f:close() return true end
    return false
end

--=============================================================================
-- OSDb movie hash
--
-- 64-bit: filesize + every little-endian uint64 in the first and last 64 KiB.
-- Lua numbers are doubles, so the sum is kept as two 32-bit halves to stay
-- exact (worst case ~2^46, well inside the 2^53 integer range of a double).
--=============================================================================
local function osdb_hash(path)
    local f = io.open(path, 'rb')
    if not f then return nil end

    local size = f:seek('end')
    if not size or size < 131072 then f:close() return nil, size end

    local lo = size % 4294967296
    local hi = math.floor(size / 4294967296)

    local function accumulate(chunk)
        if not chunk or #chunk < 8 then return false end
        for i = 1, #chunk - 7, 8 do
            local b1, b2, b3, b4, b5, b6, b7, b8 = chunk:byte(i, i + 7)
            lo = lo + b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
            hi = hi + b5 + b6 * 256 + b7 * 65536 + b8 * 16777216
        end
        return true
    end

    f:seek('set', 0)
    local ok = accumulate(f:read(65536))
    f:seek('set', size - 65536)
    ok = accumulate(f:read(65536)) and ok
    f:close()
    if not ok then return nil, size end

    hi = (hi + math.floor(lo / 4294967296)) % 4294967296
    lo = lo % 4294967296
    return string.format('%08x%08x', hi, lo), size
end

--=============================================================================
-- Filename parsing
--=============================================================================
local function clean_title(s)
    s = s:gsub('[%._]', ' ')
    s = s:gsub('%s+', ' ')
    return trim(s)
end

-- Uppercase word tokens, used to score how well a release matches the file.
local function tokens_of(s)
    local set = {}
    for w in s:upper():gmatch('[%w]+') do set[w] = true end
    return set
end

local function parse_media(path)
    local dir, fname = utils.split_path(path)
    local base = fname:gsub('%.[%a%d]+$', '')
    local info = { dir = dir, base = base, filename = fname, tokens = tokens_of(base) }

    local title, season, episode

    -- S01E02 / s1e2 / S01.E02
    title, season, episode = base:match('^(.-)[%s%._%-]*[Ss](%d%d?)[%s%._%-]*[Ee](%d%d?)')
    -- 1x02
    if not title or title == '' then
        title, season, episode = base:match('^(.-)[%s%._%-]+(%d%d?)[xX](%d%d?)')
    end
    -- Season 1 Episode 2
    if not title or title == '' then
        title, season, episode =
            base:match('^(.-)[%s%._%-]*[Ss]eason[%s%._%-]*(%d%d?)[%s%._%-]*[Ee]pisode[%s%._%-]*(%d%d?)')
    end

    if title and title ~= '' then
        info.kind    = 'episode'
        info.title   = clean_title(title)
        info.season  = tonumber(season)
        info.episode = tonumber(episode)
    else
        info.kind = 'movie'
        local year, at = find_year(base)
        if year and at and at > 1 then
            info.year  = year
            info.title = clean_title(base:sub(1, at - 1))
        else
            info.title = clean_title(strip_release_tags(base))
        end
    end

    return info
end

--=============================================================================
-- curl wrappers (fully async -- playback never stalls)
--=============================================================================
-- Credentials must never reach the log, whatever the debug level.
local function redact(args)
    local out = {}
    for _, a in ipairs(args) do
        local s = tostring(a)
        if s:match('^Api%-Key:') then
            s = 'Api-Key: <redacted>'
        elseif s:match('^Authorization:') then
            s = 'Authorization: <redacted>'
        elseif s:find('password', 1, true) then
            s = '<redacted>'
        end
        out[#out + 1] = s
    end
    return table.concat(out, ' ')
end

local function curl(args, cb)
    local full = {
        o.curl, '-s', '-L', '--compressed',
        '--max-time', tostring(o.timeout),
        '-w', '\n%{http_code}',
    }
    for _, a in ipairs(args) do full[#full + 1] = a end

    dbg('curl ' .. redact(args))

    mp.command_native_async({
        name           = 'subprocess',
        args           = full,
        capture_stdout = true,
        capture_stderr = true,
        playback_only  = false,
    }, function(ok, res, err)
        if not ok or not res then
            return cb(nil, 0, tostring(err or 'subprocess failed'))
        end
        if res.status ~= 0 and (res.stdout or '') == '' then
            return cb(nil, 0, 'curl exit ' .. tostring(res.status) ..
                              ' ' .. trim(res.stderr or ''))
        end
        local out  = res.stdout or ''
        local body, code = out:match('^(.-)\n(%d+)%s*$')
        if not body then body, code = out, '0' end
        cb(body, tonumber(code) or 0, nil)
    end)
end

local function curl_json(args, cb)
    curl(args, function(body, code, err)
        if err then return cb(nil, code, err) end
        local parsed = utils.parse_json(body or '')
        if not parsed then
            return cb(nil, code, 'bad JSON (HTTP ' .. code .. ')')
        end
        cb(parsed, code, nil)
    end)
end

-- Downloads a URL straight to disk. Unless `raw` is set, the result is
-- sanity-checked so an HTML error page can never be loaded as a subtitle.
local function curl_download(url, dest, cb, raw)
    curl({ '-o', dest, url }, function(_, code, err)
        if err then return cb(false, err) end
        if code ~= 200 then return cb(false, 'HTTP ' .. code) end
        if raw then return cb(true, nil) end

        local f = io.open(dest, 'rb')
        if not f then return cb(false, 'could not write ' .. dest) end
        local head = f:read(2048) or ''
        f:close()

        if not (head:find('-->', 1, true) or head:find('[Script Info]', 1, true)
                or head:find('Dialogue:', 1, true) or head:find('WEBVTT', 1, true)) then
            os.remove(dest)
            return cb(false, 'server did not return a subtitle')
        end
        cb(true, nil)
    end)
end

--=============================================================================
-- Temp files and zip handling (SubDL ships subtitles inside .zip)
--=============================================================================
local function temp_dir()
    return (os.getenv('TEMP') or os.getenv('TMP') or '.'):gsub('\\', '/')
end

local function unique_temp(ext)
    return string.format('%s/autosub-%d-%d%s', temp_dir(), os.time(),
                         math.random(100000, 999999), ext or '')
end

local function copy_file(from, to)
    local a = io.open(from, 'rb'); if not a then return false end
    local data = a:read('*a'); a:close()
    local b = io.open(to, 'wb');  if not b then return false end
    b:write(data); b:close()
    return true
end

-- bsdtar ships in Windows 10 1803+ (System32\tar.exe) and on macOS/Linux, and
-- reads zip archives, so no extra dependency is needed.
local function extract_zip(zip_path, out_dir, cb)
    mp.command_native_async({
        name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true,
        args = { 'tar', '-xf', zip_path, '-C', out_dir },
    }, function(ok, res)
        cb(ok and res and res.status == 0)
    end)
end

--=============================================================================
-- Where the subtitle gets written
--=============================================================================
local function target_path(info, lang, suffix)
    local dir = info.dir
    if not o.save_next_to_video or info.is_stream then
        dir = mp.command_native({ 'expand-path', '~~/downloaded_subs' }) .. '/'
        os.execute('mkdir "' .. dir:gsub('/', '\\') .. '" 2>nul')
    end
    return dir .. info.base .. '.' .. lang .. (suffix or '') .. '.srt'
end

-- mpv's own sub-auto may already have picked this file up. Re-adding it would
-- stack a duplicate track, so select the existing one instead.
local function already_loaded(path)
    local want = path:lower():gsub('\\', '/')
    for _, t in ipairs(mp.get_property_native('track-list') or {}) do
        if t.type == 'sub' and t['external-filename'] then
            if t['external-filename']:lower():gsub('\\', '/') == want then
                return t.id
            end
        end
    end
    return nil
end

local function load_subtitle(path, lang, label)
    local existing = already_loaded(path)
    if existing then
        mp.set_property_number('sid', existing)
    else
        mp.commandv('sub-add', path, 'select', label or ('autosub ' .. lang))
    end
    mp.set_property('sub-visibility', 'yes')
    log('Loaded ' .. (label or lang) .. ' subtitle', 4)
end

--=============================================================================
-- Provider: OpenSubtitles.com
--=============================================================================
local os_token = nil

local function os_headers(json_body)
    local h = {
        '-H', 'Api-Key: ' .. o.os_api_key,
        '-H', 'User-Agent: ' .. USER_AGENT,
        '-H', 'Accept: application/json',
    }
    if json_body then
        h[#h + 1] = '-H'; h[#h + 1] = 'Content-Type: application/json'
    end
    if os_token then
        h[#h + 1] = '-H'; h[#h + 1] = 'Authorization: Bearer ' .. os_token
    end
    return h
end

local function os_login(cb)
    if os_token or o.os_username == '' or o.os_password == '' then return cb() end

    local body = '{"username":' .. json_quote(o.os_username) ..
                 ',"password":' .. json_quote(o.os_password) .. '}'

    -- The credentials go into a short-lived file rather than onto the command
    -- line, so they never appear in the process list or in mpv's own logging.
    local tmpdir = os.getenv('TEMP') or os.getenv('TMP')
    local tmp, fh
    if tmpdir then
        tmp = tmpdir .. '/autosub-login-' .. tostring(os.time()) .. '.json'
        fh  = io.open(tmp, 'wb')
    end

    local args = os_headers(true)
    args[#args + 1] = '-X'; args[#args + 1] = 'POST'
    args[#args + 1] = '-d'
    if fh then
        fh:write(body)
        fh:close()
        args[#args + 1] = '@' .. tmp
    else
        tmp = nil
        args[#args + 1] = body
    end
    args[#args + 1] = OS_BASE .. '/login'

    curl_json(args, function(data, code)
        if tmp then os.remove(tmp) end
        if data and data.token then
            os_token = data.token
            dbg('OpenSubtitles: logged in (20 downloads/day)')
        else
            msg.warn('OpenSubtitles login failed (HTTP ' .. tostring(code) ..
                     ') -- continuing anonymously (5 downloads/day)')
        end
        cb()
    end)
end

-- OpenSubtitles' text search is fuzzy: querying "Oppenheimer" happily returns
-- "To End All War: Oppenheimer & the Atom". Confirm each result really is the
-- title we are playing before it is allowed to become a candidate.
local function feature_ok(a, info)
    local fd = a.feature_details
    if not fd then return true end          -- nothing to check against

    if info.kind == 'episode' then
        local sn, en = tonumber(fd.season_number), tonumber(fd.episode_number)
        if sn and en and (sn ~= info.season or en ~= info.episode) then
            return false
        end
        return titles_match(info.title, fd.parent_title or fd.title, 0.5)
    end

    local fy = tonumber(fd.year)
    if info.year and fy and math.abs(fy - info.year) > 1 then return false end
    return titles_match(info.title, fd.title or fd.movie_name, 0.6)
end

-- Turns the API payload into a flat, ranked candidate list.
-- `trusted` means the results came from a hash or an id lookup, so the title
-- is already known to be right and only the episode number is worth checking.
local function os_collect(data, info, trusted)
    local out, rejected = {}, 0
    for _, item in ipairs((data and data.data) or {}) do
        local a = item.attributes or {}
        local f = (a.files or {})[1]
        if f and f.file_id and not (trusted or feature_ok(a, info)) then
            rejected = rejected + 1
        elseif f and f.file_id then
            local release = a.release or f.file_name or ''
            local score = 0
            if a.moviehash_match then score = score + 1000 end
            if o.avoid_hearing_impaired and a.hearing_impaired then score = score - 30 end
            if o.prefer_matching_release then
                local matched = 0
                for w in release:upper():gmatch('[%w]+') do
                    if info.tokens[w] then matched = matched + 1 end
                end
                score = score + matched * 8
            end
            score = score + math.min(tonumber(a.download_count) or 0, 20000) / 1000
            out[#out + 1] = {
                provider = 'OpenSubtitles',
                file_id  = f.file_id,
                release  = release,
                hash     = a.moviehash_match and true or false,
                score    = score,
            }
        end
    end
    table.sort(out, function(x, y) return x.score > y.score end)
    if rejected > 0 then
        dbg(rejected .. ' OpenSubtitles result(s) discarded: wrong title/episode')
    end
    out.rejected = rejected
    return out
end

-- Resolve what we are watching to an IMDb id.
--
-- This is the difference between working and not working. OpenSubtitles' text
-- search over subtitle records is hopeless for some titles: querying
-- "The.Fantastic.Four.First.Steps.2025...mkv" returns 2269 hits, none of which
-- are the film -- just other 2025 movies sharing the words "first" and "four".
-- The /features index, in contrast, finds it as the very first result. Once we
-- have the id we ask for subtitles by id and fuzzy matching never enters into
-- it.
local function resolve_feature(info, cb)
    if o.os_api_key == '' or info.feature_done then return cb() end
    info.feature_done = true

    local kind = (info.kind == 'episode') and 'tvshow' or 'movie'
    local args = os_headers(false)
    args[#args + 1] = OS_BASE .. '/features?type=' .. kind ..
                      '&query=' .. urlencode(info.title or info.base)

    curl_json(args, function(data, code)
        if code ~= 200 or not data then return cb() end

        local best, best_score
        for _, item in ipairs(data.data or {}) do
            local a = item.attributes or {}
            if a.imdb_id and titles_match(info.title, a.title, 0.6) then
                local score = 0
                -- Prefer the right year, but never require it: OpenSubtitles
                -- lists "The Fantastic Four: First Steps" as 2024 when it is
                -- actually a 2025 release.
                local fy = tonumber(a.year)
                if info.year and fy then
                    local d = math.abs(fy - info.year)
                    score = score + (d == 0 and 100 or (d <= 1 and 60 or -50))
                end
                local counts = a.subtitles_counts
                if type(counts) == 'table' then
                    for _, n in pairs(counts) do score = score + math.min(tonumber(n) or 0, 500) / 100 end
                end
                if not best_score or score > best_score then best, best_score = a, score end
            end
        end

        if best then
            info.imdb_id       = best.imdb_id
            info.feature_title = best.title
            dbg(string.format('feature: %s (%s) imdb=%s',
                tostring(best.title), tostring(best.year), tostring(best.imdb_id)))
        else
            dbg('feature lookup found no confident match for "' ..
                tostring(info.title) .. '"')
        end
        cb()
    end)
end

local function os_search(info, lang, cb)
    if o.os_api_key == '' then return cb({}) end

    os_login(function()
        -- Query fallback: title + season/episode or year.
        -- Query with the raw filename. OpenSubtitles indexes release names, so
        -- "Blade.Runner.2049.2017.1080p.BluRay.x264-SPARKS.mkv" finds the film
        -- while the tidied-up "blade runner 2049" returns nothing at all.
        -- The year is deliberately not sent as a filter: it is used afterwards
        -- to verify the match instead, so a misparse cannot zero out the search.
        local function by_query()
            local q = OS_BASE .. '/subtitles?languages=' .. urlencode(lang) ..
                      '&query=' .. urlencode(info.filename or info.base)
            if info.kind == 'episode' then
                q = q .. '&season_number=' .. info.season ..
                         '&episode_number=' .. info.episode
            end
            local args = os_headers(false)
            args[#args + 1] = q
            curl_json(args, function(data, code, err)
                if err then msg.warn('OpenSubtitles: ' .. err) return cb({}) end
                if code ~= 200 then
                    msg.warn('OpenSubtitles search HTTP ' .. code)
                    return cb({})
                end
                cb(os_collect(data, info))
            end)
        end

        -- Pass 2: look up by IMDb id. The id is authoritative, so results need
        -- no title verification -- only the episode number still matters.
        local function by_id()
            local q = OS_BASE .. '/subtitles?languages=' .. urlencode(lang)
            if info.kind == 'episode' then
                q = q .. '&parent_imdb_id=' .. info.imdb_id ..
                         '&season_number=' .. info.season ..
                         '&episode_number=' .. info.episode
            else
                q = q .. '&imdb_id=' .. info.imdb_id
            end
            local args = os_headers(false)
            args[#args + 1] = q
            curl_json(args, function(data, code)
                local list = (code == 200) and os_collect(data, info, true) or {}
                dbg('OpenSubtitles: ' .. #list .. ' results by imdb id')
                if #list > 0 then return cb(list) end
                by_query()
            end)
        end

        local function after_hash()
            if info.imdb_id then by_id() else by_query() end
        end

        -- Pass 1: movie-hash lookup. An exact hit means the subtitle was timed
        -- against this exact file, so sync is guaranteed.
        if info.moviehash then
            local args = os_headers(false)
            args[#args + 1] = OS_BASE .. '/subtitles?languages=' ..
                              urlencode(lang) .. '&moviehash=' .. info.moviehash
            curl_json(args, function(data, code)
                local list = (code == 200) and os_collect(data, info, true) or {}
                if #list > 0 then
                    dbg('OpenSubtitles: ' .. #list .. ' hash matches')
                    return cb(list)
                end
                after_hash()
            end)
        else
            after_hash()
        end
    end)
end

local function os_download(cand, dest, cb)
    local args = os_headers(true)
    args[#args + 1] = '-X'; args[#args + 1] = 'POST'
    args[#args + 1] = '-d'
    args[#args + 1] = string.format('{"file_id":%d}', cand.file_id)
    args[#args + 1] = OS_BASE .. '/download'

    curl_json(args, function(data, code, err)
        if err then return cb(false, err) end
        if code == 406 or code == 429 then
            return cb(false, 'OpenSubtitles daily download quota reached')
        end
        if code ~= 200 or not (data and data.link) then
            local m = (data and data.message) or ('HTTP ' .. code)
            return cb(false, 'OpenSubtitles: ' .. tostring(m))
        end
        if data.remaining then
            dbg('OpenSubtitles downloads left today: ' .. tostring(data.remaining))
        end
        curl_download(data.link, dest, cb)
    end)
end

--=============================================================================
-- Provider: SubDL -- independent pool, 300 downloads/day on the free tier
--=============================================================================
local function subdl_search(info, lang, cb)
    if o.subdl_api_key == '' then return cb({}) end

    local q = SUBDL_API .. '?api_key=' .. urlencode(o.subdl_api_key) ..
              '&languages=' .. urlencode(lang:upper()) ..
              '&subs_per_page=30'
    -- Prefer the id we resolved; fall back to the title when there is none.
    if info.imdb_id then
        q = q .. '&imdb_id=tt' .. tostring(info.imdb_id):gsub('^tt', '')
    else
        q = q .. '&film_name=' .. urlencode(info.title or info.base)
    end
    if info.kind == 'episode' then
        q = q .. '&type=tv&season_number=' .. info.season ..
                 '&episode_number=' .. info.episode
    else
        q = q .. '&type=movie'
    end

    curl_json({ q }, function(data, code, err)
        if err or code ~= 200 or not data or data.status == false then
            dbg('SubDL: no usable response (HTTP ' .. tostring(code) .. ')')
            return cb({})
        end

        local out = {}
        for _, s in ipairs(data.subtitles or {}) do
            -- Episode numbers are the one thing an id lookup cannot pin down.
            local ok = true
            if info.kind == 'episode' and tonumber(s.episode) then
                ok = tonumber(s.episode) == info.episode
                     and (not tonumber(s.season) or tonumber(s.season) == info.season)
            end
            if ok and s.url then
                local release = s.release_name or s.name or ''
                local score = 0
                if o.avoid_hearing_impaired and s.hi then score = score - 30 end
                if o.prefer_matching_release then
                    local matched = 0
                    for w in release:upper():gmatch('[%w]+') do
                        if info.tokens[w] then matched = matched + 1 end
                    end
                    score = score + matched * 8
                end
                out[#out + 1] = {
                    provider = 'SubDL',
                    url      = SUBDL_DL .. (s.url:match('^/') and s.url or ('/' .. s.url)),
                    release  = release,
                    score    = score,
                }
            end
        end
        table.sort(out, function(x, y) return x.score > y.score end)
        dbg('SubDL: ' .. #out .. ' candidates')
        cb(out)
    end)
end

-- SubDL serves zip archives, so fetch, unpack, and lift the subtitle out.
local function subdl_download(cand, dest, cb)
    local zip = unique_temp('.zip')
    curl_download(cand.url, zip, function(ok, err)
        if not ok then return cb(false, err) end

        local dir = unique_temp('')
        os.execute('mkdir "' .. dir:gsub('/', '\\') .. '" 2>nul')

        extract_zip(zip, dir, function(extracted)
            os.remove(zip)
            if not extracted then return cb(false, 'could not unpack SubDL zip') end

            local picked
            for _, f in ipairs(utils.readdir(dir, 'files') or {}) do
                if f:lower():match('%.srt$') or f:lower():match('%.ass$') then
                    picked = dir .. '/' .. f
                    break
                end
            end
            if not picked then return cb(false, 'no subtitle inside SubDL zip') end

            local copied = copy_file(picked, dest)
            os.remove(picked)
            os.remove(dir)
            cb(copied, copied and nil or 'could not save subtitle')
        end)
    end, true)
end

--=============================================================================
-- Provider: Gestdown (Addic7ed) -- no key, no account
--=============================================================================
local function gd_search(info, lang, cb)
    if info.kind ~= 'episode' then return cb({}) end

    local lang_name = lang_names[lang]
    if not lang_name then return cb({}) end

    curl_json({ '-H', 'Accept: application/json',
                GD_BASE .. '/shows/search/' .. urlencode(info.title) },
    function(data, code)
        local show = data and data.shows and data.shows[1]
        if code ~= 200 or not show then
            dbg('Gestdown: show not found -- ' .. tostring(info.title))
            return cb({})
        end

        local url = string.format('%s/subtitles/get/%s/%d/%d/%s',
                                  GD_BASE, show.id, info.season, info.episode,
                                  urlencode(lang_name))
        curl_json({ '-H', 'Accept: application/json', url }, function(sub, scode)
            if scode ~= 200 or not sub then return cb({}) end
            local out = {}
            for _, s in ipairs(sub.matchingSubtitles or {}) do
                if s.downloadUri then
                    local score = 0
                    if s.completed then score = score + 20 end
                    if o.avoid_hearing_impaired and s.hearingImpaired then
                        score = score - 30
                    end
                    if o.prefer_matching_release then
                        local matched = 0
                        for w in tostring(s.version or ''):upper():gmatch('[%w]+') do
                            if info.tokens[w] then matched = matched + 1 end
                        end
                        score = score + matched * 8
                    end
                    score = score + math.min(tonumber(s.downloadCount) or 0, 5000) / 1000
                    out[#out + 1] = {
                        provider = 'Gestdown',
                        url      = GD_BASE .. s.downloadUri,
                        release  = s.version or '',
                        score    = score,
                    }
                end
            end
            table.sort(out, function(x, y) return x.score > y.score end)
            dbg('Gestdown: ' .. #out .. ' candidates')
            cb(out)
        end)
    end)
end

--=============================================================================
-- Orchestration
--=============================================================================
local state = { results = {}, index = {} }

local function current_media()
    local path = mp.get_property('path')
    if not path then return nil end

    if path:match('^%a[%w%+%-%.]*://') then
        local title = mp.get_property('media-title') or ''
        title = trim(title:gsub('%b()', ''):gsub('[%[%]]', '')
                          :gsub('[^%w%-%._ ]', ' '):gsub('%s+', ' '))
        if title == '' then return nil end
        local info = parse_media(title .. '.mkv')
        info.is_stream = true
        return info
    end

    local info = parse_media(path)
    info.full_path = path
    local hash, size = osdb_hash(path)
    info.moviehash, info.filesize = hash, size
    if hash then dbg('moviehash ' .. hash .. ' size ' .. tostring(size)) end
    return info
end

local function fetch_candidate(info, lang, cand, n, total)
    local suffix = (n > 1) and ('.' .. n) or ''
    local dest   = target_path(info, lang, suffix)
    local label  = string.format('%s%s [%s%s]', lang,
                                 cand.hash and ' hash-match' or '',
                                 cand.provider,
                                 total > 1 and (' ' .. n .. '/' .. total) or '')

    if file_exists(dest) then
        return load_subtitle(dest, lang, label)
    end

    log('Downloading ' .. cand.provider .. ' subtitle...', 30)

    local function done(ok, err)
        if ok then
            load_subtitle(dest, lang, label)
        else
            log('Download failed: ' .. tostring(err), 5)
        end
    end

    if cand.provider == 'OpenSubtitles' then
        os_download(cand, dest, done)
    elseif cand.provider == 'SubDL' then
        subdl_download(cand, dest, done)
    else
        curl_download(cand.url, dest, done)
    end
end

-- advance = true  -> user pressed Shift+key, move to the next candidate
local function search(lang, advance)
    local info = current_media()
    if not info then
        return log('Cannot determine what is playing', 3)
    end

    local key = (info.full_path or info.base) .. '|' .. lang

    -- Already have a result list for this file+language: just step through it.
    if advance and state.results[key] and #state.results[key] > 0 then
        local list = state.results[key]
        state.index[key] = (state.index[key] % #list) + 1
        return fetch_candidate(info, lang, list[state.index[key]],
                               state.index[key], #list)
    end

    -- A matching subtitle already sitting on disk is the fastest possible path.
    if not advance then
        local existing = target_path(info, lang)
        if file_exists(existing) then
            return load_subtitle(existing, lang, lang .. ' (cached)')
        end
    end

    log('Searching ' .. (lang_names[lang] or lang) .. ' subtitles...', 30)

    resolve_feature(info, function()
    os_search(info, lang, function(os_list)
        subdl_search(info, lang, function(sd_list)
        gd_search(info, lang, function(gd_list)
            local all = {}
            for _, c in ipairs(os_list) do all[#all + 1] = c end
            for _, c in ipairs(sd_list) do all[#all + 1] = c end
            for _, c in ipairs(gd_list) do all[#all + 1] = c end
            table.sort(all, function(x, y) return x.score > y.score end)

            if #all == 0 then
                local hint = ''
                if (os_list.rejected or 0) > 0 then
                    -- Results came back, but none of them were this title.
                    -- Saying so beats silently loading the wrong film.
                    hint = string.format(' (%d result(s) were for other titles)',
                                         os_list.rejected)
                elseif o.os_api_key == '' then
                    hint = ' -- add os_api_key to script-opts/autosub.conf'
                end
                return log('No ' .. (lang_names[lang] or lang) ..
                           ' subtitle found for "' .. (info.title or info.base) ..
                           '"' .. hint, 5)
            end

            -- If the user asked for "the next one", the best match is what they
            -- already have, so skip straight past it.
            local n = (advance and #all > 1) and 2 or 1
            state.results[key] = all
            state.index[key]   = n
            dbg(string.format('%d candidates, best: %s (%s, score %.1f)',
                #all, all[1].release, all[1].provider, all[1].score))
            fetch_candidate(info, lang, all[n], n, #all)
        end)
        end)
    end)
    end)
end

--=============================================================================
-- Key bindings & auto mode
--=============================================================================
mp.add_key_binding('b', 'autosub-primary', function()
    search(o.primary_language, false)
end)

mp.add_key_binding('n', 'autosub-secondary', function()
    search(o.secondary_language, false)
end)

mp.add_key_binding('B', 'autosub-primary-next', function()
    search(o.primary_language, true)
end)

mp.add_key_binding('N', 'autosub-secondary-next', function()
    search(o.secondary_language, true)
end)

mp.register_event('file-loaded', function()
    if not o.auto then return end
    for _, t in ipairs(mp.get_property_native('track-list') or {}) do
        if t.type == 'sub' then
            dbg('subtitle track already present -- skipping auto search')
            return
        end
    end
    search(o.primary_language, false)
end)
